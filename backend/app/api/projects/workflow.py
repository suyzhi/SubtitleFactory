"""
字幕工厂 - 语音转写、一键工作流、AI 整理与翻译路由
"""

import os
import time
from contextlib import nullcontext
from typing import Optional

from fastapi import APIRouter, Form, HTTPException, Request

from ...models.schemas import TranscriptionRetryRequest, WorkflowRequest
from ...services.app_settings import save_app_settings
from ...services.cloud_asr import FUN_ASR_MODEL_ID
from ...services.distribution import require_youtube_feature
from ...services.local_models import get_imported
from ...services.parakeet_transcriber import PARAKEET_SUPPORTED_LANGUAGES
from ...services.sherpa_catalog import MANAGED_SHERPA_BY_ID
from ...services.subtitle_cleaner import clean_subtitles, undo_last_clean
from ...services.subtitle_translator import translate_subtitles
from ...services.transcriber import (
    PARAKEET_MODEL_IDS,
    SUPPORTED_TRANSCRIPTION_MODELS,
)
from .common import (
    _audio_preflight,
    facade_attr,
    get_app_settings,
    get_db,
    get_task_manager,
    run_transcribe_audio,
    validate_media_url,
)
from .media import _do_download, _do_extract_audio
from .models import _resolve_model, _runtime_ids, _select_runtime

router = APIRouter()


def _progress_scope(tm, task_id: str, start: float, end: float):
    scope_fn = getattr(tm, "progress_scope", None)
    return scope_fn(task_id, start, end) if callable(scope_fn) else nullcontext()


def _validate_model_and_language(model: str, language: str) -> None:
    if model not in SUPPORTED_TRANSCRIPTION_MODELS and not model.startswith("local:"):
        raise HTTPException(400, "不支持的转写模型")
    normalized_language = (language or "auto").strip().lower()
    if normalized_language in {"", "auto"}:
        return
    if model in PARAKEET_MODEL_IDS and normalized_language not in PARAKEET_SUPPORTED_LANGUAGES:
        raise HTTPException(
            400,
            "Parakeet TDT v3 仅支持英语及 25 种欧洲语言，不支持当前所选源语言；请改选自动检测或切换为 Whisper / Qwen3-ASR 等多语言模型",
        )
    if model == "distil-large-v3" and normalized_language not in {"en", "english"}:
        raise HTTPException(
            400,
            "Distil-Whisper Large V3 仅支持英语，不支持当前所选源语言；请改选英语或切换为多语言模型",
        )
    if model in MANAGED_SHERPA_BY_ID:
        definition = MANAGED_SHERPA_BY_ID[model]
        if "*" not in definition.languages and normalized_language not in definition.languages:
            raise HTTPException(
                400,
                f"{definition.name} 不支持当前所选源语言；请改选自动检测或切换为兼容的转写模型",
            )


@router.post("/projects/{project_id}/transcribe")
def start_transcribe(
    project_id: str,
    language: str = Form("auto"),
    model: str = Form("small"),
    runtime: Optional[str] = Form(None),
):
    """开始转写音频（后台任务）"""
    # Direct Python callers (including the compatibility test suite) receive
    # FastAPI's Form sentinel instead of a parsed request value.
    direct_call_sentinel = runtime is not None and not isinstance(runtime, str)
    if not isinstance(runtime, str):
        runtime = None
    requested_model = model
    model = _resolve_model(model, language)
    _validate_model_and_language(model, language)

    db = get_db()
    row = db.execute("SELECT * FROM projects WHERE id = ?", (project_id,)).fetchone()
    db.close()

    if not row:
        raise HTTPException(404, "项目不存在")
    if not row["audio_path"] or not os.path.exists(row["audio_path"]):
        raise HTTPException(400, "音频文件不存在，请先提取音频")
    preflight = _audio_preflight(row["audio_path"])
    if not preflight["ok"]:
        raise HTTPException(400, f"{preflight['error_code']}: {preflight['message']}")

    # 更新语言
    db = get_db()
    db.execute(
        "UPDATE projects SET language = ?, updated_at = ? WHERE id = ?",
        (language, time.strftime("%Y-%m-%d %H:%M:%S"), project_id),
    )
    db.commit()
    db.close()

    settings = get_app_settings()
    imported = get_imported(model) if model.startswith("local:") else None
    if direct_call_sentinel and not runtime:
        runtime = _runtime_ids(model, imported)[0]
    elif requested_model == "auto" and not runtime:
        runtime = "auto"
    runtime = _select_runtime(model, runtime, settings, imported)
    mapping = dict(settings.get("transcription_runtime_by_model") or {})
    mapping[model] = runtime
    save_app_settings({"transcription_runtime_by_model": mapping})
    tm = get_task_manager()
    task_id = tm.create_task(project_id, "transcribe", resource_class="workflow")
    tm.update_task(
        task_id,
        details={"model_id": model, "runtime": runtime, "language": language},
    )
    tm.run_background(
        task_id,
        _do_prepared_transcription,
        project_id,
        row["audio_path"],
        language,
        model,
        runtime,
    )
    return {"task_id": task_id, "message": "转写任务已创建"}


