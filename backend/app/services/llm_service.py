import asyncio
from collections import OrderedDict
from contextlib import contextmanager
import contextvars
import csv
from datetime import datetime, timedelta
import hashlib
import inspect
import io
import ipaddress
import json
import logging
from pathlib import Path
import random
import threading
import time
from typing import Any, AsyncGenerator, Dict, List, Literal, Optional, Tuple
from urllib.parse import urlparse
from weakref import WeakKeyDictionary
import httpx
import numpy as np
from openai import (
    APIConnectionError,
    APITimeoutError,
    AsyncOpenAI,
    InternalServerError,
    RateLimitError,
)
from .. import config as _app_config
from ..database import db_session
from .json_utils import parse_json_robust

# Simple in-memory LRU cache for query embeddings (up to 256 queries)
_EMBEDDING_CACHE: OrderedDict[str, np.ndarray] = OrderedDict()
_MAX_CACHE_SIZE = 256

# Connection-pooled AsyncOpenAI client cache keyed by (api_key_hash, base_url)
_CLIENT_POOL: Dict[Tuple[str, str], AsyncOpenAI] = {}
_TRANSIENT_ERRORS = (RateLimitError, APITimeoutError, APIConnectionError, InternalServerError)

# Short-TTL in-memory settings cache to eliminate redundant SQLite reads per LLM call
_SETTINGS_LOCK = threading.Lock()
_SETTINGS_CACHE: Optional[Dict[str, str]] = None
_SETTINGS_CACHE_TS: float = 0.0
_SETTINGS_CACHE_TTL: float = 5.0

# Periodic prune counter for llm_usage_logs to avoid full-table DELETE on every call
_USAGE_WRITE_LOCK = threading.Lock()
_USAGE_FILE_LOCK = threading.Lock()
_USAGE_WRITE_COUNT: int = 0
_USAGE_PRUNE_INTERVAL: int = 100
_MAX_USAGE_DB_ROWS: int = 50000
_MAX_USAGE_FILE_BYTES: int = 10 * 1024 * 1024  # 10 MB per JSONL file (1 backup rotation)

# Async-safe scene context so nested/parallel LLM calls inherit caller scene cleanly
_CURRENT_LLM_SCENE: contextvars.ContextVar[str] = contextvars.ContextVar("moshu_llm_scene", default="")
_CURRENT_LLM_SCENE_DETAIL: contextvars.ContextVar[str] = contextvars.ContextVar("moshu_llm_scene_detail", default="")

# Canonical scene registry: scene_code -> (Chinese display label, business category)
LLM_SCENE_REGISTRY: Dict[str, Tuple[str, str]] = {
    # 写作与精修
    "writer.generate": ("正文生成/续写", "写作创作"),
    "writer.generate_expand_outline": ("按纲扩写正文", "写作创作"),
    "writer.generate_continue": ("自然续写正文", "写作创作"),
    "writer.generate_beat_sheet": ("生成本章细纲", "写作创作"),
    "writer.generate_rewrite": ("局部重写/扩写", "写作创作"),
    "writer.plan_beats": ("导演分拍规划", "写作创作"),
    "writer.expand_beat": ("导演单拍扩写", "写作创作"),
    "writer.director_beat_expand": ("导演全章分拍扩写", "写作创作"),
    "writer.beat_variants": ("高潮多版本推演", "写作创作"),
    "writer.beat_de_ai_patch": ("节拍去AI微手术", "写作精修"),
    "writer.scene_state_update": ("场景状态账本更新", "写作创作"),
    "writer.inline_rewrite_variants": ("划词双版本精修", "写作精修"),
    "writer.inline_action": ("划词行内精修", "写作精修"),
    "writer.de_ai_rewrite": ("流式去AI味重写", "写作精修"),
    "writer.slash_beat": ("斜杠节拍快写", "写作创作"),
    "writer.ghost_complete": ("幽灵行内续写", "写作创作"),
    "writer.dialogue_theater": ("小黑屋对话飙戏", "写作创作"),
    # 审稿团闭环
    "director.critic_audit": ("逻辑官审稿", "审稿闭环"),
    "director.reader_audit": ("挑剔读者审稿", "审稿闭环"),
    "director.voice_audit": ("声纹官审稿", "审稿闭环"),
    "director.surgical_patch": ("审稿团局部精修", "审稿闭环"),
    "director.post_patch_verify": ("补丁后复核校验", "审稿闭环"),
    # 立项与设定记忆
    "project.generate_asset": ("生成立项核心资产", "立项设定"),
    "project.generate_world_bible": ("生成世界观设定", "立项设定"),
    "project.generate_characters": ("生成人物卡矩阵", "立项设定"),
    "project.generate_total_outline": ("生成全书总纲", "立项设定"),
    "project.generate_volume_outlines": ("生成分卷大纲", "立项设定"),
    "project.audit_world": ("世界观排雷审计", "立项设定"),
    "project.extract_style": ("文风指纹提取", "立项设定"),
    "project.generate_chapter_outline": ("生成单章章纲", "立项设定"),
    "project.batch_chapter_outlines": ("批量连续章纲规划", "立项设定"),
    "project.generate_packaging": ("生成书名简介包装", "立项设定"),
    "project.refine_asset": ("设定资产AI微调", "立项设定"),
    "project.revise_asset": ("设定资产流式修订", "立项设定"),
    "project.refine_entity": ("实体设定AI微调", "记忆管理"),
    "project.smart_import": ("导入稿件AI反推立项", "立项设定"),
    "project.chapter_summary": ("章节摘要提炼", "记忆管理"),
    "project.close_loop_audit": ("章节闭环一致性审计", "记忆管理"),
    "project.volume_memory": ("卷级记忆压缩", "记忆管理"),
    "project.extract_entities": ("章节实体图谱抽取", "记忆管理"),
    "project.extract_from_assets": ("设定集全量实体抽取", "记忆管理"),
    "project.extract_voices": ("角色声纹提取", "记忆管理"),
    "project.extract_style_dna": ("个人文风DNA提取", "立项设定"),
    "project.split_scenes": ("章节场景拆解", "写作创作"),
    "project.golden_3_diagnostic": ("黄金三章诊断", "审稿闭环"),
    "project.pacing_radar": ("情绪节奏雷达诊断", "审稿闭环"),
    "project.gacha_generate": ("灵感抽卡生成", "选题策划"),
    "project.gacha_refine": ("灵感抽卡迭代", "选题策划"),
    "project.gacha_consultant": ("策划顾问对话", "选题策划"),
    "project.gacha_crystallize": ("对话结晶立项方案", "选题策划"),
    # 拆书与市场洞察
    "deconstruct.chapter_batch": ("章节批量精拆", "拆书分析"),
    "deconstruct.exemplar_select": ("高光范本筛选", "拆书分析"),
    "deconstruct.comment_sentiment": ("高赞评论情绪复核", "拆书分析"),
    "deconstruct.book_dna": ("全书爆款DNA合成", "拆书分析"),
    "deconstruct.book_dna_merge": ("续拆DNA增量融合", "拆书分析"),
    "trends.wind_report": ("榜单风向总报告", "市场洞察"),
    "trends.drought_insight": ("书荒广场洞察报告", "市场洞察"),
    "trends.draft_benchmark": ("草稿市场对标诊断", "市场洞察"),
    "trends.drought_fusion": ("书荒定向融书选题", "选题策划"),
    "trends.morning_briefing": ("每日主编晨报", "市场洞察"),
    "trends.market_pitch": ("市场卖点切口报告", "市场洞察"),
    "trends.rank_fallback_parse": ("榜单AI兜底解析", "市场洞察"),
    # 参考书库与向量
    "rag.extract_formula": ("桥段公式提取", "参考书库"),
    "rag.fuse_books": ("多书融合选题", "选题策划"),
    "rag.fusion_refine": ("融合方案二次迭代", "选题策划"),
    "rag.chunk_deep_analyze": ("书库切片深度分析", "参考书库"),
    "rag.book_report": ("书库全书技法报告", "参考书库"),
    "rag.query_rewrite": ("RAG检索查询改写", "参考书库"),
    "rag.embedding_ingest": ("参考书库向量化入库", "向量检索"),
    "rag.embedding_query": ("RAG检索向量编码", "向量检索"),
    "rag.embedding": ("API向量编码", "向量检索"),
    # 系统测试与兜底
    "settings.connectivity_test": ("模型连通性校验", "系统测试"),
    "settings.embedding_test": ("向量接口连通性校验", "系统测试"),
}


@contextmanager
def llm_scene_scope(scene: str, detail: str = ""):
    """Temporarily bind a business scene & detail for all downstream LLM calls in the current async/thread context."""
    tok_scene = _CURRENT_LLM_SCENE.set((scene or "").strip())
    tok_detail = _CURRENT_LLM_SCENE_DETAIL.set((detail or "").strip())
    try:
        yield
    finally:
        _CURRENT_LLM_SCENE.reset(tok_scene)
        _CURRENT_LLM_SCENE_DETAIL.reset(tok_detail)


def _infer_caller_scene() -> str:
    """Lightweight fallback scene inference from call stack when caller omits explicit `scene`."""
    try:
        frame = inspect.currentframe()
        depth = 0
        while frame is not None and depth < 10:
            code = frame.f_code
            filename = (code.co_filename or "").replace("\\", "/")
            if not filename.endswith("/llm_service.py") and not filename.endswith("llm_service.py"):
                mod = Path(filename).stem if filename else "app"
                func = code.co_name or "call"
                if func not in ("<module>", "_wrapper", "wrapper"):
                    return f"{mod}.{func}"[:64]
            frame = frame.f_back
            depth += 1
    except Exception:
        pass
    return "unknown"


def resolve_scene_meta(scene: str = "", call_type: str = "chat") -> Tuple[str, str, str]:
    """Return (scene_code, scene_label, scene_category)."""
    code = (scene or "").strip() or (_CURRENT_LLM_SCENE.get() or "").strip()
    if not code:
        code = "rag.embedding" if call_type == "embedding" else _infer_caller_scene()
    code = code[:64]
    if code in LLM_SCENE_REGISTRY:
        label, cat = LLM_SCENE_REGISTRY[code]
        return code, label, cat
    # Fallback category inference from prefix
    prefix = code.split(".", 1)[0].lower()
    cat_map = {
        "writer": "写作创作",
        "director": "审稿闭环",
        "agent_pipeline": "审稿闭环",
        "project": "立项设定",
        "projects": "立项设定",
        "memory_service": "记忆管理",
        "deconstruct": "拆书分析",
        "trend_deconstruct_service": "拆书分析",
        "trends": "市场洞察",
        "market_intel_service": "市场洞察",
        "book_drought_service": "市场洞察",
        "rank_crawler_service": "市场洞察",
        "rag": "参考书库",
        "rag_service": "参考书库",
        "settings": "系统测试",
    }
    return code, code, cat_map.get(prefix, "其他调用")


def _effective_usage_jsonl_path() -> Path:
    return Path(_app_config.DATA_DIR) / "logs" / "ai_usage.jsonl"


def _append_usage_jsonl(entry: Dict[str, Any]) -> None:
    try:
        log_file = _effective_usage_jsonl_path()
        log_file.parent.mkdir(parents=True, exist_ok=True)
        line = json.dumps(entry, ensure_ascii=False) + "\n"
        with _USAGE_FILE_LOCK:
            if log_file.exists() and log_file.stat().st_size >= _MAX_USAGE_FILE_BYTES:
                backup = log_file.parent / "ai_usage.1.jsonl"
                try:
                    if backup.exists():
                        backup.unlink()
                    log_file.rename(backup)
                except Exception:
                    pass
            with log_file.open("a", encoding="utf-8") as fh:
                fh.write(line)
    except Exception:
        pass


def _estimate_text_tokens(text: str) -> int:
    if not text:
        return 0
    # Conservative Chinese/English mixed estimate: ~0.75 tokens per char
    return max(1, int(len(text) * 0.75))


def _estimate_messages_tokens(messages: List[Dict[str, str]]) -> int:
    total_chars = sum(len(str(m.get("content") or "")) for m in (messages or []))
    return _estimate_text_tokens("x" * total_chars) if total_chars > 0 else 0

# Event-loop-scoped per-tier concurrency semaphores to prevent 429 avalanches
_TIER_LIMITS: Dict[str, int] = {"architect": 3, "writer": 4, "fast": 6}
_LOOP_SEMAPHORES: "WeakKeyDictionary[asyncio.AbstractEventLoop, Dict[str, asyncio.Semaphore]]" = WeakKeyDictionary()


def _get_tier_semaphore(tier: str) -> asyncio.Semaphore:
    loop = asyncio.get_running_loop()
    sem_map = _LOOP_SEMAPHORES.get(loop)
    if sem_map is None:
        sem_map = {k: asyncio.Semaphore(v) for k, v in _TIER_LIMITS.items()}
        _LOOP_SEMAPHORES[loop] = sem_map
    return sem_map.get(tier, sem_map["writer"])


def invalidate_settings_cache() -> None:
    global _SETTINGS_CACHE, _SETTINGS_CACHE_TS
    with _SETTINGS_LOCK:
        _SETTINGS_CACHE = None
        _SETTINGS_CACHE_TS = 0.0


def _schedule_client_close(client: AsyncOpenAI) -> None:
    try:
        loop = asyncio.get_running_loop()
        loop.create_task(client.close())
    except RuntimeError:
        pass


async def _strip_local_auth_hook(request: httpx.Request) -> None:
    request.headers.pop("authorization", None)


def _get_pooled_client(api_key: str, base_url: str, timeout: float = 120.0) -> AsyncOpenAI:
    key_hash = hashlib.sha256(api_key.encode("utf-8")).hexdigest()[:16]
    pool_key = (key_hash, base_url.rstrip("/"))
    client = _CLIENT_POOL.get(pool_key)
    if client is None:
        client_kw: Dict[str, Any] = {"api_key": api_key, "base_url": base_url, "timeout": timeout, "max_retries": 0}
        if is_local_llm_url(base_url) and api_key == "ollama":
            client_kw["http_client"] = httpx.AsyncClient(timeout=timeout, event_hooks={"request": [_strip_local_auth_hook]})
        client = AsyncOpenAI(**client_kw)
        if len(_CLIENT_POOL) >= 16:
            evicted = _CLIENT_POOL.pop(next(iter(_CLIENT_POOL)))
            _schedule_client_close(evicted)
        _CLIENT_POOL[pool_key] = client
    return client


