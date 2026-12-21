"""System Diagnostic Logging Service (系统错误与解析异常日志引擎).

Features:
1. Automatic capture of all Python `logging` WARNING/ERROR/CRITICAL records across the app
   via `install_system_log_handler()`.
2. Explicit structured logging helper `record_system_log(...)` for HTTP errors, HTML/JSON/PUA
   parsing anomalies, crawler failures, LLM failures, and frontend JS runtime crashes.
3. Automatic secret redaction (API keys, Bearer tokens, Cookies, PostgreSQL DSN passwords)
   before persisting or exporting so logs can be safely shared for debugging.
4. Dual durability: SQLite `system_logs` table (auto-pruned to latest 2000 rows) + rolling
   JSONL file under `data/logs/system_errors.jsonl` (rotated at 5 MB).
5. One-click diagnostic export in Markdown (AI/developer analysis report), JSON, or plain `.log`.
"""

from __future__ import annotations

import contextvars
from datetime import datetime, timedelta
import json
import logging
import os
from pathlib import Path
import platform
import re
import sys
import threading
import traceback
from typing import Any, Dict, List, Optional, Tuple

from .. import config as _app_config
from ..database import db_session

_INITIAL_DATA_DIR = _app_config.DATA_DIR
LOG_DIR = _INITIAL_DATA_DIR / "logs"
LOG_FILE_PATH = LOG_DIR / "system_errors.jsonl"
MAX_DB_LOG_ROWS = 2000
MAX_FILE_BYTES = 5 * 1024 * 1024  # 5 MB per file (1 backup rotation)


def _effective_log_paths() -> Tuple[Path, Path]:
    """Resolve log directory and JSONL path dynamically unless explicitly overridden."""
    if LOG_FILE_PATH != (_INITIAL_DATA_DIR / "logs" / "system_errors.jsonl"):
        return LOG_FILE_PATH.parent, LOG_FILE_PATH
    if LOG_DIR != (_INITIAL_DATA_DIR / "logs"):
        return LOG_DIR, LOG_DIR / "system_errors.jsonl"
    log_dir = Path(_app_config.DATA_DIR) / "logs"
    return log_dir, log_dir / "system_errors.jsonl"

_WRITE_LOCK = threading.Lock()
_REENTRY_GUARD = threading.local()
_HANDLER_INSTALLED = False
# Use a mutable dict box inside ContextVar so Starlette BaseHTTPMiddleware's child task
# (which shallow-copies the Context) shares the same flag with the parent middleware frame.
_REQUEST_SLOW_LOG_STATE: contextvars.ContextVar[Optional[Dict[str, bool]]] = contextvars.ContextVar(
    "moshu_request_slow_log_state", default=None
)


def reset_request_slow_log_flag() -> contextvars.Token:
    """Reset per-request slow-log dedup box at HTTP middleware entry."""
    return _REQUEST_SLOW_LOG_STATE.set({"recorded": False})


def restore_request_slow_log_flag(token: contextvars.Token) -> None:
    try:
        _REQUEST_SLOW_LOG_STATE.reset(token)
    except Exception:
        pass


def mark_request_slow_log_recorded() -> None:
    try:
        box = _REQUEST_SLOW_LOG_STATE.get()
        if box is not None:
            box["recorded"] = True
        else:
            _REQUEST_SLOW_LOG_STATE.set({"recorded": True})
    except Exception:
        pass


def was_request_slow_log_recorded() -> bool:
    try:
        box = _REQUEST_SLOW_LOG_STATE.get()
        return bool(box and box.get("recorded"))
    except Exception:
        return False

# Secret redaction patterns so exported diagnostic logs never leak credentials
_REDACT_PATTERNS: Tuple[Tuple[re.Pattern, str], ...] = (
    (re.compile(r"(Bearer\s+)[A-Za-z0-9._\-]{8,}", re.IGNORECASE), r"\1***REDACTED***"),
    (re.compile(r"\bsk-[A-Za-z0-9_\-]{12,}\b"), "***REDACTED_KEY***"),
    (re.compile(r"((?:api_?key|secret_?key|access_?key|password|passwd|token|authorization)\s*[:=]\s*['\"]?)([^'\"\s,;}{]{4,})", re.IGNORECASE), r"\1***REDACTED***"),
    (re.compile(r"(postgres(?:ql)?://[^:\s/]+:)([^@\s/]+)(@)", re.IGNORECASE), r"\1***REDACTED***\3"),
    (re.compile(r"(Cookie\s*[:=]\s*)([^\r\n]{12,})", re.IGNORECASE), r"\1***REDACTED_COOKIE***"),
)