def _do_prepared_transcription(
    task_id: str,
    project_id: str,
    audio_path: str,
    language: str,
    model: str,
    runtime: str | None = None,
):
    tm = get_task_manager()
    # Standalone retries obey the same source/track/range cache contract as workflows.
    db = get_db()
    row = db.execute("SELECT video_path, audio_path FROM projects WHERE id=?", (project_id,)).fetchone()
    db.close()
    has_video = bool(row and row["video_path"] and os.path.isfile(row["video_path"]))
    if has_video:
        with _progress_scope(tm, task_id, 0, 12):
            facade_attr("_do_extract_audio", _do_extract_audio)(
                task_id, project_id, row["video_path"], progress_start=0, progress_end=100
            )
        db = get_db()
        refreshed = db.execute(
            "SELECT audio_path FROM projects WHERE id=?", (project_id,)
        ).fetchone()
        db.close()
        if refreshed and refreshed["audio_path"]:
            audio_path = refreshed["audio_path"]
    transcribe_start = 12 if has_video else 0
    with _progress_scope(tm, task_id, transcribe_start, 100):
        facade_attr("_do_transcribe", _do_transcribe)(
            task_id, project_id, audio_path, language, model, runtime
        )


def _do_transcribe(
    task_id: str,
    project_id: str,
    audio_path: str,
    language: str,
    model: str,
    runtime: str | None = None,
):
    tm = get_task_manager()
    tm.update_task(task_id, message="等待本地转写引擎")
    tm.checkpoint(task_id)
    try:
        run_transcribe_audio(task_id, audio_path, project_id, language, model, runtime)
    except Exception as exc:
        # A cloud timeout can occur after the provider has already processed
        # a billable chunk. Never submit it again without a new user action.
        transient = model != FUN_ASR_MODEL_ID and any(
            token in str(exc).lower()
            for token in ("timeout", "timed out", "temporarily", "connection", "连接", "503")
        )
        if not transient:
            raise
        tm.update_task(
            task_id,
            attempt=2,
            message="遇到临时错误，正在自动重试一次",
            details={"retry_reason": str(exc)},
        )
        tm.add_log(task_id, "warning", "语音转写", "临时错误，自动重试一次", detail=str(exc))
        run_transcribe_audio(task_id, audio_path, project_id, language, model, runtime)


