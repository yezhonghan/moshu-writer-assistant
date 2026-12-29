"""Offline serial E2E workflow test (isolated temp DB + mocked LLM, zero paid tokens)."""

import asyncio
import json
import unittest
from unittest.mock import AsyncMock, patch

from fastapi import HTTPException
from _test_helpers import IsolatedDbTestCase, database


class TestE2ESerialWorkflow(IsolatedDbTestCase):
    db_filename = "test_e2e_serial.db"

    def test_serial_author_workflow_invariants(self):
        from app.models import (
            BatchChapterOutlineRequest,
            ProjectCreate,
            ProjectUpdate,
        )
        from app.routers import projects as pr
        from app.services.cloud_sync_service import (
            apply_core_sync_payload,
            build_core_sync_payload,
        )
        from app.services.moshu_service import build_asset_messages
        from app.services.safety_guard_service import (
            mark_downstream_dirty,
        )
        from app.services.self_rag_service import find_and_replace_across_project

        # 1) minimal 立项
        proj = pr.create_project(
            ProjectCreate(title="测试星河行", genre="科幻", logline="少年修补跃迁炉")
        )
        pid = int(proj["id"])

        # 2) 写世界观与人物卡
        pr.update_project(
            pid,
            ProjectUpdate(
                world_bible="## 核心梗\n星舰残骸回收与跃迁炉修复。\n## 势力\n灰港议会",
                character_matrix="## 主角\n林旧尘：退役维修工\n## 搭档\n苏守心：领航员",
            ),
        )

        # 3) extract_entities_from_assets (mocked LLM)
        llm_ent_v1 = {
            "entities": [
                {"name": "林旧尘", "category": "角色", "status": "活跃", "description": "初版维修工"},
                {"name": "苏守心", "category": "角色", "status": "活跃", "description": "领航员"},
            ]
        }
        with patch("app.routers.projects.chat_completion", new=AsyncMock(return_value=json.dumps(llm_ent_v1, ensure_ascii=False))):
            asyncio.run(pr.extract_entities_from_assets(pid))

        with database.db_session() as conn:
            ents = {r["name"]: dict(r) for r in conn.execute("SELECT * FROM entities WHERE project_id=?", (pid,)).fetchall()}
        self.assertIn("林旧尘", ents)
        self.assertIn("苏守心", ents)

        with database.db_session() as conn:
            conn.execute("UPDATE entities SET is_locked=1 WHERE id=?", (ents["苏守心"]["id"],))

        # 4) 修改世界观/人物卡并重提实体
        pr.update_project(
            pid,
            ProjectUpdate(
                character_matrix="## 主角\n陆青锋：星舰工程师\n## 搭档\n苏守心：领航员",
            ),
        )
        llm_ent_v2 = {
            "entities": [
                {"name": "陆青锋", "category": "角色", "status": "活跃", "description": "新主角"},
            ]
        }
        with patch("app.routers.projects.chat_completion", new=AsyncMock(return_value=json.dumps(llm_ent_v2, ensure_ascii=False))):
            asyncio.run(pr.extract_entities_from_assets(pid))

        with database.db_session() as conn:
            ents2 = {r["name"]: dict(r) for r in conn.execute("SELECT * FROM entities WHERE project_id=?", (pid,)).fetchall()}
        self.assertEqual(int(ents2["林旧尘"]["is_archived"] or 0), 1)
        self.assertEqual(int(ents2["苏守心"]["is_archived"] or 0), 0)
        self.assertEqual(int(ents2["陆青锋"]["is_archived"] or 0), 0)

        # 5) 断言 Prompt 无归档旧角色、无违禁范例、静态 system 不泄漏动态书名
        p_now = pr.get_project(pid)
        active_ents = [e for e in ents2.values() if not int(e.get("is_archived") or 0)]
        msgs = build_asset_messages(
            project=p_now,
            asset_type="total_outline",
            extra_instruction="",
        )
        active_names = {e["name"] for e in active_ents}
        self.assertNotIn("林旧尘", active_names)
        self.assertIn("苏守心", active_names)
        self.assertIn("陆青锋", active_names)
        sys_txt = "\n".join(m["content"] for m in msgs if m["role"] == "system")
        usr_txt = "\n".join(m["content"] for m in msgs if m["role"] == "user")
        self.assertNotIn("林旧尘", usr_txt)
        self.assertNotIn("测试星河行", sys_txt)
        for bad in ("掌柜", "周管事", "少算三成", "毒肉", "热醋", "验货单", "责任书", "十二枚", "小子，不是杂役", "墨迹已干"):
            self.assertNotIn(bad, sys_txt + usr_txt)

        # 6) 批量生成第1-2章细纲 + 默认不静默覆盖
        batch_out = {
            "arc_theme": "启航",
            "chapters": [
                {"chapter_num": 1, "title": "残骸警报", "pacing_role": "起", "tension_score": 7, "outline": "陆青锋发现跃迁炉异常。"},
                {"chapter_num": 2, "title": "暗潮初起", "pacing_role": "承", "tension_score": 8, "outline": "灰港议会封锁舱门。"},
            ],
        }
        with patch("app.services.llm_service.chat_completion_json", new=AsyncMock(return_value=batch_out)):
            res = asyncio.run(
                pr.generate_batch_chapter_outlines(
                    pid,
                    BatchChapterOutlineRequest(start_chapter=1, count=2, auto_create_chapters=True),
                )
            )
        self.assertEqual(res["created_chapters"], [1, 2])
        with patch("app.services.llm_service.chat_completion_json", new=AsyncMock(return_value=batch_out)):
            res2 = asyncio.run(
                pr.generate_batch_chapter_outlines(
                    pid,
                    BatchChapterOutlineRequest(start_chapter=1, count=2, auto_create_chapters=True),
                )
            )
        self.assertEqual(res2["skipped_existing"], [1, 2])
        self.assertEqual(res2["updated_chapters"], [])

        # 7) 锁定报 423 + 下游标脏
        with database.db_session() as conn:
            conn.execute("UPDATE projects SET locked_fields_json=? WHERE id=?", ('["volume_outlines"]', pid))
        with self.assertRaises(HTTPException) as ctx:
            asyncio.run(
                pr.refine_project_asset(
                    pid,
                    pr.RefineAssetRequest(field="volume_outlines", instruction="增加冲突"),
                )
            )
        self.assertEqual(ctx.exception.status_code, 423)

        with database.db_session() as conn:
            conn.execute("UPDATE projects SET locked_fields_json=? WHERE id=?", ("[]", pid))
        with database.db_session() as conn:
            mark_downstream_dirty(pid, source_type="asset", source_key="volume_outlines", source_label="测试上游变更", conn=conn)
            ch1_id = conn.execute("SELECT id FROM chapters WHERE project_id=? AND chapter_num=1", (pid,)).fetchone()["id"]
            conn.execute("UPDATE chapters SET outline_locked=1, content_locked=1, content='测试星河行第一章' WHERE id=?", (ch1_id,))

        # 8) find_and_replace_across_project 跳过锁定章节
        fr = find_and_replace_across_project(pid, "测试星河行", "新书名", include_assets=False, sync_entities=True)
        self.assertIn(1, fr["skipped_locked_chapters"])

        # 9) cloud_sync_service 完整同步并恢复新字段
        payload = build_core_sync_payload()
        with database.db_session() as conn:
            conn.execute("DELETE FROM entity_relations WHERE project_id=?", (pid,))
            conn.execute("DELETE FROM entity_snapshots WHERE project_id=?", (pid,))
            conn.execute("DELETE FROM entities WHERE project_id=?", (pid,))
            conn.execute("DELETE FROM chapters WHERE project_id=?", (pid,))
            conn.execute("DELETE FROM projects WHERE id=?", (pid,))
        apply_core_sync_payload(payload, respect_local_tombstones=False)
        with database.db_session() as conn:
            rp = conn.execute("SELECT * FROM projects WHERE title=?", ("测试星河行",)).fetchone()
            self.assertIsNotNone(rp)
            rpid = int(rp["id"])
            rents = {r["name"]: dict(r) for r in conn.execute("SELECT * FROM entities WHERE project_id=?", (rpid,)).fetchall()}
            rchs = {int(r["chapter_num"]): dict(r) for r in conn.execute("SELECT * FROM chapters WHERE project_id=?", (rpid,)).fetchall()}
        self.assertEqual(int(rents["林旧尘"]["is_archived"] or 0), 1)
        self.assertEqual(int(rents["苏守心"]["is_locked"] or 0), 1)
        self.assertEqual(int(rchs[1]["outline_locked"] or 0), 1)


if __name__ == "__main__":
    unittest.main()
