import asyncio
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from app import database
from app.models import AssetGenerateRequest
from app.routers import projects as projects_router
from app.services.moshu_service import build_asset_messages, detect_next_volume_number


class TestCacheAndContinueAppend(unittest.TestCase):
    def setUp(self):
        self._tmpdir = tempfile.TemporaryDirectory()
        self._old_db = database.DB_PATH
        database.DB_PATH = Path(self._tmpdir.name) / "test_wa_cache.db"
        database.init_db()

    def tearDown(self):
        database.DB_PATH = self._old_db
        self._tmpdir.cleanup()

    def test_detect_next_volume_number(self):
        self.assertEqual(detect_next_volume_number("## 卷一 黑石镇\n## 卷五 圣域（预留）"), 6)
        self.assertEqual(detect_next_volume_number("## 卷1 开篇\n## 卷3 争霸"), 4)
        self.assertEqual(detect_next_volume_number("无卷标文本"), 2)

    def test_asset_generators_keep_system_prompt_static(self):
        p1 = {
            "title": "书A", "genre": "玄幻", "logline": "金手指A", "outline_style": "极简升级型",
            "world_bible": "世界A", "character_matrix": "主角甲", "total_outline": "## 卷一 A", "volume_outlines": "卡A",
        }
        p2 = {
            "title": "书B", "genre": "都市", "logline": "金手指B", "outline_style": "高潮反推",
            "world_bible": "世界B", "character_matrix": "主角乙", "total_outline": "## 卷五 B", "volume_outlines": "卡B",
        }
        for asset_type in ("world_bible", "character_matrix", "total_outline", "volume_outlines"):
            m1 = build_asset_messages(p1, asset_type, "指令一", append_mode=False)
            m2 = build_asset_messages(p2, asset_type, "指令二", append_mode=True)
            self.assertEqual(m1[0]["content"], m2[0]["content"], f"system differed for {asset_type}")

    def test_refine_asset_system_prompt_is_static_across_projects(self):
        captured = []

        async def fake_chat(messages, **kwargs):
            captured.append(messages)
            return "更新后的内容"

        with database.db_session() as conn:
            cur1 = conn.execute(
                "INSERT INTO projects (title, genre, world_bible, created_at, updated_at) VALUES (?, ?, ?, ?, ?)",
                ("项目甲", "玄幻", "原稿甲", "2026-12-27T17:44:37", "2026-12-27T17:44:37"),
            )
            pid1 = cur1.lastrowid
            cur2 = conn.execute(
                "INSERT INTO projects (title, genre, character_matrix, created_at, updated_at) VALUES (?, ?, ?, ?, ?)",
                ("项目乙", "科幻", "原稿乙", "2026-12-27T17:55:29", "2026-12-27T17:55:29"),
            )
            pid2 = cur2.lastrowid

        async def _run():
            req1 = projects_router.RefineAssetRequest(field="world_bible", instruction="增加规则")
            req2 = projects_router.RefineAssetRequest(field="character_matrix", instruction="补全动机")
            await projects_router.refine_project_asset(pid1, req1)
            await projects_router.refine_project_asset(pid2, req2)

        with patch.object(projects_router, "chat_completion", fake_chat), patch.object(
            projects_router, "sync_project_markdown", lambda _pid: None
        ), patch("app.services.ai_history_service.save_snapshot", lambda **kw: None):
            asyncio.run(_run())

        self.assertEqual(len(captured), 2)
        self.assertEqual(captured[0][0]["content"], captured[1][0]["content"])
        self.assertNotIn("项目甲", captured[0][0]["content"])
        self.assertNotIn("世界观", captured[0][0]["content"])

    def test_total_outline_continue_append_detects_vol6_and_snapshots(self):
        orig_to = "## 卷一 黑石镇\n- 天线：A\n## 卷五 圣域（预留）\n- 天线：E"
        with database.db_session() as conn:
            cur = conn.execute(
                "INSERT INTO projects (title, genre, total_outline, created_at, updated_at) VALUES (?, ?, ?, ?, ?)",
                ("盘龙测试", "玄幻", orig_to, "2026-12-27T18:00:00", "2026-12-27T18:00:00"),
            )
            pid = cur.lastrowid

        seen_prompts = []
        saved_snaps = []

        async def fake_stream(messages, **kwargs):
            seen_prompts.append(messages[1]["content"])
            yield "## 卷六 神界边境\n- 天线：神位争夺\n"

        async def _run():
            req = AssetGenerateRequest(asset_type="total_outline", extra_instruction="", append_mode=True)
            resp = await projects_router.generate_asset(pid, req)
            chunks = []
            async for ch in resp.body_iterator:
                chunks.append(ch if isinstance(ch, str) else ch.decode("utf-8"))
            return "".join(chunks)

        with patch.object(projects_router, "stream_chat_completion", fake_stream), patch.object(
            projects_router, "sync_project_markdown", lambda _pid: None
        ), patch("app.services.ai_history_service.save_snapshot", lambda **kw: saved_snaps.append(kw)):
            asyncio.run(_run())

        self.assertIn("卷六", seen_prompts[0])
        self.assertEqual(len(saved_snaps), 1)
        self.assertEqual(saved_snaps[0]["content"], orig_to.strip())
        with database.db_session() as conn:
            final_to = conn.execute("SELECT total_outline FROM projects WHERE id = ?", (pid,)).fetchone()["total_outline"]
        self.assertIn("## 卷一 黑石镇", final_to)
        self.assertIn("## 卷五 圣域（预留）", final_to)
        self.assertIn("## 续写后续卷", final_to)
        self.assertIn("## 卷六 神界边境", final_to)


if __name__ == "__main__":
    unittest.main()
