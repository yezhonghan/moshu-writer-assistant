import asyncio
import json
import os
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from app import database
from app.models import AssetGenerateRequest
from app.routers import projects as projects_router
from app.services.moshu_service import build_asset_messages


class TestCharExpandMode(unittest.TestCase):
    def setUp(self):
        self._tmpdir = tempfile.TemporaryDirectory()
        self._old_db = database.DB_PATH
        database.DB_PATH = Path(self._tmpdir.name) / "test_wa.db"
        database.init_db()

    def tearDown(self):
        database.DB_PATH = self._old_db
        self._tmpdir.cleanup()

    def test_expand_new_and_lock_existing_prompts(self):
        project = {
            "id": 1,
            "title": "测试书",
            "genre": "玄幻",
            "logline": "熟练度面板",
            "outline_style": "极简升级型",
            "world_bible": "## 1. 核心梗\n学习加熟练度",
            "character_matrix": "### 1.1 秦朗（主角）\n阵营定位：正方\n### 1.2 苏青禾（女主）\n阵营定位：盟友",
            "total_outline": "## 卷一 黑石镇\n从杂役起步",
            "volume_outlines": "## 卡A 毒肉宴\n第1-5章",
        }
        full_msgs = build_asset_messages(project, "character_matrix", "", char_mode="full_replace")
        exp_msgs = build_asset_messages(
            project,
            "character_matrix",
            "补一位商队掌柜",
            char_mode="expand_new",
            chapters_summary="第1章《矿镇毒肉》｜细纲：毒肉案反杀｜正文尾段：老巴洛递出钥匙",
        )
        lock_msgs = build_asset_messages(project, "character_matrix", "", char_mode="lock_existing")

        # Static system prompt preserved for prefix caching
        self.assertEqual(full_msgs[0]["content"], exp_msgs[0]["content"])
        self.assertEqual(full_msgs[0]["content"], lock_msgs[0]["content"])

        exp_user = exp_msgs[1]["content"]
        self.assertIn("expand_new", exp_user)
        self.assertIn("秦朗", exp_user)
        self.assertIn("苏青禾", exp_user)
        self.assertIn("第1章《矿镇毒肉》", exp_user)
        self.assertIn("严禁设定习惯性小动作", exp_user)
        self.assertIn("A → B｜关系类型", exp_user)

        lock_user = lock_msgs[1]["content"]
        self.assertIn("锁定保留", lock_user)
        self.assertIn("苏青禾", lock_user)

    def test_generate_asset_expand_new_appends_and_snapshots(self):
        orig_cm = "### 1.1 秦朗（主角）\n- 阵营定位：正方\n"
        with database.db_session() as conn:
            cur = conn.execute(
                "INSERT INTO projects (title, genre, logline, world_bible, character_matrix, total_outline, created_at, updated_at) "
                "VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
                ("测试书", "玄幻", "熟练度", "世界观", orig_cm, "总纲", "2026-12-27T00:00:00", "2026-12-27T00:00:00"),
            )
            pid = cur.lastrowid
            conn.execute(
                "INSERT INTO chapters (project_id, chapter_num, title, outline, content, word_count, updated_at) "
                "VALUES (?, ?, ?, ?, ?, ?, ?)",
                (pid, 1, "矿镇毒肉", "开篇反杀", "老巴洛把铁钥匙放在桌上。", 12, "2026-12-27T00:00:00"),
            )

        async def fake_stream(*args, **kwargs):
            yield "### 林掌柜（商队中介）\n- 阵营定位：中立\n"
            yield "### 新增关系网（A → B）\n- 林掌柜 → 秦朗｜利益｜低价收购原石"

        saved_snapshots = []

        def fake_save_snapshot(**kwargs):
            saved_snapshots.append(kwargs)

        async def _run():
            req = AssetGenerateRequest(asset_type="character_matrix", extra_instruction="", char_mode="expand_new")
            resp = await projects_router.generate_asset(pid, req)
            chunks = []
            async for chunk in resp.body_iterator:
                chunks.append(chunk if isinstance(chunk, str) else chunk.decode("utf-8"))
            return "".join(chunks)

        with patch.object(projects_router, "stream_chat_completion", fake_stream), patch.object(
            projects_router, "sync_project_markdown", lambda _pid: None
        ), patch("app.services.ai_history_service.save_snapshot", fake_save_snapshot):
            body = asyncio.run(_run())

        self.assertIn('"type": "done"', body)
        self.assertEqual(len(saved_snapshots), 1)
        self.assertEqual(saved_snapshots[0]["content"], orig_cm.strip())

        with database.db_session() as conn:
            new_cm = conn.execute("SELECT character_matrix FROM projects WHERE id = ?", (pid,)).fetchone()["character_matrix"]
        self.assertIn("### 1.1 秦朗（主角）", new_cm)
        self.assertIn("## 增量扩展新人物", new_cm)
        self.assertIn("### 林掌柜（商队中介）", new_cm)


if __name__ == "__main__":
    unittest.main()