_PARSE_HINTS = (
    "parse",
    "解析",
    "json",
    "decode",
    "pua",
    "乱码",
    "html",
    "soup",
    "regex",
    "format",
    "schema",
    "malformed",
    "extract",
    "font",
    "decrypt",
    "空结果",
    "未提取",
    "script_result",
)

# AI / LLM generation, deconstruction & heavy sync routes excluded from >1s slow-request alarms
_SLOW_LOG_EXCLUDED_PREFIXES: Tuple[str, ...] = (
    "/api/settings/logs",
    "/api/settings/test",
    "/api/settings/object-storage/sync-",
    "/api/settings/pg/",
    "/api/writer/",
    "/api/rag/fuse-books",
    "/api/projects/gacha-",
)

_SLOW_LOG_EXCLUDED_SUBSTRINGS: Tuple[str, ...] = (
    "deconstruct",
    "/analyze",
    "/pitch",
    "/drought-fusion",
    "/benchmark-score",
    "/briefings/generate",
    "/auto-scan/run",
    "/sync-categories",
    "/categories/sync",
    "/generate",
    "/outline",
    "/bible",
    "/refine",
    "/polish",
    "/stream",
    "/director",
    "/audit",
    "/deep-analyze",
    "/retag",
    "/build-report",
    "/upload",
    "/export",
    "/import",
)


def is_slow_log_excluded_path(path: str) -> bool:
    """Return True if an API path is an AI/LLM/deconstruct/heavy-sync endpoint that naturally exceeds 1s."""
    p = (path or "").strip().lower()
    if not p.startswith("/api/"):
        return True
    if any(p.startswith(pref) for pref in _SLOW_LOG_EXCLUDED_PREFIXES):
        return True
    if any(tok in p for tok in _SLOW_LOG_EXCLUDED_SUBSTRINGS):
        return True
    return False


def sanitize_log_text(text: Any, max_len: int = 8000) -> str:
    if text is None:
        return ""
    s = str(text)
    if len(s) > max_len:
        s = s[:max_len] + f"\n... [truncated, total {len(s)} chars]"
    for pat, repl in _REDACT_PATTERNS:
        s = pat.sub(repl, s)
    return s


def _sanitize_context(ctx: Any, depth: int = 0) -> Any:
    if ctx is None:
        return {}
    if depth > 4:
        return sanitize_log_text(ctx, max_len=400)
    if isinstance(ctx, dict):
        out: Dict[str, Any] = {}
        secret_key_markers = ("password", "secret", "api_key", "apikey", "access_key", "token", "cookie", "authorization", "dsn")
        safe_bool_keys = {"via_cookie_cache", "has_cookie", "cookie_cached", "use_cookie"}
        for k, v in list(ctx.items())[:40]:
            ks = str(k)
            kl = ks.lower()
            if isinstance(v, bool) or kl in safe_bool_keys:
                out[ks] = v if isinstance(v, bool) else bool(v)
            elif any(m in kl for m in secret_key_markers):
                out[ks] = "***REDACTED***" if v else ""
            else:
                out[ks] = _sanitize_context(v, depth + 1)
        return out
    if isinstance(ctx, (list, tuple)):
        return [_sanitize_context(x, depth + 1) for x in list(ctx)[:30]]
    if isinstance(ctx, (int, float, bool)):
        return ctx
    return sanitize_log_text(ctx, max_len=1500)


