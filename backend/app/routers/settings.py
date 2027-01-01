import asyncio
from datetime import datetime
from typing import Literal, Optional
from fastapi import APIRouter, File, HTTPException, Response, UploadFile
from pydantic import BaseModel

from ..database import db_session
from ..models import SettingsUpdate
from ..services.llm_service import (
    _get_llm_client,
    chat_completion,
    clear_llm_metrics,
    export_llm_usage_logs,
    get_api_embeddings,
    get_llm_metrics_summary,
    invalidate_settings_cache,
    is_local_llm_url,
    load_llm_pricing_rules,
    load_settings,
    reset_llm_pricing_rules,
    save_llm_pricing_rules,
)

router = APIRouter(prefix="/api/settings", tags=["settings"])


class TestConnectionRequest(BaseModel):
    tier: Literal["architect", "writer", "fast", "embedding", "all"] = "writer"


@router.get("/llm-metrics")
def get_llm_observability_metrics(
    response: Response,
    limit: int = 100,
    offset: int = 0,
    days: Optional[int] = None,
    start_date: str = "",
    end_date: str = "",
    model: str = "",
    scene: str = "",
    category: str = "",
    tier: str = "",
    status: str = "",
    q: str = "",
):
    """Return LLM latency, token usage, cache hit rate, model/scene/day breakdowns & paginated records."""
    response.headers["Cache-Control"] = "no-store, no-cache, must-revalidate"
    return get_llm_metrics_summary(
        limit=limit,
        offset=offset,
        days=days,
        start_date=start_date,
        end_date=end_date,
        model=model,
        scene=scene,
        category=category,
        tier=tier,
        status=status,
        q=q,
    )


@router.get("/llm-metrics/export")
def download_llm_usage_metrics(
    format: Literal["csv", "json"] = "csv",
    days: Optional[int] = None,
    start_date: str = "",
    end_date: str = "",
    model: str = "",
    scene: str = "",
    category: str = "",
    tier: str = "",
    status: str = "",
    q: str = "",
    limit: int = 20000,
):
    raw, media_type, filename = export_llm_usage_logs(
        fmt=format,
        days=days,
        start_date=start_date,
        end_date=end_date,
        model=model,
        scene=scene,
        category=category,
        tier=tier,
        status=status,
        q=q,
        limit=limit,
    )
    return Response(
        content=raw,
        media_type=media_type,
        headers={"Content-Disposition": f'attachment; filename="{filename}"'},
    )


@router.delete("/llm-metrics")
def reset_llm_observability_metrics(keep_days: Optional[int] = None):
    deleted = clear_llm_metrics(keep_days=keep_days)
    return {"ok": True, "deleted": deleted}


class LlmPricingRulesPayload(BaseModel):
    rules: list[dict]


@router.get("/llm-pricing")
def get_llm_pricing_rules():
    return {"rules": load_llm_pricing_rules()}


@router.put("/llm-pricing")
def update_llm_pricing_rules(payload: LlmPricingRulesPayload):
    saved = save_llm_pricing_rules(payload.rules)
    return {"ok": True, "rules": saved}


@router.delete("/llm-pricing")
def restore_default_llm_pricing_rules():
    restored = reset_llm_pricing_rules()
    return {"ok": True, "rules": restored}


@router.get("")
def get_settings():
    return load_settings()


@router.put("")
def update_settings(payload: SettingsUpdate):
    data = payload.model_dump()
    with db_session() as conn:
        for key, value in data.items():
            conn.execute(
                "INSERT INTO settings (key, value) VALUES (?, ?) "
                "ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                (key, str(value)),
            )
    invalidate_settings_cache()
    return load_settings(bypass_cache=True)


