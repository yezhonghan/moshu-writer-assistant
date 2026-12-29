import asyncio
import hashlib
import json
from pathlib import Path
from unittest import mock

from _test_helpers import IsolatedDbTestCase
from app.database import db_session
from app.routers import projects as projects_router
from app.services import moshu_service

REPO_ROOT = Path(__file__).resolve().parents[2]


class TestRootCauseFixes(IsolatedDbTestCase):
    def test_engine_rules_synced_and_cleaned(self):
        shared_path = REPO_ROOT / "shared" / "engine_rules.json"
        mobile_path = REPO_ROOT / "mobile_app" / "assets" / "engine_rules.json"
        b_shared = shared_path.read_bytes()
        b_mobile = mobile_path.read_bytes()
        self.assertEqual(
            hashlib.sha256(b_shared).hexdigest(),
            hashlib.sha256(b_mobile).hexdigest(),
        )
        text = b_shared.decode("utf-8")
        for forbidden in ("账本", "掌柜", "周管事", "少算三成", "少算了三成", "墨迹已干"):
            self.assertNotIn(forbidden, text)
        data = json.loads(text)
        self.assertTrue(data.get("positive_craft_examples"))
        for pair in moshu_service.POSITIVE_CRAFT_EXAMPLES:
            joined = " ".join(pair)
            for forbidden in ("账本", "掌柜", "周管事", "少算三成", "少算了三成"):
                self.assertNotIn(forbidden, joined)

    def test_beat_sheet_unified_and_no_duplicate_baselines(self):
        m_beat = moshu_service.build_writer_messages(
            mode="beat_sheet",
            platform_style="qidian_classic",
            reference_focus="",
            target_words=2400,
            instruction="",
            draft_text="",
            selected_text="",
            chapter_outline="第1章 测试章纲",
            reference_snippets=[],
            world_bible="", character_matrix="", genre="玄幻",
        )
        self.assertIn("2~3 个核心场景（总计 4~6 拍，按 2,000~3,000 字配比）", m_beat[0]["content"])
        self.assertIn("2~3 个核心场景（总计 4~6 拍，按 2,000~3,000 字配比", m_beat[1]["content"])
        self.assertNotIn("5~7 拍", m_beat[0]["content"])

        m_exp1 = moshu_service.build_writer_messages(
            mode="expand_outline",
            platform_style="qidian_classic",
            reference_focus="",
            target_words=2500,
            instruction="",
            draft_text="",
            selected_text="",
            chapter_outline="第1章 修炼突破",
            reference_snippets=[],
            world_bible="", character_matrix="", genre="玄幻",
        )
        m_exp2 = moshu_service.build_writer_messages(
            mode="continue",
            platform_style="qidian_classic",
            reference_focus="",
            target_words=3200,
            instruction="加快节奏",
            draft_text="前文正文。",
            selected_text="",
            chapter_outline="第1章 修炼突破",
            reference_snippets=[],
            world_bible="", character_matrix="", genre="玄幻",
        )
        self.assertEqual(m_exp1[0]["content"], m_exp2[0]["content"])
        self.assertIn("六项写作底线", m_exp1[0]["content"])
        self.assertNotIn("六项底线", m_exp1[1]["content"])
        self.assertNotIn("墨迹已干", m_exp1[0]["content"])

    def test_optional_toolbox_in_volume_and_chapter_outline_prompts(self):
        proj = {
            "title": "测试仙途",
            "genre": "玄幻",
            "logline": "废灵根踏上仙路",
            "world_bible": "## 核心梗\n灵气复苏。",
            "character_matrix": "## 主角\n林渊。",
            "total_outline": "## 天地双线\n第一卷。",
            "volume_outlines": "## 第一卷\n卷末钩子：秘境开启。",
        }
        v_fresh = moshu_service.build_asset_messages(proj, "volume_outlines", "", append_mode=False)
        v_append = moshu_service.build_asset_messages(proj, "volume_outlines", "", append_mode=True)
        for msgs in (v_fresh, v_append):
            u = msgs[1]["content"]
            self.assertIn("可选", u)
            self.assertIn("普通升级流章节允许正常写修炼突破、秘境探索、强者交锋、关系推进", u)

        ch_msgs = moshu_service.build_chapter_outline_messages(proj, 1, "秘境初探", "")
        self.assertIn("信息差边界（可选", ch_msgs[1]["content"])
        self.assertIn("下幕变现物品/反常破绽线索或伏笔（可选", ch_msgs[1]["content"])

        batch_msgs = moshu_service.build_batch_chapter_outlines_messages(proj, 1, 3, "")
        self.assertIn("可选工具箱", batch_msgs[0]["content"])
        self.assertIn("普通升级流章节允许正常写修炼突破、秘境探索、强者交锋、关系推进", batch_msgs[0]["content"])

    def test_extract_entities_archives_stale_and_filters_outline_state(self):
        now = "2026-12-27T00:00:00"
        with db_session() as conn:
            cur = conn.execute(
                "INSERT INTO projects (title, genre, logline, world_bible, character_matrix, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?)",
                ("隔离测试书", "玄幻", "测试", "## 势力\n青云宗", "## 主角\n陆沉\n## 反派\n萧策", now, now),
            )
            pid = int(cur.lastrowid)
            conn.execute(
                "INSERT INTO entities (project_id, name, aliases, category, status, trigger_keywords, description, last_updated_chapter, effective_chapter, is_locked, is_archived, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
                (pid, "旧版废稿甲", "", "角色", "活跃", "废稿甲", "旧版废弃角色", 0, 0, 0, 0, now),
            )
            conn.execute(
                "INSERT INTO entities (project_id, name, aliases, category, status, trigger_keywords, description, last_updated_chapter, effective_chapter, is_locked, is_archived, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
                (pid, "已锁核心乙", "", "角色", "活跃", "核心乙", "用户手动锁定", 0, 0, 1, 0, now),
            )
            conn.execute(
                "INSERT INTO entities (project_id, name, aliases, category, status, trigger_keywords, description, last_updated_chapter, effective_chapter, is_locked, is_archived, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
                (pid, "新版保留丙", "", "角色", "活跃", "保留丙", "新版仍存在", 0, 0, 0, 0, now),
            )

        fake_llm_payload = json.dumps({
            "entities": [
                {"name": "新版保留丙", "aliases": "", "category": "角色", "status": "活跃", "trigger_keywords": "保留丙", "description": "新版保留"},
                {"name": "新版新增丁", "aliases": "", "category": "势力", "status": "活跃", "trigger_keywords": "新增丁", "description": "青云宗"},
            ],
            "relations": [],
            "ledger_items": [],
        }, ensure_ascii=False)

        with mock.patch.object(projects_router, "chat_completion", new=mock.AsyncMock(return_value=fake_llm_payload)):
            res = asyncio.run(projects_router.extract_entities_from_assets(pid))

        self.assertEqual(res["inserted"], 1)
        self.assertEqual(res["archived"], 1)

        with db_session() as conn:
            rows = {
                r["name"]: dict(r)
                for r in conn.execute("SELECT name, is_locked, is_archived FROM entities WHERE project_id = ?", (pid,)).fetchall()
            }
            outline_state = projects_router._load_outline_entity_state(conn, pid, before_chapter=5)

        self.assertEqual(rows["旧版废稿甲"]["is_archived"], 1)
        self.assertEqual(rows["已锁核心乙"]["is_archived"], 0)
        self.assertEqual(rows["新版保留丙"]["is_archived"], 0)
        self.assertEqual(rows["新版新增丁"]["is_archived"], 0)

        self.assertNotIn("旧版废稿甲", outline_state)
        self.assertIn("已锁核心乙", outline_state)
        self.assertIn("新版保留丙", outline_state)
        self.assertIn("新版新增丁", outline_state)

        default_names = {r["name"] for r in projects_router.list_entities(pid)}
        all_names = {r["name"] for r in projects_router.list_entities(pid, include_archived=True)}
        self.assertNotIn("旧版废稿甲", default_names)
        self.assertIn("旧版废稿甲", all_names)

    def test_no_hardcoded_old_book_anchors(self):
        forbidden_anchors = (
            "秦朗",
            "霍峥",
            "老巴洛",
            "周禄",
            "雷娜",
            "林虎",
            "林越",
            "药债契约",
            "赵敏",
            "黄蓉",
            "血糯米",
            "张大人",
            "两块钱豆浆",
            "拍卖会压轴",
        )
        shared_path = REPO_ROOT / "shared" / "engine_rules.json"
        mobile_path = REPO_ROOT / "mobile_app" / "assets" / "engine_rules.json"
        rules_text = shared_path.read_text("utf-8")
        self.assertEqual(shared_path.read_bytes(), mobile_path.read_bytes())
        for anchor in forbidden_anchors:
            self.assertNotIn(anchor, rules_text, f"engine_rules.json leaked anchor: {anchor}")

        char_msgs = moshu_service.build_asset_messages(
            {"title": "测试书", "genre": "玄幻", "logline": "测试核心梗", "world_bible": "基础设定"},
            "character_matrix",
            "",
        )
        audit_msgs = moshu_service.build_close_loop_audit_messages(1, "第一章", "正文内容", "", "", "")
        formula_msgs = moshu_service.build_formula_extract_messages("示例片段")

        rendered_parts = [
            json.dumps(moshu_service._DEFAULT_POSITIVE_CRAFT_EXAMPLES, ensure_ascii=False),
            json.dumps(moshu_service._DEFAULT_TRACK_CRAFT_EXAMPLES, ensure_ascii=False),
            json.dumps(moshu_service.POSITIVE_CRAFT_EXAMPLES, ensure_ascii=False),
            json.dumps(moshu_service.TRACK_CRAFT_EXAMPLES, ensure_ascii=False),
            json.dumps(char_msgs, ensure_ascii=False),
            json.dumps(audit_msgs, ensure_ascii=False),
            json.dumps(formula_msgs, ensure_ascii=False),
        ]
        combined = "\n".join(rendered_parts)
        for anchor in forbidden_anchors:
            self.assertNotIn(anchor, combined, f"moshu_service prompt leaked anchor: {anchor}")

    def test_ssot_rules_actively_consumed(self):
        rules_data = json.loads((REPO_ROOT / "shared" / "engine_rules.json").read_text("utf-8"))
        de_ai = rules_data["de_ai"]
        up = de_ai["upstream_planning_rules"]
        pn = de_ai["prose_naturalness_rules"]

        self.assertEqual(moshu_service.SOFTENING_ADVERB_TIP, de_ai["softening_adverb_tip"])
        self.assertEqual(moshu_service.NOT_BUT_PATTERN, de_ai["not_but_pattern"])
        for k in ("chapter_word_anchor", "no_slogan_dialogue", "causal_tell_markers"):
            self.assertIn(k, moshu_service.UPSTREAM_PLANNING_RULES)
            self.assertTrue(str(up[k]).strip())
        for k in ("tight", "balanced", "expanded"):
            self.assertIn(k, moshu_service._PACING_BUDGET_MODES)
            self.assertTrue(str(up["pacing_budget_modes"][k]).strip())
        for k in (
            "causal_bridge",
            "pov_anchoring",
            "timeline_and_common_sense",
            "number_precision",
            "pacing_vs_human_breath",
            "natural_dialogue",
            "anti_stiff_prose",
            "dialogue_grounding",
            "formatting_hygiene",
        ):
            self.assertIn(k, moshu_service.PROSE_NATURALNESS_RULES)
            self.assertTrue(str(pn[k]).strip())

        beat_msgs = moshu_service.build_writer_messages(
            mode="beat_sheet",
            platform_style="qidian_classic",
            reference_focus="",
            target_words=2400,
            instruction="",
            draft_text="",
            selected_text="",
            chapter_outline="第1章 测试",
            reference_snippets=[],
            world_bible="",
            character_matrix="",
            genre="玄幻",
        )
        for k in ("chapter_word_anchor", "no_slogan_dialogue", "causal_tell_markers"):
            self.assertIn(up[k][:12], beat_msgs[0]["content"])

        prose_msgs = moshu_service.build_writer_messages(
            mode="expand_outline",
            platform_style="qidian_classic",
            reference_focus="",
            target_words=2500,
            instruction="",
            draft_text="",
            selected_text="",
            chapter_outline="第1章 测试",
            reference_snippets=[],
            world_bible="",
            character_matrix="",
            genre="玄幻",
        )
        for k in (
            "causal_bridge",
            "pov_anchoring",
            "timeline_and_common_sense",
            "number_precision",
            "pacing_vs_human_breath",
            "natural_dialogue",
            "anti_stiff_prose",
            "dialogue_grounding",
            "formatting_hygiene",
        ):
            self.assertIn(pn[k][:12], prose_msgs[0]["content"])

        b_tight = moshu_service.compute_chapter_pacing_budget(1500, "1. 节点\n2. 节点\n3. 节点\n4. 节点")
        b_bal = moshu_service.compute_chapter_pacing_budget(2500, "1. 节点\n2. 节点\n3. 节点")
        b_exp = moshu_service.compute_chapter_pacing_budget(3600, "1. 节点\n2. 节点")
        self.assertIn(up["pacing_budget_modes"]["tight"][:10], b_tight["prompt_block"])
        self.assertIn(up["pacing_budget_modes"]["balanced"][:10], b_bal["prompt_block"])
        self.assertIn(up["pacing_budget_modes"]["expanded"][:10], b_exp["prompt_block"])

    def test_de_ai_quantifier_clutter_particles_and_dup_typos(self):
        import sqlite3

        db_path = REPO_ROOT / "backend" / "dist" / "墨枢作家助手" / "data" / "writer_assistant.db"
        ch1_text = ""
        if db_path.exists():
            con = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True)
            row = con.execute("SELECT content FROM chapters WHERE project_id=5 AND chapter_num=1").fetchone()
            con.close()
            if row and row[0]:
                ch1_text = str(row[0])
        if not ch1_text:
            ch1_text = (
                "他把铁板拆开，记下墨迹叠了三层，停了三秒，拆下四根筋条、两根直撑，预热三分，层焊四道，"
                "收枪前回火一遍，复核一遍，再擦一遍，最后记下零点四的偏差。" * 4
            )
        rep = moshu_service.run_de_ai_check(ch1_text)
        self.assertLess(rep["score"], 100)
        self.assertTrue(any("量化表达过密" in w for w in rep["structural_warnings"]))

        typo_rep = moshu_service.run_de_ai_check("他歪头歪头看了一眼，又慢慢走过去看看，皮肤晒得黑红黑红。")
        typo_warns = [w for w in typo_rep["structural_warnings"] if "疑似相邻叠词笔误" in w]
        self.assertTrue(typo_warns)
        self.assertIn("歪头歪头", typo_warns[0])
        self.assertNotIn("黑红黑红", typo_warns[0])

    def test_no_forced_catchphrase_instructions_left(self):
        targets = (
            REPO_ROOT / "backend" / "app" / "services" / "moshu_service.py",
            REPO_ROOT / "backend" / "app" / "routers" / "writer.py",
            REPO_ROOT / "backend" / "app" / "services" / "agent_pipeline.py",
        )
        forbidden = (
            "逐字贴合口癖与称呼",
            "必须原样保留的人物称呼与口癖",
            "对白口癖必须贴合",
            "必须严格执行口癖与称呼",
            "人物口癖分明",
            "【人物口癖参考】",
            "严格区分每个角色的语言风格、口癖",
        )
        for p in targets:
            txt = p.read_text("utf-8")
            for phrase in forbidden:
                self.assertNotIn(phrase, txt, f"{p.name} still contains forced catchphrase instruction: {phrase}")

    def test_fanqie_anti_stiff_and_formatting_audit_and_cleaner(self):
        from app.services.self_rag_service import format_for_platform

        bad_draft = (
            "她的声音稚嫩，却带着难以言喻的悠远感，像冰层下的流水，像亘古吹拂的风。\n"
            "他嘴角上扬，露出一个弧度为2mm的微笑。\n"
            "他心中无边的疑惑、极致的震惊、深入骨髓的不可思议，瞬间淹没了他所有思绪。\n"
            "这件事不是巧合，而是陷阱；他不是外人，而是内鬼；这回不是试探，而是杀招。\n"
            "炉径：五寸三分\n炉壁：一寸一分\n炉高：七寸五分\n炉底：内凹三分\n导气阵：十二道\n"
            "有创造三重的，被他斩杀。\n有创造五重的，被他斩杀。\n有创造七重的，被他斩杀。\n"
            "“你来了。”\n“我来了。”\n“你确定？”\n“我确定。”\n“那就走吧。”\n“好。”\n"
            "他站在门外——心里一紧——缓缓推开门——忽然停住——转身看向窗外——神色一僵。\n"
            "她低着头小声说我来了，★甚至还留了空格 夹在句中,用英文逗号。\n"
            "苏婉。\n很慌。\n想说。\n"
            "她刚走到门口，\n直接劈了下去。"
        )
        rep = moshu_service.run_de_ai_check(bad_draft)
        self.assertLess(rep["score"], 60)
        hit_matches = {h["match"] for h in rep["blacklist_hits"]}
        self.assertIn("比喻叠用", hit_matches)
        self.assertIn("★", hit_matches)
        warn_blob = "\n".join(rep["structural_warnings"])
        self.assertIn("固定关联词句式偏密", warn_blob)
        self.assertIn("大段非面板参数/清单罗列", warn_blob)
        self.assertIn("短句结构高度重复", warn_blob)
        self.assertIn("纯短对白缺动作/神态/场景穿插", warn_blob)
        self.assertIn("破折号使用偏多", warn_blob)
        self.assertIn("对话标点或换段异常", warn_blob)
        self.assertIn("排版标点不统一", warn_blob)
        self.assertIn("碎片断行", warn_blob)
        self.assertIn("乱分行", warn_blob)

        # Exempt panels, barrage lines, contrast phrasing, and grounded action dialogue must stay clean
        good_draft = (
            "【系统提示】\n任务目标：守住茶馆\n当前进度：第一阶段\n奖励发放：银两一百\n剩余时间：三柱香\n状态判定：激活中\n"
            "弹幕刷屏：\n“前方高能！”\n“快看右边！”\n“这都能躲？”\n“主播稳住！”\n“太离谱了！”\n“牛啊！”\n"
            "此人衣着华丽，完全不像普通杂役，倒像是一名来往交易的客商。\n"
            "外乡人湿透的衣裳贴在身上，到了茶馆门口，朝柜台勉强挤出个笑。\n"
            "“劳烦问个事。”\n"
            "桌后之人慢悠悠记着名册，眼皮也没抬：“镇里不接待外乡人。”"
        )
        good_rep = moshu_service.run_de_ai_check(good_draft)
        self.assertEqual(good_rep["score"], 100, good_rep)
        self.assertEqual(good_rep["blacklist_hits"], [])
        self.assertEqual(good_rep["structural_warnings"], [])

        fmt = format_for_platform("★这里有空格 夹在中间...\n她刚走到门口，\n直接推开了木门。", platform="fanqie")
        self.assertNotIn("★", fmt["formatted_text"])
        self.assertNotIn("...", fmt["formatted_text"])
        self.assertIn("这里有空格夹在中间……", fmt["formatted_text"])
        self.assertIn("她刚走到门口，直接推开了木门。", fmt["formatted_text"])