@router.post("/projects/{project_id}/workflow")
def start_workflow(project_id: str, request: WorkflowRequest):
    db = get_db()
    row = db.execute("SELECT * FROM projects WHERE id=?", (project_id,)).fetchone()
    db.close()
    if not row:
        raise HTTPException(404, "项目不存在")
    if row["source_type"] == "youtube":
        require_youtube_feature()
    source_url = request.source_url or row["source_url"]
    video_ready = bool(row["video_path"] and os.path.isfile(row["video_path"]))
    if not video_ready and not source_url:
        raise HTTPException(400, "项目没有可处理的视频或链接")
    if not video_ready and source_url:
        source_url = validate_media_url(source_url)
    model = _resolve_model(request.model, request.language)
    _validate_model_and_language(model, request.language)
    settings = get_app_settings()
    imported = get_imported(model) if model.startswith("local:") else None
    requested_runtime = request.runtime or ("auto" if request.model == "auto" else None)
    runtime = _select_runtime(model, requested_runtime, settings, imported)
    mapping = dict(settings.get("transcription_runtime_by_model") or {})
    mapping[model] = runtime
    save_app_settings({"transcription_runtime_by_model": mapping})
    if (request.enable_clean or request.enable_translate) and not request.text_processing_consent:
        raise HTTPException(400, "请确认按设置中的服务商发送字幕文本后再启用整理或翻译")
    options = {
        key: getattr(request, key)
        for key in (
            "enable_clean",
            "enable_translate",
            "target_language",
            "clean_target_length",
            "text_processing_consent",
        )
    }
    tm = get_task_manager()
    previous = None
    if request.resume_task_id:
        original = tm.get_task(request.resume_task_id)
        if (
            not original
            or original.get("project_id") != project_id
            or original.get("status") not in ("failed", "cancelled", "partial")
        ):
            raise HTTPException(409, "这个任务当前不能重试")
        previous = original.get("details") or {}
    if tm.active_task_ids(project_id):
        raise HTTPException(409, "当前项目已有任务正在处理，请完成或取消后再开始")
    task_id = tm.create_task(project_id, "workflow")
    should_download_source = source_url if not video_ready else None
    tm.update_task(
        task_id,
        details={
            "resume_policy": "automatic_local_only",
            "resume_payload": {
                "project_id": project_id,
                "model": model,
                "language": request.language,
                "source_url": should_download_source,
                "runtime": runtime,
                "options": options,
            },
        },
    )
    tm.run_background(
        task_id,
        facade_attr("_do_workflow", _do_workflow),
        project_id,
        model,
        request.language,
        should_download_source,
        runtime,
        options,
        previous,
    )
    return {"task_id": task_id, "message": "自动字幕工作流已创建", "model": model}


_WORKFLOW_STAGE_LABELS = {
    "download": "下载素材",
    "extract_audio": "提取音频",
    "transcribe": "语音转写",
    "clean": "AI 整理",
    "translate": "AI 翻译",
}
_WORKFLOW_STAGE_WEIGHTS = {
    "download": 36.0,
    "extract_audio": 10.0,
    "transcribe": 54.0,
    "clean": 16.0,
    "translate": 16.0,
}


def _workflow_stage_ranges(
    *, needs_download: bool, enable_clean: bool, enable_translate: bool
) -> tuple[list[str], dict[str, tuple[float, float]]]:
    order: list[str] = []
    if needs_download:
        order.append("download")
    order.extend(["extract_audio", "transcribe"])
    if enable_clean:
        order.append("clean")
    if enable_translate:
        order.append("translate")
    total_weight = sum(_WORKFLOW_STAGE_WEIGHTS[key] for key in order) or 1.0
    cursor = 0.0
    ranges: dict[str, tuple[float, float]] = {}
    for index, key in enumerate(order):
        span = 100.0 - cursor if index == len(order) - 1 else (_WORKFLOW_STAGE_WEIGHTS[key] / total_weight) * 100.0
        end = min(100.0, cursor + span)
        ranges[key] = (round(cursor, 3), round(end, 3))
        cursor = end
    return order, ranges


def _pipeline_stages_payload(stage_order: list[str], stages: dict[str, str]) -> list[dict[str, str]]:
    return [
        {
            "key": key,
            "label": _WORKFLOW_STAGE_LABELS.get(key, key),
            "status": stages.get(key, "waiting"),
        }
        for key in stage_order
    ]


