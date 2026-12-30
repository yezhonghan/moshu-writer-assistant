import asyncio
from contextlib import asynccontextmanager
import logging
from pathlib import Path
import re
import sys
import time
from fastapi import FastAPI, Request, Response
from fastapi.middleware.cors import CORSMiddleware
from fastapi.middleware.gzip import GZipMiddleware
from fastapi.responses import FileResponse
from fastapi.staticfiles import StaticFiles

from .database import init_db
from .routers import projects, rag, settings, tasks, trends, writer

logger = logging.getLogger(__name__)


async def _daily_category_sync_loop() -> None:
    """Background daily scheduler: sync Qidian & Fanqie rank categories if cache > 24h old."""
    await asyncio.sleep(25)
    while True:
        try:
            from .services.trend_deconstruct_service import maybe_sync_categories_daily

            await maybe_sync_categories_daily()
        except asyncio.CancelledError:
            break
        except Exception:
            logger.warning("Daily category sync failed", exc_info=True)
        try:
            await asyncio.sleep(6 * 3600)
        except asyncio.CancelledError:
            break


async def _warmup_browser_on_startup() -> None:
    """Clean stale temp browser profiles, pre-initialize warm headless browser daemon & prewarm Qidian WAF cookie."""
    if "unittest" in sys.modules or "pytest" in sys.modules:
        return
    await asyncio.sleep(0.4)
    try:
        from .services.browser_fetch_service import cleanup_stale_browser_profiles, warmup_browser_async

        await asyncio.to_thread(cleanup_stale_browser_profiles)
        await warmup_browser_async()
        # Pre-solve Qidian WAF cookie & Fanqie ttwid cookie in background so first rank/search hits warm session
        from .services.rank_crawler_service import (
            prewarm_fanqie_session_cookie,
            prewarm_qidian_session_cookie,
        )

        await prewarm_qidian_session_cookie()
        await prewarm_fanqie_session_cookie()
    except asyncio.CancelledError:
        return
    except Exception:
        logger.warning("Browser warmup on startup failed", exc_info=True)


def _warmup_sqlite_cache() -> None:
    try:
        from .database import db_session
        with db_session() as conn:
            conn.execute('SELECT id, title FROM projects ORDER BY updated_at DESC LIMIT 10').fetchall()
            conn.execute('SELECT id, platform FROM rank_lists ORDER BY id DESC LIMIT 20').fetchall()
            conn.execute('SELECT list_id, COUNT(*) FROM rank_items WHERE list_id IN (SELECT id FROM rank_lists ORDER BY id DESC LIMIT 20) GROUP BY list_id').fetchall()
            conn.execute('SELECT id, status FROM book_deconstruct_reports ORDER BY updated_at DESC LIMIT 50').fetchall()
    except Exception:
        pass


