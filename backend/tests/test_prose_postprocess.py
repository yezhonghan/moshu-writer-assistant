import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from app.services.moshu_service import run_de_ai_check
from app.services.prose_postprocess import (
    balance_paragraphs_lossless,
    build_surgical_repair_targets,
    dedupe_near_duplicate_paragraphs,
    detect_world_bible_violations,
    extract_world_bible_taboos,
    run_surgical_repair_loop,
    validate_chapter_title,
)


from tests._test_helpers import IsolatedDbTestCase

class TestProsePostprocess(IsolatedDbTestCase):
    def test_balance_paragraphs_lossless_preserves_chars_and_quotes(self):
        orig = (
            "陈默拎着缺口柴刀走进后院，夜风贴着篱笆缝吹得呜呜作响。“今天这担柴要是劈不完，明天米缸就彻底见底了。他盯着脚边枯木。”"
            "院墙外隐约传来巡夜更夫的梆子声，远处山脊黑沉沉一片，他吸了口气重新扬起柴刀。"
            "第一刀落下时木屑溅在袖口上，虎口被震得微微发麻，他没停手，紧接着又劈下第二刀。"
        )
        out = balance_paragraphs_lossless(orig, max_chars=80, target_min=43, target_max=55)
        self.assertEqual(out.replace("\n", ""), orig.replace("\n", ""))
        # Quote must stay completely intact inside one line (never split across lines)
        quote = "“今天这担柴要是劈不完，明天米缸就彻底见底了。他盯着脚边枯木。”"
        self.assertTrue(any(quote in ln for ln in out.splitlines()))
        self.assertGreater(len(out.splitlines()), 1)
        for ln in out.splitlines():
            self.assertLessEqual(len(ln), 80)

    def test_balance_paragraphs_gentle_merge_skips_dialogue_and_scene_breaks(self):
        orig = (
            "夜雨敲打窗纸。\n"
            "他吹熄了油灯。\n"
            "\n"
            "屋门被推开了。\n"
            "“谁在外面？”\n"
            "院里没人应声。"
        )
        out = balance_paragraphs_lossless(orig, max_chars=80, target_min=43, target_max=55)
        lines = out.splitlines()
        # First two pure-narrative lines merged into one
        self.assertEqual(lines[0], "夜雨敲打窗纸。他吹熄了油灯。")
        # Blank-line scene break preserved
        self.assertEqual(lines[1], "")
        # Dialogue line stays standalone
        self.assertEqual(lines[3], "“谁在外面？”")
        self.assertEqual(out.replace("\n", ""), orig.replace("\n", ""))

    def test_dedupe_near_duplicate_paragraphs(self):
        text = (
            "陈默把柴刀放在石墩上，伸手抹去额头渗出的冷汗。\n\n"
            "林风走过来递给他一碗温水。\n\n"
            "陈默把柴刀放在石墩上，伸手擦去额头渗出的冷汗。"
        )
        cleaned, removed = dedupe_near_duplicate_paragraphs(text)
        self.assertEqual(len(removed), 1)
        self.assertIn("林风走过来", cleaned)
        self.assertEqual(cleaned.count("柴刀放在石墩上"), 1)

    def test_world_bible_taboos_dynamic(self):
        wb_forbid = "本世界强调苦修，金手指为残卷墨迹，不弹窗、无提示音、无数据面板。"
        taboos = extract_world_bible_taboos(wb_forbid)
        cats = {t["category"] for t in taboos}
        self.assertIn("panel", cats)
        self.assertIn("popup", cats)
        self.assertIn("sound_prompt", cats)

        bad_text = "识海微亮，【熟练度面板】骤然浮现。\n叮！恭喜你领悟基础刀法。\n"
        hits = detect_world_bible_violations(bad_text, wb_forbid)
        self.assertGreaterEqual(len(hits), 2)

        rep = run_de_ai_check(bad_text, world_bible=wb_forbid)
        self.assertGreaterEqual(len(rep["world_bible_violations"]), 2)
        self.assertTrue(any("世界观负面约束冲突" in w for w in rep["structural_warnings"]))

        # When world_bible allows panels (or omitted), zero violations.
        wb_allow = "这是一个传统修仙世界，主角拥有宗门功法传承。"
        self.assertEqual(detect_world_bible_violations(bad_text, wb_allow), [])
        rep_default = run_de_ai_check(bad_text)
        self.assertEqual(rep_default["world_bible_violations"], [])

    def test_surgical_repair_targets_and_monotonic_loop(self):
        wb = "残卷无数据面板，无提示音。"
        bad_text = (
            "夜色沉沉，院里只剩风声。\n"
            "陈默握紧木剑，识海里【熟练度面板】突然亮起。\n"
            "他转身回屋，把灯芯拨亮了些。"
        )
        rep = run_de_ai_check(bad_text, world_bible=wb)
        targets = build_surgical_repair_targets(rep, text=bad_text, world_bible=wb)
        self.assertTrue(any(t["kind"] == "world_bible_taboo" and t["line"] == 2 for t in targets))

        def mock_repair_accept(target, orig_line):
            if target["kind"] == "world_bible_taboo":
                return "陈默握紧木剑，心里暗记下今日挥剑的次数。"
            return None

        res = run_surgical_repair_loop(bad_text, mock_repair_accept, max_rounds=6, world_bible=wb)
        self.assertEqual(res["applied_count"], 1)
        self.assertLess(res["final_issues"], res["initial_issues"])
        self.assertGreater(res["final_score"], res["initial_score"])
        self.assertNotIn("熟练度面板", res["text"])

        # Reject worse replacement (monotonic guarantee)
        def mock_repair_worse(target, orig_line):
            return "叮！系统提示：【熟练度面板】疯狂闪烁，他不由自主地心头一凛。"

        res_rej = run_surgical_repair_loop(bad_text, mock_repair_worse, max_rounds=4, world_bible=wb)
        self.assertEqual(res_rej["applied_count"], 0)
        self.assertEqual(res_rej["text"], bad_text)

    def test_validate_chapter_title(self):
        recent = [f"标题{i}号" for i in range(15)] + [
            "夜探黑矿",
            "柴刀饮血",
            "寒风砺刃",
            "残碑现踪",
            "青铜古殿",
        ]
        # Valid fresh short title
        ok, reasons = validate_chapter_title("石室伏兵", recent)
        self.assertTrue(ok, reasons)
        # Reject too long (no hard slicing)
        ok, reasons = validate_chapter_title("石室伏兵暗潮涌", recent)
        self.assertFalse(ok)
        # Reject bracketed / prefix
        self.assertFalse(validate_chapter_title("第1章 石室", recent)[0])
        self.assertFalse(validate_chapter_title("【石室伏兵】", recent)[0])
        # Reject 2-char suffix clash across last 20 titles
        self.assertFalse(validate_chapter_title("雨夜古殿", recent)[0])
        # Reject 2-char bigram clash across last 5 titles
        self.assertFalse(validate_chapter_title("古殿惊变", recent)[0])
        # Reject exact duplicate
        self.assertFalse(validate_chapter_title("柴刀饮血", recent)[0])


    def test_de_ai_check_endpoint_forwards_world_bible(self):
        from fastapi import FastAPI
        from fastapi.testclient import TestClient
        from app.routers.writer import router as writer_router

        app = FastAPI()
        app.include_router(writer_router)
        client = TestClient(app)
        resp = client.post(
            "/api/writer/de-ai-check",
            json={
                "text": "他打开【熟练度面板】看了一眼。",
                "world_bible": "无数据面板",
            },
        )
        self.assertEqual(resp.status_code, 200)
        data = resp.json()
        self.assertIn("world_bible_violations", data)
        self.assertTrue(len(data["world_bible_violations"]) > 0)
        self.assertLess(data["score"], 100)

    def test_ding_sfx_downgraded_to_warning_without_penalty(self):
        from app.services.prose_postprocess import detect_world_bible_violations
        from app.services.moshu_service import run_de_ai_check

        wb = "无提示音，无数据面板"
        sfx_text = "铁锤落下，叮！火星四溅，照亮了半间铁匠铺。"
        hits = detect_world_bible_violations(sfx_text, wb)
        self.assertTrue(len(hits) >= 1)
        self.assertTrue(all(h.get("severity") == "warning" for h in hits))
        rep = run_de_ai_check(sfx_text, world_bible=wb)
        self.assertEqual(rep["score"], 100)

        panel_text = "他打开【熟练度面板】看了一眼。"
        hard_hits = detect_world_bible_violations(panel_text, wb)
        self.assertTrue(any(h.get("severity") == "violation" for h in hard_hits))
        hard_rep = run_de_ai_check(panel_text, world_bible=wb)
        self.assertLess(hard_rep["score"], 100)

    def test_check_opening_hook_and_anti_summary(self):
        from app.services.prose_postprocess import check_opening_hook

        prose = (
            "柴门被踹开，张老三冷笑一声：“把欠条和刀交出来！”\n"
            "陈凡按住桌角，没有退后半步。\n"
            "“你确定要在这儿动手？”他抬头盯着对方。\n"
            "既然这条路走得通，一切才刚刚开始。"
        )
        res = check_opening_hook(prose, ch_num=1)
        self.assertIsNotNone(res["chars_to_first_dialogue"])
        self.assertIsNotNone(res["chars_to_first_conflict"])
        self.assertGreater(res["dialogue_ratio"], 0.20)
        self.assertTrue(len(res["anti_summary_warnings"]) >= 1)
        # Ch4+ skips Ch1-3 anti-summary warning
        res_ch4 = check_opening_hook(prose, ch_num=4)
        self.assertEqual(res_ch4["anti_summary_warnings"], [])

    def test_chapters_meta_and_pacing_radar_cache_and_trends_batch(self):
        from fastapi import FastAPI
        from fastapi.testclient import TestClient
        from app.routers.projects import router as projects_router
        from app.routers.trends import router as trends_router

        app = FastAPI()
        app.include_router(projects_router)
        app.include_router(trends_router)
        client = TestClient(app)

        from app.database import db_session
        with db_session() as conn:
            cur = conn.execute("INSERT INTO projects (title, genre, created_at, updated_at) VALUES (?, ?, datetime('now'), datetime('now'))", ("测试项目", "仙侠"))
            pid = int(cur.lastrowid)
            conn.execute("INSERT INTO chapters (project_id, chapter_num, title, outline, content, summary, word_count, updated_at) VALUES (?, 1, ?, ?, ?, ?, 10, datetime('now'))", (pid, "第1章", "细纲", "正文", "摘要"))
        meta_resp = client.get(f"/api/projects/{pid}/chapters/meta")
        self.assertEqual(meta_resp.status_code, 200)
        if meta_resp.status_code == 200:
            rows = meta_resp.json()
            self.assertIsInstance(rows, list)
            if rows:
                sample = rows[0]
                for forbidden in ("content", "outline", "summary"):
                    self.assertNotIn(forbidden, sample)
                for required in ("id", "chapter_num", "title", "has_content", "content_len"):
                    self.assertIn(required, sample)

        pr1 = client.get(f"/api/projects/{pid}/pacing-radar")
        pr2 = client.get(f"/api/projects/{pid}/pacing-radar")
        self.assertEqual(pr1.status_code, pr2.status_code)
        if pr1.status_code == 200:
            self.assertEqual(pr1.json(), pr2.json())

        tr = client.get("/api/trends/lists")
        self.assertEqual(tr.status_code, 200)
        trows = tr.json()
        self.assertIsInstance(trows, list)
        if trows:
            self.assertIn("items", trows[0])
            self.assertIn("search_meta", trows[0])



class TestUnexpectedEnglishDetection(unittest.TestCase):
    def test_detects_leaked_words_and_ignores_allowlist(self):
        from app.services.prose_postprocess import detect_unexpected_english
        sample = "沈知行冷笑一声，这是 bluffing（虚张声势）。\n他准备 bypass 豪族封锁，但 CEO 和 VIP 仍按兵不动。\n"
        hits = detect_unexpected_english(sample)
        words = [h["word"] for h in hits]
        self.assertEqual(words, ["bluffing", "bypass"])
        self.assertEqual(hits[0]["line"], 1)
        self.assertEqual(hits[0]["count"], 1)
        self.assertEqual(hits[1]["line"], 2)

    def test_pure_chinese_and_grouping(self):
        from app.services.prose_postprocess import detect_unexpected_english
        self.assertEqual(detect_unexpected_english("青石板上积水未干，夜风带着腥气。"), [])
        hits = detect_unexpected_english("标题（World Bible）\n另一处 world 出现\n")
        self.assertEqual(len(hits), 2)
        self.assertEqual(hits[0]["word"], "World")
        self.assertEqual(hits[0]["count"], 2)


if __name__ == "__main__":
    unittest.main()