def _do_workflow(
    task_id: str,
    project_id: str,
    model: str,
    language: str,
    source_url: str | None,
    runtime: str,
    options: dict | None = None,
    previous: dict | None = None,
):
    tm = get_task_manager()
    options = options or {}
    previous = previous or {}
    db = get_db()
    row = db.execute(
        "SELECT source_url,video_path,audio_path,media_mode FROM projects WHERE id=?",
        (project_id,),
    ).fetchone()
    db.close()
    if not row:
        raise RuntimeError("工作流未找到项目")

    needs_download = bool(source_url and not (row["video_path"] and os.path.isfile(row["video_path"])))
    enable_clean = bool(options.get("enable_clean"))
    enable_translate = bool(options.get("enable_translate"))
    stage_order, stage_ranges = _workflow_stage_ranges(
        needs_download=needs_download,
        enable_clean=enable_clean,
        enable_translate=enable_translate,
    )
    stages = {
        "download": "waiting" if needs_download else "success",
        "extract_audio": "waiting",
        "transcribe": "waiting",
    }
    if enable_clean:
        stages["clean"] = "waiting"
    if enable_translate:
        stages["translate"] = "waiting"

    if needs_download:
        d_start, d_end = stage_ranges["download"]
        stages["download"] = "running"
        tm.update_task(
            task_id,
            step="download",
            progress=d_start,
            details={"stages": dict(stages), "pipeline_stages": _pipeline_stages_payload(stage_order, stages)},
        )
        with tm.progress_scope(task_id, d_start, d_end):
            with tm.resource_slot(task_id, "io"):
                facade_attr("_do_download", _do_download)(
                    task_id,
                    project_id,
                    source_url,
                    progress_start=2,
                    progress_end=100,
                    completed_progress=100,
                )
        tm.update_task(task_id, progress=d_end)
    stages["download"] = "success"
    db = get_db()
    row = db.execute(
        "SELECT video_path,audio_path FROM projects WHERE id=?",
        (project_id,),
    ).fetchone()
    db.close()
    if not row or not row["video_path"] or not os.path.isfile(row["video_path"]):
        raise RuntimeError("工作流未找到可用视频")
    # Always validate source, track, range and output signatures. The extractor
    # returns immediately for a valid cache; mere file existence is insufficient.
    a_start, a_end = stage_ranges["extract_audio"]
    stages["extract_audio"] = "running"
    tm.update_task(
        task_id,
        step="extract_audio",
        progress=a_start,
        details={"stages": dict(stages), "pipeline_stages": _pipeline_stages_payload(stage_order, stages)},
    )
    with tm.progress_scope(task_id, a_start, a_end):
        facade_attr("_do_extract_audio", _do_extract_audio)(
            task_id, project_id, row["video_path"], progress_start=0, progress_end=100
        )
    tm.update_task(task_id, progress=a_end)
    stages["extract_audio"] = "success"

    db = get_db()
    prepared = dict(
        db.execute(
            "SELECT audio_path,audio_track_index,range_start,range_end,edit_revision "
            "FROM projects WHERE id=?",
            (project_id,),
        ).fetchone()
    )
    db.close()
    audio_path = prepared["audio_path"]
    stat = os.stat(audio_path)
    identity = [
        audio_path,
        stat.st_size,
        stat.st_mtime_ns,
        prepared["audio_track_index"],
        prepared["range_start"],
        prepared["range_end"],
        model,
        language,
        runtime,
    ]
    prior_stages = previous.get("stages") or {}
    reuse = (
        previous.get("preparation_identity") == identity
        and prior_stages.get("transcribe") == "success"
    )
    if reuse and previous.get("result_revision") != prepared["edit_revision"]:
        raise RuntimeError("字幕在上次任务后已经修改，请从任务面板单独运行所需的整理或翻译步骤")
    tm.update_task(task_id, details={"preparation_identity": identity})
    t_start, t_end = stage_ranges["transcribe"]
    if not reuse:
        stages["transcribe"] = "running"
        tm.update_task(
            task_id,
            step="transcribe",
            progress=t_start,
            details={
                "stages": dict(stages),
                "pipeline_stages": _pipeline_stages_payload(stage_order, stages),
                "resolved_model": model,
            },
        )
        with tm.progress_scope(task_id, t_start, t_end):
            facade_attr("_do_transcribe", _do_transcribe)(
                task_id, project_id, audio_path, language, model, runtime
            )
    stages["transcribe"] = "success"
    tm.update_task(task_id, progress=t_end)

    def save_stage_state():
        conn = get_db()
        revision = conn.execute(
            "SELECT edit_revision FROM projects WHERE id=?", (project_id,)
        ).fetchone()[0]
        conn.close()
        tm.update_task(
            task_id,
            details={
                "stages": dict(stages),
                "pipeline_stages": _pipeline_stages_payload(stage_order, stages),
                "result_revision": revision,
            },
        )

    save_stage_state()
    candidate = bool(((tm.get_task(task_id) or {}).get("details") or {}).get("candidate_ready"))
    if candidate:
        tm.update_task(
            task_id,
            step="workflow_done",
            progress=100,
            message="新转写候选已生成；比较并采用后可继续整理和翻译",
            details={"stages": dict(stages), "pipeline_stages": _pipeline_stages_payload(stage_order, stages)},
        )
        return
    for stage in ("clean", "translate"):
        if not options.get("enable_" + stage):
            continue
        if not options.get("text_processing_consent"):
            raise RuntimeError("整理和翻译需要明确确认字幕文本处理")
        s_start, s_end = stage_ranges[stage]
        if reuse and prior_stages.get(stage) == "success":
            stages[stage] = "success"
            tm.update_task(task_id, progress=s_end)
            continue
        stages[stage] = "running"
        tm.update_task(
            task_id,
            step=stage,
            progress=s_start,
            details={"stages": dict(stages), "pipeline_stages": _pipeline_stages_payload(stage_order, stages)},
        )
        try:
            with tm.progress_scope(task_id, s_start, s_end):
                with tm.resource_slot(task_id, "network_ai"):
                    if stage == "clean":
                        facade_attr("_do_clean", _do_clean)(
                            task_id, project_id, int(options.get("clean_target_length", 42))
                        )
                    else:
                        facade_attr("_do_translate", _do_translate)(
                            task_id, project_id, options.get("target_language") or "zh"
                        )
            if (tm.get_task(task_id) or {}).get("status") == "partial":
                stages[stage] = "partial"
                save_stage_state()
                return
            stages[stage] = "success"
            tm.update_task(task_id, progress=s_end)
        except Exception:
            stages[stage] = "failed"
            raise
        finally:
            save_stage_state()
    tm.update_task(
        task_id,
        step="workflow_done",
        progress=100,
        message="字幕流程已完成，可以开始校对和导出",
        details={"stages": dict(stages), "pipeline_stages": _pipeline_stages_payload(stage_order, stages)},
    )