@asynccontextmanager
async def lifespan(app: FastAPI):
    init_db()
    try:
        from .services.system_log_service import install_system_log_handler

        install_system_log_handler()
    except Exception:
        logger.warning("Failed to install system log handler", exc_info=True)
    try:
        loop = asyncio.get_running_loop()
        prev_handler = loop.get_exception_handler()

        def _ignore_proactor_disconnect(ev_loop, context):
            exc = context.get("exception")
            msg = str(context.get("message") or "")
            handle_str = str(context.get("handle") or "")
            if (
                isinstance(exc, ConnectionResetError)
                and getattr(exc, "winerror", None) == 10054
                and ("_call_connection_lost" in msg or "_call_connection_lost" in handle_str)
            ):
                return
            if prev_handler is not None:
                prev_handler(ev_loop, context)
            else:
                ev_loop.default_exception_handler(context)

        loop.set_exception_handler(_ignore_proactor_disconnect)
    except Exception:
        logger.warning("Failed to install proactor disconnect filter", exc_info=True)
    try:
        from .services.task_manager import mark_stale_tasks_on_startup

        mark_stale_tasks_on_startup()
    except Exception:
        logger.warning("Failed to mark stale tasks on startup", exc_info=True)
    try:
        # P2-5: 服务重启后内存态 TREND_JOBS 丢失，从 SQLite 任务表重建中断的拆书任务，
        # 避免任务列表有记录但 /jobs/{id} 返回 404 的前后端不一致。
        from .services.trend_deconstruct_service import rehydrate_trend_jobs_from_task_store

        rehydrate_trend_jobs_from_task_store()
    except Exception:
        logger.warning("Failed to rehydrate trend jobs from task store", exc_info=True)
    try:
        from .services.llm_service import load_settings
        from .services.pg_sync_service import init_pg_schema

        cfg = load_settings()
        if cfg.get("pg_dsn", "").strip():
            init_pg_schema(cfg["pg_dsn"])
    except Exception:
        logger.warning("Failed to initialize PostgreSQL schema on startup", exc_info=True)
    from .services.cloud_sync_service import auto_pull_from_cloud_on_startup

    startup_cloud_pull_task = asyncio.create_task(auto_pull_from_cloud_on_startup(timeout_sec=15.0))
    import threading
    threading.Thread(target=_warmup_sqlite_cache, daemon=True, name="sqlite-warmup").start()
    warmup_task = asyncio.create_task(_warmup_browser_on_startup())
    sync_task = asyncio.create_task(_daily_category_sync_loop())
    from .services.book_drought_service import (
        drought_square_cloud_sync_loop,
        drought_square_polling_loop,
        flush_drought_cloud_sync_on_shutdown,
    )

    drought_task = asyncio.create_task(drought_square_polling_loop())
    drought_cloud_task = asyncio.create_task(drought_square_cloud_sync_loop())
    from .services.market_intel_service import core_rank_auto_scan_loop

    rank_auto_scan_task = asyncio.create_task(core_rank_auto_scan_loop())
    try:
        yield
    finally:
        startup_cloud_pull_task.cancel()
        warmup_task.cancel()
        sync_task.cancel()
        drought_task.cancel()
        drought_cloud_task.cancel()
        rank_auto_scan_task.cancel()
        for t in (
            startup_cloud_pull_task,
            warmup_task,
            sync_task,
            drought_task,
            drought_cloud_task,
            rank_auto_scan_task,
        ):
            try:
                await t
            except asyncio.CancelledError:
                pass
            except Exception:
                logger.warning("Background task %s raised during shutdown", t.get_name(), exc_info=True)
        try:
            await flush_drought_cloud_sync_on_shutdown(timeout_sec=8.0)
        except Exception:
            logger.warning("Failed to flush drought cloud sync on shutdown", exc_info=True)
        try:
            from .services.cloud_sync_service import auto_push_to_cloud_on_shutdown

            await auto_push_to_cloud_on_shutdown(timeout_sec=15.0)
        except Exception:
            logger.warning("Failed to auto-push to cloud on shutdown", exc_info=True)
        try:
            from .services.task_manager import cancel_all_background_tasks

            await cancel_all_background_tasks(timeout_sec=2.5)
        except Exception:
            logger.warning("Failed to cancel all background tasks on shutdown", exc_info=True)
        try:
            from .services.browser_fetch_service import shutdown_browser_daemon

            shutdown_browser_daemon()
        except Exception:
            logger.warning("Failed to shut down browser daemon", exc_info=True)
        try:
            from .services.outbound_service import close_outbound_clients

            await close_outbound_clients()
        except Exception:
            logger.warning("Failed to close outbound HTTP clients", exc_info=True)
        try:
            from .services.llm_service import close_llm_clients

            await close_llm_clients()
        except Exception:
            logger.warning("Failed to close LLM clients", exc_info=True)


app = FastAPI(
    title="墨枢作家助手 API",
    version="1.0.0",
    lifespan=lifespan,
)

# Security hardening (V4.0): restrict CORS strictly to loopback / local LAN origins instead of wildcard `*`
_TRUSTED_ORIGIN_RE = re.compile(
    r"^https?://(localhost|127\.0\.0\.1|\[::1\]|192\.168\.\d{1,3}\.\d{1,3}|10\.\d{1,3}\.\d{1,3}\.\d{1,3})(:\d+)?$|^null$"
)

app.add_middleware(GZipMiddleware, minimum_size=512)

app.add_middleware(
    CORSMiddleware,
    allow_origin_regex=_TRUSTED_ORIGIN_RE.pattern,
    allow_credentials=True,
    allow_methods=["GET", "POST", "PUT", "DELETE", "OPTIONS"],
    allow_headers=["*"],
)


