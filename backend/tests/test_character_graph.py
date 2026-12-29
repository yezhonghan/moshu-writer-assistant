import os
import sys
import tempfile
import unittest
from pathlib import Path

BACKEND_ROOT = Path(__file__).resolve().parent.parent
if str(BACKEND_ROOT) not in sys.path:
    sys.path.insert(0, str(BACKEND_ROOT))

import app.database as db_mod
from app.database import init_db, db_session
from app.services.character_graph_service import (
    classify_relation_kind,
    build_character_graph,
    upsert_character_edge_by_name,
    hide_parsed_edge,
)


class TestCharacterGraph(unittest.TestCase):
    def setUp(self):
        self.tmpdir = tempfile.TemporaryDirectory()
        self.db_path = Path(self.tmpdir.name) / "test_graph.db"
        self._orig_db_path = db_mod.DB_PATH
        db_mod.DB_PATH = self.db_path
        init_db()
        with db_session() as conn:
            conn.execute(
                """
                INSERT INTO projects (id, title, genre, logline, character_matrix, created_at, updated_at)
                VALUES (1, '测试仙侠', '仙侠', '测试简介', ?, '2026-12-27T00:00:00', '2026-12-27T00:00:00')
                """,
                (
                    """
# 核心人物矩阵

## 1. 主角团与核心人物
### 林越（主角）
- 立场：主角
- 境界：炼气三层
- 活跃阶段：第1-30章

### 苏清寒
- 立场：盟友
- 境界：筑基初期

## 2.5 核心人物关系边清单（供关系网状图自动解析）
- 林越 → 赵虎｜敌对｜赵虎栽赃偷灵草
- 林越 → 苏清寒｜盟友｜同门师姐暗中照拂
- 林越 → 周掌柜｜利益｜欠药债三十块灵石
- 苏清寒 → 王长老｜暗线｜暗卖内门名额

## 3. 配角池
| 姓名 | 身份/定位 | 立场 | 与主角关系 |
| --- | --- | --- | --- |
| 钱多多 | 坊市摊主 | 中立 | 倒卖残次丹药交易 |
| 陈厉 | 执法堂执事 | 敌对 | 嫉妒林越并屡次打压 |
""".strip(),
                ),
            )
            conn.execute(
                """
                INSERT INTO chapters (project_id, chapter_num, title, outline, content, updated_at)
                VALUES (1, 1, '开局遭栽赃', '林越与赵虎冲突', '林越盯着赵虎，苏清寒在一旁没有说话。周掌柜记下了账。', '2026-12-27T00:00:00')
                """
            )

    def tearDown(self):
        db_mod.DB_PATH = self._orig_db_path
        self.tmpdir.cleanup()

    def test_classify_relation_kind(self):
        self.assertEqual(classify_relation_kind("敌对"), "hostile")
        self.assertEqual(classify_relation_kind("冲突", "赵虎栽赃偷灵草"), "hostile")
        self.assertEqual(classify_relation_kind("盟友"), "ally")
        self.assertEqual(classify_relation_kind("师姐", "同门师姐照拂"), "ally")
        self.assertEqual(classify_relation_kind("利益"), "interest")
        self.assertEqual(classify_relation_kind("债主", "欠药债三十块灵石"), "interest")
        self.assertEqual(classify_relation_kind("暗线"), "secret")
        self.assertEqual(classify_relation_kind("隐秘", "暗卖内门名额"), "secret")

    def test_parse_structured_edges_and_role_pool(self):
        graph = build_character_graph(1)
        node_names = {n["name"] for n in graph["nodes"]}
        for expected in ("林越", "赵虎", "苏清寒", "周掌柜", "王长老", "钱多多", "陈厉"):
            self.assertIn(expected, node_names)

        edge_triples = {(e["source"], e["target"], e["semantic_kind"]) for e in graph["edges"]}
        self.assertIn(("林越", "赵虎", "hostile"), edge_triples)
        self.assertIn(("林越", "苏清寒", "ally"), edge_triples)
        self.assertIn(("林越", "周掌柜", "interest"), edge_triples)
        self.assertIn(("苏清寒", "王长老", "secret"), edge_triples)

        kinds_for_qianduoduo = {
            e["semantic_kind"] for e in graph["edges"] if "钱多多" in (e["source"], e["target"])
        }
        self.assertIn("interest", kinds_for_qianduoduo)
        kinds_for_chenli = {
            e["semantic_kind"] for e in graph["edges"] if "陈厉" in (e["source"], e["target"])
        }
        self.assertIn("hostile", kinds_for_chenli)

        stats = graph["stats"]
        self.assertEqual(stats["total_edges"], len(graph["edges"]))
        self.assertEqual(stats["total_nodes"], len(graph["nodes"]))

    def test_manual_edge_add_edit_delete_persistence(self):
        created = upsert_character_edge_by_name(
            project_id=1,
            source_name="林越",
            target_name="王长老",
            relation_type="暗线",
            description="互相握有把柄",
            effective_chapter=1,
        )
        rel_id = created["id"]
        self.assertIsNotNone(rel_id)

        graph = build_character_graph(1)
        manual_edges = [e for e in graph["edges"] if e["is_manual"]]
        self.assertTrue(
            any(
                e["source"] == "林越"
                and e["target"] == "王长老"
                and e["semantic_kind"] == "secret"
                for e in manual_edges
            )
        )

        # Edit existing manual edge
        updated = upsert_character_edge_by_name(
            project_id=1,
            source_name="林越",
            target_name="王长老",
            relation_type="敌对",
            description="彻底撕破脸",
            effective_chapter=2,
            relation_id=rel_id,
        )
        self.assertEqual(updated["id"], rel_id)
        graph2 = build_character_graph(1)
        found = [e for e in graph2["edges"] if e.get("relation_id") == rel_id]
        self.assertEqual(len(found), 1)
        self.assertEqual(found[0]["semantic_kind"], "hostile")
        self.assertEqual(found[0]["description"], "彻底撕破脸")

        # Delete
        with db_session() as conn:
            conn.execute("DELETE FROM entity_relations WHERE id = ? AND project_id = ?", (rel_id, 1))
        graph3 = build_character_graph(1)
        self.assertFalse(any(e.get("relation_id") == rel_id for e in graph3["edges"]))

    def test_hide_parsed_edge_and_auto_unhide_on_manual_readd(self):
        graph = build_character_graph(1)
        target_edge = next(
            e
            for e in graph["edges"]
            if e["source"] == "林越" and e["target"] == "赵虎" and not e["is_manual"]
        )
        edge_key = target_edge["edge_key"]
        self.assertTrue(edge_key)

        res = hide_parsed_edge(1, edge_key)
        self.assertTrue(res["ok"])
        self.assertGreaterEqual(res["hidden_count"], 1)

        graph_after_hide = build_character_graph(1)
        self.assertFalse(
            any(
                e["source"] == "林越" and e["target"] == "赵虎" and not e["is_manual"]
                for e in graph_after_hide["edges"]
            )
        )

        # Manually re-adding with same label un-hides and surfaces as manual edge
        upsert_character_edge_by_name(
            project_id=1,
            source_name="林越",
            target_name="赵虎",
            relation_type=target_edge["label"],
            description="手动恢复",
            effective_chapter=1,
        )
        graph_after_readd = build_character_graph(1)
        self.assertTrue(
            any(
                e["source"] == "林越" and e["target"] == "赵虎" and e["is_manual"]
                for e in graph_after_readd["edges"]
            )
        )


if __name__ == "__main__":
    unittest.main()
