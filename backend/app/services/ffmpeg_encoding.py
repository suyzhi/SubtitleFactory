"""FFmpeg encoder selection, duration probing, and pause/cancel-aware execution."""

from __future__ import annotations

import json
import logging
import os
import queue
import re
import subprocess
import threading
import time
from collections import deque
from pathlib import Path
from types import SimpleNamespace
from typing import Any

from ..utils.task_manager import TaskCancelled, task_manager

logger = logging.getLogger(__name__)
_ORIGINAL_SUBPROCESS_RUN = subprocess.run
_ENCODER_CACHE: dict[tuple[str, int, int, int], tuple[list[str], str]] = {}
_ENCODER_CACHE_LOCK = threading.Lock()
_OUT_TIME_RE = re.compile(r"^(\d+):(\d+):(\d+(?:\.\d+)?)$")


def probe_video_bitrate_and_height(
    media_path: str | Path,
    ffprobe_path: str | Path | None = None,
) -> tuple[int, int]:
    """Return best-effort ``(video_bitrate_bps, height_px)`` for adaptive encoding."""
    bitrate = 0
    height = 0
    path = Path(media_path)
    if not path.is_file():
        return 0, 0
    try:
        import av

        with av.open(str(path)) as container:
            vstreams = list(container.streams.video)
            if vstreams:
                stream = vstreams[0]
                height = int(stream.height or 0)
                if stream.bit_rate and stream.bit_rate > 0:
                    bitrate = int(stream.bit_rate)
            if bitrate <= 0 and container.bit_rate and container.bit_rate > 0:
                bitrate = int(container.bit_rate)
            if bitrate <= 0 and container.duration and container.duration > 0:
                dur = float(container.duration / av.time_base)
                if dur > 0.5:
                    bitrate = int(path.stat().st_size * 8 / dur)
    except Exception:
        pass
    if bitrate > 0 and height > 0:
        return bitrate, height

    if ffprobe_path is None:
        try:
            from .runtime_diagnostics import resolve_ffprobe_path

            resolved = resolve_ffprobe_path()
            ffprobe_path = resolved.path if resolved else None
        except Exception:
            ffprobe_path = None
    if ffprobe_path is None or subprocess.run is not _ORIGINAL_SUBPROCESS_RUN:
        return bitrate, height
    try:
        res = subprocess.run(
            [
                str(ffprobe_path),
                "-v",
                "error",
                "-select_streams",
                "v:0",
                "-show_entries",
                "stream=bit_rate,height:format=bit_rate,size,duration",
                "-of",
                "json",
                str(path),
            ],
            capture_output=True,
            text=True,
            timeout=15,
            check=False,
        )
        if res.returncode == 0 and res.stdout:
            payload = json.loads(res.stdout)
            stream = (payload.get("streams") or [{}])[0]
            fmt = payload.get("format") or {}
            height = height or int(stream.get("height") or 0)
            for candidate in (stream.get("bit_rate"), fmt.get("bit_rate")):
                if candidate and str(candidate).isdigit() and int(candidate) > 0:
                    bitrate = bitrate or int(candidate)
            if bitrate <= 0:
                size = float(fmt.get("size") or 0)
                dur = float(fmt.get("duration") or 0)
                if size > 0 and dur > 0.5:
                    bitrate = int(size * 8 / dur)
    except Exception:
        pass
    return bitrate, height


def _adaptive_videotoolbox_bitrate(source_video: str | Path | None) -> str:
    """Compute a crisp, non-bloated VideoToolbox bitrate from the source video."""
    if not source_video:
        return "6M"
    src_bps, height = probe_video_bitrate_and_height(source_video)
    if height <= 0 and src_bps <= 0:
        return "6M"
    if height > 1440:
        floor_bps, ceil_bps = 4_000_000, 12_000_000
    elif height > 1080:
        floor_bps, ceil_bps = 2_500_000, 8_000_000
    elif height > 720 or height == 0:
        floor_bps, ceil_bps = 1_300_000, 6_000_000
    elif height > 480:
        floor_bps, ceil_bps = 900_000, 3_500_000
    else:
        floor_bps, ceil_bps = 600_000, 2_000_000
    if src_bps <= 0:
        target_bps = min(ceil_bps, max(floor_bps, 2_500_000))
    else:
        # Preserve sharp hard-burned subtitle edges while preventing 5x file bloat.
        target_bps = max(floor_bps, min(ceil_bps, int(src_bps * 1.25)))
    target_kbps = max(400, int(round(target_bps / 1000.0)))
    return f"{target_kbps}k"