async def _test_single_tier(tier: str) -> dict:
    settings = load_settings()
    if tier == "embedding":
        mode = settings.get("embedding_mode", "local_hybrid")
        if mode != "api":
            return {"ok": True, "model": "local_hybrid", "reply": "本地中文分词 + FTS5 混合检索就绪（无需 API）"}
        try:
            vec = await get_api_embeddings(
                ["连通性测试"],
                use_cache=False,
                scene="settings.embedding_test",
                scene_detail="E1向量接口测试",
            )
            dim = int(vec.shape[1]) if vec is not None and len(vec.shape) == 2 else 0
            return {"ok": True, "model": settings.get("embedding_model", ""), "reply": f"向量接口连通成功（维度 {dim}）"}
        except Exception as exc:
            return {"ok": False, "model": settings.get("embedding_model", ""), "reply": str(exc)}

    try:
        _, actual_model = _get_llm_client(settings, tier=tier)  # type: ignore[arg-type]
        is_fallback = (
            (tier == "architect" and not settings.get("architect_llm_model", "").strip())
            or (tier == "fast" and not settings.get("fast_llm_model", "").strip())
        )
        reply = await chat_completion(
            [{"role": "user", "content": "请只回复：连接成功"}],
            temperature=0.1,
            max_tokens=30,
            tier=tier,  # type: ignore[arg-type]
            scene="settings.connectivity_test",
            scene_detail=f"校验 {tier} 挡位",
        )
        suffix = "（未单独配置，已自动复用 T2）" if is_fallback else ""
        return {"ok": True, "model": actual_model, "reply": f"{reply.strip()}{suffix}"}
    except Exception as exc:
        return {"ok": False, "model": "", "reply": str(exc)}


@router.post("/test")
async def test_llm_connection(payload: Optional[TestConnectionRequest] = None):
    tier = payload.tier if payload else "writer"
    if tier == "all":
        arch, writer, fast, emb = await asyncio.gather(
            _test_single_tier("architect"),
            _test_single_tier("writer"),
            _test_single_tier("fast"),
            _test_single_tier("embedding"),
        )
        return {
            "ok": all(x["ok"] for x in (arch, writer, fast, emb)),
            "results": {
                "architect": arch,
                "writer": writer,
                "fast": fast,
                "embedding": emb,
            },
        }

    res = await _test_single_tier(tier)
    if not res["ok"]:
        raise HTTPException(status_code=400, detail=res["reply"])
    return res


@router.get("/local-models")
async def discover_local_models(base_url: str = "http://127.0.0.1:11434/v1"):
    """Discover locally installed models from Ollama (/api/tags) or OpenAI-compatible local endpoints."""
    from urllib.parse import urlparse
    import httpx

    target = (base_url or "http://127.0.0.1:11434/v1").strip().rstrip("/")
    if not is_local_llm_url(target):
        raise HTTPException(status_code=400, detail="仅允许探测本机或局域网内的本地推理地址")

    parsed = urlparse(target if "://" in target else f"http://{target}")
    origin = f"{parsed.scheme}://{parsed.netloc}"
    found: list[dict] = []
    seen: set[str] = set()
    async with httpx.AsyncClient(timeout=2.5, trust_env=False) as hc:
        try:
            r = await hc.get(f"{origin}/api/tags")
            if r.status_code == 200:
                data = r.json()
                for m in data.get("models") or []:
                    name = str(m.get("name") or m.get("model") or "").strip()
                    if not name or name in seen:
                        continue
                    seen.add(name)
                    details = m.get("details") if isinstance(m.get("details"), dict) else {}
                    found.append({
                        "name": name,
                        "size_gb": round(float(m.get("size") or 0) / (1024 ** 3), 1),
                        "parameter_size": str(details.get("parameter_size") or ""),
                        "quantization": str(details.get("quantization_level") or ""),
                    })
        except Exception:
            pass
        if not found:
            try:
                v1_base = target if target.endswith("/v1") else f"{origin}/v1"
                r2 = await hc.get(f"{v1_base}/models")
                if r2.status_code == 200:
                    for m in (r2.json().get("data") or []):
                        name = str(m.get("id") or "").strip()
                        if name and name not in seen:
                            seen.add(name)
                            found.append({"name": name, "size_gb": 0, "parameter_size": "", "quantization": ""})
            except Exception:
                pass
    return {"ok": True, "base_url": target, "models": found}


class StorageConfigUpdate(BaseModel):
    pg_dsn: str = ""
    obj_provider: Literal["s3", "supabase_storage"] = "s3"
    obj_endpoint: str = ""
    obj_bucket: str = ""
    obj_region: str = "auto"
    obj_access_key: str = ""
    obj_secret_key: str = ""
    auto_cloud_sync: str = "true"


