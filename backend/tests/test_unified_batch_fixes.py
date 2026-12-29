"""Offline tests for the unified batch fixes (dirty-flag sync, batch-outlines, clear-unlocked-outlines)."""

import json
import unittest
from unittest.mock import AsyncMock, patch

from fastapi.testclient import TestClient

from _test_helpers import IsolatedDbTestCase
from app.database import db_session
from app.main import app
from app.services.safety_guard_service import list_batch_snapshots, parse_dirty_fields


class TestUnifiedBatchFixes(IsolatedDbTestCase):
    db_filename = "test_unified_batch_fixes.db"

    def setUp(self) -> None:
        super().setUp()
        self.client = TestClient(app)
        resp = self.client.post(
            "/api/projects",
            json={
                "title": "批量修复测试书",
                "genre": "都市",
                "premise": "一个测试主角逆袭的故事。",
            },
        )
        self.assertEqual(resp.status_code, 200, resp.text)
        self.project_id = int(resp.json()["id"])

    def _create_chapter(
        self,
        ch_num: int,
        title: str,
        outline: str = "",
        content: str = "",
        is_locked: int = 0,
        outline_locked: int = 0,
    ) -> int:
        r = self.client.post(
            f"/api/projects/{self.project_id}/chapters",
            json={
                "chapter_num": ch_num,
                "title": title,
                "outline": outline,
                "content": content,
            },
        )
        self.assertEqual(r.status_code, 200, r.text)
        ch_id = int(r.json()["id"])
        if is_locked or outline_locked:
            with db_session() as conn:
                conn.execute(
                    "UPDATE chapters SET is_locked = ?, outline_locked = ? WHERE id = ?",
                    (is_locked, outline_locked, ch_id),
                )
        return ch_id

    def test_generate_asset_clears_own_dirty_and_marks_downstream(self) -> None:
        with db_session() as conn:
            conn.execute("UPDATE projects SET world_bible=?, total_outline=?, volume_outlines=? WHERE id=?", ("旧世界观", "旧总纲", "旧分卷", self.project_id))
        async def fake_stream(*args, **kwargs):
            yield "生成的新设定内容。"

        with patch("app.routers.projects.stream_chat_completion", side_effect=fake_stream):
            r1 = self.client.post(
                f"/api/projects/{self.project_id}/generate-asset",
                json={"asset_type": "world_bible", "enable_web_search": False},
            )
        self.assertEqual(r1.status_code, 200, r1.text)
        with db_session() as conn:
            row = conn.execute(
                "SELECT dirty_fields_json FROM projects WHERE id = ?", (self.project_id,)
            ).fetchone()
        dirty = parse_dirty_fields(row["dirty_fields_json"])
        self.assertIn("total_outline", dirty, f"r1={r1.text[:500]}")

        with patch("app.routers.projects.stream_chat_completion", side_effect=fake_stream):
            r2 = self.client.post(
                f"/api/projects/{self.project_id}/generate-asset",
                json={"asset_type": "total_outline", "enable_web_search": False},
            )
        self.assertEqual(r2.status_code, 200, r2.text)
        with db_session() as conn:
            row = conn.execute(
                "SELECT dirty_fields_json FROM projects WHERE id = ?", (self.project_id,)
            ).fetchone()
        dirty_after = parse_dirty_fields(row["dirty_fields_json"])
        self.assertNotIn("total_outline", dirty_after)
        self.assertIn("volume_outlines", dirty_after)

    def test_batch_outlines_respects_overwrite_and_locks_without_swallowing(self) -> None:
        self._create_chapter(1, "第一章", outline="旧细纲1", outline_locked=1)
        self._create_chapter(2, "第二章", outline="旧细纲2", outline_locked=0)

        payload_json = json.dumps(
            {
                "arc_theme": "测试卷",
                "chapters": [
                    {"chapter_num": 1, "title": "第一章", "outline": "尝试覆盖锁定"},
                    {"chapter_num": 2, "title": "第二章", "outline": "新细纲2"},
                    {"chapter_num": 3, "title": "第三章", "outline": "新建细纲3"},
                ],
            },
            ensure_ascii=False,
        )

        with patch("app.services.llm_service.chat_completion_json", new_callable=AsyncMock, return_value=json.loads(payload_json)):
            r_no_ow = self.client.post(
                f"/api/projects/{self.project_id}/chapters/batch-outlines",
                json={
                    "start_chapter": 1,
                    "count": 3,
                    "auto_create_chapters": True,
                    "overwrite_existing": False,
                },
            )
        self.assertEqual(r_no_ow.status_code, 200, r_no_ow.text)
        d1 = r_no_ow.json()
        self.assertEqual(d1.get("skipped_locked"), [1])
        self.assertEqual(d1.get("skipped_existing"), [2])
        self.assertEqual(d1.get("created_chapters"), [3])
        self.assertEqual(d1.get("updated_chapters"), [])

        with patch("app.services.llm_service.chat_completion_json", new_callable=AsyncMock, return_value=json.loads(payload_json)):
            r_ow = self.client.post(
                f"/api/projects/{self.project_id}/chapters/batch-outlines",
                json={
                    "start_chapter": 1,
                    "count": 3,
                    "auto_create_chapters": True,
                    "overwrite_existing": True,
                },
            )
        self.assertEqual(r_ow.status_code, 200, r_ow.text)
        d2 = r_ow.json()
        self.assertEqual(d2.get("skipped_locked"), [1])
        self.assertEqual(d2.get("updated_chapters"), [2, 3])
        self.assertEqual(d2.get("created_chapters"), [])

        with db_session() as conn:
            ch1 = conn.execute(
                "SELECT outline FROM chapters WHERE project_id = ? AND chapter_num = 1",
                (self.project_id,),
            ).fetchone()
            ch2 = conn.execute(
                "SELECT outline FROM chapters WHERE project_id = ? AND chapter_num = 2",
                (self.project_id,),
            ).fetchone()
        self.assertEqual(ch1["outline"], "旧细纲1")
        self.assertIn("新细纲2", ch2["outline"])

    def test_clear_unlocked_outlines_preserves_locked_and_prose_and_snapshots(self) -> None:
        self._create_chapter(1, "锁章", outline="锁细纲", is_locked=1)
        self._create_chapter(2, "正文已写", outline="有正文细纲", content="已有正文内容。")
        self._create_chapter(3, "可清空", outline="待清空细纲", content="")
        self._create_chapter(4, "范围外", outline="保留细纲", content="")

        r = self.client.post(
            f"/api/projects/{self.project_id}/chapters/clear-unlocked-outlines",
            json={"chapter_numbers": [1, 2, 3]},
        )
        self.assertEqual(r.status_code, 200, r.text)
        data = r.json()
        self.assertEqual(data["cleared_count"], 1)
        self.assertEqual(data["cleared_chapters"], [3])
        self.assertEqual(data["skipped_locked"], [1])
        self.assertEqual(data["skipped_has_content"], [2])

        with db_session() as conn:
            rows = conn.execute(
                "SELECT chapter_num, outline FROM chapters WHERE project_id = ? ORDER BY chapter_num",
                (self.project_id,),
            ).fetchall()
        by_num = {int(row["chapter_num"]): row["outline"] for row in rows}
        self.assertEqual(by_num[1], "锁细纲")
        self.assertEqual(by_num[2], "有正文细纲")
        self.assertEqual(by_num[3], "")
        self.assertEqual(by_num[4], "保留细纲")

        snaps = list_batch_snapshots(self.project_id)
        self.assertTrue(len(snaps) >= 1)


    def test_clear_unlocked_outlines_ui_payload_chapter_ids_clear_only(self) -> None:
        id1 = self._create_chapter(1, "锁章", outline="锁细纲", is_locked=1)
        id2 = self._create_chapter(2, "正文已写", outline="有正文细纲", content="已有正文内容。")
        id3 = self._create_chapter(3, "可清空", outline="待清空细纲", content="")
        id4 = self._create_chapter(4, "未勾选", outline="保留细纲", content="")
        r = self.client.post(f"/api/projects/{self.project_id}/chapters/clear-unlocked-outlines", json={"delete_empty_chapters": False, "chapter_ids": [id1, id2, id3]})
        self.assertEqual(r.status_code, 200, r.text)
        data = r.json()
        self.assertEqual(data["mode"], "clear_outlines")
        self.assertEqual(data["cleared_count"], 1)
        self.assertEqual(data["cleared_chapters"], [3])
        self.assertEqual(data["deleted_count"], 0)
        self.assertEqual(data["skipped_locked"], [1])
        self.assertEqual(data["skipped_has_content"], [2])
        with db_session() as conn:
            rows = conn.execute("SELECT chapter_num, outline FROM chapters WHERE project_id = ? ORDER BY chapter_num", (self.project_id,)).fetchall()
        self.assertEqual(len(rows), 4)
        by_num = {int(row["chapter_num"]): row["outline"] for row in rows}
        self.assertEqual(by_num[1], "锁细纲")
        self.assertEqual(by_num[2], "有正文细纲")
        self.assertEqual(by_num[3], "")
        self.assertEqual(by_num[4], "保留细纲")
        self.assertTrue(len(list_batch_snapshots(self.project_id)) >= 1)

    def test_clear_unlocked_outlines_ui_payload_delete_empty_chapters(self) -> None:
        id1 = self._create_chapter(1, "细纲锁", outline="锁细纲", outline_locked=1)
        id2 = self._create_chapter(2, "正文已写", outline="有正文细纲", content="已有正文内容。")
        id3 = self._create_chapter(3, "有细纲空章", outline="待删细纲", content="")
        id4 = self._create_chapter(4, "全空章", outline="", content="")
        id5 = self._create_chapter(5, "未勾选空章", outline="保留", content="")
        r = self.client.post(f"/api/projects/{self.project_id}/chapters/clear-unlocked-outlines", json={"delete_empty_chapters": True, "chapter_ids": [id1, id2, id3, id4]})
        self.assertEqual(r.status_code, 200, r.text)
        data = r.json()
        self.assertEqual(data["mode"], "delete_empty_chapters")
        self.assertEqual(data["cleared_count"], 0)
        self.assertEqual(data["deleted_count"], 2)
        self.assertEqual(data["deleted_chapters"], [3, 4])
        self.assertEqual(data["skipped_locked"], [1])
        self.assertEqual(data["skipped_has_content"], [2])
        with db_session() as conn:
            rows = conn.execute("SELECT chapter_num FROM chapters WHERE project_id = ? ORDER BY chapter_num", (self.project_id,)).fetchall()
        self.assertEqual([int(row["chapter_num"]) for row in rows], [1, 2, 5])
        self.assertTrue(len(list_batch_snapshots(self.project_id)) >= 1)

    def test_clear_unlocked_outlines_delete_empty_all_scope(self) -> None:
        self._create_chapter(1, "全锁", outline="", is_locked=1)
        self._create_chapter(2, "正文", outline="", content="有字")
        self._create_chapter(3, "空", outline="", content="")
        r = self.client.post(f"/api/projects/{self.project_id}/chapters/clear-unlocked-outlines", json={"delete_empty_chapters": True})
        self.assertEqual(r.status_code, 200, r.text)
        data = r.json()
        self.assertEqual(data["deleted_count"], 1)
        self.assertEqual(data["deleted_chapters"], [3])
        self.assertEqual(data["skipped_locked"], [1])
        self.assertEqual(data["skipped_has_content"], [2])
        with db_session() as conn:
            rows = conn.execute("SELECT chapter_num FROM chapters WHERE project_id = ? ORDER BY chapter_num", (self.project_id,)).fetchall()
        self.assertEqual([int(row["chapter_num"]) for row in rows], [1, 2])


if __name__ == "__main__":
    unittest.main()
