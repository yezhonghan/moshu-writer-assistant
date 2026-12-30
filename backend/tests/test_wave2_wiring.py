import unittest
from _test_helpers import IsolatedDbTestCase
from app.models import DeAiCheckRequest
from app.routers.writer import (
    apply_deterministic_surgical_repair,
    check_de_ai,
    dedupe_near_duplicate_paragraphs,
    validate_chapter_title,
)


class TestWave2Wiring(IsolatedDbTestCase):
    def test_de_ai_check_includes_additive_diagnostics(self):
        text = "林渊推开门，冷声道：“这笔账该算清了。”\n\n王二皱眉道：“凭什么？”"
        req = DeAiCheckRequest(
            text=text,
            ch_num=1,
            title="清算旧账",
            recent_titles=["雨夜伏击", "初入黑市"],
            canon_names=["林渊"],
        )
        rep = check_de_ai(req)
        self.assertIn("score", rep)
        self.assertIn("opening_hook", rep)
        self.assertIn("repair_targets", rep)
        self.assertIn("title_validation", rep)
        self.assertTrue(rep["title_validation"]["ok"])
        self.assertIn("name_drift_hits", rep)
        self.assertEqual(rep["name_drift_hits"], [])

    def test_de_ai_check_detects_name_drift_and_bad_title(self):
        text = "陈渊站在廊下，陈默冷笑着走近。"
        req = DeAiCheckRequest(
            text=text,
            ch_num=1,
            title="第1章 标题过长超出范围",
            recent_titles=["雨夜伏击"],
            canon_names=["陈渊"],
        )
        rep = check_de_ai(req)
        self.assertFalse(rep["title_validation"]["ok"])
        self.assertGreaterEqual(len(rep["title_validation"]["reasons"]), 1)

    def test_dedupe_near_duplicate_paragraphs_lossless(self):
        src = "林渊走到门前停下脚步，抬头看了一眼门楣上的旧牌匾。\n\n林渊走到门前停下脚步，抬头看了一眼门楣上的旧牌匾。\n\n屋里没有点灯。"
        out, removed = dedupe_near_duplicate_paragraphs(src)
        self.assertEqual(len(removed), 1)
        self.assertEqual(out.count("旧牌匾"), 1)
        self.assertIn("屋里没有点灯", out)

    def test_validate_chapter_title_rejects_suffix_clash(self):
        ok, reasons = validate_chapter_title("黑市暗流", recent_titles=["城南暗流"])
        self.assertFalse(ok)
        self.assertTrue(any("暗流" in r for r in reasons))

    def test_deterministic_surgical_repair_monotonic(self):
        src = "他抬头看去，，门外站着一个人。。"
        res = apply_deterministic_surgical_repair(src)
        self.assertIn("text", res)
        self.assertGreaterEqual(res["final_score"], res["initial_score"])


if __name__ == "__main__":
    unittest.main()