class PgActionRequest(BaseModel):
    pg_dsn: Optional[str] = None


class SettingsImportRequest(BaseModel):
    settings: dict


class ClientLogReportRequest(BaseModel):
    level: str = "ERROR"
    category: str = "frontend"
    source: str = "frontend"
    message: str
    detail: str = ""
    context: dict = {}


STORAGE_KEYS = (
    "pg_dsn",
    "obj_provider",
    "obj_endpoint",
    "obj_bucket",
    "obj_region",
    "obj_access_key",
    "obj_secret_key",
    "auto_cloud_sync",
)


@router.get("/storage")
def get_storage_config():
    all_cfg = load_settings()
    return {
        "pg_dsn": all_cfg.get("pg_dsn", ""),
        "obj_provider": all_cfg.get("obj_provider", "s3"),
        "obj_endpoint": all_cfg.get("obj_endpoint", ""),
        "obj_bucket": all_cfg.get("obj_bucket", ""),
        "obj_region": all_cfg.get("obj_region", "auto"),
        "obj_access_key": all_cfg.get("obj_access_key", ""),
        "obj_secret_key": all_cfg.get("obj_secret_key", ""),
        "auto_cloud_sync": all_cfg.get("auto_cloud_sync", "true"),
    }


@router.put("/storage")
def update_storage_config(payload: StorageConfigUpdate):
    data = payload.model_dump()
    with db_session() as conn:
        for k, v in data.items():
            conn.execute(
                "INSERT INTO settings (key, value) VALUES (?, ?) "
                "ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                (k, str(v)),
            )
    invalidate_settings_cache()
    return get_storage_config()


@router.get("/pg/sql")
def get_pg_init_sql():
    from ..services.pg_sync_service import get_init_sql

    return {"sql": get_init_sql()}


@router.post("/pg/init")
def init_remote_pg(payload: PgActionRequest):
    from ..services.pg_sync_service import init_pg_schema

    dsn = (payload.pg_dsn or load_settings().get("pg_dsn", "")).strip()
    if not dsn:
        raise HTTPException(status_code=400, detail="请先填写 PostgreSQL 连接串 (DSN)")
    try:
        return init_pg_schema(dsn)
    except Exception as exc:
        raise HTTPException(status_code=400, detail=f"PostgreSQL 初始化失败: {exc}")


@router.post("/pg/push")
def push_to_remote_pg(payload: PgActionRequest):
    from ..services.pg_sync_service import push_sqlite_to_pg

    dsn = (payload.pg_dsn or load_settings().get("pg_dsn", "")).strip()
    if not dsn:
        raise HTTPException(status_code=400, detail="请先填写 PostgreSQL 连接串 (DSN)")
    try:
        return push_sqlite_to_pg(dsn)
    except Exception as exc:
        raise HTTPException(status_code=400, detail=f"同步到 PostgreSQL 失败: {exc}")


@router.post("/object-storage/test")
async def test_object_storage():
    from ..services.object_storage_service import upload_object

    cfg = get_storage_config()
    try:
        return await upload_object(
            provider=cfg["obj_provider"],
            endpoint=cfg["obj_endpoint"],
            bucket=cfg["obj_bucket"],
            region=cfg["obj_region"],
            access_key=cfg["obj_access_key"],
            secret_key=cfg["obj_secret_key"],
            object_key="moshu_writer_probe.txt",
            data="moshu-writer-assistant object storage ok".encode("utf-8"),
            content_type="text/plain; charset=utf-8",
        )
    except Exception as exc:
        raise HTTPException(status_code=400, detail=str(exc))


@router.post("/object-storage/sync-push")
async def sync_push_object_storage():
    from ..services.cloud_sync_service import push_all_to_object_storage

    cfg = get_storage_config()
    try:
        return await push_all_to_object_storage(cfg)
    except Exception as exc:
        raise HTTPException(status_code=400, detail=str(exc))


@router.post("/object-storage/sync-pull")
async def sync_pull_object_storage(force: bool = False):
    from ..services.cloud_sync_service import pull_all_from_object_storage

    cfg = get_storage_config()
    try:
        return await pull_all_from_object_storage(cfg, force=force)
    except Exception as exc:
        raise HTTPException(status_code=400, detail=str(exc))


