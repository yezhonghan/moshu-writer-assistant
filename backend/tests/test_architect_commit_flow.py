import asyncio
import base64
import contextlib
import json
import os
import shutil
import sqlite3
import tempfile
import unittest
from pathlib import Path
from unittest import mock

from app import database
from app.routers import projects as projects_router
from app.services import safety_guard_service, task_manager


class ArchitectCommitFlowTests(unittest.TestCase):
    def setUp(self):
        self._tmpdir = tempfile.TemporaryDirectory()
        self.db_path = Path(self._tmpdir.name) / "test.db"
        self._orig_db_path = database.DB_PATH
        database.DB_PATH = self.db_path
        database.init_db()

    def tearDown(self):
        database.DB_PATH = self._orig_db_path
        self._tmpdir.cleanup()

    def _run(self, coro):
        return asyncio.run(coro)

    def _sample_turns(self):
        return [
            projects_router.ChatTurn(role="user", content="我想写一本低魔种田悬疑，主角不圣母"),
            projects_router.ChatTurn(role="assistant", content="好的，已记录低魔、种田、悬疑与不圣母约束。"),
        ]

    def test_minimal_default_skips_assets_and_entity_extraction(self):
        captured = {}
        snap_calls = []

        async def fake_chat(messages, **kwargs):
            captured["kwargs"] = kwargs
            return json.dumps(
                {
                    "title": "青石镇杂记",
                    "genre": "悬疑种田",
                    "logline": "底层药农靠旧账簿破解镇中失踪案",
                    "constraints_summary": "低魔设定；主角不圣母；节奏稳健",
                },
                ensure_ascii=False,
            )

        extract_mock = mock.AsyncMock()
        sync_mock = mock.MagicMock()

        def fake_snapshot(project_id, *, label="", trigger="手存", chapter_ids=None):
            snap_calls.append((project_id, label, trigger))
            return {"ok": True, "project_id": project_id}

        payload = projects_router.ArchitectCommitRequest(
            messages=self._sample_turns(),
            genre="悬疑种田",
        )

        with (
            mock.patch.object(projects_router, "chat_completion", side_effect=fake_chat),
            mock.patch.object(projects_router, "extract_entities_from_assets", extract_mock),
            mock.patch.object(projects_router, "sync_project_markdown", sync_mock),
            mock.patch.object(safety_guard_service, "create_batch_snapshot", side_effect=fake_snapshot),
        ):
            res = self._run(projects_router.architect_commit(payload))

        self.assertEqual(res["mode"], "minimal")
        self.assertFalse(res["web_search"])
        self.assertIs(captured["kwargs"]["enable_web_search"], False)
        proj = res["project"]
        self.assertEqual(proj["title"], "青石镇杂记")
        self.assertEqual(proj["outline_style"], "chronicle")
        self.assertIn("【对话约束纪要】", proj["logline"])
        self.assertIn("低魔设定", proj["logline"])
        self.assertEqual(proj["world_bible"], "")
        self.assertEqual(proj["character_matrix"], "")
        self.assertEqual(proj["total_outline"], "")

        with database.db_session() as conn:
            ch_count = conn.execute(
                "SELECT COUNT(*) FROM chapters WHERE project_id = ?", (proj["id"],)
            ).fetchone()[0]
        self.assertEqual(ch_count, 0)
        extract_mock.assert_not_awaited()
        sync_mock.assert_called_once_with(proj["id"])
        self.assertEqual(len(snap_calls), 1)
        self.assertEqual(snap_calls[0][0], proj["id"])
        self.assertEqual(snap_calls[0][2], "立项")

    def test_full_mode_extracts_entities_inside_tracked_task_context(self):
        events = []

        @contextlib.asynccontextmanager
        async def fake_tracked(**kwargs):
            events.append("enter")
            try:
                yield
            finally:
                events.append("exit")

        async def fake_chat(messages, **kwargs):
            events.append("llm")
            return json.dumps(
                {
                    "title": "北境炉火",
                    "genre": "奇幻",
                    "logline": "废炉工匠重铸熄灭的圣火",
                    "constraints_summary": "群像叙事",
                    "world_bible": "## 世界观\n北境冰原",
                    "character_matrix": "## 人物\n林烬",
                    "total_outline": "## 总纲\n第一卷",
                    "golden_chapters": [
                        {"title": "第1章 熄火", "outline": "开篇危机"},
                        {"title": "第2章 余烬", "outline": "发现线索"},
                        {"title": "第3章 复燃", "outline": "反击立威"},
                    ],
                },
                ensure_ascii=False,
            )

        async def fake_extract(project_id):
            events.append(f"extract:{project_id}")

        payload = projects_router.ArchitectCommitRequest(
            messages=self._sample_turns(),
            genre="奇幻",
            mode="full",
            outline_style="arc_stage",
            enable_web_search=True,
        )

        with (
            mock.patch.object(task_manager, "tracked_task_context", side_effect=fake_tracked),
            mock.patch.object(projects_router, "chat_completion", side_effect=fake_chat),
            mock.patch.object(projects_router, "extract_entities_from_assets", side_effect=fake_extract),
            mock.patch.object(projects_router, "sync_project_markdown", mock.MagicMock()),
            mock.patch.object(safety_guard_service, "create_batch_snapshot", mock.MagicMock()),
        ):
            res = self._run(projects_router.architect_commit(payload))

        proj = res["project"]
        self.assertEqual(res["mode"], "full")
        self.assertTrue(res["web_search"])
        self.assertEqual(proj["outline_style"], "arc_stage")
        self.assertEqual(events, ["enter", "llm", f"extract:{proj['id']}", "exit"])

        with database.db_session() as conn:
            ch_count = conn.execute(
                "SELECT COUNT(*) FROM chapters WHERE project_id = ?", (proj["id"],)
            ).fetchone()[0]
        self.assertEqual(ch_count, 3)

    def test_full_mode_logs_warning_when_entity_extraction_fails(self):
        async def fake_chat(messages, **kwargs):
            return json.dumps(
                {
                    "title": "测试书",
                    "genre": "玄幻",
                    "logline": "一句话卖点",
                    "world_bible": "世界观正文",
                    "character_matrix": "人物卡正文",
                    "total_outline": "总纲正文",
                    "golden_chapters": [],
                },
                ensure_ascii=False,
            )

        async def failing_extract(project_id):
            raise RuntimeError("boom")

        payload = projects_router.ArchitectCommitRequest(
            messages=self._sample_turns(),
            mode="full",
        )

        with (
            mock.patch.object(projects_router, "chat_completion", side_effect=fake_chat),
            mock.patch.object(projects_router, "extract_entities_from_assets", side_effect=failing_extract),
            mock.patch.object(projects_router, "sync_project_markdown", mock.MagicMock()),
            mock.patch.object(safety_guard_service, "create_batch_snapshot", mock.MagicMock()),
            self.assertLogs("app.routers.projects", level="WARNING") as cm,
        ):
            res = self._run(projects_router.architect_commit(payload))

        self.assertEqual(res["project"]["title"], "测试书")
        self.assertTrue(any("entity extraction failed" in msg for msg in cm.output))

    def test_strict_web_search_opt_in_on_architect_chat_and_commit(self):
        seen = []

        async def fake_chat(messages, **kwargs):
            seen.append(kwargs.get("enable_web_search"))
            if kwargs.get("json_mode"):
                return json.dumps({"title": "书", "genre": "都市", "logline": "梗"}, ensure_ascii=False)
            return "策划回复"

        with (
            mock.patch.object(projects_router, "chat_completion", side_effect=fake_chat),
            mock.patch.object(projects_router, "sync_project_markdown", mock.MagicMock()),
            mock.patch.object(safety_guard_service, "create_batch_snapshot", mock.MagicMock()),
        ):
            for val in (None, False, True):
                r_chat = self._run(
                    projects_router.architect_chat(
                        projects_router.ArchitectChatRequest(
                            messages=self._sample_turns(),
                            genre="都市",
                            enable_web_search=val,
                        )
                    )
                )
                self.assertEqual(r_chat["web_search"], val is True)

                r_commit = self._run(
                    projects_router.architect_commit(
                        projects_router.ArchitectCommitRequest(
                            messages=self._sample_turns(),
                            genre="都市",
                            enable_web_search=val,
                        )
                    )
                )
                self.assertEqual(r_commit["web_search"], val is True)

        self.assertEqual(seen, [False, False, False, False, True, True])


if __name__ == "__main__":
    unittest.main()
