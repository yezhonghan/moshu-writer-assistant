"""Offline isolated-DB tests for snapshots, search, and chapter elements."""
import unittest
from _test_helpers import IsolatedDbTestCase
from app.database import db_session
from app.routers.projects import (
    SnapshotCreateRequest, create_manual_snapshot, get_chapter_elements,
    restore_history_snapshot, search_project_keyword,
)
from app.services.ai_history_service import (
    DEFAULT_SNAPSHOT_CAP, list_ai_history, restore_snapshot, save_snapshot,
)

class SnapshotsSearchElementsTests(IsolatedDbTestCase):
    def _seed(self):
        now = "2026-12-26T12:00:00"
        with db_session() as conn:
            cur = conn.execute(
                "INSERT INTO projects (title, genre, logline, outline_style, world_bible, character_matrix, total_outline, volume_outlines, style_fingerprint, created_at, updated_at) VALUES (?,?,?,?,?,?,?,?,?,?,?)",
                ("测试仙侠录", "玄幻", "林越持银币入青云城", "爽文", "## 地点\n- **青云城**：重镇\n- 旧名：青石镇\n## 物品\n| 名称 | 说明 |\n| 银币 | 货币 |", "### 林越（主角）\n- **苏清雪**：执事\n林三 -> 林越", "总纲：林越逆袭", "## 第1卷\n### 阶段一 第1-5章\n- 下幕变现物品：黑市令牌\n- 钩子：神秘老者盯上林越", "明快", now, now),
            )
            pid = int(cur.lastrowid)
            cur2 = conn.execute(
                "INSERT INTO chapters (project_id, chapter_num, title, outline, content, summary, word_count, updated_at) VALUES (?,?,?,?,?,?,?,?)",
                (pid, 1, "青云城初遇", "林越携银币进青云城会苏清雪。", "林越进青云城，摸出500银币。苏清雪点头。\n掌柜要500银币，林越又付500银币，旁有玄铁丹。\n这玄铁丹药力浑厚，众人议论林三旧称。", "初遇", 70, now),
            )
            cid = int(cur2.lastrowid)
            conn.execute("INSERT INTO entities (project_id, name, aliases, category, status, description, updated_at) VALUES (?,?,?,?,?,?,?)", (pid, "废弃令牌", "老令牌", "物品", "已废弃", "旧物", now))
        return pid, cid

    def test_snapshot_metadata_and_dedup(self):
        pid, cid = self._seed()
        s1 = save_snapshot(kind="chapter_snapshot:content", content="第一版正文内容", title="首写前", trigger="首写", project_id=pid, chapter_id=cid, model_name="mock-v1", new_content="第一版正文内容变长")
        self.assertEqual(s1["meta"]["trigger"], "首写")
        self.assertEqual(s1["meta"]["model_name"], "mock-v1")
        self.assertGreater(s1["meta"]["char_delta"], 0)
        self.assertEqual(save_snapshot(kind="chapter_snapshot:content", content="第一版正文内容", trigger="重生成", project_id=pid, chapter_id=cid), {})
        m = create_manual_snapshot(pid, SnapshotCreateRequest(kind="chapter_snapshot:content", content="第一版正文内容", trigger="手存", chapter_id=cid))
        self.assertTrue(m["ok"])
        self.assertEqual(m["item"]["meta"]["trigger"], "手存")

    def test_snapshot_retention_cap(self):
        pid, _ = self._seed()
        for i in range(DEFAULT_SNAPSHOT_CAP + 8):
            save_snapshot(kind="asset_snapshot:world_bible", content=f"世界观版本{i}", trigger="微调", project_id=pid, max_per_scope=DEFAULT_SNAPSHOT_CAP)
        self.assertEqual(len(list_ai_history(kind="asset_snapshot:world_bible", project_id=pid, limit=100)), DEFAULT_SNAPSHOT_CAP)

    def test_restore_snapshot_backs_up_current_first(self):
        pid, cid = self._seed()
        s = save_snapshot(kind="chapter_snapshot:content", content="旧版本正文", trigger="重生成", project_id=pid, chapter_id=cid)
        res = restore_history_snapshot(s["id"])
        self.assertTrue(res["ok"])
        self.assertEqual(res["backup_item"]["meta"]["trigger"], "恢复前备份")
        with db_session() as conn:
            self.assertEqual(conn.execute("SELECT content FROM chapters WHERE id=?", (cid,)).fetchone()["content"], "旧版本正文")
        a = save_snapshot(kind="asset_snapshot:world_bible", content="旧世界观", trigger="微调", project_id=pid)
        ares = restore_snapshot(a["id"])
        self.assertEqual(ares["target_type"], "asset")
        self.assertEqual(ares["backup_item"]["meta"]["trigger"], "恢复前备份")

    def test_cross_project_keyword_search(self):
        pid, cid = self._seed()
        save_snapshot(kind="chapter_snapshot:content", content="快照里的林越", trigger="手存", project_id=pid, chapter_id=cid)
        res = search_project_keyword(pid, q="林越", limit=20)
        self.assertGreaterEqual(res["total"], 3)
        self.assertTrue({"asset", "chapter_content", "snapshot"}.issubset({i["source_type"] for i in res["items"]}))
        self.assertEqual(search_project_keyword(pid, q="   ")["total"], 0)

    def test_zero_token_chapter_elements(self):
        pid, cid = self._seed()
        res = get_chapter_elements(pid, cid)
        self.assertIn("林越", [x["name"] for x in res["groups"]["characters"]])
        self.assertIn("青云城", [x["name"] for x in res["groups"]["locations"]])
        self.assertIn("银币", [x["name"] for x in res["groups"]["items"]])
        self.assertIn("玄铁丹", [c["term"] for c in res["candidates"]])
        ct = {(c["kind"], c["term"]) for c in res["conflicts"]}
        self.assertIn(("stale_name", "林三"), ct)
        self.assertIn(("repeated_number", "500银币"), ct)
        self.assertEqual(res["continuity"]["monetize_item"], "黑市令牌")

if __name__ == "__main__":
    unittest.main()