@app.middleware("http")
async def add_private_network_header(request: Request, call_next):
    origin = request.headers.get("origin", "")
    is_trusted = not origin or bool(_TRUSTED_ORIGIN_RE.match(origin))
    if request.method == "OPTIONS":
        if not is_trusted:
            return Response(status_code=403)
        resp = Response(status_code=204)
        if origin:
            resp.headers["Access-Control-Allow-Origin"] = origin
            resp.headers["Vary"] = "Origin"
        resp.headers["Access-Control-Allow-Methods"] = "GET, POST, PUT, DELETE, OPTIONS"
        resp.headers["Access-Control-Allow-Headers"] = request.headers.get("access-control-request-headers", "*")
        resp.headers["Access-Control-Allow-Private-Network"] = "true"
        return resp
    if origin and not is_trusted and request.url.path.startswith("/api/"):
        return Response(
            content='{"detail":"Blocked untrusted cross-origin request to local API"}',
            status_code=403,
            media_type="application/json",
        )
    t0 = time.perf_counter()
    slow_flag_token = None
    try:
        from .services.system_log_service import reset_request_slow_log_flag

        slow_flag_token = reset_request_slow_log_flag()
    except Exception:
        logger.debug("Failed to reset request slow log flag", exc_info=True)
        slow_flag_token = None
    try:
        response = await call_next(request)
    except Exception as exc:
        try:
            from .services.system_log_service import record_system_log

            record_system_log(
                f"未捕获 API 异常 {request.method} {request.url.path}: {exc}",
                level="ERROR",
                category="api_error",
                source="fastapi.middleware",
                exc=exc,
                context={
                    "method": request.method,
                    "path": request.url.path,
                    "query": str(request.url.query or "")[:400],
                    "elapsed_ms": round((time.perf_counter() - t0) * 1000, 1),
                },
            )
        except Exception:
            logger.debug("Failed to record uncaught API exception in system log", exc_info=True)
        if slow_flag_token is not None:
            try:
                from .services.system_log_service import restore_request_slow_log_flag

                restore_request_slow_log_flag(slow_flag_token)
            except Exception:
                logger.debug("Failed to restore request slow log flag", exc_info=True)
        raise
    elapsed_ms = round((time.perf_counter() - t0) * 1000, 1)
    try:
        if (
            request.url.path.startswith("/api/")
            and not request.url.path.startswith("/api/settings/logs")
            and response.status_code >= 500
        ):
            try:
                from .services.system_log_service import record_system_log

                record_system_log(
                    f"API 服务端错误 HTTP {response.status_code}: {request.method} {request.url.path}",
                    level="ERROR",
                    category="api_error",
                    source="fastapi.http",
                    context={
                        "status_code": response.status_code,
                        "method": request.method,
                        "path": request.url.path,
                        "query": str(request.url.query or "")[:400],
                        "elapsed_ms": elapsed_ms,
                    },
                )
            except Exception:
                logger.debug("Failed to record HTTP 500 error in system log", exc_info=True)
        elif elapsed_ms >= 1000.0 and request.url.path.startswith("/api/"):
            try:
                from .services.system_log_service import (
                    is_slow_log_excluded_path,
                    record_system_log,
                    was_request_slow_log_recorded,
                )

                if not is_slow_log_excluded_path(request.url.path) and not was_request_slow_log_recorded():
                    record_system_log(
                        f"慢请求耗时 {elapsed_ms:.1f} ms: {request.method} {request.url.path} (HTTP {response.status_code})",
                        level="SLOW",
                        category="slow_request",
                        source="fastapi.slow_request",
                        context={
                            "elapsed_ms": elapsed_ms,
                            "status_code": response.status_code,
                            "method": request.method,
                            "path": request.url.path,
                            "query": str(request.url.query or "")[:400],
                        },
                    )
            except Exception:
                logger.debug("Failed to record slow request in system log", exc_info=True)
    finally:
        if slow_flag_token is not None:
            try:
                from .services.system_log_service import restore_request_slow_log_flag

                restore_request_slow_log_flag(slow_flag_token)
            except Exception:
                logger.debug("Failed to restore request slow log flag", exc_info=True)
    if origin and is_trusted:
        response.headers["Access-Control-Allow-Private-Network"] = "true"
    return response

app.include_router(settings.router)
app.include_router(projects.router)
app.include_router(rag.router)
app.include_router(writer.router)
app.include_router(trends.router)
app.include_router(tasks.router)


@app.get("/api/health")
def health():
    return {"status": "ok"}


def _resolve_frontend_dist() -> Path:
    if getattr(sys, "frozen", False) and hasattr(sys, "_MEIPASS"):
        candidate = Path(sys._MEIPASS) / "frontend_dist"
        if candidate.exists():
            return candidate
    return Path(__file__).resolve().parents[2] / "frontend" / "dist"


_DIST_DIR = _resolve_frontend_dist()
if _DIST_DIR.exists():
    _ASSETS_DIR = _DIST_DIR / "assets"
    if _ASSETS_DIR.exists():
        app.mount("/assets", StaticFiles(directory=str(_ASSETS_DIR)), name="assets")

    @app.get("/{full_path:path}")
    def serve_spa(full_path: str):
        target = _DIST_DIR / full_path
        if full_path and target.exists() and target.is_file():
            return FileResponse(str(target))
        return FileResponse(str(_DIST_DIR / "index.html"))
