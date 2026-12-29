import asyncio
import sys
import unittest
from pathlib import Path
from unittest.mock import AsyncMock, patch

TESTS_DIR = Path(__file__).resolve().parent
if str(TESTS_DIR) not in sys.path:
    sys.path.insert(0, str(TESTS_DIR))

from _test_helpers import IsolatedDbTestCase  # noqa: E402

from app.database import db_session  # noqa: E402
from app.models import AssetGenerateRequest, BatchChapterOutlineRequest  # noqa: E402
from app.routers import projects as projects_router  # noqa: E402


class BatchOutlinesAndVolumeRegenTests(IsolatedDbTestCase):
    def _seed_project(self) -> int:
        with db_session() as conn:
            cur = conn.execute(
                "INSERT INTO projects (title, genre, world_bible, character_matrix, total_outline, volume_outlines, style_fingerprint, locked_fields_json, dirty_fields_json, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?, '[]', '{}', '2026-12-27T00:00:00', '2026-12-27T00:00:00')",
                ("测试项目", "玄幻", "世界观", "人物", "总纲", "# 旧分卷大纲\n旧内容", ""),
            )
            pid = int(cur.lastrowid)
            conn.execute(
                "INSERT INTO chapters (project_id, chapter_num, title, outline, content, summary, word_count, updated_at) VALUES (?, 1, '第1章', '旧第一章细纲', '', '', 0, '2026-12-27T01:00:00')",
                (pid,),
            )
            return pid

    def test_batch_outlines_inserts_new_and_preserves_existing(self) -> None:
        pid = self._seed_project()
        fake_llm = AsyncMock(
            return_value={
                "arc_theme": "试炼",
                "chapters": [
                    {"chapter_num": 1, "title": "新第一章", "pacing_role": "钩子", "tension_score": 7, "outline": "覆盖尝试"},
                    {"chapter_num": 2, "title": "新第二章", "pacing_role": "推进", "tension_score": 6, "outline": "第二章新细纲"},
                    {"chapter_num": 3, "title": "新第三章", "pacing_role": "小高潮", "tension_score": 8, "outline": "第三章新细纲"},
                ],
            }
        )
        req = BatchChapterOutlineRequest(start_chapter=1, count=3, auto_create_chapters=True)
        with patch("app.services.llm_service.chat_completion_json", fake_llm), patch("app.routers.projects.sync_project_markdown", return_value=None):
            res = asyncio.run(projects_router.generate_batch_chapter_outlines(pid, req))

        self.assertEqual(res["count"], 3)
        proj = projects_router.get_project(pid)
        chs = {c["chapter_num"]: c for c in proj["chapters"]}
        self.assertEqual(sorted(chs.keys()), [1, 2, 3])
        self.assertEqual(chs[1]["outline"], "旧第一章细纲")
        self.assertIn("第二章新细纲", chs[2]["outline"])
        self.assertIn("第三章新细纲", chs[3]["outline"])

    def test_volume_outline_regen_saves_snapshot_without_overwriting_chapters(self) -> None:
        pid = self._seed_project()

        async def fake_stream(*args, **kwargs):
            yield "# 新分卷大纲\n"
            yield "故事卡 A｜新毒肉宴"

        req = AssetGenerateRequest(asset_type="volume_outlines", extra_instruction="")

        async def _run():
            resp = await projects_router.generate_asset(pid, req)
            chunks = []
            async for chunk in resp.body_iterator:
                chunks.append(chunk)
            return "".join(c.decode("utf-8") if isinstance(c, bytes) else c for c in chunks)

        with patch("app.routers.projects.stream_chat_completion", side_effect=fake_stream), patch("app.routers.projects.sync_project_markdown", return_value=None):
            out = asyncio.run(_run())

        self.assertIn("新毒肉宴", out)
        proj = projects_router.get_project(pid)
        self.assertIn("新毒肉宴", proj["volume_outlines"])
        self.assertEqual(proj["chapters"][0]["outline"], "旧第一章细纲")

        with db_session() as conn:
            snaps = conn.execute("SELECT kind, content FROM ai_generation_history WHERE project_id = ?", (pid,)).fetchall()
        self.assertEqual(len(snaps), 1)
        self.assertEqual(snaps[0]["kind"], "asset_snapshot:volume_outlines")
        self.assertIn("旧分卷大纲", snaps[0]["content"])


if __name__ == "__main__":
    unittest.main()