@router.post("/projects/{project_id}/transcribe/retry")
def retry_transcription(project_id: str, request: TranscriptionRetryRequest):
    """Explicit retry/fallback confirmation endpoint used by the recovery UI."""
    model = _resolve_model(request.model, request.language)
    _validate_model_and_language(model, request.language)
    db = get_db()
    row = db.execute("SELECT audio_path FROM projects WHERE id=?", (project_id,)).fetchone()
    db.close()
    if not row:
        raise HTTPException(404, "项目不存在")
    preflight = _audio_preflight(row["audio_path"])
    if not preflight["ok"]:
        raise HTTPException(400, f"{preflight['error_code']}: {preflight['message']}")
    settings = get_app_settings()
    imported = get_imported(model) if model.startswith("local:") else None
    requested_runtime = request.runtime or ("auto" if request.model == "auto" else None)
    runtime = _select_runtime(model, requested_runtime, settings, imported)
    tm = get_task_manager()
    task_id = tm.create_task(project_id, "transcribe", resource_class="workflow")
    tm.update_task(
        task_id,
        details={"model_id": model, "runtime": runtime, "language": request.language},
    )
    tm.run_background(
        task_id,
        _do_prepared_transcription,
        project_id,
        row["audio_path"],
        request.language,
        model,
        runtime,
    )
    return {"task_id": task_id, "message": "转写重试任务已创建", "model": model}


async def _json_body_dict(request: Request) -> dict:
    content_type = (request.headers.get("content-type") or "").lower()
    if "application/json" not in content_type:
        return {}
    try:
        payload = await request.json()
    except Exception:
        return {}
    return payload if isinstance(payload, dict) else {}


def _normalize_target_language(value: Optional[str], fallback: str = "zh") -> str:
    cleaned = (value or "").strip()
    if not cleaned or cleaned.lower() == "none":
        fb = (fallback or "zh").strip()
        return fb if fb and fb.lower() != "none" else "zh"
    return cleaned


