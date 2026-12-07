"""
字幕工厂 - FastAPI 应用主入口
"""

import logging
import os
import sys
import threading
from contextlib import asynccontextmanager
from logging.handlers import RotatingFileHandler
from pathlib import Path

from fastapi import Depends, FastAPI, HTTPException, Request
from fastapi.exception_handlers import http_exception_handler
from fastapi.exceptions import RequestValidationError
from fastapi.middleware.cors import CORSMiddleware
from fastapi.responses import JSONResponse

# 将项目根加入 sys.path
sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

from .models.database import init_db, mark_interrupted_tasks
from .services.backups import apply_pending_restore, scheduled_backup
from .utils.config import DATA_DIR, LOGS_DIR, is_frozen_app

# Restore before importing route modules: a route must never open SQLite and
# then watch the database file get replaced underneath its connection.
applied_restore = apply_pending_restore()

from .api import (
    batches,
    clips,
    content,
    editor,
    maintenance,
    media,
    ocr,
    packages,
    projects,
    quality,
    search,
    settings,
    speakers,
    tasks,
    templates,
    terminology,
    watch_folders,
)
from .security import ALLOWED_ORIGINS, require_local_origin
from .services.distribution import (
    DistributionPolicyError,
    distribution_capabilities,
    require_project_distribution,
)
from .services.playlist_batches import recover_playlist_batches
from .services.watch_runtime import resume_interrupted_workflows, watch_loop
from .utils.task_manager import TaskCreationBlocked, task_manager
from .version import VERSION

# ── 日志配置（轮转：单文件 5 MiB，保留 5 份历史） ──
os.makedirs(LOGS_DIR, exist_ok=True)
logging.basicConfig(
    level=logging.INFO,
    format="%(asctime)s [%(name)s] %(levelname)s: %(message)s",
    handlers=[
        RotatingFileHandler(
            LOGS_DIR / "app.log", maxBytes=5 * 1024 * 1024, backupCount=5, encoding="utf-8",
        ),
        logging.StreamHandler(),
    ],
)
logger = logging.getLogger(__name__)

# 发布版（冻结 sidecar）不对外暴露交互式 API 文档；开发模式保留 /docs 与 /redoc。
DOCS_ENABLED = not is_frozen_app()

# ── 初始化数据库 ──
init_db()
interrupted_tasks = mark_interrupted_tasks()
if applied_restore:
    logger.info("已在启动前恢复数据库备份：%s", applied_restore.get("source_name"))
try:
    scheduled_backup()
except Exception:
    logger.exception("自动数据库备份失败")

# ── 运行期服务 ──
@asynccontextmanager
async def lifespan(application: FastAPI):
    resume_interrupted_workflows(interrupted_tasks)
    capabilities = distribution_capabilities()
    # This is local database reconciliation, not a YouTube network action.
    # Run it in every distribution so legacy rows cannot remain falsely live
    # after a direct-build database is opened by the App Store build.
    recover_playlist_batches(interrupted_tasks)
    stop_event = None
    worker = None
    # Warm up the default Core ML ASR daemon asynchronously in production launches
    # without delaying API readiness or sidecar startup health checks.
    if not os.getenv("PYTEST_CURRENT_TEST"):
        def _prewarm_asr():
            try:
                from .services.parakeet_transcriber.coreml import prewarm_coreml_runtime

                prewarm_coreml_runtime()
            except Exception:
                logger.debug("异步预热转写引擎失败", exc_info=True)

        threading.Thread(
            target=_prewarm_asr, name="prewarm-asr", daemon=True
        ).start()
    if capabilities.filesystem_automation:
        stop_event = threading.Event()
        worker = threading.Thread(
            target=watch_loop,
            args=(stop_event,),
            name="watch-folders",
            daemon=True,
        )
        worker.start()
        application.state.watch_stop_event = stop_event
        application.state.watch_worker = worker
    try:
        yield
    finally:
        if stop_event is not None and worker is not None:
            stop_event.set()
            worker.join(timeout=2)


# ── 创建 FastAPI 应用 ──
app = FastAPI(
    title="字幕工厂 API",
    description="YouTube 视频转写字幕桌面软件的 API 服务",
    version=VERSION,
    lifespan=lifespan,
    openapi_url="/openapi.json" if DOCS_ENABLED else None,
    docs_url="/docs" if DOCS_ENABLED else None,
    redoc_url="/redoc" if DOCS_ENABLED else None,
)

# ── 仅允许桌面 WebView 与本地开发前端访问 ──
app.add_middleware(
    CORSMiddleware,
    allow_origins=list(ALLOWED_ORIGINS),
    allow_credentials=False,
    allow_methods=["*"],
    allow_headers=["*"],
)


@app.middleware("http")
async def block_writes_during_database_restore(request: Request, call_next):
    mutating = request.method.upper() not in {"GET", "HEAD", "OPTIONS"}
    restore_request = request.url.path == "/api/maintenance/backups/restore"
    if not mutating or restore_request:
        return await call_next(request)
    if not task_manager.begin_api_mutation():
        return JSONResponse(status_code=409, content={"error": {
            "code": "DATABASE_RESTORE_PENDING",
            "message": "数据库恢复已排队，暂时不能继续修改数据",
            "suggestion": "请等待 App 完成安全重启",
            "details": {},
            "recoverable": True,
        }})
    try:
        return await call_next(request)
    finally:
        task_manager.end_api_mutation()


