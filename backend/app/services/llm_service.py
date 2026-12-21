import asyncio
from collections import OrderedDict
from datetime import datetime
import hashlib
import random
import threading
import time
from typing import Any, AsyncGenerator, Dict, List, Literal, Optional, Tuple
from weakref import WeakKeyDictionary
import numpy as np
from openai import (
    APIConnectionError,
    APITimeoutError,
    AsyncOpenAI,
    InternalServerError,
    RateLimitError,
)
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
_USAGE_WRITE_COUNT: int = 0
_USAGE_PRUNE_INTERVAL: int = 25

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


def _get_pooled_client(api_key: str, base_url: str, timeout: float = 120.0) -> AsyncOpenAI:
    key_hash = hashlib.sha256(api_key.encode("utf-8")).hexdigest()[:16]
    pool_key = (key_hash, base_url.rstrip("/"))
    client = _CLIENT_POOL.get(pool_key)
    if client is None:
        client = AsyncOpenAI(
            api_key=api_key,
            base_url=base_url,
            timeout=timeout,
            max_retries=0,
        )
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


def _get_llm_client(
    settings: Dict[str, str],
    tier: ModelTier = "writer",
    use_fast: bool = False,
) -> tuple[AsyncOpenAI, str]:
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

    if not api_key:
        raise ValueError("尚未配置 LLM API Key，请先在「模型设置」中填写。")
    return _get_pooled_client(api_key=api_key, base_url=base_url), model


def _get_embedding_client(settings: Dict[str, str]) -> AsyncOpenAI:
    api_key = (
        settings.get("embedding_api_key", "").strip()
        or settings.get("llm_api_key", "").strip()
    )
    if not api_key:
        raise ValueError("使用 API Embedding 模式需要配置 Embedding API Key 或 LLM API Key。")
    base_url = settings.get("embedding_base_url", "https://api.openai.com/v1").strip()
    return _get_pooled_client(api_key=api_key, base_url=base_url, timeout=60.0)


def _extract_usage_counts(usage: Any) -> Tuple[int, int, int]:
    """Extract (prompt_tokens, completion_tokens, cached_tokens) safely across OpenAI/DeepSeek/Anthropic-compat proxies."""
    if usage is None:
        return 0, 0, 0
    prompt_t = int(getattr(usage, "prompt_tokens", 0) or 0)
    comp_t = int(getattr(usage, "completion_tokens", 0) or 0)
    cached_t = 0
    details = getattr(usage, "prompt_tokens_details", None)
    if details is not None:
        cached_t = int(getattr(details, "cached_tokens", 0) or 0)
    if not cached_t:
        cached_t = int(getattr(usage, "prompt_cache_hit_tokens", 0) or 0)
    if not cached_t and hasattr(usage, "model_extra") and isinstance(usage.model_extra, dict):
        cached_t = int(usage.model_extra.get("prompt_cache_hit_tokens") or 0)
    return prompt_t, comp_t, cached_t