async def close_llm_clients() -> None:
    """Gracefully close all pooled AsyncOpenAI HTTP clients on application shutdown."""
    clients = list(_CLIENT_POOL.values())
    _CLIENT_POOL.clear()
    for client in clients:
        try:
            await client.close()
        except Exception:
            pass


def _is_retryable_exception(exc: Exception) -> bool:
    if isinstance(exc, _TRANSIENT_ERRORS):
        return True
    msg = str(exc)
    return any(code in msg for code in ("429", "502", "503", "504", "timeout", "timed out", "Connection reset"))


def load_settings(bypass_cache: bool = False) -> Dict[str, str]:
    global _SETTINGS_CACHE, _SETTINGS_CACHE_TS
    now = time.monotonic()
    if not bypass_cache:
        with _SETTINGS_LOCK:
            if _SETTINGS_CACHE is not None and (now - _SETTINGS_CACHE_TS) < _SETTINGS_CACHE_TTL:
                return dict(_SETTINGS_CACHE)
    with db_session() as conn:
        rows = conn.execute("SELECT key, value FROM settings").fetchall()
    data = {row["key"]: row["value"] for row in rows}
    with _SETTINGS_LOCK:
        _SETTINGS_CACHE = data
        _SETTINGS_CACHE_TS = now
    return dict(data)


def is_reviews_in_ai_enabled() -> bool:
    """Return True when reader reviews/paragraph comments should participate in AI deconstruction & novel generation."""
    raw = str(load_settings().get("reviews_in_ai_enabled", "true") or "true").strip().lower()
    return raw not in ("false", "0", "no", "off")


ModelTier = Literal["architect", "writer", "fast"]


_logger = logging.getLogger(__name__)


def is_local_llm_url(base_url: str) -> bool:
    """Return True for loopback/LAN local inference endpoints (Ollama / LM Studio / vLLM / llama.cpp)."""
    raw = (base_url or "").strip()
    if not raw:
        return False
    try:
        parsed = urlparse(raw if "://" in raw else f"http://{raw}")
        host = (parsed.hostname or "").strip().lower()
    except Exception:
        return False
    if not host:
        return False
    if host in {"localhost", "127.0.0.1", "0.0.0.0", "::1"} or host.endswith((".local", ".lan", ".home")):
        return True
    try:
        ip = ipaddress.ip_address(host)
        return ip.is_loopback or ip.is_private
    except ValueError:
        return False


def is_local_tier_configured(
    tier: ModelTier = "writer",
    settings: Optional[Dict[str, str]] = None,
) -> bool:
    cfg = settings if settings is not None else load_settings()
    _, base_url, _ = _resolve_tier_endpoint(cfg, tier=tier)
    return is_local_llm_url(base_url)


def _resolve_tier_endpoint(
    settings: Dict[str, str],
    tier: ModelTier = "writer",
    use_fast: bool = False,
) -> Tuple[str, str, str]:
    effective_tier: ModelTier = "fast" if use_fast else tier
    default_url = settings.get("llm_base_url", "https://api.deepseek.com/v1").strip()
    default_key = settings.get("llm_api_key", "").strip()
    default_model = settings.get("llm_model", "deepseek-chat").strip() or "deepseek-chat"

    if effective_tier == "architect" and settings.get("architect_llm_model", "").strip():
        api_key = settings.get("architect_llm_api_key", "").strip() or default_key
        base_url = settings.get("architect_llm_base_url", "").strip() or default_url
        model = settings.get("architect_llm_model", "").strip()
    elif effective_tier == "fast" and settings.get("fast_llm_model", "").strip():
        api_key = settings.get("fast_llm_api_key", "").strip() or default_key
        base_url = settings.get("fast_llm_base_url", "").strip() or default_url
        model = settings.get("fast_llm_model", "").strip()
    else:
        api_key = default_key
        base_url = default_url
        model = default_model
    if not api_key and is_local_llm_url(base_url):
        api_key = "ollama"
    return api_key, base_url, model


def _get_llm_client(
    settings: Dict[str, str],
    tier: ModelTier = "writer",
    use_fast: bool = False,
) -> tuple[AsyncOpenAI, str]:
    api_key, base_url, model = _resolve_tier_endpoint(settings, tier=tier, use_fast=use_fast)
    if not api_key:
        raise ValueError("尚未配置 LLM API Key，请先在「模型设置」中填写。")
    timeout = 300.0 if is_local_llm_url(base_url) else 120.0
    return _get_pooled_client(api_key=api_key, base_url=base_url, timeout=timeout), model


def _get_embedding_client(settings: Dict[str, str]) -> AsyncOpenAI:
    base_url = settings.get("embedding_base_url", "https://api.openai.com/v1").strip()
    api_key = (
        settings.get("embedding_api_key", "").strip()
        or settings.get("llm_api_key", "").strip()
    )
    if not api_key and is_local_llm_url(base_url):
        api_key = "ollama"
    if not api_key:
        raise ValueError("使用 API Embedding 模式需要配置 Embedding API Key 或 LLM API Key。")
    return _get_pooled_client(api_key=api_key, base_url=base_url, timeout=60.0)


def _read_usage_int(obj: Any, *keys: str) -> int:
    if obj is None:
        return 0
    for k in keys:
        val = obj.get(k) if isinstance(obj, dict) else getattr(obj, k, None)
        if val is not None:
            try:
                iv = int(val)
                if iv > 0:
                    return iv
            except (TypeError, ValueError):
                pass
    extra = getattr(obj, "model_extra", None)
    if isinstance(extra, dict):
        for k in keys:
            val = extra.get(k)
            if val is not None:
                try:
                    iv = int(val)
                    if iv > 0:
                        return iv
                except (TypeError, ValueError):
                    pass
    return 0


def _usage_to_dict(usage: Any) -> Dict[str, Any]:
    """Safely convert OpenAI/DeepSeek/DashScope/Anthropic Pydantic usage object or dict into a plain dict."""
    if usage is None:
        return {}
    if isinstance(usage, dict):
        return dict(usage)
    if hasattr(usage, "model_dump"):
        try:
            dumped = usage.model_dump(exclude_none=True)
            if isinstance(dumped, dict):
                extra = getattr(usage, "model_extra", None)
                if isinstance(extra, dict):
                    for ek, ev in extra.items():
                        if ek not in dumped and ev is not None:
                            dumped[ek] = ev
                return dumped
        except Exception:
            pass
    if hasattr(usage, "to_dict"):
        try:
            dumped = usage.to_dict()
            if isinstance(dumped, dict):
                return dumped
        except Exception:
            pass
    out: Dict[str, Any] = {}
    for k in (
        "prompt_tokens",
        "completion_tokens",
        "total_tokens",
        "input_tokens",
        "output_tokens",
        "prompt_cache_hit_tokens",
        "prompt_cache_miss_tokens",
        "cache_read_input_tokens",
        "cache_creation_input_tokens",
        "cached_tokens",
        "reasoning_tokens",
        "prompt_tokens_details",
        "input_tokens_details",
        "completion_tokens_details",
        "output_tokens_details",
    ):
        v = getattr(usage, k, None)
        if v is not None:
            out[k] = _usage_to_dict(v) if not isinstance(v, (int, float, str, bool, list, dict)) else v
    extra = getattr(usage, "model_extra", None)
    if isinstance(extra, dict):
        for ek, ev in extra.items():
            if ek not in out and ev is not None:
                out[ek] = ev
    return out


def _serialize_raw_usage(usage: Any) -> str:
    d = _usage_to_dict(usage)
    if not d:
        return ""
    try:
        return json.dumps(d, ensure_ascii=False, separators=(",", ":"))[:600]
    except Exception:
        return ""


def _extract_usage_details(usage: Any) -> Tuple[int, int, int, int, int, int, bool]:
    """Extract (prompt, completion, cached_read, cache_creation, reasoning, total, has_real_usage).

    Compatible with OpenAI, DeepSeek, Anthropic-compatible proxies, Qwen/DashScope, Moonshot, Zhipu & Gemini gateways.
    """
    if usage is None:
        return 0, 0, 0, 0, 0, 0, False

    u_dict = _usage_to_dict(usage)
    src = u_dict if u_dict else usage

    prompt_t = _read_usage_int(src, "prompt_tokens", "input_tokens")
    comp_t = _read_usage_int(src, "completion_tokens", "output_tokens")

    p_details = src.get("prompt_tokens_details") if isinstance(src, dict) else getattr(src, "prompt_tokens_details", None)
    if p_details is None:
        p_details = src.get("input_tokens_details") if isinstance(src, dict) else getattr(src, "input_tokens_details", None)
    cached_t = _read_usage_int(
        p_details,
        "cached_tokens",
        "cache_read_input_tokens",
        "cached_content_token_count",
        "prompt_cache_hit_tokens",
    )
    if not cached_t:
        cached_t = _read_usage_int(
            src,
            "prompt_cache_hit_tokens",
            "cache_read_input_tokens",
            "cached_tokens",
            "cached_content_token_count",
        )
    # Fallback: DeepSeek/proxies occasionally only supply prompt_cache_miss_tokens alongside prompt_tokens
    if not cached_t and prompt_t > 0:
        miss_t = _read_usage_int(src, "prompt_cache_miss_tokens")
        if 0 < miss_t < prompt_t:
            cached_t = prompt_t - miss_t

    cache_create_t = _read_usage_int(p_details, "cache_creation_tokens", "cache_creation_input_tokens")
    if not cache_create_t and isinstance(p_details, dict) and isinstance(p_details.get("cache_creation"), dict):
        # DashScope / Anthropic nested cache_creation: {"ephemeral_5m_input_tokens": N, "ephemeral_1h_input_tokens": M}
        cc_obj = p_details["cache_creation"]
        cache_create_t = sum(int(v) for v in cc_obj.values() if isinstance(v, (int, float)) and v > 0)
    if not cache_create_t:
        cache_create_t = _read_usage_int(src, "cache_creation_input_tokens", "prompt_cache_write_tokens", "cache_creation_tokens")

    c_details = src.get("completion_tokens_details") if isinstance(src, dict) else getattr(src, "completion_tokens_details", None)
    if c_details is None:
        c_details = src.get("output_tokens_details") if isinstance(src, dict) else getattr(src, "output_tokens_details", None)
    reasoning_t = _read_usage_int(c_details, "reasoning_tokens", "thoughts_token_count")
    if not reasoning_t:
        reasoning_t = _read_usage_int(src, "reasoning_tokens", "thoughts_token_count")

    total_t = _read_usage_int(src, "total_tokens")
    if total_t <= 0 and (prompt_t > 0 or comp_t > 0):
        total_t = prompt_t + comp_t

    has_real = (prompt_t > 0 or comp_t > 0 or total_t > 0 or cached_t > 0)
    return prompt_t, comp_t, cached_t, cache_create_t, reasoning_t, total_t, has_real


def _extract_usage_counts(usage: Any) -> Tuple[int, int, int]:
    """Extract (prompt_tokens, completion_tokens, cached_tokens) safely across OpenAI/DeepSeek/Anthropic-compat proxies."""
    pt, ct, cached_t, _, _, _, _ = _extract_usage_details(usage)
    return pt, ct, cached_t