def select_h264_encoder_args(
    ffmpeg_path: str | Path,
    *,
    source_video: str | Path | None = None,
) -> tuple[list[str], str]:
    """Return an encoder configuration supported by the actual binary.

    The bundled macOS FFmpeg favors VideoToolbox and does not include libx264,
    so x264-only flags such as ``-preset fast`` must not be unconditional.
    """
    cache_key = None
    if subprocess.run is _ORIGINAL_SUBPROCESS_RUN:
        try:
            resolved = Path(ffmpeg_path).resolve()
            st = resolved.stat()
            cache_key = (str(resolved), st.st_ino, st.st_size, st.st_mtime_ns)
            with _ENCODER_CACHE_LOCK:
                cached = _ENCODER_CACHE.get(cache_key)
            if cached is not None:
                args, enc = list(cached[0]), cached[1]
                if enc == "h264_videotoolbox" and source_video is not None:
                    return (
                        ["-c:v", "h264_videotoolbox", "-b:v", _adaptive_videotoolbox_bitrate(source_video)],
                        enc,
                    )
                return args, enc
        except OSError:
            cache_key = None

    try:
        result = subprocess.run(
            [str(ffmpeg_path), "-hide_banner", "-encoders"],
            capture_output=True,
            text=True,
            timeout=15,
        )
        encoders = f"{result.stdout}\n{result.stderr}"
    except (OSError, subprocess.TimeoutExpired):
        encoders = ""

    if "libx264" in encoders:
        selected = (["-c:v", "libx264", "-preset", "fast", "-crf", "22"], "libx264")
    elif "h264_videotoolbox" in encoders:
        selected = (["-c:v", "h264_videotoolbox", "-b:v", "6M"], "h264_videotoolbox")
    elif "h264_nvenc" in encoders:
        selected = (["-c:v", "h264_nvenc", "-preset", "p4", "-cq", "22"], "h264_nvenc")
    else:
        # MPEG-4 Part 2 is present in most minimal builds and keeps exports usable
        # when no H.264 encoder is available.
        selected = (["-c:v", "mpeg4", "-q:v", "4"], "mpeg4")

    if cache_key is not None and encoders:
        with _ENCODER_CACHE_LOCK:
            _ENCODER_CACHE[cache_key] = (list(selected[0]), selected[1])
    if selected[1] == "h264_videotoolbox" and source_video is not None:
        return (
            ["-c:v", "h264_videotoolbox", "-b:v", _adaptive_videotoolbox_bitrate(source_video)],
            selected[1],
        )
    return selected


def probe_media_duration(
    media_path: str | Path,
    ffprobe_path: str | Path | None = None,
) -> float:
    """Return best-effort media duration in seconds across container, streams, and ffprobe."""
    duration = 0.0
    try:
        import av

        with av.open(str(media_path)) as container:
            if container.duration:
                duration = max(duration, float(container.duration / av.time_base))
            for stream in container.streams:
                if stream.duration and stream.time_base:
                    val = float(stream.duration * stream.time_base)
                    if val > duration:
                        duration = val
    except Exception:
        pass
    if duration > 0.05:
        return duration

    if ffprobe_path is None:
        try:
            from .runtime_diagnostics import resolve_ffprobe_path

            resolved = resolve_ffprobe_path()
            ffprobe_path = resolved.path if resolved else None
        except Exception:
            ffprobe_path = None
    if ffprobe_path is None:
        return duration

    try:
        res = subprocess.run(
            [
                str(ffprobe_path),
                "-v",
                "error",
                "-show_entries",
                "format=duration:stream=duration",
                "-of",
                "json",
                str(media_path),
            ],
            capture_output=True,
            text=True,
            timeout=15,
            check=False,
        )
        if res.returncode == 0 and res.stdout:
            payload = json.loads(res.stdout)
            candidates = [float((payload.get("format") or {}).get("duration") or 0)]
            for s in payload.get("streams") or []:
                candidates.append(float(s.get("duration") or 0))
            duration = max(duration, *(c for c in candidates if c > 0))
    except Exception:
        pass
    return max(0.0, duration)