def _record_llm_usage(
    *,
    tier: str,
    model: str,
    call_type: str,
    latency_ms: int,
    prompt_tokens: int = 0,
    completion_tokens: int = 0,
    cached_tokens: int = 0,
    ok: bool = True,
    error_msg: str = "",
) -> None:
    global _USAGE_WRITE_COUNT
    try:
        now = datetime.now().isoformat(timespec="seconds")
        with _USAGE_WRITE_LOCK:
            _USAGE_WRITE_COUNT += 1
            should_prune = (_USAGE_WRITE_COUNT % _USAGE_PRUNE_INTERVAL) == 0
        with db_session() as conn:
            conn.execute(
                """
                INSERT INTO llm_usage_logs
                    (tier, model, call_type, latency_ms, prompt_tokens, completion_tokens, cached_tokens, ok, error_msg, created_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
                (
                    tier,
                    model[:80],
                    call_type[:24],
                    max(0, int(latency_ms)),
                    max(0, int(prompt_tokens)),
                    max(0, int(completion_tokens)),
                    max(0, int(cached_tokens)),
                    1 if ok else 0,
                    error_msg[:200],
                    now,
                ),
            )
            if should_prune:
                # Keep table bounded to most recent 1000 rows periodically instead of every call
                conn.execute(
                    "DELETE FROM llm_usage_logs WHERE id NOT IN (SELECT id FROM llm_usage_logs ORDER BY id DESC LIMIT 1000)"
                )
    except Exception:
        pass


def get_llm_metrics_summary(limit: int = 100) -> Dict[str, Any]:
    """Return aggregated latency, token usage, cache hit ratio & recent calls for the observability panel."""
    with db_session() as conn:
        rows = conn.execute(
            """
            SELECT id, tier, model, call_type, latency_ms, prompt_tokens, completion_tokens, cached_tokens, ok, error_msg, created_at
            FROM llm_usage_logs
            ORDER BY id DESC
            LIMIT ?
            """,
            (max(1, min(500, limit)),),
        ).fetchall()

    items = [dict(r) for r in rows]
    total_calls = len(items)
    ok_calls = sum(1 for x in items if x["ok"])
    total_prompt = sum(int(x["prompt_tokens"] or 0) for x in items)
    total_completion = sum(int(x["completion_tokens"] or 0) for x in items)
    total_cached = sum(int(x["cached_tokens"] or 0) for x in items)
    avg_latency_ms = int(sum(int(x["latency_ms"] or 0) for x in items) / max(1, total_calls))
    cache_hit_ratio = round(total_cached / max(1, total_prompt), 4) if total_prompt > 0 else 0.0

    by_tier: Dict[str, Dict[str, Any]] = {}
    for x in items:
        t = x["tier"] or "writer"
        st = by_tier.setdefault(
            t,
            {"calls": 0, "ok": 0, "total_latency": 0, "prompt_tokens": 0, "completion_tokens": 0, "cached_tokens": 0},
        )
        st["calls"] += 1
        st["ok"] += 1 if x["ok"] else 0
        st["total_latency"] += int(x["latency_ms"] or 0)
        st["prompt_tokens"] += int(x["prompt_tokens"] or 0)
        st["completion_tokens"] += int(x["completion_tokens"] or 0)
        st["cached_tokens"] += int(x["cached_tokens"] or 0)

    tier_summary = []
    for t, st in by_tier.items():
        tier_summary.append(
            {
                "tier": t,
                "calls": st["calls"],
                "success_rate": round(st["ok"] / max(1, st["calls"]), 4),
                "avg_latency_ms": int(st["total_latency"] / max(1, st["calls"])),
                "prompt_tokens": st["prompt_tokens"],
                "completion_tokens": st["completion_tokens"],
                "cached_tokens": st["cached_tokens"],
            }
        )

    return {
        "total_calls": total_calls,
        "success_rate": round(ok_calls / max(1, total_calls), 4) if total_calls else 1.0,
        "avg_latency_ms": avg_latency_ms,
        "total_prompt_tokens": total_prompt,
        "total_completion_tokens": total_completion,
        "total_cached_tokens": total_cached,
        "cache_hit_ratio": cache_hit_ratio,
        "by_tier": tier_summary,
        "recent": items[:20],
    }


def clear_llm_metrics() -> int:
    with db_session() as conn:
        cur = conn.execute("DELETE FROM llm_usage_logs")
        return cur.rowcount


async def chat_completion(
    messages: List[Dict[str, str]],
    temperature: float = 0.75,
    max_tokens: Optional[int] = None,
    use_fast: bool = False,
    tier: ModelTier = "writer",
    json_mode: bool = False,
    frequency_penalty: Optional[float] = None,
    presence_penalty: Optional[float] = None,
) -> str:
    settings = load_settings()
    effective_tier: ModelTier = "fast" if use_fast else tier
    client, model = _get_llm_client(settings, tier=tier, use_fast=use_fast)
    kwargs: Dict[str, Any] = {
        "model": model,
        "messages": messages,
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

    sem = _get_tier_semaphore(effective_tier)
    async with sem:
        t0 = time.perf_counter()
        last_exc: Optional[Exception] = None
        for attempt in range(4):
            try:
                resp = await client.chat.completions.create(**kwargs)
                choice = resp.choices[0] if resp.choices else None
                msg = choice.message if choice else None
                content = (msg.content or "") if msg else ""
                if not content.strip() and kwargs.get("max_tokens") and choice and getattr(choice, "finish_reason", None) == "length":
                    # Reasoning models may spend the whole max_tokens budget on thinking; retry without cap
                    kwargs.pop("max_tokens", None)
                    resp = await client.chat.completions.create(**kwargs)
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
                pt, ct, cached_t = _extract_usage_counts(getattr(resp, "usage", None))
                _record_llm_usage(
                    tier=effective_tier,
                    model=model,
                    call_type="json" if json_mode else "chat",
                    latency_ms=int((time.perf_counter() - t0) * 1000),
                    prompt_tokens=pt,
                    completion_tokens=ct,
                    cached_tokens=cached_t,
                    ok=True,
                )
                return content
            except Exception as exc:
                last_exc = exc
                err_low = str(exc).lower()
                # Gracefully downgrade if upstream proxy/reasoning model rejects penalty params
                if (
                    ("frequency_penalty" in kwargs or "presence_penalty" in kwargs)
                    and ("penalty" in err_low or "unsupported" in err_low or "400" in err_low)
                ):
                    kwargs.pop("frequency_penalty", None)
                    kwargs.pop("presence_penalty", None)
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
                        ok=False,
                        error_msg=str(exc),
                    )
                    raise
        _record_llm_usage(
            tier=effective_tier,
            model=model,
            call_type="json" if json_mode else "chat",
            latency_ms=int((time.perf_counter() - t0) * 1000),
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
) -> Optional[Any]:
    """Structured JSON completion with native json_mode (auto-fallback), T1->T2 retry, and unified parser."""
    raw = await chat_completion(
        messages,
        temperature=temperature,
        tier=tier,
        use_fast=use_fast,
        json_mode=not expect_array,
    )
    if not raw or not raw.strip():
        if tier == "architect":
            raw = await chat_completion(
                messages,
                temperature=temperature,
                tier="writer",
                json_mode=not expect_array,
            )
    parsed = parse_json_robust(raw, expect_array=expect_array)
    if parsed is not None:
        return parsed
    if tier == "architect":
        raw2 = await chat_completion(messages, temperature=temperature, tier="writer", json_mode=False)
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


def _is_reasoning_model(model: str) -> bool:
    """Heuristic check for CoT/reasoning models whose <think> tokens count against max_tokens."""
    low = (model or "").strip().lower()
    if not low:
        return False
    if any(tok in low for tok in ("reasoner", "qwq", "-thinking", "_thinking", ":thinking", "-r1", "/r1")):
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
) -> AsyncGenerator[str, None]:
    settings = load_settings()
    effective_tier: ModelTier = "fast" if use_fast else tier
    client, model = _get_llm_client(settings, tier=tier, use_fast=use_fast)
    kwargs: Dict[str, Any] = {
        "model": model,
        "messages": messages,
        "temperature": temperature,
        "stream": True,
        "stream_options": {"include_usage": True},
    }
    if max_tokens:
        eff_max = int(max_tokens)
        if _is_reasoning_model(model):
            # Reserve headroom for hidden <think> reasoning tokens so short beats aren't emptied
            eff_max = max(eff_max * 2, 2400)
        kwargs["max_tokens"] = eff_max
    if frequency_penalty is not None:
        kwargs["frequency_penalty"] = frequency_penalty
    if presence_penalty is not None:
        kwargs["presence_penalty"] = presence_penalty

    async def _open_stream(call_kwargs: Dict[str, Any]) -> Any:
        for attempt in range(5):
            try:
                return await client.chat.completions.create(**call_kwargs)
            except Exception as exc:
                err_low = str(exc).lower()
                if (
                    ("frequency_penalty" in call_kwargs or "presence_penalty" in call_kwargs)
                    and ("penalty" in err_low or "unsupported" in err_low or "400" in err_low)
                ):
                    call_kwargs.pop("frequency_penalty", None)
                    call_kwargs.pop("presence_penalty", None)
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
                ok=False,
                error_msg=str(exc),
            )
            raise

        if stream is None:
            return
        last_usage: Any = None
        emitted_chars = 0
        try:
            for stream_pass in range(2):
                flt = ThinkTagStreamFilter() if strip_think else None
                finish_reason: Optional[str] = None
                async for chunk in stream:
                    if getattr(chunk, "usage", None) is not None:
                        last_usage = chunk.usage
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

            pt, ct, cached_t = _extract_usage_counts(last_usage)
            if ct == 0 and emitted_chars > 0:
                ct = max(1, int(emitted_chars * 0.7))
            _record_llm_usage(
                tier=effective_tier,
                model=model,
                call_type="stream",
                latency_ms=int((time.perf_counter() - t0) * 1000),
                prompt_tokens=pt,
                completion_tokens=ct,
                cached_tokens=cached_t,
                ok=True,
            )
        except Exception as exc:
            _record_llm_usage(
                tier=effective_tier,
                model=model,
                call_type="stream",
                latency_ms=int((time.perf_counter() - t0) * 1000),
                ok=False,
                error_msg=str(exc),
            )
            raise


async def get_api_embeddings(texts: List[str], use_cache: bool = False) -> Optional[np.ndarray]:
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

    client = _get_embedding_client(settings)
    vectors: List[List[float]] = []
    batch_size = 32
    for i in range(0, len(texts), batch_size):
        batch = [t[:6000] for t in texts[i : i + batch_size]]
        resp = await client.embeddings.create(model=model, input=batch)
        for item in resp.data:
            vectors.append(item.embedding)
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
