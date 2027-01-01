"""Offline unit tests for Evolution 2.0 / 3.0 / 4.0 backend pillars."""

import json
import unittest
from pathlib import Path

from _test_helpers import IsolatedDbTestCase, config, database  # noqa: E402
from app.services.memory_service import select_relevant_markdown_sections  # noqa: E402
from app.services.rag_service import analyze_chunk_local, tokenize_zh  # noqa: E402


class TestEvolution2Stages2To4(IsolatedDbTestCase):
    db_filename = "test_evo2.db"

    def test_4tier_surgical_diff_locator(self):
        from app.services.agent_pipeline import locate_excerpt_span

        text = (
            "林寒将灵石放在案上。\n\n"
            "执事冷笑道：“区区外门杂役，也敢来内堂换功法？”\n\n"
            "周围几名弟子纷纷嗤笑，空气仿佛凝固了一般。"
        )
        r1 = locate_excerpt_span(text, "执事冷笑道：“区区外门杂役，也敢来内堂换功法？”")
        self.assertIsNotNone(r1)
        self.assertEqual(r1[2], "exact")

        r2 = locate_excerpt_span(text, '执事冷笑道: "区区外门杂役, 也敢来内堂换功法?"')
        self.assertIsNotNone(r2)
        self.assertEqual(r2[2], "normalized")

        r3 = locate_excerpt_span(text, "执事冷笑道：“区区外门杂役，居然也敢来内堂换功法？”")
        self.assertIsNotNone(r3)
        self.assertEqual(r3[2], "anchor")

        r4 = locate_excerpt_span(text, "周围好几名弟子纷纷发出嗤笑，四周空气仿佛凝固了一样。")
        self.assertIsNotNone(r4)
        self.assertEqual(r4[2], "fuzzy")

    def test_permanent_foreshadows_and_benchmark_exemplars(self):
        from app.services.memory_service import collect_permanent_foreshadows, load_benchmark_exemplars

        now = "2026-12-15T00:00:00"
        with database.db_session() as conn:
            cur = conn.execute(
                "INSERT INTO projects (title, created_at, updated_at) VALUES (?, ?, ?)",
                ("长线伏笔测试书", now, now),
            )
            pid = cur.lastrowid
            conn.execute(
                """
                INSERT INTO entities (project_id, name, category, status, description, last_updated_chapter, effective_chapter, updated_at)
                VALUES (?, '残缺铜镜', '伏笔', '未回收', '第2章捡到的神秘青铜镜', 2, 2, ?)
                """,
                (pid, now),
            )
            # Insert 6 rolled-up volumes so volume 1 ages out of the recent-4 L2 window
            for idx in range(1, 7):
                conn.execute(
                    """
                    INSERT INTO volume_memories (project_id, volume_index, chapter_start, chapter_end, summary, open_foreshadows, updated_at)
                    VALUES (?, ?, ?, ?, ?, ?, ?)
                    """,
                    (pid, idx, (idx - 1) * 10 + 1, idx * 10, f"第{idx}卷摘要", f"早期黑袍人密谋#{idx}" if idx == 1 else "", now),
                )
            vol_rows = conn.execute(
                "SELECT volume_index, chapter_start, chapter_end, summary, open_foreshadows FROM volume_memories WHERE project_id = ? ORDER BY chapter_start ASC",
                (pid,),
            ).fetchall()
            fs_text = collect_permanent_foreshadows(conn, pid, vol_rows=vol_rows, current_ch_num=65)

            self.assertIn("残缺铜镜", fs_text)
            self.assertIn("早期黑袍人密谋#1", fs_text)

            # Test benchmark exemplars scene prioritization
            rcur = conn.execute(
                "INSERT INTO book_deconstruct_reports (book_key, title, created_at, updated_at) VALUES (?, ?, ?, ?)",
                ("demo_key", "爆款对标", now, now),
            )
            rid = rcur.lastrowid
            conn.execute(
                """
                INSERT INTO deconstruct_exemplars (report_id, book_title, chapter_num, scene_type, pattern_tag, technique_note, excerpt, created_at)
                VALUES (?, '爆款对标', 1, 'dialogue', '势利眼打脸', '短句交锋', '对话高光原文', ?),
                       (?, '爆款对标', 3, 'battle', '以弱搏强', '动作白描', '战斗高光原文', ?)
                """,
                (rid, now, rid, now),
            )

        battle_ex = load_benchmark_exemplars(rid, scene_type="battle", limit=1)
        self.assertEqual(len(battle_ex), 1)
        self.assertIn("战斗高光原文", battle_ex[0]["content"])

    def test_isolated_benchmark_dna_slot_replacement_and_rag3_patterns(self):
        from app.routers.trends import _replace_or_append_benchmark_slot
        from app.services.rag_service import detect_structural_patterns

        orig = "作者原本文风：冷峻白描，短句有力。"
        s1 = _replace_or_append_benchmark_slot(orig, "对标书A节奏DNA")
        s2 = _replace_or_append_benchmark_slot(s1, "对标书B节奏DNA")
        self.assertIn("作者原本文风", s2)
        self.assertNotIn("对标书A节奏DNA", s2)
        self.assertIn("对标书B节奏DNA", s2)
        self.assertEqual(s2.count("BENCHMARK_DNA_START"), 1)

        patterns = detect_structural_patterns("众人一脸轻视嘲讽他废物，岂料他早有准备掏出底牌完成反杀。")
        self.assertIn("势利眼打脸", patterns)
        self.assertIn("信息差反杀", patterns)

    def test_llm_usage_observability_summary(self):
        from app.services.llm_service import (
            _extract_usage_details,
            _record_llm_usage,
            clear_llm_metrics,
            export_llm_usage_logs,
            get_llm_metrics_summary,
            llm_scene_scope,
        )

        # Verify multi-provider usage extraction (OpenAI / DeepSeek / DashScope / Anthropic-compat / reasoning)
        pt, ct, cached_t, cc_t, reas_t, tot_t, has_real = _extract_usage_details(
            {
                "prompt_tokens": 2000,
                "completion_tokens": 500,
                "prompt_tokens_details": {"cached_tokens": 1500, "cache_creation_tokens": 120},
                "completion_tokens_details": {"reasoning_tokens": 180},
            }
        )
        self.assertEqual((pt, ct, cached_t, cc_t, reas_t, tot_t, has_real), (2000, 500, 1500, 120, 180, 2500, True))
        # DeepSeek prompt_cache_miss_tokens fallback & DashScope nested cache_creation
        pt_ds, ct_ds, cached_ds, cc_ds, _, _, _ = _extract_usage_details(
            {
                "prompt_tokens": 4000,
                "completion_tokens": 300,
                "prompt_cache_miss_tokens": 1000,
                "prompt_tokens_details": {"cache_creation": {"ephemeral_5m_input_tokens": 256}},
            }
        )
        self.assertEqual((pt_ds, ct_ds, cached_ds, cc_ds), (4000, 300, 3000, 256))

        _record_llm_usage(
            tier="writer",
            model="deepseek-chat",
            call_type="stream",
            scene="writer.director_beat_expand",
            scene_detail="第1/3拍 (battle)",
            latency_ms=1200,
            prompt_tokens=2000,
            completion_tokens=500,
            cached_tokens=1500,
            cache_creation_tokens=100,
            reasoning_tokens=0,
            ok=True,
        )
        with llm_scene_scope("deconstruct.book_dna", "《测试书》前10章"):
            _record_llm_usage(
                tier="architect",
                model="deepseek-reasoner",
                call_type="json",
                latency_ms=2800,
                prompt_tokens=1000,
                completion_tokens=300,
                cached_tokens=0,
                reasoning_tokens=210,
                ok=True,
            )

        summary = get_llm_metrics_summary(limit=50)
        self.assertEqual(summary["total_calls"], 2)
        self.assertEqual(summary["total_prompt_tokens"], 3000)
        self.assertEqual(summary["total_cached_tokens"], 1500)
        self.assertEqual(summary["total_cache_creation_tokens"], 100)
        self.assertEqual(summary["total_reasoning_tokens"], 210)
        self.assertEqual(summary["total_tokens"], 3800)
        self.assertAlmostEqual(summary["cache_hit_ratio"], 0.5, places=3)
        self.assertEqual(len(summary["by_model"]), 2)
        self.assertEqual(len(summary["by_scene"]), 2)
        self.assertEqual(len(summary["by_day"]), 1)

        # Filtering by scene & model
        filtered = get_llm_metrics_summary(limit=50, scene="deconstruct.book_dna")
        self.assertEqual(filtered["total_calls"], 1)
        self.assertEqual(filtered["items"][0]["scene_label"], "全书爆款DNA合成")
        self.assertEqual(filtered["items"][0]["scene_detail"], "《测试书》前10章")

        # Export CSV & JSON
        csv_bytes, csv_mime, csv_name = export_llm_usage_logs(fmt="csv", model="deepseek-chat")
        self.assertIn("text/csv", csv_mime)
        self.assertTrue(csv_name.endswith(".csv"))
        csv_text = csv_bytes.decode("utf-8-sig")
        self.assertIn("deepseek-chat", csv_text)
        self.assertIn("导演全章分拍扩写", csv_text)
        self.assertNotIn("deepseek-reasoner", csv_text)

        json_bytes, json_mime, _ = export_llm_usage_logs(fmt="json")
        self.assertIn("application/json", json_mime)
        self.assertIn("deconstruct.book_dna", json_bytes.decode("utf-8"))

        self.assertEqual(clear_llm_metrics(), 2)
        self.assertEqual(get_llm_metrics_summary(limit=50)["total_calls"], 0)

    def test_rank_crawler_cookie_cache_lifecycle(self):
        from app.services.rank_crawler_service import (
            _clear_cached_cookie,
            _get_cached_cookie,
            _set_cached_cookie,
        )

        qd_url = "https://www.qidian.com/rank/yuepiao/"
        qd_other = "https://www.qidian.com/rank/hotsales/"
        _clear_cached_cookie(qd_url)
        self.assertEqual(_get_cached_cookie(qd_url), "")

        _set_cached_cookie(qd_url, "_csrfToken=abc123; acw_sc__v2=xyz789")
        # Same domain shares harvested WAF cookies across all Qidian rank boards
        self.assertEqual(_get_cached_cookie(qd_other), "_csrfToken=abc123; acw_sc__v2=xyz789")

        _clear_cached_cookie(qd_url)
        self.assertEqual(_get_cached_cookie(qd_other), "")

    def test_parse_book_detail_html_qidian_and_fanqie(self):
        from app.services.rank_crawler_service import parse_book_detail_html

        qd_html = """
        <html><body>
          <div class="book-info">
            <h1><a class="writer">季越人</a></h1>
            <p class="tag"><span class="blue">连载</span><a href="#">仙侠</a><a href="#">古典仙侠</a></p>
            <p class="count"><em>268.5</em><cite>万字</cite></p>
          </div>
          <div class="book-intro">
            <p id="book-intro-detail">陆江仙熬夜猝死，残魂却附在了一面满是裂痕的青灰色铜镜上，飘落到了浩瀚无垠的修仙世界。<br/>凶险难测的大黎山，眉尺河旁小小的村落，一个小家族就此开启问道长生之路。</p>
          </div>
          <div class="detail"><div class="cf"><a class="blue">第一千六百七十二章 群佳</a></div></div>
        </body></html>
        """
        qd = parse_book_detail_html(qd_html, "qidian")
        self.assertIn("一个小家族就此开启问道长生之路", qd["synopsis"])
        self.assertEqual(qd["status"], "连载")
        self.assertEqual(qd["word_count"], "268.5万字")
        self.assertIn("仙侠", qd["tags"])
        self.assertIn("群佳", qd["latest_chapter"])

        fq_html = """
        <html><body>
          <div class="info-label"><span>连载中</span><span>东方仙侠</span><span>无敌流</span></div>
          <div class="info-count-word">152.3万字</div>
          <div class="page-abstract-content"><p>少年从山村走出，手握残剑斩破苍穹。</p><p>一步一重天，终成万古剑帝。</p></div>
          <div class="info-last"><a href="#">第412章 剑开天门</a></div>
        </body></html>
        """
        fq = parse_book_detail_html(fq_html, "fanqie")
        self.assertIn("终成万古剑帝", fq["synopsis"])
        self.assertEqual(fq["status"], "连载中")
        self.assertEqual(fq["word_count"], "152.3万字")
        self.assertIn("无敌流", fq["tags"])
        self.assertIn("剑开天门", fq["latest_chapter"])

    def test_fanqie_json_preserves_full_synopsis_and_detail_json(self):
        from app.services.rank_crawler_service import parse_fanqie_rank_html

        long_abstract = "这是番茄榜单 JSON 里的超长完整简介内容，" * 18 + "结局反转极具期待感。"
        html = (
            '<html><body><script>window.__INITIAL_STATE__ = '
            + json.dumps(
                {
                    "rankList": [
                        {
                            "bookId": "7123456789",
                            "bookName": "测试爆款长简介",
                            "author": "测试作者",
                            "category": "东方仙侠",
                            "abstract": long_abstract,
                            "wordNumber": "188.5万",
                            "readCount": "52.3万",
                            "creationStatus": 1,
                        }
                    ]
                },
                ensure_ascii=False,
            )
            + ";</script></body></html>"
        )
        items = parse_fanqie_rank_html(html, top_n=10)
        self.assertEqual(len(items), 1)
        self.assertEqual(items[0]["synopsis"], long_abstract)
        self.assertGreater(len(items[0]["synopsis"]), 300)
        dj = json.loads(items[0]["detail_json"])
        self.assertTrue(dj["detail_enriched"])
        self.assertEqual(dj["status"], "连载中")
        self.assertEqual(dj["word_count"], "188.5万字")



class TestEvolution30Phase1And2(IsolatedDbTestCase):
    db_filename = "test_evo30.db"

    def test_structural_de_ai_check_and_scene_sampling(self):
        from app.services.moshu_service import (
            extract_overused_phrases_local,
            format_scene_state_block,
            get_scene_sampling_params,
            run_de_ai_check,
        )

        text = (
            "他缓缓抬起头，心中暗想这件事不简单。\n"
            "他转过身，内心无比愤怒地看着前方。\n"
            "他低声冷笑，冷笑一声又冷笑一声，冷笑一声不停。\n"
            "他走上前去，感到一阵寒意涌上心头。"
        )
        rep = run_de_ai_check(text)
        self.assertGreaterEqual(len(rep["psych_tell_hits"]), 2)
        self.assertGreaterEqual(len(rep["consecutive_subject_runs"]), 1)
        self.assertIn("style_metrics", rep)
        self.assertIn("sentence_len_std", rep["style_metrics"])
        self.assertTrue(len(rep["structural_warnings"]) >= 1)

        overused = extract_overused_phrases_local("冷笑一声。" * 5 + "一剑斩出。" * 4 + "测试填充文字。" * 25, min_count=3)
        self.assertTrue(any("冷笑一" in p or "一剑斩" in p for p in overused))

        battle_p = get_scene_sampling_params("battle")
        susp_p = get_scene_sampling_params("suspense")
        self.assertGreater(battle_p["frequency_penalty"], 0.3)
        self.assertLess(susp_p["temperature"], battle_p["temperature"])

        state_blk = format_scene_state_block(
            {
                "location": "青云宗藏经阁二层",
                "present_characters": ["林渊（靠窗）", "执事长老（门边）"],
                "held_items": ["破损青铜镜"],
                "revealed_info": ["林渊已破炼气九层"],
            },
            avoid_phrases=["冷笑一声"],
        )
        self.assertIn("青云宗藏经阁二层", state_blk)
        self.assertIn("破损青铜镜", state_blk)
        self.assertIn("冷笑一声", state_blk)

    def test_jieba_l3_markdown_section_selection_on_continuous_chinese(self):
        md = (
            "## 1. 核心梗\n普通开局设定。\n\n"
            + "## 2. 冗余章节\n" + ("无关流水账内容叙述。" * 350) + "\n\n"
            + "## 3. 黑市拍卖行规矩\n黑市拍卖行由万宝楼掌控，入场需验血灵玉牌。"
        )
        # Continuous Chinese sentence with NO spaces — previously failed regex tokenization
        selected = select_relevant_markdown_sections(
            md,
            query_blob="主角今夜孤身潜入黑市拍卖行准备用血灵玉牌竞拍残片",
            max_chars=1000,
            always_include_hints=("核心梗",),
        )
        self.assertIn("黑市拍卖行", selected)
        self.assertIn("血灵玉牌", selected)

    def test_temporal_snapshots_and_hub_damped_graph_rag(self):
        from app.services.graph_service import get_chapter_subgraph

        now = "2026-12-16T04:45:00"
        with database.db_session() as conn:
            pid = conn.execute(
                "INSERT INTO projects (title, genre, created_at, updated_at) VALUES ('图谱30测试', '仙侠', ?, ?)",
                (now, now),
            ).lastrowid
            e_hero = conn.execute(
                "INSERT INTO entities (project_id, name, aliases, category, status, trigger_keywords, description, last_updated_chapter, effective_chapter, updated_at) "
                "VALUES (?, '林渊', '林师弟', '角色', '筑基后期', '林渊', '第40章已成宗门真传', 40, 1, ?)",
                (pid, now),
            ).lastrowid
            conn.execute(
                "INSERT INTO entity_snapshots (project_id, entity_id, chapter_num, status, description, created_at) "
                "VALUES (?, ?, 5, '炼气三层', '第5章刚入外门受欺压', ?)",
                (pid, e_hero, now),
            )
            conn.execute(
                "INSERT INTO entity_snapshots (project_id, entity_id, chapter_num, status, description, created_at) "
                "VALUES (?, ?, 40, '筑基后期', '第40章已成宗门真传', ?)",
                (pid, e_hero, now),
            )
            # Add 16 hub neighbors attached to hero + 2 unresolved foreshadows
            for i in range(16):
                nid = conn.execute(
                    "INSERT INTO entities (project_id, name, category, status, description, effective_chapter, updated_at) "
                    "VALUES (?, ?, '角色', '活跃', '普通路人甲', 1, ?)",
                    (pid, f"路人{i}", now),
                ).lastrowid
                conn.execute(
                    "INSERT INTO entity_relations (project_id, source_id, target_id, relation_type, description, effective_chapter, created_at) "
                    "VALUES (?, ?, ?, '认识', '偶遇', 1, ?)",
                    (pid, e_hero, nid, now),
                )
            conn.execute(
                "INSERT INTO entities (project_id, name, category, status, description, effective_chapter, updated_at) "
                "VALUES (?, '断剑血契', '伏笔', '未回收', '首章埋下的血色古剑秘密', 1, ?)",
                (pid, now),
            )

        # Querying at chapter 10 must return chapter-5 snapshot, NOT chapter-40 late-game status,
        # AND must preserve the unresolved foreshadow despite the 16-neighbor hub explosion.
        ents_ch10, _ = get_chapter_subgraph(pid, chapter_num=10, text_blob="林渊在外门广场练剑")
        hero_row = next((e for e in ents_ch10 if e["name"] == "林渊"), None)
        self.assertIsNotNone(hero_row)
        self.assertEqual(hero_row["status"], "炼气三层")
        self.assertIn("刚入外门", hero_row["description"])
        self.assertTrue(any(e["name"] == "断剑血契" for e in ents_ch10))

        # Querying at chapter 45 should reflect the chapter-40 snapshot
        ents_ch45, _ = get_chapter_subgraph(pid, chapter_num=45, text_blob="林渊现身宗门大殿")
        hero_45 = next((e for e in ents_ch45 if e["name"] == "林渊"), None)
        self.assertEqual(hero_45["status"], "筑基后期")



