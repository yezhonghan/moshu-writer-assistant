# -*- coding: utf-8 -*-
import json
import os
import sys
import unittest

BACKEND_DIR = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
REPO_ROOT = os.path.abspath(os.path.join(BACKEND_DIR, ".."))
if BACKEND_DIR not in sys.path:
    sys.path.insert(0, BACKEND_DIR)

from app.services import moshu_service as ms


class TestDeAiV42Rules(unittest.TestCase):
    def test_engine_rules_byte_parity_and_no_course_examples(self):
        p_shared = os.path.join(REPO_ROOT, "shared", "engine_rules.json")
        p_mobile = os.path.join(REPO_ROOT, "mobile_app", "assets", "engine_rules.json")
        with open(p_shared, "rb") as f1, open(p_mobile, "rb") as f2:
            b1, b2 = f1.read(), f2.read()
        self.assertEqual(b1, b2)
        text = b1.decode("utf-8")
        data = json.loads(text)
        self.assertEqual(data["version"], "4.2")
        pos_text = json.dumps(data["positive_craft_examples"], ensure_ascii=False) + json.dumps(data["track_craft_examples"], ensure_ascii=False) + json.dumps(data["de_ai"]["prose_naturalness_rules"], ensure_ascii=False)
        self.assertNotIn("搓着手", pos_text)
        for forbidden in ("陆掌柜", "秦婉", "荒镇茶馆", "筑基丹炉"):
            self.assertNotIn(forbidden, text)

    def test_cross_paragraph_metaphor_cluster_detector(self):
        sample = (
            "屋子漏风，像个破风箱往里灌冷气。\n\n"
            "他喉咙干涩得像吞了把沙子。\n\n"
            "桌上的米汤稀得能照见人影。\n\n"
            "他坐起来喝了一口。"
        )
        rep = ms.run_de_ai_check(sample)
        self.assertGreaterEqual(len(rep["metaphor_cluster_hits"]), 1)
        self.assertTrue(any("跨段连续比喻" in w for w in rep["structural_warnings"]))

    def test_plain_prose_no_metaphor_false_positive(self):
        sample = (
            "他早上醒来，觉得一般人都会觉得冷。\n\n"
            "桌上的水缸旁边放着一根木棍，墙上挂着一幅画像。\n\n"
            "他端起碗喝了半碗温水，穿上棉袄推门出去。"
        )
        rep = ms.run_de_ai_check(sample)
        self.assertEqual(len(rep["metaphor_cluster_hits"]), 0)
        self.assertEqual(rep["figurative_count"], 0)

    def test_leaked_blacklist_regexes(self):
        sample = (
            "他指节因为用力微微泛白，敲着桌面没说话。\n\n"
            "她眼神微动，扯出一个冷淡的弧度，吐出一口浊气。\n\n"
            "对方带着一丝不满微微一笑，点了点头，语气中带着嘲弄，发出淡淡的冷哼。\n\n"
            "大家继续加油，他未松半寸。"
        )
        rep = ms.run_de_ai_check(sample)
        matched = {h["match"] for h in rep["blacklist_hits"]}
        self.assertGreaterEqual(len(matched), 6)
        self.assertGreaterEqual(len(rep["micro_cun_hits"]), 1)

    def test_near_duplicate_sentences_across_paragraphs(self):
        sample = (
            "清晨的冷风顺着破损的窗缝猛烈地灌进窄小潮湿的屋子里面。\n\n"
            "他穿好棉袄坐到桌前拿起半碗冷粥。\n\n"
            "清晨的冷风顺着破损的窗缝猛烈地灌进这间窄小潮湿的屋子里。"
        )
        rep = ms.run_de_ai_check(sample)
        self.assertGreaterEqual(len(rep["near_dup_sentences"]), 1)
        self.assertTrue(any("跨段近似重复" in w for w in rep["structural_warnings"]))

    def test_broken_chapter_end_and_punct_cluster(self):
        sample = (
            "他转身走向院门，听到外面一阵急促脚步声，，没有停下。\n\n"
            "院墙外火光一闪，他握紧手里的柴刀却发现门闩已经断了"
        )
        rep = ms.run_de_ai_check(sample)
        self.assertTrue(rep["broken_chapter_end"])
        self.assertTrue(any("标点连堆" in w for w in rep["structural_warnings"]))
        self.assertTrue(any("截断未收束" in w for w in rep["structural_warnings"]))

    def test_is_is_and_ellipsis_clutter(self):
        sample = (
            "他要的是银子是地盘，他争的是命是脸面。\n\n"
            "屋里很安静……外面也没动静……他站起身……又慢慢坐回去……"
        )
        rep = ms.run_de_ai_check(sample)
        self.assertTrue(any("是…是" in w for w in rep["structural_warnings"]))
        self.assertTrue(any("省略号使用偏密" in w for w in rep["structural_warnings"]))


    def test_choppy_line_waterfall_detector(self):
        paras = [f"陈默走过第{i}块青石板台阶。" for i in range(1, 15)]
        rep = ms.run_de_ai_check("\n\n".join(paras))
        self.assertTrue(any("碎行瀑布流" in w for w in rep["structural_warnings"]))
        self.assertGreater(rep["style_metrics"]["choppy_narr_ratio"], 0.72)


if __name__ == "__main__":
    unittest.main()
