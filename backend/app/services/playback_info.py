"""Read-only media timing metadata used by frame-accurate player controls."""

from __future__ import annotations

import math
from functools import lru_cache
from pathlib import Path

import av
from av.error import FFmpegError

FALLBACK_FRAME_RATE = 30.0


def get_playback_info(video_path: str | Path) -> dict:
    path = Path(video_path).resolve()
    if not path.is_file():
        raise ValueError("视频文件不存在")
    stat = path.stat()
    return dict(_cached_playback_info(str(path), stat.st_ino, stat.st_size, stat.st_mtime_ns, stat.st_ctime_ns))


@lru_cache(maxsize=128)
def _cached_playback_info(path: str, *identity: int) -> dict:
    try:
        with av.open(str(path)) as container:
            if not container.streams.video:
                audio_streams = list(getattr(container.streams, "audio", []) or [])
                if not audio_streams:
                    raise ValueError("视频中没有可用的视频流")
                astream = audio_streams[0]
                duration = None
                if astream.duration is not None and astream.time_base is not None:
                    duration = float(astream.duration * astream.time_base)
                elif container.duration is not None:
                    duration = float(container.duration / av.time_base)
                if duration is not None and (not math.isfinite(duration) or duration < 0):
                    duration = None
                return {
                    "frame_rate": round(FALLBACK_FRAME_RATE, 6),
                    "frame_duration": round(1.0 / FALLBACK_FRAME_RATE, 9),
                    "duration": round(duration, 6) if duration is not None else None,
                    "frame_rate_reliable": False,
                    "frame_rate_source": "audio_only",
                }
            stream = container.streams.video[0]
            rate = None
            try:
                rate = (
                    float(stream.average_rate)
                    if stream.average_rate is not None else None
                )
            except (TypeError, ValueError, ZeroDivisionError):
                rate = None
            if not rate or not math.isfinite(rate) or not 1 <= rate <= 240:
                rate = None
            reliable = rate is not None
            frame_rate = rate or FALLBACK_FRAME_RATE

            duration = None
            if stream.duration is not None and stream.time_base is not None:
                duration = float(stream.duration * stream.time_base)
            elif container.duration is not None:
                duration = float(container.duration / av.time_base)
            if duration is not None and (
                not math.isfinite(duration) or duration < 0
            ):
                duration = None
    except (FFmpegError, OSError) as exc:
        raise ValueError(f"无法读取视频播放信息：{exc}") from exc
    return {
        "frame_rate": round(frame_rate, 6),
        "frame_duration": round(1.0 / frame_rate, 9),
        "duration": round(duration, 6) if duration is not None else None,
        "frame_rate_reliable": reliable,
        "frame_rate_source": "average_rate" if reliable else "fallback_30fps",
    }