# Reject requests originating from unrelated websites.
app.middleware("http")(require_local_origin)


@app.exception_handler(HTTPException)
async def structured_http_error(request: Request, exc: HTTPException):
    if isinstance(exc.detail, dict) and "code" in exc.detail:
        error = {
            "code": exc.detail.get("code"),
            "message": exc.detail.get("message") or "请求失败",
            "suggestion": exc.detail.get("suggestion") or "",
            "details": exc.detail.get("details") or {},
            "recoverable": bool(exc.detail.get("recoverable", exc.status_code < 500)),
            "available_actions": exc.detail.get("available_actions") or [],
        }
        return JSONResponse(
            content={"error": error, "detail": exc.detail},
            status_code=exc.status_code,
            headers=exc.headers,
        )
    if request.url.path.startswith("/api"):
        error = {
            "code": f"HTTP_{exc.status_code}",
            "message": str(exc.detail),
            "suggestion": "",
            "details": {},
            "recoverable": exc.status_code < 500,
        }
        return JSONResponse(
            content={"error": error, "detail": exc.detail},
            status_code=exc.status_code,
            headers=exc.headers,
        )
    return await http_exception_handler(request, exc)


@app.exception_handler(RequestValidationError)
async def structured_validation_error(request: Request, exc: RequestValidationError):
    return JSONResponse(status_code=422, content={"error": {
        "code": "REQUEST_VALIDATION_FAILED", "message": "请求参数无效",
        "suggestion": "请检查输入内容后重试", "details": {"errors": exc.errors()},
        "recoverable": True,
    }})


@app.exception_handler(DistributionPolicyError)
async def distribution_policy_error(
    request: Request, exc: DistributionPolicyError,
):
    return JSONResponse(status_code=403, content={"error": {
        "code": exc.error_code,
        "message": str(exc),
        "suggestion": exc.suggestion,
        "details": {"feature": exc.feature},
        "recoverable": exc.recoverable,
        "available_actions": exc.available_actions,
    }})


@app.exception_handler(TaskCreationBlocked)
async def task_creation_blocked(request: Request, exc: TaskCreationBlocked):
    del request
    return JSONResponse(status_code=409, content={"error": {
        "code": exc.error_code,
        "message": str(exc),
        "suggestion": "请等待 App 完成恢复并重新启动",
        "details": {},
        "recoverable": True,
    }})


@app.exception_handler(Exception)
async def structured_unexpected_error(request: Request, exc: Exception):
    logger.exception("未处理的 API 错误: %s", request.url.path, exc_info=exc)
    if request.url.path.startswith("/api"):
        return JSONResponse(status_code=500, content={"error": {
            "code": "INTERNAL_ERROR", "message": "本地引擎处理失败",
            "suggestion": "请稍后重试；若问题持续，请重启应用后再次尝试", "details": {},
            "recoverable": True,
        }})
    raise exc

# ── 注册路由 ──
project_distribution_dependency = [Depends(require_project_distribution)]
app.include_router(projects.router, dependencies=project_distribution_dependency)
app.include_router(tasks.router, dependencies=project_distribution_dependency)
app.include_router(settings.router)
app.include_router(editor.router, dependencies=project_distribution_dependency)
app.include_router(media.router, dependencies=project_distribution_dependency)
app.include_router(quality.router, dependencies=project_distribution_dependency)
app.include_router(terminology.router)
app.include_router(maintenance.router)
app.include_router(packages.router, dependencies=project_distribution_dependency)
app.include_router(templates.router, dependencies=project_distribution_dependency)
app.include_router(watch_folders.router)
app.include_router(batches.router)
app.include_router(speakers.router, dependencies=project_distribution_dependency)
app.include_router(ocr.router, dependencies=project_distribution_dependency)
app.include_router(search.router, dependencies=project_distribution_dependency)
app.include_router(content.router, dependencies=project_distribution_dependency)
app.include_router(clips.router, dependencies=project_distribution_dependency)


# ── 根路径 / 健康检查 ──
@app.get("/")
def root():
    payload: dict[str, object] = {
        "name": "字幕工厂 API",
        "version": VERSION,
        "distribution": distribution_capabilities().as_dict(),
    }
    if app.docs_url:
        payload["docs"] = app.docs_url
    return payload

@app.get("/api/health")
def health_check():
    """健康检查接口（用于 start-desktop.sh 和前端检测后端状态）"""
    return {
        "status": "ok",
        "service": "subtitle-factory-backend",
        "version": VERSION,
        "distribution": distribution_capabilities().as_dict(),
        "runtime": settings.get_runtime_health(),
    }


# ── 启动提醒 ──
logger.info("=" * 50)
logger.info("字幕工厂 API 启动")
logger.info(f"数据目录: {DATA_DIR}")
if DOCS_ENABLED:
    logger.info("文档地址: http://127.0.0.1:%s/docs", os.getenv("SUBTITLE_FACTORY_PORT", "8000"))
else:
    logger.info("交互式 API 文档已在发布版禁用")
logger.info("=" * 50)