@router.get("/data/export")
def export_full_data_backup():
    """Export all 13 business data tables (excluding settings config) as .json.gz."""
    from ..services.cloud_sync_service import export_local_full_backup_gz

    data = export_local_full_backup_gz()
    ts = datetime.now().strftime("%Y%m%d_%H%M%S")
    return Response(
        content=data,
        media_type="application/gzip",
        headers={
            "Content-Disposition": f'attachment; filename="moshu_full_backup_{ts}.json.gz"',
        },
    )


@router.post("/data/import")
async def import_full_data_backup(file: UploadFile = File(...)):
    """Import full business data backup (.json.gz or .json) without overwriting settings."""
    from ..services.cloud_sync_service import import_local_full_backup

    raw_bytes = await file.read()
    try:
        return import_local_full_backup(raw_bytes)
    except Exception as exc:
        raise HTTPException(status_code=400, detail=str(exc))


@router.get("/export")
def export_all_settings(redact_secrets: bool = False):
    import json

    data = load_settings()
    if not str(data.get("llm_pricing_rules_json") or "").strip():
        data["llm_pricing_rules_json"] = json.dumps(load_llm_pricing_rules(), ensure_ascii=False)
    if redact_secrets:
        secret_markers = ("key", "secret", "dsn", "password", "token")
        data = {
            k: ("***REDACTED***" if (v and any(m in k.lower() for m in secret_markers)) else v)
            for k, v in data.items()
        }
    return {"app": "moshu_writer_settings", "redacted": redact_secrets, "settings": data}


@router.post("/import")
def import_all_settings(payload: SettingsImportRequest):
    import json

    if not isinstance(payload.settings, dict) or not payload.settings:
        raise HTTPException(status_code=400, detail="配置 JSON 格式无效")
    with db_session() as conn:
        for k, v in payload.settings.items():
            val_str = json.dumps(v, ensure_ascii=False) if isinstance(v, (list, dict)) else str(v)
            conn.execute(
                "INSERT INTO settings (key, value) VALUES (?, ?) "
                "ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                (str(k), val_str),
            )
    invalidate_settings_cache()
    return {"ok": True, "settings": load_settings(bypass_cache=True)}


# ==================== SYSTEM DIAGNOSTIC LOGS (系统错误与解析异常日志) ====================


@router.get("/logs")
def get_system_logs(
    level: str = "",
    category: str = "",
    q: str = "",
    sort_by: Literal["recent", "slowest"] = "recent",
    limit: int = 120,
    offset: int = 0,
):
    from ..services.system_log_service import list_system_logs

    return list_system_logs(level=level, category=category, q=q, sort_by=sort_by, limit=limit, offset=offset)


@router.get("/logs/unread")
def get_unread_system_log_alerts(since_id: int = 0):
    from ..services.system_log_service import get_unread_log_alerts

    return get_unread_log_alerts(since_id=since_id)


@router.post("/logs/client")
def report_client_system_log(payload: ClientLogReportRequest):
    from ..services.system_log_service import record_system_log

    log_id = record_system_log(
        payload.message,
        level=payload.level or "ERROR",
        category=payload.category or "frontend",
        source=payload.source or "frontend",
        detail=payload.detail or "",
        context=payload.context or {},
    )
    return {"ok": True, "id": log_id}


@router.get("/logs/export")
def download_system_logs(
    format: Literal["md", "json", "log", "txt"] = "md",
    level: str = "",
    category: str = "",
    q: str = "",
    limit: int = 500,
):
    from ..services.system_log_service import export_system_logs

    raw, media_type, filename = export_system_logs(
        fmt=format,
        level=level,
        category=category,
        q=q,
        limit=limit,
    )
    return Response(
        content=raw,
        media_type=media_type,
        headers={
            "Content-Disposition": f'attachment; filename="{filename}"',
        },
    )


@router.delete("/logs")
def purge_system_logs(keep_days: Optional[int] = None):
    from ..services.system_log_service import clear_system_logs

    return clear_system_logs(keep_days=keep_days)
