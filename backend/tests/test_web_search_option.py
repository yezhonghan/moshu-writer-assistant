import asyncio
import json
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import AsyncMock, patch

from app import config, database
from app.models import (
    AssetGenerateRequest,
    SettingsUpdate,
    WorldAuditRequest,
)
from app.routers import projects as projects_router
from app.services import llm_service


def _make_fake_response(content: str = "ok"):
    msg = SimpleNamespace(content=content, reasoning_content=None, model_extra={})
    choice = SimpleNamespace(message=msg, finish_reason="stop")
    usage = SimpleNamespace(
        prompt_tokens=10,
        completion_tokens=5,
        total_tokens=15,
    )
    return SimpleNamespace(choices=[choice], usage=usage)


class TestWebSearchOption(unittest.TestCase):
    def setUp(self):
        self._tmpdir = tempfile.TemporaryDirectory()
        self._old_db = database.DB_PATH
        database.DB_PATH = Path(self._tmpdir.name) / "test_ws.db"
        database.init_db()
        llm_service.invalidate_settings_cache()

    def tearDown(self):
        llm_service.invalidate_settings_cache()
        database.DB_PATH = self._old_db
        self._tmpdir.cleanup()

    def _insert_project(self) -> int:
        with database.db_session() as conn:
            cur = conn.execute(
                """
                INSERT INTO projects (title, genre, logline, outline_style, world_bible, character_matrix, total_outline, volume_outlines, created_at, updated_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
                (
                    "测试联网书",
                    "玄幻",
                    "测试梗",
                    "极简升级型",
                    "世界观基础内容",
                    "### 1.1 主角\n性格冷静",
                    "卷一总纲",
                    "分卷大纲",
                    "2026-12-27T00:00:00",
                    "2026-12-27T00:00:00",
                ),
            )
            return int(cur.lastrowid)

    def _insert_entity(self, project_id: int) -> int:
        with database.db_session() as conn:
            cur = conn.execute(
                """
                INSERT INTO entities (project_id, category, name, status, aliases, trigger_keywords, description, last_updated_chapter, updated_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
                (
                    project_id,
                    "character",
                    "林川",
                    "活跃",
                    "",
                    "林川",
                    "初始描述",
                    0,
                    "2026-12-27T00:00:00",
                ),
            )
            return int(cur.lastrowid)

    def test_defaults_and_settings_validation(self):
        self.assertEqual(config.DEFAULT_SETTINGS["web_search_enabled"], "false")
        self.assertEqual(config.DEFAULT_SETTINGS["web_search_provider"], "auto")
        self.assertEqual(config.DEFAULT_SETTINGS["web_search_max_results"], "5")

        s1 = SettingsUpdate(llm_base_url="https://api.deepseek.com/v1")
        self.assertEqual(s1.web_search_enabled, "false")
        self.assertEqual(s1.web_search_provider, "auto")
        self.assertEqual(s1.web_search_max_results, 5)

        s2 = SettingsUpdate(
            llm_base_url="https://api.deepseek.com/v1",
            web_search_enabled=True,  # type: ignore[arg-type]
            web_search_provider="deepseek",
            web_search_max_results="99",  # type: ignore[arg-type]
        )
        self.assertEqual(s2.web_search_enabled, "true")
        self.assertEqual(s2.web_search_max_results, 20)

    def test_default_off_never_injects_or_fetches(self):
        async def run():
            msgs = [
                {"role": "system", "content": "STATIC_SYS"},
                {"role": "user", "content": "生成设定"},
            ]
            settings = {
                "llm_base_url": "https://dashscope.aliyuncs.com/compatible-mode/v1",
                "llm_api_key": "PLACEHOLDER_KEY",
                "llm_model": "qwen-plus",
                "web_search_enabled": "false",
                "web_search_provider": "auto",
                "web_search_max_results": "5",
            }
            eff_msgs, extra, meta = await llm_service._prepare_web_search(
                msgs,
                base_url=settings["llm_base_url"],
                api_key="PLACEHOLDER_KEY",
                model="qwen-plus",
                settings=settings,
                enable_web_search=None,
            )
            self.assertEqual(extra, {})
            self.assertFalse(meta["enabled"])
            self.assertEqual(eff_msgs, msgs)

            # Explicit False overrides global True
            settings_on = dict(settings, web_search_enabled="true")
            eff_msgs2, extra2, meta2 = await llm_service._prepare_web_search(
                msgs,
                base_url=settings_on["llm_base_url"],
                api_key="PLACEHOLDER_KEY",
                model="qwen-plus",
                settings=settings_on,
                enable_web_search=False,
            )
            self.assertEqual(extra2, {})
            self.assertFalse(meta2["enabled"])
            self.assertEqual(eff_msgs2, msgs)

        asyncio.run(run())

    def test_dashscope_injection_and_400_downgrade(self):
        async def run():
            calls = []

            class FakeCompletions:
                async def create(self, **kwargs):
                    calls.append(dict(kwargs))
                    if len(calls) == 1:
                        raise Exception("Error code: 400 - unknown parameter 'enable_search'")
                    return _make_fake_response("dashscope-ok")

            fake_client = SimpleNamespace(chat=SimpleNamespace(completions=FakeCompletions()))
            settings = {
                "llm_base_url": "https://dashscope.aliyuncs.com/compatible-mode/v1",
                "llm_api_key": "PLACEHOLDER_KEY",
                "llm_model": "qwen-plus",
                "web_search_enabled": "false",
                "web_search_provider": "auto",
                "web_search_max_results": "5",
            }
            with patch.object(llm_service, "load_settings", return_value=settings), \
                 patch.object(llm_service, "_get_llm_client", return_value=(fake_client, "qwen-plus")), \
                 patch.object(llm_service, "_resolve_thinking_control", return_value=({"enable_thinking": False}, False)):
                res = await llm_service.chat_completion(
                    [{"role": "system", "content": "SYS"}, {"role": "user", "content": "HI"}],
                    enable_web_search=True,
                )
            self.assertEqual(res, "dashscope-ok")
            self.assertEqual(len(calls), 2)
            # First call had enable_search + search_options + enable_thinking
            self.assertTrue(calls[0]["extra_body"]["enable_search"])
            self.assertIn("search_options", calls[0]["extra_body"])
            self.assertEqual(calls[0]["extra_body"]["enable_thinking"], False)
            # Second call stripped only search fields while keeping enable_thinking!
            self.assertNotIn("enable_search", calls[1]["extra_body"])
            self.assertNotIn("search_options", calls[1]["extra_body"])
            self.assertEqual(calls[1]["extra_body"]["enable_thinking"], False)

        asyncio.run(run())

    def test_deepseek_search_injects_into_user_and_preserves_system_prefix(self):
        async def run():
            captured_post = {}

            class FakeHttpResp:
                status_code = 200

                def json(self):
                    return {
                        "results": [
                            {
                                "title": "宋代市舶司制度",
                                "url": "https://example.com/shibosi",
                                "snippet": "市舶司负责海外贸易管理。",
                                "date": "2026-10-01",
                            }
                        ]
                    }

            class FakeAsyncClient:
                def __init__(self, timeout=12.0):
                    pass

                async def __aenter__(self):
                    return self

                async def __aexit__(self, *args):
                    return False

                async def post(self, url, headers=None, json=None):
                    captured_post["url"] = url
                    captured_post["headers"] = headers
                    captured_post["json"] = json
                    return FakeHttpResp()

            static_sys = "STATIC_SYSTEM_PREFIX_DO_NOT_MUTATE"
            orig_msgs = [
                {"role": "system", "content": static_sys},
                {"role": "user", "content": "写一段宋代商港背景设定"},
            ]
            settings = {
                "llm_base_url": "https://api.deepseek.com/v1",
                "llm_api_key": "PLACEHOLDER_DS_KEY",
                "llm_model": "deepseek-chat",
                "web_search_enabled": "false",
                "web_search_provider": "auto",
                "web_search_max_results": "3",
            }
            with patch.object(llm_service.httpx, "AsyncClient", FakeAsyncClient):
                eff_msgs, extra, meta = await llm_service._prepare_web_search(
                    orig_msgs,
                    base_url=settings["llm_base_url"],
                    api_key="PLACEHOLDER_DS_KEY",
                    model="deepseek-chat",
                    settings=settings,
                    enable_web_search=True,
                )

            self.assertEqual(extra, {})
            self.assertTrue(meta["enabled"])
            self.assertEqual(meta["provider"], "deepseek")
            self.assertEqual(meta["hits"], 1)
            self.assertEqual(captured_post["url"], "https://api.deepseek.com/v1/tools/search")
            self.assertEqual(captured_post["headers"]["Authorization"], "Bearer PLACEHOLDER_DS_KEY")
            self.assertEqual(captured_post["json"]["count"], 3)
            # Static system prefix preserved verbatim!
            self.assertEqual(eff_msgs[0]["content"], static_sys)
            # Search result appended to last user message
            self.assertIn("宋代市舶司制度", eff_msgs[-1]["content"])
            self.assertIn("https://example.com/shibosi", eff_msgs[-1]["content"])
            self.assertIn("2026-10-01", eff_msgs[-1]["content"])
            # Caller list not mutated
            self.assertNotIn("宋代市舶司制度", orig_msgs[-1]["content"])

        asyncio.run(run())

    def test_unsupported_provider_and_off_mode_downgrade_gracefully(self):
        async def run():
            msgs = [{"role": "user", "content": "hi"}]
            settings_other = {
                "llm_base_url": "https://api.openai.com/v1",
                "web_search_provider": "auto",
                "web_search_max_results": "5",
            }
            eff, extra, meta = await llm_service._prepare_web_search(
                msgs,
                base_url=settings_other["llm_base_url"],
                api_key="k",
                model="gpt-4o",
                settings=settings_other,
                enable_web_search=True,
            )
            self.assertEqual(eff, msgs)
            self.assertEqual(extra, {})
            self.assertFalse(meta["enabled"])
            self.assertEqual(meta["provider"], "unsupported")

            settings_off = {
                "llm_base_url": "https://dashscope.aliyuncs.com/compatible-mode/v1",
                "web_search_provider": "off",
                "web_search_max_results": "5",
            }
            eff2, extra2, meta2 = await llm_service._prepare_web_search(
                msgs,
                base_url=settings_off["llm_base_url"],
                api_key="k",
                model="qwen-plus",
                settings=settings_off,
                enable_web_search=True,
            )
            self.assertEqual(eff2, msgs)
            self.assertEqual(extra2, {})
            self.assertFalse(meta2["enabled"])
            self.assertEqual(meta2["provider"], "off")

        asyncio.run(run())

    def test_settings_endpoints_strict_manual_opt_in_only(self):
        """Even when global web_search_enabled=true, 01 设定 endpoints ONLY search on explicit enable_web_search=True."""
        pid = self._insert_project()
        eid = self._insert_entity(pid)

        with database.db_session() as conn:
            conn.execute(
                "INSERT INTO settings (key, value) VALUES ('web_search_enabled', 'true') "
                "ON CONFLICT(key) DO UPDATE SET value = 'true'"
            )
        llm_service.invalidate_settings_cache()

        async def _consume(resp):
            chunks = []
            async for item in resp.body_iterator:
                chunks.append(item.decode("utf-8") if isinstance(item, bytes) else item)
            return "".join(chunks)

        async def run():
            seen_flags = []

            async def fake_stream(messages, **kwargs):
                seen_flags.append(kwargs.get("enable_web_search"))
                yield "内容"

            async def fake_chat(messages, **kwargs):
                seen_flags.append(kwargs.get("enable_web_search"))
                if kwargs.get("scene") == "project.refine_entity":
                    return json.dumps({
                        "name": "林川",
                        "status": "活跃",
                        "aliases": "",
                        "trigger_keywords": "林川",
                        "description": "更新描述",
                    }, ensure_ascii=False)
                return "微调后内容"

            with patch.object(projects_router, "stream_chat_completion", side_effect=fake_stream), \
                 patch.object(projects_router, "chat_completion", side_effect=fake_chat):
                # 1. generate_asset: omitted / False / True
                for val in (None, False, True):
                    req = AssetGenerateRequest(asset_type="world_bible", extra_instruction="test", enable_web_search=val)
                    resp = await projects_router.generate_asset(pid, req)
                    await _consume(resp)
                self.assertEqual(seen_flags[-3:], [False, False, True])

                # 2. audit_world: omitted / False / True
                for val in (None, False, True):
                    req = WorldAuditRequest(extra_focus="focus", enable_web_search=val)
                    resp = await projects_router.audit_world(pid, req)
                    await _consume(resp)
                self.assertEqual(seen_flags[-3:], [False, False, True])

                # 3. revise_asset: omitted / False / True
                for val in (None, False, True):
                    req = projects_router.AssetReviseRequest(
                        asset_type="world_bible",
                        current_content="旧",
                        instruction="改",
                        enable_web_search=val,
                    )
                    resp = await projects_router.revise_asset(pid, req)
                    await _consume(resp)
                self.assertEqual(seen_flags[-3:], [False, False, True])

                # 4. refine_project_asset: omitted / False / True
                for val in (None, False, True):
                    req = projects_router.RefineAssetRequest(
                        field="world_bible",
                        current_content="旧内容",
                        instruction="微调",
                        enable_web_search=val,
                    )
                    out = await projects_router.refine_project_asset(pid, req)
                    self.assertEqual(out["web_search"], val is True)
                self.assertEqual(seen_flags[-3:], [False, False, True])

                # 5. refine_entity: omitted / False / True
                for val in (None, False, True):
                    req = projects_router.RefineEntityRequest(
                        instruction="补充背景",
                        enable_web_search=val,
                    )
                    await projects_router.refine_entity(pid, eid, req)
                self.assertEqual(seen_flags[-3:], [False, False, True])

        asyncio.run(run())


if __name__ == "__main__":
    unittest.main()