class TestEvolution30Phase3And4(IsolatedDbTestCase):
    db_filename = "test_evo30_p34.db"

    def test_deconstruct_head_tail_sampling_exemplar_verification_and_weighted_metrics(self):
        from app.services.trend_deconstruct_service import (
            _merge_metrics_weighted,
            _sample_chapter_head_tail,
            _select_exemplar_candidate_chapters,
            _verify_exemplar_verbatim,
        )

        # Head + tail sampling must preserve both opening hook and chapter-end cliffhanger
        long_ch = "开篇立危：剑锋抵喉。" + ("中段过渡描写。" * 500) + "章尾大反转：血色玉牌碎裂！"
        sampled = _sample_chapter_head_tail(long_ch, max_chars=400)
        self.assertIn("开篇立危：剑锋抵喉", sampled)
        self.assertIn("章尾大反转：血色玉牌碎裂", sampled)

        # Stratified exemplar chapter selection spans opening + late climax chapters
        chs = [
            {"chapter_num": i, "title": f"第{i}章", "content": ("一剑劈碎擂台！“废物，跪下！”" * 20) if i == 12 else ("普通日常赶路。" * 20)}
            for i in range(1, 16)
        ]
        picked = _select_exemplar_candidate_chapters(chs, max_count=6)
        picked_nums = [c["chapter_num"] for c in picked]
        self.assertIn(1, picked_nums)
        self.assertIn(12, picked_nums)
        self.assertIn(15, picked_nums)

        # Anti-hallucination verifier snaps slightly punctuated excerpt back to exact verbatim novel prose
        real_line = "林渊手腕一抖，断剑嗡鸣着划破夜雨，在黑衣人喉前半寸骤然停住，雨珠顺着剑脊滴落在地砖缝里。"
        ch_list = [{"chapter_num": 3, "title": "第3章", "content": f"前文铺垫。\n{real_line}\n后文衔接。"}]
        noisy_excerpt = "林渊手腕一抖,断剑嗡鸣着划破夜雨,在黑衣人喉前半寸骤然停住,雨珠顺着剑脊滴落在地砖缝里."
        snapped, ch_num, ok = _verify_exemplar_verbatim(noisy_excerpt, 3, ch_list)
        self.assertTrue(ok)
        self.assertEqual(ch_num, 3)
        self.assertEqual(snapped, real_line)

        # Weighted metrics merge across initial + continued chapters
        merged = _merge_metrics_weighted(
            {"chapters_count": 3, "total_chars": 6000, "dialogue_ratio": 0.30, "avg_sentence_len": 18.0, "short_para_ratio": 0.75, "action_density": 1.0},
            {"chapters_count": 7, "total_chars": 14000, "dialogue_ratio": 0.40, "avg_sentence_len": 16.0, "short_para_ratio": 0.85, "action_density": 2.0},
        )
        self.assertEqual(merged["chapters_count"], 10)
        self.assertEqual(merged["avg_chapter_chars"], 2000)
        self.assertAlmostEqual(merged["dialogue_ratio"], 0.37, places=2)

    def test_benchmark_pacing_guide_injects_style_dna_rules(self):
        from app.services.memory_service import load_benchmark_pacing_guide

        now = "2026-12-16T05:00:00"
        rep_json = json.dumps(
            {
                "metrics": {"chapters_count": 10, "avg_chapter_chars": 2600, "dialogue_ratio": 0.42, "avg_sentence_len": 16, "short_para_ratio": 0.78, "pacing_profile": "番茄式极速短段快节奏"},
                "style_dna_rules": ["动作交锋单句不超过14字", "禁止抽象情绪直述，用器物声响承接压迫感"],
                "reusable_formulas": ["先抑后扬信息差反杀四步法"],
            },
            ensure_ascii=False,
        )
        with database.db_session() as conn:
            rid = conn.execute(
                "INSERT INTO book_deconstruct_reports (book_key, platform, book_id, title, status, progress, chapters_analyzed, report_json, created_at, updated_at) "
                "VALUES ('fanqie:888', 'fanqie', '888', '极速打脸标杆', 'done', 100, 10, ?, ?, ?)",
                (rep_json, now, now),
            ).lastrowid
        guide = load_benchmark_pacing_guide(rid)
        self.assertIn("可执行文风 DNA 硬规", guide)
        self.assertIn("动作交锋单句不超过14字", guide)

    def test_lossless_long_chapter_segmentation_and_non_overlapping_atomic_diff(self):
        from app.services.agent_pipeline import (
            apply_non_overlapping_surgical_patches,
            split_chapter_for_lossless_audit,
        )

        # Long chapter (>6000 chars) splits into multiple overlapping segments without dropping the middle
        paras = [f"第{i}段测试正文：林渊在秘境中步步为营，暗中观察四方杀机，手中残剑微微震颤。" * 3 for i in range(1, 60)]
        long_chapter = "\n\n".join(paras)
        segs = split_chapter_for_lossless_audit(long_chapter, max_seg_chars=3000, overlap_chars=200)
        self.assertGreaterEqual(len(segs), 2)
        # Middle paragraph #30 must exist in at least one segment (zero middle blind spot)
        self.assertTrue(any("第30段测试正文" in s for s in segs))

        # Non-overlapping reverse-order atomic diff rejects conflicting overlaps and keeps all valid edits intact
        src = "第一句：他眼神微眯，指节发白。\n第二句：全场哗然，众人倒吸一口凉气。\n第三句：林渊把茶碗推远两寸。"
        raw_patches = [
            {"issue_type": "de_ai", "original_excerpt": "他眼神微眯，指节发白。", "revised_excerpt": "他指腹摩挲着粗糙的剑柄。", "reason": "去套壳"},
            # Overlapping patch targeting part of first sentence -> must be safely skipped
            {"issue_type": "de_ai", "original_excerpt": "指节发白。", "revised_excerpt": "手背青筋暴起。", "reason": "重叠冲突"},
            {"issue_type": "de_ai", "original_excerpt": "全场哗然，众人倒吸一口凉气。", "revised_excerpt": "大堂里骤然静了一瞬，两只茶盏先后磕在桌上。", "reason": "去工具人反应"},
        ]
        patched, applied = apply_non_overlapping_surgical_patches(src, raw_patches)
        self.assertEqual(len(applied), 2)
        self.assertIn("他指腹摩挲着粗糙的剑柄。", patched)
        self.assertIn("大堂里骤然静了一瞬", patched)
        self.assertIn("第三句：林渊把茶碗推远两寸。", patched)

    def test_rag_rrf_structural_pattern_recall(self):
        import asyncio
        from app.services.rag_service import ingest_novel, search_chunks

        sample = (
            "第一章 外门受辱\n"
            "执事长老嗤笑一声，狗眼看人低地把林渊的木牌甩在地上，嘲讽道：“区区外门废物，也配进内阁？给我滚出去！”\n"
            "林渊面色平静，缓缓从袖中取出宗主亲赐的紫金令牌。大堂里瞬间鸦雀无声，长老不敢置信，当场赔罪行礼。\n\n"
            "第二章 闲逛集市\n"
            "清晨阳光洒在青石板路上，林渊买了一袋灵米和两斤腊肉，慢悠悠走回山脚茅屋生火做饭。\n"
        ).encode("utf-8")
        res = asyncio.run(ingest_novel("结构指纹测试书", "测试作者", "struct_test.txt", sample, auto_tag=False, overwrite=True))
        hits = asyncio.run(search_chunks(query="借势压人 势利眼打脸 亮出令牌震慑长老", book_ids=[res["id"]], top_k=3))
        self.assertGreaterEqual(len(hits), 1)
        self.assertIn("第一章", hits[0]["chapter_title"])
        self.assertTrue(len(hits[0].get("structural_patterns") or []) >= 1)

    def test_chapter_pattern_variants_and_wrapped_titles(self):
        """P2-1: 章节标题变体（包裹符/纯数字编号）必须被识别，包裹符须剥除。"""
        from app.services.rag_service import split_into_chapters

        cases = {
            "【第1章】风暴": "第1章风暴",
            "「第5章」秘境": "第5章秘境",
            "（第3章）开端": "第3章开端",
            "001 序章开篇": "001 序章开篇",
            "1. 初入江湖": "1. 初入江湖",
            "第2章 测试": "第2章 测试",
        }
        for raw_title, expected in cases.items():
            chapters = split_into_chapters(raw_title + "\n正文内容足够长的一段测试文字。")
            self.assertTrue(chapters, f"未识别章节标题: {raw_title}")
            self.assertEqual(chapters[0][1], expected, f"标题剥壳结果不符: {raw_title}")

    def test_visual_graph_temporal_slider_and_rag_import_patterns(self):
        from app.models import EntityCreate, EntityUpdate
        from app.routers.projects import create_entity, get_project_graph, update_entity
        from app.routers.rag import _import_rag_book_payload

        now = "2026-12-16T05:15:00"
        with database.db_session() as conn:
            pid = conn.execute(
                "INSERT INTO projects (title, genre, created_at, updated_at) VALUES ('图谱时间轴测试', '玄幻', ?, ?)",
                (now, now),
            ).lastrowid

        ent = create_entity(
            pid,
            EntityCreate(
                name="苏清雪",
                category="角色",
                status="外门弟子",
                description="第1章初入宗门",
                effective_chapter=1,
                last_updated_chapter=1,
            ),
        )
        update_entity(
            pid,
            ent["id"],
            EntityUpdate(
                status="圣女候选",
                description="第30章觉醒冰凰血脉",
                last_updated_chapter=30,
            ),
        )

        # Viewing visual knowledge graph at chapter 12 must replay chapter-1 snapshot, not chapter-30 status
        g_ch12 = get_project_graph(pid, chapter_num=12)
        node_12 = next(n for n in g_ch12["nodes"] if n["name"] == "苏清雪")
        self.assertEqual(node_12["status"], "外门弟子")
        self.assertIn("初入宗门", node_12["description"])

        g_ch35 = get_project_graph(pid, chapter_num=35)
        node_35 = next(n for n in g_ch35["nodes"] if n["name"] == "苏清雪")
        self.assertEqual(node_35["status"], "圣女候选")

        # Imported RAG book chunks must retain cross-genre structural fingerprints in FTS5 meta_tokens
        imp = _import_rag_book_payload(
            {
                "book": {"title": "导入指纹验证书", "author": "名家"},
                "chunks": [
                    {
                        "chapter_title": "第8章 拍卖争锋",
                        "chunk_index": 0,
                        "content": "众人嘲讽他是个穷酸废物，岂料他早已暗中布置底牌，压轴竞拍完成反杀，全场鸦雀无声。",
                    }
                ],
            }
        )
        with database.db_session() as conn:
            fts_row = conn.execute(
                "SELECT meta_tokens FROM rag_chunks_fts WHERE book_id = ?",
                (imp["book_id"],),
            ).fetchone()
        self.assertIsNotNone(fts_row)
        self.assertIn("信息差反杀", fts_row["meta_tokens"])