def _parse_out_time_seconds(kv: dict[str, str]) -> float | None:
    raw_us = kv.get("out_time_us")
    if raw_us and raw_us != "N/A":
        try:
            return max(0.0, int(raw_us) / 1_000_000.0)
        except ValueError:
            pass
    raw_ms = kv.get("out_time_ms")
    if raw_ms and raw_ms != "N/A":
        try:
            # FFmpeg emits microseconds under both out_time_us and out_time_ms in many builds.
            return max(0.0, int(raw_ms) / 1_000_000.0)
        except ValueError:
            pass
    raw_ts = kv.get("out_time")
    if raw_ts and raw_ts != "N/A":
        m = _OUT_TIME_RE.match(raw_ts.strip())
        if m:
            hours, mins, secs = int(m.group(1)), int(m.group(2)), float(m.group(3))
            return max(0.0, hours * 3600.0 + mins * 60.0 + secs)
    return None


def _inject_ffmpeg_progress_args(cmd: list[str]) -> list[str]:
    cleaned: list[str] = []
    skip_next = False
    has_nostdin = False
    has_progress = False
    for idx, token in enumerate(cmd):
        if skip_next:
            skip_next = False
            cleaned.append(token)
            continue
        if token == "-nostdin":
            has_nostdin = True
        elif token == "-progress" and idx + 1 < len(cmd):
            has_progress = True
            skip_next = True
        cleaned.append(token)
    if not cleaned:
        return cmd
    prefix = [cleaned[0]]
    if not has_nostdin:
        prefix.append("-nostdin")
    if not has_progress:
        prefix.extend(["-progress", "pipe:1", "-nostats"])
    return prefix + cleaned[1:]


def _terminate_process_group(proc: subprocess.Popen[Any]) -> None:
    if proc.poll() is not None:
        return
    try:
        pgid = os.getpgid(proc.pid)
        if pgid > 1 and pgid != os.getpgrp():
            if hasattr(os, "killpg"):
                try:
                    import signal

                    os.killpg(pgid, signal.SIGCONT)
                except OSError:
                    pass
                import signal

                os.killpg(pgid, signal.SIGTERM)
            else:
                proc.terminate()
        else:
            proc.terminate()
    except OSError:
        proc.terminate()
    try:
        proc.wait(timeout=1.5)
    except subprocess.TimeoutExpired:
        try:
            pgid = os.getpgid(proc.pid)
            if pgid > 1 and pgid != os.getpgrp() and hasattr(os, "killpg"):
                import signal

                os.killpg(pgid, signal.SIGKILL)
            else:
                proc.kill()
        except OSError:
            proc.kill()
        try:
            proc.wait(timeout=1.0)
        except Exception:
            pass


