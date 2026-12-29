import asyncio
import json
import sys
import unittest
from pathlib import Path
from unittest.mock import patch

TESTS_DIR = Path(__file__).resolve().parent
if str(TESTS_DIR) not in sys.path:
    sys.path.insert(0, str(TESTS_DIR))

from _test_helpers import IsolatedDbTestCase  # noqa: E402
from fastapi import HTTPException  # noqa: E402
from starlette.requests import Request  # noqa: E402

from app.database import db_session  # noqa: E402
from app.models import (  # noqa: E402
    ChapterUpdate,
    GuardBatchSnapshotRequest,
    GuardDirtyClearRequest,
    GuardImpactPreviewRequest,
    GuardLockRequest,
    GuardPostCheckRequest,
    ProjectUpdate,
    WriterGenerateRequest,
)
from app.routers import projects as projects_router  # noqa: E402
from app.routers import trends as trends_router  # noqa: E402
from app.routers import writer as writer_router  # noqa: E402
from app.services.ai_history_service import save_snapshot  # noqa: E402
from app.services.safety_guard_service import (  # noqa: E402
    clear_dirty,
    create_batch_snapshot,
    get_guard_status,
    list_batch_snapshots,
    mark_downstream_dirty,
    restore_batch_snapshot,
    run_post_check,
    scan_impact,
    set_lock,
)