def _record_llm_usage(
    *,
    tier: str,
    model: str,
    call_type: str,
    latency_ms: int,
    prompt_tokens: int = 0,
    completion_tokens: int = 0,
    cached_tokens: int = 0,
    cache_creation_tokens: int = 0,
    reasoning_tokens: int = 0,
    total_tokens: int = 0,
    usage_estimated: bool = False,
    raw_usage_json: str = "",
    scene: str = "",
    scene_detail: str = "",
    ok: bool = True,
    error_msg: str = "",
) -> None:
    global _USAGE_WRITE_COUNT
    try:
        now = datetime.now().isoformat(timespec="seconds")
        scene_code, scene_label, scene_category = resolve_scene_meta(scene=scene, call_type=call_type)
        eff_detail = (scene_detail or _CURRENT_LLM_SCENE_DETAIL.get() or "").strip()[:160]
        pt = max(0, int(prompt_tokens or 0))
        ct = max(0, int(completion_tokens or 0))
        cached_t = max(0, int(cached_tokens or 0))
        cache_create_t = max(0, int(cache_creation_tokens or 0))
        reasoning_t = max(0, int(reasoning_tokens or 0))
        tot_t = max(0, int(total_tokens or 0))
        if tot_t <= 0:
            tot_t = pt + ct
        lat = max(0, int(latency_ms or 0))
        ok_int = 1 if ok else 0
        est_int = 1 if usage_estimated else 0
        err_clean = (error_msg or "")[:300]
        raw_u = (raw_usage_json or "")[:600]

        with _USAGE_WRITE_LOCK:
            _USAGE_WRITE_COUNT += 1
            should_prune = (_USAGE_WRITE_COUNT % _USAGE_PRUNE_INTERVAL) == 0
        with db_session() as conn:
            conn.execute(
                """
                INSERT INTO llm_usage_logs
                    (tier, model, call_type, scene, scene_label, scene_category, scene_detail,
                     latency_ms, prompt_tokens, completion_tokens, cached_tokens,
                     cache_creation_tokens, reasoning_tokens, total_tokens, usage_estimated,
                     raw_usage_json, ok, error_msg, created_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
                (
                    (tier or "writer")[:24],
                    (model or "")[:100],
                    (call_type or "chat")[:24],
                    scene_code,
                    scene_label[:64],
                    scene_category[:32],
                    eff_detail,
                    lat,
                    pt,
                    ct,
                    cached_t,
                    cache_create_t,
                    reasoning_t,
                    tot_t,
                    est_int,
                    raw_u,
                    ok_int,
                    err_clean,
                    now,
                ),
            )
            if should_prune:
                conn.execute(
                    f"DELETE FROM llm_usage_logs WHERE id NOT IN (SELECT id FROM llm_usage_logs ORDER BY id DESC LIMIT {_MAX_USAGE_DB_ROWS})"
                )

        _append_usage_jsonl(
            {
                "created_at": now,
                "tier": (tier or "writer")[:24],
                "model": (model or "")[:100],
                "call_type": (call_type or "chat")[:24],
                "scene": scene_code,
                "scene_label": scene_label[:64],
                "scene_category": scene_category[:32],
                "scene_detail": eff_detail,
                "latency_ms": lat,
                "prompt_tokens": pt,
                "uncached_prompt_tokens": max(0, pt - cached_t),
                "completion_tokens": ct,
                "cached_tokens": cached_t,
                "cache_creation_tokens": cache_create_t,
                "reasoning_tokens": reasoning_t,
                "total_tokens": tot_t,
                "usage_estimated": bool(usage_estimated),
                "raw_usage_json": raw_u,
                "ok": bool(ok),
                "error_msg": err_clean,
            }
        )
    except Exception:
        pass


def _build_usage_where_clause(
    *,
    days: Optional[int] = None,
    start_date: str = "",
    end_date: str = "",
    model: str = "",
    scene: str = "",
    category: str = "",
    tier: str = "",
    status: str = "",
    q: str = "",
) -> Tuple[str, List[Any]]:
    clauses: List[str] = []
    params: List[Any] = []

    if days is not None and days > 0:
        if days == 1:
            cutoff = datetime.now().strftime("%Y-%m-%dT00:00:00")
        else:
            cutoff = (datetime.now() - timedelta(days=days - 1)).strftime("%Y-%m-%dT00:00:00")
        clauses.append("created_at >= ?")
        params.append(cutoff)
    if start_date and start_date.strip():
        sd = start_date.strip()[:10]
        clauses.append("created_at >= ?")
        params.append(f"{sd}T00:00:00")
    if end_date and end_date.strip():
        ed = end_date.strip()[:10]
        clauses.append("created_at <= ?")
        params.append(f"{ed}T23:59:59")
    if model and model.strip():
        clauses.append("model = ?")
        params.append(model.strip())
    if scene and scene.strip():
        clauses.append("scene = ?")
        params.append(scene.strip())
    if category and category.strip():
        clauses.append("scene_category = ?")
        params.append(category.strip())
    if tier and tier.strip():
        clauses.append("tier = ?")
        params.append(tier.strip())
    st = (status or "").strip().lower()
    if st in ("ok", "success", "1"):
        clauses.append("ok = 1")
    elif st in ("error", "fail", "failed", "0"):
        clauses.append("ok = 0")
    if q and q.strip():
        like = f"%{q.strip()}%"
        clauses.append(
            "(model LIKE ? OR scene LIKE ? OR scene_label LIKE ? OR scene_category LIKE ? OR scene_detail LIKE ? OR error_msg LIKE ?)"
        )
        params.extend([like, like, like, like, like, like])

    where_sql = (" WHERE " + " AND ".join(clauses)) if clauses else ""
    return where_sql, params


def get_llm_metrics_summary(
    limit: int = 100,
    *,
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
) -> Dict[str, Any]:
    """Return full aggregated latency, token usage, cache hit ratio, per-model/per-scene/per-day breakdown & paginated records."""
    safe_limit = max(1, min(500, int(limit or 100)))
    safe_offset = max(0, int(offset or 0))
    where_sql, params = _build_usage_where_clause(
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

    with db_session() as conn:
        # 1. Overall totals across all matching rows (not capped by page limit)
        tot_row = conn.execute(
            f"""
            SELECT
                COUNT(*) AS total_calls,
                COALESCE(SUM(CASE WHEN ok = 1 THEN 1 ELSE 0 END), 0) AS ok_calls,
                COALESCE(SUM(CASE WHEN ok = 0 THEN 1 ELSE 0 END), 0) AS failed_calls,
                COALESCE(SUM(latency_ms), 0) AS sum_latency_ms,
                COALESCE(SUM(prompt_tokens), 0) AS total_prompt,
                COALESCE(SUM(completion_tokens), 0) AS total_completion,
                COALESCE(SUM(cached_tokens), 0) AS total_cached,
                COALESCE(SUM(cache_creation_tokens), 0) AS total_cache_creation,
                COALESCE(SUM(reasoning_tokens), 0) AS total_reasoning,
                COALESCE(SUM(CASE WHEN total_tokens > 0 THEN total_tokens ELSE prompt_tokens + completion_tokens END), 0) AS total_tokens,
                COALESCE(SUM(CASE WHEN usage_estimated = 1 THEN 1 ELSE 0 END), 0) AS estimated_calls
            FROM llm_usage_logs
            {where_sql}
            """,
            params,
        ).fetchone()

        # 2. Group by tier
        tier_rows = conn.execute(
            f"""
            SELECT
                COALESCE(NULLIF(tier, ''), 'writer') AS tier,
                COUNT(*) AS calls,
                COALESCE(SUM(CASE WHEN ok = 1 THEN 1 ELSE 0 END), 0) AS ok_calls,
                COALESCE(SUM(latency_ms), 0) AS total_latency,
                COALESCE(SUM(prompt_tokens), 0) AS prompt_tokens,
                COALESCE(SUM(completion_tokens), 0) AS completion_tokens,
                COALESCE(SUM(cached_tokens), 0) AS cached_tokens,
                COALESCE(SUM(cache_creation_tokens), 0) AS cache_creation_tokens,
                COALESCE(SUM(reasoning_tokens), 0) AS reasoning_tokens,
                COALESCE(SUM(CASE WHEN total_tokens > 0 THEN total_tokens ELSE prompt_tokens + completion_tokens END), 0) AS total_tokens
            FROM llm_usage_logs
            {where_sql}
            GROUP BY COALESCE(NULLIF(tier, ''), 'writer')
            ORDER BY calls DESC
            """,
            params,
        ).fetchall()

        # 3. Group by model
        model_rows = conn.execute(
            f"""
            SELECT
                COALESCE(NULLIF(model, ''), '(unknown)') AS model,
                GROUP_CONCAT(DISTINCT tier) AS tiers_csv,
                COUNT(*) AS calls,
                COALESCE(SUM(CASE WHEN ok = 1 THEN 1 ELSE 0 END), 0) AS ok_calls,
                COALESCE(SUM(latency_ms), 0) AS total_latency,
                COALESCE(SUM(prompt_tokens), 0) AS prompt_tokens,
                COALESCE(SUM(completion_tokens), 0) AS completion_tokens,
                COALESCE(SUM(cached_tokens), 0) AS cached_tokens,
                COALESCE(SUM(cache_creation_tokens), 0) AS cache_creation_tokens,
                COALESCE(SUM(reasoning_tokens), 0) AS reasoning_tokens,
                COALESCE(SUM(CASE WHEN total_tokens > 0 THEN total_tokens ELSE prompt_tokens + completion_tokens END), 0) AS total_tokens
            FROM llm_usage_logs
            {where_sql}
            GROUP BY COALESCE(NULLIF(model, ''), '(unknown)')
            ORDER BY total_tokens DESC, calls DESC
            """,
            params,
        ).fetchall()

        # 4. Group by scene
        scene_rows = conn.execute(
            f"""
            SELECT
                COALESCE(NULLIF(scene, ''), 'unknown') AS scene,
                COALESCE(MAX(NULLIF(scene_label, '')), COALESCE(NULLIF(scene, ''), '未分类场景')) AS scene_label,
                COALESCE(MAX(NULLIF(scene_category, '')), '其他调用') AS scene_category,
                GROUP_CONCAT(DISTINCT model) AS models_csv,
                COUNT(*) AS calls,
                COALESCE(SUM(CASE WHEN ok = 1 THEN 1 ELSE 0 END), 0) AS ok_calls,
                COALESCE(SUM(latency_ms), 0) AS total_latency,
                COALESCE(SUM(prompt_tokens), 0) AS prompt_tokens,
                COALESCE(SUM(completion_tokens), 0) AS completion_tokens,
                COALESCE(SUM(cached_tokens), 0) AS cached_tokens,
                COALESCE(SUM(cache_creation_tokens), 0) AS cache_creation_tokens,
                COALESCE(SUM(reasoning_tokens), 0) AS reasoning_tokens,
                COALESCE(SUM(CASE WHEN total_tokens > 0 THEN total_tokens ELSE prompt_tokens + completion_tokens END), 0) AS total_tokens
            FROM llm_usage_logs
            {where_sql}
            GROUP BY COALESCE(NULLIF(scene, ''), 'unknown')
            ORDER BY total_tokens DESC, calls DESC
            """,
            params,
        ).fetchall()

        # 5. Group by category
        cat_rows = conn.execute(
            f"""
            SELECT
                COALESCE(NULLIF(scene_category, ''), '其他调用') AS category,
                COUNT(*) AS calls,
                COALESCE(SUM(CASE WHEN ok = 1 THEN 1 ELSE 0 END), 0) AS ok_calls,
                COALESCE(SUM(prompt_tokens), 0) AS prompt_tokens,
                COALESCE(SUM(completion_tokens), 0) AS completion_tokens,
                COALESCE(SUM(cached_tokens), 0) AS cached_tokens,
                COALESCE(SUM(cache_creation_tokens), 0) AS cache_creation_tokens,
                COALESCE(SUM(reasoning_tokens), 0) AS reasoning_tokens,
                COALESCE(SUM(CASE WHEN total_tokens > 0 THEN total_tokens ELSE prompt_tokens + completion_tokens END), 0) AS total_tokens
            FROM llm_usage_logs
            {where_sql}
            GROUP BY COALESCE(NULLIF(scene_category, ''), '其他调用')
            ORDER BY total_tokens DESC, calls DESC
            """,
            params,
        ).fetchall()

        # 6. Daily breakdown (latest 31 days within filter)
        day_rows = conn.execute(
            f"""
            SELECT
                substr(created_at, 1, 10) AS day,
                COUNT(*) AS calls,
                COALESCE(SUM(CASE WHEN ok = 1 THEN 1 ELSE 0 END), 0) AS ok_calls,
                COALESCE(SUM(prompt_tokens), 0) AS prompt_tokens,
                COALESCE(SUM(completion_tokens), 0) AS completion_tokens,
                COALESCE(SUM(cached_tokens), 0) AS cached_tokens,
                COALESCE(SUM(cache_creation_tokens), 0) AS cache_creation_tokens,
                COALESCE(SUM(reasoning_tokens), 0) AS reasoning_tokens,
                COALESCE(SUM(CASE WHEN total_tokens > 0 THEN total_tokens ELSE prompt_tokens + completion_tokens END), 0) AS total_tokens
            FROM llm_usage_logs
            {where_sql}
            GROUP BY substr(created_at, 1, 10)
            ORDER BY day DESC
            LIMIT 31
            """,
            params,
        ).fetchall()

        # 7. Filter dropdown options across entire table
        opt_models = [
            r[0]
            for r in conn.execute(
                "SELECT DISTINCT model FROM llm_usage_logs WHERE model != '' ORDER BY model ASC"
            ).fetchall()
        ]
        opt_scenes_raw = conn.execute(
            """
            SELECT DISTINCT scene, scene_label, scene_category
            FROM llm_usage_logs
            WHERE scene != ''
            ORDER BY scene_category ASC, scene_label ASC
            """
        ).fetchall()
        opt_categories = [
            r[0]
            for r in conn.execute(
                "SELECT DISTINCT scene_category FROM llm_usage_logs WHERE scene_category != '' ORDER BY scene_category ASC"
            ).fetchall()
        ]
        opt_tiers = [
            r[0]
            for r in conn.execute(
                "SELECT DISTINCT tier FROM llm_usage_logs WHERE tier != '' ORDER BY tier ASC"
            ).fetchall()
        ]

        # 8. Paginated detail rows
        page_rows = conn.execute(
            f"""
            SELECT id, tier, model, call_type, scene, scene_label, scene_category, scene_detail,
                   latency_ms, prompt_tokens, completion_tokens, cached_tokens,
                   cache_creation_tokens, reasoning_tokens, total_tokens, usage_estimated,
                   raw_usage_json, ok, error_msg, created_at
            FROM llm_usage_logs
            {where_sql}
            ORDER BY id DESC
            LIMIT ? OFFSET ?
            """,
            [*params, safe_limit, safe_offset],
        ).fetchall()

        # 9. Lightweight projection over ALL filtered rows for exact per-call cost (peak/off-peak + context tiers)
        cost_rows = conn.execute(
            f"""
            SELECT model, scene, substr(created_at, 1, 10) AS day, created_at,
                   prompt_tokens, cached_tokens, cache_creation_tokens, completion_tokens, reasoning_tokens
            FROM llm_usage_logs
            {where_sql}
            """,
            params,
        ).fetchall()

    pricing_rules = load_llm_pricing_rules()
    total_est_cost = 0.0
    total_cache_saved = 0.0
    total_offpeak_saved = 0.0
    unmatched_models_set: set[str] = set()
    cost_by_model: Dict[str, List[float]] = {}
    cost_by_scene: Dict[str, List[float]] = {}
    cost_by_day: Dict[str, List[float]] = {}

    for cr in cost_rows:
        m_name = str(cr["model"] or "(unknown)")
        s_code = str(cr["scene"] or "unknown")
        day_k = str(cr["day"] or "")
        c_rmb, cs_rmb, op_rmb, matched, _ = evaluate_call_cost_rmb(
            model=m_name,
            prompt_tokens=int(cr["prompt_tokens"] or 0),
            cached_tokens=int(cr["cached_tokens"] or 0),
            cache_creation_tokens=int(cr["cache_creation_tokens"] or 0),
            completion_tokens=int(cr["completion_tokens"] or 0),
            reasoning_tokens=int(cr["reasoning_tokens"] or 0),
            created_at=str(cr["created_at"] or ""),
            rules=pricing_rules,
        )
        if matched:
            total_est_cost += c_rmb
            total_cache_saved += cs_rmb
            total_offpeak_saved += op_rmb
            bm = cost_by_model.setdefault(m_name, [0.0, 0.0, 0.0, 1.0])
            bm[0] += c_rmb
            bm[1] += cs_rmb
            bm[2] += op_rmb
            bs = cost_by_scene.setdefault(s_code, [0.0, 0.0, 0.0, 1.0])
            bs[0] += c_rmb
            bs[1] += cs_rmb
            bs[2] += op_rmb
            if day_k:
                bd = cost_by_day.setdefault(day_k, [0.0, 0.0, 0.0, 1.0])
                bd[0] += c_rmb
                bd[1] += cs_rmb
                bd[2] += op_rmb
        elif m_name and m_name != "(unknown)":
            unmatched_models_set.add(m_name)

    total_calls = int(tot_row["total_calls"] or 0) if tot_row else 0
    ok_calls = int(tot_row["ok_calls"] or 0) if tot_row else 0
    failed_calls = int(tot_row["failed_calls"] or 0) if tot_row else 0
    total_prompt = int(tot_row["total_prompt"] or 0) if tot_row else 0
    total_completion = int(tot_row["total_completion"] or 0) if tot_row else 0
    total_cached = int(tot_row["total_cached"] or 0) if tot_row else 0
    total_cache_creation = int(tot_row["total_cache_creation"] or 0) if tot_row else 0
    total_reasoning = int(tot_row["total_reasoning"] or 0) if tot_row else 0
    total_tokens = int(tot_row["total_tokens"] or 0) if tot_row else 0
    sum_latency = int(tot_row["sum_latency_ms"] or 0) if tot_row else 0
    estimated_calls = int(tot_row["estimated_calls"] or 0) if tot_row else 0

    avg_latency_ms = int(sum_latency / max(1, total_calls)) if total_calls else 0
    cache_hit_ratio = round(total_cached / max(1, total_prompt), 4) if total_prompt > 0 else 0.0
    uncached_prompt = max(0, total_prompt - total_cached)

    tier_summary = []
    for r in tier_rows:
        c = int(r["calls"] or 0)
        ok_c = int(r["ok_calls"] or 0)
        pt = int(r["prompt_tokens"] or 0)
        cached_t = int(r["cached_tokens"] or 0)
        tier_summary.append(
            {
                "tier": r["tier"],
                "calls": c,
                "ok_calls": ok_c,
                "success_rate": round(ok_c / max(1, c), 4),
                "avg_latency_ms": int(int(r["total_latency"] or 0) / max(1, c)),
                "prompt_tokens": pt,
                "completion_tokens": int(r["completion_tokens"] or 0),
                "cached_tokens": cached_t,
                "cache_creation_tokens": int(r["cache_creation_tokens"] or 0),
                "reasoning_tokens": int(r["reasoning_tokens"] or 0),
                "total_tokens": int(r["total_tokens"] or 0),
                "cache_hit_ratio": round(cached_t / max(1, pt), 4) if pt > 0 else 0.0,
            }
        )

    model_summary = []
    for r in model_rows:
        c = int(r["calls"] or 0)
        ok_c = int(r["ok_calls"] or 0)
        pt = int(r["prompt_tokens"] or 0)
        cached_t = int(r["cached_tokens"] or 0)
        tiers_list = [x for x in str(r["tiers_csv"] or "").split(",") if x]
        m_cost = cost_by_model.get(r["model"])
        model_summary.append(
            {
                "model": r["model"],
                "tiers": tiers_list,
                "calls": c,
                "ok_calls": ok_c,
                "success_rate": round(ok_c / max(1, c), 4),
                "avg_latency_ms": int(int(r["total_latency"] or 0) / max(1, c)),
                "prompt_tokens": pt,
                "uncached_prompt_tokens": max(0, pt - cached_t),
                "completion_tokens": int(r["completion_tokens"] or 0),
                "cached_tokens": cached_t,
                "cache_creation_tokens": int(r["cache_creation_tokens"] or 0),
                "reasoning_tokens": int(r["reasoning_tokens"] or 0),
                "total_tokens": int(r["total_tokens"] or 0),
                "cache_hit_ratio": round(cached_t / max(1, pt), 4) if pt > 0 else 0.0,
                "estimated_cost_rmb": round(m_cost[0], 6) if m_cost else 0.0,
                "cache_saved_rmb": round(m_cost[1], 6) if m_cost else 0.0,
                "off_peak_saved_rmb": round(m_cost[2], 6) if m_cost else 0.0,
                "pricing_matched": bool(m_cost),
            }
        )

    scene_summary = []
    for r in scene_rows:
        c = int(r["calls"] or 0)
        ok_c = int(r["ok_calls"] or 0)
        pt = int(r["prompt_tokens"] or 0)
        cached_t = int(r["cached_tokens"] or 0)
        models_list = [x for x in str(r["models_csv"] or "").split(",") if x]
        s_cost = cost_by_scene.get(r["scene"])
        scene_summary.append(
            {
                "scene": r["scene"],
                "scene_label": r["scene_label"],
                "scene_category": r["scene_category"],
                "models": models_list,
                "calls": c,
                "ok_calls": ok_c,
                "success_rate": round(ok_c / max(1, c), 4),
                "avg_latency_ms": int(int(r["total_latency"] or 0) / max(1, c)),
                "prompt_tokens": pt,
                "uncached_prompt_tokens": max(0, pt - cached_t),
                "completion_tokens": int(r["completion_tokens"] or 0),
                "cached_tokens": cached_t,
                "cache_creation_tokens": int(r["cache_creation_tokens"] or 0),
                "reasoning_tokens": int(r["reasoning_tokens"] or 0),
                "total_tokens": int(r["total_tokens"] or 0),
                "cache_hit_ratio": round(cached_t / max(1, pt), 4) if pt > 0 else 0.0,
                "estimated_cost_rmb": round(s_cost[0], 6) if s_cost else 0.0,
            }
        )

    category_summary = []
    for r in cat_rows:
        c = int(r["calls"] or 0)
        ok_c = int(r["ok_calls"] or 0)
        pt = int(r["prompt_tokens"] or 0)
        cached_t = int(r["cached_tokens"] or 0)
        category_summary.append(
            {
                "category": r["category"],
                "calls": c,
                "ok_calls": ok_c,
                "prompt_tokens": pt,
                "completion_tokens": int(r["completion_tokens"] or 0),
                "cached_tokens": cached_t,
                "cache_creation_tokens": int(r["cache_creation_tokens"] or 0),
                "reasoning_tokens": int(r["reasoning_tokens"] or 0),
                "total_tokens": int(r["total_tokens"] or 0),
                "cache_hit_ratio": round(cached_t / max(1, pt), 4) if pt > 0 else 0.0,
            }
        )

    day_summary = []
    for r in reversed(day_rows):
        pt = int(r["prompt_tokens"] or 0)
        cached_t = int(r["cached_tokens"] or 0)
        d_cost = cost_by_day.get(r["day"])
        day_summary.append(
            {
                "day": r["day"],
                "calls": int(r["calls"] or 0),
                "ok_calls": int(r["ok_calls"] or 0),
                "prompt_tokens": pt,
                "completion_tokens": int(r["completion_tokens"] or 0),
                "cached_tokens": cached_t,
                "cache_creation_tokens": int(r["cache_creation_tokens"] or 0),
                "reasoning_tokens": int(r["reasoning_tokens"] or 0),
                "total_tokens": int(r["total_tokens"] or 0),
                "cache_hit_ratio": round(cached_t / max(1, pt), 4) if pt > 0 else 0.0,
                "estimated_cost_rmb": round(d_cost[0], 6) if d_cost else 0.0,
            }
        )

    items = []
    for r in page_rows:
        d = dict(r)
        pt = int(d.get("prompt_tokens") or 0)
        ct = int(d.get("completion_tokens") or 0)
        if not d.get("total_tokens"):
            d["total_tokens"] = pt + ct
        if not d.get("scene_label"):
            _, lbl, cat = resolve_scene_meta(d.get("scene") or "", d.get("call_type") or "chat")
            d["scene_label"] = lbl
            if not d.get("scene_category"):
                d["scene_category"] = cat
        i_cost, i_cs, i_op, i_matched, i_badge = evaluate_call_cost_rmb(
            model=str(d.get("model") or ""),
            prompt_tokens=pt,
            cached_tokens=int(d.get("cached_tokens") or 0),
            cache_creation_tokens=int(d.get("cache_creation_tokens") or 0),
            completion_tokens=ct,
            reasoning_tokens=int(d.get("reasoning_tokens") or 0),
            created_at=str(d.get("created_at") or ""),
            rules=pricing_rules,
        )
        d["estimated_cost_rmb"] = round(i_cost, 6)
        d["cache_saved_rmb"] = round(i_cs, 6)
        d["off_peak_saved_rmb"] = round(i_op, 6)
        d["pricing_matched"] = i_matched
        d["pricing_badge"] = i_badge
        items.append(d)

    seen_scenes: Dict[str, Dict[str, str]] = {}
    for r in opt_scenes_raw:
        sc = r["scene"]
        if sc not in seen_scenes:
            seen_scenes[sc] = {
                "scene": sc,
                "label": r["scene_label"] or sc,
                "category": r["scene_category"] or "其他调用",
            }

    return {
        "total_calls": total_calls,
        "total_filtered": total_calls,
        "ok_calls": ok_calls,
        "failed_calls": failed_calls,
        "estimated_calls": estimated_calls,
        "success_rate": round(ok_calls / max(1, total_calls), 4) if total_calls else 1.0,
        "avg_latency_ms": avg_latency_ms,
        "total_prompt_tokens": total_prompt,
        "total_uncached_prompt_tokens": uncached_prompt,
        "total_completion_tokens": total_completion,
        "total_cached_tokens": total_cached,
        "total_cache_creation_tokens": total_cache_creation,
        "total_reasoning_tokens": total_reasoning,
        "total_tokens": total_tokens,
        "cache_hit_ratio": cache_hit_ratio,
        "estimated_cost_rmb": round(total_est_cost, 6),
        "cache_saved_rmb": round(total_cache_saved, 6),
        "off_peak_saved_rmb": round(total_offpeak_saved, 6),
        "unmatched_models": sorted(unmatched_models_set),
        "by_tier": tier_summary,
        "by_model": model_summary,
        "by_scene": scene_summary,
        "by_category": category_summary,
        "by_day": day_summary,
        "filter_options": {
            "models": opt_models,
            "scenes": list(seen_scenes.values()),
            "categories": opt_categories,
            "tiers": opt_tiers,
        },
        "items": items,
        "recent": items[:50],
        "limit": safe_limit,
        "offset": safe_offset,
        "log_file_path": str(_effective_usage_jsonl_path()),
    }


def export_llm_usage_logs(
    *,
    fmt: str = "csv",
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
) -> Tuple[bytes, str, str]:
    """Export filtered AI usage logs as CSV (UTF-8 BOM for Excel) or JSON."""
    safe_limit = max(1, min(50000, int(limit or 20000)))
    where_sql, params = _build_usage_where_clause(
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
    with db_session() as conn:
        rows = conn.execute(
            f"""
            SELECT id, created_at, scene_category, scene_label, scene, scene_detail,
                   tier, model, call_type, prompt_tokens, cached_tokens,
                   cache_creation_tokens, completion_tokens, reasoning_tokens,
                   total_tokens, usage_estimated, raw_usage_json, latency_ms, ok, error_msg
            FROM llm_usage_logs
            {where_sql}
            ORDER BY id DESC
            LIMIT ?
            """,
            [*params, safe_limit],
        ).fetchall()
    items = [dict(r) for r in rows]
    ts = datetime.now().strftime("%Y%m%d_%H%M%S")
    if fmt == "json":
        payload = {
            "exported_at": datetime.now().isoformat(timespec="seconds"),
            "count": len(items),
            "items": items,
        }
        return (
            json.dumps(payload, ensure_ascii=False, indent=2).encode("utf-8"),
            "application/json; charset=utf-8",
            f"moshu_ai_usage_{ts}.json",
        )

    buf = io.StringIO()
    writer = csv.writer(buf)
    writer.writerow(
        [
            "ID",
            "时间",
            "业务大类",
            "调用场景",
            "场景码",
            "场景明细",
            "档位",
            "模型",
            "调用方式",
            "输入Token(总)",
            "未命中缓存输入Token",
            "命中缓存Token",
            "缓存写入Token",
            "输出Token",
            "推理思考Token",
            "总Token",
            "是否估算",
            "耗时(ms)",
            "状态",
            "错误信息",
        ]
    )
    for it in items:
        pt = int(it.get("prompt_tokens") or 0)
        cached = int(it.get("cached_tokens") or 0)
        ct = int(it.get("completion_tokens") or 0)
        tot = int(it.get("total_tokens") or 0) or (pt + ct)
        writer.writerow(
            [
                it.get("id", ""),
                it.get("created_at", ""),
                it.get("scene_category", ""),
                it.get("scene_label", ""),
                it.get("scene", ""),
                it.get("scene_detail", ""),
                it.get("tier", ""),
                it.get("model", ""),
                it.get("call_type", ""),
                pt,
                max(0, pt - cached),
                cached,
                int(it.get("cache_creation_tokens") or 0),
                ct,
                int(it.get("reasoning_tokens") or 0),
                tot,
                "是" if it.get("usage_estimated") else "否",
                int(it.get("latency_ms") or 0),
                "成功" if it.get("ok") else "失败",
                it.get("error_msg", ""),
            ]
        )
    return (
        ("\ufeff" + buf.getvalue()).encode("utf-8"),
        "text/csv; charset=utf-8",
        f"moshu_ai_usage_{ts}.csv",
    )


def clear_llm_metrics(keep_days: Optional[int] = None) -> int:
    with db_session() as conn:
        if keep_days is not None and keep_days > 0:
            cutoff = (datetime.now() - timedelta(days=int(keep_days))).isoformat(timespec="seconds")
            cur = conn.execute("DELETE FROM llm_usage_logs WHERE created_at < ?", (cutoff,))
            return cur.rowcount
        cur = conn.execute("DELETE FROM llm_usage_logs")
        return cur.rowcount




# ==================== Web Search Adapter Layer ====================

def _is_dashscope_endpoint(base_url: str, model: str = "") -> bool:
    u = (base_url or "").strip().lower()
    if any(tok in u for tok in ("dashscope", "aliyuncs.com", "bailian")):
        return True
    return False


def _is_deepseek_endpoint(base_url: str, model: str = "") -> bool:
    u = (base_url or "").strip().lower()
    return "deepseek" in u


def _normalize_api_root(base_url: str) -> str:
    root = (base_url or "").strip().rstrip("/")
    if root.lower().endswith("/v1"):
        root = root[:-3].rstrip("/")
    return root


def _parse_bool_setting(val: Any, default: bool = False) -> bool:
    if isinstance(val, bool):
        return val
    if val is None:
        return default
    low = str(val).strip().lower()
    if low in ("true", "1", "yes", "on"):
        return True
    if low in ("false", "0", "no", "off", ""):
        return False
    return default


def _parse_web_search_max_results(settings: Dict[str, str], default: int = 5) -> int:
    try:
        n = int(settings.get("web_search_max_results", str(default)))
    except Exception:
        return default
    return max(1, min(20, n))


def _resolve_web_search_provider(base_url: str, settings: Dict[str, str], model: str = "") -> str:
    mode = str(settings.get("web_search_provider", "auto") or "auto").strip().lower()
    if mode == "off":
        return "off"
    if mode in ("dashscope", "deepseek"):
        return mode
    if _is_dashscope_endpoint(base_url, model):
        return "dashscope"
    if _is_deepseek_endpoint(base_url, model):
        return "deepseek"
    return "unsupported"


def _extract_web_search_query(messages: List[Dict[str, str]], max_len: int = 160) -> str:
    for msg in reversed(messages or []):
        if str(msg.get("role") or "").lower() == "user":
            content = str(msg.get("content") or "").strip()
            if content:
                compact = " ".join(content.split())
                return compact[:max_len]
    return ""


def _format_web_search_context(results: List[Dict[str, Any]]) -> str:
    if not results:
        return ""
    lines = ["【联网检索参考资料（仅供参考，请结合作品设定甄别，不要照搬无关信息）】"]
    for idx, item in enumerate(results, 1):
        title = str(item.get("title") or "未命名来源").strip()
        url = str(item.get("url") or "").strip()
        snippet = str(item.get("snippet") or item.get("summary") or "").strip()
        date = str(item.get("date") or item.get("published_at") or "").strip()
        header = f"{idx}. {title}" + (f"（{date}）" if date else "")
        lines.append(header)
        if url:
            lines.append(f"   链接：{url}")
        if snippet:
            lines.append(f"   摘要：{snippet[:320]}")
    return "\n".join(lines)


def _inject_web_search_context_into_messages(
    messages: List[Dict[str, str]],
    context_block: str,
) -> List[Dict[str, str]]:
    """Append search context to the last user message without mutating static system prefix."""
    if not context_block or not context_block.strip():
        return list(messages)
    new_msgs = [dict(m) for m in messages]
    for i in range(len(new_msgs) - 1, -1, -1):
        if str(new_msgs[i].get("role") or "").lower() == "user":
            prev = str(new_msgs[i].get("content") or "")
            sep = "\n\n" if prev.strip() else ""
            new_msgs[i]["content"] = f"{prev}{sep}{context_block}"
            return new_msgs
    new_msgs.append({"role": "user", "content": context_block})
    return new_msgs


async def _fetch_deepseek_web_search(
    query: str,
    api_key: str,
    base_url: str,
    count: int = 5,
    timeout: float = 12.0,
) -> List[Dict[str, Any]]:
    q = (query or "").strip()
    if not q or not (api_key or "").strip():
        return []
    root = _normalize_api_root(base_url)
    if not root:
        return []
    url = f"{root}/v1/tools/search"
    clamped_count = max(1, min(20, int(count or 5)))
    headers = {
        "Authorization": f"Bearer {api_key}",
        "Content-Type": "application/json",
    }
    payload = {"query": q, "count": clamped_count}
    try:
        async with httpx.AsyncClient(timeout=timeout) as http_client:
            resp = await http_client.post(url, headers=headers, json=payload)
            if resp.status_code >= 400:
                _logger.warning("DeepSeek web search failed with status %s for query=%r", resp.status_code, q[:60])
                return []
            data = resp.json()
    except Exception as exc:
        _logger.warning("DeepSeek web search error: %s", exc)
        return []

    raw_items = None
    if isinstance(data, dict):
        for key in ("results", "data", "items", "web_pages"):
            if isinstance(data.get(key), list):
                raw_items = data[key]
                break
        if raw_items is None and isinstance(data.get("data"), dict):
            for key in ("results", "items", "web_pages"):
                if isinstance(data["data"].get(key), list):
                    raw_items = data["data"][key]
                    break
    elif isinstance(data, list):
        raw_items = data

    if not raw_items:
        return []

    normalized: List[Dict[str, Any]] = []
    for it in raw_items[:clamped_count]:
        if not isinstance(it, dict):
            continue
        title = str(it.get("title") or it.get("name") or "").strip()
        item_url = str(it.get("url") or it.get("link") or "").strip()
        snippet = str(it.get("snippet") or it.get("summary") or it.get("content") or it.get("description") or "").strip()
        date = str(it.get("date") or it.get("published_at") or it.get("publish_time") or "").strip()
        if title or item_url or snippet:
            normalized.append({
                "title": title,
                "url": item_url,
                "snippet": snippet,
                "date": date,
            })
    return normalized


async def _prepare_web_search(
    messages: List[Dict[str, str]],
    *,
    base_url: str,
    api_key: str,
    model: str,
    settings: Dict[str, str],
    enable_web_search: Optional[bool] = None,
) -> Tuple[List[Dict[str, str]], Dict[str, Any], Dict[str, Any]]:
    if enable_web_search is None:
        effective_enabled = _parse_bool_setting(settings.get("web_search_enabled"), default=False)
    else:
        effective_enabled = bool(enable_web_search)

    if not effective_enabled:
        return messages, {}, {"enabled": False, "provider": "none", "hits": 0, "sources": []}

    provider = _resolve_web_search_provider(base_url, settings, model)
    if provider == "off":
        _logger.info("Web search disabled by web_search_provider='off'")
        return messages, {}, {"enabled": False, "provider": "off", "hits": 0, "sources": []}

    if provider == "dashscope":
        extra_search = {
            "enable_search": True,
            "search_options": {
                "search_strategy": "standard",
                "enable_source": True,
            },
        }
        return messages, extra_search, {"enabled": True, "provider": "dashscope", "hits": 0, "sources": []}

    if provider == "deepseek":
        query = _extract_web_search_query(messages)
        max_results = _parse_web_search_max_results(settings, default=5)
        results = await _fetch_deepseek_web_search(
            query=query,
            api_key=api_key,
            base_url=base_url,
            count=max_results,
        )
        if results:
            ctx_block = _format_web_search_context(results)
            eff_msgs = _inject_web_search_context_into_messages(messages, ctx_block)
            return eff_msgs, {}, {"enabled": True, "provider": "deepseek", "hits": len(results), "sources": results}
        return messages, {}, {"enabled": True, "provider": "deepseek", "hits": 0, "sources": []}

    _logger.info("Web search skipped: unsupported provider/endpoint base_url=%s model=%s", base_url, model)
    return messages, {}, {"enabled": False, "provider": "unsupported", "hits": 0, "sources": []}


LOCAL_LLM_CTX_LIMIT_DEFAULT = 12288
_DEFAULT_LOCAL_QWEN_PROFILES: Dict[str, Dict[str, Any]] = {
    "prose": {"temperature": 0.90, "top_p": 0.95, "presence_penalty": 0.40, "repeat_penalty": 1.08, "max_tokens_default": 2200, "max_tokens_max": 3000},
    "outline": {"temperature": 0.82, "top_p": 0.92, "presence_penalty": 0.45, "repeat_penalty": 1.08, "max_tokens_default": 3200, "max_tokens_max": 4000},
    "setting": {"temperature": 0.78, "top_p": 0.90, "presence_penalty": 0.40, "repeat_penalty": 1.08, "max_tokens_default": 2600, "max_tokens_max": 3200},
    "polish": {"temperature": 0.70, "top_p": 0.90, "presence_penalty": 0.30, "repeat_penalty": 1.05, "max_tokens_default": 1800, "max_tokens_max": 3000},
    "dialogue": {"temperature": 0.92, "top_p": 0.95, "presence_penalty": 0.50, "repeat_penalty": 1.10, "max_tokens_default": 1000, "max_tokens_max": 1200},
}


def _load_local_qwen_profiles() -> Dict[str, Dict[str, Any]]:
    """Load local Qwen sampling profiles from shared/engine_rules.json with safe defaults."""
    profiles = {k: dict(v) for k, v in _DEFAULT_LOCAL_QWEN_PROFILES.items()}
    try:
        rules_path = Path(__file__).resolve().parents[3] / "shared" / "engine_rules.json"
        if rules_path.exists():
            data = json.loads(rules_path.read_text(encoding="utf-8"))
            cfg = data.get("local_qwen_sampling_profiles") if isinstance(data, dict) else None
            raw_profiles = cfg.get("profiles") if isinstance(cfg, dict) else None
            if isinstance(raw_profiles, dict):
                for task_key, fallback_vals in profiles.items():
                    override = raw_profiles.get(task_key)
                    if isinstance(override, dict):
                        for field, default_val in fallback_vals.items():
                            if override.get(field) is not None:
                                fallback_vals[field] = type(default_val)(override[field])
    except Exception:
        pass
    return profiles


_LOCAL_QWEN_PROFILES: Dict[str, Dict[str, Any]] = _load_local_qwen_profiles()


def classify_local_sampling_task(scene: str = "") -> str:
    s = (scene or "").strip().lower()
    if any(k in s for k in ("dialogue", "voice")):
        return "dialogue"
    if any(k in s for k in ("rewrite", "polish", "de_ai", "patch", "refine", "repair")):
        return "polish"
    if any(k in s for k in ("world", "character", "asset", "entity", "architect", "lore")):
        return "setting"
    if any(k in s for k in ("outline", "beat_plan", "audit", "director_plan", "summary", "plan", "beat_sheet")):
        return "outline"
    return "prose"


def apply_local_sampling_and_ctx_guard(
    kwargs: Dict[str, Any],
    messages: List[Dict[str, str]],
    *,
    scene: str = "",
    settings: Optional[Dict[str, str]] = None,
    top_p: Optional[float] = None,
    repeat_penalty: Optional[float] = None,
    seed: Optional[int] = None,
) -> Dict[str, Any]:
    cfg = settings or {}
    task = classify_local_sampling_task(scene)
    prof = _LOCAL_QWEN_PROFILES[task]
    is_probe = "settings.test" in (scene or "").lower()
    if not is_probe:
        temp = float(kwargs.get("temperature") if kwargs.get("temperature") is not None else prof["temperature"])
        if temp < 0.70:
            temp = float(prof["temperature"])
        kwargs["temperature"] = temp
        kwargs["top_p"] = float(top_p if top_p is not None else prof["top_p"])
        pp = kwargs.get("presence_penalty")
        if pp is None or float(pp) <= 0:
            kwargs["presence_penalty"] = float(prof["presence_penalty"])
        else:
            kwargs["presence_penalty"] = float(pp)
        kwargs.pop("frequency_penalty", None)
        rp = float(repeat_penalty if repeat_penalty is not None else prof["repeat_penalty"])
        eb = dict(kwargs.get("extra_body") or {})
        eb["repeat_penalty"] = rp
        eb["repeat_last_n"] = 256
        kwargs["extra_body"] = eb
    elif top_p is not None:
        kwargs["top_p"] = float(top_p)
    if seed is not None and int(seed) >= 0:
        kwargs["seed"] = int(seed)
    try:
        ctx_limit = int(cfg.get("local_llm_ctx_limit") or LOCAL_LLM_CTX_LIMIT_DEFAULT)
    except Exception:
        ctx_limit = LOCAL_LLM_CTX_LIMIT_DEFAULT
    prompt_est = _estimate_messages_tokens(messages)
    avail = max(256, ctx_limit - prompt_est - 128)
    req_max = int(kwargs.get("max_tokens") or prof["max_tokens_default"])
    if not is_probe:
        req_max = min(req_max, int(prof["max_tokens_max"]))
    kwargs["max_tokens"] = min(req_max, avail)
    return kwargs


def _downgrade_extra_body_on_error(call_kwargs: Dict[str, Any], err_low: str) -> bool:
    extra = call_kwargs.get("extra_body")
    if not isinstance(extra, dict) or not extra:
        return False
    def _apply_updated(keys_to_pop):
        updated = dict(extra)
        removed = False
        for k in keys_to_pop:
            if k in updated:
                updated.pop(k, None)
                removed = True
        if not removed:
            return False
        if updated:
            call_kwargs["extra_body"] = updated
        else:
            call_kwargs.pop("extra_body", None)
        return True
    has_thinking = ("enable_thinking" in extra) or ("thinking" in extra)
    if has_thinking and any(k in err_low for k in ("enable_thinking", "thinking")):
        return _apply_updated(("enable_thinking", "thinking"))
    has_repeat = ("repeat_penalty" in extra) or ("repeat_last_n" in extra)
    if has_repeat and ("repeat_penalty" in err_low or "repeat_last_n" in err_low):
        return _apply_updated(("repeat_penalty", "repeat_last_n"))
    has_search = ("enable_search" in extra) or ("search_options" in extra)
    if has_search and any(k in err_low for k in ("enable_search", "search_options", "unknown parameter", "unrecognized")):
        return _apply_updated(("enable_search", "search_options"))
    if any(k in err_low for k in ("extra_body", "unknown parameter", "unrecognized")):
        if has_thinking:
            return _apply_updated(("enable_thinking", "thinking"))
        if has_repeat:
            return _apply_updated(("repeat_penalty", "repeat_last_n"))
    return False


async def chat_completion(
    messages: List[Dict[str, str]],
    temperature: float = 0.75,
    max_tokens: Optional[int] = None,
    use_fast: bool = False,
    tier: ModelTier = "writer",
    json_mode: bool = False,
    frequency_penalty: Optional[float] = None,
    presence_penalty: Optional[float] = None,
    top_p: Optional[float] = None,
    repeat_penalty: Optional[float] = None,
    seed: Optional[int] = None,
    scene: str = "",
    scene_detail: str = "",
    enable_web_search: Optional[bool] = None,
) -> str:
    settings = load_settings()
    effective_tier: ModelTier = "fast" if use_fast else tier
    api_key, base_url, _ = _resolve_tier_endpoint(settings, tier=tier, use_fast=use_fast)
    client, model = _get_llm_client(settings, tier=tier, use_fast=use_fast)
    eff_messages, search_extra, search_meta = await _prepare_web_search(
        messages,
        base_url=base_url,
        api_key=api_key,
        model=model,
        settings=settings,
        enable_web_search=enable_web_search,
    )
    eff_scene = (scene or "").strip() or (_CURRENT_LLM_SCENE.get() or "").strip() or _infer_caller_scene()
    eff_detail = (scene_detail or _CURRENT_LLM_SCENE_DETAIL.get() or "").strip()
    if search_meta.get("enabled"):
        s_tag = f"[联网:{search_meta['provider']}/{search_meta.get('hits', 0)}]" if search_meta.get("provider") == "deepseek" else f"[联网:{search_meta['provider']}]"
        eff_detail = f"{eff_detail} {s_tag}".strip()
    kwargs: Dict[str, Any] = {
        "model": model,
        "messages": eff_messages,
        "temperature": temperature,
    }
    if max_tokens:
        kwargs["max_tokens"] = max_tokens
    if json_mode:
        kwargs["response_format"] = {"type": "json_object"}
    if frequency_penalty is not None:
        kwargs["frequency_penalty"] = frequency_penalty
    if presence_penalty is not None:
        kwargs["presence_penalty"] = presence_penalty
    if top_p is not None:
        kwargs["top_p"] = top_p
    if seed is not None and int(seed) >= 0:
        kwargs["seed"] = int(seed)
    thinking_extra, _ = _resolve_thinking_control(model, effective_tier, settings)
    merged_extra: Dict[str, Any] = {}
    if thinking_extra:
        merged_extra.update(thinking_extra)
    if search_extra:
        merged_extra.update(search_extra)
    if repeat_penalty is not None:
        merged_extra["repeat_penalty"] = repeat_penalty
    if merged_extra:
        kwargs["extra_body"] = merged_extra
    if is_local_llm_url(base_url):
        apply_local_sampling_and_ctx_guard(kwargs, eff_messages, scene=eff_scene, settings=settings, top_p=top_p, repeat_penalty=repeat_penalty, seed=seed)

    sem = _get_tier_semaphore(effective_tier)
    async with sem:
        t0 = time.perf_counter()
        last_exc: Optional[Exception] = None
        for attempt in range(4):
            try:
                resp = await client.chat.completions.create(**kwargs)
                raw_u_obj = getattr(resp, "usage", None)
                raw_usage_str = _serialize_raw_usage(raw_u_obj)
                pt, ct, cached_t, cache_create_t, reasoning_t, tot_t, has_real = _extract_usage_details(
                    raw_u_obj
                )
                choice = resp.choices[0] if resp.choices else None
                msg = choice.message if choice else None
                content = (msg.content or "") if msg else ""
                if not content.strip() and kwargs.get("max_tokens") and choice and getattr(choice, "finish_reason", None) == "length":
                    # Reasoning models may spend the whole max_tokens budget on thinking; retry without cap
                    kwargs.pop("max_tokens", None)
                    resp = await client.chat.completions.create(**kwargs)
                    raw_u_obj2 = getattr(resp, "usage", None)
                    if raw_u_obj2 is not None:
                        raw_usage_str = _serialize_raw_usage(raw_u_obj2)
                    pt2, ct2, cached2, cc2, reas2, tot2, has_real2 = _extract_usage_details(
                        raw_u_obj2
                    )
                    pt += pt2
                    ct += ct2
                    cached_t += cached2
                    cache_create_t += cc2
                    reasoning_t += reas2
                    tot_t += tot2
                    has_real = has_real or has_real2
                    choice = resp.choices[0] if resp.choices else None
                    msg = choice.message if choice else None
                    content = (msg.content or "") if msg else ""
                if not content.strip() and msg is not None:
                    # Fallback if an OpenAI-compatible reasoning proxy only populated reasoning_content
                    rc = getattr(msg, "reasoning_content", None)
                    if not rc and hasattr(msg, "model_extra") and isinstance(msg.model_extra, dict):
                        rc = msg.model_extra.get("reasoning_content")
                    if isinstance(rc, str) and rc.strip():
                        content = rc
                estimated = False
                if not has_real:
                    pt = _estimate_messages_tokens(messages)
                    ct = _estimate_text_tokens(content)
                    tot_t = pt + ct
                    estimated = True
                _record_llm_usage(
                    tier=effective_tier,
                    model=model,
                    call_type="json" if json_mode else "chat",
                    latency_ms=int((time.perf_counter() - t0) * 1000),
                    prompt_tokens=pt,
                    completion_tokens=ct,
                    cached_tokens=cached_t,
                    cache_creation_tokens=cache_create_t,
                    reasoning_tokens=reasoning_t,
                    total_tokens=tot_t,
                    usage_estimated=estimated,
                    raw_usage_json=raw_usage_str,
                    scene=eff_scene,
                    scene_detail=eff_detail,
                    ok=True,
                )
                return content
            except Exception as exc:
                last_exc = exc
                err_low = str(exc).lower()
                # Gracefully downgrade if upstream proxy/reasoning model rejects penalty params
                if (
                    ("frequency_penalty" in kwargs or "presence_penalty" in kwargs)
                    and ("frequency_penalty" in err_low or "presence_penalty" in err_low or "unknown parameter" in err_low or "unsupported" in err_low)
                ):
                    kwargs.pop("frequency_penalty", None)
                    kwargs.pop("presence_penalty", None)
                    continue
                # Gracefully downgrade if upstream proxy/reasoning model does not support thinking / extra_body
                if _downgrade_extra_body_on_error(kwargs, err_low):
                    continue
                # Gracefully downgrade if upstream proxy/reasoning model does not support response_format
                if kwargs.get("response_format") and (
                    "response_format" in err_low
                    or "json_object" in err_low
                    or "400" in err_low
                ):
                    kwargs.pop("response_format", None)
                    continue
                if _is_retryable_exception(exc) and attempt < 3:
                    backoff = (1.4 * (2 ** attempt)) + random.uniform(0.1, 0.5)
                    await asyncio.sleep(backoff)
                else:
                    _record_llm_usage(
                        tier=effective_tier,
                        model=model,
                        call_type="json" if json_mode else "chat",
                        latency_ms=int((time.perf_counter() - t0) * 1000),
                        scene=eff_scene,
                        scene_detail=eff_detail,
                        ok=False,
                        error_msg=str(exc),
                    )
                    raise
        _record_llm_usage(
            tier=effective_tier,
            model=model,
            call_type="json" if json_mode else "chat",
            latency_ms=int((time.perf_counter() - t0) * 1000),
            scene=eff_scene,
            scene_detail=eff_detail,
            ok=False,
            error_msg=str(last_exc),
        )
        raise last_exc  # type: ignore[misc]


async def chat_completion_json(
    messages: List[Dict[str, str]],
    *,
    temperature: float = 0.3,
    tier: ModelTier = "architect",
    use_fast: bool = False,
    expect_array: bool = False,
    scene: str = "",
    scene_detail: str = "",
    enable_web_search: Optional[bool] = None,
) -> Optional[Any]:
    """Structured JSON completion with native json_mode (auto-fallback), T1->T2 retry, and unified parser."""
    eff_scene = (scene or "").strip() or (_CURRENT_LLM_SCENE.get() or "").strip() or _infer_caller_scene()
    eff_detail = (scene_detail or _CURRENT_LLM_SCENE_DETAIL.get() or "").strip()
    raw = await chat_completion(
        messages,
        temperature=temperature,
        tier=tier,
        use_fast=use_fast,
        json_mode=not expect_array,
        scene=eff_scene,
        scene_detail=eff_detail,
        enable_web_search=enable_web_search,
    )
    if not raw or not raw.strip():
        if tier == "architect":
            raw = await chat_completion(
                messages,
                temperature=temperature,
                tier="writer",
                json_mode=not expect_array,
                scene=eff_scene,
                scene_detail=eff_detail,
                enable_web_search=enable_web_search,
            )
    parsed = parse_json_robust(raw, expect_array=expect_array)
    if parsed is not None:
        return parsed
    if tier == "architect":
        raw2 = await chat_completion(
            messages,
            temperature=temperature,
            tier="writer",
            json_mode=False,
            scene=eff_scene,
            scene_detail=eff_detail,
            enable_web_search=enable_web_search,
        )
        return parse_json_robust(raw2, expect_array=expect_array)
    return None


_OPEN_THINK = "<think>"
_CLOSE_THINK = "</think>"


class ThinkTagStreamFilter:
    """Streaming state machine that strips <think>...</think> blocks cleanly across arbitrary chunk boundaries."""

    def __init__(self) -> None:
        self.in_think = False
        self._buf = ""
        self._emitted_any = False

    def feed(self, chunk: str) -> str:
        if not chunk:
            return ""
        self._buf += chunk
        out_parts: List[str] = []

        while self._buf:
            low = self._buf.lower()
            if not self.in_think:
                idx = low.find(_OPEN_THINK)
                if idx != -1:
                    if idx > 0:
                        out_parts.append(self._buf[:idx])
                        self._emitted_any = True
                    self._buf = self._buf[idx + len(_OPEN_THINK) :]
                    self.in_think = True
                    continue
                # Hold any trailing partial prefix of "<think>"
                hold = 0
                max_check = min(len(self._buf), len(_OPEN_THINK) - 1)
                for k in range(max_check, 0, -1):
                    if _OPEN_THINK.startswith(low[-k:]):
                        hold = k
                        break
                emit_len = len(self._buf) - hold
                if emit_len > 0:
                    out_parts.append(self._buf[:emit_len])
                    self._emitted_any = True
                    self._buf = self._buf[emit_len:]
                break
            else:
                idx = low.find(_CLOSE_THINK)
                if idx != -1:
                    self._buf = self._buf[idx + len(_CLOSE_THINK) :]
                    if not self._emitted_any:
                        self._buf = self._buf.lstrip("\r\n")
                    self.in_think = False
                    continue
                # Discard thinking content, keeping only up to len("</think>") - 1 tail chars
                keep = len(_CLOSE_THINK) - 1
                if len(self._buf) > keep:
                    self._buf = self._buf[-keep:]
                break

        return "".join(out_parts)

    def flush(self) -> str:
        if self.in_think:
            self._buf = ""
            return ""
        rem = self._buf
        self._buf = ""
        return rem


_HYBRID_DEEPSEEK_MODELS = (
    "deepseek-flash",
    "deepseek-v4-flash",
    "deepseek-v4.1-flash",
    "deepseek-v4-pro",
    "deepseek-v3.1",
    "deepseek-v3.2",
)

_HYBRID_QWEN_MODELS = (
    "qwen3",
    "qwen-flash",
    "qwen-plus",
    "qwen-turbo",
    "qwen-max",
)


def _is_hybrid_deepseek_model(model: str) -> bool:
    low = (model or "").strip().lower()
    if not low or "deepseek-chat" in low or "deepseek-reasoner" in low:
        return False
    return any(tok in low for tok in _HYBRID_DEEPSEEK_MODELS)


def _is_hybrid_qwen_model(model: str) -> bool:
    low = (model or "").strip().lower()
    return any(tok in low for tok in _HYBRID_QWEN_MODELS)


def _resolve_thinking_control(
    model: str,
    effective_tier: ModelTier,
    settings: Dict[str, str],
) -> Tuple[Optional[Dict[str, Any]], Optional[bool]]:
    """Resolve optional extra_body for hybrid thinking models (DeepSeek V4 Flash/Pro, Qwen3/Flash).

    Returns (extra_body_or_none, explicit_thinking_enabled_bool_or_none).
    """
    key_map = {
        "architect": "architect_thinking_mode",
        "writer": "writer_thinking_mode",
        "fast": "fast_thinking_mode",
    }
    mode = str(settings.get(key_map.get(effective_tier, "writer_thinking_mode"), "auto") or "auto").strip().lower()
    if mode == "default":
        return None, None

    target_enabled: Optional[bool] = None
    if mode == "enabled":
        target_enabled = True
    elif mode == "disabled":
        target_enabled = False
    elif mode == "auto":
        if _is_hybrid_deepseek_model(model):
            target_enabled = effective_tier == "architect"

    if target_enabled is None:
        return None, None

    if _is_hybrid_qwen_model(model):
        return {"enable_thinking": target_enabled}, target_enabled
    return {"thinking": {"type": "enabled" if target_enabled else "disabled"}}, target_enabled


DEFAULT_USD_TO_CNY = 7.2

DEFAULT_LLM_PRICING_RULES: List[Dict[str, Any]] = [
    {
        "pattern": "deepseek-flash",
        "label": "DeepSeek-V4.1-Flash（分时5折）",
        "currency": "CNY",
        "inputPer1M": 2.0,
        "cachedPer1M": 0.04,
        "cacheCreationPer1M": 0.0,
        "outputPer1M": 8.0,
        "peakSchedule": {
            "enabled": True,
            "mode": "deepseek_cn_workday",
            "offPeakStart": "00:30",
            "offPeakEnd": "08:30",
            "offPeakRates": {
                "inputPer1M": 1.0,
                "cachedPer1M": 0.02,
                "cacheCreationPer1M": 0.0,
                "outputPer1M": 4.0,
            },
        },
    },
    {
        "pattern": "deepseek-v4-flash",
        "label": "DeepSeek-V4-Flash（旧别名·分时5折）",
        "currency": "CNY",
        "inputPer1M": 2.0,
        "cachedPer1M": 0.04,
        "cacheCreationPer1M": 0.0,
        "outputPer1M": 8.0,
        "peakSchedule": {
            "enabled": True,
            "mode": "deepseek_cn_workday",
            "offPeakStart": "00:30",
            "offPeakEnd": "08:30",
            "offPeakRates": {
                "inputPer1M": 1.0,
                "cachedPer1M": 0.02,
                "cacheCreationPer1M": 0.0,
                "outputPer1M": 4.0,
            },
        },
    },
    {
        "pattern": "deepseek-v4-pro",
        "label": "DeepSeek-V4-Pro（分时5折）",
        "currency": "CNY",
        "inputPer1M": 9.0,
        "cachedPer1M": 0.30,
        "cacheCreationPer1M": 0.0,
        "outputPer1M": 27.0,
        "peakSchedule": {
            "enabled": True,
            "mode": "deepseek_cn_workday",
            "offPeakStart": "00:30",
            "offPeakEnd": "08:30",
            "offPeakRates": {
                "inputPer1M": 4.5,
                "cachedPer1M": 0.15,
                "cacheCreationPer1M": 0.0,
                "outputPer1M": 13.5,
            },
        },
    },
    {
        "pattern": "deepseek-reasoner",
        "label": "DeepSeek Reasoner（兼容V4-Flash·分时5折）",
        "currency": "CNY",
        "inputPer1M": 2.0,
        "cachedPer1M": 0.04,
        "cacheCreationPer1M": 0.0,
        "outputPer1M": 8.0,
        "peakSchedule": {
            "enabled": True,
            "mode": "deepseek_cn_workday",
            "offPeakStart": "00:30",
            "offPeakEnd": "08:30",
            "offPeakRates": {
                "inputPer1M": 1.0,
                "cachedPer1M": 0.02,
                "cacheCreationPer1M": 0.0,
                "outputPer1M": 4.0,
            },
        },
    },
    {
        "pattern": "deepseek-chat",
        "label": "DeepSeek Chat（兼容V4-Flash·分时5折）",
        "currency": "CNY",
        "inputPer1M": 2.0,
        "cachedPer1M": 0.04,
        "cacheCreationPer1M": 0.0,
        "outputPer1M": 8.0,
        "peakSchedule": {
            "enabled": True,
            "mode": "deepseek_cn_workday",
            "offPeakStart": "00:30",
            "offPeakEnd": "08:30",
            "offPeakRates": {
                "inputPer1M": 1.0,
                "cachedPer1M": 0.02,
                "cacheCreationPer1M": 0.0,
                "outputPer1M": 4.0,
            },
        },
    },
    {
        "pattern": "qwen-flash",
        "label": "通义 Qwen-Flash（输入长度阶梯）",
        "currency": "CNY",
        "inputPer1M": 0.15,
        "cachedPer1M": 0.03,
        "cacheCreationPer1M": 0.188,
        "outputPer1M": 1.5,
        "contextTiers": [
            {
                "label": "≤128K",
                "maxPromptTokens": 128000,
                "inputPer1M": 0.15,
                "cachedPer1M": 0.03,
                "cacheCreationPer1M": 0.188,
                "outputPer1M": 1.5,
            },
            {
                "label": "128K–256K",
                "maxPromptTokens": 256000,
                "inputPer1M": 0.30,
                "cachedPer1M": 0.06,
                "cacheCreationPer1M": 0.375,
                "outputPer1M": 3.0,
            },
            {
                "label": "256K–1M",
                "maxPromptTokens": 1000000,
                "inputPer1M": 0.60,
                "cachedPer1M": 0.12,
                "cacheCreationPer1M": 0.75,
                "outputPer1M": 6.0,
            },
        ],
    },
    {
        "pattern": "qwen-plus",
        "label": "通义 Qwen-Plus（输入长度阶梯）",
        "currency": "CNY",
        "inputPer1M": 0.8,
        "cachedPer1M": 0.16,
        "cacheCreationPer1M": 1.0,
        "outputPer1M": 2.0,
        "contextTiers": [
            {
                "label": "≤128K",
                "maxPromptTokens": 128000,
                "inputPer1M": 0.8,
                "cachedPer1M": 0.16,
                "cacheCreationPer1M": 1.0,
                "outputPer1M": 2.0,
            },
            {
                "label": "128K–256K",
                "maxPromptTokens": 256000,
                "inputPer1M": 2.4,
                "cachedPer1M": 0.48,
                "cacheCreationPer1M": 3.0,
                "outputPer1M": 6.0,
            },
            {
                "label": "256K–1M",
                "maxPromptTokens": 1000000,
                "inputPer1M": 4.8,
                "cachedPer1M": 0.96,
                "cacheCreationPer1M": 6.0,
                "outputPer1M": 12.0,
            },
        ],
    },
    {
        "pattern": "qwen-max",
        "label": "通义 Qwen-Max",
        "currency": "CNY",
        "inputPer1M": 2.4,
        "cachedPer1M": 0.48,
        "cacheCreationPer1M": 3.0,
        "outputPer1M": 9.6,
    },
    {
        "pattern": "qwen-turbo",
        "label": "通义 Qwen-Turbo",
        "currency": "CNY",
        "inputPer1M": 0.3,
        "cachedPer1M": 0.06,
        "cacheCreationPer1M": 0.375,
        "outputPer1M": 0.6,
    },
    {
        "pattern": "qwen3",
        "label": "通义 Qwen3",
        "currency": "CNY",
        "inputPer1M": 0.8,
        "cachedPer1M": 0.16,
        "cacheCreationPer1M": 1.0,
        "outputPer1M": 2.4,
    },
    {"pattern": "glm-4-flash", "label": "智谱 GLM-4-Flash", "currency": "CNY", "inputPer1M": 0.1, "cachedPer1M": 0.05, "cacheCreationPer1M": 0.0, "outputPer1M": 0.1},
    {"pattern": "glm-4", "label": "智谱 GLM-4 / Plus", "currency": "CNY", "inputPer1M": 5.0, "cachedPer1M": 1.0, "cacheCreationPer1M": 0.0, "outputPer1M": 5.0},
    {"pattern": "moonshot", "label": "Kimi Moonshot", "currency": "CNY", "inputPer1M": 12.0, "cachedPer1M": 3.0, "cacheCreationPer1M": 0.0, "outputPer1M": 12.0},
    {"pattern": "kimi", "label": "Kimi K2", "currency": "CNY", "inputPer1M": 4.0, "cachedPer1M": 1.0, "cacheCreationPer1M": 0.0, "outputPer1M": 16.0},
    {"pattern": "doubao", "label": "豆包 Doubao", "currency": "CNY", "inputPer1M": 0.8, "cachedPer1M": 0.16, "cacheCreationPer1M": 0.0, "outputPer1M": 2.0},
    {"pattern": "gpt-4o-mini", "label": "GPT-4o Mini", "currency": "CNY", "inputPer1M": 1.1, "cachedPer1M": 0.55, "cacheCreationPer1M": 0.0, "outputPer1M": 4.4},
    {"pattern": "gpt-4o", "label": "GPT-4o", "currency": "CNY", "inputPer1M": 18.0, "cachedPer1M": 9.0, "cacheCreationPer1M": 0.0, "outputPer1M": 72.0},
    {"pattern": "claude-3-7", "label": "Claude 3.7 Sonnet", "currency": "CNY", "inputPer1M": 21.6, "cachedPer1M": 2.16, "cacheCreationPer1M": 27.0, "outputPer1M": 108.0},
    {"pattern": "claude-3-5", "label": "Claude 3.5 Sonnet", "currency": "CNY", "inputPer1M": 21.6, "cachedPer1M": 2.16, "cacheCreationPer1M": 27.0, "outputPer1M": 108.0},
    {"pattern": "gemini-2.5-pro", "label": "Gemini 2.5 Pro", "currency": "CNY", "inputPer1M": 9.0, "cachedPer1M": 2.25, "cacheCreationPer1M": 0.0, "outputPer1M": 72.0},
    {"pattern": "gemini-2.5-flash", "label": "Gemini 2.5 Flash", "currency": "CNY", "inputPer1M": 1.1, "cachedPer1M": 0.28, "cacheCreationPer1M": 0.0, "outputPer1M": 4.4},
    {"pattern": "bge-m3", "label": "Embedding (BGE-M3)", "currency": "CNY", "inputPer1M": 0.07, "cachedPer1M": 0.07, "cacheCreationPer1M": 0.0, "outputPer1M": 0.0},
    {"pattern": "text-embedding", "label": "OpenAI Embedding", "currency": "CNY", "inputPer1M": 0.15, "cachedPer1M": 0.15, "cacheCreationPer1M": 0.0, "outputPer1M": 0.0},
]


def load_llm_pricing_rules() -> List[Dict[str, Any]]:
    """Load persisted model pricing rules from settings, falling back to DEFAULT_LLM_PRICING_RULES."""
    cfg = load_settings()
    raw = str(cfg.get("llm_pricing_rules_json") or "").strip()
    if raw:
        try:
            parsed = json.loads(raw)
            if isinstance(parsed, list) and parsed:
                valid = [x for x in parsed if isinstance(x, dict) and str(x.get("pattern") or "").strip()]
                if valid:
                    return valid
        except Exception:
            pass
    return json.loads(json.dumps(DEFAULT_LLM_PRICING_RULES))


def save_llm_pricing_rules(rules: List[Dict[str, Any]]) -> List[Dict[str, Any]]:
    cleaned = [x for x in (rules or []) if isinstance(x, dict) and str(x.get("pattern") or "").strip()]
    with db_session() as conn:
        conn.execute(
            "INSERT INTO settings (key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value",
            ("llm_pricing_rules_json", json.dumps(cleaned, ensure_ascii=False)),
        )
    invalidate_settings_cache()
    return cleaned


def reset_llm_pricing_rules() -> List[Dict[str, Any]]:
    with db_session() as conn:
        conn.execute("DELETE FROM settings WHERE key = 'llm_pricing_rules_json'")
    invalidate_settings_cache()
    return json.loads(json.dumps(DEFAULT_LLM_PRICING_RULES))


def _match_pricing_rule(model: str, rules: List[Dict[str, Any]]) -> Optional[Dict[str, Any]]:
    low = (model or "").strip().lower()
    if not low:
        return None
    for r in rules:
        if str(r.get("pattern") or "").strip().lower() == low:
            return r
    best: Optional[Dict[str, Any]] = None
    best_len = -1
    for r in rules:
        pat = str(r.get("pattern") or "").strip().lower()
        if pat and pat in low and len(pat) > best_len:
            best = r
            best_len = len(pat)
    return best


def _parse_hhmm_minutes(val: Any, default_min: int) -> int:
    s = str(val or "").strip()
    if ":" in s:
        parts = s.split(":", 1)
        try:
            h = max(0, min(23, int(parts[0])))
            m = max(0, min(59, int(parts[1])))
            return h * 60 + m
        except Exception:
            pass
    return default_min


def _is_off_peak_timestamp(created_at: str, schedule: Dict[str, Any]) -> bool:
    """Evaluate whether a local ISO timestamp falls into an off-peak window."""
    if not isinstance(schedule, dict) or not schedule.get("enabled"):
        return False
    s = str(created_at or "").strip()
    try:
        dt = datetime.fromisoformat(s.replace(" ", "T")[:19])
    except Exception:
        return False
    mins = dt.hour * 60 + dt.minute
    mode = str(schedule.get("mode") or "deepseek_cn_workday").strip()
    if mode == "deepseek_cn_workday":
        if dt.weekday() >= 5:
            return True
        is_peak = (9 * 60 <= mins < 12 * 60) or (14 * 60 <= mins < 18 * 60)
        return not is_peak
    start_m = _parse_hhmm_minutes(schedule.get("offPeakStart"), 30)
    end_m = _parse_hhmm_minutes(schedule.get("offPeakEnd"), 8 * 60 + 30)
    if start_m <= end_m:
        return start_m <= mins < end_m
    return mins >= start_m or mins < end_m


def evaluate_call_cost_rmb(
    *,
    model: str,
    prompt_tokens: int,
    cached_tokens: int,
    cache_creation_tokens: int,
    completion_tokens: int,
    reasoning_tokens: int,
    created_at: str,
    rules: List[Dict[str, Any]],
) -> Tuple[float, float, float, bool, str]:
    """Compute (cost_rmb, cache_saved_rmb, off_peak_saved_rmb, matched, pricing_badge) for one AI call."""
    rule = _match_pricing_rule(model, rules)
    if not rule:
        return 0.0, 0.0, 0.0, False, ""

    fx = DEFAULT_USD_TO_CNY if str(rule.get("currency") or "CNY").upper() == "USD" else 1.0
    pt = max(0, int(prompt_tokens or 0))
    cached = min(pt, max(0, int(cached_tokens or 0)))
    uncached = max(0, pt - cached)
    cc = max(0, int(cache_creation_tokens or 0))
    ct = max(0, int(completion_tokens or 0))
    reas = min(ct, max(0, int(reasoning_tokens or 0)))
    vis_ct = max(0, ct - reas)

    def _safe_int(val: Any, default: int = 0) -> int:
        if val is None or isinstance(val, bool):
            return default
        if isinstance(val, (int, float)):
            return int(val)
        try:
            s = str(val).strip()
            return int(float(s)) if s else default
        except Exception:
            return default

    def _safe_float(val: Any, default: float = 0.0) -> float:
        if val is None or isinstance(val, bool):
            return default
        if isinstance(val, (int, float)):
            return float(val)
        try:
            s = str(val).strip()
            return float(s) if s else default
        except Exception:
            return default

    active_rates: Dict[str, Any] = rule
    badges: List[str] = []
    tiers = rule.get("contextTiers")
    if isinstance(tiers, list) and tiers:
        valid_tiers = [t for t in tiers if isinstance(t, dict)]
        bounded = sorted(
            [t for t in valid_tiers if _safe_int(t.get("maxPromptTokens")) > 0],
            key=lambda t: _safe_int(t.get("maxPromptTokens")),
        )
        unbounded = [t for t in valid_tiers if _safe_int(t.get("maxPromptTokens")) <= 0]
        chosen = None
        for t in bounded:
            if pt <= _safe_int(t.get("maxPromptTokens")):
                chosen = t
                break
        if chosen is None:
            chosen = unbounded[0] if unbounded else (bounded[-1] if bounded else None)
        if chosen is not None:
            active_rates = chosen
            lbl = str(chosen.get("label") or "").strip()
            if not lbl:
                mx = _safe_int(chosen.get("maxPromptTokens"))
                lbl = f"≤{mx // 1000}K" if mx > 0 else "超长上下文"
            badges.append(lbl)

    def _rates_cost(r_obj: Dict[str, Any]) -> Tuple[float, float]:
        in_p = max(0.0, _safe_float(r_obj.get("inputPer1M"))) * fx
        ca_p = max(0.0, _safe_float(r_obj.get("cachedPer1M"))) * fx
        cc_p = max(0.0, _safe_float(r_obj.get("cacheCreationPer1M"))) * fx
        out_p = max(0.0, _safe_float(r_obj.get("outputPer1M"))) * fx
        reas_raw = r_obj.get("reasoningPer1M")
        reas_p = (
            max(0.0, _safe_float(reas_raw, default=out_p / fx if fx > 0 else 0.0)) * fx
            if (reas_raw is not None and str(reas_raw).strip() != "")
            else out_p
        )
        cost = (
            uncached * in_p
            + cached * ca_p
            + cc * cc_p
            + vis_ct * out_p
            + reas * reas_p
        ) / 1_000_000.0
        c_saved = (cached * max(0.0, in_p - ca_p)) / 1_000_000.0
        return cost, c_saved

    base_cost, base_cache_saved = _rates_cost(active_rates)

    schedule = rule.get("peakSchedule")
    off_peak_saved = 0.0
    final_cost = base_cost
    final_cache_saved = base_cache_saved
    if isinstance(schedule, dict) and schedule.get("enabled"):
        if _is_off_peak_timestamp(created_at, schedule):
            off_rates = schedule.get("offPeakRates")
            if isinstance(off_rates, dict):
                off_cost, off_cache_saved = _rates_cost(off_rates)
                off_peak_saved = max(0.0, base_cost - off_cost)
                final_cost = off_cost
                final_cache_saved = off_cache_saved
            badges.append("空闲时段")
        else:
            badges.append("高峰时段")

    return final_cost, final_cache_saved, off_peak_saved, True, " · ".join(badges)


def _is_reasoning_model(model: str, thinking_override: Optional[bool] = None) -> bool:
    """Heuristic check for CoT/reasoning models whose <think> tokens count against max_tokens."""
    if thinking_override is not None:
        return bool(thinking_override)
    low = (model or "").strip().lower()
    if not low:
        return False
    if any(tok in low for tok in ("reasoner", "qwq", "-thinking", "_thinking", ":thinking", "-r1", "/r1", "deepseek-flash", "deepseek-v4-flash", "deepseek-v4-pro")):
        return True
    return bool(low.startswith(("o1", "o3", "o4-")) or "/o1" in low or "/o3" in low)


async def stream_chat_completion(
    messages: List[Dict[str, str]],
    temperature: float = 0.78,
    max_tokens: Optional[int] = None,
    use_fast: bool = False,
    tier: ModelTier = "writer",
    strip_think: bool = True,
    frequency_penalty: Optional[float] = None,
    presence_penalty: Optional[float] = None,
    top_p: Optional[float] = None,
    repeat_penalty: Optional[float] = None,
    seed: Optional[int] = None,
    scene: str = "",
    scene_detail: str = "",
    enable_web_search: Optional[bool] = None,
) -> AsyncGenerator[str, None]:
    settings = load_settings()
    effective_tier: ModelTier = "fast" if use_fast else tier
    api_key, base_url, _ = _resolve_tier_endpoint(settings, tier=tier, use_fast=use_fast)
    client, model = _get_llm_client(settings, tier=tier, use_fast=use_fast)
    eff_messages, search_extra, search_meta = await _prepare_web_search(
        messages,
        base_url=base_url,
        api_key=api_key,
        model=model,
        settings=settings,
        enable_web_search=enable_web_search,
    )
    eff_scene = (scene or "").strip() or (_CURRENT_LLM_SCENE.get() or "").strip() or _infer_caller_scene()
    eff_detail = (scene_detail or _CURRENT_LLM_SCENE_DETAIL.get() or "").strip()
    if search_meta.get("enabled"):
        s_tag = f"[联网:{search_meta['provider']}/{search_meta.get('hits', 0)}]" if search_meta.get("provider") == "deepseek" else f"[联网:{search_meta['provider']}]"
        eff_detail = f"{eff_detail} {s_tag}".strip()
    kwargs: Dict[str, Any] = {
        "model": model,
        "messages": eff_messages,
        "temperature": temperature,
        "stream": True,
        "stream_options": {"include_usage": True},
    }
    thinking_extra, thinking_active = _resolve_thinking_control(model, effective_tier, settings)
    if max_tokens:
        eff_max = int(max_tokens)
        if _is_reasoning_model(model, thinking_override=thinking_active):
            # Reserve headroom for hidden <think> reasoning tokens so short beats aren't emptied
            eff_max = max(eff_max * 2, 2400)
        kwargs["max_tokens"] = eff_max
    if frequency_penalty is not None:
        kwargs["frequency_penalty"] = frequency_penalty
    if presence_penalty is not None:
        kwargs["presence_penalty"] = presence_penalty
    if top_p is not None:
        kwargs["top_p"] = top_p
    if seed is not None and int(seed) >= 0:
        kwargs["seed"] = int(seed)
    merged_extra: Dict[str, Any] = {}
    if thinking_extra:
        merged_extra.update(thinking_extra)
    if search_extra:
        merged_extra.update(search_extra)
    if repeat_penalty is not None:
        merged_extra["repeat_penalty"] = repeat_penalty
    if merged_extra:
        kwargs["extra_body"] = merged_extra
    if is_local_llm_url(base_url):
        apply_local_sampling_and_ctx_guard(kwargs, eff_messages, scene=eff_scene, settings=settings, top_p=top_p, repeat_penalty=repeat_penalty, seed=seed)

    async def _open_stream(call_kwargs: Dict[str, Any]) -> Any:
        for attempt in range(5):
            try:
                return await client.chat.completions.create(**call_kwargs)
            except Exception as exc:
                err_low = str(exc).lower()
                if (
                    ("frequency_penalty" in call_kwargs or "presence_penalty" in call_kwargs)
                    and ("frequency_penalty" in err_low or "presence_penalty" in err_low or "unknown parameter" in err_low or "unsupported" in err_low)
                ):
                    call_kwargs.pop("frequency_penalty", None)
                    call_kwargs.pop("presence_penalty", None)
                    continue
                if _downgrade_extra_body_on_error(call_kwargs, err_low):
                    continue
                if call_kwargs.get("stream_options") and (
                    "stream_options" in err_low
                    or "include_usage" in err_low
                    or "400" in err_low
                ):
                    call_kwargs.pop("stream_options", None)
                    continue
                if _is_retryable_exception(exc) and attempt < 3:
                    await asyncio.sleep((1.2 * (2 ** attempt)) + random.uniform(0.1, 0.4))
                else:
                    raise
        return None

    sem = _get_tier_semaphore(effective_tier)
    async with sem:
        t0 = time.perf_counter()
        try:
            stream = await _open_stream(kwargs)
        except Exception as exc:
            _record_llm_usage(
                tier=effective_tier,
                model=model,
                call_type="stream",
                latency_ms=int((time.perf_counter() - t0) * 1000),
                scene=eff_scene,
                scene_detail=eff_detail,
                ok=False,
                error_msg=str(exc),
            )
            raise

        if stream is None:
            return
        acc_pt = 0
        acc_ct = 0
        acc_cached = 0
        acc_cache_create = 0
        acc_reasoning = 0
        acc_total = 0
        saw_real_usage = False
        last_raw_usage_str = ""
        emitted_chars = 0
        try:
            for stream_pass in range(2):
                flt = ThinkTagStreamFilter() if strip_think else None
                finish_reason: Optional[str] = None
                pass_usage: Any = None
                async for chunk in stream:
                    if getattr(chunk, "usage", None) is not None:
                        pass_usage = chunk.usage
                    if chunk.choices:
                        c0 = chunk.choices[0]
                        if getattr(c0, "finish_reason", None):
                            finish_reason = str(c0.finish_reason)
                        if c0.delta and c0.delta.content:
                            piece = c0.delta.content
                            if flt is not None:
                                cleaned = flt.feed(piece)
                                if cleaned:
                                    emitted_chars += len(cleaned)
                                    yield cleaned
                            else:
                                emitted_chars += len(piece)
                                yield piece
                if flt is not None:
                    tail = flt.flush()
                    if tail:
                        emitted_chars += len(tail)
                        yield tail

                if pass_usage is not None:
                    last_raw_usage_str = _serialize_raw_usage(pass_usage)
                    pt, ct, cached_t, cc_t, reas_t, tot_t, has_real = _extract_usage_details(pass_usage)
                    acc_pt += pt
                    acc_ct += ct
                    acc_cached += cached_t
                    acc_cache_create += cc_t
                    acc_reasoning += reas_t
                    acc_total += tot_t
                    saw_real_usage = saw_real_usage or has_real

                # If <think> consumed the entire max_tokens cap with zero visible output, retry uncapped once
                if (
                    stream_pass == 0
                    and emitted_chars == 0
                    and finish_reason == "length"
                    and kwargs.get("max_tokens")
                ):
                    kwargs.pop("max_tokens", None)
                    stream = await _open_stream(kwargs)
                    if stream is not None:
                        continue
                break

            estimated = False
            if not saw_real_usage:
                acc_pt = _estimate_messages_tokens(messages)
                acc_ct = max(1, int(emitted_chars * 0.75)) if emitted_chars > 0 else 0
                acc_total = acc_pt + acc_ct
                estimated = True
            elif acc_ct == 0 and emitted_chars > 0:
                acc_ct = max(1, int(emitted_chars * 0.75))
                acc_total = max(acc_total, acc_pt + acc_ct)
            _record_llm_usage(
                tier=effective_tier,
                model=model,
                call_type="stream",
                latency_ms=int((time.perf_counter() - t0) * 1000),
                prompt_tokens=acc_pt,
                completion_tokens=acc_ct,
                cached_tokens=acc_cached,
                cache_creation_tokens=acc_cache_create,
                reasoning_tokens=acc_reasoning,
                total_tokens=acc_total,
                usage_estimated=estimated,
                raw_usage_json=last_raw_usage_str,
                scene=eff_scene,
                scene_detail=eff_detail,
                ok=True,
            )
        except Exception as exc:
            _record_llm_usage(
                tier=effective_tier,
                model=model,
                call_type="stream",
                latency_ms=int((time.perf_counter() - t0) * 1000),
                scene=eff_scene,
                scene_detail=eff_detail,
                ok=False,
                error_msg=str(exc),
            )
            raise


async def get_api_embeddings(
    texts: List[str],
    use_cache: bool = False,
    *,
    scene: str = "",
    scene_detail: str = "",
) -> Optional[np.ndarray]:
    settings = load_settings()
    if settings.get("embedding_mode", "local_hybrid") != "api":
        return None
    if not texts:
        return np.zeros((0, 0), dtype=np.float32)

    model = settings.get("embedding_model", "text-embedding-3-small").strip()
    if use_cache and len(texts) == 1:
        cache_key = hashlib.sha256(f"{model}:{texts[0][:6000]}".encode("utf-8")).hexdigest()
        if cache_key in _EMBEDDING_CACHE:
            _EMBEDDING_CACHE.move_to_end(cache_key)
            return _EMBEDDING_CACHE[cache_key]

    eff_scene = (scene or "").strip() or (_CURRENT_LLM_SCENE.get() or "").strip() or (
        "rag.embedding_query" if use_cache else "rag.embedding_ingest"
    )
    eff_detail = (scene_detail or _CURRENT_LLM_SCENE_DETAIL.get() or f"{len(texts)}条文本").strip()

    client = _get_embedding_client(settings)
    vectors: List[List[float]] = []
    batch_size = 32
    t0 = time.perf_counter()
    acc_prompt = 0
    acc_total = 0
    saw_real_usage = False
    last_raw_usage_str = ""
    try:
        for i in range(0, len(texts), batch_size):
            batch = [t[:6000] for t in texts[i : i + batch_size]]
            resp = await client.embeddings.create(model=model, input=batch)
            emb_u = getattr(resp, "usage", None)
            if emb_u is not None:
                last_raw_usage_str = _serialize_raw_usage(emb_u)
            pt, _, _, _, _, tot_t, has_real = _extract_usage_details(emb_u)
            acc_prompt += pt
            acc_total += tot_t
            saw_real_usage = saw_real_usage or has_real
            for item in resp.data:
                vectors.append(item.embedding)
        estimated = False
        if not saw_real_usage:
            acc_prompt = sum(_estimate_text_tokens(t[:6000]) for t in texts)
            acc_total = acc_prompt
            estimated = True
        _record_llm_usage(
            tier="embedding",
            model=model,
            call_type="embedding",
            latency_ms=int((time.perf_counter() - t0) * 1000),
            prompt_tokens=acc_prompt,
            completion_tokens=0,
            cached_tokens=0,
            total_tokens=acc_total or acc_prompt,
            usage_estimated=estimated,
            raw_usage_json=last_raw_usage_str,
            scene=eff_scene,
            scene_detail=eff_detail,
            ok=True,
        )
    except Exception as exc:
        _record_llm_usage(
            tier="embedding",
            model=model,
            call_type="embedding",
            latency_ms=int((time.perf_counter() - t0) * 1000),
            scene=eff_scene,
            scene_detail=eff_detail,
            ok=False,
            error_msg=str(exc),
        )
        raise

    arr = np.array(vectors, dtype=np.float32)
    norms = np.linalg.norm(arr, axis=1, keepdims=True)
    norms[norms == 0] = 1.0
    normalized = arr / norms

    if use_cache and len(texts) == 1:
        cache_key = hashlib.sha256(f"{model}:{texts[0][:6000]}".encode("utf-8")).hexdigest()
        _EMBEDDING_CACHE[cache_key] = normalized
        if len(_EMBEDDING_CACHE) > _MAX_CACHE_SIZE:
            _EMBEDDING_CACHE.popitem(last=False)

    return normalized