def infer_log_category(source: str, message: str, explicit_category: str = "") -> str:
    if explicit_category and explicit_category.strip():
        return explicit_category.strip().lower()[:32]
    src = (source or "").lower()
    msg = (message or "").lower()
    blob = f"{src} {msg}"
    if any(h in blob for h in _PARSE_HINTS):
        return "parse_error"
    if any(k in src for k in ("rank_crawler", "fanqie", "book_drought", "browser_fetch", "outbound", "comment_crawl")):
        return "crawler"
    if any(k in src for k in ("llm_service", "agent_pipeline", "writer")):
        return "llm"
    if any(k in src for k in ("cloud_sync", "object_storage", "pg_sync")):
        return "sync"
    if any(k in src for k in ("task_manager", "market_intel")):
        return "background"
    if any(k in src for k in ("frontend", "client", "window")):
        return "frontend"
    if any(k in src for k in ("http", "fastapi", "uvicorn", "router", "api")):
        return "api_error"
    return "system"


def _append_jsonl_file(entry: Dict[str, Any]) -> None:
    try:
        log_dir, log_file = _effective_log_paths()
        log_dir.mkdir(parents=True, exist_ok=True)
        if log_file.exists() and log_file.stat().st_size >= MAX_FILE_BYTES:
            backup = log_dir / "system_errors.1.jsonl"
            try:
                if backup.exists():
                    backup.unlink()
                log_file.rename(backup)
            except Exception:
                pass
        line = json.dumps(entry, ensure_ascii=False) + "\n"
        with _WRITE_LOCK:
            with log_file.open("a", encoding="utf-8") as fh:
                fh.write(line)
    except Exception:
        # Never crash caller due to file logging error
        pass


def record_system_log(
    message: str,
    *,
    level: str = "ERROR",
    category: str = "",
    source: str = "",
    detail: str = "",
    context: Optional[Dict[str, Any]] = None,
    exc: Optional[BaseException] = None,
) -> Optional[int]:
    """Persist a sanitized error or parsing anomaly record to SQLite + rolling JSONL file."""
    if getattr(_REENTRY_GUARD, "active", False):
        return None
    _REENTRY_GUARD.active = True
    try:
        now = datetime.now().isoformat(timespec="seconds")
        clean_level = str(level or "ERROR").strip().upper()[:16]
        if clean_level not in ("DEBUG", "INFO", "WARNING", "PARSE", "SLOW", "ERROR", "CRITICAL"):
            clean_level = "ERROR"
        clean_source = str(source or "app").strip()[:120]
        clean_msg = sanitize_log_text(message or "未知系统错误", max_len=1200).strip()
        if not clean_msg:
            clean_msg = "未知系统错误"

        clean_cat = infer_log_category(clean_source, clean_msg, explicit_category=category)
        if clean_cat == "parse_error" and clean_level == "WARNING":
            clean_level = "PARSE"
        if clean_level == "SLOW" and clean_source != "fastapi.slow_request":
            mark_request_slow_log_recorded()

        detail_parts: List[str] = []
        if detail:
            detail_parts.append(str(detail))
        if exc is not None:
            tb = "".join(traceback.format_exception(type(exc), exc, exc.__traceback__))
            if tb and tb.strip() not in (detail or ""):
                detail_parts.append(tb.strip())
        clean_detail = sanitize_log_text("\n\n".join(detail_parts), max_len=12000)

        sanitized_ctx = _sanitize_context(context or {})
        ctx_json = json.dumps(sanitized_ctx, ensure_ascii=False)[:4000]

        log_id: Optional[int] = None
        try:
            with db_session() as conn:
                cur = conn.execute(
                    """
                    INSERT INTO system_logs (created_at, level, category, source, message, detail, context_json)
                    VALUES (?, ?, ?, ?, ?, ?, ?)
                    """,
                    (now, clean_level, clean_cat, clean_source, clean_msg, clean_detail, ctx_json),
                )
                log_id = int(cur.lastrowid or 0)
                # Periodic lightweight pruning to keep DB bounded
                if log_id and log_id % 50 == 0:
                    conn.execute(
                        """
                        DELETE FROM system_logs
                        WHERE id NOT IN (
                            SELECT id FROM system_logs ORDER BY id DESC LIMIT ?
                        )
                        """,
                        (MAX_DB_LOG_ROWS,),
                    )
        except Exception:
            log_id = None

        _append_jsonl_file(
            {
                "id": log_id,
                "created_at": now,
                "level": clean_level,
                "category": clean_cat,
                "source": clean_source,
                "message": clean_msg,
                "detail": clean_detail[:4000],
                "context": sanitized_ctx,
            }
        )
        return log_id
    finally:
        _REENTRY_GUARD.active = False