@router.post("/projects/{project_id}/clean")
async def start_clean(
    project_id: str,
    request: Request,
    target_length: int = Form(42),
    provider_id: Optional[str] = Form(None),
    model: Optional[str] = Form(None),
):
    """开始 AI 整理字幕（后台任务，兼容 Form 与 JSON 请求体）"""
    body = await _json_body_dict(request)
    if "target_length" in body and body["target_length"] is not None:
        try:
            target_length = int(body["target_length"])
        except (TypeError, ValueError) as exc:
            raise HTTPException(400, "target_length 必须为整数") from exc
    if body.get("provider_id"):
        provider_id = str(body["provider_id"])
    if body.get("model"):
        model = str(body["model"])
    db = get_db()
    row = db.execute("SELECT * FROM projects WHERE id = ?", (project_id,)).fetchone()
    db.close()

    if not row:
        raise HTTPException(404, "项目不存在")

    if target_length < 16 or target_length > 100:
        raise HTTPException(400, "目标单句长度必须在 16 到 100 个字符之间")
    db = get_db()
    existing = db.execute(
        "SELECT id FROM tasks WHERE project_id=? AND type='clean' "
        "AND status IN ('pending','running','paused') ORDER BY created_at DESC LIMIT 1",
        (project_id,),
    ).fetchone()
    db.close()
    if existing:
        return {"task_id": existing["id"], "message": "AI 整理已在运行", "existing": True}
    tm = get_task_manager()
    task_id = tm.create_task(project_id, "clean")
    tm.update_task(
        task_id,
        details={
            "target_length": target_length,
            "provider_id": provider_id,
            "model": model,
        },
    )
    tm.run_background(
        task_id, facade_attr("_do_clean", _do_clean), project_id, target_length, provider_id, model
    )
    return {"task_id": task_id, "message": "AI 整理任务已创建"}


def _do_clean(
    task_id: str,
    project_id: str,
    target_length: int,
    provider_id: str | None = None,
    model: str | None = None,
):
    clean_subtitles(task_id, project_id, target_length, provider_id, model)


@router.post("/projects/{project_id}/clean/undo")
def undo_clean(project_id: str):
    """撤销最近一次 AI 句子重组。"""
    db = get_db()
    exists = db.execute("SELECT 1 FROM projects WHERE id = ?", (project_id,)).fetchone()
    db.close()
    if not exists:
        raise HTTPException(404, "项目不存在")
    try:
        restored = undo_last_clean(project_id)
    except ValueError as exc:
        raise HTTPException(404, str(exc)) from exc
    return {"message": f"已恢复 {restored} 条整理前字幕", "segments_count": restored}


@router.post("/projects/{project_id}/translate")
async def start_translate(
    project_id: str,
    request: Request,
    target_language: str = Form("zh"),
    provider_id: Optional[str] = Form(None),
    model: Optional[str] = Form(None),
):
    """开始 AI 翻译字幕（后台任务，兼容 Form 与 JSON 请求体）"""
    body = await _json_body_dict(request)
    raw_target = body.get("target_language") if "target_language" in body else target_language
    target_language = _normalize_target_language(
        str(raw_target) if raw_target is not None else None,
        fallback="zh",
    )
    if body.get("provider_id"):
        provider_id = str(body["provider_id"])
    if body.get("model"):
        model = str(body["model"])
    db = get_db()
    row = db.execute("SELECT * FROM projects WHERE id = ?", (project_id,)).fetchone()
    db.close()

    if not row:
        raise HTTPException(404, "项目不存在")

    db = get_db()
    db.execute(
        "UPDATE projects SET target_language = ?, updated_at = ? WHERE id = ?",
        (target_language, time.strftime("%Y-%m-%d %H:%M:%S"), project_id),
    )
    db.commit()
    db.close()

    tm = get_task_manager()
    task_id = tm.create_task(project_id, "translate")
    tm.update_task(
        task_id,
        details={
            "target_language": target_language,
            "provider_id": provider_id,
            "model": model,
        },
    )
    tm.run_background(
        task_id,
        facade_attr("_do_translate", _do_translate),
        project_id,
        target_language,
        provider_id,
        model,
    )
    return {"task_id": task_id, "message": "AI 翻译任务已创建"}


def _do_translate(
    task_id: str,
    project_id: str,
    target_language: str,
    provider_id: str | None = None,
    model: str | None = None,
):
    translate_subtitles(task_id, project_id, target_language, provider_id, model)