def run_cancellable_ffmpeg(
    task_id: str | None,
    cmd: list[str],
    *,
    total_duration: float = 0.0,
    step: str = "ffmpeg",
    message_prefix: str = "正在处理媒体",
    progress_start: float = 2.0,
    progress_end: float = 96.0,
    timeout: float = 7200.0,
    tm: Any = None,
) -> SimpleNamespace:
    """Execute FFmpeg with isolated process-group Pause (SIGSTOP/SIGCONT), Cancel, and live progress."""
    manager = tm or task_manager
    full_cmd = _inject_ffmpeg_progress_args(cmd)
    if task_id and hasattr(manager, "checkpoint"):
        manager.checkpoint(task_id)

    proc = subprocess.Popen(
        full_cmd,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        encoding="utf-8",
        errors="replace",
        bufsize=1,
        start_new_session=True,
    )
    if task_id and hasattr(manager, "register_process"):
        manager.register_process(task_id, proc)

    out_q: queue.Queue[Any] = queue.Queue()
    stdout_done_sentinel = object()
    stderr_lines: deque[str] = deque(maxlen=60)

    def read_stdout() -> None:
        try:
            stdout_pipe = getattr(proc, "stdout", None)
            if stdout_pipe is not None:
                for line in stdout_pipe:
                    out_q.put(line)
        finally:
            out_q.put(stdout_done_sentinel)

    def read_stderr() -> None:
        stderr_pipe = getattr(proc, "stderr", None)
        if stderr_pipe is not None:
            for line in stderr_pipe:
                stderr_lines.append(line.rstrip("\r\n"))

    t_out = threading.Thread(target=read_stdout, daemon=True)
    t_err = threading.Thread(target=read_stderr, daemon=True)
    t_out.start()
    t_err.start()

    stdout_done = False
    kv: dict[str, str] = {}
    last_pct = progress_start
    last_emit = 0.0
    deadline = time.monotonic() + timeout
    span = max(0.0, progress_end - progress_start)

    try:
        while True:
            if task_id and hasattr(manager, "checkpoint"):
                manager.checkpoint(task_id)
            if time.monotonic() > deadline:
                raise subprocess.TimeoutExpired(full_cmd, timeout)

            try:
                item = out_q.get(timeout=0.1)
            except queue.Empty:
                item = None

            if item is stdout_done_sentinel:
                stdout_done = True
            elif isinstance(item, str):
                stripped = item.strip()
                if "=" in stripped:
                    k, v = stripped.split("=", 1)
                    kv[k] = v
                    if k == "progress" and task_id and hasattr(manager, "update_task"):
                        out_sec = _parse_out_time_seconds(kv)
                        speed = (kv.get("speed") or "").strip()
                        speed_hint = f" ({speed})" if speed and speed != "N/A" else ""
                        now = time.monotonic()
                        if total_duration > 0.05 and out_sec is not None:
                            ratio = max(0.0, min(1.0, out_sec / total_duration))
                            pct = min(progress_end, max(last_pct, progress_start + ratio * span))
                            if pct - last_pct >= 0.8 or now - last_emit >= 0.35 or v == "end":
                                last_pct = pct
                                last_emit = now
                                manager.update_task(
                                    task_id,
                                    step=step,
                                    progress=pct,
                                    message=f"{message_prefix} {ratio * 100:.0f}%{speed_hint}",
                                )
                        elif now - last_emit >= 0.6 or v == "end":
                            # Indeterminate duration fallback: gentle asymptotic curve within [progress_start, progress_end]
                            pseudo_ratio = (last_pct - progress_start) / span if span > 0 else 0.0
                            next_ratio = min(0.92, pseudo_ratio + (1.0 - pseudo_ratio) * 0.12)
                            pct = min(progress_end, progress_start + next_ratio * span)
                            last_pct = pct
                            last_emit = now
                            sec_hint = f" ({out_sec:.0f}s)" if out_sec is not None else ""
                            manager.update_task(
                                task_id,
                                step=step,
                                progress=pct,
                                message=f"{message_prefix}…{sec_hint}{speed_hint}",
                            )
                        kv.clear()

            if stdout_done and proc.poll() is not None:
                break

        returncode = proc.wait(timeout=5)
        if task_id and hasattr(manager, "checkpoint"):
            manager.checkpoint(task_id)
    except TaskCancelled:
        _terminate_process_group(proc)
        raise
    except Exception:
        _terminate_process_group(proc)
        raise
    finally:
        if task_id and hasattr(manager, "unregister_process"):
            manager.unregister_process(task_id, proc)
        for pipe in (getattr(proc, "stdout", None), getattr(proc, "stderr", None)):
            if pipe is not None:
                try:
                    pipe.close()
                except Exception:
                    pass
        t_out.join(timeout=1.0)
        t_err.join(timeout=1.0)

    stderr_text = "\n".join(stderr_lines)
    return SimpleNamespace(returncode=returncode, stdout="", stderr=stderr_text)