class SystemLogHandler(logging.Handler):
    """Captures Python WARNING/ERROR/CRITICAL logs from app modules into `system_logs`."""

    def __init__(self, level: int = logging.WARNING) -> None:
        super().__init__(level=level)

    def emit(self, record: logging.LogRecord) -> None:
        try:
            if getattr(_REENTRY_GUARD, "active", False):
                return
            # Ignore noisy third-party loggers unless ERROR+
            name = str(record.name or "")
            if record.levelno < logging.ERROR and name.startswith(("httpx", "httpcore", "urllib3", "asyncio", "watchfiles")):
                return
            msg = record.getMessage()
            detail = ""
            if record.exc_info:
                detail = "".join(traceback.format_exception(*record.exc_info)).strip()
            ctx: Dict[str, Any] = {
                "filename": record.filename,
                "lineno": record.lineno,
                "func": record.funcName,
            }
            record_system_log(
                msg,
                level=record.levelname,
                source=name or record.module or "logger",
                detail=detail,
                context=ctx,
            )
        except Exception:
            pass


def install_system_log_handler() -> None:
    """Install the singleton `SystemLogHandler` onto the root logger."""
    global _HANDLER_INSTALLED
    if _HANDLER_INSTALLED:
        return
    root_logger = logging.getLogger()
    for h in root_logger.handlers:
        if isinstance(h, SystemLogHandler):
            _HANDLER_INSTALLED = True
            return
    handler = SystemLogHandler(level=logging.WARNING)
    root_logger.addHandler(handler)
    _HANDLER_INSTALLED = True


def list_system_logs(
    *,
    level: str = "",
    category: str = "",
    q: str = "",
    sort_by: str = "recent",
    limit: int = 120,
    offset: int = 0,
) -> Dict[str, Any]:
    cap = max(1, min(500, int(limit or 120)))
    off = max(0, int(offset or 0))
    where: List[str] = []
    params: List[Any] = []

    if level and level.strip().lower() not in ("all", ""):
        where.append("UPPER(level) = ?")
        params.append(level.strip().upper())
    if category and category.strip().lower() not in ("all", ""):
        where.append("LOWER(category) = ?")
        params.append(category.strip().lower())
    if q and q.strip():
        like = f"%{q.strip()}%"
        where.append("(message LIKE ? OR source LIKE ? OR detail LIKE ? OR context_json LIKE ?)")
        params.extend([like, like, like, like])

    where_sql = ("WHERE " + " AND ".join(where)) if where else ""
    sort_mode = (sort_by or "recent").strip().lower()
    fetch_cap = min(500, cap * 3) if sort_mode == "slowest" else cap
    fetch_off = 0 if sort_mode == "slowest" else off

    with db_session() as conn:
        total = int(conn.execute(f"SELECT COUNT(*) FROM system_logs {where_sql}", params).fetchone()[0])
        rows = conn.execute(
            f"""
            SELECT id, created_at, level, category, source, message, detail, context_json
            FROM system_logs
            {where_sql}
            ORDER BY id DESC
            LIMIT ? OFFSET ?
            """,
            [*params, fetch_cap, fetch_off],
        ).fetchall()

        level_rows = conn.execute(
            "SELECT UPPER(level) AS lv, COUNT(*) AS cnt FROM system_logs GROUP BY UPPER(level)"
        ).fetchall()
        cat_rows = conn.execute(
            "SELECT LOWER(category) AS cat, COUNT(*) AS cnt FROM system_logs GROUP BY LOWER(category)"
        ).fetchall()
        all_total = int(conn.execute("SELECT COUNT(*) FROM system_logs").fetchone()[0])
        latest_row = conn.execute("SELECT COALESCE(MAX(id), 0) FROM system_logs").fetchone()
        latest_id = int(latest_row[0] or 0) if latest_row else 0

    items: List[Dict[str, Any]] = []
    for r in rows:
        try:
            ctx = json.loads(r["context_json"] or "{}")
            if not isinstance(ctx, dict):
                ctx = {}
        except Exception:
            ctx = {}
        elapsed_val = 0.0
        for k in ("elapsed_ms", "total_ms"):
            if k in ctx:
                try:
                    elapsed_val = float(ctx[k] or 0.0)
                    break
                except Exception:
                    pass
        items.append(
            {
                "id": int(r["id"]),
                "created_at": r["created_at"],
                "level": r["level"],
                "category": r["category"],
                "source": r["source"],
                "message": r["message"],
                "detail": r["detail"] or "",
                "context": ctx,
                "elapsed_ms": elapsed_val,
            }
        )

    if sort_mode == "slowest":
        items.sort(key=lambda x: (-float(x.get("elapsed_ms") or 0.0), -int(x["id"])))
        items = items[off : off + cap]

    level_counts = {str(r["lv"]): int(r["cnt"]) for r in level_rows}
    category_counts = {str(r["cat"]): int(r["cnt"]) for r in cat_rows}
    _, log_file = _effective_log_paths()
    file_size = log_file.stat().st_size if log_file.exists() else 0

    return {
        "total": total,
        "all_total": all_total,
        "latest_id": latest_id,
        "level_counts": level_counts,
        "category_counts": category_counts,
        "log_file_path": str(log_file),
        "log_file_size": file_size,
        "items": items,
    }