class TestEvolution40Suite(IsolatedDbTestCase):
    db_filename = "test_evo40.db"

    def test_cors_hardening_and_redacted_settings_export(self):
        from fastapi.testclient import TestClient
        from app.main import app
        from app.routers.settings import export_all_settings

        with database.db_session() as conn:
            conn.execute(
                "INSERT OR REPLACE INTO settings (key, value) VALUES ('llm_api_key', 'sk-super-secret-1234')"
            )

        redacted = export_all_settings(redact_secrets=True)
        self.assertTrue(redacted["redacted"])
        self.assertEqual(redacted["settings"]["llm_api_key"], "***REDACTED***")

        client = TestClient(app)
        blocked = client.get("/api/settings/export", headers={"Origin": "https://evil-phishing.example.com"})
        self.assertEqual(blocked.status_code, 403)
        allowed = client.get("/api/health", headers={"Origin": "http://127.0.0.1:5173"})
        self.assertEqual(allowed.status_code, 200)

    def test_self_book_rag_timeline_isolation_and_context_budget_compiler(self):
        from app.models import ChapterCreate, ProjectCreate
        from app.routers.projects import create_chapter, create_project
        from app.services.self_rag_service import compile_beat_context_budget, search_self_book

        proj = create_project(ProjectCreate(title="自索引长篇", genre="仙侠", logline=""))
        pid = proj["id"]
        create_chapter(
            pid,
            ChapterCreate(
                chapter_num=1,
                title="第一章 青石当铺",
                content="林渊在城西青石当铺立下重誓，三日内必拿回母亲留下的赤铜断簪。",
                story_day="第一天夜",
                story_location="城西当铺",
            ),
        )
        create_chapter(
            pid,
            ChapterCreate(
                chapter_num=10,
                title="第十章 宗门大比",
                content="林渊一剑劈碎擂台石柱，赤铜断簪竟在袖中发烫共鸣。",
                story_day="第十五天",
                story_location="演武场",
            ),
        )
        # Writing chapter 5 must recall ch1 but NEVER leak ch10 future text
        hits = search_self_book(pid, "赤铜断簪 青石当铺", max_chapter_num=5, top_k=5)
        self.assertEqual(len(hits), 1)
        self.assertEqual(hits[0]["chapter_num"], 1)
        self.assertIn("赤铜断簪", hits[0]["content"])

        # Context Budget Compiler deduplicates & caps total static prefix
        compiled = compile_beat_context_budget(
            world_bible="世界观设定" * 1500,
            character_matrix="林渊性格冷峻" * 1500,
            lorebook_text="- [角色] 林渊(炼气): 外门弟子\n- [伏笔] 断簪秘密(未回收): 隐藏血脉",
            ledger_text="- [货币资产] 灵石: 500块",
            benchmark_guide="对标标尺" * 600,
            open_foreshadows="- 断簪秘密",
            character_voices="- **林渊** | 口癖：价钱不对",
            self_book_recalls=hits,
            max_static_chars=4000,
        )
        total_len = sum(len(v) for v in compiled.values())
        self.assertLessEqual(total_len, 4100)
        self.assertIn("灵石", compiled["ledger_text"])
        self.assertIn("价钱不对", compiled["character_voices"])
        self.assertIn("赤铜断簪", compiled["self_recall_block"])

    def test_deterministic_ledger_transactions_and_overdraft_guard(self):
        from app.models import LedgerTransactionCreate, ProjectCreate
        from app.routers.projects import create_ledger_transaction, create_project, list_ledger_transactions

        pid = create_project(ProjectCreate(title="账本流水测试", genre="修仙", logline=""))["id"]
        tx1 = create_ledger_transaction(
            pid,
            LedgerTransactionCreate(chapter_num=1, item_name="下品灵石", category="货币资产", absolute_value=500, unit="块", reason="初始存款"),
        )
        self.assertEqual(tx1["balance_after"], 500.0)
        self.assertEqual(tx1["overdraft_warning"], "")

        tx2 = create_ledger_transaction(
            pid,
            LedgerTransactionCreate(chapter_num=2, item_name="下品灵石", category="货币资产", delta_value=-650, unit="块", reason="拍卖超额竞拍"),
        )
        self.assertEqual(tx2["balance_after"], -150.0)
        self.assertIn("账本透支预警", tx2["overdraft_warning"])
        self.assertEqual(len(list_ledger_transactions(pid)), 2)

    def test_full_book_find_replace_and_conflict_safe_cloud_sync_v4(self):
        from app.models import ChapterCreate, EntityCreate, ProjectCreate, ProjectFindReplaceRequest
        from app.routers.projects import create_chapter, create_entity, create_project, project_find_and_replace
        from app.services.cloud_sync_service import apply_core_sync_payload, build_core_sync_payload

        pid = create_project(ProjectCreate(title="同步冲突与替换书", genre="都市", logline="主角陈默崛起"))["id"]
        ch = create_chapter(pid, ChapterCreate(chapter_num=1, title="第1章 陈默登场", content="陈默推开旧木门，桌上放着半盏冷茶。"))
        create_entity(pid, EntityCreate(name="陈默", category="角色", status="活跃", description="陈默来自边城"))

        rep = project_find_and_replace(
            pid,
            ProjectFindReplaceRequest(find_text="陈默", replace_text="林默", include_assets=True, sync_entities=True),
        )
        self.assertEqual(rep["chapters_updated"], 1)
        self.assertEqual(rep["entities_updated"], 1)
        self.assertGreaterEqual(rep["occurrences_replaced"], 4)

        # Build Schema v4 payload, simulate remote divergent edit on chapter 1, and verify conflict snapshot is preserved
        payload = build_core_sync_payload()
        self.assertEqual(payload["schema_version"], 4)
        payload["projects"][0]["chapters"][0]["content"] = "林默一脚踹开铁门（另一端离线改稿版本）。"
        payload["projects"][0]["chapters"][0]["content_hash"] = "remote_diff_hash"

        summary = apply_core_sync_payload(payload)
        self.assertEqual(summary["conflicts_preserved_count"], 1)
        with database.db_session() as conn:
            vers = conn.execute(
                "SELECT label, content FROM chapter_versions WHERE chapter_id = ? ORDER BY id DESC",
                (ch["id"],),
            ).fetchall()
        self.assertTrue(any("同步冲突保留" in v["label"] and "旧木门" in v["content"] for v in vers))

    def test_author_exemplars_character_voices_foreshadow_wave_and_platform_format(self):
        from app.models import (
            AuthorExemplarCreate,
            ChapterCreate,
            CharacterVoiceUpsert,
            EntityCreate,
            ProjectCreate,
        )
        from app.routers.projects import (
            create_chapter,
            create_entity,
            create_project,
            create_project_author_exemplar,
            get_foreshadow_dashboard,
            get_project_pacing_wave,
            upsert_character_voice,
        )
        from app.services.rag_service import detect_structural_patterns
        from app.services.self_rag_service import format_for_platform, load_author_exemplars, load_character_voices_block

        pid = create_project(ProjectCreate(title="四代综合测试", genre="历史权谋", logline=""))["id"]
        for i in range(1, 30):
            create_chapter(
                pid,
                ChapterCreate(
                    chapter_num=i,
                    title=f"第{i}章",
                    content="朝堂党争暗潮涌动，他反手递上密奏借刀杀人，满堂震惊。" if i % 5 == 0 else "清晨微雨，书房理账。",
                ),
            )
        create_entity(
            pid,
            EntityCreate(name="御史密信", category="伏笔", status="未回收", description="第1章遗留的血蜡密信", effective_chapter=1, last_updated_chapter=1),
        )
        create_project_author_exemplar(
            pid,
            AuthorExemplarCreate(scene_type="dialogue", label="冷峻交锋", excerpt="杯沿磕在案几上，茶水晃出半指宽的湿痕。他把茶碗推远两寸：‘价钱不对。’"),
        )
        upsert_character_voice(
            pid,
            CharacterVoiceUpsert(
                name="沈砚",
                speech_pattern="短句反问，不解释",
                catchphrases="账不是这么算的",
                taboos="绝不情绪失控",
                address_map={"周老": "先生"},
                sample_lines=["账不是这么算的。"],
            ),
        )

        self.assertEqual(len(load_author_exemplars(pid, scene_type="dialogue")), 1)
        v_blk = load_character_voices_block(pid, hint_text="沈砚在茶楼谈判")
        self.assertIn("账不是这么算的", v_blk)
        self.assertIn("称周老为「先生」", v_blk)

        fs_dash = get_foreshadow_dashboard(pid)
        self.assertEqual(fs_dash["overdue_count"], 1)
        self.assertEqual(fs_dash["items"][0]["urgency"], "overdue")

        wave = get_project_pacing_wave(pid)
        self.assertEqual(len(wave["points"]), 29)

        fmt = format_for_platform("## 标题\n**第一段**很长。" + ("这是一句测试正文内容。" * 18), platform="fanqie")
        self.assertGreaterEqual(fmt["paragraph_count"], 2)
        self.assertNotIn("**", fmt["formatted_text"])

        pats = detect_structural_patterns("朝堂党争激烈，他借刀杀人递上弹劾密奏，暗棋尽出。")
        self.assertIn("权谋设局", pats)

    def test_fanqie_dual_font_pua_decoder_and_deconstruct_chapters_persistence(self):
        import asyncio
        from app.services.fanqie_font_decoder import (
            CODE_ST,
            _LIST_CHARSET,
            _READER_CHARSET,
            decode_fanqie_text,
        )
        from app.services.rank_crawler_service import parse_fanqie_rank_html
        from app.services.trend_deconstruct_service import (
            _extract_fanqie_reader_text_from_html,
            _save_deconstruct_chapters,
            _upsert_book_report_record,
            build_chapters_download_text,
            get_book_report,
            get_or_fetch_book_chapters,
        )

        # Helper to synthesize genuine Fanqie PUA-obfuscated strings from either charset
        def _encode_pua(plain: str, charset: str) -> str:
            idx_map = {ch: CODE_ST + i for i, ch in enumerate(charset) if ch != "?"}
            return "".join(chr(idx_map[c]) if c in idx_map else c for c in plain)

        # 1. Rank / title font decoding (matches real Fanqie books from user report)
        orig_title = "废物职业？我能在万物中插入0！"
        orig_author = "上山打苍蝇"
        enc_title = _encode_pua(orig_title, _LIST_CHARSET)
        enc_author = _encode_pua(orig_author, _LIST_CHARSET)
        enc_read = _encode_pua("81.3万", _LIST_CHARSET)
        rank_html = (
            '<style>@font-face{font-family:"fKts9tCXDjS49UhH";src:url("/e26e946d8b2ccb7.woff2")}</style>'
            '<script>window.__INITIAL_STATE__ = '
            + json.dumps(
                {
                    "rankList": [
                        {
                            "bookId": "750000123456",
                            "bookName": enc_title,
                            "author": enc_author,
                            "categoryName": "都市高武",
                            "readCount": enc_read,
                            "wordNumber": "81.1万",
                            "abstract": "这是一个全球数据化的世界，主角转职亡灵法师。",
                            "creationStatus": 1,
                            "thumbUri": "https://p3-novel.byteimg.com/cover.jpg",
                        }
                    ]
                },
                ensure_ascii=False,
            )
            + ";</script>"
        )
        parsed_rank = parse_fanqie_rank_html(rank_html, top_n=10)
        self.assertEqual(len(parsed_rank), 1)
        self.assertEqual(parsed_rank[0]["title"], orig_title)
        self.assertEqual(parsed_rank[0]["author"], orig_author)
        self.assertIn("在读 81.3万", parsed_rank[0]["stats_text"])

        # 2. Reader prose font decoding (both explicit @font-face and auto dual-table scoring)
        orig_prose = (
            "林渊推开青石门，只见大堂之中众人神色各异，他平静说道：今日这笔账，我们当面算清楚。"
            "话音未落，掌柜手指在算盘上停住，门外脚步声骤然逼近。"
        ) * 3
        enc_prose = _encode_pua(orig_prose, _READER_CHARSET)
        reader_html = (
            '<style>@font-face{src:url("/dc027189e0ba4cd.woff2")}</style>'
            f'<div class="muye-reader-content"><p>{enc_prose}</p></div>'
        )
        decoded_prose = _extract_fanqie_reader_text_from_html(reader_html)
        self.assertIn("林渊推开青石门", decoded_prose)
        self.assertIn("我们当面算清楚", decoded_prose)

        # Auto-detection without HTML font hint still selects the right table
        auto_list = decode_fanqie_text(enc_title, context="rank")
        auto_reader = decode_fanqie_text(enc_prose, context="reader")
        self.assertEqual(auto_list, orig_title)
        self.assertIn("我们当面算清楚", auto_reader)

        # 3. Persisted chapters, reader API helper, TXT/MD export & report tags/stats enrichment
        rid = _upsert_book_report_record(
            book_key="fanqie:750000123456",
            platform="fanqie",
            book_id="750000123456",
            book_url="https://fanqienovel.com/page/750000123456",
            title=orig_title,
            author=orig_author,
            category="都市高武",
            cover_url="",
            synopsis="全球数据化",
            stats_text="在读 81.3万 · 81.1万字",
            tags_json=json.dumps(["都市高武", "全民转职", "连载中"], ensure_ascii=False),
            rag_book_id=0,
            status="done",
            progress=100,
        )
        saved_n = _save_deconstruct_chapters(
            "fanqie:750000123456",
            rid,
            [
                {"chapter_num": 1, "title": "第1章 转职仪式", "content": orig_prose},
                {"chapter_num": 2, "title": "第2章 隐藏天赋", "content": "第二章测试正文内容。" * 25},
            ],
            "online_free_chapters",
        )
        self.assertEqual(saved_n, 2)

        rec = get_book_report(rid)
        self.assertIsNotNone(rec)
        self.assertEqual(rec["cached_chapters_count"], 2)
        self.assertIn("全民转职", rec["tags"])
        self.assertIn("81.3万", rec["stats_text"])

        ch_res = asyncio.run(
            get_or_fetch_book_chapters(
                platform="fanqie",
                book_id="750000123456",
                book_url="https://fanqienovel.com/page/750000123456",
                title=orig_title,
                author=orig_author,
                category="都市高武",
                stats_text="在读 81.3万",
                report_id=rid,
                chapter_count=2,
                fetch_if_missing=False,
            )
        )
        self.assertEqual(ch_res["chapters_count"], 2)
        self.assertEqual(ch_res["source_mode"], "online_free_chapters")

        txt_out = build_chapters_download_text(
            title=orig_title,
            author=orig_author,
            category="都市高武",
            book_url="https://fanqienovel.com/page/750000123456",
            stats_text="在读 81.3万",
            chapters=ch_res["chapters"],
            fmt="txt",
        )
        md_out = build_chapters_download_text(
            title=orig_title,
            author=orig_author,
            category="都市高武",
            book_url="https://fanqienovel.com/page/750000123456",
            stats_text="在读 81.3万",
            chapters=ch_res["chapters"],
            fmt="md",
        )
        self.assertIn("第1章 转职仪式", txt_out)
        self.assertIn("https://fanqienovel.com/page/750000123456", txt_out)
        self.assertIn("## 第2章 隐藏天赋", md_out)

    def test_toc_latest_exclusion_prose_noise_pruning_and_qidian_ssr_extraction(self):
        from bs4 import BeautifulSoup
        from app.services.trend_deconstruct_service import (
            _extract_fanqie_reader_text_from_html,
            _extract_qidian_reader_text_from_html,
            _extract_toc_links,
        )

        # 1. Fanqie TOC must exclude top-header "最近更新：第121章" and start from real Chapter 1
        fq_toc_html = """
        <div class="page-header">
          <div class="info-last"><a href="/reader/999121">最近更新：第121章 我生平最痛恨王超</a></div>
          <a href="/reader/999001" class="btn-start">开始阅读</a>
        </div>
        <div class="page-directory-content">
          <div class="chapter-item"><a class="chapter-item-title" href="/reader/999001">第1章 我能在万物中插入“0”</a></div>
          <div class="chapter-item"><a class="chapter-item-title" href="/reader/999002">第2章 超模！太超模了！</a></div>
        </div>
        """
        fq_links = _extract_toc_links(BeautifulSoup(fq_toc_html, "html.parser"), "fanqie", 10, raw_html=fq_toc_html)
        self.assertEqual(len(fq_links), 2)
        self.assertEqual(fq_links[0][0], "第1章 我能在万物中插入“0”")
        self.assertNotIn("最近更新", fq_links[0][0])

        # 2. Fanqie reader prose must strip word-count/update-time header, image + caption ("方宇"), and prev/next buttons
        fq_reader_html = """
        <div class="muye-reader-content">
          <div class="muye-reader-header"><h1>第1章 我能在万物中插入“0”</h1></div>
          <div class="muye-reader-subtitle"><span>本章字数：</span><span>2899</span><span>字</span><span>更新时间：</span><span>10-24</span></div>
          <div class="muye-reader-content-16">
            <p>“别睡了！”</p>
            <p>同桌邵明用胳膊肘使劲顶着方宇。</p>
            <p>方宇迷迷糊糊地睁开眼睛，看到讲台上一脸怒容的班主任顿时心中暗道一声不妙。</p>
            <div class="img-wrap"><img src="https://example.com/fangyu.jpg" alt="方宇" /><p class="pic-desc">方宇</p></div>
            <p>昨天熬夜熬得太晚了，以至于一不小心在课堂上睡过去。</p>
            <img src="https://example.com/scene.jpg" />
            <p style="text-align: center">方宇</p>
            <p>他一脸窘迫地站起身，不敢和班主任的目光对视。</p>
          </div>
          <div class="muye-reader-btn"><a href="/reader/0">上一章</a><a href="/reader/2">下一章</a></div>
        </div>
        """
        cleaned_fq = _extract_fanqie_reader_text_from_html(fq_reader_html, chapter_title="第1章 我能在万物中插入“0”")
        self.assertIn("同桌邵明用胳膊肘使劲顶着方宇", cleaned_fq)
        self.assertIn("昨天熬夜熬得太晚了", cleaned_fq)
        self.assertNotIn("本章字数", cleaned_fq)
        self.assertNotIn("更新时间", cleaned_fq)
        self.assertNotIn("上一章", cleaned_fq)
        self.assertNotIn("下一章", cleaned_fq)
        self.assertNotIn("\n方宇\n", f"\n{cleaned_fq}\n")

        # 3. Qidian Vite SSR TOC & chapter prose extraction
        qd_book_html = (
            '<script id="vite-plugin-ssr_pageContext" type="application/json">'
            + json.dumps(
                {
                    "pageProps": {
                        "pageData": {
                            "bookInfo": {"bookId": 103999888},
                            "vs": [
                                {
                                    "vS": 0,
                                    "cs": [
                                        {"id": 771101, "cN": "第一章 渡劫日撞上高考"},
                                        {"id": 771102, "cN": "第二章 考场引雷"},
                                    ],
                                },
                                {
                                    "vS": 1,
                                    "cs": [{"id": 771999, "cN": "第一百章 VIP付费章"}],
                                },
                            ],
                        }
                    }
                },
                ensure_ascii=False,
            )
            + "</script>"
        )
        qd_links = _extract_toc_links(
            BeautifulSoup(qd_book_html, "html.parser"),
            "qidian",
            10,
            raw_html=qd_book_html,
            book_id="103999888",
        )
        self.assertEqual(len(qd_links), 2)
        self.assertEqual(qd_links[0], ("第一章 渡劫日撞上高考", "https://www.qidian.com/chapter/103999888/771101/"))

        # 3b. Qidian new PC DOM (#allCatalog > .catalog-volume > label) must skip VIP volumes & locked chapters
        # and move 作品相关 after free story chapters
        from app.services.trend_deconstruct_service import _extract_toc_entries

        qd_new_pc_html = """
        <div id="allCatalog">
          <div class="catalog-volume">
            <label>作品相关·共2章 免费</label>
            <ul>
              <li><a href="//www.qidian.com/chapter/1035420986/101/">感谢大佬们</a></li>
              <li><a href="//www.qidian.com/chapter/1035420986/102/">百盟感谢</a></li>
            </ul>
          </div>
          <div class="catalog-volume">
            <label>第一卷 灵气微末·共3章 免费</label>
            <ul>
              <li><a href="//www.qidian.com/chapter/1035420986/201/">第一章 落霞村</a></li>
              <li><a href="//www.qidian.com/chapter/1035420986/202/">第二章 鉴中灵光</a></li>
              <li><a href="//www.qidian.com/chapter/1035420986/203/">第三章 锁章测试</a><em class="chapter-locked"></em></li>
            </ul>
          </div>
          <div class="catalog-volume">
            <label>第二卷 筑基问道·共100章 VIP</label>
            <a class="sub-btn">订阅本卷</a>
            <ul>
              <li><a href="//www.qidian.com/chapter/1035420986/301/">第一百章 VIP付费章</a><em class="chapter-locked"></em></li>
            </ul>
          </div>
        </div>
        """
        qd_dom_entries = _extract_toc_entries(
            BeautifulSoup(qd_new_pc_html, "html.parser"),
            "qidian",
            max_count=500,
            raw_html=qd_new_pc_html,
            book_id="1035420986",
            prioritize_story=True,
        )
        self.assertEqual(len(qd_dom_entries), 4)
        self.assertEqual(qd_dom_entries[0]["title"], "第一章 落霞村")
        self.assertEqual(qd_dom_entries[0]["volume"], "第一卷 灵气微末")
        self.assertFalse(qd_dom_entries[0]["is_related"])
        self.assertEqual(qd_dom_entries[2]["title"], "感谢大佬们")
        self.assertTrue(qd_dom_entries[2]["is_related"])
        self.assertFalse(any("VIP" in e["title"] or "锁章测试" in e["title"] for e in qd_dom_entries))

        qd_ch_html = (
            '<script id="vite-plugin-ssr_pageContext" type="application/json">'
            + json.dumps(
                {
                    "pageProps": {
                        "pageData": {
                            "chapterInfo": {
                                "content": "<p>\u3000\u3000考场铃声响起，天空骤然汇聚起漆黑劫云。<p>\u3000\u3000监考老师抬头看了一眼窗外，脸色瞬间僵住。<p>\u3000\u3000主角面不改色地放下黑色签字笔，指尖掐出一道引雷诀。"
                            }
                        }
                    }
                },
                ensure_ascii=False,
            )
            + "</script>"
        )
        qd_prose = _extract_qidian_reader_text_from_html(qd_ch_html, chapter_title="第一章 渡劫日撞上高考")
        qd_paras = [p for p in qd_prose.split("\n\n") if p.strip()]
        self.assertEqual(len(qd_paras), 3)
        self.assertEqual(qd_prose.count("考场铃声响起"), 1)
        self.assertEqual(qd_prose.count("指尖掐出一道引雷诀"), 1)

    def test_independent_toc_on_demand_single_chapter_and_all_free_fetch(self):
        import asyncio
        from unittest.mock import AsyncMock, patch
        from app.services import trend_deconstruct_service as tds

        tds._TOC_MEMORY_CACHE.clear()

        related_cs = [{"id": 9000 + i, "cN": f"感谢大佬们{i}"} for i in range(1, 23)]
        story_cs = [{"id": 10000 + i, "cN": f"第{i}章 青玄问道{i}"} for i in range(1, 41)]
        vip_cs = [{"id": 20000 + i, "cN": f"第{40 + i}章 VIP订阅章"} for i in range(1, 6)]

        book_html = (
            '<script id="vite-plugin-ssr_pageContext" type="application/json">'
            + json.dumps(
                {
                    "pageProps": {
                        "pageData": {
                            "bookInfo": {"bookId": 1036010291},
                            "vs": [
                                {"vS": 0, "vN": "作品相关", "cs": related_cs},
                                {"vS": 0, "vN": "溪里青玄", "cs": story_cs},
                                {"vS": 1, "vN": "VIP正文卷", "cs": vip_cs},
                            ],
                        }
                    }
                },
                ensure_ascii=False,
            )
            + "</script>"
        )

        fetched_urls = []

        async def _fake_fetch(url: str, method: str = "GET", extra_headers=None):
            fetched_urls.append(url)
            if "/book/" in url:
                return {"status_code": 200, "body": book_html}
            cid = url.rstrip("/").split("/")[-1]
            body_html = (
                '<script id="vite-plugin-ssr_pageContext" type="application/json">'
                + json.dumps(
                    {
                        "pageProps": {
                            "pageData": {
                                "chapterInfo": {
                                    "content": (
                                        f"<p>\u3000\u3000章节编号{cid}正文第一段，大黎山烟雨朦胧，青灰铜镜沉在眉尺河底。"
                                        f"<p>\u3000\u3000陆江仙催动灵气，水流悄然分开，露出斑驳古纹。"
                                        f"<p>\u3000\u3000岸边村落鸡鸣初起，一段仙族兴衰由此拉开序幕。"
                                    )
                                }
                            }
                        }
                    },
                    ensure_ascii=False,
                )
                + "</script>"
            )
            return {"status_code": 200, "body": body_html}

        # Seed a legacy stale cache where '作品相关' wrongly occupied chapter_num=1
        tds._save_deconstruct_chapters(
            "qidian:1036010291",
            0,
            [{"chapter_num": 1, "title": "感谢大佬们1", "content": "旧缓存里的致谢单章内容" * 10}],
            "online_free_chapters",
            replace_all=True,
        )

        with patch.object(tds, "sanitized_fetch", new=AsyncMock(side_effect=_fake_fetch)), patch.object(
            tds, "find_local_browser", return_value=None
        ):
            # 1. Independent TOC renders all 40 free story chapters + 22 related chapters with only 1 book-page fetch
            toc_res = asyncio.run(
                tds.get_book_toc(
                    platform="qidian",
                    book_id="1036010291",
                    book_url="https://www.qidian.com/book/1036010291/",
                    title="玄鉴仙族",
                    author="季越人",
                )
            )
            self.assertEqual(len(fetched_urls), 1)
            self.assertEqual(toc_res["total_free_chapters"], 40)
            self.assertEqual(toc_res["related_chapters_count"], 22)
            self.assertEqual(toc_res["total_toc_chapters"], 62)
            self.assertEqual(toc_res["toc"][0]["title"], "第1章 青玄问道1")
            self.assertEqual(toc_res["toc"][0]["volume"], "溪里青玄")
            self.assertFalse(toc_res["toc"][0]["is_related"])
            # Legacy stale cache slot 1 ('感谢大佬们1') must NOT be falsely marked cached for '第1章 青玄问道1'
            self.assertFalse(toc_res["toc"][0]["cached"])
            self.assertTrue(toc_res["toc"][40]["is_related"])
            self.assertEqual(toc_res["toc"][40]["volume"], "作品相关")

            # 2. On-demand single chapter fetch (chapter 35 > old 30 limit) fetches ONLY 1 chapter URL
            ch35_res = asyncio.run(
                tds.get_or_fetch_single_book_chapter(
                    platform="qidian",
                    book_id="1036010291",
                    book_url="https://www.qidian.com/book/1036010291/",
                    title="玄鉴仙族",
                    chapter_num=35,
                )
            )
            self.assertEqual(ch35_res["chapter"]["chapter_num"], 35)
            self.assertIn("章节编号10035", ch35_res["chapter"]["content"])
            self.assertEqual(len(fetched_urls), 2)

            # Second read of chapter 35 must hit SQLite cache (0 extra network calls)
            ch35_cached = asyncio.run(
                tds.get_or_fetch_single_book_chapter(
                    platform="qidian",
                    book_id="1036010291",
                    book_url="https://www.qidian.com/book/1036010291/",
                    title="玄鉴仙族",
                    chapter_num=35,
                )
            )
            self.assertEqual(len(fetched_urls), 2)
            self.assertEqual(ch35_cached["chapter"]["title"], "第35章 青玄问道35")

            # 3. all_free=True fetches ALL 40 free story chapters (skipping already-cached ch35, healing stale ch1)
            all_res = asyncio.run(
                tds.get_or_fetch_book_chapters(
                    platform="qidian",
                    book_id="1036010291",
                    book_url="https://www.qidian.com/book/1036010291/",
                    title="玄鉴仙族",
                    chapter_count=0,
                    all_free=True,
                )
            )
            self.assertTrue(all_res["all_free"])
            self.assertEqual(all_res["chapters_count"], 40)
            self.assertEqual(all_res["chapters"][0]["title"], "第1章 青玄问道1")
            self.assertEqual(all_res["chapters"][39]["title"], "第40章 青玄问道40")
            # 1 book page + 1 single ch35 + 39 remaining story chapters = 41 total fetches (ch35 not re-fetched!)
            self.assertEqual(len(fetched_urls), 41)

            # 4. Related volume chapter (chapter_num=41) remains readable on demand when user clicks it
            rel_res = asyncio.run(
                tds.get_or_fetch_single_book_chapter(
                    platform="qidian",
                    book_id="1036010291",
                    book_url="https://www.qidian.com/book/1036010291/",
                    title="玄鉴仙族",
                    chapter_num=41,
                )
            )
            self.assertEqual(rel_res["chapter"]["chapter_num"], 41)
            self.assertIn("章节编号9001", rel_res["chapter"]["content"])

    def test_headless_browser_daemon_process_tree_cleanup_and_cooldown(self):
        from unittest.mock import MagicMock, patch
        from app.services import browser_fetch_service as bfs

        daemon = bfs._PersistentBrowserDaemon()
        killed_calls = []

        class _FakeJob:
            def __init__(self):
                self.assigned = []
                self.closed = False
                self.active = True

            def assign_process(self, proc):
                self.assigned.append(proc.pid)
                return True

            def terminate_and_close(self):
                self.closed = True
                self.active = False

        class _FakeProc:
            def __init__(self, pid):
                self.pid = pid
                self._returncode = None

            def poll(self):
                return self._returncode

            def wait(self, timeout=None):
                self._returncode = 0
                return 0

        fake_jobs = []
        created_procs = []
        spawned_cmds = []

        def _fake_popen(*args, **kwargs):
            if args:
                spawned_cmds.append(list(args[0]))
            p = _FakeProc(50000 + len(created_procs))
            created_procs.append(p)
            return p

        def _fake_job_factory():
            j = _FakeJob()
            fake_jobs.append(j)
            return j

        def _fake_kill(proc, job=None, port=0):
            killed_calls.append((getattr(proc, "pid", None), job, port))
            if job is not None:
                job.terminate_and_close()
            if proc is not None:
                proc._returncode = 1

        # 1. Successful start assigns process to WinJobObject, reuses the SINGLE daemon, and shuts down cleanly
        with patch.object(bfs.subprocess, "Popen", side_effect=_fake_popen), patch.object(
            bfs, "_WinJobObject", side_effect=_fake_job_factory
        ), patch.object(bfs, "_cdp_local_request", return_value=(200, {"Browser": "Edge"})), patch.object(
            bfs, "_kill_process_tree", side_effect=_fake_kill
        ):
            p1 = daemon.ensure_started("C:/fake/msedge.exe")
            p2 = daemon.ensure_started("C:/fake/msedge.exe")
            self.assertEqual(p1, p2)
            self.assertEqual(len(created_procs), 1)
            self.assertEqual(len(fake_jobs), 1)
            self.assertEqual(fake_jobs[0].assigned, [50000])
            self.assertTrue(
                any("msWindowTabManagerPublic" in arg and "msWindowTabManager" in arg for arg in spawned_cmds[0]),
                f"Expected Edge Alt+Tab WindowTabManager to be disabled in launch args: {spawned_cmds[0]}",
            )
            profile_path = daemon._profile_dir
            self.assertTrue(profile_path and Path(profile_path).exists())

            daemon.shutdown()
            self.assertEqual(len(killed_calls), 1)
            self.assertTrue(fake_jobs[0].closed)
            self.assertFalse(Path(profile_path).exists())

        # 2. Failed starts trigger process-tree kill & enter CDP cooldown after 2 failures (no leak storm)
        daemon2 = bfs._PersistentBrowserDaemon()
        fail_procs = []

        def _fail_popen(*args, **kwargs):
            p = _FakeProc(60000 + len(fail_procs))
            p._returncode = 1  # Simulate immediate exit / launcher handoff failure
            fail_procs.append(p)
            return p

        with patch.object(bfs.subprocess, "Popen", side_effect=_fail_popen), patch.object(
            bfs, "_WinJobObject", side_effect=_fake_job_factory
        ), patch.object(bfs, "_cdp_local_request", side_effect=OSError("refused")), patch.object(
            bfs, "_kill_process_tree", side_effect=_fake_kill
        ), patch.object(bfs.time, "sleep", return_value=None):
            # Force fast timeout by shortening perf_counter progression
            t_state = {"v": 0.0}

            def _fast_pc():
                t_state["v"] += 3.0
                return t_state["v"]

            with patch.object(bfs.time, "perf_counter", side_effect=_fast_pc):
                with self.assertRaises(RuntimeError):
                    daemon2.ensure_started("C:/fake/msedge.exe")
                with self.assertRaises(RuntimeError):
                    daemon2.ensure_started("C:/fake/msedge.exe")
                # 3rd call must short-circuit via cooldown without spawning a 3rd msedge.exe!
                with self.assertRaises(RuntimeError) as ctx:
                    daemon2.ensure_started("C:/fake/msedge.exe")
                self.assertIn("冷却期", str(ctx.exception))
                self.assertEqual(len(fail_procs), 2)

        # 3. warmup_browser_daemon must not raise NameError (Path imported properly)
        with patch.object(bfs, "find_local_browser", return_value="C:/fake/msedge.exe"), patch.object(
            bfs._DAEMON, "ensure_started", return_value=19222
        ):
            self.assertTrue(bfs.warmup_browser_daemon())

    def test_rate_limit_and_background_enrich_never_trigger_browser_and_tasks_cancel_cleanly(self):
        import asyncio
        from unittest.mock import AsyncMock, patch
        from app.services import outbound_service as obs
        from app.services import rank_crawler_service as rcs
        from app.services import task_manager as tm
        from app.services import trend_deconstruct_service as tds

        rcs._BOOK_DETAIL_CACHE.clear()
        rcs._DOMAIN_COOKIE_CACHE.clear()

        browser_mock = AsyncMock(return_value={"body": "<html></html>", "cookie_header": ""})

        # 1. Background book detail enrichment (allow_browser=False) must NEVER invoke browser_dump_dom
        with patch.object(rcs, "find_local_browser", return_value="C:/fake/msedge.exe"), patch.object(
            rcs, "browser_dump_dom", new=browser_mock
        ), patch.object(rcs, "sanitized_fetch", new=AsyncMock(return_value={"status_code": 202, "body": ""})):
            res = asyncio.run(
                rcs.fetch_book_detail_smart(
                    book_url="https://www.qidian.com/book/1036010291/",
                    platform="qidian",
                    book_id="1036010291",
                    allow_browser=False,
                )
            )
            self.assertEqual(res, {})
            self.assertEqual(browser_mock.await_count, 0)

        # 2. Local RateLimitExceededError in chapter fetch must NOT fall back to headless browser
        with patch.object(tds, "sanitized_fetch", new=AsyncMock(side_effect=obs.RateLimitExceededError("limit"))), patch.object(
            tds, "browser_dump_dom", new=browser_mock
        ), patch.object(tds.asyncio, "sleep", new=AsyncMock(return_value=None)):
            ch = asyncio.run(
                tds._fetch_single_online_chapter(
                    platform="qidian",
                    target_url="https://www.qidian.com/book/1036010291/",
                    entry={"chapter_num": 1, "title": "第一章", "url": "https://www.qidian.com/chapter/1036010291/1/"},
                    has_browser=True,
                    sem=asyncio.Semaphore(1),
                    cdp_sem=asyncio.Semaphore(1),
                    cookie_box={"cookie": "a=1"},
                )
            )
            self.assertIsNone(ch)
            self.assertEqual(browser_mock.await_count, 0)

        # 3. Tracked background tasks cancel cleanly on shutdown with zero leaked task references
        async def _verify_task_cancellation():
            started = asyncio.Event()

            async def _sleeper():
                started.set()
                await asyncio.sleep(60)

            t = tm.track_background_task(_sleeper(), name="test_sleeper")
            await started.wait()
            self.assertIn(t, tm._ACTIVE_ASYNC_TASKS)
            cancelled_n = await tm.cancel_all_background_tasks(timeout_sec=1.0)
            self.assertGreaterEqual(cancelled_n, 1)
            self.assertTrue(t.cancelled() or t.done())
            self.assertNotIn(t, tm._ACTIVE_ASYNC_TASKS)

        asyncio.run(_verify_task_cancellation())

    def test_reader_comments_reviews_poison_audit_and_exemplar_heat_weighting(self):
        import asyncio
        from unittest.mock import AsyncMock, patch
        from app.services import comment_crawler_service as ccs
        from app.services.fanqie_font_decoder import CODE_ST, _LIST_CHARSET
        from app.services.memory_service import load_benchmark_exemplars, load_benchmark_pacing_guide

        def _encode_pua(plain: str) -> str:
            idx_map = {ch: CODE_ST + i for i, ch in enumerate(_LIST_CHARSET) if ch != "?"}
            return "".join(chr(idx_map[c]) if c in idx_map else c for c in plain)

        # 1. Qidian chapter paragraph summary + hot segment comments fetch, sentiment classification & SQLite caching
        book_key = "qidian:1036010291"
        summary_json = json.dumps(
            {
                "code": 0,
                "data": {
                    "list": [
                        {"segmentId": 1, "reviewNum": 42},
                        {"segmentId": 2, "reviewNum": 18},
                        {"segmentId": 3, "reviewNum": 1},
                    ]
                },
            },
            ensure_ascii=False,
        )
        seg1_json = json.dumps(
            {
                "code": 0,
                "data": {
                    "list": [
                        {"reviewId": "r1", "nickName": "老书虫A", "content": "这段反转太绝了，封神名场面，代入感拉满！", "likeCount": 120},
                        {"reviewId": "r2", "nickName": "书友B", "content": "好文笔，伏笔太精彩了！", "likeCount": 45},
                    ]
                },
            },
            ensure_ascii=False,
        )
        seg2_json = json.dumps(
            {
                "code": 0,
                "data": {
                    "list": [
                        {"reviewId": "r3", "nickName": "毒点雷达", "content": "这里逻辑硬伤太明显，前面刚说灵力耗尽怎么又强行放大招，降智劝退！", "likeCount": 88},
                    ]
                },
            },
            ensure_ascii=False,
        )
        seg3_json = json.dumps(
            {
                "code": 0,
                "data": {
                    "list": [
                        {"reviewId": "r4", "nickName": "路人C", "content": "签个到继续看下一段。", "likeCount": 3},
                    ]
                },
            },
            ensure_ascii=False,
        )

        called_urls = []

        async def _fake_qidian_fetch(url: str, method: str = "GET", extra_headers=None):
            called_urls.append(url)
            if "reviewSummary" in url:
                return {"status_code": 200, "body": summary_json}
            if "segmentId=1" in url:
                return {"status_code": 200, "body": seg1_json}
            if "segmentId=2" in url:
                return {"status_code": 200, "body": seg2_json}
            if "segmentId=3" in url:
                return {"status_code": 200, "body": seg3_json}
            return {"status_code": 404, "body": ""}

        with patch.object(ccs, "sanitized_fetch", new=AsyncMock(side_effect=_fake_qidian_fetch)):
            ch_res = asyncio.run(
                ccs.get_or_fetch_chapter_comments(
                    platform="qidian",
                    book_id="1036010291",
                    book_url="https://www.qidian.com/book/1036010291/",
                    book_key=book_key,
                    chapter_num=1,
                    chapter_id="778899",
                    top_hot_paras=2,
                )
            )
            self.assertTrue(ch_res["supported"])
            self.assertEqual(ch_res["total_comments"], 61)
            by_idx = {p["para_index"]: p for p in ch_res["paragraphs"]}
            self.assertEqual(by_idx[0]["sentiment"], "highlight")
            self.assertEqual(by_idx[1]["sentiment"], "plot_hole")
            self.assertEqual(len(by_idx[2]["top_comments"]), 0)  # Below hot threshold -> lazy on demand

            # Second call hits SQLite cache (0 extra HTTP calls)
            prev_calls = len(called_urls)
            cached_res = asyncio.run(
                ccs.get_or_fetch_chapter_comments(
                    platform="qidian",
                    book_id="1036010291",
                    book_url="https://www.qidian.com/book/1036010291/",
                    book_key=book_key,
                    chapter_num=1,
                    chapter_id="778899",
                )
            )
            self.assertEqual(len(called_urls), prev_calls)
            self.assertEqual(cached_res["total_comments"], 61)

            # On-demand click on paragraph 3 (para_index=2) fetches ONLY segmentId=3
            p3 = asyncio.run(
                ccs.get_or_fetch_single_paragraph_comments(
                    platform="qidian",
                    book_id="1036010291",
                    book_url="https://www.qidian.com/book/1036010291/",
                    book_key=book_key,
                    chapter_num=1,
                    para_index=2,
                    segment_id=3,
                    chapter_id="778899",
                )
            )
            self.assertEqual(len(p3["top_comments"]), 1)
            self.assertIn("签个到", p3["top_comments"][0]["content"])

        # 2. Fanqie PUA-obfuscated book reviews decode cleanly and separate positive vs negative reviews
        pos_plain = "节奏太爽了，反转封神，根本停不下来！"
        neg_plain = "后面战力崩坏，主角降智圣母，逻辑硬伤直接劝退弃书。"
        fq_reviews_payload = json.dumps(
            {
                "data": {
                    "comment_list": [
                        {
                            "comment_id": "fq1",
                            "user_info": {"user_name": "番茄老读者"},
                            "content": {"text": _encode_pua(pos_plain)},
                            "digg_count": 260,
                            "score": 10,
                        },
                        {
                            "comment_id": "fq2",
                            "user_info": {"user_name": "差评避雷针"},
                            "content": {"text": _encode_pua(neg_plain)},
                            "digg_count": 95,
                            "score": 2,
                        },
                    ]
                }
            },
            ensure_ascii=False,
        )
        with patch.object(
            ccs,
            "sanitized_fetch",
            new=AsyncMock(return_value={"status_code": 200, "body": fq_reviews_payload}),
        ):
            fq_res = asyncio.run(
                ccs.get_or_fetch_book_reviews(
                    platform="fanqie",
                    book_id="750000123456",
                    book_url="https://fanqienovel.com/page/750000123456",
                    title="测试番茄爆款",
                    book_key="fanqie:750000123456",
                    force_refresh=True,
                )
            )
            self.assertEqual(fq_res["total_count"], 2)
            self.assertEqual(fq_res["positive_count"], 1)
            self.assertEqual(fq_res["negative_count"], 1)
            self.assertIn("反转封神", fq_res["top_positive"][0]["content"])
            self.assertIn("劝退弃书", fq_res["top_negative"][0]["content"])

        # 3. Exemplar reader-heat annotation, heat-weighted recall & poison avoidance injection into writer guide
        ch_body = (
            "陆江仙指尖轻叩青灰铜镜，河水骤然向两侧分流，露出沉寂百年的古阵铭文。\n\n"
            "他明明灵力耗尽却忽然凭空劈出一道惊雷，令在场长老愕然失声。\n\n"
            "夜风拂过苇荡，远村传来一声低沉鸡鸣。"
        )
        heat_pos, verdict_pos, is_hole_pos = ccs.annotate_exemplar_with_reader_heat(
            book_key, 1, "陆江仙指尖轻叩青灰铜镜，河水骤然向两侧分流，露出沉寂百年的古阵铭文。", ch_body
        )
        heat_neg, verdict_neg, is_hole_neg = ccs.annotate_exemplar_with_reader_heat(
            book_key, 1, "他明明灵力耗尽却忽然凭空劈出一道惊雷，令在场长老愕然失声。", ch_body
        )
        self.assertEqual(heat_pos, 42)
        self.assertFalse(is_hole_pos)
        self.assertIn("读者实测高光", verdict_pos)
        self.assertLess(heat_neg, 0)
        self.assertTrue(is_hole_neg)
        self.assertIn("读者吐槽雷区", verdict_neg)

        now = "2026-12-17T07:00:00"
        rep_json = json.dumps(
            {
                "summary_verdict": "开篇意象极强",
                "reader_feedback_audit": {
                    "poison_points": [
                        {
                            "location": "第1章",
                            "issue": "灵力耗尽仍强行放大招",
                            "avoidance_rule": "绝不允许蓝量归零后无代价爆发，必须提前埋设底牌消耗。",
                        }
                    ]
                },
            },
            ensure_ascii=False,
        )
        with database.db_session() as conn:
            rid = conn.execute(
                """
                INSERT INTO book_deconstruct_reports (book_key, platform, title, chapters_analyzed, report_json, created_at, updated_at)
                VALUES (?, 'qidian', '玄鉴测试', 3, ?, ?, ?)
                """,
                ("qidian:heat_test", rep_json, now, now),
            ).lastrowid
            conn.execute(
                """
                INSERT INTO deconstruct_exemplars (report_id, book_title, chapter_num, scene_type, pattern_tag, technique_note, excerpt, reader_heat, reader_verdict, created_at)
                VALUES (?, '玄鉴测试', 1, 'battle', '普通打斗', '常规写法', '普通打斗范本段落。', 0, '', ?),
                       (?, '玄鉴测试', 1, 'battle', '神反转', '意象压迫', '青灰铜镜河水分流高光段落。', 42, '读者实测高光 · 42条段评', ?)
                """,
                (rid, now, rid, now),
            )

        ranked_ex = load_benchmark_exemplars(rid, scene_type="battle", limit=1)
        self.assertEqual(len(ranked_ex), 1)
        self.assertIn("青灰铜镜河水分流高光段落", ranked_ex[0]["content"])
        self.assertIn("读者实测高光", ranked_ex[0]["content"])
        self.assertEqual(ranked_ex[0]["reader_heat"], 42)

        guide = load_benchmark_pacing_guide(rid)
        self.assertIn("读者实测避坑", guide)
        self.assertIn("绝不允许蓝量归零后无代价爆发", guide)

        # 4. Export filename format strictly follows 小说名-作家名-N章.<ext> & Qidian paginated comments return has_more
        from app.routers.trends import _build_export_filename

        self.assertEqual(
            _build_export_filename("请勿高考时渡劫", "最白的乌鸦", 75, "txt"),
            "请勿高考时渡劫-最白的乌鸦-75章.txt",
        )
        self.assertEqual(
            _build_export_filename("测试:书名/A", "", 12, "md"),
            "测试_书名_A-未知作者-12章.md",
        )

        page2_json = json.dumps(
            {
                "code": 0,
                "data": {
                    "total": 493,
                    "isEnd": False,
                    "list": [
                        {"reviewId": f"p2_{i}", "nickName": f"书友{i}", "content": f"第2页高赞评论内容{i}", "likeCount": 50 - i}
                        for i in range(20)
                    ],
                },
            },
            ensure_ascii=False,
        )
        with patch.object(
            ccs,
            "sanitized_fetch",
            new=AsyncMock(return_value={"status_code": 200, "body": page2_json}),
        ):
            p2 = asyncio.run(
                ccs.get_or_fetch_single_paragraph_comments(
                    platform="qidian",
                    book_id="1036010291",
                    book_url="https://www.qidian.com/book/1036010291/",
                    book_key=book_key,
                    chapter_num=1,
                    para_index=0,
                    segment_id=1,
                    chapter_id="778899",
                    page=2,
                    page_size=20,
                    sort="latest",
                )
            )
            self.assertEqual(p2["page"], 2)
            self.assertEqual(p2["sort"], "latest")
            self.assertTrue(p2["has_more"])
            self.assertEqual(len(p2["top_comments"]), 20)

        # 5. Fanqie UGC v1 nested `data.comment` + `common.text` schema & TXT+Reviews bundled export
        ugc_v1_payload = json.dumps(
            {
                "code": 0,
                "data": {
                    "comment": [
                        {
                            "comment_id": "ugc_1",
                            "common": {
                                "text": _encode_pua("设定新颖，开局漫剧直播太有趣了，追读停不下来！"),
                                "digg_count": 318,
                                "score": 9.6,
                                "user_info": {"user_name": "漫剧狂粉"},
                            },
                        },
                        {
                            "comment_id": "ugc_2",
                            "common": {
                                "content": {"text": _encode_pua("前期节奏有点慢，反派降智明显，希望后面拉起来。")},
                                "digg_count": 42,
                                "score": 4.0,
                                "user_info": {"user_name": "严苛书虫"},
                            },
                        },
                    ]
                },
            },
            ensure_ascii=False,
        )
        parsed_ugc = ccs.parse_fanqie_book_reviews_payload(ugc_v1_payload, limit=20)
        self.assertEqual(len(parsed_ugc), 2)
        self.assertEqual(parsed_ugc[0]["author"], "漫剧狂粉")
        self.assertIn("追读停不下来", parsed_ugc[0]["content"])
        self.assertEqual(parsed_ugc[0]["sentiment"], "positive")
        self.assertEqual(parsed_ugc[1]["sentiment"], "negative")

        from app.services.trend_deconstruct_service import (
            build_chapters_download_text,
            start_retry_book_report_task,
        )

        self.assertEqual(
            _build_export_filename("请勿高考时渡劫", "最白的乌鸦", 75, "txt", include_reviews=True),
            "请勿高考时渡劫-最白的乌鸦-75章-含书评.txt",
        )
        # Verify 10-point negated-negative praise is classified as positive (not negative)
        self.assertEqual(
            ccs.classify_reader_comment("节奏最不拖沓，描写最不敷衍，熬夜追读根本停不下来！", rating=10.0),
            "positive",
        )
        bundled_txt = build_chapters_download_text(
            title="请勿高考时渡劫",
            author="最白的乌鸦",
            category="都市",
            book_url="https://www.qidian.com/book/1036010291/",
            stats_text="连载中",
            chapters=[
                {
                    "chapter_num": 1,
                    "title": "第一章 同桌说她穿越了",
                    "content": "周游美好的一天是从早上结束的。\n\n今天是暑假最后一天。",
                }
            ],
            fmt="txt",
            book_reviews=parsed_ugc,
            para_comments_by_ch={
                1: [
                    {
                        "para_index": 0,
                        "comment_count": 493,
                        "sentiment": "highlight",
                        "top_comments": [{"author": "心期六", "likes": 2515, "content": "[fn=32]三刷了，原来伏笔这么早就埋下了"}],
                    },
                    {
                        "para_index": 1,
                        "comment_count": 252,
                        "sentiment": "highlight",
                        "top_comments": [],
                    },
                ]
            },
            include_reviews=True,
        )
        self.assertIn("【读者书评与口碑精选】", bundled_txt)
        self.assertIn("漫剧狂粉", bundled_txt)
        self.assertIn("严苛书虫", bundled_txt)
        self.assertIn("── 本章热门段评精选 ──", bundled_txt)
        self.assertIn("心期六(赞2515)：三刷了，原来伏笔这么早就埋下了", bundled_txt)
        self.assertNotIn("[fn=32]", bundled_txt)
        # Empty-shell paragraph row (no top_comments) must NOT be emitted
        self.assertNotIn("252条段评", bundled_txt)

        # 5b. Verify global toggle `reviews_in_ai_enabled` suppresses AI prompt injection without blocking export
        from app.services import llm_service as ls
        from app.services.memory_service import load_benchmark_exemplars, load_benchmark_pacing_guide

        with database.db_session() as conn:
            bm_rid = conn.execute(
                """
                INSERT INTO book_deconstruct_reports (
                    book_key, platform, book_id, title, chapters_analyzed, report_json, status, created_at, updated_at
                )
                VALUES (?, 'qidian', 'bm_toggle_1', '开关测试标杆书', 3, ?, 'done', ?, ?)
                """,
                (
                    "qidian:bm_toggle_1",
                    json.dumps(
                        {
                            "pacing_and_expectation": {"climax_cycle": "每2章一小爽"},
                            "reader_feedback_audit": {
                                "poison_points": [{"issue": "反派降智", "avoidance_rule": "反派必须有合理动机"}]
                            },
                        },
                        ensure_ascii=False,
                    ),
                    now,
                    now,
                ),
            ).lastrowid
            conn.execute(
                """
                INSERT INTO deconstruct_exemplars (
                    report_id, book_title, chapter_num, scene_type, pattern_tag, technique_note,
                    excerpt, reader_heat, reader_verdict, created_at
                )
                VALUES (?, '开关测试标杆书', 1, 'battle', '反杀', '短句加速', '剑光如雪。', 320, '读者盛赞爽感拉满', ?)
                """,
                (bm_rid, now),
            )
            conn.execute(
                "INSERT INTO settings (key, value) VALUES ('reviews_in_ai_enabled', 'false') "
                "ON CONFLICT(key) DO UPDATE SET value = 'false'"
            )
        ls.invalidate_settings_cache()
        try:
            self.assertFalse(ls.is_reviews_in_ai_enabled())
            guide_off = load_benchmark_pacing_guide(bm_rid)
            self.assertIn("每2章一小爽", guide_off)
            self.assertNotIn("读者实测避坑", guide_off)
            ex_off = load_benchmark_exemplars(bm_rid, limit=2)
            self.assertEqual(len(ex_off), 1)
            self.assertNotIn("读者实测：", ex_off[0]["content"])

            with database.db_session() as conn:
                conn.execute(
                    "INSERT INTO settings (key, value) VALUES ('reviews_in_ai_enabled', 'true') "
                    "ON CONFLICT(key) DO UPDATE SET value = 'true'"
                )
            ls.invalidate_settings_cache()
            self.assertTrue(ls.is_reviews_in_ai_enabled())
            guide_on = load_benchmark_pacing_guide(bm_rid)
            self.assertIn("读者实测避坑", guide_on)
            ex_on = load_benchmark_exemplars(bm_rid, limit=2)
            self.assertIn("读者实测：", ex_on[0]["content"])
        finally:
            ls.invalidate_settings_cache()

        # 6. Retry failed book deconstruct report in-place without deleting or needing an active rank_item
        from app.services import trend_deconstruct_service as tds

        with database.db_session() as conn:
            err_rid = conn.execute(
                """
                INSERT INTO book_deconstruct_reports (
                    book_key, platform, book_id, book_url, title, author, category,
                    synopsis, chapters_analyzed, status, progress, progress_detail, error_msg, created_at, updated_at
                )
                VALUES (
                    'fanqie:retry_test_999', 'fanqie', '999', 'https://fanqienovel.com/page/999',
                    '失败重试测试书', '测试作者', '都市高武', '测试简介', 0, 'error', 0,
                    '拆解《失败重试测试书》前 5 章失败', 'timeout', ?, ?
                )
                """,
                (now, now),
            ).lastrowid

        scheduled_coros = []

        def _capture_task(coro, name=""):
            scheduled_coros.append(name)
            coro.close()
            return None

        with patch.object(tds, "tm_track_background_task", side_effect=_capture_task):
            retry_res = start_retry_book_report_task(err_rid)

        self.assertEqual(retry_res["report_id"], err_rid)
        self.assertEqual(retry_res["status"], "running")
        self.assertEqual(retry_res["chapter_count"], 5)
        self.assertIn(f"deconstruct_retry:{err_rid}", scheduled_coros)
        refreshed_rep = tds.get_book_report(err_rid)
        self.assertEqual(refreshed_rep["status"], "running")
        self.assertEqual(refreshed_rep["error_msg"], "")

        # 7. Background rate-limited export comments prefetch task registration
        from app.routers.trends import (
            PrefetchExportCommentsRequest,
            _start_export_comments_prefetch_task,
        )
        from app.services import task_manager as tm

        prefetch_coros = []

        def _capture_prefetch(coro, name=""):
            prefetch_coros.append(name)
            coro.close()
            return None

        with patch.object(tm, "track_background_task", side_effect=_capture_prefetch):
            pf_res = _start_export_comments_prefetch_task(
                kind="report",
                target_id=err_rid,
                platform="qidian",
                book_id="1010868264",
                book_url="https://www.qidian.com/book/1010868264/",
                title="诡秘之主",
                author="爱潜水的乌贼",
                category="玄幻",
                stats_text="",
                rag_book_id=0,
                report_id=err_rid,
                payload=PrefetchExportCommentsRequest(
                    format="txt",
                    chapter_count=0,
                    all_free=True,
                    comment_scope="all",
                    top_hot_paras=3,
                ),
            )
        self.assertEqual(pf_res["status"], "running")
        self.assertTrue(any(n.startswith("export_comments_prefetch:") for n in prefetch_coros))
        pf_task = tm.get_task(pf_res["task_id"])
        self.assertIsNotNone(pf_task)
        self.assertEqual(pf_task["task_type"], "export_comments_prefetch")
        self.assertIn("全部章节段评", pf_task["title"])

    def test_multivariate_pricing_thinking_routing_and_cloud_sync_helpers(self):
        from app.services.cloud_sync_service import (
            _is_cloud_object_missing_error,
            is_auto_cloud_sync_enabled,
            is_object_storage_configured,
        )
        from app.services.llm_service import (
            DEFAULT_LLM_PRICING_RULES,
            _is_reasoning_model,
            _record_llm_usage,
            _resolve_thinking_control,
            clear_llm_metrics,
            evaluate_call_cost_rmb,
            get_llm_metrics_summary,
            load_llm_pricing_rules,
            reset_llm_pricing_rules,
            save_llm_pricing_rules,
        )

        # 1. DeepSeek peak vs off-peak (workday 10:30 peak vs workday 21:00 & weekend off-peak 50%)
        peak_c, peak_cs, peak_op, peak_m, peak_badge = evaluate_call_cost_rmb(
            model="deepseek-flash",
            prompt_tokens=1_000_000,
            cached_tokens=500_000,
            cache_creation_tokens=0,
            completion_tokens=1_000_000,
            reasoning_tokens=0,
            created_at="2026-12-24T10:30:00",  # Thursday peak
            rules=DEFAULT_LLM_PRICING_RULES,
        )
        self.assertTrue(peak_m)
        # 0.5M * 2.0 + 0.5M * 0.04 + 1M * 8.0 = 9.02
        self.assertAlmostEqual(peak_c, 9.02, places=4)
        self.assertAlmostEqual(peak_cs, 0.98, places=4)
        self.assertAlmostEqual(peak_op, 0.0, places=4)
        self.assertIn("高峰时段", peak_badge)

        off_c, off_cs, off_op, off_m, off_badge = evaluate_call_cost_rmb(
            model="deepseek-flash",
            prompt_tokens=1_000_000,
            cached_tokens=500_000,
            cache_creation_tokens=0,
            completion_tokens=1_000_000,
            reasoning_tokens=0,
            created_at="2026-12-24T21:00:00",  # Thursday off-peak
            rules=DEFAULT_LLM_PRICING_RULES,
        )
        self.assertTrue(off_m)
        # 0.5M * 1.0 + 0.5M * 0.02 + 1M * 4.0 = 4.51
        self.assertAlmostEqual(off_c, 4.51, places=4)
        self.assertAlmostEqual(off_cs, 0.49, places=4)
        self.assertAlmostEqual(off_op, 4.51, places=4)
        self.assertIn("空闲时段", off_badge)

        # Weekend daytime is also off-peak
        wknd_c, _, wknd_op, _, wknd_badge = evaluate_call_cost_rmb(
            model="deepseek-v4-pro",
            prompt_tokens=1_000_000,
            cached_tokens=0,
            cache_creation_tokens=0,
            completion_tokens=1_000_000,
            reasoning_tokens=0,
            created_at="2026-12-26T10:00:00",  # Saturday
            rules=DEFAULT_LLM_PRICING_RULES,
        )
        # Off-peak: 4.5 + 13.5 = 18.0 (peak would be 9 + 27 = 36.0)
        self.assertAlmostEqual(wknd_c, 18.0, places=4)
        self.assertAlmostEqual(wknd_op, 18.0, places=4)
        self.assertIn("空闲时段", wknd_badge)

        # 2. Qwen-Flash context-length tiers (<=128K vs 128K-256K vs 256K-1M) + cache creation
        q_small_c, _, _, _, q_small_badge = evaluate_call_cost_rmb(
            model="qwen-flash",
            prompt_tokens=50_000,
            cached_tokens=0,
            cache_creation_tokens=10_000,
            completion_tokens=10_000,
            reasoning_tokens=0,
            created_at="2026-12-24T10:00:00",
            rules=DEFAULT_LLM_PRICING_RULES,
        )
        # (50K * 0.15 + 10K * 0.188 + 10K * 1.5) / 1M = 0.02438
        self.assertAlmostEqual(q_small_c, 0.02438, places=6)
        self.assertIn("≤128K", q_small_badge)

        q_mid_c, _, _, _, q_mid_badge = evaluate_call_cost_rmb(
            model="qwen-flash",
            prompt_tokens=200_000,
            cached_tokens=0,
            cache_creation_tokens=0,
            completion_tokens=10_000,
            reasoning_tokens=0,
            created_at="2026-12-24T10:00:00",
            rules=DEFAULT_LLM_PRICING_RULES,
        )
        # 128K-256K tier: (200K * 0.30 + 10K * 3.0) / 1M = 0.09
        self.assertAlmostEqual(q_mid_c, 0.09, places=6)
        self.assertIn("128K–256K", q_mid_badge)

        # 3. Custom cross-midnight off-peak + USD currency + independent reasoningPer1M + DB persistence
        custom_rules = [
            {
                "pattern": "my-usd-model",
                "label": "Custom USD",
                "currency": "USD",
                "inputPer1M": 1.0,
                "cachedPer1M": 0.2,
                "cacheCreationPer1M": 0.5,
                "outputPer1M": 2.0,
                "reasoningPer1M": 4.0,
                "peakSchedule": {
                    "enabled": True,
                    "mode": "custom_offpeak_window",
                    "offPeakStart": "22:00",
                    "offPeakEnd": "06:00",
                    "offPeakRates": {
                        "inputPer1M": 0.5,
                        "cachedPer1M": 0.1,
                        "cacheCreationPer1M": 0.25,
                        "outputPer1M": 1.0,
                        "reasoningPer1M": 2.0,
                    },
                },
            }
        ]
        save_llm_pricing_rules(custom_rules)
        loaded = load_llm_pricing_rules()
        self.assertEqual(loaded[0]["pattern"], "my-usd-model")
        usd_c, _, usd_op, usd_m, usd_b = evaluate_call_cost_rmb(
            model="my-usd-model",
            prompt_tokens=1_000_000,
            cached_tokens=0,
            cache_creation_tokens=0,
            completion_tokens=1_000_000,
            reasoning_tokens=500_000,
            created_at="2026-12-24T23:30:00",  # Inside 22:00~06:00 off-peak
            rules=loaded,
        )
        self.assertTrue(usd_m)
        # Off-peak USD: (1M*0.5 + 0.5M*1.0 + 0.5M*2.0) = $2.0 * 7.2 = 14.4 RMB; peak would be 28.8
        self.assertAlmostEqual(usd_c, 14.4, places=4)
        self.assertAlmostEqual(usd_op, 14.4, places=4)
        self.assertIn("空闲时段", usd_b)

        reset_llm_pricing_rules()
        restored = load_llm_pricing_rules()
        self.assertTrue(any(r["pattern"] == "deepseek-flash" for r in restored))

        # Verify summary includes exact per-call evaluated cost & badge
        clear_llm_metrics()
        _record_llm_usage(
            tier="architect",
            model="deepseek-flash",
            call_type="chat",
            latency_ms=1000,
            prompt_tokens=100_000,
            completion_tokens=10_000,
            cached_tokens=50_000,
            ok=True,
        )
        summ = get_llm_metrics_summary(limit=10)
        self.assertGreater(summ["estimated_cost_rmb"], 0.0)
        self.assertTrue(summ["items"][0]["pricing_matched"])
        self.assertTrue(summ["items"][0]["pricing_badge"] in ("高峰时段", "空闲时段"))
        clear_llm_metrics()

        # 4. Thinking mode routing across tiers
        auto_cfg = {
            "architect_thinking_mode": "auto",
            "writer_thinking_mode": "auto",
            "fast_thinking_mode": "auto",
        }
        eb_arch, act_arch = _resolve_thinking_control("deepseek-flash", "architect", auto_cfg)
        self.assertEqual(eb_arch, {"thinking": {"type": "enabled"}})
        self.assertTrue(act_arch)
        eb_w, act_w = _resolve_thinking_control("deepseek-v4-flash", "writer", auto_cfg)
        self.assertEqual(eb_w, {"thinking": {"type": "disabled"}})
        self.assertFalse(act_w)
        eb_f, act_f = _resolve_thinking_control("deepseek-v4-pro", "fast", auto_cfg)
        self.assertEqual(eb_f, {"thinking": {"type": "disabled"}})
        self.assertFalse(act_f)
        # Legacy aliases do not inject extra_body under auto
        self.assertEqual(_resolve_thinking_control("deepseek-chat", "writer", auto_cfg), (None, None))
        self.assertEqual(_resolve_thinking_control("deepseek-reasoner", "architect", auto_cfg), (None, None))
        # Qwen explicit toggle uses enable_thinking
        eb_q_on, act_q_on = _resolve_thinking_control("qwen-flash", "architect", {"architect_thinking_mode": "enabled"})
        self.assertEqual(eb_q_on, {"enable_thinking": True})
        self.assertTrue(act_q_on)
        eb_q_off, act_q_off = _resolve_thinking_control("qwen3-max", "writer", {"writer_thinking_mode": "disabled"})
        self.assertEqual(eb_q_off, {"enable_thinking": False})
        self.assertFalse(act_q_off)
        # default never injects
        self.assertEqual(_resolve_thinking_control("deepseek-flash", "architect", {"architect_thinking_mode": "default"}), (None, None))
        # _is_reasoning_model honors thinking_override
        self.assertFalse(_is_reasoning_model("deepseek-flash", thinking_override=False))
        self.assertTrue(_is_reasoning_model("qwen-flash", thinking_override=True))

        # 5. Auto cloud sync configuration detection
        self.assertFalse(is_object_storage_configured({"obj_provider": "s3", "obj_endpoint": "", "obj_bucket": "b"}))
        self.assertTrue(
            is_object_storage_configured(
                {
                    "obj_provider": "s3",
                    "obj_endpoint": "https://oss.example.com",
                    "obj_bucket": "moshu",
                    "obj_access_key": "ak",
                    "obj_secret_key": "sk",
                }
            )
        )
        self.assertTrue(
            is_object_storage_configured(
                {
                    "obj_provider": "supabase_storage",
                    "obj_endpoint": "https://xxx.supabase.co",
                    "obj_bucket": "moshu",
                    "obj_access_key": "service_key",
                    "obj_secret_key": "",
                }
            )
        )
        self.assertFalse(
            is_object_storage_configured(
                {
                    "obj_provider": "supabase_storage",
                    "obj_endpoint": "https://xxx.supabase.co",
                    "obj_bucket": "moshu",
                    "obj_access_key": "",
                    "obj_secret_key": "only_secret",
                }
            )
        )
        self.assertTrue(is_auto_cloud_sync_enabled({}))
        self.assertFalse(is_auto_cloud_sync_enabled({"auto_cloud_sync": "false"}))
        self.assertTrue(is_auto_cloud_sync_enabled({"auto_cloud_sync": "true"}))
        import asyncio as _aio
        from app.services.cloud_sync_service import auto_pull_from_cloud_on_startup, auto_push_to_cloud_on_shutdown
        from app.services.book_drought_service import drought_square_cloud_sync_loop, flush_drought_cloud_sync_on_shutdown
        self.assertEqual(_aio.run(auto_pull_from_cloud_on_startup()), {"skipped": True, "reason": "test_env"})
        self.assertEqual(_aio.run(auto_push_to_cloud_on_shutdown()), {"skipped": True, "reason": "test_env"})
        self.assertIsNone(_aio.run(drought_square_cloud_sync_loop()))
        self.assertIsNone(_aio.run(flush_drought_cloud_sync_on_shutdown()))
        self.assertTrue(_is_cloud_object_missing_error(RuntimeError("对象存储下载失败 (404): NoSuchKey")))
        self.assertFalse(_is_cloud_object_missing_error(RuntimeError("对象存储下载失败 (403): AccessDenied")))
        self.assertFalse(_is_cloud_object_missing_error(TimeoutError("network timed out")))

        # 6. Malformed numeric strings in pricing rules never raise 500
        dirty_rules = [
            {
                "pattern": "dirty-model",
                "label": "Dirty",
                "currency": "CNY",
                "inputPer1M": "bad",
                "cachedPer1M": "",
                "outputPer1M": "2.0",
                "reasoningPer1M": "oops",
                "contextTiers": [
                    {
                        "label": "T1",
                        "maxPromptTokens": "",
                        "inputPer1M": "not-a-num",
                        "cachedPer1M": None,
                        "outputPer1M": "2.0",
                    }
                ],
            }
        ]
        dc, _, _, dm, _ = evaluate_call_cost_rmb(
            model="dirty-model",
            prompt_tokens=1000,
            cached_tokens=0,
            cache_creation_tokens=0,
            completion_tokens=1_000_000,
            reasoning_tokens=0,
            created_at="2026-12-24T10:00:00",
            rules=dirty_rules,
        )
        self.assertTrue(dm)
        self.assertAlmostEqual(dc, 2.0, places=4)

        # 7. Settings export/import always includes & restores llm_pricing_rules_json (even when redacted)
        from app.routers.settings import SettingsImportRequest, export_all_settings, import_all_settings

        exported_plain = export_all_settings(redact_secrets=False)
        self.assertIn("llm_pricing_rules_json", exported_plain["settings"])
        self.assertIn("deepseek-flash", exported_plain["settings"]["llm_pricing_rules_json"])

        exported_redacted = export_all_settings(redact_secrets=True)
        self.assertIn("deepseek-flash", exported_redacted["settings"]["llm_pricing_rules_json"])

        custom_pricing_json = json.dumps(
            [{"pattern": "imported-demo", "label": "Imported", "currency": "CNY", "inputPer1M": 3.0, "cachedPer1M": 0.3, "outputPer1M": 6.0}],
            ensure_ascii=False,
        )
        import_all_settings(SettingsImportRequest(settings={"llm_pricing_rules_json": custom_pricing_json}))
        self.assertEqual(load_llm_pricing_rules()[0]["pattern"], "imported-demo")
        reset_llm_pricing_rules()

    def test_cloud_sync_deletion_tombstones_lifecycle(self):
        from app.database import db_session
        from app.routers.projects import (
            ChapterCreate,
            ProjectCreate,
            ProjectUpdate,
            create_chapter,
            create_project,
            delete_chapter,
            delete_project,
            update_project,
        )
        from app.routers.rag import delete_book
        from app.services.cloud_sync_service import (
            apply_core_sync_payload,
            apply_rag_sync_payload,
            build_core_sync_payload,
            build_rag_sync_payload,
            export_local_full_backup_gz,
            import_local_full_backup,
        )

        # 1. Create project A (2 chapters), project B (1 chapter), and a RAG book
        p_a = create_project(ProjectCreate(title="墓碑测试主书", genre="玄幻", logline="主书梗"))
        p_b = create_project(ProjectCreate(title="墓碑待删副书", genre="都市", logline="副书梗"))
        c1 = create_chapter(p_a["id"], ChapterCreate(chapter_num=1, title="第1章 保留", content="保留正文。"))
        c2 = create_chapter(p_a["id"], ChapterCreate(chapter_num=2, title="第2章 待删", content="待删正文。"))
        c_b1 = create_chapter(p_b["id"], ChapterCreate(chapter_num=1, title="副书第1章", content="副书旧章正文。"))
        self.assertIsNotNone(c_b1["id"])
        with db_session() as conn:
            rag_id = conn.execute(
                """
                INSERT INTO rag_books (title, author, file_name, total_chunks, total_chars, created_at)
                VALUES (?, ?, ?, ?, ?, ?)
                """,
                ("墓碑待删参考书", "作者", "ref.txt", 1, 10, "2026-12-20T10:00:00"),
            ).lastrowid
            conn.execute(
                "INSERT INTO rag_chunks (book_id, chapter_title, chunk_index, content, tokens, char_count) VALUES (?, ?, ?, ?, ?, ?)",
                (rag_id, "第1章", 0, "参考书正文内容", "参考书 正文 内容", 7),
            )

        # Snapshot "old cloud" before deletions (like what remote object storage currently has)
        old_cloud_core = build_core_sync_payload()
        old_cloud_rag = build_rag_sync_payload()
        local_backup_gz = export_local_full_backup_gz()

        # 2. Delete project B (cascades chapter tombstone), chapter 2 of project A, and the RAG book locally
        delete_project(p_b["id"])
        delete_chapter(p_a["id"], c2["id"])
        delete_book(int(rag_id))

        # 3. Pre-pulling old cloud payload MUST NOT resurrect deleted project B, chapter 2, or RAG book
        core_res = apply_core_sync_payload(old_cloud_core)
        rag_res = apply_rag_sync_payload(old_cloud_rag)
        self.assertGreaterEqual(core_res["projects_skipped_count"], 1)
        self.assertEqual(rag_res["rag_books_count"], 0)

        # 4. Next pushed payload omits deleted items and carries project + cascaded chapter + rag tombstones
        new_cloud_core = build_core_sync_payload()
        new_cloud_rag = build_rag_sync_payload()
        pushed_titles = [e["project"]["title"] for e in new_cloud_core["projects"]]
        self.assertIn("墓碑测试主书", pushed_titles)
        self.assertNotIn("墓碑待删副书", pushed_titles)
        a_entry = next(e for e in new_cloud_core["projects"] if e["project"]["title"] == "墓碑测试主书")
        self.assertEqual([ch["chapter_num"] for ch in a_entry["chapters"]], [1])
        self.assertEqual([rb["book"]["title"] for rb in new_cloud_rag["rag_books"]], [])
        tomb_keys = {(t["entity_type"], t["entity_key"]) for t in new_cloud_core["tombstones"]}
        self.assertIn(("project", "墓碑待删副书"), tomb_keys)
        self.assertIn(("chapter", "墓碑待删副书::1"), tomb_keys)
        self.assertIn(("chapter", "墓碑测试主书::2"), tomb_keys)
        self.assertIn(("rag_book", "墓碑待删参考书"), tomb_keys)

        # 5. Restoring from local backup MUST automatically clear local tombstones for restored items
        import_local_full_backup(local_backup_gz)
        with db_session() as conn:
            rem_tombs = {
                (r["entity_type"], r["entity_key"])
                for r in conn.execute("SELECT entity_type, entity_key FROM sync_tombstones").fetchall()
            }
            self.assertNotIn(("project", "墓碑待删副书"), rem_tombs)
            self.assertNotIn(("chapter", "墓碑待删副书::1"), rem_tombs)
            self.assertNotIn(("chapter", "墓碑测试主书::2"), rem_tombs)
            self.assertNotIn(("rag_book", "墓碑待删参考书"), rem_tombs)
            self.assertEqual(conn.execute("SELECT COUNT(*) FROM projects WHERE title = ?", ("墓碑待删副书",)).fetchone()[0], 1)
            self.assertEqual(conn.execute("SELECT COUNT(*) FROM rag_books WHERE title = ?", ("墓碑待删参考书",)).fetchone()[0], 1)

        # Applying newer cloud tombstones from another device deletes restored items cleanly
        pull_other_core = apply_core_sync_payload(new_cloud_core)
        pull_other_rag = apply_rag_sync_payload(new_cloud_rag)
        self.assertGreaterEqual(pull_other_core["tombstones_deleted_count"], 2)
        self.assertGreaterEqual(pull_other_rag["rag_deleted_count"], 1)
        with db_session() as conn:
            self.assertEqual(conn.execute("SELECT COUNT(*) FROM projects WHERE title = ?", ("墓碑待删副书",)).fetchone()[0], 0)
            self.assertEqual(conn.execute("SELECT COUNT(*) FROM rag_books WHERE title = ?", ("墓碑待删参考书",)).fetchone()[0], 0)

        # 6. Recreating same-named project clears project tombstone, but cascaded chapter tombstone blocks old chapters
        recreated = create_project(ProjectCreate(title="墓碑待删副书", genre="都市", logline="重生新版"))
        self.assertIsNotNone(recreated["id"])
        apply_core_sync_payload(old_cloud_core)
        with db_session() as conn:
            recreated_chs = conn.execute(
                "SELECT chapter_num FROM chapters WHERE project_id = ?",
                (recreated["id"],),
            ).fetchall()
            self.assertEqual(len(recreated_chs), 0)
        after_recreate = build_core_sync_payload()
        self.assertIn("墓碑待删副书", [e["project"]["title"] for e in after_recreate["projects"]])
        self.assertNotIn(
            ("project", "墓碑待删副书"),
            {(t["entity_type"], t["entity_key"]) for t in after_recreate["tombstones"]},
        )

        # 7. Renaming a project writes tombstones for old title & its chapters so old name won't duplicate
        update_project(p_a["id"], ProjectUpdate(title="墓碑测试主书_改名"))
        after_rename = build_core_sync_payload()
        rename_tombs = {(t["entity_type"], t["entity_key"]) for t in after_rename["tombstones"]}
        self.assertIn(("project", "墓碑测试主书"), rename_tombs)
        self.assertIn(("chapter", "墓碑测试主书::1"), rename_tombs)
        self.assertIsNotNone(c1["id"])

        # 8. book_deconstruct_reports merge protects deeper/completed/newer reports from regression
        with db_session() as conn:
            rep20_id = conn.execute(
                """
                INSERT INTO book_deconstruct_reports (
                    book_key, platform, book_id, book_url, title, author, category,
                    status, progress, chapters_analyzed, source_mode, report_json,
                    created_at, updated_at
                )
                VALUES (?, 'qidian', '999001', '', '防回退拆书测试', '作者', '玄幻',
                        'done', 100, 20, 'online_free_chapters', '{"ver":"20ch"}',
                        '2026-12-23T10:00:00', '2026-12-23T12:00:00')
                """,
                ("qidian:protect20",),
            ).lastrowid
            conn.execute(
                """
                INSERT INTO deconstruct_exemplars (
                    report_id, book_title, chapter_num, scene_type, pattern_tag, technique_note, excerpt, created_at
                )
                VALUES (?, '防回退拆书测试', 15, 'battle', '高光', '笔记', '第15章保留高光原文。', '2026-12-23T12:00:00')
                """,
                (rep20_id,),
            )

        # Shallower 10-chapter report (even with newer timestamp) MUST NOT overwrite 20-chapter report or exemplars
        apply_core_sync_payload(
            {
                "projects": [],
                "book_deconstruct_reports": [
                    {
                        "book_key": "qidian:protect20",
                        "title": "防回退拆书测试",
                        "status": "done",
                        "chapters_analyzed": 10,
                        "report_json": '{"ver":"10ch_stale"}',
                        "updated_at": "2026-12-24T12:00:00",
                        "exemplars": [{"chapter_num": 1, "excerpt": "不应覆盖的旧范本。"}],
                    }
                ],
            }
        )
        # Error status report MUST NOT overwrite done report
        apply_core_sync_payload(
            {
                "projects": [],
                "book_deconstruct_reports": [
                    {
                        "book_key": "qidian:protect20",
                        "title": "防回退拆书测试",
                        "status": "error",
                        "chapters_analyzed": 25,
                        "report_json": "",
                        "updated_at": "2026-12-25T12:00:00",
                    }
                ],
            }
        )
        # Older 20-chapter report MUST NOT overwrite newer 20-chapter report
        apply_core_sync_payload(
            {
                "projects": [],
                "book_deconstruct_reports": [
                    {
                        "book_key": "qidian:protect20",
                        "title": "防回退拆书测试",
                        "status": "done",
                        "chapters_analyzed": 20,
                        "report_json": '{"ver":"20ch_older"}',
                        "updated_at": "2026-12-22T12:00:00",
                    }
                ],
            }
        )
        with db_session() as conn:
            cur_rep = conn.execute(
                "SELECT status, chapters_analyzed, report_json FROM book_deconstruct_reports WHERE book_key=?",
                ("qidian:protect20",),
            ).fetchone()
            self.assertEqual(cur_rep["status"], "done")
            self.assertEqual(cur_rep["chapters_analyzed"], 20)
            self.assertEqual(cur_rep["report_json"], '{"ver":"20ch"}')
            cur_ex = conn.execute(
                "SELECT excerpt FROM deconstruct_exemplars WHERE report_id=?",
                (rep20_id,),
            ).fetchall()
            self.assertEqual([r["excerpt"] for r in cur_ex], ["第15章保留高光原文。"])

        # Deeper 25-chapter done report DOES upgrade cleanly
        apply_core_sync_payload(
            {
                "projects": [],
                "book_deconstruct_reports": [
                    {
                        "book_key": "qidian:protect20",
                        "title": "防回退拆书测试",
                        "status": "done",
                        "chapters_analyzed": 25,
                        "report_json": '{"ver":"25ch_upgraded"}',
                        "updated_at": "2026-12-24T15:00:00",
                    }
                ],
            }
        )
        with db_session() as conn:
            up_rep = conn.execute(
                "SELECT chapters_analyzed, report_json FROM book_deconstruct_reports WHERE book_key=?",
                ("qidian:protect20",),
            ).fetchone()
            self.assertEqual(up_rep["chapters_analyzed"], 25)
            self.assertEqual(up_rep["report_json"], '{"ver":"25ch_upgraded"}')

        # 9. trend_wind_reports merge rejects older payload overwriting newer local report
        with db_session() as conn:
            conn.execute(
                """
                INSERT INTO trend_wind_reports (
                    title, platform, category_name, book_count, deconstructed_count,
                    report_md, created_at, updated_at
                )
                VALUES ('防回退风向测试', 'fanqie', '都市', 10, 5, '# 新版风向',
                        '2026-12-23T10:00:00', '2026-12-24T12:00:00')
                """
            )
        apply_core_sync_payload(
            {
                "projects": [],
                "trend_wind_reports": [
                    {
                        "title": "防回退风向测试",
                        "platform": "fanqie",
                        "report_md": "# 旧版风向",
                        "created_at": "2026-12-23T10:00:00",
                        "updated_at": "2026-12-23T12:00:00",
                    }
                ],
            }
        )
        with db_session() as conn:
            cur_wr = conn.execute(
                "SELECT report_md FROM trend_wind_reports WHERE title=?",
                ("防回退风向测试",),
            ).fetchone()
            self.assertEqual(cur_wr["report_md"], "# 新版风向")

    def test_prompt_prefix_cache_stability_and_block_aligned_window(self):
        import asyncio
        from unittest.mock import patch
        from app.services import agent_pipeline as ap
        from app.services.memory_service import split_markdown_static_and_dynamic
        from app.services.moshu_service import (
            build_director_beat_plan_messages,
            build_writer_messages,
            slice_block_aligned_tail,
        )

        # 1. split_markdown_static_and_dynamic: strict heading dedup & query-invariant static prefix
        long_wb = (
            "## 1. 核心梗与金手指\n斩妖加点面板，每次斩杀可获取寿元。\n\n"
            f"## 2. 冗余地理志\n{'大离王朝疆域辽阔山河壮美。' * 160}\n\n"
            "## 3. 黑市拍卖行\n入场必须验血灵玉牌，违规者当场处决。\n\n"
            "## 4. 东海幽冥船\n每月十五子时浮出水面，需持青铜罗盘登船。"
        )
        st1, dy1 = split_markdown_static_and_dynamic(
            long_wb,
            "主角今夜潜入黑市拍卖行竞拍血灵玉牌",
            static_max_chars=400,
            dynamic_max_chars=400,
            always_include_hints=("核心梗", "金手指"),
        )
        st2, dy2 = split_markdown_static_and_dynamic(
            long_wb,
            "主角持青铜罗盘登上东海幽冥船",
            static_max_chars=400,
            dynamic_max_chars=400,
            always_include_hints=("核心梗", "金手指"),
        )
        self.assertEqual(st1, st2)
        self.assertIn("核心梗与金手指", st1)
        self.assertIn("黑市拍卖行", dy1)
        self.assertNotIn("核心梗与金手指", dy1)
        self.assertIn("东海幽冥船", dy2)
        self.assertNotIn("核心梗与金手指", dy2)

        # 2. build_writer_messages: system byte-identical across target_words & modes; user static prefix invariant
        style_fp = json.dumps(
            {"global": "短句冷峻，动作落到物件反馈", "battle": "打斗以5~12字短句爆破", "dialogue": "对话留白带潜台词"},
            ensure_ascii=False,
        )
        common_writer = dict(
            platform_style="qidian_classic",
            reference_focus="rhythm_action",
            selected_text="",
            reference_snippets=[{"book_title": "标杆书", "chapter_title": "第1章", "content": "杯沿磕在案几上。"}],
            world_bible=long_wb,
            world_bible_static=st1,
            character_matrix="## 主角林寒\n冷静克制。",
            character_matrix_static="## 主角林寒\n冷静克制。",
            style_fingerprint=style_fp,
            prev_memory="上一章结尾：林寒推开铁门。",
            volume_memory="- 第1–5章：逃出青云宗。",
            open_foreshadows="- [长线伏笔] 残缺铜镜来历",
            genre="玄幻",
            example_seed=3,
        )
        w1 = build_writer_messages(
            mode="expand_outline",
            target_words=1200,
            instruction="推进拍卖会交锋",
            draft_text="林寒踏入黑市大厅。",
            chapter_outline="黑市拍卖行竞拍",
            style_scene="dialogue",
            world_bible_dynamic=dy1,
            **common_writer,
        )
        w2 = build_writer_messages(
            mode="continue",
            target_words=2600,
            instruction="引爆幽冥船恶战",
            draft_text="林寒踏入黑市大厅。\n接着他纵身跃上东海幽冥船。",
            chapter_outline="东海幽冥船遭遇战",
            style_scene="battle",
            world_bible_dynamic=dy2,
            **common_writer,
        )
        # System prompt stays 100% identical across mode & target_words changes
        self.assertEqual(w1[0]["content"], w2[0]["content"])
        # Static prefix of user message (everything before dynamic world_bible_dynamic) stays 100% byte-identical
        marker = "【世界观按需关联设定"
        self.assertIn(marker, w1[1]["content"])
        self.assertIn(marker, w2[1]["content"])
        self.assertEqual(w1[1]["content"].split(marker, 1)[0], w2[1]["content"].split(marker, 1)[0])
        self.assertIn("约 1200 字", w1[1]["content"])
        self.assertIn("约 2600 字", w2[1]["content"])

        # 3. build_director_beat_plan_messages: static lore precedes outline & instruction
        p1 = build_director_beat_plan_messages(
            chapter_outline="第1版细纲：黑市交易",
            target_words=1800,
            platform_style="fanqie_fast",
            world_bible=long_wb,
            world_bible_static=st1,
            world_bible_dynamic=dy1,
            character_matrix="## 主角林寒\n冷静",
            character_matrix_static="## 主角林寒\n冷静",
            prev_memory="上章结尾：门开了。",
            volume_memory="第一卷：崛起。",
            benchmark_guide="【对标指南】快节奏",
            lorebook_text="- [角色] 执事",
            ledger_text="- [货币] 灵石 100",
            instruction="偏冷峻",
            genre="玄幻",
        )
        p2 = build_director_beat_plan_messages(
            chapter_outline="第2版细纲：海战反转",
            target_words=2400,
            platform_style="fanqie_fast",
            world_bible=long_wb,
            world_bible_static=st2,
            world_bible_dynamic=dy2,
            character_matrix="## 主角林寒\n冷静",
            character_matrix_static="## 主角林寒\n冷静",
            prev_memory="上章结尾：门开了。",
            volume_memory="第一卷：崛起。",
            benchmark_guide="【对标指南】快节奏",
            lorebook_text="- [角色] 船长",
            ledger_text="- [货币] 灵石 100",
            instruction="偏燃爽",
            genre="玄幻",
        )
        self.assertEqual(p1[0]["content"], p2[0]["content"])
        p_split = "【世界观按需关联设定】"
        self.assertEqual(p1[1]["content"].split(p_split, 1)[0], p2[1]["content"].split(p_split, 1)[0])
        self.assertLess(p1[1]["content"].index("【世界观核心设定】"), p1[1]["content"].index("【本章细纲】"))

        # 4. agent_pipeline multi-segment audit shares byte-identical prefix across segments
        captured: dict = {}

        async def _fake_chat(messages, **kwargs):
            sc = kwargs.get("scene", "")
            captured.setdefault(sc, []).append(messages)
            if sc == "director.critic_audit":
                return '{"logic_score": 88, "issues": []}'
            if sc == "director.reader_audit":
                return '{"thrill_score": 86, "craft_score": 87, "retention_score": 86, "reader_comments": []}'
            return '{"voice_score": 90, "ooc_warnings": []}'

        long_chapter = ("\n\n".join(f"第{i}段，林寒推开石门，木桌上的灯火微微晃动，脚步声在石阶下停住。" for i in range(1, 180)))
        with patch.object(ap, "chat_completion", side_effect=_fake_chat):
            asyncio.run(
                ap.run_director_pipeline(
                    long_chapter,
                    graph_context="林寒与执事结怨",
                    character_matrix="## 林寒\n冷静克制",
                    world_bible="## 力量体系\n炼气->筑基",
                    ledger_text="- 灵石 50",
                    style_fingerprint="短句冷峻",
                    auto_patch=False,
                    genre="玄幻",
                )
            )
        for sc_key in ("director.critic_audit", "director.reader_audit", "director.voice_audit"):
            calls = captured.get(sc_key, [])
            self.assertGreaterEqual(len(calls), 2, f"{sc_key} should audit >=2 segments")
            self.assertEqual(calls[0][0]["content"], calls[1][0]["content"])
            pre0 = calls[0][1]["content"].split("【待审正文", 1)[0]
            pre1 = calls[1][1]["content"].split("【待审正文", 1)[0]
            self.assertEqual(pre0, pre1, f"{sc_key} user static prefix must be byte-identical across segments")

        # 5. slice_block_aligned_tail pins left anchor across appends within block window
        base_para = "林寒伸手按住刀柄，雨水顺着屋檐滴落在青石板上。\n"
        txt_short = base_para * 10
        self.assertEqual(slice_block_aligned_tail(txt_short, min_keep=1200, max_keep=2000), txt_short)

        txt_a = "".join(f"第{i:04d}句正文推进情节内容。\n" for i in range(200))  # ~2600 chars
        txt_b = txt_a + "追加第一段新写正文内容。\n" * 8
        txt_c = txt_b + "追加第二段新写正文内容。\n" * 8
        sl_a = slice_block_aligned_tail(txt_a, min_keep=1200, max_keep=2000)
        sl_b = slice_block_aligned_tail(txt_b, min_keep=1200, max_keep=2000)
        sl_c = slice_block_aligned_tail(txt_c, min_keep=1200, max_keep=2000)
        self.assertGreaterEqual(len(sl_a), 960)
        self.assertLessEqual(len(sl_a), 2000)
        self.assertTrue(sl_b.startswith(sl_a), "Appending within the same block must preserve exact leading prefix")
        self.assertTrue(sl_c.startswith(sl_a), "Continued appends within block must preserve exact leading prefix")

        txt_far = txt_a + ("后续大量新增正文内容推进主线剧情。\n" * 90)
        sl_far = slice_block_aligned_tail(txt_far, min_keep=1200, max_keep=2000)
        self.assertLessEqual(len(sl_far), 2000)
        self.assertGreaterEqual(len(sl_far), 960)

    def test_ai_history_full_cloud_sync_task_tracking_and_story_first_prompts(self):
        import asyncio
        from app.database import db_session
        from app.models import ProjectCreate
        from app.routers.projects import create_project
        from app.services.ai_history_service import delete_ai_history, list_ai_history, save_ai_history
        from app.services.cloud_sync_service import (
            apply_core_sync_payload,
            apply_deconstruct_cache_sync_payload,
            apply_llm_usage_sync_payload,
            build_core_sync_payload,
            build_deconstruct_cache_sync_payload,
            build_llm_usage_sync_payload,
        )
        from app.services.moshu_service import build_beat_expand_messages, build_writer_messages
        from app.services.task_manager import get_task, tracked_task_context

        # 1. Durable AI generation history + cloud sync + tombstone deletion
        proj = create_project(ProjectCreate(title="历史同步测试书", genre="玄幻", logline="主线推进"))
        h1 = save_ai_history(
            kind="world_audit",
            content="第一版排雷10问结果",
            title="排雷10问 · v1",
            project_id=proj["id"],
        )
        h2 = save_ai_history(
            kind="world_audit",
            content="第二版排雷10问结果",
            title="排雷10问 · v2",
            project_id=proj["id"],
        )
        listed = list_ai_history(kind="world_audit", project_id=proj["id"])
        self.assertEqual(len(listed), 2)
        self.assertEqual(listed[0]["content"], "第二版排雷10问结果")

        core_payload = build_core_sync_payload()
        self.assertGreaterEqual(len(core_payload.get("ai_generation_history") or []), 2)

        # Delete h1 locally -> writes tombstone -> applying old core_payload must NOT resurrect h1
        self.assertTrue(delete_ai_history(h1["id"]))
        apply_core_sync_payload(core_payload)
        after_del = list_ai_history(kind="world_audit", project_id=proj["id"])
        self.assertEqual([x["record_uid"] for x in after_del], [h2["record_uid"]])

        # 2. Deconstruct chapters / book reviews / paragraph comments cloud sync round-trip
        with db_session() as conn:
            conn.execute(
                """
                INSERT INTO deconstruct_chapters (book_key, report_id, chapter_num, title, content, char_count, source_mode, created_at)
                VALUES ('qidian:sync_cache_1', 0, 1, '第一章', '正文缓存内容测试', 8, 'online', '2026-12-24T10:00:00')
                """
            )
            conn.execute(
                """
                INSERT INTO book_reviews (book_key, platform, review_id, author, rating, likes, sentiment, title, content, created_at)
                VALUES ('qidian:sync_cache_1', 'qidian', 'rv_101', '老白', 9.5, 88, 'positive', '节奏爽', '干脆利落不拖沓', '2026-12-24T10:00:00')
                """
            )
            conn.execute(
                """
                INSERT INTO chapter_paragraph_comments (book_key, chapter_num, para_index, comment_count, top_comments_json, sentiment, updated_at)
                VALUES ('qidian:sync_cache_1', 1, 3, 42, '["这里真燃"]', 'positive', '2026-12-24T10:00:00')
                """
            )
        dec_bundle = build_deconstruct_cache_sync_payload()
        with db_session() as conn:
            conn.execute("DELETE FROM deconstruct_chapters WHERE book_key='qidian:sync_cache_1'")
            conn.execute("DELETE FROM book_reviews WHERE book_key='qidian:sync_cache_1'")
            conn.execute("DELETE FROM chapter_paragraph_comments WHERE book_key='qidian:sync_cache_1'")
        dec_stats = apply_deconstruct_cache_sync_payload(dec_bundle)
        self.assertGreaterEqual(dec_stats["deconstruct_chapters_count"], 1)
        self.assertGreaterEqual(dec_stats["book_reviews_count"], 1)
        self.assertGreaterEqual(dec_stats["para_comments_count"], 1)

        # 3. LLM usage logs independent sync with deduplication
        with db_session() as conn:
            conn.execute(
                """
                INSERT INTO llm_usage_logs (
                    tier, model, call_type, scene, scene_label, scene_category,
                    latency_ms, prompt_tokens, completion_tokens, total_tokens, ok, created_at
                )
                VALUES ('writer', 'deepseek-flash', 'chat', 'writer.generate', '正文生成', '写作创作',
                        800, 1500, 500, 2000, 1, '2026-12-24T11:22:33')
                """
            )
        usage_bundle = build_llm_usage_sync_payload()
        # Re-applying same bundle must add 0 duplicates
        dup_res = apply_llm_usage_sync_payload(usage_bundle)
        self.assertEqual(dup_res["usage_logs_added"], 0)
        with db_session() as conn:
            conn.execute("DELETE FROM llm_usage_logs WHERE created_at='2026-12-24T11:22:33'")
        restored_res = apply_llm_usage_sync_payload(usage_bundle)
        self.assertEqual(restored_res["usage_logs_added"], 1)

        # 4. tracked_task_context records foreground/streaming tasks into Task Center
        async def _run_tracked():
            async with tracked_task_context(task_type="world_audit", title="测试排雷任务") as tid:
                mid = get_task(tid)
                self.assertIsNotNone(mid)
                self.assertEqual(mid["status"], "running")
            return tid

        finished_tid = asyncio.run(_run_tracked())
        done_rec = get_task(finished_tid)
        self.assertIsNotNone(done_rec)
        self.assertEqual(done_rec["status"], "done")

        # 5. Story-first & anti-micro-detail / anti-hyper-precision rules enforced in writer & beat prompts
        w_msgs = build_writer_messages(
            mode="expand_outline",
            platform_style="qidian_classic",
            reference_focus="rhythm_action",
            target_words=2000,
            instruction="",
            draft_text="",
            selected_text="",
            chapter_outline="直接切入矛盾",
            reference_snippets=[],
            world_bible="",
            character_matrix="",
            genre="玄幻",
        )
        self.assertIn("故事推进与六项写作底线（最高原则）", w_msgs[0]["content"])
        self.assertIn("无关紧要的过场、背景、赶路利索带过", w_msgs[0]["content"])
        self.assertIn("因果桥不断层", w_msgs[0]["content"])
        self.assertIn("视角锚点连贯", w_msgs[0]["content"])
        self.assertIn("常识与时间线自洽", w_msgs[0]["content"])
        self.assertIn("反过犹不及", w_msgs[0]["content"])
        self.assertNotIn("啊/吧/呢/嘛", w_msgs[0]["content"])
        self.assertNotIn("十二枚银币", w_msgs[0]["content"])
        self.assertIn("精确数字克制", w_msgs[0]["content"])
        self.assertIn("电报碎句硬切", w_msgs[0]["content"])
        b_msgs = build_beat_expand_messages(
            beat={"beat_no": 1, "scene_type": "battle", "goal": "直入冲突", "target_words": 450},
            beat_index=1,
            total_beats=4,
            written_so_far="",
            platform_style="qidian_classic",
            style_block="",
            character_matrix="",
            lorebook_text="",
            ledger_text="",
            benchmark_guide="",
            genre="玄幻",
        )
        self.assertIn("故事推进与详略分寸（最高原则）", b_msgs[0]["content"])
        self.assertIn("克制精确数字", b_msgs[0]["content"])
        self.assertIn("电报碎句硬切", b_msgs[0]["content"])

    def test_v41_six_tracks_proper_noun_guard_and_scene_beats(self):
        from app.services.moshu_service import (
            TRACK_CRAFT_EXAMPLES,
            build_beat_expand_messages,
            build_director_beat_plan_messages,
            build_writer_messages,
            detect_chapter_type,
            extract_overused_phrases_local,
            resolve_genre_track,
            run_de_ai_check,
        )

        # 1. 6-track routing parity
        self.assertEqual(resolve_genre_track("全民神域种田")["key"], "brainhole_farming")
        self.assertEqual(resolve_genre_track("历史权谋争霸")["key"], "history_intrigue")
        self.assertEqual(resolve_genre_track("玄幻")["label"], "经典玄幻/升级")

        # 2. Proper-noun false-positive protection & boundary function-word filter
        sample = (
            "云霄仙府的灵脉今天又涨了一截。周屿站在云霄仙府门口数着灵石，"
            "赵明凑过来说云霄仙府的蜜蜂居然在开会。周屿笑着拍了拍赵明，转身回云霄仙府继续推演。"
        )
        raw_hits = extract_overused_phrases_local(sample, min_count=3)
        self.assertNotIn("云霄仙府", extract_overused_phrases_local(sample, min_count=3, ignore_terms=["云霄仙府", "周屿", "赵明"]))
        de_ai = run_de_ai_check(sample, platform_style="qidian_classic", ignore_terms=["云霄仙府", "周屿", "赵明"])
        self.assertGreaterEqual(de_ai["score"], 95)
        self.assertIsInstance(raw_hits, list)

        # 3. Elastic chapter type & consolidated 3-4 full-scene beat plan
        self.assertEqual(detect_chapter_type("词条变异与福地发育", "", "全民地仙"), "脑洞发育")
        plan_msgs = build_director_beat_plan_messages(
            chapter_outline="周屿在福地推演变异词条",
            platform_style="qidian_classic",
            world_bible="",
            character_matrix="",
            prev_memory="",
            volume_memory="",
            benchmark_guide="",
            lorebook_text="",
            ledger_text="",
            instruction="",
            target_words=2500,
            genre="全民地仙",
        )
        plan_text = plan_msgs[0]["content"] + plan_msgs[1]["content"]
        self.assertIn("4", plan_text)

        # 4. Track craft examples injected into static prefix while system stays cache-stable
        self.assertIn("brainhole_farming", TRACK_CRAFT_EXAMPLES)
        w1 = build_writer_messages(
            mode="expand_outline",
            platform_style="qidian_classic",
            reference_focus="rhythm_action",
            target_words=2000,
            instruction="",
            draft_text="",
            selected_text="",
            chapter_outline="福地变异",
            reference_snippets=[],
            world_bible="",
            character_matrix="",
            genre="全民地仙",
        )
        w2 = build_writer_messages(
            mode="expand_outline",
            platform_style="qidian_classic",
            reference_focus="rhythm_action",
            target_words=2500,
            instruction="",
            draft_text="已写段落。",
            selected_text="",
            chapter_outline="日常互怼",
            reference_snippets=[],
            world_bible="",
            character_matrix="",
            genre="全民地仙",
        )
        self.assertEqual(w1[0]["content"], w2[0]["content"])
        self.assertIn("脑洞人味", w1[1]["content"])
        b1 = build_beat_expand_messages(
            beat={"beat_no": 1, "scene_type": "daily", "goal": "演化", "target_words": 750},
            beat_index=1,
            total_beats=3,
            written_so_far="",
            platform_style="qidian_classic",
            style_block="",
            character_matrix="",
            lorebook_text="",
            ledger_text="",
            benchmark_guide="",
            genre="全民地仙",
        )
        b2 = build_beat_expand_messages(
            beat={"beat_no": 2, "scene_type": "thrill", "goal": "兑现", "target_words": 800},
            beat_index=2,
            total_beats=3,
            written_so_far="前拍正文。",
            platform_style="qidian_classic",
            style_block="",
            character_matrix="",
            lorebook_text="",
            ledger_text="",
            benchmark_guide="",
            genre="全民地仙",
        )
        self.assertEqual(b1[0]["content"], b2[0]["content"])
        self.assertIn("脑洞人味", b1[1]["content"])


    def test_overused_phrases_suppresses_overlapping_ngrams(self):
        from app.services.moshu_service import extract_overused_phrases_local
        sample = "\n".join(["他握紧五粒碎灵砂，那五粒碎灵砂发白。" for _ in range(5)]) + "\n" + "\n".join(["少年练成三段斗之气，三段斗之气微微震颤。" for _ in range(5)])
        res = extract_overused_phrases_local(sample, min_count=3)
        self.assertNotIn("五粒碎", res)
        self.assertNotIn("粒碎灵", res)
        self.assertNotIn("段斗之", res)
        self.assertTrue(len(res) <= 3, res)

    def test_build_audit_repair_messages_and_patch_isolation(self):
        from app.services.moshu_service import build_audit_repair_messages
        from app.services.agent_pipeline import apply_non_overlapping_surgical_patches
        text = "他笑着吐槽了一句。林渊把第二粒灵石收进袖里。林渊从袖中摸出第二粒灵石，捏碎。门外风声依旧。"
        issues = [{"severity": "low", "category": "时间动线", "issue": "动作重复", "evidence": "收进袖里", "suggestion": "改为直接捏碎"}]
        msgs = build_audit_repair_messages(text, issues, genre="东方玄幻")
        self.assertIn("严禁抹平原有文风", msgs[0]["content"])
        self.assertIn("时间动线", msgs[1]["content"])
        patched, applied = apply_non_overlapping_surgical_patches(text, [{"issue_type": "logic", "original_excerpt": "林渊把第二粒灵石收进袖里。林渊从袖中摸出第二粒灵石，捏碎。", "revised_excerpt": "林渊咬牙从袖中摸出第二粒灵石，一把捏碎。"}])
        self.assertEqual(len(applied), 1)
        self.assertIn("他笑着吐槽了一句。", patched)
        self.assertIn("门外风声依旧。", patched)
        self.assertIn("咬牙从袖中摸出", patched)


    def test_repair_chapter_audit_endpoint_noop_and_apply(self):
        import asyncio, tempfile, os, shutil
        from unittest.mock import patch
        from app.database import init_db, db_session
        from app.routers.projects import repair_chapter_audit, AuditRepairRequest
        tmp = tempfile.mkdtemp(prefix="moshu_rep_")
        try:
            with patch.dict(os.environ, {"MOSHU_DATA_DIR": tmp}):
                init_db()
                orig = "第一段保留不动。\n\n林渊账本写了五十四粒，实收不足十八粒，亏空三十六粒有余。\n\n结尾风声依旧。"
                with db_session() as conn:
                    cur = conn.execute("INSERT INTO projects (title, genre, created_at, updated_at) VALUES (?, ?, ?, ?)", ("测试书", "东方玄幻", "2026-01-01", "2026-01-01"))
                    pid = cur.lastrowid
                    cur2 = conn.execute("INSERT INTO chapters (project_id, chapter_num, title, content, word_count, updated_at) VALUES (?, ?, ?, ?, ?, ?)", (pid, 1, "测试章", orig, len(orig), "2026-01-01"))
                    cid = cur2.lastrowid
                noop = asyncio.run(repair_chapter_audit(pid, cid, AuditRepairRequest(consistency_issues=[])))
                self.assertEqual(noop["patches_applied"], 0)
                self.assertEqual(noop["preservation_ratio"], 1.0)
                self.assertEqual(noop["patched_content"], orig)
                fake_resp = {"patches": [{"issue_type": "logic", "original_excerpt": "实收不足十八粒，亏空三十六粒有余。", "revised_excerpt": "实收十三粒碎砂，连同折耗亏空共四十一粒。", "reason": "统一账本口径"}]}
                async def _fake(*args, **kwargs):
                    return fake_resp
                from app.routers.projects import get_ai_generation_history
                with patch("app.services.llm_service.chat_completion_json", side_effect=_fake):
                    dry = asyncio.run(repair_chapter_audit(pid, cid, AuditRepairRequest(consistency_issues=[{"severity": "medium", "category": "价格账本", "issue": "加总矛盾"}], apply=False)))
                    self.assertFalse(dry["applied_to_chapter"])
                    self.assertEqual(dry["patches_applied"], 1)
                    with db_session() as conn:
                        dry_ch = conn.execute("SELECT content FROM chapters WHERE id = ?", (cid,)).fetchone()[0]
                        dry_vcnt = conn.execute("SELECT COUNT(*) FROM chapter_versions WHERE chapter_id = ?", (cid,)).fetchone()[0]
                    self.assertEqual(dry_ch, orig)
                    self.assertEqual(dry_vcnt, 0)
                    self.assertEqual(len(get_ai_generation_history(kind="audit_repair", project_id=pid, chapter_id=cid)["items"]), 0)
                    res = asyncio.run(repair_chapter_audit(pid, cid, AuditRepairRequest(consistency_issues=[{"severity": "medium", "category": "价格账本", "issue": "加总矛盾"}], apply=True)))
                self.assertEqual(res["patches_applied"], 1)
                self.assertTrue(res["applied_to_chapter"])
                self.assertIn("第一段保留不动。", res["patched_content"])
                self.assertIn("结尾风声依旧。", res["patched_content"])
                self.assertIn("实收十三粒碎砂", res["patched_content"])
                self.assertGreater(res["preservation_ratio"], 0.65)
                with db_session() as conn:
                    v_cnt = conn.execute("SELECT COUNT(*) FROM chapter_versions WHERE chapter_id = ?", (cid,)).fetchone()[0]
                self.assertEqual(v_cnt, 1)
                hist_items = get_ai_generation_history(kind="audit_repair", project_id=pid, chapter_id=cid)["items"]
                self.assertEqual(len(hist_items), 1)
                self.assertEqual(hist_items[0]["kind"], "audit_repair")
                self.assertIn("闭环外科修补", hist_items[0]["title"])
                import json as _json
                saved = _json.loads(hist_items[0]["content"]) if isinstance(hist_items[0]["content"], str) else hist_items[0]["content"]
                self.assertEqual(saved["patches_applied"], 1)
                self.assertEqual(saved["skipped_count"], 0)
                self.assertGreater(saved["preservation_ratio"], 0.65)
                self.assertEqual(len(saved["applied_patches"]), 1)
        finally:
            shutil.rmtree(tmp, ignore_errors=True)


    def test_drought_and_market_intel_prompt_hygiene(self):
        import os
        base = os.path.join(os.path.dirname(__file__), "..", "app", "services")
        with open(os.path.join(base, "book_drought_service.py"), encoding="utf-8") as f:
            drought_src = f.read()
        with open(os.path.join(base, "market_intel_service.py"), encoding="utf-8") as f:
            market_src = f.read()
        self.assertIn("严禁空洞套话与脱离输入数据的臆造数字", drought_src)
        self.assertIn("忌硬塞降智打脸", market_src)
        self.assertNotIn("第3章首轮打脸与大地图钩子", market_src)
        self.assertIn("严禁章章硬套打脸公式", market_src)


    def test_trend_deconstruct_prompt_hygiene(self):
        import os
        p = os.path.join(os.path.dirname(__file__), "..", "app", "services", "trend_deconstruct_service.py")
        with open(p, encoding="utf-8") as f:
            src = f.read()
        self.assertIn("脑洞发育/奇观演化/群像日常/悬疑解密/收益结算", src)
        self.assertGreaterEqual(src.count("【证据锚定铁律】"), 2)
        self.assertIn("严禁空洞套话与脱离输入盘面的臆造指标", src)
        self.assertIn("严禁编造原文未出现的年份、日期、编号或包装标签", src)

    def test_break_long_paragraphs_lossless_guard(self):
        from app.services.moshu_service import break_long_paragraphs
        normal = "第一段正常长度。\n\n第二段也完全正常，不该被拆分。"
        self.assertEqual(break_long_paragraphs(normal), normal)
        wall = "夜色沉了下来，雨点顺着铁皮雨棚不断滚落。" * 15
        self.assertGreater(len(wall), 280)
        out = break_long_paragraphs(wall)
        self.assertGreater(len(out.split("\n")), 1)
        self.assertEqual("".join(out.split("\n")), wall)
        self.assertTrue(all(len(p) <= 220 for p in out.split("\n")))
        quoted = '他说：“第一句话很长。第二句话也很长！”然后他停顿了一下。' * 12
        qout = break_long_paragraphs(quoted)
        self.assertEqual("".join(qout.split("\n")), quoted)
        for seg in qout.split("\n"):
            self.assertEqual(seg.count('“'), seg.count('”'))


    def test_backend_static_system_prompt_purity(self):
        import os, re
        app_dir = os.path.join(os.path.dirname(__file__), "..", "app")
        allowed_exprs = {
            "_pn_pace", "_pn_num", "_pn_bridge", "_pn_pov", "_pn_time", "_pn_dlg", "_bp_pace", "_bp_num", "_bp_dlg","POSITIVE_CRAFT_EXAMPLES[0]", "plastic_example", "platinum_example"}
        fstr_assign_re = re.compile(r'^\s*system(?:_prompt)?\s*=\s*f(["\']{1,3})(.*)', re.DOTALL)
        inline_role_re = re.compile(r'["\']role["\']\s*:\s*["\']system["\'].*?\bf["\']')
        violations = []
        for sub in ("services", "routers"):
            d = os.path.join(app_dir, sub)
            if not os.path.isdir(d):
                continue
            for fn in sorted(os.listdir(d)):
                if not fn.endswith(".py"):
                    continue
                path = os.path.join(d, fn)
                with open(path, encoding="utf-8") as f:
                    lines = f.read().splitlines()
                for idx, line in enumerate(lines):
                    if inline_role_re.search(line):
                        violations.append(f"{sub}/{fn}:{idx+1}: inline f-string system role")
                    m = re.match(r'^\s*system(?:_prompt)?\s*=\s*f(["\']{1,3})', line)
                    if m:
                        delim = m.group(1)
                        chunk = line[m.end():]
                        j = idx
                        while delim not in chunk and j + 1 < len(lines):
                            j += 1
                            chunk += "\n" + lines[j]
                        body = chunk.split(delim, 1)[0]
                        for expr in re.findall(r'\{([^{}]+)\}', body):
                            if expr.strip() not in allowed_exprs:
                                violations.append(f"{sub}/{fn}:{idx+1}: disallowed {{{expr.strip()}}}")
        self.assertEqual(violations, [], "\n".join(violations))

    def test_core_moshu_helpers_edge_cases(self):
        from app.services import moshu_service as ms
        edges = ["", "   \n\t  ", "a", "。", "……！？，；：“”"]
        for s in edges:
            self.assertEqual(ms.break_long_paragraphs(s), s)
            self.assertEqual(ms.extract_overused_phrases_local(s), [])
            de_ai = ms.run_de_ai_check(s)
            self.assertEqual(de_ai.get("score"), 100)
            self.assertIsInstance(ms.resolve_genre_track(s).get("key"), str)
            self.assertTrue(len(ms.detect_chapter_type(s)) > 0)
            msgs = ms.build_audit_repair_messages(s, [])
            self.assertEqual(len(msgs), 2)
            self.assertEqual(msgs[0]["role"], "system")

    def test_suspense_mystery_generic_keywords(self):
        from app.services.moshu_service import resolve_genre_track
        for label in ("死亡游戏", "轮回游戏", "规则怪谈", "密室逃生", "刑侦探案", "罪案推理"):
            self.assertEqual(resolve_genre_track(label)["key"], "suspense_mystery", label)
        self.assertEqual(resolve_genre_track("全民领主种田")["key"], "brainhole_farming")
        self.assertEqual(resolve_genre_track("玄幻修真")["key"], "upgrade_thrill")


    def test_backend_multiline_system_purity(self):
        import glob, re
        from pathlib import Path
        base = Path(__file__).resolve().parent.parent / "app"
        files = sorted(glob.glob(str(base / "services" / "*.py")) + glob.glob(str(base / "routers" / "*.py")))
        blk_re = re.compile(r'[\x27\x22]role[\x27\x22]\s*:\s*[\x27\x22]system[\x27\x22].*?\}', re.S)
        dyn_re = re.compile(r'f[\x27\x22]\x7c\.format\(')
        total = 0
        leaks = []
        for fp in files:
            s = Path(fp).read_text(encoding="utf-8")
            for m in blk_re.finditer(s):
                total += 1
                if dyn_re.search(m.group(0)):
                    ln = s[:m.start()].count("\n") + 1
                    leaks.append(f"{Path(fp).name}:{ln}")
        self.assertGreater(total, 20)
        self.assertEqual(leaks, [])

    def test_inline_action_length_targets_and_static_system(self):
        from app.services.moshu_service import build_inline_action_messages
        sel = "林舟把两块灵石推到柜沿，说：“剩下的三块，三天后补齐。”掌柜冷哼一声，把油纸包扔了过来。"
        m_exp = build_inline_action_messages("expand_detail", sel, "", "", "")
        m_rxn = build_inline_action_messages("add_reaction", sel, "", "", "")
        m_exp2 = build_inline_action_messages("expand_detail", sel * 4, "", "", "")
        self.assertEqual(m_exp[0]["content"], m_exp2[0]["content"])
        self.assertEqual(m_exp[0]["content"], m_rxn[0]["content"])
        self.assertIn("字数目标：约 79~110 字", m_exp[1]["content"])
        self.assertIn("字数目标：约 124~164 字", m_rxn[1]["content"])
        m_sh = build_inline_action_messages("shorten_pace", sel, "", "", "")
        m_rw = build_inline_action_messages("rewrite_variants", sel, "", "", "")
        m_cf = build_inline_action_messages("check_conflict", sel, "", "", "")
        self.assertEqual(m_exp[0]["content"], m_sh[0]["content"])
        self.assertEqual(m_exp[0]["content"], m_rw[0]["content"])
        self.assertIn("字数目标：约 22~31 字", m_sh[1]["content"])
        self.assertNotIn("字数目标", m_rw[1]["content"])
        self.assertIn("直接输出核查结论", m_cf[0]["content"])
        self.assertNotEqual(m_exp[0]["content"], m_cf[0]["content"])

    def test_chapter_outline_ledger_unit_locking_and_static_system(self):
        from app.services.moshu_service import build_chapter_outline_messages
        p = {"title": "潮钟当铺", "genre": "悬疑灵异 / 规则怪谈"}
        m_no = build_chapter_outline_messages(p, 2, "", "", ledger_text="")
        m_yes = build_chapter_outline_messages(p, 2, "", "", ledger_text="银元：2 枚")
        self.assertEqual(m_no[0]["content"], m_yes[0]["content"])
        self.assertNotIn("禁止自行改称近义词", m_no[1]["content"])
        self.assertIn("严格沿用账本/设定原文的货币与资源单位名称，禁止自行改称近义词", m_yes[1]["content"])

    def test_batch_and_single_outline_skip_whitespace_ledger(self):
        from app.services.moshu_service import build_chapter_outline_messages, build_batch_chapter_outlines_messages
        p = {"title": "潮钟当铺", "genre": "悬疑灵异 / 规则怪谈"}
        m_s_ws = build_chapter_outline_messages(p, 2, "", "", ledger_text="   \n\t  ")
        m_b_ws = build_batch_chapter_outlines_messages(p, 2, 3, "", ledger_text="   \n ")
        m_b_yes = build_batch_chapter_outlines_messages(p, 2, 3, "", ledger_text="银元：2 枚")
        self.assertNotIn("禁止自行改称近义词", m_s_ws[1]["content"])
        self.assertNotIn("禁止自行改称近义词", m_b_ws[1]["content"])
        self.assertIn("严格沿用账本/设定原文的货币与资源单位名称，禁止自行改称近义词", m_b_yes[1]["content"])
        self.assertEqual(m_b_ws[0]["content"], m_b_yes[0]["content"])

    def test_audit_repair_supports_de_ai_craft_category_with_static_system(self):
        from app.services.moshu_service import build_audit_repair_messages
        ma = build_audit_repair_messages("他停下脚步。", [{"severity": "low", "category": "去AI", "issue": "替换高频套话：她顿了顿", "evidence": "她顿了顿"}], genre="悬疑")
        mb = build_audit_repair_messages("另一段。", [{"severity": "medium", "category": "物态伤势", "issue": "银元重复收回"}], genre="玄幻")
        self.assertEqual(ma[0]["content"], mb[0]["content"])
        self.assertIn("去AI", ma[0]["content"])
        self.assertIn("logic|craft", ma[0]["content"])
        self.assertIn("她顿了顿", ma[1]["content"])

    def test_filter_audit_repair_issues_drops_unlisted_low_other_and_keeps_de_ai(self):
        from app.services.moshu_service import filter_audit_repair_issues
        out = filter_audit_repair_issues([
            {"severity": "low", "category": "其他", "issue": "忽略项"},
            {"severity": "low", "category": "去AI", "issue": "替换套话：她顿了顿"},
            {"severity": "medium", "category": "其他", "issue": "中优保留"},
        ])
        self.assertEqual(len(out), 2)
        self.assertEqual([x["category"] for x in out], ["去AI", "其他"])
        self.assertEqual(filter_audit_repair_issues([{"severity": "low", "category": "其他", "issue": "忽略"}]), [])

    def test_beat_expand_locks_ledger_unit_names_and_skips_whitespace(self):
        from app.services.moshu_service import build_beat_expand_messages
        kw = dict(
            beat={"index": 1, "title": "夜查", "goal": "核账", "word_target": 600},
            beat_index=0, total_beats=1, written_so_far="", platform_style="起点",
            style_block="", character_matrix="", lorebook_text="", benchmark_guide="",
            genre="历史权谋",
        )
        m_ws = build_beat_expand_messages(ledger_text="   \n\t  ", **kw)
        m_yes = build_beat_expand_messages(ledger_text="漕银：12两", **kw)
        self.assertEqual(m_ws[0]["content"], m_yes[0]["content"])
        self.assertNotIn("禁止自行改称近义词", m_ws[-1]["content"])
        self.assertIn("严格沿用账本/设定原文的货币与资源单位名称，禁止自行改称近义词", m_yes[-1]["content"])

    def test_close_loop_audit_strips_whitespace_ledger(self):
        from app.services.moshu_service import build_close_loop_audit_messages
        msgs = build_close_loop_audit_messages("测试", 1, "正文内容。", "", "", ledger_text="   \n\t  ")
        self.assertIn("（暂无）", msgs[-1]["content"])

    def test_director_pipeline_strips_whitespace_context_blocks(self):
        import asyncio
        from unittest.mock import AsyncMock, patch
        from app.services import agent_pipeline
        captured = []
        async def fake_cc(messages, **kwargs):
            captured.append(messages)
            return "{}"
        with patch.object(agent_pipeline, "chat_completion", side_effect=fake_cc):
            asyncio.run(agent_pipeline.run_director_pipeline(
                "他推门而入，灯芯微晃。",
                graph_context="   \n  ",
                character_matrix="\t  ",
                world_bible="  \n",
                ledger_text="   ",
                style_fingerprint=" \t ",
                auto_patch=False,
            ))
        self.assertTrue(captured)
        for msgs in captured:
            joined = "\n".join(str(m.get("content", "")) for m in msgs)
            self.assertNotIn("【本书目标文风规范参考】", joined)
            self.assertNotIn("【关键设定与图谱约束", joined)
            self.assertNotIn("【文风规范】", joined)
        critic_user = next(m[1]["content"] for m in captured if "主角数值与资产硬账本" in m[1]["content"])
        self.assertGreaterEqual(critic_user.count("（暂无）"), 3)

    def test_json_utils_and_self_rag_narrow_json_exceptions(self):
        from app.services.json_utils import parse_json_robust
        self.assertIsNone(parse_json_robust(chr(123)+"bad json"))
        self.assertEqual(parse_json_robust(chr(123)+chr(34)+"a"+chr(34)+": 1,"+chr(125)), {"a": 1})
        self.assertEqual(parse_json_robust(chr(123)+chr(34)+"a"+chr(34)+": [1, 2"), {"a": [1, 2]})


    def test_extract_report_fusion_lines_real_schema_and_poisons(self):
        from app.services.market_intel_service import extract_report_fusion_lines
        sample = {
            "summary_verdict": "节奏克制但信息差拉满",
            "commercial_packaging": {"logline": "旧案账房逆查全城", "goldfinger_grade": "A", "goldfinger_loop": "验伪得线索并耗费声望"},
            "world_and_characters": {"protagonist_profile": "冷静小吏", "world_hook": "大案连环"},
            "pacing_and_expectation": {"climax_cycle": "三章一反转"},
            "reusable_formulas": ["账目缺口->暗查->反制"],
            "reader_feedback_audit": {"poison_points": [{"issue": "前期降智反派过多"}]},
            "opening_hook": "SHOULD_NOT_BE_READ",
        }
        lines = extract_report_fusion_lines(sample)
        joined = " ".join(lines)
        self.assertIn("节奏克制但信息差拉满", joined)
        self.assertIn("验伪得线索并耗费声望", joined)
        self.assertIn("三章一反转", joined)
        self.assertIn("前期降智反派过多", joined)
        self.assertIn("原型参考（仅抽象性格与功能，禁照搬姓名/原设定）", joined)
        self.assertIn("世界框架参考（仅抽象层级与约束，禁照搬专名/地图）", joined)
        self.assertNotIn("SHOULD_NOT_BE_READ", joined)

    def test_fusion_refine_static_system_and_preserves_fields(self):
        import asyncio, json
        from unittest.mock import patch
        from app.routers import rag as rag_router
        captured = []
        async def fake_cc(messages, **kwargs):
            captured.append(messages)
            n = 1 if "1 套" in messages[1]["content"] else 2
            props = [{"title": f"新书{i}", "genre": "悬疑", "logline": "l", "goldfinger": "g", "conflict": "c", "fusion_notes": "fn", "viability_score": 84, "risk_audit": "注意后期节奏"} for i in range(n)]
            return json.dumps({"proposals": props}, ensure_ascii=False)
        p0 = {"title": "A", "genre": "悬疑", "logline": "la", "goldfinger": "ga", "conflict": "ca", "fusion_notes": "fna", "viability_score": 80, "risk_audit": "ra"}
        p1 = {"title": "B", "genre": "历史", "logline": "lb", "goldfinger": "gb", "conflict": "cb", "fusion_notes": "fnb", "viability_score": 78, "risk_audit": "rb"}
        from unittest.mock import MagicMock
        fake_cur = MagicMock(); fake_cur.lastrowid = 1
        fake_conn = MagicMock(); fake_conn.execute.return_value = fake_cur
        from contextlib import contextmanager
        @contextmanager
        def fake_db(): yield fake_conn
        with patch.object(rag_router, "chat_completion", side_effect=fake_cc), patch.object(rag_router, "db_session", fake_db):
            r1 = asyncio.run(rag_router.refine_fusion_proposals(rag_router.FusionRefineRequest(proposals=[p0, p1], selected_indices=[0], instruction="加强代价", source_books=["甲"])))
            r2 = asyncio.run(rag_router.refine_fusion_proposals(rag_router.FusionRefineRequest(proposals=[p0, p1], selected_indices=[0, 1], instruction="加强代价", source_books=["甲"])))
        self.assertEqual(captured[0][0]["content"], captured[1][0]["content"])
        self.assertIn("viability_score", captured[0][0]["content"])
        self.assertIn("risk_audit", captured[0][0]["content"])
        self.assertEqual(r1["proposals"][0]["viability_score"], 84)
        self.assertEqual(r1["proposals"][0]["risk_audit"], "注意后期节奏")
        self.assertEqual(r1["proposals"][1]["title"], "B")
        self.assertEqual(len(r2["proposals"]), 2)

    def test_fusion_prompts_enforce_originality_dedup_redline(self):
        from pathlib import Path
        root = Path(__file__).resolve().parents[1] / "app"
        mi_src = (root / "services" / "market_intel_service.py").read_text(encoding="utf-8")
        rag_src = (root / "routers" / "rag.py").read_text(encoding="utf-8")
        self.assertIn("原创去重/严禁照搬（红线）", mi_src)
        self.assertGreaterEqual(rag_src.count("原创去重/严禁照搬（红线）"), 2)
        self.assertIn("并在 risk_audit 中主动排查、标出并改写原方案中可能残留的任何参考书姓名或专名", rag_src)

    def test_outline_stage_slice_and_assemble_writer_memory(self):
        import os, tempfile
        from unittest.mock import patch
        from app import database as db_mod
        from app.services import memory_service
        total = nl_join = chr(10).join([
            "# 总大纲",
            "## 黄金三章",
            "| 章节 | 核心冲突 |",
            "| --- | --- |",
            "| 第1章 | 退婚逼压，觉醒残鼎 |",
            "| 第2章 | 宗门小比，藏拙反制 |",
            "| 第3章 | 秘境异变，首获线索 |",
            "## 长期主线",
            "主线推进至九霄天庭。",
        ])
        vols = chr(10).join([
            "## 第一卷：微末起势",
            "### 阶段一（第1-10章）：入局破局",
            "主角在底层坊市借残鼎立稳脚跟。",
            "### 阶段二（第11-20章）：外门风云",
            "夺得外门大比资格并查明家族内鬼。",
        ])
        s_ch1 = memory_service.select_outline_stage_slice(total, vols, 1)
        self.assertIn("阶段一（第1-10章）", s_ch1)
        self.assertIn("退婚逼压，觉醒残鼎", s_ch1)
        long_vols = vols + chr(10) + ("阶段铺垫细节。" * 40)
        s_ch15 = memory_service.select_outline_stage_slice(total, vols, 15)
        self.assertIn("阶段二（第11-20章）", s_ch15)
        s_long_15 = memory_service.select_outline_stage_slice(total, vols.replace("### 阶段一（第1-10章）：入局破局", "### 阶段一（第1-10章）：入局破局" + chr(10) + ("无关铺垫。" * 60)), 15, max_chars=260)
        self.assertIn("阶段二（第11-20章）", s_long_15)
        self.assertLessEqual(len(s_long_15), 260)
        with tempfile.TemporaryDirectory() as td:
            tmp_db = os.path.join(td, "test_moshu.db")
            with patch.object(db_mod, "DB_PATH", tmp_db):
                db_mod.init_db()
                with db_mod.db_session() as conn:
                    cur = conn.execute("INSERT INTO projects (title, genre, total_outline, volume_outlines, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?)", ("测试书", "玄幻", total, vols, "2026-12-26T00:00:00", "2026-12-26T00:00:00"))
                    pid = cur.lastrowid
                    ccur = conn.execute("INSERT INTO chapters (project_id, chapter_num, title, outline, content, updated_at) VALUES (?, ?, ?, ?, ?, ?)", (pid, 2, "藏拙", "小比反制", "", "2026-12-26T00:00:00"))
                    cid = ccur.lastrowid
                mem_on = memory_service.assemble_writer_memory(project_id=pid, chapter_id=cid, chapter_outline="小比反制", draft_text="", instruction="扩写", include_outline_context=True)
                self.assertIn("阶段一（第1-10章）", mem_on.get("outline_stage_context", ""))
                self.assertIn("宗门小比，藏拙反制", mem_on.get("outline_stage_context", ""))
                mem_off = memory_service.assemble_writer_memory(project_id=pid, chapter_id=cid, chapter_outline="小比反制", draft_text="", instruction="润色", include_outline_context=False)
                self.assertEqual(mem_off.get("outline_stage_context", ""), "")

    def test_prompts_forbid_forced_micro_actions(self):
        from pathlib import Path
        from app.services import moshu_service
        msgs = moshu_service.build_asset_messages({"title": "测试书", "genre": "都市", "target_platform": "番茄"}, "character_matrix", "")
        char_prompt = chr(10).join(m.get("content", "") for m in msgs)
        self.assertNotIn("每次出场必带", char_prompt)
        self.assertIn("严禁设定习惯性小动作/手部动作", char_prompt)
        self.assertIn("严禁设定口头禅/口癖", char_prompt)
        writer_src = (Path(__file__).resolve().parents[1] / "app" / "routers" / "writer.py").read_text(encoding="utf-8")
        self.assertNotIn("每轮台词必须夹带", writer_src)

    def test_engine_rules_json_parity(self):
        from pathlib import Path
        root = Path(__file__).resolve().parents[2]
        shared_bytes = (root / "shared" / "engine_rules.json").read_bytes()
        mobile_bytes = (root / "mobile_app" / "assets" / "engine_rules.json").read_bytes()
        self.assertEqual(shared_bytes, mobile_bytes)
        self.assertIn("搓了搓手指", shared_bytes.decode("utf-8"))

    def test_beat_sheet_prompt_budget_stays_compact_and_static_system(self):
        from app.services import moshu_service
        big_wb = "## 世界观规则" + chr(10) + ("灵气与境界设定细节。" * 800)
        big_cm = "## 角色卡" + chr(10) + ("陈砚务实算账不设习惯性微动作。" * 700)
        big_ol = "【总纲·黄金三章锚点】" + chr(10) + "第1章 废矿破局" + chr(10) + ("后续卷铺垫。" * 300)
        big_ch = "# 第1章 节拍表" + chr(10) + ("冲突推进节点。" * 300)
        big_dr = "已有正文草稿段落。" * 400
        m1 = moshu_service.build_writer_messages(mode="beat_sheet", platform_style="fanqie_fast", reference_focus="", target_words=2000, instruction="", draft_text=big_dr, selected_text="", chapter_outline=big_ch, reference_snippets=[], world_bible=big_wb, character_matrix=big_cm, outline_context=big_ol, genre="玄幻")
        m2 = moshu_service.build_writer_messages(mode="beat_sheet", platform_style="qidian_classic", reference_focus="", target_words=3500, instruction="加强节奏", draft_text=big_dr, selected_text="", chapter_outline="第2章", reference_snippets=[], world_bible=big_wb, character_matrix=big_cm, outline_context=big_ol, genre="玄幻")
        self.assertEqual(m1[0]["content"], m2[0]["content"])
        tot1 = sum(len(m["content"]) for m in m1)
        self.assertLessEqual(tot1, 6800)
        self.assertIn("第1章 废矿破局", m1[1]["content"])

    def test_writer_complete_task_persists_history_and_result(self):
        from pathlib import Path
        src = (Path(__file__).resolve().parents[1] / "app" / "routers" / "writer.py").read_text(encoding="utf-8")
        self.assertIn("writer_generate:director_craft", src)
        self.assertIn("writer_generate:{payload.mode}", src)
        self.assertIn(chr(34).join(["result={", "content", ": final_full"]), src)
        self.assertIn(chr(34).join(["result={", "content", ": final_text"]), src)
        self.assertIn("save_ai_history(", src)

    def test_beat_sheet_replaces_outline_preserves_content_and_backs_up_snapshot(self):
        import asyncio
        import json
        import tempfile
        from pathlib import Path
        from unittest import mock
        from app import database
        from app.models import WriterGenerateRequest
        from app.routers import writer as writer_router

        with tempfile.TemporaryDirectory() as td:
            db_path = Path(td) / "test.db"
            with mock.patch.object(database, "DB_PATH", db_path):
                database.init_db()
                with database.db_session() as conn:
                    conn.execute(
                        "INSERT INTO projects (id, title, genre, character_matrix, world_bible, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?)",
                        (99, "测试书", "玄幻", "主角：秦朗，性格务实。", "世界观测试", "2026-12-27T00:00:00", "2026-12-27T00:00:00"),
                    )
                    conn.execute(
                        "INSERT INTO chapters (id, project_id, chapter_num, title, outline, content, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?)",
                        (999, 99, 1, "第1章", "OLD_OUTLINE_WITH_LINYUE", "EXISTING_PROSE_KEEP_ME", "2026-12-27T00:00:00"),
                    )
                    conn.commit()

                class _FakeReq:
                    async def is_disconnected(self):
                        return False

                async def _fake_stream(*args, **kwargs):
                    yield "# 新节拍表\n"
                    yield "秦朗按计划入城。\n【骨架完】"

                async def _run():
                    req = WriterGenerateRequest(
                        project_id=99,
                        chapter_id=999,
                        mode="beat_sheet",
                        chapter_outline="OLD_OUTLINE_WITH_LINYUE",
                        draft_text="EXISTING_PROSE_KEEP_ME",
                        target_words=2000,
                    )
                    with mock.patch.object(writer_router, "stream_chat_completion", side_effect=_fake_stream):
                        resp = await writer_router.generate_content(req, _FakeReq())
                        events = []
                        async for chunk in resp.body_iterator:
                            s = chunk.decode("utf-8") if isinstance(chunk, (bytes, bytearray)) else str(chunk)
                            for line in s.splitlines():
                                if line.startswith("data: "):
                                    events.append(json.loads(line[6:]))
                        return events

                events = asyncio.run(_run())
                done_ev = [e for e in events if e.get("type") == "done"][-1]
                self.assertTrue(done_ev.get("outline_persisted"))
                self.assertIn("秦朗按计划入城", done_ev.get("content", ""))

                with database.db_session() as conn:
                    ch = conn.execute("SELECT outline, content FROM chapters WHERE id = 999").fetchone()
                    self.assertEqual(ch["outline"], "# 新节拍表\n秦朗按计划入城。\n【骨架完】")
                    self.assertEqual(ch["content"], "EXISTING_PROSE_KEEP_ME")
                    hist_kinds = [r["kind"] for r in conn.execute("SELECT kind FROM ai_generation_history WHERE chapter_id = 999").fetchall()]
                    self.assertIn("chapter_outline_snapshot", hist_kinds)
                    self.assertIn("writer_generate:beat_sheet", hist_kinds)
                    bt = conn.execute("SELECT result_json FROM background_tasks ORDER BY rowid DESC LIMIT 1").fetchone()
                    res_obj = json.loads(bt["result_json"])
                    self.assertTrue(res_obj.get("outline_persisted"))

        fe_src = (Path(__file__).resolve().parents[2] / "frontend" / "src" / "components" / "WriterWorkbench.tsx").read_text(encoding="utf-8")
        self.assertIn("mode !== 'partial_rewrite' && mode !== 'beat_sheet' && !appendMode", fe_src)
        self.assertNotIn("setChapterOutline((prev) => (prev ? prev + p.content : p.content))", fe_src)
        self.assertIn("setChapterOutline(generated);", fe_src)

    def test_upstream_alignment_and_pacing_budget(self):
        from pathlib import Path
        from app.services.moshu_service import (
            build_asset_messages,
            build_chapter_outline_messages,
            build_batch_chapter_outlines_messages,
            build_director_beat_plan_messages,
            build_writer_messages,
            compute_chapter_pacing_budget,
        )
        proj = {"title": "测试书", "genre": "玄幻", "logline": "测试核心梗"}
        vol_msgs = build_asset_messages(proj, "volume_outlines", "")
        self.assertIn("2,000~3,000 字/章", vol_msgs[1]["content"])
        self.assertIn("禁硬预设装酷口号台词", vol_msgs[1]["content"])
        self.assertIn("反常破绽/信息差线索", vol_msgs[1]["content"])
        ch_msgs = build_chapter_outline_messages(proj, 1, "试探", "")
        self.assertIn("2~3 个核心场次", ch_msgs[0]["content"])
        self.assertIn("反常破绽线索", ch_msgs[1]["content"])
        bt_msgs = build_batch_chapter_outlines_messages(proj, 1, 3, "")
        self.assertIn("2~3个核心场次", bt_msgs[0]["content"])
        dir_msgs = build_director_beat_plan_messages(chapter_outline="1. 冲突", target_words=2500, platform_style="qidian_classic", world_bible="", character_matrix="", prev_memory="", volume_memory="", benchmark_guide="", lorebook_text="", ledger_text="", instruction="")
        self.assertIn("禁硬预设装酷口号短台词", dir_msgs[0]["content"])
        tight_ov = compute_chapter_pacing_budget(1600, "1. 立危\n2. 压矛盾\n3. 反打\n4. 收获")
        self.assertEqual(tight_ov["mode"], "偏紧模式")
        self.assertIn("拆章建议", tight_ov["split_chapter_warning"])
        bal = compute_chapter_pacing_budget(2500, "1. 冲突\n2. 反打\n3. 落袋")
        self.assertEqual(bal["mode"], "均衡模式")
        exp = compute_chapter_pacing_budget(3600, "1. 冲突\n2. 博弈")
        self.assertEqual(exp["mode"], "偏宽模式")
        m1 = build_writer_messages("expand_outline", "qidian_classic", "balance", 1600, "", "", "", "1. A\n2. B\n3. C\n4. D", [], "", "", genre="玄幻")
        m2 = build_writer_messages("expand_outline", "qidian_classic", "balance", 3600, "", "", "", "1. A\n2. B", [], "", "", genre="玄幻")
        self.assertEqual(m1[0]["content"], m2[0]["content"])
        self.assertIn("【本章字数与节奏预算】", m1[1]["content"])
        self.assertIn("拆章建议", m1[1]["content"])
        self.assertIn("偏宽模式", m2[1]["content"])
        root = Path(__file__).resolve().parents[2]
        self.assertEqual((root / "shared" / "engine_rules.json").read_bytes(), (root / "mobile_app" / "assets" / "engine_rules.json").read_bytes())
