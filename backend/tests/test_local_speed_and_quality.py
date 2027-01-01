# -*- coding: utf-8 -*-
import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import AsyncMock, patch

BACKEND_DIR = Path(__file__).resolve().parents[1]
REPO_ROOT = BACKEND_DIR.parent
if str(BACKEND_DIR) not in sys.path:
    sys.path.insert(0, str(BACKEND_DIR))

_TMP_DIR = Path(tempfile.mkdtemp(prefix="moshu_local_test_"))
os.environ.setdefault("MOSHU_DATA_DIR", str(_TMP_DIR))

from fastapi.testclient import TestClient  # noqa: E402
from app.main import app  # noqa: E402
from app.services import llm_service, moshu_service  # noqa: E402


from tests._test_helpers import IsolatedDbTestCase

class TestLocalSpeedAndQuality(IsolatedDbTestCase):
    def test_is_local_llm_url_and_empty_key_bypass(self):
        self.assertTrue(llm_service.is_local_llm_url("http://127.0.0.1:8080/v1"))
        self.assertTrue(llm_service.is_local_llm_url("http://127.0.0.1:11434/v1"))
        self.assertTrue(llm_service.is_local_llm_url("http://localhost:1234/v1"))
        self.assertTrue(llm_service.is_local_llm_url("http://192.168.1.50:8080/v1"))
        self.assertFalse(llm_service.is_local_llm_url("https://api.deepseek.com/v1"))
        self.assertFalse(llm_service.is_local_llm_url(""))

        key, url, model = llm_service._resolve_tier_endpoint(
            {
                "llm_base_url": "http://127.0.0.1:8080/v1",
                "llm_api_key": "",
                "llm_model": "qwen3.5-35b-a3b",
            },
            tier="writer",
        )
        self.assertEqual(key, "ollama")
        self.assertEqual(url, "http://127.0.0.1:8080/v1")
        self.assertEqual(model, "qwen3.5-35b-a3b")

    def test_local_sampling_guard_and_extra_body_downgrade(self):
        prose_prof = llm_service._LOCAL_QWEN_PROFILES["prose"]
        self.assertAlmostEqual(prose_prof["temperature"], 0.90)
        self.assertAlmostEqual(prose_prof["top_p"], 0.95)
        self.assertAlmostEqual(prose_prof["presence_penalty"], 0.40)

        msgs = [{"role": "system", "content": "系统"}, {"role": "user", "content": "测试" * 80}]
        kwargs = llm_service.apply_local_sampling_and_ctx_guard(
            {"temperature": 0.3, "frequency_penalty": 0.4, "max_tokens": 9000},
            msgs,
            scene="writer.director_beat_expand",
            settings={"local_llm_ctx_limit": "4096"},
        )
        self.assertGreaterEqual(kwargs["temperature"], 0.70)
        self.assertAlmostEqual(kwargs["presence_penalty"], 0.40)
        self.assertNotIn("frequency_penalty", kwargs)
        self.assertEqual(kwargs["extra_body"]["repeat_last_n"], 256)
        self.assertLessEqual(kwargs["max_tokens"], 4096)

        explicit_pp = llm_service.apply_local_sampling_and_ctx_guard(
            {"temperature": 0.85, "presence_penalty": 0.55},
            msgs,
            scene="writer.director_beat_expand",
            settings={"local_llm_ctx_limit": "4096"},
        )
        self.assertAlmostEqual(explicit_pp["presence_penalty"], 0.55)

        downgraded = llm_service._downgrade_extra_body_on_error(
            kwargs, "unknown parameter: repeat_last_n"
        )
        self.assertTrue(downgraded)
        self.assertNotIn("extra_body", kwargs)

    def test_discover_local_models_fallback_openai_v1(self):
        class _MockResp:
            def __init__(self, status_code: int, payload: dict):
                self.status_code = status_code
                self._payload = payload

            def json(self) -> dict:
                return self._payload

        async def _fake_get(url: str, *args, **kwargs):
            if url.endswith("/api/tags"):
                return _MockResp(404, {})
            if url.endswith("/v1/models"):
                return _MockResp(200, {"data": [{"id": "qwen3.5-35b-a3b"}]})
            return _MockResp(404, {})

        with patch("httpx.AsyncClient.get", side_effect=_fake_get):
            client = TestClient(app)
            r = client.get("/api/settings/local-models", params={"base_url": "http://127.0.0.1:8080/v1"})
            self.assertEqual(r.status_code, 200)
            data = r.json()
            self.assertEqual(data["models"][0]["name"], "qwen3.5-35b-a3b")

    def test_normalize_dialogue_quotes_and_dedupe_beat_repetition(self):
        raw = (
            "‘小子，管事的钱呢？’\n"
            "他冷声道：'最后期限已到。'\n"
            '他头也不抬："半成。我要黑矿名单，还有换岗图。"\n'
            "所谓‘废丹’只是一种叫法。\n"
            "“师父说过‘贪多嚼不烂’，你自己掂量。”\n"
            "林砚把药罐轻轻放在桌上，没有接话。林砚把药罐轻轻放在桌上，没有接话。\n"
            "他暗暗发誓，一定要继续加油吧。"
        )
        cleaned = moshu_service.dedupe_beat_repetition(raw, prev_text="")
        self.assertIn("“小子，管事的钱呢？”", cleaned)
        self.assertIn("他冷声道：“最后期限已到。”", cleaned)
        self.assertIn("他头也不抬：“半成。我要黑矿名单，还有换岗图。”", cleaned)
        self.assertEqual(cleaned.count('"'), 0)
        self.assertIn("所谓‘废丹’只是一种叫法。", cleaned)
        self.assertIn("“师父说过‘贪多嚼不烂’，你自己掂量。”", cleaned)
        self.assertEqual(cleaned.count("林砚把药罐轻轻放在桌上，没有接话。"), 1)
        self.assertNotIn("继续加油吧", cleaned)

        prev = "独眼龙拎起柴刀劈向柜台，木屑飞溅了一地，药罐当场裂开两半。"
        beat_with_dup = prev + "\n\n林砚抓起一捧石灰粉扬进风里。"
        deduped = moshu_service.dedupe_beat_repetition(beat_with_dup, prev_text=prev)
        self.assertNotIn("木屑飞溅了一地", deduped)
        self.assertIn("林砚抓起一捧石灰粉扬进风里。", deduped)

    def test_de_ai_check_variant_and_dup_block_and_genre_lock(self):
        sample = (
            "空气仿佛在这一瞬凝固，杂役房里落针可闻。\n\n"
            "他攥紧手里的半枚碎丹，缓步退回灶膛后头的阴影里藏好。\n\n"
            "他攥紧手里的半枚碎丹，缓步退回灶膛后头的阴影里藏好。"
        )
        rep = moshu_service.run_de_ai_check(sample)
        self.assertTrue(any("凝固" in str(h.get("match")) for h in rep["blacklist_hits"]))
        self.assertTrue(any("严重复读" in w for w in rep["structural_warnings"]))
        self.assertLess(rep["score"], 95)

        xianxia_lock = moshu_service._genre_world_consistency_rule("玄幻")
        self.assertIn("变声器", xianxia_lock)
        self.assertEqual(moshu_service._genre_world_consistency_rule("科幻"), "")

    def test_balance_paragraphs_merge_choppy_runs_lossless(self):
        from app.services.prose_postprocess import balance_paragraphs_lossless

        choppy = (
            "眼前发黑，视野泛起灰点。\n\n"
            "经脉灵力枯竭，刺痛难忍。\n\n"
            "这是丹毒入骨的前兆。\n\n"
            "再不清淤，半日便要烂肠而亡。\n\n"
            "“只能赌这一把。”\n\n"
            "林砚咬牙蹲身。"
        )
        merged = balance_paragraphs_lossless(choppy, max_chars=96, target_min=36, target_max=56, merge_choppy_runs=True)
        self.assertEqual(merged.replace("\n", ""), choppy.replace("\n", ""))
        self.assertIn("“只能赌这一把。”", merged.splitlines())
        non_empty = [ln for ln in merged.splitlines() if ln.strip()]
        # 4 choppy lines merged cleanly, leaving dialogue + single line after it intact
        self.assertLess(len(non_empty), 6)
        rep = moshu_service.run_de_ai_check(merged)
        self.assertFalse(any("碎行瀑布流" in w for w in rep["structural_warnings"]))

    def test_sanitize_patch_revision_and_repeated_quote_or_adjacent_line(self):
        self.assertEqual(moshu_service.sanitize_patch_revision("（删除此句说明性文字，保留动作与氛围）"), (True, ""))
        self.assertEqual(moshu_service.sanitize_patch_revision("【建议此处增加细节描写】"), (False, ""))
        self.assertEqual(moshu_service.sanitize_patch_revision("那是绝地。”},{”"), (False, ""))
        self.assertEqual(moshu_service.sanitize_patch_revision("林砚攥紧药囊退入阴影。"), (True, "林砚攥紧药囊退入阴影。"))

        self.assertEqual(
            moshu_service.normalize_dialogue_quotes("他语气转冷：”既然这么缺钱，就去废渣池吧。”"),
            "他语气转冷：“既然这么缺钱，就去废渣池吧。”",
        )

        prev = (
            "他向前迈了一步，逼近林砚。\n\n"
            "林砚垂下眼帘，掩住眸底那一闪而过的寒芒。\n"
            "“滚去领刑，还是自己走？”\n\n"
            "赵铁山满意地哼了一声，转身欲走。"
        )
        beat = (
            "林砚垂下眼帘，掩住眸底那一闪而过的寒芒。赵铁山满意地哼了一声，转身欲走。\n\n"
            "“滚去领刑，还是自己走？”\n\n"
            "（删除此句说明性文字，保留动作与氛围）\n\n"
            "*灵纹断裂·三处*\n\n"
            "他推开后门，身影融入夜色，融入夜色。\n\n"
            "毒性比寻常废渣池烈上数倍，常人靠近半步便会经脉寸断，强行进入无异于自杀。\n\n"
            "常人靠近半步便会经脉寸断，强行进入无异于自杀。\n\n"
            "“那是死地。”},{”\n\n"
            "林砚咬牙应下。画面定格停笔。”"
        )
        cleaned = moshu_service.dedupe_beat_repetition(beat, prev_text=prev)
        self.assertNotIn("（删除此句说明性文字", cleaned)
        self.assertNotIn("掩住眸底", cleaned)
        self.assertNotIn("转身欲走", cleaned)
        self.assertNotIn("融入夜色，融入夜色", cleaned)
        self.assertNotIn("},{", cleaned)
        self.assertEqual(cleaned.count("常人靠近半步便会经脉寸断"), 1)
        self.assertNotIn("画面定格停笔", cleaned)
        self.assertEqual(cleaned.count("滚去领刑，还是自己走"), 0)
        self.assertIn("【灵纹断裂·三处】", cleaned)
        self.assertIn("林砚咬牙应下。", cleaned)

    def test_surgical_patch_preserves_terminal_punctuation(self):
        from app.services.agent_pipeline import apply_non_overlapping_surgical_patches

        src = "他撞开屋门。\n\n黑雨砸在脸上。"
        patched, details = apply_non_overlapping_surgical_patches(
            src,
            [{"issue_type": "craft", "original_excerpt": "黑雨砸在脸上。", "revised_excerpt": "冰冷的暴雨劈头浇下"}],
        )
        self.assertEqual(len(details), 1)
        self.assertTrue(patched.endswith("冰冷的暴雨劈头浇下。"))

    def test_batch_outlines_backfills_missing_or_empty_chapters(self):
        client = TestClient(app)
        rp = client.post("/api/projects", json={"title": "补章测试书", "genre": "玄幻", "logline": "废丹破局"})
        self.assertEqual(rp.status_code, 200)
        pid = rp.json()["id"]

        fake_batch = {
            "arc_theme": "废丹破局",
            "chapters": [
                {"chapter_num": 1, "title": "残渣生机", "pacing_role": "立危铺垫", "tension_score": 7, "outline": "第一章完整细纲"},
                {"chapter_num": 3, "title": "空壳", "outline": ""},
            ],
        }
        fill_iter = iter([
            "**第 2 章：《暗巷试探》**\n- 章节类型：冲突交锋\n- ——场次 1：掌柜压价试探。",
            "**第 3 章：《黑市成交》**\n- 章节类型：收获变现\n- ——场次 1：卖出丹粉换灵石。",
        ])

        async def _fake_fill(*args, **kwargs):
            return next(fill_iter)

        with patch("app.services.llm_service.chat_completion_json", new=AsyncMock(return_value=fake_batch)), \
             patch("app.services.llm_service.chat_completion", side_effect=_fake_fill):
            rb = client.post(
                f"/api/projects/{pid}/chapters/batch-outlines",
                json={"start_chapter": 1, "count": 3, "auto_create_chapters": True, "overwrite_existing": True},
            )
            self.assertEqual(rb.status_code, 200, rb.text)
            data = rb.json()
            self.assertEqual(data["created_chapters"], [1, 2, 3])
            titles = [c["title"] for c in data["chapters"]]
            self.assertEqual(titles, ["残渣生机", "暗巷试探", "黑市成交"])
            self.assertTrue(all(c["outline"] for c in data["chapters"]))

    def test_audit_repair_dedupes_and_guards_de_ai_score(self):
        from app.services import moshu_service

        msgs = moshu_service.build_audit_repair_messages(
            "王扒皮拍桌冷笑。",
            [{"severity": "high", "category": "物态伤势", "issue": "细节缺失", "evidence": "拍桌冷笑", "suggestion": "补充动作"}],
            genre="玄幻",
        )
        self.assertIn("全角双引号", msgs[0]["content"])
        self.assertIn("瞳孔骤缩", msgs[0]["content"])

        client = TestClient(app)
        rp = client.post("/api/projects", json={"title": "修补去重测试", "genre": "玄幻", "logline": "废丹逆袭"})
        self.assertEqual(rp.status_code, 200)
        pid = rp.json()["id"]

        orig_body = (
            "丹铺后堂弥漫着陈年药渣酸臭，炉底余烬还冒着青烟，门外风铃一响，管事大步走进屋里，抬手就把旧账本拍在木案上。\n\n"
            "王扒皮嗤笑一声：“这筐废丹你要是提纯不出三成灵液，明早便卷铺盖滚去黑矿挖煤。”\n\n"
            "林砚垂眼看向案几缺角，指腹贴着木匣边缘划过，只觉匣底那道暗纹隐隐发烫，顺手按住了盒扣。"
        )
        rc = client.post(
            f"/api/projects/{pid}/chapters",
            json={"chapter_num": 1, "title": "试探", "content": orig_body},
        )
        self.assertEqual(rc.status_code, 200)
        cid = rc.json()["id"]

        fake_repair_json = {
            "patches": [
                {
                    "issue_type": "logic",
                    "category": "物态伤势",
                    "original_excerpt": "林砚垂眼看向案几缺角，指腹贴着木匣边缘划过，只觉匣底那道暗纹隐隐发烫，顺手按住了盒扣。",
                    "revised_excerpt": (
                        "王扒皮嗤笑一声：“这筐废丹你要是提纯不出三成灵液，明早便卷铺盖滚去黑矿挖煤。”\n\n"
                        "林砚吐出一口浊气，指腹按开盒扣取出一撮黑灰药渣，桌上立即浮现淡绿灵核，他冷声道：\"先记账，明早见。\""
                    ),
                    "reason": "补充接触拆解",
                }
            ]
        }
        fake_deai_json = {
            "patches": [
                {
                    "original": "林砚吐出一口浊气，指腹按开盒扣取出一撮黑灰药渣",
                    "revised": "林砚拇指顶开盒扣，捻出一撮黑灰药渣",
                }
            ]
        }

        async def _fake_json(messages, *args, **kwargs):
            scene = kwargs.get("scene", "")
            if scene == "project.audit_repair":
                return fake_repair_json
            if scene == "writer.beat_de_ai_patch":
                return fake_deai_json
            return {"patches": []}

        with patch("app.services.llm_service.chat_completion_json", side_effect=_fake_json), \
             patch("app.routers.writer.chat_completion_json", side_effect=_fake_json):
            rr = client.post(
                f"/api/projects/{pid}/chapters/{cid}/repair-audit",
                json={
                    "apply": True,
                    "consistency_issues": [
                        {"severity": "high", "category": "物态伤势", "issue": "需要接触拆解", "evidence": "按住了盒扣", "suggestion": "现场拆解"}
                    ],
                },
            )
            self.assertEqual(rr.status_code, 200, rr.text)
            patched = rr.json()["patched_content"]
            # Repeated quote from王扒皮 stripped deterministically
            self.assertEqual(patched.count("这筐废丹你要是提纯不出三成灵液"), 1)
            # ASCII quotes normalized to full-width
            self.assertNotIn('"', patched)
            self.assertIn("“先记账，明早见。”", patched)
            # Post-repair blacklist cliché cleaned automatically by de-AI gate
            self.assertNotIn("吐出一口浊气", patched)
            self.assertIn("林砚拇指顶开盒扣", patched)


if __name__ == "__main__":
    unittest.main()