def get_unread_log_alerts(*, since_id: int = 0) -> Dict[str, Any]:
    """Return unread ERROR/CRITICAL/PARSE alert counts after `since_id` (excludes SLOW so navbar badge stays high-signal)."""
    sid = max(0, int(since_id or 0))
    with db_session() as conn:
        row = conn.execute(
            """
            SELECT
                COUNT(*) AS unread_count,
                COALESCE(MAX(id), 0) AS latest_alert_id,
                SUM(CASE WHEN UPPER(level) IN ('ERROR', 'CRITICAL') THEN 1 ELSE 0 END) AS error_count,
                SUM(CASE WHEN UPPER(level) = 'PARSE' OR LOWER(category) = 'parse_error' THEN 1 ELSE 0 END) AS parse_count
            FROM system_logs
            WHERE id > ? AND (UPPER(level) IN ('ERROR', 'CRITICAL', 'PARSE') OR LOWER(category) = 'parse_error')
            """,
            (sid,),
        ).fetchone()
        max_id_row = conn.execute("SELECT COALESCE(MAX(id), 0) FROM system_logs").fetchone()
    return {
        "unread_count": int(row["unread_count"] or 0) if row else 0,
        "error_count": int(row["error_count"] or 0) if row else 0,
        "parse_count": int(row["parse_count"] or 0) if row else 0,
        "latest_alert_id": int(row["latest_alert_id"] or 0) if row else 0,
        "latest_id": int(max_id_row[0] or 0) if max_id_row else 0,
    }


def clear_system_logs(*, keep_days: Optional[int] = None) -> Dict[str, Any]:
    with db_session() as conn:
        if keep_days is not None and int(keep_days) > 0:
            cutoff = (datetime.now() - timedelta(days=int(keep_days))).isoformat(timespec="seconds")
            cur = conn.execute("DELETE FROM system_logs WHERE created_at < ?", (cutoff,))
        else:
            cur = conn.execute("DELETE FROM system_logs")
        deleted = int(cur.rowcount or 0)
    if keep_days is None or int(keep_days) <= 0:
        try:
            _, log_file = _effective_log_paths()
            with _WRITE_LOCK:
                if log_file.exists():
                    log_file.write_text("", encoding="utf-8")
        except Exception:
            pass
    return {"ok": True, "deleted": deleted}