class SafetyGuardTests(IsolatedDbTestCase):
    def setUp(self) -> None:
        super().setUp()
        with db_session() as conn:
            cur = conn.execute(
                """
                INSERT INTO projects (
                    title, genre, world_bible, character_matrix, total_outline,
                    volume_outlines, style_fingerprint, locked_fields_json, dirty_fields_json, created_at, updated_at
                ) VALUES (?, ?, ?, ?, ?, ?, ?, '[]', '{}', '2026-12-27T00:00:00', '2026-12-27T00:00:00')
                """,
                (
                    "测试项目",
                    "玄幻",
                    "青州宗门设定。主角债期30天，需偿还灵石500枚。沈清河掌管藏经阁。",
                    "林砚：主角，身负30天债期。\n沈清河：藏经阁长老。",
                    "总纲：林砚在30天内偿还500枚灵石，与沈清河达成协议。",
                    "# 第一卷 风起青州\n故事卡1：林砚入宗\n# 第二卷 藏经暗潮\n故事卡2：沈清河设局\n故事卡3：债务危机",
                    "冷峻克制，少用感叹号。",
                ),
            )
            self.project_id = int(cur.lastrowid)

            c1 = conn.execute(
                """
                INSERT INTO chapters (project_id, chapter_num, title, outline, content, summary, word_count, updated_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, '2026-12-27T00:00:00')
                """,
                (
                    self.project_id,
                    1,
                    "负债入门",
                    "林砚发现自己背负30天债期，遇到沈清河。",
                    "林砚翻开账册，上面写着债期30天，灵石500枚。沈清河冷眼看着他。" * 4,
                    "林砚得知债期与沈清河。",
                    100,
                ),
            )
            self.ch1_id = int(c1.lastrowid)

            c2 = conn.execute(
                """
                INSERT INTO chapters (project_id, chapter_num, title, outline, content, summary, word_count, updated_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, '2026-12-27T00:00:00')
                """,
                (
                    self.project_id,
                    2,
                    "暗流初涌",
                    "沈清河提示藏经阁旧规。",
                    "",
                    "",
                    0,
                ),
            )
            self.ch2_id = int(c2.lastrowid)

            e1 = conn.execute(
                """
                INSERT INTO entities (project_id, name, category, description, updated_at)
                VALUES (?, ?, ?, ?, '2026-12-27T00:00:00')
                """,
                (
                    self.project_id,
                    "沈清河",
                    "人物",
                    "藏经阁长老，掌控宗门旧账。",
                ),
            )
            self.ent_id = int(e1.lastrowid)

    def test_layer1_lock_and_http_423_protection(self) -> None:
        # Lock asset field
        res = set_lock(self.project_id, target_type="asset", field="world_bible", locked=True)
        self.assertTrue(res["ok"])
        self.assertIn("world_bible", res["locked_fields"])

        with self.assertRaises(HTTPException) as ctx:
            projects_router.update_project(
                self.project_id,
                ProjectUpdate(world_bible="试图覆盖已锁定的世界观设定内容"),
            )
        self.assertEqual(ctx.exception.status_code, 423)

        # Unlock asset field allows update
        set_lock(self.project_id, target_type="asset", field="world_bible", locked=False)
        projects_router.update_project(
            self.project_id,
            ProjectUpdate(world_bible="青州宗门设定。主角债期30天，需偿还灵石500枚。沈清河掌管藏经阁。新增补充。"),
        )

        # Lock chapter outline only
        set_lock(self.project_id, target_type="chapter", target_id=self.ch1_id, locked=True, scope="outline")
        with self.assertRaises(HTTPException) as ctx:
            projects_router.update_chapter(
                self.project_id, self.ch1_id,
                ChapterUpdate(outline="试图覆盖细纲"),
            )
        self.assertEqual(ctx.exception.status_code, 423)

        # Content is still editable when only outline is locked
        projects_router.update_chapter(
            self.project_id, self.ch1_id,
            ChapterUpdate(content="林砚翻开账册，上面写着债期30天，灵石500枚。沈清河冷眼看着他。补充一句。"),
        )

        # Full lock blocks delete
        set_lock(self.project_id, target_type="chapter", target_id=self.ch1_id, locked=True, scope="all")
        with self.assertRaises(HTTPException) as ctx:
            projects_router.delete_chapter(self.project_id, self.ch1_id)
        self.assertEqual(ctx.exception.status_code, 423)

        # Entity lock persisted and visible in guard status
        set_lock(self.project_id, target_type="entity", target_id=self.ent_id, locked=True)
        status = get_guard_status(self.project_id)
        self.assertEqual(len(status["locked_entities"]), 1)
        self.assertEqual(status["locked_entities"][0]["name"], "沈清河")

    def test_layer2_impact_ripple_preview(self) -> None:
        set_lock(self.project_id, target_type="chapter", target_id=self.ch1_id, locked=True, scope="all")
        impact = scan_impact(
            self.project_id,
            target_type="asset",
            target_key="world_bible",
            new_text="青州宗门设定。债期60天，沈清河退位。",
        )
        self.assertGreaterEqual(impact["summary"]["assets_count"], 2)
        self.assertGreaterEqual(impact["summary"]["chapters_count"], 1)
        self.assertGreaterEqual(impact["summary"]["locked_count"], 1)
        ch_ids = [c["id"] for c in impact["affected_chapters"]]
        self.assertIn(self.ch1_id, ch_ids)

    def test_layer3_post_self_check_blocks_and_warns(self) -> None:
        # Lock entity 沈清河
        set_lock(self.project_id, target_type="entity", target_id=self.ent_id, locked=True)
        set_lock(self.project_id, target_type="asset", field="world_bible", locked=True)

        # Empty overwrite blocked
        empty_res = run_post_check(
            self.project_id,
            target_type="chapter_content",
            target_key=str(self.ch1_id),
            old_text="长文本" * 40,
            new_text="",
        )
        self.assertFalse(empty_res["ok"])
        self.assertEqual(empty_res["level"], "block")
        self.assertTrue(any(i["code"] == "EMPTY_OVERWRITE" for i in empty_res["issues"]))

        # Locked entity drop blocked
        drop_res = run_post_check(
            self.project_id,
            target_type="asset",
            target_key="total_outline",
            old_text="总纲：林砚与沈清河达成协议。",
            new_text="总纲：林砚独自离宗。",
        )
        self.assertFalse(drop_res["ok"])
        self.assertTrue(any(i["code"] == "LOCKED_ENTITY_DROPPED" for i in drop_res["issues"]))

        # Placeholder + core value conflict warns
        warn_res = run_post_check(
            self.project_id,
            target_type="asset",
            target_key="total_outline",
            old_text="总纲：林砚与沈清河达成协议。债期30天。",
            new_text="总纲：林砚与沈清河达成协议。债期90天。此处待补充。",
        )
        self.assertTrue(warn_res["ok"])
        self.assertEqual(warn_res["level"], "warn")
        codes = {i["code"] for i in warn_res["issues"]}
        self.assertIn("PLACEHOLDER_DETECTED", codes)
        self.assertIn("CORE_VALUE_CONFLICT", codes)

        # Router enforces HTTP 409 on block, skip_post_check allows override
        with self.assertRaises(HTTPException) as ctx:
            projects_router.update_project(
                self.project_id,
                ProjectUpdate(total_outline="总纲：林砚独自离宗，删除了锁定人物。"),
            )
        self.assertEqual(ctx.exception.status_code, 409)

        projects_router.update_project(
            self.project_id,
            ProjectUpdate(total_outline="总纲：林砚独自离宗，删除了锁定人物。", skip_post_check=True),
        )

    def test_layer4_batch_dual_bios_snapshot_and_rollback(self) -> None:
        snap = create_batch_snapshot(self.project_id, label="批量前双BIOS", trigger="批量章纲")
        snap_id = int(snap["id"])
        self.assertGreater(snap_id, 0)

        # Mutate asset, lock state, and chapter
        set_lock(self.project_id, target_type="asset", field="world_bible", locked=True)
        with db_session() as conn:
            conn.execute(
                "UPDATE projects SET total_outline = '被污染的总纲' WHERE id = ?",
                (self.project_id,),
            )
            conn.execute(
                "UPDATE chapters SET outline = '被污染的细纲', dirty_flag = 1 WHERE id = ?",
                (self.ch1_id,),
            )

        res = restore_batch_snapshot(snap_id)
        self.assertTrue(res["ok"])
        self.assertEqual(res["restored_chapters"], 2)
        self.assertIn("backup_snapshot", res)

        with db_session() as conn:
            prow = conn.execute("SELECT total_outline, locked_fields_json FROM projects WHERE id = ?", (self.project_id,)).fetchone()
            self.assertIn("30天内偿还", prow["total_outline"])
            self.assertEqual(prow["locked_fields_json"], "[]")
            crow = conn.execute("SELECT outline, dirty_flag FROM chapters WHERE id = ?", (self.ch1_id,)).fetchone()
            self.assertIn("30天债期", crow["outline"])
            self.assertEqual(int(crow["dirty_flag"] or 0), 0)

        snaps = list_batch_snapshots(self.project_id)
        self.assertGreaterEqual(len(snaps), 2)

    def test_layer5_dirty_flag_isolation_and_clear(self) -> None:
        with db_session() as conn:
            orig_ch1_content = conn.execute("SELECT content FROM chapters WHERE id = ?", (self.ch1_id,)).fetchone()["content"]

        marked = mark_downstream_dirty(
            self.project_id,
            source_type="asset",
            source_key="world_bible",
            source_label="世界观设定集",
            new_text="青州宗门设定。债期60天。沈清河掌管藏经阁。",
        )
        self.assertGreaterEqual(marked["assets_marked"], 1)
        self.assertGreaterEqual(marked["chapters_marked"], 1)

        # Ensure downstream chapter text was NEVER auto-overwritten
        with db_session() as conn:
            after_ch1 = conn.execute("SELECT content, dirty_flag, dirty_source FROM chapters WHERE id = ?", (self.ch1_id,)).fetchone()
            self.assertEqual(after_ch1["content"], orig_ch1_content)
            self.assertEqual(int(after_ch1["dirty_flag"]), 1)
            self.assertEqual(after_ch1["dirty_source"], "asset:world_bible")

        status = get_guard_status(self.project_id)
        self.assertGreaterEqual(status["summary"]["dirty_total"], 2)

        clear_dirty(self.project_id, target_type="all")
        status_after = get_guard_status(self.project_id)
        self.assertEqual(status_after["summary"]["dirty_total"], 0)

    def test_router_guard_endpoints_smoke(self) -> None:
        st = projects_router.get_project_guard_status(self.project_id)
        self.assertEqual(st["project_id"], self.project_id)

        lock_res = projects_router.toggle_project_guard_lock(
            self.project_id,
            GuardLockRequest(target_type="asset", field="style_fingerprint", locked=True),
        )
        self.assertTrue(lock_res["ok"])

        imp = projects_router.preview_project_guard_impact(
            self.project_id,
            GuardImpactPreviewRequest(target_type="asset", target_key="world_bible", new_text="沈清河"),
        )
        self.assertIn("summary", imp)

        chk = projects_router.check_project_guard_post(
            self.project_id,
            GuardPostCheckRequest(target_type="asset", target_key="style_fingerprint", old_text="旧文", new_text="新文"),
        )
        self.assertTrue(chk["ok"])

        snap = projects_router.create_project_guard_batch_snapshot(
            self.project_id,
            GuardBatchSnapshotRequest(label="接口烟测快照", trigger="手存"),
        )
        self.assertTrue(snap["ok"])

        lst = projects_router.list_project_guard_batch_snapshots(self.project_id)
        self.assertGreaterEqual(len(lst["items"]), 1)

        clr = projects_router.clear_project_guard_dirty(
            self.project_id,
            GuardDirtyClearRequest(target_type="all"),
        )
        self.assertTrue(clr["ok"])

    def test_restore_snapshot_enforces_locks_and_http_423(self) -> None:
        snap_asset = save_snapshot(
            kind="asset_snapshot:world_bible",
            content="旧版世界观：青州旧域。",
            title="旧版世界观备份",
            trigger="手存",
            project_id=self.project_id,
        )
        set_lock(self.project_id, target_type="asset", field="world_bible", locked=True)
        with self.assertRaises(HTTPException) as ctx_asset:
            projects_router.restore_history_snapshot(int(snap_asset["id"]))
        self.assertEqual(ctx_asset.exception.status_code, 423)

        snap_ch = save_snapshot(
            kind="chapter_snapshot:content",
            content="旧版第1章正文。",
            title="第1章旧稿",
            trigger="手存",
            project_id=self.project_id,
            chapter_id=self.ch1_id,
        )
        set_lock(self.project_id, target_type="chapter", target_id=self.ch1_id, scope="content", locked=True)
        with self.assertRaises(HTTPException) as ctx_ch:
            projects_router.restore_history_snapshot(int(snap_ch["id"]))
        self.assertEqual(ctx_ch.exception.status_code, 423)

        set_lock(self.project_id, target_type="chapter", target_id=self.ch1_id, scope="content", locked=False)
        res = projects_router.restore_history_snapshot(int(snap_ch["id"]))
        self.assertTrue(res["ok"])
        with db_session() as conn:
            ch_after = conn.execute("SELECT content FROM chapters WHERE id = ?", (self.ch1_id,)).fetchone()
            self.assertEqual(ch_after["content"], "旧版第1章正文。")

    def test_assemble_scenes_enforces_content_lock(self) -> None:
        with db_session() as conn:
            conn.execute(
                """
                INSERT INTO chapter_scenes (chapter_id, scene_order, title, content, updated_at)
                VALUES (?, 1, '开场', '场景一正文内容。', '2026-12-27T00:00:00')
                """,
                (self.ch1_id,),
            )
            orig_content = conn.execute("SELECT content FROM chapters WHERE id = ?", (self.ch1_id,)).fetchone()["content"]

        set_lock(self.project_id, target_type="chapter", target_id=self.ch1_id, scope="content", locked=True)
        with self.assertRaises(HTTPException) as ctx:
            projects_router.assemble_scenes_to_chapter(self.project_id, self.ch1_id)
        self.assertEqual(ctx.exception.status_code, 423)

        with db_session() as conn:
            after = conn.execute("SELECT content FROM chapters WHERE id = ?", (self.ch1_id,)).fetchone()["content"]
            self.assertEqual(after, orig_content)

    def test_refine_asset_and_entity_mark_downstream_dirty_with_valid_kwargs(self) -> None:
        async def _fake_chat(*args, **kwargs):
            text = json.dumps(args[0]) if args else ""
            if "核心设定描述" in text or "TRIGGER" in text or "aliases" in text:
                return json.dumps({
                    "name": "沈清河",
                    "status": "闭关",
                    "aliases": "沈长老",
                    "trigger_keywords": "沈清河,藏经阁",
                    "description": "藏经阁长老，已调高宗门灵石利息至600枚。",
                }, ensure_ascii=False)
            return "青州宗门设定新版：主角债期60天，沈清河掌控内门旧账。"

        with patch.object(projects_router, "chat_completion", side_effect=_fake_chat):
            asset_res = asyncio.run(
                projects_router.refine_project_asset(
                    self.project_id,
                    projects_router.RefineAssetRequest(field="world_bible", instruction="修改债期为60天"),
                )
            )
            self.assertTrue(asset_res["ok"])

            ent_res = asyncio.run(
                projects_router.refine_entity(
                    self.project_id,
                    self.ent_id,
                    projects_router.RefineEntityRequest(instruction="状态改为闭关"),
                )
            )
            self.assertEqual(ent_res["status"], "闭关")

        with db_session() as conn:
            crow = conn.execute("SELECT dirty_flag, dirty_source FROM chapters WHERE id = ?", (self.ch1_id,)).fetchone()
            self.assertEqual(int(crow["dirty_flag"]), 1)
            self.assertIn(crow["dirty_source"], ("asset:world_bible", f"entity:{self.ent_id}"))

    def test_trends_apply_report_enforces_style_lock_and_saves_backup(self) -> None:
        report_json = json.dumps({
            "commercial_packaging": {"goldfinger_loop": "每三章小兑现一次"},
            "style_dna_rules": ["短句推进动作，对话不加括号解释"],
            "scene_style_dna": {"battle": "三招定胜负，禁止堆叠光效描写"},
        }, ensure_ascii=False)
        with db_session() as conn:
            cur = conn.execute(
                """
                INSERT INTO book_deconstruct_reports (
                    book_key, platform, title, status, report_json, created_at, updated_at
                ) VALUES ('custom:test_book_1', 'custom', '对标神作', 'done', ?, '2026-12-27T00:00:00', '2026-12-27T00:00:00')
                """,
                (report_json,),
            )
            report_id = int(cur.lastrowid)

        set_lock(self.project_id, target_type="asset", field="style_fingerprint", locked=True)
        with self.assertRaises(HTTPException) as ctx:
            asyncio.run(
                trends_router.apply_report_to_project(
                    report_id,
                    trends_router.ApplyReportToProjectRequest(project_id=self.project_id, mode="style_dna"),
                )
            )
        self.assertEqual(ctx.exception.status_code, 423)

        set_lock(self.project_id, target_type="asset", field="style_fingerprint", locked=False)
        res = asyncio.run(
            trends_router.apply_report_to_project(
                report_id,
                trends_router.ApplyReportToProjectRequest(project_id=self.project_id, mode="style_dna"),
            )
        )
        self.assertTrue(res["ok"])
        with db_session() as conn:
            proj_after = conn.execute("SELECT style_fingerprint FROM projects WHERE id = ?", (self.project_id,)).fetchone()
            self.assertIn("BENCHMARK_DNA_START", proj_after["style_fingerprint"])
            bk = conn.execute(
                "SELECT content FROM ai_generation_history WHERE project_id = ? AND kind = 'asset_snapshot:style_fingerprint'",
                (self.project_id,),
            ).fetchall()
            self.assertGreaterEqual(len(bk), 1)
            self.assertIn("冷峻克制", bk[0]["content"])

    def test_writer_beat_sheet_locked_outline_keeps_persisted_false(self) -> None:
        class _FakeRequest:
            async def is_disconnected(self) -> bool:
                return False

        async def _fake_stream(*args, **kwargs):
            set_lock(self.project_id, target_type="chapter", target_id=self.ch1_id, scope="outline", locked=True)
            yield "1. 节拍一：林砚查账\n2. 节拍二：沈清河施压"

        async def _run_sse():
            with patch.object(writer_router, "stream_chat_completion", side_effect=_fake_stream):
                resp = await writer_router.generate_content(
                    WriterGenerateRequest(
                        project_id=self.project_id,
                        chapter_id=self.ch1_id,
                        mode="beat_sheet",
                        instruction="生成两幕节拍",
                    ),
                    _FakeRequest(),
                )
                chunks = []
                async for item in resp.body_iterator:
                    chunks.append(item.decode("utf-8") if isinstance(item, bytes) else str(item))
                return "".join(chunks)

        raw_sse = asyncio.run(_run_sse())
        events = []
        for line in raw_sse.splitlines():
            if line.startswith("data: "):
                events.append(json.loads(line[6:]))
        done_ev = [ev for ev in events if ev.get("type") == "done"]
        self.assertTrue(done_ev)
        self.assertFalse(done_ev[-1].get("outline_persisted", True))
        self.assertTrue(done_ev[-1].get("outline_skip_reason"))
        with db_session() as conn:
            ch_row = conn.execute("SELECT outline FROM chapters WHERE id = ?", (self.ch1_id,)).fetchone()
            self.assertIn("林砚发现自己背负30天债期", ch_row["outline"])


if __name__ == "__main__":
    unittest.main()