def export_system_logs(
    *,
    fmt: str = "md",
    level: str = "",
    category: str = "",
    q: str = "",
    limit: int = 500,
) -> Tuple[bytes, str, str]:
    """Export filtered system logs as `(bytes, media_type, filename)` for bug diagnosis."""
    data = list_system_logs(level=level, category=category, q=q, limit=min(1000, max(1, int(limit or 500))), offset=0)
    items = data["items"]
    now_ts = datetime.now().strftime("%Y%m%d_%H%M%S")
    _, log_file = _effective_log_paths()
    env_info = {
        "exported_at": datetime.now().isoformat(timespec="seconds"),
        "app": "moshu-writer-assistant",
        "os": f"{platform.system()} {platform.release()} ({platform.machine()})",
        "python": sys.version.split()[0],
        "frozen": bool(getattr(sys, "frozen", False)),
        "db_path": str(_app_config.DB_PATH),
        "log_file": str(log_file),
        "filters": {"level": level or "all", "category": category or "all", "q": q or ""},
        "total_matched": data["total"],
        "exported_count": len(items),
        "level_counts": data["level_counts"],
        "category_counts": data["category_counts"],
    }

    clean_fmt = (fmt or "md").strip().lower()
    if clean_fmt == "json":
        payload = {"environment": env_info, "logs": items}
        raw = json.dumps(payload, ensure_ascii=False, indent=2).encode("utf-8")
        return raw, "application/json; charset=utf-8", f"moshu_system_logs_{now_ts}.json"

    if clean_fmt in ("txt", "log"):
        lines = [
            f"=== moshu-writer-assistant System Diagnostic Log ({env_info['exported_at']}) ===",
            f"OS: {env_info['os']} | Python: {env_info['python']} | Matched: {len(items)}/{data['total']}",
            f"Level Counts: {json.dumps(data['level_counts'], ensure_ascii=False)}",
            f"Category Counts: {json.dumps(data['category_counts'], ensure_ascii=False)}",
            "=" * 78,
            "",
        ]
        for it in items:
            lines.append(
                f"[{it['created_at']}] [{it['level']}] [{it['category']}] ({it['source']}) #{it['id']} {it['message']}"
            )
            if it["context"]:
                lines.append(f"  context: {json.dumps(it['context'], ensure_ascii=False)}")
            if it["detail"]:
                for dln in it["detail"].splitlines():
                    lines.append(f"  | {dln}")
            lines.append("")
        raw = "\n".join(lines).encode("utf-8")
        return raw, "text/plain; charset=utf-8", f"moshu_system_logs_{now_ts}.log"

    # Default: Markdown structured diagnostic report (ideal for sharing with AI / developers)
    md = [
        f"# 系统错误与解析异常诊断报告 ({env_info['exported_at']})",
        "",
        "## 环境与统计摘要",
        f"- **应用**：`{env_info['app']}`（打包模式：`{env_info['frozen']}`）",
        f"- **运行环境**：`{env_info['os']}` / Python `{env_info['python']}`",
        f"- **筛选条件**：级别=`{env_info['filters']['level']}` · 分类=`{env_info['filters']['category']}` · 搜索=`{env_info['filters']['q'] or '无'}`",
        f"- **导出条数**：`{len(items)}` / 匹配总数 `{data['total']}`（全库累计 `{data['all_total']}`）",
        f"- **级别分布**：`{json.dumps(data['level_counts'], ensure_ascii=False)}`",
        f"- **分类分布**：`{json.dumps(data['category_counts'], ensure_ascii=False)}`",
        "",
        "---",
        "",
        "## 异常明细（按时间倒序）",
        "",
    ]
    if not items:
        md.append("（当前筛选条件下暂无异常日志记录）")
    else:
        for it in items:
            md.append(f"### #{it['id']} [{it['level']}] [{it['category']}] {it['created_at']}")
            md.append(f"- **来源模块**：`{it['source']}`")
            md.append(f"- **错误摘要**：{it['message']}")
            if it["context"]:
                md.append("- **上下文参数**：")
                md.append("```json")
                md.append(json.dumps(it["context"], ensure_ascii=False, indent=2))
                md.append("```")
            if it["detail"]:
                md.append("- **堆栈 / 原始响应片段**：")
                md.append("```text")
                md.append(it["detail"])
                md.append("```")
            md.append("")

    raw = "\n".join(md).encode("utf-8")
    return raw, "text/markdown; charset=utf-8", f"moshu_diagnostic_report_{now_ts}.md"
