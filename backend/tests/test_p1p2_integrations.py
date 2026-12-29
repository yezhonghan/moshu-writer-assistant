"""Offline regression tests for P1/P2 hardening, crawlers, drought square, and system logs."""

from datetime import datetime
import json
import unittest
from pathlib import Path

from _test_helpers import IsolatedDbTestCase, config, database  # noqa: E402
from app.services.rank_crawler_service import parse_fanqie_rank_html  # noqa: E402
from app.services.task_manager import complete_task, create_task, update_task  # noqa: E402


class TestP1P2HardeningAndIntegrations(IsolatedDbTestCase):
    db_filename = "test_p1p2.db"

    def test_dynamic_font_fallback_and_cache_on_rotated_pua(self):
        """P2-2: 静态表失效（未知PUA>15%）时自动拉取HTML字体映射并缓存，失败时才打告警。"""
        from unittest.mock import patch
        from app.services import fanqie_font_decoder as ffd
        from app.services.trend_deconstruct_service import _extract_fanqie_reader_text_from_html

        # Use PUA codepoints outside static U+E3E8..U+E55B so static decoder sees 100% unknown PUA
        rotated_title = "星海剑尊"
        rotated_author = "北冥鱼"
        rotated_prose = "林渊推开青石门，只见大堂之中众人神色各异，他平静说道：今日这笔账当面算清。"
        all_chars = list(dict.fromkeys(rotated_title + rotated_author + rotated_prose))
        char_to_pua = {ch: chr(0xE600 + i) for i, ch in enumerate(all_chars)}
        dyn_map = {ord(pua_ch): ch for ch, pua_ch in char_to_pua.items()}

        def _enc_rot(s: str) -> str:
            return "".join(char_to_pua.get(c, c) for c in s)

        rank_html = (
            '<style>@font-face{font-family:"rotV2";src:url("https://cdn.example.com/fonts/rotated_v2.woff2")}</style>'
            '<script>window.__INITIAL_STATE__ = '
            + json.dumps(
                {
                    "rankList": [
                        {
                            "bookId": "7599990001",
                            "bookName": _enc_rot(rotated_title),
                            "author": _enc_rot(rotated_author),
                            "categoryName": "玄幻",
                            "readCount": "50.2万",
                        }
                    ]
                },
                ensure_ascii=False,
            )
            + ";</script>"
        )

        with patch.object(ffd, "fetch_dynamic_font_map", return_value=dyn_map) as mock_fetch:
            parsed = parse_fanqie_rank_html(rank_html, top_n=5)
            self.assertEqual(len(parsed), 1)
            self.assertEqual(parsed[0]["title"], rotated_title)
            self.assertEqual(parsed[0]["author"], rotated_author)
            # Multiple fields share the same font URL -> fetched once and served from cache
            self.assertEqual(mock_fetch.call_count, 1)

            reader_html = (
                '<style>@font-face{src:url("https://cdn.example.com/fonts/rotated_v2.woff2")}</style>'
                f'<div class="muye-reader-content"><p>{_enc_rot(rotated_prose)}</p></div>'
            )
            decoded_prose = _extract_fanqie_reader_text_from_html(reader_html)
            self.assertIn("林渊推开青石门", decoded_prose)
            self.assertEqual(mock_fetch.call_count, 1)

        # When dynamic fetch is unavailable and unknown_ratio > 0.15, warning must be logged
        ffd.clear_dynamic_font_cache()
        with patch.object(ffd, "fetch_dynamic_font_map", return_value=None):
            with self.assertLogs(ffd.logger, level="WARNING") as cm:
                ffd.decode_fanqie_checked(
                    _enc_rot(rotated_title),
                    html='<style>@font-face{src:url("https://cdn.example.com/fonts/dead.woff2")}</style>',
                    context="rank",
                )
            self.assertTrue(any("decode quality low" in msg for msg in cm.output))

    def test_flag_high_heat_for_review_and_ai_second_pass_integration(self):
        """高赞评论筛选与 AI 二次情绪复核接入：纠正反话误判并同步刷新段落热评与数据库。"""
        import asyncio
        from unittest.mock import AsyncMock, patch
        from app.services import comment_crawler_service as ccs
        from app.services import trend_deconstruct_service as tds

        book_key = "qidian:high_heat_999"
        # 1. flag_high_heat_for_review filters strictly by threshold
        sample_comments = [
            {"likes": 3, "content": "打卡", "sentiment": "neutral"},
            {"likes": 45, "content": "作者这波太毒了，害我熬夜看到凌晨三点哈哈", "sentiment": "negative"},
            {"like_count": 12, "content": "节奏拉满", "sentiment": "positive"},
        ]
        self.assertEqual(ccs.flag_high_heat_for_review(sample_comments, threshold=10), [1, 2])

        # 2. Seed persisted paragraph comments with a misclassified plot_hole due to sarcastic comment
        ch_body = "林渊一刀斩断锁链，门外铁骑骤停，火把映红半边长街。"
        ccs._save_chapter_paragraph_comments(
            book_key,
            1,
            "ch_1",
            [
                {
                    "para_index": 0,
                    "segment_id": 1,
                    "comment_count": 38,
                    "sentiment": "plot_hole",
                    "top_comments": [
                        {
                            "author": "书友A",
                            "likes": 88,
                            "content": "毒死我了这反转根本停不下来，今晚不睡了",
                            "sentiment": "negative",
                        }
                    ],
                }
            ],
            replace_chapter=True,
        )
        para_by_ch = {1: ccs.load_persisted_chapter_comments(book_key, 1)}
        reviews_payload = {
            "reviews": [
                {
                    "review_id": "r1",
                    "likes": 60,
                    "rating": 5.0,
                    "sentiment": "negative",
                    "content": "开头毒点劝退都是假的，三刷真香封神",
                },
                {
                    "review_id": "r2",
                    "likes": 2,
                    "rating": 4.0,
                    "sentiment": "positive",
                    "content": "不错",
                },
            ],
            "positive_count": 1,
            "negative_count": 1,
            "top_positive": [],
            "top_negative": [],
        }

        # targets order: [0]=review r1 (60 likes), [1]=para comment (88 likes); low-like r2 skipped
        mock_llm = AsyncMock(
            return_value={
                "verdicts": [
                    {"id": 0, "sentiment": "positive"},
                    {"id": 1, "sentiment": "positive"},
                ]
            }
        )
        with patch.object(tds, "chat_completion_json", new=mock_llm):
            res = asyncio.run(
                tds._reverify_high_heat_reader_feedback(book_key, reviews_payload, para_by_ch, threshold=10)
            )

        self.assertEqual(res["flagged"], 2)
        self.assertEqual(res["updated"], 2)
        self.assertEqual(reviews_payload["positive_count"], 2)
        self.assertEqual(reviews_payload["negative_count"], 0)
        self.assertEqual(reviews_payload["top_positive"][0]["review_id"], "r1")
        self.assertEqual(para_by_ch[1][0]["sentiment"], "highlight")

        heat, verdict, is_hole = ccs.annotate_exemplar_with_reader_heat(book_key, 1, ch_body, ch_body)
        self.assertEqual(heat, 38)
        self.assertFalse(is_hole)
        self.assertIn("读者实测高光", verdict)

    def test_confidence_label_isolation_and_trend_job_rehydration(self):
        """P2-5: confidence 不被 LLM 输出劫持，且重启后中断的 batch 任务重建为可识别错误态。"""
        import asyncio
        from unittest.mock import AsyncMock, patch
        from app.services import trend_deconstruct_service as tds

        self.assertTrue(tds._resolve_confidence_label("high_fulltext").startswith("fulltext_verified"))
        self.assertTrue(tds._resolve_confidence_label("medium_online").startswith("online_verified"))
        self.assertTrue(tds._resolve_confidence_label("low_metadata").startswith("low_metadata_derived"))

        with database.db_session() as conn:
            lid = conn.execute(
                "INSERT INTO rank_lists (source_name, url, platform, created_at) VALUES ('测试榜', 'https://www.qidian.com/rank/hotsales/', 'qidian', '2026-12-19T20:00:00')"
            ).lastrowid
            iid = conn.execute(
                "INSERT INTO rank_items (list_id, rank_num, book_id, title, author, category, book_url) VALUES (?, 1, '12345', '推演隔离测试', '作者', '玄幻', 'https://www.qidian.com/book/12345/')",
                (lid,),
            ).lastrowid

        # Even if LLM sneaks in a bogus confidence field, authoritative low_metadata confidence wins
        bogus_llm = {
            "summary_verdict": "基于元数据推演",
            "confidence": "fulltext_verified: 伪造标签",
            "reusable_formulas": ["三段式打脸公式"],
            "style_dna_rules": ["短句为主"],
            "reader_feedback_audit": {"poison_points": [{"location": "开篇", "issue": "可能慢热"}]},
        }
        with (
            patch.object(tds, "_fetch_chapters_range", new=AsyncMock(return_value=([], "metadata_only_fallback"))),
            patch.object(tds, "_collect_reader_feedback_for_deconstruct", new=AsyncMock(return_value=(None, {}))),
            patch.object(tds, "chat_completion", new=AsyncMock(return_value=json.dumps(bogus_llm, ensure_ascii=False))),
        ):
            report_res = asyncio.run(tds.deconstruct_rank_item(iid, chapter_count=3, try_online_fetch=False))

        rep_obj = report_res["report"]
        self.assertEqual(rep_obj["confidence_level"], "low_metadata")
        self.assertTrue(rep_obj["confidence"].startswith("low_metadata_derived:"))
        self.assertTrue(rep_obj["reusable_formulas"][0].startswith(tds._LOW_METADATA_CONFIDENCE_NOTE))

        # Startup rehydration converts interrupted running/queued batch_deconstruct tasks, skips terminal ones
        create_task(task_id="job_running_1", task_type="batch_deconstruct", title="批量拆书1")
        update_task("job_running_1", status="running", progress=45, detail="2/5")
        create_task(task_id="job_done_1", task_type="batch_deconstruct", title="批量拆书2")
        complete_task("job_done_1", detail="done")

        tds.TREND_JOBS.clear()
        rebuilt = tds.rehydrate_trend_jobs_from_task_store()
        self.assertEqual(rebuilt, 1)
        self.assertIn("job_running_1", tds.TREND_JOBS)
        self.assertEqual(tds.TREND_JOBS["job_running_1"]["stage"], "error")
        self.assertEqual(tds.TREND_JOBS["job_running_1"]["error"], "interrupted_by_restart")
        self.assertNotIn("job_done_1", tds.TREND_JOBS)

    def test_rag_mmr_dedup_selects_diverse_chunks(self):
        """P2-4: 真 MMR 去重应跳过与已选片段高冗余/相邻的切片，优先召回不同场景的多样化切片。"""
        import asyncio
        from app.services.rag_service import ingest_novel, search_chunks

        novel = (
            "第一章 剑试外门\n"
            "林渊拔出断剑踏入演武场，剑气横扫青石广场，外门弟子惊退三步。\n"
            "---\n"
            "林渊拔出断剑踏入演武场，剑气横扫青石广场，执事长老惊退三步。\n\n"
            "第二章 宗门秘库\n"
            "长老当众质疑资质，林渊从袖中拍出宗主紫金令符，藏经阁众执事噤若寒蝉，剑气余波震落檐瓦。\n"
        ).encode("utf-8")
        res = asyncio.run(ingest_novel("MMR测试书", "作者", "mmr.txt", novel, auto_tag=False, overwrite=True))
        hits = asyncio.run(
            search_chunks(
                query="林渊 断剑 演武场 青石广场 剑气",
                book_ids=[res["id"]],
                top_k=2,
                mmr_dedup=True,
            )
        )
        self.assertEqual(len(hits), 2)
        chapters = [h["chapter_title"] for h in hits]
        self.assertIn("第一章 剑试外门", chapters)
        self.assertIn("第二章 宗门秘库", chapters)

    def test_agent_pipeline_critical_patch_no_fuzzy_and_reverify_rollback(self):
        """P1-4: logic/ooc 补丁禁模糊匹配；补丁后复核若 high 问题仍存在则自动回滚。"""
        import asyncio
        from unittest.mock import AsyncMock, patch
        from app.services.agent_pipeline import (
            _reverify_logic_ooc_patches,
            apply_non_overlapping_surgical_patches,
        )

        text = (
            "第一段：林渊此刻只有炼气三层修为，面对筑基修士只能转身就逃。\n\n"
            "第二段：他眼神微眯，指节发白，心中顿时感到一丝慌乱。"
        )
        patches = [
            # Slight mismatch in middle ("炼气五层" vs "炼气三层") -> only fuzzy/anchor could match, MUST be skipped for logic
            {
                "issue_type": "logic",
                "original_excerpt": "林渊此刻只有炼气五层修为，面对筑基修士只能转身就逃。",
                "revised_excerpt": "林渊强催禁术撤步急退。",
                "reason": "境界前后矛盾",
            },
            # Fuzzy match allowed for de_ai
            {
                "issue_type": "de_ai",
                "original_excerpt": "他眼神微眯，指节发白，心中顿时泛起一丝慌乱。",
                "revised_excerpt": "他指腹抵住剑鞘，呼吸压低半拍。",
                "reason": "去套壳词",
            },
        ]
        patched, applied = apply_non_overlapping_surgical_patches(text, patches)
        self.assertEqual(len(applied), 1)
        self.assertEqual(applied[0]["issue_type"], "de_ai")
        self.assertIn("炼气三层修为", patched)

        # Post-patch re-verification rolls back persistent high logic issue
        orig_seg = "林渊此刻只有炼气三层修为，面对筑基修士只能转身就逃。"
        rev_seg = "林渊一拳轰退筑基修士，顺手夺过灵石。"
        patched_text = f"第一段：{rev_seg}\n\n第二段：他指腹抵住剑鞘。"
        applied_list = [
            {
                "id": 1,
                "issue_type": "logic",
                "original_excerpt": orig_seg,
                "revised_excerpt": rev_seg,
                "reason": "跨大境界反杀越界",
                "applied": True,
            }
        ]
        mock_critic = AsyncMock(
            return_value=json.dumps(
                {"persisting": [{"patch_id": 1, "severity": "high", "detail": "炼气三层仍越界秒杀筑基"}]},
                ensure_ascii=False,
            )
        )
        with patch("app.services.agent_pipeline.chat_completion", new=mock_critic):
            final_text, final_patches, meta = asyncio.run(
                _reverify_logic_ooc_patches(patched_text, applied_list, context_hint="禁止跨大境界秒杀")
            )

        self.assertEqual(meta["checked"], 1)
        self.assertEqual(meta["rolled_back_ids"], [1])
        self.assertFalse(meta["verified"])
        self.assertFalse(final_patches[0]["applied"])
        self.assertIn("回滚", final_patches[0]["rollback_reason"])
        self.assertIn(orig_seg, final_text)
        self.assertNotIn(rev_seg, final_text)

    def test_stream_reasoning_token_headroom_and_empty_length_retry(self):
        """推理模型流式输出应获得充裕预算；若思考耗光 max_tokens 导致正文为空，自动放开上限重试。"""
        import asyncio
        from types import SimpleNamespace
        from unittest.mock import patch
        from app.services import llm_service

        calls = []

        class _FakeAsyncIter:
            def __init__(self, chunks):
                self._items = iter(chunks)

            def __aiter__(self):
                return self

            async def __anext__(self):
                try:
                    return next(self._items)
                except StopIteration:
                    raise StopAsyncIteration

        def _chunk(text, finish_reason=None):
            return SimpleNamespace(
                usage=None,
                choices=[SimpleNamespace(finish_reason=finish_reason, delta=SimpleNamespace(content=text))],
            )

        class _FakeCompletions:
            async def create(self, **kwargs):
                calls.append(dict(kwargs))
                if len(calls) == 1:
                    # Pass 1: reasoning consumes entire max_tokens cap -> zero visible prose
                    return _FakeAsyncIter([_chunk("<think>深度推理过程</think>", finish_reason="length")])
                # Pass 2: uncapped retry succeeds with visible prose
                return _FakeAsyncIter([_chunk("林寒推开石门。", finish_reason="stop")])

        fake_client = SimpleNamespace(chat=SimpleNamespace(completions=_FakeCompletions()))

        async def _run():
            out = []
            async for tok in llm_service.stream_chat_completion(
                [{"role": "user", "content": "写一段"}],
                max_tokens=720,
                tier="writer",
            ):
                out.append(tok)
            return "".join(out)

        with (
            patch.object(llm_service, "load_settings", return_value={"llm_api_key": "k", "llm_model": "deepseek-reasoner"}),
            patch.object(llm_service, "_get_llm_client", return_value=(fake_client, "deepseek-reasoner")),
        ):
            result = asyncio.run(_run())

        self.assertEqual(result, "林寒推开石门。")
        self.assertEqual(len(calls), 2)
        self.assertGreaterEqual(calls[0]["max_tokens"], 2400)
        self.assertNotIn("max_tokens", calls[1])

    def test_regular_writer_voices_recalls_dynamic_beat_budget_and_single_hit_gate(self):
        """普通模式注入声纹/自书回忆；导演拍动态余量配平；单个黑名单词也触发微去AI闸门。"""
        import asyncio
        from unittest.mock import AsyncMock, patch
        from app.routers import writer as writer_router
        from app.services.moshu_service import build_writer_messages

        msgs = build_writer_messages(
            mode="expand_outline",
            platform_style="qidian_classic",
            reference_focus="rhythm_action",
            target_words=1800,
            instruction="推进交易",
            draft_text="",
            selected_text="",
            chapter_outline="林寒交接药草",
            reference_snippets=[],
            world_bible="",
            character_matrix="",
            character_voices="- **林寒** | 口癖：价钱不对",
            self_book_recalls=[{"chapter_num": 2, "chapter_title": "黑市", "content": "上回他留了一枚残缺木牌。"}],
        )
        self.assertIn("价钱不对", msgs[1]["content"])
        self.assertIn("残缺木牌", msgs[1]["content"])

        # Dynamic beat budget absorbs prior over/under-writes
        self.assertEqual(
            writer_router._compute_beat_word_budget(450, total_target_words=2000, written_chars=1300, remaining_beats=1),
            700,
        )
        self.assertEqual(
            writer_router._compute_beat_word_budget(450, total_target_words=2000, written_chars=1950, remaining_beats=1),
            220,
        )

        # Single blacklist hit must trigger micro de-AI gate (no longer skipped by <2)
        bad_single = "林寒把茶碗推远两寸，嘴角微微上扬：“价钱不对。”"
        mock_json = AsyncMock(
            return_value={
                "patches": [
                    {
                        "original": "嘴角微微上扬：“价钱不对。”",
                        "revised": "指腹敲了下碗沿：“价钱不对。”",
                    }
                ]
            }
        )
        with patch.object(writer_router, "chat_completion_json", new=mock_json):
            refined, score, applied, _rep = asyncio.run(writer_router._run_beat_de_ai_gate(bad_single, enabled=True))
        self.assertEqual(applied, 1)
        self.assertIn("指腹敲了下碗沿", refined)
        self.assertGreaterEqual(score, 95)

    def test_rag_sql_filter_pushdown_and_cross_genre_local_tags(self):
        """RAG style_filter/tags 必须下推到 SQL 层（不被未过滤前160挤掉），且跨题材本地规则生效。"""
        import asyncio
        from app.services.rag_service import analyze_chunk_local, ingest_novel, search_chunks

        meta = analyze_chunk_local("朝堂党争暗潮汹涌，御史递上弹劾密奏，借刀杀人设下账册死局。")
        self.assertIn("权谋设局", meta["tags"])

        # Build 170 filler chunks containing '林渊' with 0 action cues, then 1 high-action chunk at index 170
        ch_blocks = []
        for i in range(1, 171):
            ch_blocks.append(f"第{i}章 闲谈\n林渊坐在茶肆里安静喝茶，望着窗外云卷云舒，回忆童年往事。")
        ch_blocks.append(
            "第171章 破阵血战\n"
            "林渊暴起踢飞长刀，冲上去一拳砸翻死士，转身挥剑劈砍，接连横扫击退围攻，顺势夺刀反杀！\n"
            "他纵身跃起劈落，顺手踹开木门冲出重围。"
        )
        raw_bytes = "\n\n".join(ch_blocks).encode("utf-8")
        res = asyncio.run(ingest_novel("过滤下推测试书", "作者", "pushdown.txt", raw_bytes, auto_tag=False, overwrite=True))
        hits = asyncio.run(
            search_chunks(
                query="林渊",
                book_ids=[res["id"]],
                style_filter="high_action",
                tags=["战斗"],
                top_k=3,
            )
        )
        self.assertEqual(len(hits), 1)
        self.assertIn("破阵血战", hits[0]["chapter_title"])

    def test_mid_chapter_hotspot_exemplar_sampling_and_continue_parity(self):
        """高光采样必须保留章中段热点高潮；续拆>=6章启用 Map-Reduce 与高赞复核。"""
        import asyncio
        from unittest.mock import AsyncMock, patch
        from app.services import trend_deconstruct_service as tds

        paras = [f"第{i}段开篇铺垫：众人闲聊等待大比开始。" * 2 for i in range(1, 12)]
        climax = "第12段核心反转：林渊亮出宗主紫金令符，一剑劈碎擂台阵石，执事长老当场跪地赔罪，全场鸦雀无声！" * 2
        paras.append(climax)
        paras.extend([f"第{i}段收尾过渡：众人散去留下余波。" * 2 for i in range(13, 24)])
        full_ch = "\n\n".join(paras)

        sampled = tds._sample_chapter_for_exemplars(
            full_ch,
            para_rows=[{"para_index": 11, "comment_count": 48, "sentiment": "highlight"}],
            max_chars=1200,
        )
        self.assertIn("宗主紫金令符", sampled)
        self.assertIn("第1段开篇铺垫", sampled)
        self.assertIn("第23段收尾过渡", sampled)

        # Continue deconstruction with 6 chapters uses Map-Reduce & updates confidence
        rid = tds._upsert_book_report_record(
            book_key="qidian:cont_test_1",
            platform="qidian",
            book_id="777",
            book_url="https://www.qidian.com/book/777/",
            title="续拆测试书",
            author="测试",
            category="玄幻",
            status="done",
            progress=100,
            chapters_analyzed=3,
            source_mode="online_free_chapters",
            report_json=json.dumps({"summary_verdict": "前三章立危扎实", "chapter_beats": [{"chapter_num": 3, "title": "第3章"}]}, ensure_ascii=False),
        )
        cont_chapters = [
            {"chapter_num": i, "title": f"第{i}章", "content": f"第{i}章正文：林渊继续推进主线冲突。" * 15, "chapter_id": str(i)}
            for i in range(4, 10)
        ]

        async def _fake_json(msgs, **kwargs):
            return {
                "batch_carryover": "主线推进至内门大比",
                "beats": [
                    {"chapter_num": int(m.group(1)), "title": f"第{m.group(1)}章", "role": "高潮", "conflict": "比试", "payoff": "胜出", "hook": "悬念", "pacing_score": 8}
                    for m in [__import__("re").search(r"第 (\d+) 章", line) for line in msgs[1]["content"].splitlines()]
                    if m
                ],
            }

        with (
            patch.object(tds, "_fetch_chapters_range", new=AsyncMock(return_value=(cont_chapters, "online_free_chapters"))),
            patch.object(tds, "_collect_reader_feedback_for_deconstruct", new=AsyncMock(return_value=(None, {}))),
            patch.object(tds, "_reverify_high_heat_reader_feedback", new=AsyncMock(return_value={"flagged": 0, "updated": 0})) as mock_rev,
            patch.object(tds, "chat_completion_json", side_effect=_fake_json),
            patch.object(tds, "chat_completion", new=AsyncMock(return_value=json.dumps({"updated_summary_verdict": "中段节奏紧凑", "new_chapter_beats": []}, ensure_ascii=False))),
            patch.object(tds, "_extract_and_save_exemplars", new=AsyncMock(return_value=1)),
        ):
            out = asyncio.run(tds._run_continue_deconstruct(rid, add_chapters=6, try_online_fetch=True))

        self.assertEqual(mock_rev.await_count, 1)
        rep = out["report"]
        self.assertTrue(rep["confidence"].startswith("online_verified:"))
        self.assertTrue(rep["map_reduce_coverage"]["enabled"])
        self.assertEqual(rep["map_reduce_coverage"]["total"], 2)
        self.assertEqual(len(rep["chapter_beats"]), 7)  # ch 3 + ch 4..9

    def test_bidirectional_rag_and_benchmark_bridge(self):
        """参考书库一键转对标标杆（含范本绑定项目）与趋势拆书章节回流参考书库双向互通。"""
        import asyncio
        from app.services.memory_service import load_benchmark_exemplars, load_benchmark_pacing_guide
        from app.services.rag_service import ingest_novel
        from app.services import trend_deconstruct_service as tds

        now = "2026-12-19T22:00:00"
        novel = (
            "第一章 剑鸣山门\n"
            "林渊一剑劈碎测灵碑，剑气纵横三丈，长老霍然起身：‘怎么可能！’\n"
            "他收剑入鞘，袖口残灰簌簌落地，周围外门弟子齐刷刷倒退半步，眼神从轻蔑转为惊惧。\n\n"
            "第二章 暗潮\n"
            "他回到石屋，摩挲着袖中残缺铜镜，窗外忽然响起轻缓脚步声，门缝底下悄然滑进半张染血密信。\n"
        ).encode("utf-8")
        book = asyncio.run(ingest_novel("双向打通测试书", "作者甲", "bridge.txt", novel, auto_tag=False, overwrite=True))
        macro_rep = {
            "story_overview": "废柴逆袭快节奏爽文",
            "deconstruction_dimensions": {
                "genre_positioning": "东方玄幻",
                "pacing_rhythm": "每2章一小高潮",
                "thrill_mechanism": "信息差打脸",
            },
            "style_and_techniques": "- 动作短句控制在14字以内\n- 用器物声响代替情绪直述",
            "golden_three_chapters": "- 第1章：立危破局三步走",
        }
        with database.db_session() as conn:
            conn.execute("UPDATE rag_books SET book_report = ? WHERE id = ?", (json.dumps(macro_rep, ensure_ascii=False), book["id"]))
            pid = conn.execute(
                "INSERT INTO projects (title, genre, created_at, updated_at) VALUES ('对标绑定测试书', '玄幻', ?, ?)",
                (now, now),
            ).lastrowid

        promoted = tds.promote_rag_book_to_benchmark(book["id"], project_id=pid)
        self.assertTrue(promoted["ok"])
        self.assertGreaterEqual(promoted["exemplars_count"], 1)
        with database.db_session() as conn:
            proj_row = conn.execute("SELECT benchmark_report_id FROM projects WHERE id = ?", (pid,)).fetchone()
        self.assertEqual(proj_row["benchmark_report_id"], promoted["report_id"])
        guide = load_benchmark_pacing_guide(promoted["report_id"])
        self.assertIn("动作短句控制在14字以内", guide)
        ex = load_benchmark_exemplars(promoted["report_id"], limit=2)
        self.assertGreaterEqual(len(ex), 1)

        # Reverse direction: sync trend report chapters back into RAG library
        rid2 = tds._upsert_book_report_record(
            book_key="qidian:sync_rag_888",
            platform="qidian",
            book_id="888",
            title="趋势回流测试书",
            author="作者乙",
            status="done",
            progress=100,
        )
        tds._save_deconstruct_chapters(
            "qidian:sync_rag_888",
            rid2,
            [{"chapter_num": 1, "title": "第1章 初入黑市", "content": "林渊走进黑市石廊，袖中木牌微颤。" * 8}],
            "online_free_chapters",
        )
        synced = asyncio.run(tds.sync_report_to_rag_library(rid2))
        self.assertTrue(synced["ok"])
        self.assertEqual(synced["chapters_synced"], 1)
        refreshed = tds.get_book_report(rid2)
        self.assertEqual(refreshed["rag_book_id"], synced["rag_book_id"])

    def test_same_book_no_re_deconstruct_only_append_across_boards_and_self_import(self):
        """同平台跨榜单与自己导入同一本书不能重拆，只能复用或接着已有记录追加后续章节。"""
        import asyncio
        from unittest.mock import AsyncMock, patch
        from app.routers.trends import _save_rank_list_and_items
        from app.services.rag_service import ingest_novel
        from app.services import trend_deconstruct_service as tds

        # 1. Create List A (Qidian), List B (Qidian), and List C (Fanqie, cross-platform control)
        l_a = _save_rank_list_and_items(
            "起点月票榜", "https://qidian.com/rank/a", "qidian", 20, 200, "ok",
            [{"rank_num": 1, "title": "赤心长生", "author": "青衫客", "book_id": "555001", "synopsis": "修仙慢热"}]
        )
        l_b = _save_rank_list_and_items(
            "起点畅销榜", "https://qidian.com/rank/b", "qidian", 20, 200, "ok",
            [{"rank_num": 3, "title": "《赤心长生》", "author": "青衫客", "book_id": "555001", "synopsis": "修仙慢热"}]
        )
        l_c = _save_rank_list_and_items(
            "番茄推荐榜", "https://fanqienovel.com/rank/c", "fanqie", 20, 200, "ok",
            [{"rank_num": 2, "title": "赤心长生", "author": "另一作者", "book_id": "999001", "synopsis": "不同书"}]
        )
        item_a = l_a["items"][0]["id"]
        item_b = l_b["items"][0]["id"]
        item_c = l_c["items"][0]["id"]

        # 2. First deconstruct on List A (ch 1..3)
        ch_1_3 = [
            {"chapter_num": i, "title": f"第{i}章", "content": f"第{i}章正文内容测试赤心长生。" * 15, "chapter_id": str(i)}
            for i in range(1, 4)
        ]

        async def _fake_fetch_range(**kwargs):
            s = int(kwargs.get("start_chapter", 1))
            e = int(kwargs.get("end_chapter", 3))
            chs = [
                {"chapter_num": n, "title": f"第{n}章", "content": f"第{n}章正文内容测试赤心长生。" * 15, "chapter_id": str(n)}
                for n in range(s, e + 1)
            ]
            return chs, "online_free_chapters"

        with (
            patch.object(tds, "_fetch_chapters_range", side_effect=_fake_fetch_range) as mock_fetch,
            patch.object(tds, "_collect_reader_feedback_for_deconstruct", new=AsyncMock(return_value=(None, {}))),
            patch.object(tds, "_reverify_high_heat_reader_feedback", new=AsyncMock(return_value={"flagged": 0, "updated": 0})),
            patch.object(tds, "chat_completion", new=AsyncMock(return_value=json.dumps({
                "summary_verdict": "开篇扎实",
                "chapter_beats": [{"chapter_num": 1, "title": "第1章"}, {"chapter_num": 2, "title": "第2章"}, {"chapter_num": 3, "title": "第3章"}],
            }, ensure_ascii=False))),
            patch.object(tds, "_extract_and_save_exemplars", new=AsyncMock(return_value=1)),
        ):
            r1 = asyncio.run(tds.deconstruct_rank_item(item_a, chapter_count=3, try_online_fetch=True))
        rid = r1["report_id"]
        self.assertEqual(mock_fetch.call_count, 1)

        # List B rank_item was automatically synced, while Fanqie List C stays untouched
        with database.db_session() as conn:
            row_b = conn.execute("SELECT chapters_analyzed, deconstruct_report FROM rank_items WHERE id = ?", (item_b,)).fetchone()
            row_c = conn.execute("SELECT chapters_analyzed FROM rank_items WHERE id = ?", (item_c,)).fetchone()
        self.assertEqual(row_b["chapters_analyzed"], 3)
        self.assertTrue(bool(row_b["deconstruct_report"]))
        self.assertEqual(row_c["chapters_analyzed"], 0)

        # 3. Newly scanned List D immediately inherits existing report at insert time
        l_d = _save_rank_list_and_items(
            "起点飙升榜", "https://qidian.com/rank/d", "qidian", 20, 200, "ok",
            [{"rank_num": 5, "title": "赤心长生", "author": "青衫客", "book_id": "555001", "synopsis": "修仙慢热"}]
        )
        self.assertEqual(l_d["items"][0]["chapters_analyzed"], 3)

        # 4. Clicking deconstruct <= existing chapters on List B must reuse, NEVER re-run LLM
        reuse_res = tds.start_single_deconstruct_task(item_b, chapter_count=3, try_online_fetch=True)
        self.assertTrue(reuse_res["already_deconstructed"])
        self.assertEqual(reuse_res["action"], "reused_existing")
        self.assertEqual(reuse_res["report_id"], rid)

        # Calling retry on an already-done report must refuse full restart
        with self.assertRaises(ValueError):
            tds.start_retry_book_report_task(rid)

        # 5. Requesting chapter_count=5 on List B ONLY appends chapters 4..5
        with (
            patch.object(tds, "_fetch_chapters_range", side_effect=_fake_fetch_range) as mock_cont_fetch,
            patch.object(tds, "_collect_reader_feedback_for_deconstruct", new=AsyncMock(return_value=(None, {}))),
            patch.object(tds, "_reverify_high_heat_reader_feedback", new=AsyncMock(return_value={"flagged": 0, "updated": 0})),
            patch.object(tds, "chat_completion", new=AsyncMock(return_value=json.dumps({
                "updated_summary_verdict": "第1-5章递进明确",
                "new_chapter_beats": [{"chapter_num": 4, "title": "第4章"}, {"chapter_num": 5, "title": "第5章"}],
            }, ensure_ascii=False))),
            patch.object(tds, "_extract_and_save_exemplars", new=AsyncMock(return_value=1)),
        ):
            r_cont = asyncio.run(tds.deconstruct_rank_item(item_b, chapter_count=5, try_online_fetch=True))
        self.assertEqual(r_cont["action"], "continued")
        self.assertEqual(r_cont["report_id"], rid)
        self.assertEqual(mock_cont_fetch.call_args.kwargs["start_chapter"], 4)
        self.assertEqual(mock_cont_fetch.call_args.kwargs["end_chapter"], 5)
        self.assertEqual(tds.get_book_report(rid)["chapters_analyzed"], 5)

        # 6. Self-imported RAG: same book blocked when overwrite=False; preserves prior chunk summaries when overwrite=True
        txt_v1 = ("第一章 初入山门\n" + ("林渊仰望石阶千丈，灵气扑面而来。" * 10) + "\n\n").encode("utf-8")
        book_v1 = asyncio.run(ingest_novel("赤心长生", "青衫客", "cx1.txt", txt_v1, auto_tag=False, overwrite=False))
        with database.db_session() as conn:
            conn.execute("UPDATE rag_chunks SET summary = '第一章已拆梗概' WHERE book_id = ?", (book_v1["id"],))

        txt_v2 = txt_v1 + ("第二章 试炼锋芒\n" + ("他一步踏出，剑气震碎青砖三块。" * 10) + "\n\n").encode("utf-8")
        with self.assertRaises(ValueError):
            asyncio.run(ingest_novel("《赤心长生》", "青衫客", "cx2.txt", txt_v2, auto_tag=False, overwrite=False))

        book_v2 = asyncio.run(ingest_novel("赤心长生", "青衫客", "cx2.txt", txt_v2, auto_tag=False, overwrite=True))
        self.assertEqual(book_v2["id"], book_v1["id"])
        with database.db_session() as conn:
            c_rows = conn.execute("SELECT chapter_title, summary FROM rag_chunks WHERE book_id = ? ORDER BY chunk_index ASC", (book_v2["id"],)).fetchall()
        self.assertEqual(c_rows[0]["summary"], "第一章已拆梗概")
        self.assertEqual(c_rows[-1]["summary"], "")

        # Promoting self-imported RAG of the same book links to R1 instead of creating a duplicate rag: report
        promoted = tds.promote_rag_book_to_benchmark(book_v2["id"])
        self.assertTrue(promoted["reused_existing"])
        self.assertEqual(promoted["report_id"], rid)
        self.assertEqual(promoted["existing_chapters"], 5)
        self.assertEqual(tds.get_book_report(rid)["rag_book_id"], book_v2["id"])

    def test_fanqie_book_drought_square_aggregation_history_and_cloud_sync(self):
        """番茄书荒广场：递归解析话题、同话题去重汇总、历史趋势点与增量计算、自动云端同步。"""
        import asyncio
        from unittest.mock import AsyncMock, patch
        from app.services import book_drought_service as bds

        sample_payload = {
            "code": 0,
            "data": {
                "cell_data": json.dumps(
                    {
                        "topic_list": [
                            {
                                "topic_id": "7140666178476868103",
                                "topic_name": "求推末世囤货无圣母基建文",
                                "topic_desc": "不要降智反派，最好有空间和杀伐果断主角，已拯救了12.5万人的书荒",
                                "post_count": 320,
                                "heat_score": 88500,
                                "book_list": [{"book_name": "末世之王"}],
                            },
                            {
                                "id": "7140999000111222333",
                                "title": "规则怪谈高智商推理求书",
                                "description": "类似十日终焉或诡秘风格，逻辑严密",
                                "posts_count": "1.2万",
                                "save_count": 48000,
                                "schema": "dragon1967://topic?topic_id=7140999000111222333",
                            },
                        ]
                    },
                    ensure_ascii=False,
                )
            },
        }
        parsed = bds.parse_drought_square_payload(sample_payload)
        self.assertEqual(len(parsed), 2)
        t1 = next(x for x in parsed if x["topic_id"] == "7140666178476868103")
        self.assertEqual(t1["title"], "求推末世囤货无圣母基建文")
        self.assertEqual(t1["post_count"], 320)
        self.assertEqual(t1["saved_count"], 125000)
        self.assertIn("topic_id=7140666178476868103", t1["topic_url"])
        self.assertIn("reading.snssdk.com/wap/topic-share.html", t1["topic_url"])
        self.assertIn("末世之王", t1["extra_metrics"].get("sample_books", []))

        # Verify cell_view.cell_data with topic_data[0] wrapper also parses cleanly
        cell_view_payload = {
            "code": 0,
            "data": {
                "cell_view": {
                    "cell_data": [
                        {
                            "topic_data": [
                                {
                                    "topic_id": "7140888999000111222",
                                    "topic_name": "求无女主克苏鲁高智商智斗文",
                                    "topic_desc": "不要圣母，已拯救了8.4万人的书荒",
                                    "post_num": 198,
                                    "hot_score": 66000,
                                }
                            ]
                        }
                    ]
                }
            },
        }
        cv_parsed = bds.parse_drought_square_payload(cell_view_payload)
        self.assertEqual(len(cv_parsed), 1)
        self.assertEqual(cv_parsed[0]["topic_id"], "7140888999000111222")
        self.assertEqual(cv_parsed[0]["saved_count"], 84000)
        self.assertEqual(cv_parsed[0]["post_count"], 198)

        # Verify real Fanqie show_type=147 `cell_view.topic_data` payload with URL-encoded `topic_id%3D...`
        real_show147_payload = {
            "code": 0,
            "message": "SUCCESS",
            "data": {
                "cell_view": {
                    "cell_id": 6914906572011339784,
                    "show_type": 147,
                    "cell_name": "书荒广场",
                    "topic_data": [
                        {
                            "title": "盘古：力之巅，傲混沌，先有本尊后...",
                            "url": "dragon1967://webview?loadingButHideByFront=1&url=https%3A%2F%2Freading.snssdk.com%2Freading_offline%2Fpage%2Ftopic-book-list.html%3Ftopic_id%3D7087542376251851304%26source%3Dbookstore%26book_id%3D11111",
                        }
                    ],
                }
            },
        }
        s147_parsed = bds.parse_drought_square_payload(real_show147_payload)
        self.assertEqual(len(s147_parsed), 1)
        self.assertEqual(s147_parsed[0]["topic_id"], "7087542376251851304")
        self.assertIn("topic_id=7087542376251851304", s147_parsed[0]["topic_url"])
        self.assertIn("reading.snssdk.com/wap/topic-share.html", s147_parsed[0]["topic_url"])

        # Poll 1
        r1 = bds.record_drought_topics(parsed, recorded_at="2026-12-20T15:00:00")
        self.assertEqual(r1["new_count"], 2)
        self.assertEqual(r1["updated_count"], 0)

        # Poll 2: same topic_id appears again with higher post_count & saved_count -> must deduplicate to 1 row & keep 2 history points
        t1_poll2 = dict(t1)
        t1_poll2["post_count"] = 335
        t1_poll2["saved_count"] = 128000
        t1_poll2["heat_score"] = 92000.0
        r2 = bds.record_drought_topics([t1_poll2], recorded_at="2026-12-20T15:01:00")
        self.assertEqual(r2["new_count"], 0)
        self.assertEqual(r2["updated_count"], 1)

        listed = bds.list_drought_topics(sort="heat")
        self.assertEqual(listed["summary"]["total_topics"], 2)
        self.assertEqual(listed["summary"]["total_history_points"], 3)
        row1 = next(x for x in listed["topics"] if x["topic_id"] == "7140666178476868103")
        self.assertEqual(row1["seen_count"], 2)
        self.assertEqual(row1["post_count"], 335)
        self.assertEqual(row1["post_delta"], 15)
        self.assertEqual(row1["saved_count"], 128000)
        self.assertEqual(row1["saved_delta"], 3000)

        hist = bds.get_drought_topic_history("7140666178476868103")
        self.assertIsNotNone(hist)
        self.assertEqual(len(hist["history"]), 2)
        self.assertEqual(hist["history"][0]["saved_count"], 125000)
        self.assertEqual(hist["history"][1]["saved_count"], 128000)

        # Cloud sync push + pull merge test
        fake_cfg = {
            "obj_provider": "s3",
            "obj_endpoint": "https://r2.example.com",
            "obj_bucket": "writer-bucket",
            "obj_region": "auto",
            "obj_access_key": "ak",
            "obj_secret_key": "sk",
        }
        uploaded_blobs = []

        async def _fake_upload(**kwargs):
            uploaded_blobs.append(kwargs["data"])
            return {"ok": True, "url": "https://r2.example.com/writer-bucket/drought.json.gz"}

        with (
            patch.object(bds, "load_settings", return_value=fake_cfg),
            patch.object(bds, "download_object", new=AsyncMock(side_effect=RuntimeError("404"))),
            patch.object(bds, "upload_object", side_effect=_fake_upload),
        ):
            sync_res = asyncio.run(bds.sync_drought_topics_to_cloud(silent=False))
        self.assertTrue(sync_res["ok"])
        self.assertEqual(sync_res["topics_count"], 2)
        self.assertEqual(sync_res["history_count"], 3)
        self.assertEqual(len(uploaded_blobs), 1)

        # Verify rich-text skeleton.data dict repr sanitization (both live parse and existing DB cleanup)
        dirty_repr = (
            "{'topic_title': '特虐，虐到心疼的那种，虐到流泪，看了就特难受', "
            "'topic_content': '{\"materials\":[],\"skeleton\":{\"data\":\"<div><p>虐到心痛，像蚀骨危情一样</p></div>\",\"type\":\"html\"}}', "
            "'topic_cover': 'https://p3-reading-sign.fqnovelpic.com/tos-cn-i-test/cover.jpg'}"
        )
        with database.db_session() as conn:
            conn.execute(
                """
                INSERT INTO fanqie_drought_topics (
                    topic_id, title, description, post_count, post_count_text,
                    saved_count, saved_count_text, heat_score, heat_text, topic_url,
                    extra_metrics_json, seen_count, first_seen_at, last_seen_at
                )
                VALUES ('dirty_1', '特虐，虐到心疼的那种...', ?, 52000, '5.2万个帖子', 6872000, '拯救 687.2万人', 7652000, '765.2万', '', '{}', 1, '2026-12-20T16:00:00', '2026-12-20T16:00:00')
                """,
                (dirty_repr,),
            )
        cleaned_cnt = bds.sanitize_existing_drought_topics()
        self.assertEqual(cleaned_cnt, 1)
        after_clean = bds.list_drought_topics(sort="saved")
        dirty_row = next(x for x in after_clean["topics"] if x["topic_id"] == "dirty_1")
        self.assertEqual(dirty_row["title"], "特虐，虐到心疼的那种，虐到流泪，看了就特难受")
        self.assertEqual(dirty_row["description"], "虐到心痛，像蚀骨危情一样")
        self.assertEqual(dirty_row["saved_count_text"], "687.2万人")
        self.assertEqual(dirty_row["post_count_text"], "5.2万篇")
        self.assertIn("fqnovelpic.com", dirty_row["extra_metrics"].get("topic_cover", ""))

        # Bidirectional merge push: local keeps dirty_1 only, cloud holds 2 original topics -> pushing merges all 3!
        with database.db_session() as conn:
            conn.execute("DELETE FROM fanqie_drought_topic_history")
            conn.execute("DELETE FROM fanqie_drought_topics WHERE topic_id != 'dirty_1'")
        with (
            patch.object(bds, "load_settings", return_value=fake_cfg),
            patch.object(bds, "download_object", new=AsyncMock(return_value=uploaded_blobs[0])),
            patch.object(bds, "upload_object", side_effect=_fake_upload),
        ):
            bi_res = asyncio.run(bds.sync_drought_topics_bidirectional(reason="hourly", silent=False))
        self.assertTrue(bi_res["ok"])
        self.assertEqual(bi_res["topics_count"], 3)
        self.assertEqual(bi_res["history_count"], 3)

        # Clear local tables & restore via pull_drought_topics_from_cloud
        with database.db_session() as conn:
            conn.execute("DELETE FROM fanqie_drought_topic_history")
            conn.execute("DELETE FROM fanqie_drought_topics")
        with (
            patch.object(bds, "load_settings", return_value=fake_cfg),
            patch.object(bds, "download_object", new=AsyncMock(return_value=uploaded_blobs[-1])),
        ):
            pull_res = asyncio.run(bds.pull_drought_topics_from_cloud())
        self.assertTrue(pull_res["ok"])
        self.assertEqual(pull_res["topics_merged"], 3)
        self.assertEqual(pull_res["history_merged"], 3)
        restored = bds.list_drought_topics()
        self.assertEqual(restored["summary"]["total_topics"], 3)
        self.assertEqual(restored["summary"]["total_history_points"], 3)

    def test_qidian_recom_dimensions_fanqie_multi_detail_and_market_intel(self):
        """起点三维度推荐票常驻、番茄搜索 multi-detail 明文补全、跨榜共识/黑马/蓝海市场洞察。"""
        import asyncio
        from unittest.mock import AsyncMock, patch
        from app.services import market_intel_service as mis
        from app.services import rank_crawler_service as rcs

        # 1. Qidian sort bar keeps all 3 推荐票 dimensions even when 月推荐票 is active
        qd_month_html = """
        <div class="sort-wrap">
          <a href="/so/%E6%9C%AB%E4%B8%96.html">搜索相关性</a>
          <a href="/so/%E6%9C%AB%E4%B8%96.html?sort=1">更新时间</a>
          <a class="act" href="javascript:">月推荐票</a>
          <a href="/so/%E6%9C%AB%E4%B8%96.html?sort=5">月票</a>
        </div>
        """
        meta = rcs.parse_qidian_search_meta(
            qd_month_html,
            "https://www.qidian.com/so/%E6%9C%AB%E4%B8%96.html?chanId=21",
            requested_url="https://www.qidian.com/so/%E6%9C%AB%E4%B8%96.html?chanId=21&qd_sort=%E6%9C%88%E6%8E%A8%E8%8D%90%E7%A5%A8",
        )
        sort_labels = [s["label"] for s in meta["sorts"]]
        self.assertIn("周推荐票", sort_labels)
        self.assertIn("月推荐票", sort_labels)
        self.assertIn("总推荐票", sort_labels)

        # 2. Fanqie search multi-detail hydration replaces PUA-garbled titles with official plain text
        garbled_items = [
            {
                "rank_num": 1,
                "book_id": "7111222333",
                "title": "末斯所王！",
                "author": "种因二向酒",
                "category": "",
                "synopsis": "乱码简介",
                "book_url": "https://fanqienovel.com/page/7111222333",
                "cover_url": "",
                "stats_text": "",
            }
        ]
        multi_detail_resp = {
            "status_code": 200,
            "body": json.dumps(
                {
                    "code": 0,
                    "data": [
                        {
                            "book_id": "7111222333",
                            "book_name": "末世之王！",
                            "author": "一天二两酒",
                            "category": "科幻末世",
                            "book_abstract_v2": "【末日+重生+囤物资】林东重生在恐怖末日前夕。",
                            "creation_status": "0",
                            "word_number": "1847000",
                            "read_count": "64000",
                            "score": "9.1",
                            "last_chapter_title": "第899章 大结局",
                            "thumb_url": "https://p3-novel.byteimg.com/clean.jpg",
                        }
                    ],
                },
                ensure_ascii=False,
            ),
        }
        with patch.object(rcs, "sanitized_fetch", new=AsyncMock(return_value=multi_detail_resp)):
            hydrated = asyncio.run(rcs._enrich_fanqie_books_via_multi_detail(garbled_items))
        self.assertEqual(hydrated[0]["title"], "末世之王！")
        self.assertEqual(hydrated[0]["author"], "一天二两酒")
        self.assertIn("林东重生", hydrated[0]["synopsis"])
        self.assertIn("已完结", hydrated[0]["stats_text"])

        # 3. Market intelligence engine: consensus books, rising movers, blue-ocean radar, arbitrage, poison rules, scorer, watchlist & daily briefing
        with database.db_session() as conn:
            # Board A snapshot 1 (older)
            l1 = conn.execute(
                "INSERT INTO rank_lists (source_name, url, platform, created_at) VALUES (?, ?, ?, ?)",
                ("番茄APP·推荐榜", "https://api5.fq/rank?algo_type=101", "fanqie", "2026-12-20T10:00:00"),
            ).lastrowid
            conn.execute(
                """
                INSERT INTO rank_items (list_id, rank_num, title, author, category, synopsis, book_id, book_url)
                VALUES (?, 8, '废土黑作坊：从造一级弹开始', '作者A', '科幻末世', '废土基建囤货流', '9001', 'https://fanqienovel.com/page/9001'),
                       (?, 2, '常规老书', '作者B', '都市', '都市日常', '9002', 'https://fanqienovel.com/page/9002')
                """,
                (l1, l1),
            )
            # Board A snapshot 2 (newer: 9001 jumped #8 -> #1, 9003 is new entry)
            l2 = conn.execute(
                "INSERT INTO rank_lists (source_name, url, platform, created_at) VALUES (?, ?, ?, ?)",
                ("番茄APP·推荐榜", "https://api5.fq/rank?algo_type=101", "fanqie", "2026-12-20T12:00:00"),
            ).lastrowid
            conn.execute(
                """
                INSERT INTO rank_items (list_id, rank_num, title, author, category, synopsis, book_id, book_url)
                VALUES (?, 1, '废土黑作坊：从造一级弹开始', '作者A', '科幻末世', '废土基建囤货流', '9001', 'https://fanqienovel.com/page/9001'),
                       (?, 3, '规则怪谈高智商神作', '作者C', '悬疑脑洞', '规则怪谈无女主智斗', '9003', 'https://fanqienovel.com/page/9003')
                """,
                (l2, l2),
            )
            # Board B (different board also containing 9001 -> consensus hit across 2 boards)
            l3 = conn.execute(
                "INSERT INTO rank_lists (source_name, url, platform, created_at) VALUES (?, ?, ?, ?)",
                ("番茄APP·黑马榜", "https://api5.fq/rank?algo_type=102", "fanqie", "2026-12-20T12:00:00"),
            ).lastrowid
            conn.execute(
                """
                INSERT INTO rank_items (list_id, rank_num, title, author, category, synopsis, book_id, book_url)
                VALUES (?, 2, '废土黑作坊：从造一级弹开始', '作者A', '科幻末世', '废土基建囤货流', '9001', 'https://fanqienovel.com/page/9001')
                """,
                (l3,),
            )
            # Board C (Qidian board with 2 巫师 books while Fanqie has 0 -> qidian_to_fanqie arbitrage)
            l4 = conn.execute(
                "INSERT INTO rank_lists (source_name, url, platform, created_at) VALUES (?, ?, ?, ?)",
                ("起点·月票榜", "https://www.qidian.com/rank/yuepiao/", "qidian", "2026-12-20T12:00:00"),
            ).lastrowid
            conn.execute(
                """
                INSERT INTO rank_items (list_id, rank_num, title, author, category, synopsis, book_id, book_url)
                VALUES (?, 1, '巫师纪元：真理之门', '起点甲', '奇幻', '硬核巫师流', '8001', 'https://www.qidian.com/book/8001/'),
                       (?, 4, '巫师面板：从学徒到神座', '起点乙', '奇幻', '巫师流数据面板', '8002', 'https://www.qidian.com/book/8002/')
                """,
                (l4, l4),
            )
            # Drought topic with huge demand, zero supply & explicit poison-avoidance rules
            conn.execute(
                """
                INSERT INTO fanqie_drought_topics (
                    topic_id, title, description, post_count, post_count_text,
                    saved_count, saved_count_text, heat_score, heat_text, topic_url,
                    extra_metrics_json, seen_count, first_seen_at, last_seen_at
                )
                VALUES ('bo_1', '求克苏鲁种田领主无女主无圣母文', '高智商不降智幕后基建，不要圣母', 2400, '2400篇', 950000, '95.0万人', 1200000, '120.0万', '', '{}', 5, '2026-12-20T10:00:00', '2026-12-20T12:00:00')
                """
            )
            # Test project for poison-rule injection
            pid = conn.execute(
                "INSERT INTO projects (title, genre, created_at, updated_at) VALUES ('测试避坑新书', '科幻末世', '2026-12-20T12:00:00', '2026-12-20T12:00:00')"
            ).lastrowid

        intel = mis.compute_market_intelligence(platform="all", limit=10)
        self.assertGreaterEqual(intel["summary"]["consensus_count"], 1)
        self.assertEqual(intel["consensus_books"][0]["book_id"], "9001")
        self.assertEqual(intel["consensus_books"][0]["board_count"], 2)
        self.assertTrue(
            any(m["book_id"] == "9001" and m["move_type"] == "riser" and m["rank_delta"] == 7 for m in intel["rising_movers"])
        )
        self.assertTrue(any(m["book_id"] == "9003" and m["move_type"] == "new_entry" for m in intel["rising_movers"]))
        bo = next(o for o in intel["blue_ocean_opportunities"] if o["topic_id"] == "bo_1")
        self.assertEqual(bo["signal"], "blue_ocean")
        self.assertEqual(bo["supply_count"], 0)
        self.assertTrue(any(tr["trope"] == "废土" for tr in intel["hot_tropes"]))
        # Cross-platform arbitrage: 巫师 hot on Qidian (2), 0 on Fanqie
        self.assertTrue(
            any(a["trope"] == "巫师" and a["direction"] == "qidian_to_fanqie" for a in intel["arbitrage_opportunities"])
        )

        # 4. Drought poison rules extraction & injection into project world_bible + Lorebook entities
        inj = mis.inject_poison_rules_to_project(pid, rule_ids=["no_saint", "no_romance"])
        self.assertTrue(inj["ok"])
        self.assertEqual(inj["rules_injected"], 2)
        with database.db_session() as conn:
            p_row = conn.execute("SELECT world_bible FROM projects WHERE id = ?", (pid,)).fetchone()
            e_row = conn.execute("SELECT name, status FROM entities WHERE project_id = ? AND name = '市场读者毒点避坑红线'", (pid,)).fetchone()
        self.assertIn("市场读者毒点避坑红线", p_row["world_bible"])
        self.assertIn("严禁圣母心", p_row["world_bible"])
        self.assertIsNotNone(e_row)

        # 5. Title / Synopsis / Golden-3 market benchmark scorer (deterministic, zero LLM)
        sc = asyncio.run(
            mis.score_draft_against_market(
                title="废土黑作坊：开局觉醒万物造弹系统",
                synopsis="末日降临，主角忍气吞声放你一马，直到觉醒系统开启基建囤货。",
                opening_text="“滚出去！”\n\n警报响起，血雾漫过窗台。\n\n林川看着眼前的倒计时，嘴角勾起冷笑。",
                platform="fanqie",
                use_llm=False,
            )
        )
        self.assertTrue(sc["ok"])
        self.assertGreater(sc["total_score"], 50)
        self.assertTrue(any(p["hits"] for p in sc["triggered_poisons"]))
        self.assertTrue(len(sc["similar_books"]) >= 1)

        # 6. Competitor watchlist add + refresh alert detection
        w_item = mis.add_competitor_watch(
            platform="fanqie",
            title="废土黑作坊：从造一级弹开始",
            book_id="9001",
            board_name="番茄APP·推荐榜",
            rank_num=8,
        )
        self.assertEqual(w_item["latest_rank"], 8)
        w_ref = asyncio.run(mis.refresh_competitor_watchlist(fetch_live_detail=False))
        self.assertTrue(w_ref["ok"])
        self.assertEqual(w_ref["alerts_count"], 1)
        self.assertEqual(w_ref["items"][0]["alert_level"], "surge")
        self.assertEqual(w_ref["items"][0]["latest_rank"], 1)

        # 7. Daily automated editorial morning briefing (deterministic) + auto-scan config
        brief = asyncio.run(mis.generate_daily_briefing(use_llm=False, force_refresh=True))
        self.assertIn("网文主编晨报", brief["title"])
        self.assertIn("今日最饥渴的读者书荒诉求", brief["report_md"])
        self.assertIn("竞品监控池异动预警", brief["report_md"])
        cfg = mis.update_auto_scan_config(enabled=True, interval_hours=4)
        self.assertTrue(cfg["enabled"])
        self.assertEqual(cfg["interval_hours"], 4)

    def test_system_diagnostic_logs_capture_redact_and_export(self):
        """系统错误与解析异常日志：自动脱敏、解析归类、logging 捕获与 md/json/log 导出。"""
        import logging
        from app.services import system_log_service as sls

        sls.clear_system_logs()
        sls.install_system_log_handler()

        # 1. Explicit parse_error with secret values -> must redact API key, Bearer & DSN password
        log_id = sls.record_system_log(
            "JSON 解析失败: Authorization: Bearer secret_token_1234567890 api_key=sk-abcdef1234567890",
            level="WARNING",
            source="rank_crawler_service.parse_test",
            detail="postgres://admin:super_secret_pw@db.example.com/app",
            context={"api_key": "sk-topsecret", "url": "https://fanqienovel.com/rank"},
        )
        self.assertIsNotNone(log_id)

        # 2. Automatic Python logging WARNING/ERROR capture
        test_logger = logging.getLogger("app.services.test_capture")
        test_logger.error("模拟爬虫解析异常：空结果返回")

        listed = sls.list_system_logs(limit=50)
        self.assertGreaterEqual(listed["total"], 2)
        first_parse = next(x for x in listed["items"] if x["id"] == log_id)
        self.assertEqual(first_parse["category"], "parse_error")
        self.assertEqual(first_parse["level"], "PARSE")
        self.assertNotIn("secret_token_1234567890", first_parse["message"])
        self.assertNotIn("sk-abcdef1234567890", first_parse["message"])
        self.assertNotIn("super_secret_pw", first_parse["detail"])
        self.assertEqual(first_parse["context"]["api_key"], "***REDACTED***")

        # 3. Export in md / json / log formats
        md_bytes, md_ct, md_name = sls.export_system_logs(fmt="md")
        self.assertIn("markdown", md_ct)
        self.assertTrue(md_name.endswith(".md"))
        md_text = md_bytes.decode("utf-8")
        self.assertIn("系统错误与解析异常诊断报告", md_text)
        self.assertNotIn("super_secret_pw", md_text)

        js_bytes, js_ct, js_name = sls.export_system_logs(fmt="json")
        self.assertIn("json", js_ct)
        self.assertTrue(js_name.endswith(".json"))
        js_obj = json.loads(js_bytes.decode("utf-8"))
        self.assertGreaterEqual(len(js_obj["logs"]), 2)

        txt_bytes, txt_ct, txt_name = sls.export_system_logs(fmt="log")
        self.assertIn("text/plain", txt_ct)
        self.assertTrue(txt_name.endswith(".log"))
        self.assertIn("模拟爬虫解析异常", txt_bytes.decode("utf-8"))

        # 4. Clear logs
        cleared = sls.clear_system_logs()
        self.assertTrue(cleared["ok"])
        self.assertEqual(sls.list_system_logs()["total"], 0)

    def test_fanqie_seo_cache_slow_filter_cloud_sync_and_poison_compliance(self):
        """番茄 SEO 明文兜底+7天落库缓存、慢请求 AI 排除、未读红点告警、云端同步监控池/晨报、毒点红线审稿。"""
        import asyncio
        from unittest.mock import AsyncMock, patch
        from app.services import (
            cloud_sync_service as css,
            moshu_service as ms,
            market_intel_service as mis,
            rank_crawler_service as rcs,
            system_log_service as sls,
        )

        # 1. Slow request path exclusion: AI / deconstruct routes excluded, normal rank / search routes included
        self.assertTrue(sls.is_slow_log_excluded_path("/api/writer/generate-chapter"))
        self.assertTrue(sls.is_slow_log_excluded_path("/api/trends/deconstruct-book"))
        self.assertTrue(sls.is_slow_log_excluded_path("/api/trends/intel/drought-fusion"))
        self.assertFalse(sls.is_slow_log_excluded_path("/api/trends/fetch"))
        self.assertFalse(sls.is_slow_log_excluded_path("/api/projects"))

        # 2. Unread alert badge excludes SLOW logs and counts ERROR + PARSE only
        sls.clear_system_logs()
        id_slow = sls.record_system_log("慢请求 1420ms", level="SLOW", category="slow_request", context={"elapsed_ms": 1420})
        id_err = sls.record_system_log("测试报错", level="ERROR", category="api_error")
        id_parse = sls.record_system_log("测试解析异常", level="PARSE", category="parse_error")
        unread = sls.get_unread_log_alerts(since_id=0)
        self.assertEqual(unread["unread_count"], 2)
        self.assertEqual(unread["error_count"], 1)
        self.assertEqual(unread["parse_count"], 1)
        self.assertEqual(unread["latest_alert_id"], id_parse)
        self.assertEqual(sls.get_unread_log_alerts(since_id=id_parse)["unread_count"], 0)
        slowest = sls.list_system_logs(sort_by="slowest", limit=10)
        self.assertEqual(slowest["items"][0]["id"], id_slow)
        self.assertAlmostEqual(slowest["items"][0]["elapsed_ms"], 1420.0)
        sls.clear_system_logs()

        # 3. Fanqie SEO plain-text fallback + 7-day SQLite persistence cache (second call hits DB with 0 network calls)
        seo_html = (
            "<html><head>"
            "<title>《末世囤货：百亿物资开局》_山泡泡小说_番茄小说官网</title>"
            '<meta name="description" content="番茄小说提供《末世囤货：百亿物资开局》完整版在线免费阅读。林东重生在末世前夕疯狂囤货。">'
            "</head><body></body></html>"
        )
        rcs._BOOK_DETAIL_CACHE.clear()
        garbled = [{"rank_num": 1, "book_id": "7999888777", "title": "末气囤界", "author": "乱码", "synopsis": "乱码"}]
        mock_fetch = AsyncMock(side_effect=[{"status_code": 500, "body": ""}, {"status_code": 200, "body": seo_html}])
        with patch.object(rcs, "sanitized_fetch", new=mock_fetch):
            out1 = asyncio.run(rcs._enrich_fanqie_books_via_multi_detail(garbled))
        self.assertEqual(out1[0]["title"], "末世囤货：百亿物资开局")
        self.assertEqual(out1[0]["author"], "山泡泡")
        self.assertIn("林东重生", out1[0]["synopsis"])

        # Clear in-memory cache and confirm SQLite plain cache serves immediately with ZERO network calls
        rcs._BOOK_DETAIL_CACHE.clear()
        mock_fetch_2 = AsyncMock(return_value={"status_code": 500, "body": ""})
        with patch.object(rcs, "sanitized_fetch", new=mock_fetch_2):
            out2 = asyncio.run(rcs._enrich_fanqie_books_via_multi_detail(garbled))
        self.assertEqual(out2[0]["title"], "末世囤货：百亿物资开局")
        self.assertEqual(mock_fetch_2.await_count, 0)  # cache checked before multi-detail -> 0 network calls

        # 4. Cloud sync roundtrip for competitor_watchlist & daily_market_briefings
        mis.add_competitor_watch(platform="fanqie", title="云同步黑马书", book_id="7888999", board_name="番茄APP·黑马榜", rank_num=5)
        asyncio.run(mis.generate_daily_briefing(use_llm=False, force_refresh=True))
        bundle = css.build_core_sync_payload()
        self.assertTrue(any(w["title"] == "云同步黑马书" for w in bundle.get("competitor_watchlist", [])))
        self.assertGreaterEqual(len(bundle.get("daily_market_briefings", [])), 1)
        with database.db_session() as conn:
            conn.execute("DELETE FROM competitor_watchlist")
            conn.execute("DELETE FROM daily_market_briefings")
        applied = css.apply_core_sync_payload(bundle)
        self.assertGreaterEqual(applied["watchlist_count"], 1)
        self.assertGreaterEqual(applied["briefings_count"], 1)
        self.assertTrue(any(w["title"] == "云同步黑马书" for w in mis.list_competitor_watchlist()))

        # 5. Deterministic compliance pre-check catches injected project poison rules
        with database.db_session() as conn:
            pid = conn.execute(
                "INSERT INTO projects (title, genre, created_at, updated_at) VALUES ('红线审稿测试书', '末世', '2026-12-20T18:00:00', '2026-12-20T18:00:00')"
            ).lastrowid
        mis.inject_poison_rules_to_project(pid, rule_ids=["no_saint", "no_suppression"])
        comp = ms.run_compliance_check("主角心软决定放你一马，随后只能忍气吞声离开。", project_id=pid)
        self.assertFalse(comp["passed"])
        self.assertTrue(any(h["category"] == "毒点避坑红线" for h in comp["hits"]))
        self.assertGreaterEqual(len(comp["active_poison_rules"]), 2)

    def test_fanqie_search_author_cover_self_heal_and_log_fixes(self):
        """番茄搜索作者防呆/封面占位拦截/脏缓存自愈 + 日志 6 项修复回归验证。"""
        import asyncio
        from unittest.mock import AsyncMock, patch
        from app.services import rank_crawler_service as rcs
        from app.services import system_log_service as sls

        # 1. Real Fanqie SEO <title> echoes book title before `小说`; must NEVER parse book title as author,
        #    must prefer DOM/.author-name-text & real cover over SSR placeholder (eden-cn / douyinstatic).
        real_fq_page_html = (
            "<html><head>"
            "<title>末世囤物，我要通关这末世完整版在线免费阅读_末世囤物，我要通关这末世小说_番茄小说官网</title>"
            '<meta name="description" content="番茄小说提供《末世囤物，我要通关这末世》完整版在线免费阅读。杀手榜第一的白天天重生末世前三个月疯狂囤货。">'
            '<meta property="og:image" content="https://p3-reading-sign.fqnovelpic.com/novel-pic/real_cover_123.jpg">'
            "</head><body>"
            '<span class="author-name-text">南风知意</span>'
            '<img class="book-cover-img" src="https://lf-cdn-tos.bytescm.com/obj/eden-cn/loading_placeholder.png" />'
            "</body></html>"
        )
        seo_out = rcs._extract_fanqie_page_seo_plain(real_fq_page_html, book_id="7666555444")
        self.assertEqual(seo_out["title"], "末世囤物，我要通关这末世")
        self.assertEqual(seo_out["author"], "南风知意")
        self.assertNotEqual(seo_out["author"], seo_out["title"])
        self.assertIn("fqnovelpic.com/novel-pic/real_cover_123.jpg", seo_out["cover_url"])

        # Placeholder URLs must be rejected by _normalize_img_url
        self.assertEqual(
            rcs._normalize_img_url("https://lf-cdn-tos.bytescm.com/obj/eden-cn/book_placeholder.png"),
            "",
        )
        self.assertEqual(
            rcs._normalize_img_url("https://p1.douyinstatic.com/obj/reading-fe/cover_default.webp"),
            "",
        )

        # 2. Dirty SQLite cache row (author == title or placeholder cover) must self-heal on next enrichment
        rcs._BOOK_DETAIL_CACHE.clear()
        with database.db_session() as conn:
            conn.execute(
                """
                INSERT OR REPLACE INTO fanqie_book_plain_cache
                    (book_id, title, author, category, synopsis, cover_url, detail_json, updated_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                """,
                (
                    "7666555444",
                    "末世囤物，我要通关这末世",
                    "末世囤物，我要通关这末世",
                    "科幻末世",
                    "旧简介",
                    "https://p1.douyinstatic.com/obj/reading-fe/cover_default.webp",
                    "{}",
                    datetime.now().isoformat(timespec="seconds"),
                ),
            )
        # Dirty cache must NOT be returned by loader
        self.assertNotIn("7666555444", rcs._load_fanqie_plain_cache_db(["7666555444"]))

        search_row = [
            {
                "rank_num": 1,
                "book_id": "7666555444",
                "title": "末世囤物，我要通关这末世",
                "author": "末世囤物，我要通关这末世",
                "cover_url": "https://p3-reading-sign.fqnovelpic.com/novel-pic/xhr_real_cover.jpg",
                "synopsis": "旧简介",
            }
        ]
        mock_heal = AsyncMock(side_effect=[{"status_code": 200, "body": ""}, {"status_code": 200, "body": real_fq_page_html}])
        with patch.object(rcs, "sanitized_fetch", new=mock_heal):
            healed = asyncio.run(rcs._enrich_fanqie_books_via_multi_detail(search_row))
        self.assertEqual(healed[0]["author"], "南风知意")
        # Must preserve existing real XHR cover and never overwrite with placeholder
        self.assertEqual(healed[0]["cover_url"], "https://p3-reading-sign.fqnovelpic.com/novel-pic/xhr_real_cover.jpg")
        # Healed cache row should now hit SQLite cleanly
        self.assertEqual(rcs._load_fanqie_plain_cache_db(["7666555444"])["7666555444"]["author"], "南风知意")

        # 2b. Cache-hit hydration keeps static plain text from cache (title/author/synopsis/latest_chapter)
        #     while preserving fresher live dynamic metrics (word_num/read_num/score_num/status) from search XHR
        rcs._BOOK_DETAIL_CACHE.clear()
        with database.db_session() as conn:
            conn.execute(
                """
                INSERT OR REPLACE INTO fanqie_book_plain_cache
                    (book_id, title, author, category, synopsis, cover_url, detail_json, updated_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                """,
                (
                    "7666555445",
                    "末世囤货安全屋",
                    "清风明月",
                    "科幻末世",
                    "明文简介内容。",
                    "https://p3-reading-sign.fqnovelpic.com/novel-pic/cached.jpg",
                    json.dumps(
                        {
                            "tags": ["科幻末世", "囤货"],
                            "word_count": "26.0万字",
                            "word_num": 260000,
                            "read_num": 12000,
                            "score_num": 8.9,
                            "status": "连载中",
                            "latest_chapter": "第120章 干净缓存章名",
                        },
                        ensure_ascii=False,
                    ),
                    datetime.now().isoformat(timespec="seconds"),
                ),
            )
        live_search_row = [
            {
                "rank_num": 1,
                "book_id": "7666555445",
                "title": "末气囤界",
                "author": "乱码作者",
                "synopsis": "乱码简介",
                "cover_url": "https://p3-reading-sign.fqnovelpic.com/novel-pic/live.jpg",
                "detail_json": json.dumps(
                    {
                        "word_count": "36.5万字",
                        "word_num": 365000,
                        "read_num": 80000,
                        "score_num": 9.3,
                        "status": "已完结",
                        "latest_chapter": "第180章 可能错译的搜索章名",
                    },
                    ensure_ascii=False,
                ),
            }
        ]
        mock_zero_net = AsyncMock(return_value={"status_code": 500, "body": ""})
        with patch.object(rcs, "sanitized_fetch", new=mock_zero_net):
            merged_live = asyncio.run(rcs._enrich_fanqie_books_via_multi_detail(live_search_row))
        self.assertEqual(mock_zero_net.await_count, 0)
        self.assertEqual(merged_live[0]["title"], "末世囤货安全屋")
        self.assertEqual(merged_live[0]["author"], "清风明月")
        merged_det = json.loads(merged_live[0]["detail_json"])
        self.assertEqual(merged_det["word_num"], 365000)
        self.assertEqual(merged_det["word_count"], "36.5万字")
        self.assertEqual(merged_det["read_num"], 80000)
        self.assertAlmostEqual(merged_det["score_num"], 9.3)
        self.assertEqual(merged_det["status"], "已完结")
        self.assertEqual(merged_det["latest_chapter"], "第120章 干净缓存章名")

        # 3. Log fixes: /api/trends/categories/sync excluded, via_cookie_cache bool preserved, per-request SLOW dedup
        self.assertTrue(sls.is_slow_log_excluded_path("/api/trends/categories/sync"))
        sanitized = sls._sanitize_context(
            {"via_cookie_cache": False, "has_cookie": True, "cookie": "secret=123", "api_key": "sk-1234567890"}
        )
        self.assertIs(sanitized["via_cookie_cache"], False)
        self.assertIs(sanitized["has_cookie"], True)
        self.assertEqual(sanitized["cookie"], "***REDACTED***")
        self.assertEqual(sanitized["api_key"], "***REDACTED***")

        tok = sls.reset_request_slow_log_flag()
        try:
            self.assertFalse(sls.was_request_slow_log_recorded())

            # Simulate Starlette BaseHTTPMiddleware child task (shallow-copies ContextVar context)
            async def _child_task_record():
                async def _inner():
                    sls.record_system_log("子阶段慢请求", level="SLOW", category="slow_request", source="rank_crawler_service.test")

                await asyncio.create_task(_inner())

            asyncio.run(_child_task_record())
            self.assertTrue(sls.was_request_slow_log_recorded())
        finally:
            sls.restore_request_slow_log_flag(tok)
        sls.clear_system_logs()

        # 3b. Fanqie cold-session search returning false DOM "共 0 项" without XHR must auto-retry and recover items
        rcs._DOMAIN_COOKIE_CACHE.clear()
        rcs._BOOK_DETAIL_CACHE.clear()
        cold_empty_cdp = {
            "status_code": 200,
            "body": "",
            "cookie_header": "ttwid=seeded_12345",
            "via_browser": True,
            "script_result": json.dumps(
                {
                    "items": [],
                    "captured_jsons": [],
                    "total_text": "共 0 项相关的结果",
                    "is_empty": True,
                    "xhr_empty_confirmed": False,
                },
                ensure_ascii=False,
            ),
        }
        warm_ok_cdp = {
            "status_code": 200,
            "body": "",
            "cookie_header": "ttwid=seeded_12345",
            "via_browser": True,
            "script_result": json.dumps(
                {
                    "items": [],
                    "captured_jsons": [
                        json.dumps(
                            {
                                "code": 0,
                                "data": {
                                    "total_count": 120,
                                    "search_book_data_list": [
                                        {
                                            "book_id": "7666555445",
                                            "book_name": "高武：开局觉醒模拟面板",
                                            "author": "清风明月",
                                            "abstract": "高武世界热血升级。",
                                            "word_count": "365000",
                                            "read_count": "80000",
                                            "creation_status": "1",
                                        }
                                    ],
                                },
                            },
                            ensure_ascii=False,
                        )
                    ],
                    "total_text": "共 120 项相关的结果",
                    "is_empty": False,
                    "xhr_empty_confirmed": False,
                },
                ensure_ascii=False,
            ),
        }
        mock_cdp = AsyncMock(side_effect=[cold_empty_cdp, warm_ok_cdp])
        with (
            patch.object(rcs, "find_local_browser", return_value="C:/fake/msedge.exe"),
            patch.object(rcs, "browser_dump_dom", new=mock_cdp),
            patch.object(rcs, "sanitized_fetch", new=AsyncMock(return_value={"status_code": 500, "body": ""})),
        ):
            retry_resp, retry_items = asyncio.run(
                rcs._fetch_fanqie_search_smart("https://fanqienovel.com/search/%E9%AB%98%E6%AD%A6", top_n=20)
            )
        self.assertEqual(mock_cdp.await_count, 2)
        self.assertEqual(len(retry_items), 1)
        self.assertFalse(bool(retry_resp.get("is_search_empty")))

        # 4. Qidian search meta strips already-resolved native params AND emits native sort=9/10/3 for 推荐票 dimensions
        qd_filter_html = """
        <div class="select-list">
          <dl><dt>分类</dt><dd><a class="act" href="/so/%E6%9C%AB%E4%B8%96.html?sort=10&chanId=21&siteid=1">玄幻</a><a href="/so/%E6%9C%AB%E4%B8%96.html?sort=10&chanId=9&siteid=1">科幻</a></dd></dl>
        </div>
        <div class="sort-wrap">
          <a href="/so/%E6%9C%AB%E4%B8%96.html?chanId=21&siteid=1">搜索相关性</a>
          <a href="/so/%E6%9C%AB%E4%B8%96.html?sort=1&chanId=21&siteid=1">更新时间</a>
          <a class="act" href="javascript:">月推荐票</a>
        </div>
        """
        qd_meta = rcs.parse_qidian_search_meta(
            qd_filter_html,
            "https://www.qidian.com/so/%E6%9C%AB%E4%B8%96.html?sort=10&chanId=21&siteid=1",
            requested_url="https://www.qidian.com/so/%E6%9C%AB%E4%B8%96.html?sort=10&chanId=21&siteid=1&qd_sort=%E6%9C%88%E6%8E%A8%E8%8D%90%E7%A5%A8&qd_f_%E5%88%86%E7%B1%BB=%E7%8E%84%E5%B9%BB&qd_f_%E7%94%B7%E5%A5%B3%E7%94%9F=%E7%94%B7%E7%94%9F",
        )
        cat_grp = next(g for g in qd_meta["groups"] if g["label"] == "分类")
        scifi_opt = next(o for o in cat_grp["options"] if o["label"] == "科幻")
        self.assertIn("chanId=9", scifi_opt["url"])
        self.assertNotIn("qd_f_", scifi_opt["url"])
        self.assertNotIn("qd_sort=", scifi_opt["url"])
        upd_sort = next(s for s in qd_meta["sorts"] if s["label"] == "更新时间")
        self.assertIn("sort=1", upd_sort["url"])
        self.assertNotIn("qd_f_", upd_sort["url"])
        sort_by_lbl = {s["label"]: s for s in qd_meta["sorts"]}
        self.assertIn("sort=9", sort_by_lbl["周推荐票"]["url"])
        self.assertNotIn("qd_sort=", sort_by_lbl["周推荐票"]["url"])
        self.assertIn("sort=10", sort_by_lbl["月推荐票"]["url"])
        self.assertNotIn("qd_sort=", sort_by_lbl["月推荐票"]["url"])
        self.assertIn("sort=3", sort_by_lbl["总推荐票"]["url"])
        self.assertNotIn("qd_sort=", sort_by_lbl["总推荐票"]["url"])

    def test_enriched_parsers_toc_pacing_and_market_intel_upgrade(self):
        """数据解析扩展 + TOC 节奏画像 + 市场洞察 2.0（数值指标、标签共现、新书占比、赛道健康度）。"""
        import asyncio
        from app.services import (
            fanqie_app_rank_service as fars,
            market_intel_service as mis,
            rank_crawler_service as rcs,
            trend_html_parser as thp,
        )

        # 1. Fanqie App rank JSON extracts multi-tags + numeric word_num/read_num/score_num/serial_count/role
        app_payload = json.dumps(
            {
                "data": {
                    "cell_view": {
                        "cell_data": [
                            {
                                "book_data": [
                                    {
                                        "book_id": "750111222",
                                        "book_name": "废土囤货：开局觉醒百倍基建面板",
                                        "author": "测试作者甲",
                                        "category": "科幻末世",
                                        "book_abstract_v2": "末世降临，主角带空间面板疯狂囤货建安全屋。",
                                        "creation_status": "1",
                                        "word_number": "240000",
                                        "read_count": "185000",
                                        "score": "9.3",
                                        "serial_count": "110",
                                        "last_chapter_update_time": 1766200000,
                                        "role": "林川",
                                        "tags": "末世,囤货,基建,系统",
                                        "thumb_url": "https://p3-reading-sign.fqnovelpic.com/novel-pic/demo.jpg",
                                    }
                                ]
                            }
                        ]
                    }
                }
            },
            ensure_ascii=False,
        )
        parsed_app = fars.parse_fanqie_app_rank_json(app_payload, algo_type="101", top_n=10)
        self.assertEqual(len(parsed_app), 1)
        det_app = json.loads(parsed_app[0]["detail_json"])
        self.assertEqual(det_app["word_num"], 240000)
        self.assertEqual(det_app["read_num"], 185000)
        self.assertAlmostEqual(det_app["score_num"], 9.3)
        self.assertEqual(det_app["serial_count"], 110)
        self.assertEqual(det_app["role"], "林川")
        self.assertIn("基建", det_app["tags"])
        self.assertIn("囤货", det_app["tags"])

        # 2. Qidian rank card + detail SSR extracts structured detail_json & bookTags/authorLevel
        qd_rank_html = """
        <ul class="book-img-text">
          <li data-bid="1040001">
            <div class="book-mid-info">
              <h2><a href="//www.qidian.com/book/1040001/">巫师纪元：开局真理面板</a></h2>
              <p class="author"><a class="name">起点老作者</a><a href="/xuanhuan/">奇幻</a><a href="/sub/">剑与魔法</a><span>连载</span></p>
              <p class="intro">穿越巫师世界，手握面板推演魔药与阵法。</p>
              <p class="update">最新更新：第80章 晋升一环</p>
            </div>
            <div class="book-right-info"><div class="total"><p>22.5万字</p></div></div>
          </li>
        </ul>
        """
        qd_items = rcs.parse_qidian_rank_html(qd_rank_html, top_n=10)
        self.assertEqual(len(qd_items), 1)
        qd_det = json.loads(qd_items[0]["detail_json"])
        self.assertEqual(qd_det["word_num"], 225000)
        self.assertEqual(qd_det["status"], "连载中")
        self.assertIn("剑与魔法", qd_det["tags"])

        qd_detail_ssr = (
            '<script id="vite-plugin-ssr_pageContext" type="application/json">'
            + json.dumps(
                {
                    "pageProps": {
                        "pageData": {
                            "bookInfo": {
                                "intro": "硬核巫师流<br/>步步为营",
                                "authorName": "起点老作者",
                                "wordsCnt": 225000,
                                "actionStatus": "连载",
                                "chanName": "奇幻",
                                "bookTags": [{"tagName": "巫师"}, {"tagName": "数据流"}],
                            },
                            "authorInfo": {"authorLevel": "大神"},
                        }
                    }
                },
                ensure_ascii=False,
            )
            + "</script>"
        )
        qd_parsed_det = rcs.parse_book_detail_html(qd_detail_ssr, "qidian")
        self.assertEqual(qd_parsed_det["word_num"], 225000)
        self.assertEqual(qd_parsed_det["author_level"], "大神")
        self.assertIn("巫师", qd_parsed_det["tags"])

        # 3. TOC SSR word_count / publish_time extraction & compute_toc_pacing_metrics
        qd_toc_html = (
            '<script id="vite-plugin-ssr_pageContext" type="application/json">'
            + json.dumps(
                {
                    "pageProps": {
                        "pageData": {
                            "bookInfo": {"bookId": 1040001},
                            "vs": [
                                {
                                    "vS": 0,
                                    "vN": "第一卷 巫师学徒",
                                    "cs": [
                                        {"id": 1, "cN": "第1章 醒来", "cnt": 2500, "uT": "2026-12-01 10:00:00"},
                                        {"id": 2, "cN": "第2章 面板", "cnt": 2600, "uT": "2026-12-01 18:00:00"},
                                        {"id": 3, "cN": "第3章 魔药", "cnt": 2400, "uT": "2026-12-02 10:00:00"},
                                        {"id": 4, "cN": "第4章 试炼", "cnt": 2500, "uT": "2026-12-02 18:00:00"},
                                    ],
                                }
                            ],
                        }
                    }
                },
                ensure_ascii=False,
            )
            + "</script>"
        )
        qd_toc = thp._extract_qidian_toc_entries_from_ssr(qd_toc_html, book_id="1040001", max_count=20)
        self.assertEqual(len(qd_toc), 4)
        self.assertEqual(qd_toc[0]["word_count"], 2500)
        self.assertIn("2026-12-01", qd_toc[0]["publish_time"])
        pacing = thp.compute_toc_pacing_metrics(qd_toc)
        self.assertEqual(pacing["free_total_words"], 10000)
        self.assertEqual(pacing["avg_chapter_words"], 2500)
        self.assertEqual(pacing["golden3_words"], [2500, 2600, 2400])
        self.assertEqual(pacing["golden3_avg_words"], 2500)
        self.assertGreater(pacing["avg_daily_chapters"], 1.5)
        self.assertTrue(bool(pacing["cadence_label"]))

        fq_toc_html = (
            "<script>window.__INITIAL_STATE__="
            + json.dumps(
                {
                    "page": {
                        "chapterListWithVolume": [
                            [
                                {"itemId": "501", "title": "第1章 末世降临", "wordCount": 2100, "firstPassTime": 1764550000},
                                {"itemId": "502", "title": "第2章 百倍空间", "wordCount": 2200, "firstPassTime": 1764636400},
                                {"itemId": "503", "title": "第3章 囤满仓库", "wordCount": 2300, "firstPassTime": 1764722800},
                            ]
                        ]
                    }
                },
                ensure_ascii=False,
            )
            + ";</script>"
        )
        fq_toc = thp._extract_fanqie_toc_entries_from_ssr(fq_toc_html, fq_font="list", max_count=20)
        self.assertEqual(len(fq_toc), 3)
        self.assertEqual(fq_toc[0]["word_count"], 2100)
        self.assertTrue(bool(fq_toc[0]["publish_time"]))

        # 4. Market intelligence 2.0: numeric summary, trope_combos, category_health & veteran-dominated blue ocean
        with database.db_session() as conn:
            conn.execute("DELETE FROM rank_items")
            conn.execute("DELETE FROM rank_lists")
            conn.execute("DELETE FROM fanqie_drought_topics")
            lid = conn.execute(
                "INSERT INTO rank_lists (source_name, url, platform, created_at) VALUES (?, ?, ?, ?)",
                ("番茄APP·男频推荐榜", "https://api5.fq/rank?algo_type=101", "fanqie", "2026-12-20T18:00:00"),
            ).lastrowid
            # 2 rookie-friendly Sci-Fi books (<=30w words) sharing 末世 + 囤货 + 基建
            det_r1 = json.dumps({"tags": ["科幻末世", "囤货", "基建"], "word_num": 180000, "read_num": 120000, "score_num": 9.2, "status": "连载中"}, ensure_ascii=False)
            det_r2 = json.dumps({"tags": ["科幻末世", "囤货", "基建"], "word_num": 250000, "read_num": 90000, "score_num": 9.1, "status": "连载中"}, ensure_ascii=False)
            # 2 veteran-heavy Xuanhuan books (>=1.5M words) sharing 修仙 + 长生
            det_v1 = json.dumps({"tags": ["传统玄幻", "修仙", "长生"], "word_num": 1800000, "read_num": 300000, "score_num": 8.6, "status": "已完结"}, ensure_ascii=False)
            det_v2 = json.dumps({"tags": ["传统玄幻", "修仙", "长生"], "word_num": 2200000, "read_num": 260000, "score_num": 8.7, "status": "连载中"}, ensure_ascii=False)
            conn.execute(
                """
                INSERT INTO rank_items (list_id, rank_num, title, author, category, synopsis, book_id, book_url, stats_text, detail_json)
                VALUES
                  (?, 1, '末世囤货：百倍基建安全屋', '新人A', '科幻末世', '末世天灾囤货基建流', 'b1', 'https://fanqienovel.com/page/b1', '连载中 · 18.0万字', ?),
                  (?, 2, '末世基建：从囤货开始无敌', '新人B', '科幻末世', '末世废土囤货基建', 'b2', 'https://fanqienovel.com/page/b2', '连载中 · 25.0万字', ?),
                  (?, 3, '长生修仙：苟在宗门百万年', '老牌A', '传统玄幻', '凡人修仙长生苟道', 'b3', 'https://fanqienovel.com/page/b3', '已完结 · 180.0万字', ?),
                  (?, 4, '修仙长生录：从杂役到仙尊', '老牌B', '传统玄幻', '传统修仙长生流', 'b4', 'https://fanqienovel.com/page/b4', '连载中 · 220.0万字', ?)
                """,
                (lid, det_r1, lid, det_r2, lid, det_v1, lid, det_v2),
            )
            # Drought topic targeting 修仙 + 长生 (supplied ONLY by 1.8M-2.2M veteran books!)
            conn.execute(
                """
                INSERT INTO fanqie_drought_topics (
                    topic_id, title, description, post_count, post_count_text,
                    saved_count, saved_count_text, heat_score, heat_text, topic_url,
                    extra_metrics_json, seen_count, first_seen_at, last_seen_at
                )
                VALUES ('vet_bo', '求修仙长生苟道文', '要长生修仙节奏稳', 500, '500篇', 200000, '20.0万人', 250000, '25万', '', '{}', 3, '2026-12-20T18:00:00', '2026-12-20T18:00:00')
                """
            )

        intel = mis.compute_market_intelligence(platform="fanqie", limit=20)
        self.assertEqual(intel["summary"]["new_book_count"], 2)
        self.assertAlmostEqual(intel["summary"]["new_book_ratio_pct"], 50.0)
        self.assertGreater(intel["summary"]["median_word_num"], 0)
        self.assertGreater(intel["summary"]["median_read_num"], 0)
        self.assertAlmostEqual(intel["summary"]["high_score_ratio_pct"], 50.0)

        # Tag co-occurrence combos must detect 囤货 × 基建 / 末世 × 囤货
        self.assertTrue(
            any("囤货" in c["pair"] and "基建" in c["pair"] and c["count"] >= 2 for c in intel["trope_combos"])
        )
        # Category health must classify 科幻末世 as rookie_friendly and 传统玄幻 as veteran_heavy
        cat_map = {c["category"]: c for c in intel["category_health"]}
        self.assertEqual(cat_map["科幻末世"]["entry_signal"], "rookie_friendly")
        self.assertAlmostEqual(cat_map["科幻末世"]["new_book_ratio_pct"], 100.0)
        self.assertEqual(cat_map["传统玄幻"]["entry_signal"], "veteran_heavy")
        self.assertAlmostEqual(cat_map["传统玄幻"]["new_book_ratio_pct"], 0.0)

        # Blue-ocean opportunity matched only to 1.8M+ veteran books should flag supply_veteran_dominated
        vet_opp = next(o for o in intel["blue_ocean_opportunities"] if o["topic_id"] == "vet_bo")
        self.assertTrue(vet_opp["supply_veteran_dominated"])
        self.assertEqual(vet_opp["supply_new_book_count"], 0)

        # Daily briefing includes numeric baseline & section 6 combo/rookie tracks
        brief = asyncio.run(mis.generate_daily_briefing(use_llm=False, force_refresh=True))
        self.assertIn("新书占比", brief["report_md"])
        self.assertIn("高频卖点共现组合", brief["report_md"])

    def test_drought_history_plateau_dedup_downsampling_velocity_and_tiered_ai_injection(self):
        """书荒历史首尾去重 + 7天降采样/90天清理 + 24h增速与横盘识别 + AI 分级轻注入 + 起点/书评字段补漏。"""
        from datetime import datetime, timedelta
        from app.routers import projects as proj_router
        from app.services import (
            book_drought_service as bds,
            comment_crawler_service as ccs,
            market_intel_service as mis,
            rank_crawler_service as rcs,
        )

        with database.db_session() as conn:
            conn.execute("DELETE FROM fanqie_drought_topic_history")
            conn.execute("DELETE FROM fanqie_drought_topics")

        # 1. Plateau first+last deduplication: 5 consecutive identical polls -> strictly 2 rows (first + last timestamp)
        base_dt = datetime(2026, 12, 20, 10, 0, 0)
        topic_payload = [
            {
                "topic_id": "t_plateau",
                "title": "求高武无敌流爽文",
                "description": "节奏快不圣母",
                "post_count": 120,
                "post_count_text": "120篇",
                "saved_count": 60000,
                "saved_count_text": "6.0万人",
                "heat_score": 61800.0,
                "heat_text": "6.2万",
                "topic_url": "",
                "extra_metrics": {"sample_books": ["高武：开局觉醒模拟面板"]},
                "raw_json": "{}",
            }
        ]
        for minute_off in range(5):
            ts = (base_dt + timedelta(minutes=minute_off)).isoformat(timespec="seconds")
            bds.record_drought_topics(topic_payload, recorded_at=ts)

        with database.db_session() as conn:
            hist_rows = conn.execute(
                "SELECT recorded_at, saved_count FROM fanqie_drought_topic_history WHERE topic_id = 't_plateau' ORDER BY id ASC"
            ).fetchall()
        self.assertEqual(len(hist_rows), 2)
        self.assertEqual(hist_rows[0]["recorded_at"], "2026-12-20T10:00:00")
        self.assertEqual(hist_rows[1]["recorded_at"], "2026-12-20T10:04:00")

        # 2. When metrics jump, a new point is inserted and velocity computes exploding stage
        jump_payload = [{**topic_payload[0], "saved_count": 68000, "post_count": 160, "heat_score": 70400.0}]
        bds.record_drought_topics(jump_payload, recorded_at=(base_dt + timedelta(hours=2)).isoformat(timespec="seconds"))
        metrics_map = bds.compute_drought_history_metrics(
            ["t_plateau"],
            now_ts=(base_dt + timedelta(hours=2)).timestamp(),
        )
        self.assertEqual(metrics_map["t_plateau"]["saved_24h_delta"], 8000)
        self.assertEqual(metrics_map["t_plateau"]["trend_stage"], "exploding")
        self.assertGreater(metrics_map["t_plateau"]["saved_per_hour"], 3000.0)

        # 3. Tier-2 (>7d daily downsampling) & Tier-3 (>90d pruning) in compact_drought_topic_history
        with database.db_session() as conn:
            # Insert 4 distinct snapshots on a single day 15 days ago + 2 snapshots 100 days ago
            old_day = base_dt - timedelta(days=15)
            for h_idx in range(4):
                conn.execute(
                    """
                    INSERT INTO fanqie_drought_topic_history (topic_id, recorded_at, post_count, saved_count, heat_score, seen_count)
                    VALUES ('t_plateau', ?, ?, ?, ?, 1)
                    """,
                    ((old_day + timedelta(hours=h_idx)).isoformat(timespec="seconds"), 50 + h_idx, 10000 + h_idx * 100, 10500 + h_idx * 100),
                )
            ancient = base_dt - timedelta(days=100)
            for h_idx in range(2):
                conn.execute(
                    """
                    INSERT INTO fanqie_drought_topic_history (topic_id, recorded_at, post_count, saved_count, heat_score, seen_count)
                    VALUES ('t_plateau', ?, ?, ?, ?, 1)
                    """,
                    ((ancient + timedelta(hours=h_idx)).isoformat(timespec="seconds"), 10 + h_idx, 1000 + h_idx * 50, 1100 + h_idx * 50),
                )
        comp_stats = bds.compact_drought_topic_history(
            downsample_after_days=7,
            retention_days=90,
            now_ts=(base_dt + timedelta(hours=2)).timestamp(),
        )
        # 2 middle rows of the 15-day-old day + 1 non-first ancient row deleted = 3 rows compacted
        self.assertGreaterEqual(comp_stats["deleted"], 3)

        # 4. List topics exposes top_cited_books, save_per_post, trend_label
        listed = bds.list_drought_topics(sort="velocity", limit=20)
        self.assertEqual(listed["topics"][0]["topic_id"], "t_plateau")
        self.assertGreater(listed["topics"][0]["save_per_post"], 0)
        self.assertTrue(any(b["title"] == "高武：开局觉醒模拟面板" for b in listed["summary"]["top_cited_books"]))

        # 5. Tiered AI creative-generation context: injects when genre/tags match, stays empty when unrelated
        rel_hit = proj_router._build_relevant_market_context("高武", tags=["无敌流"], idea="高武世界升级")
        self.assertIn("求高武无敌流爽文", rel_hit)
        rel_miss = proj_router._build_relevant_market_context("古言宅斗", tags=["种田"], idea="江南绣娘日常")
        self.assertNotIn("求高武无敌流爽文", rel_miss)

        # 6. Qidian SSR is_vip / week_recommend_num + Review badges (加精 / 已读进度)
        qd_ssr = (
            '<script id="vite-plugin-ssr_pageContext" type="application/json">'
            + json.dumps(
                {
                    "pageProps": {
                        "pageData": {
                            "bookInfo": {
                                "intro": "测试简介",
                                "authorName": "起点作者",
                                "wordsCnt": 500000,
                                "monthTicket": 12000,
                                "totalRecommend": 80000,
                                "weekRecommend": 4500,
                                "isVip": 1,
                            }
                        }
                    }
                },
                ensure_ascii=False,
            )
            + "</script>"
        )
        qd_parsed = rcs.parse_book_detail_html(qd_ssr, "qidian")
        self.assertTrue(qd_parsed["is_vip"])
        self.assertEqual(qd_parsed["week_recommend_num"], 4500)
        self.assertEqual(qd_parsed["ticket_num"], 12000)

        fq_rev_json = json.dumps(
            {
                "data": {
                    "comment_list": [
                        {
                            "comment_id": "c1",
                            "user_name": "老书虫",
                            "content": "前三章节奏炸裂，一口气看到最新章",
                            "digg_count": 88,
                            "reply_count": 6,
                            "read_progress": "已读92%",
                            "score": 10,
                        }
                    ]
                }
            },
            ensure_ascii=False,
        )
        parsed_revs = ccs.parse_fanqie_book_reviews_payload(fq_rev_json, limit=5)
        self.assertEqual(len(parsed_revs), 1)
        self.assertIn("已读92%", parsed_revs[0]["content"])
        self.assertIn("6回复", parsed_revs[0]["content"])

    def test_live_audited_fanqie_drought_app_rank_search_and_review_host_priority(self):
        """端到端覆盖实盘探针挖出的全部官方字段：书荒多窗口热度/男女频/留存/带书率 + APP榜留存/听书/连更/ISO建书时间 + 搜索多标签/更新时间 + 书评域名优先级。"""
        from app.services import (
            book_drought_service as bds,
            comment_crawler_service as ccs,
            fanqie_app_rank_service as fars,
            market_intel_service as mis,
            rank_crawler_service as rcs,
            trend_deconstruct_service as tds,
        )

        # 1. Fanqie Book Drought Square live nested schema (`topic_desc` + `review_feature`)
        live_drought_payload = {
            "data": {
                "cell_view": {
                    "topic_data": [
                        {
                            "title": "私藏虐文，虐到不敢看第二遍",
                            "topic_data": {"topic_id": "6922700425972105742"},
                            "topic_desc": {
                                "topic_id": "6922700425972105742",
                                "topic_title": "私藏虐文，虐到不敢看第二遍",
                                "pure_content": "点进来的都不会失望，留下你的书单大家相互安利种草",
                                "create_time": 1611819525,
                                "newest_reply_time": 1797560322,
                                "comment_count": 4190,
                                "with_book_count": 4009,
                                "visit_count": 215059291,
                                "read_book_count": 727307,
                                "gender": 0,
                                "hot_book_ids": ["7001", "7002"],
                                "server_topic_tags": ["虐文", "情感"],
                                "review_feature": {
                                    "salvation_count_7d": 566,
                                    "show_pv_1d": 1513,
                                    "show_pv_2d": 3300,
                                    "show_pv_7d": 11352,
                                    "show_pv_14d": 26367,
                                    "retain_1day_rate_for_supress_unlimited_booklist": 0.0667,
                                    "topic_gender": "女生向",
                                    "high_single_intent": 0,
                                    "is_low_info_v2": 0,
                                },
                            },
                        },
                        {
                            "title": "求无女主恐怖无限流爽文",
                            "topic_data": {"topic_id": "7777777777777777777"},
                            "topic_desc": {
                                "topic_id": "7777777777777777777",
                                "topic_title": "求无女主恐怖无限流爽文",
                                "pure_content": "只要原创副本智商在线，不要感情戏",
                                "create_time": 1765000000,
                                "comment_count": 300,
                                "with_book_count": 120,
                                "read_book_count": 125000,
                                "gender": 1,
                                "hot_book_ids": ["7617740782291651646"],
                                "server_topic_tags": ["无限流", "无女主", "原创副本"],
                                "review_feature": {
                                    "salvation_count_7d": 4800,
                                    "show_pv_1d": 12000,
                                    "show_pv_2d": 22000,
                                    "show_pv_7d": 52000,
                                    "show_pv_14d": 80000,
                                    "retain_1day_rate_for_supress_unlimited_booklist": 0.142,
                                    "topic_gender": "男生向",
                                    "high_single_intent": 1,
                                    "is_low_info_v2": 0,
                                },
                            },
                        },
                    ]
                }
            }
        }
        parsed_topics = bds.parse_drought_square_payload(live_drought_payload)
        self.assertEqual(len(parsed_topics), 2)
        t_female = next(t for t in parsed_topics if t["topic_id"] == "6922700425972105742")
        self.assertEqual(t_female["saved_count"], 727307)
        self.assertEqual(t_female["description"], "点进来的都不会失望，留下你的书单大家相互安利种草")
        self.assertEqual(t_female["extra_metrics"]["topic_gender"], "女频")
        self.assertEqual(t_female["extra_metrics"]["salvation_count_7d"], 566)
        self.assertAlmostEqual(t_female["extra_metrics"]["retain_1day_pct"], 6.67, places=2)
        self.assertAlmostEqual(t_female["extra_metrics"]["with_book_ratio_pct"], 95.7, places=1)
        self.assertEqual(t_female["extra_metrics"]["server_topic_tags"], ["虐文", "情感"])
        self.assertEqual(t_female["extra_metrics"]["hot_book_ids"], ["7001", "7002"])

        with database.db_session() as conn:
            conn.execute("DELETE FROM fanqie_drought_topic_history")
            conn.execute("DELETE FROM fanqie_drought_topics")
        bds.record_drought_topics(parsed_topics, recorded_at="2026-12-20T21:11:12")

        male_list = bds.list_drought_topics(sort="salvation_7d", gender="male", limit=20)
        self.assertEqual(len(male_list["topics"]), 1)
        m_top = male_list["topics"][0]
        self.assertEqual(m_top["topic_id"], "7777777777777777777")
        self.assertEqual(m_top["topic_gender"], "男频")
        self.assertEqual(m_top["trend_stage"], "exploding")
        self.assertEqual(m_top["salvation_count_7d"], 4800)
        self.assertAlmostEqual(m_top["with_book_ratio_pct"], 40.0, places=1)
        self.assertAlmostEqual(m_top["retain_1day_pct"], 14.2, places=1)

        # 2. Fanqie APP Rank live schema (`all_bookshelf_count`, `shelf_cnt_history`, `read_count_all`, `listen_count`, `keep_publish_days`, ISO `create_time`, `last_publish_time`, `quality_rate`, `book_short_name`)
        live_app_rank = json.dumps(
            {
                "data": {
                    "cell_view": {
                        "cell_data": [
                            {
                                "book_data": [
                                    {
                                        "book_id": "7617740782291651646",
                                        "book_name": "骇夜：我在恐怖游戏里暴富",
                                        "book_short_name": "请活到天明时分",
                                        "author": "阿一不是阿二",
                                        "category": "悬疑脑洞",
                                        "abstract": "无限流+微惊悚+原创副本+无女主",
                                        "creation_status": "1",
                                        "word_number": "861159",
                                        "read_count": "3666949",
                                        "read_count_all": "11659115",
                                        "all_bookshelf_count": "568998",
                                        "shelf_cnt_history": "3723898",
                                        "listen_count": "1557142",
                                        "keep_publish_days": "202",
                                        "last_publish_time": "1797739422",
                                        "create_time": "2026-03-16T14:44:49+08:00",
                                        "score": "9.6",
                                        "quality_rate": "60",
                                        "role": "邵澜",
                                    }
                                ]
                            }
                        ]
                    }
                }
            },
            ensure_ascii=False,
        )
        app_items = fars.parse_fanqie_app_rank_json(live_app_rank, algo_type="101", top_n=10)
        self.assertEqual(len(app_items), 1)
        det = json.loads(app_items[0]["detail_json"])
        self.assertEqual(det["bookshelf_num"], 568998)
        self.assertEqual(det["shelf_cnt_history"], 3723898)
        self.assertAlmostEqual(det["shelf_retention_pct"], 15.3, places=1)
        self.assertEqual(det["read_count_all"], 11659115)
        self.assertAlmostEqual(det["read_retention_pct"], 31.5, places=1)
        self.assertEqual(det["listen_count"], 1557142)
        self.assertAlmostEqual(det["listen_ratio_pct"], 42.5, places=1)
        self.assertEqual(det["keep_publish_days"], 202)
        self.assertGreater(det["daily_avg_words"], 4000)
        self.assertEqual(det["update_ts"], 1797739422)
        self.assertGreater(det["create_ts"], 1770000000)
        self.assertEqual(det["quality_rate"], 60)
        self.assertEqual(det["book_short_name"], "请活到天明时分")

        # Commercial profile fed to AI Prompt must carry the newly derived metrics
        prof, comm_line = tds._extract_item_commercial_profile(app_items[0])
        self.assertAlmostEqual(prof["read_retention_pct"], 31.5, places=1)
        self.assertIn("追读留存31.5%", comm_line)
        self.assertIn("听书:155.7万人", comm_line)
        self.assertIn("官方质量分:60", comm_line)
        self.assertIn("连更202天", comm_line)
        self.assertIn("短书名:请活到天明时分", comm_line)

        # Market intelligence blue-ocean radar must surface official gender, 7d salvation, retain_1day_pct, server_topic_tags
        intel = mis.compute_market_intelligence(platform="fanqie", limit=20)
        bo = next(o for o in intel["blue_ocean_opportunities"] if o["topic_id"] == "7777777777777777777")
        self.assertEqual(bo["topic_gender"], "男频")
        self.assertEqual(bo["salvation_count_7d"], 4800)
        self.assertEqual(bo["trend_stage"], "exploding")
        self.assertIn("原创副本", bo["server_topic_tags"])
        self.assertAlmostEqual(bo["with_book_ratio_pct"], 40.0, places=1)

        # 3. Fanqie Search live schema (`last_chapter_time`, `first_chapter_id`, comma-separated `category`)
        live_search_json = json.dumps(
            {
                "data": {
                    "total_count": 120,
                    "search_book_data_list": [
                        {
                            "book_id": "7111322661631822859",
                            "book_name": "高武：开局全系天赋",
                            "author": "测试作者",
                            "category": "都市高武,系统,穿越,无脑爽,魂穿,全能",
                            "creation_status": "0",
                            "first_chapter_id": "7111330140491088416",
                            "last_chapter_id": "7314588765257744958",
                            "last_chapter_time": "1703079497",
                            "last_chapter_title": "第1200章 超脱，全新天地",
                            "read_count": "52622",
                            "word_count": "2608719",
                        }
                    ],
                }
            },
            ensure_ascii=False,
        )
        s_items, s_total = rcs._parse_fanqie_search_api_json(live_search_json, top_n=10)
        self.assertEqual(len(s_items), 1)
        self.assertIn("120", s_total)
        self.assertEqual(s_items[0]["category"], "都市高武")
        s_det = json.loads(s_items[0]["detail_json"])
        self.assertEqual(s_det["update_ts"], 1703079497)
        self.assertEqual(s_det["first_chapter_id"], "7111330140491088416")
        self.assertIn("系统", s_det["tags"])
        self.assertIn("无脑爽", s_det["tags"])

        # 4. Fanqie review UGC host priority: `novel.snssdk.com` must be demoted from first hop
        self.assertNotEqual(ccs._FANQIE_REVIEW_UGC_HOSTS[0], "https://novel.snssdk.com")
        self.assertEqual(ccs._FANQIE_REVIEW_UGC_HOSTS[-1], "https://novel.snssdk.com")

    def test_qidian_anti_spider_woff_decoder_and_fanqie_seo_prefix_stripping(self):
        """起点反爬 WOFF 字体纯 Python 解码 + <style>@font-face 剥离 + 番茄无书名号 SEO 广告前缀清洗与截断判定。"""
        import struct
        import zlib
        from app.services import rank_crawler_service as rcs

        # Build a valid minimal WOFF 1.0 binary with `cmap` format 12 (100001..100003 -> gids 1..3) and `post` format 2.0
        # Mac standard indices: 24=five, 21=two, 27=eight
        post_data = struct.pack(">I", 0x00020000) + (b"\x00" * 28) + struct.pack(">HHHHH", 4, 0, 24, 21, 27)
        # cmap header (4B) + 1 encoding record (8B) + format 12 subtable (16B header + 1 group * 12B)
        cmap_sub = struct.pack(">HHIIIIII", 12, 0, 28, 0, 1, 100001, 100003, 1)
        cmap_data = struct.pack(">HHHHI", 0, 1, 3, 10, 12) + cmap_sub

        c_cmap = zlib.compress(cmap_data)
        c_post = zlib.compress(post_data)
        off_cmap = 44 + 2 * 20
        off_post = off_cmap + len(c_cmap)
        woff_hdr = struct.pack(">4sIIHHIIHHHHIII", b"wOFF", 0x00010000, off_post + len(c_post), 2, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0)
        td_cmap = struct.pack(">4sIIII", b"cmap", off_cmap, len(c_cmap), len(cmap_data), 0)
        td_post = struct.pack(">4sIIII", b"post", off_post, len(c_post), len(post_data), 0)
        woff_bytes = woff_hdr + td_cmap + td_post + c_cmap + c_post

        fmap = rcs._parse_woff_or_ttf_digit_map(woff_bytes)
        self.assertEqual(fmap, {100001: "5", 100002: "2", 100003: "8"})

        raw_html = """
        <div class="book-img-text"><ul><li data-bid="1049898328">
          <div class="book-mid-info">
            <h2><a href="//www.qidian.com/book/1049898328/">请勿高考时渡劫</a></h2>
            <p class="author"><a class="name">最白的乌鸦</a><em>|</em><a>都市</a><em>|</em><span>连载</span></p>
            <p class="intro">妖魔鬼怪与修士藏在现代社会。</p>
            <p class="update">最新更新 第三百零三章 布偶熊 · 2026-12-20 19:01</p>
          </div>
          <div class="book-right-info"><div class="total">
            <p><style>@font-face{font-family:tIFGmDHj;src:url('https://qdfepccdn.qidian.com/gtimg/qd_anti_spider/tIFGmDHj.woff');}</style><span><span class="tIFGmDHj">&#100001;&#100002;&#100003;</span></span>月票</p>
          </div></div>
        </li></ul></div>
        """
        decoded_html = rcs._apply_qidian_font_map_to_html(raw_html, fmap)
        items = rcs.parse_qidian_rank_html(decoded_html, top_n=5)
        self.assertEqual(len(items), 1)
        self.assertIn("528月票", items[0]["stats_text"])
        self.assertNotIn("@font-face", items[0]["stats_text"])
        det = json.loads(items[0]["detail_json"])
        self.assertEqual(det["ticket_num"], 528)

        # Undecoded anti-spider glyphs must be stripped (zero tofu squares)
        fallback_items = rcs.parse_qidian_rank_html(raw_html, top_n=5)
        self.assertNotIn("@font-face", fallback_items[0]["stats_text"])
        self.assertNotIn("月票", fallback_items[0]["stats_text"])

        # Fanqie SEO prefix without 《》 must be stripped and truncated meta marked incomplete
        seo_raw = "番茄小说提供全民神祇，开局SSS级天赋完整版在线免费阅读，精彩小说尽在番茄小说网。【全民神祇，资源暴增】杨凡开局觉醒SSS级天赋——演..."
        cleaned_seo = rcs._strip_fanqie_seo_prefix(seo_raw)
        self.assertEqual(cleaned_seo, "【全民神祇，资源暴增】杨凡开局觉醒SSS级天赋——演...")
        self.assertTrue(rcs._is_incomplete_fanqie_synopsis(seo_raw))
        self.assertTrue(rcs._is_incomplete_fanqie_synopsis(cleaned_seo))
        self.assertFalse(
            rcs._is_incomplete_fanqie_synopsis(
                "【全民神祇，资源暴增，苟王】全民神祇时代降临，人人点燃神火，开辟神国。杨凡开局觉醒唯一SSS级天赋，从此横推诸天万界，踏上无敌之路。"
            )
        )

    def test_prompt_v4_genre_routing_de_ai_budget_clipping_and_continue_confidence(self):
        """V4 提示词优化回归：5赛道路由、新型AI腔检测、按行边界截断、半章续写防重、分场景对标DNA与续拆低置信度打标。"""
        from app.services.memory_service import load_benchmark_pacing_guide, load_benchmark_scene_dna
        from app.services.moshu_service import (
            build_beat_expand_messages,
            build_director_beat_plan_messages,
            build_micro_de_ai_patch_messages,
            build_writer_messages,
            resolve_genre_track,
            run_de_ai_check,
        )
        from app.services.self_rag_service import _clip_at_line_boundary
        from app.services import trend_deconstruct_service as tds

        # 1. 5-track genre routing
        self.assertEqual(resolve_genre_track("悬疑诡异")["key"], "suspense_mystery")
        self.assertEqual(resolve_genre_track("历史权谋")["key"], "history_intrigue")
        self.assertEqual(resolve_genre_track("都市脑洞")["key"], "urban_brainhole")
        self.assertEqual(resolve_genre_track("古言甜宠")["key"], "character_romance")
        self.assertEqual(resolve_genre_track("东方玄幻")["key"], "upgrade_thrill")

        # 2. De-AI 4.0 catches 2025-2026 LLM clichés (simile templates, pseudo-deep triad, abstract openers)
        ai_v4_sample = (
            "空气中弥漫着铁锈味，那股寒意像一把钝刀刮过脊背。\n"
            "没有废话。没有犹豫。只有死寂。\n"
            "他露出一丝不易察觉的笑意，那一刻他突然明白了真相。"
        )
        rep = run_de_ai_check(ai_v4_sample)
        self.assertGreaterEqual(rep["total_hit_count"], 3)
        self.assertGreaterEqual(len(rep["ending_warnings"]), 1)

        # 3. Line-boundary budget clipping avoids shearing the last bullet in half
        lines_blob = "\n".join(f"- 设定条目{i}：这是完整的一条长设定内容用于边界校验。" for i in range(1, 15))
        clipped = _clip_at_line_boundary(lines_blob, 120)
        self.assertLessEqual(len(clipped), 120)
        self.assertTrue(clipped.endswith("。"))

        # 4. Director beat planner includes partial draft tail; beat writer keeps static prefix cacheable + injects dynamic benchmark_scene_dna
        plan_msgs = build_director_beat_plan_messages(
            chapter_outline="探索废弃病院二楼",
            target_words=1800,
            platform_style="qidian_classic",
            world_bible="",
            character_matrix="",
            prev_memory="",
            volume_memory="",
            benchmark_guide="",
            lorebook_text="",
            ledger_text="",
            instruction="",
            draft_text="林深推开铁门，走廊尽头的红灯忽明忽暗。",
            genre="悬疑诡异",
        )
        self.assertIn("悬疑诡异", plan_msgs[1]["content"])
        self.assertIn("林深推开铁门", plan_msgs[1]["content"])

        beat_msgs = build_beat_expand_messages(
            beat={"beat_no": 1, "scene_type": "battle", "goal": "破局", "target_words": 450},
            beat_index=1,
            total_beats=4,
            written_so_far="",
            platform_style="fanqie_fast",
            style_block="",
            character_matrix="",
            lorebook_text="",
            ledger_text="",
            benchmark_guide="",
            genre="悬疑诡异",
            benchmark_scene_dna="【对标书《测试》本拍场景 DNA（battle）】短句爆破控制在10字内",
        )
        self.assertIn("单段不超过 65 字", beat_msgs[1]["content"])
        self.assertIn("短句爆破控制在10字内", beat_msgs[1]["content"])

        # Regular mode budget-compiled + cross-chapter avoid phrases + micro patch anchor lock
        reg_msgs = build_writer_messages(
            mode="continue",
            platform_style="qidian_classic",
            reference_focus="rhythm_action",
            target_words=1500,
            instruction="",
            draft_text="",
            selected_text="",
            chapter_outline="权谋博弈",
            reference_snippets=[],
            world_bible="世界观" * 3000,
            character_matrix="人物卡" * 3000,
            genre="历史权谋",
            avoid_phrases=["端起茶碗", "敲了敲桌面"],
        )
        self.assertIn("历史权谋", reg_msgs[1]["content"])
        self.assertIn("端起茶碗", reg_msgs[1]["content"])
        self.assertLess(len(reg_msgs[1]["content"]), 9500)

        patch_msgs = build_micro_de_ai_patch_messages(
            "他嘴角微微上扬。",
            "命中嘴角微微上扬",
            voice_anchor="称主角为「小师弟」",
            exit_handoff="停在推门瞬间",
        )
        self.assertIn("小师弟", patch_msgs[1]["content"])
        self.assertIn("停在推门瞬间", patch_msgs[1]["content"])

        # 5. Continue low_metadata tagging covers new_* keys & scene_style_dna
        cont_fake = {
            "new_reusable_formulas": ["推演公式A"],
            "new_style_dna_rules": ["推演规则A"],
            "scene_style_dna": {"battle": "推演打斗DNA"},
            "new_poison_points": [{"location": "第6章", "issue": "可能拖沓"}],
        }
        tds._tag_low_metadata_confidence(cont_fake)
        self.assertTrue(cont_fake["new_reusable_formulas"][0].startswith(tds._LOW_METADATA_CONFIDENCE_NOTE))
        self.assertTrue(cont_fake["new_style_dna_rules"][0].startswith(tds._LOW_METADATA_CONFIDENCE_NOTE))
        self.assertTrue(cont_fake["scene_style_dna"]["battle"].startswith(tds._LOW_METADATA_CONFIDENCE_NOTE))
        self.assertTrue(cont_fake["new_poison_points"][0]["issue"].startswith(tds._LOW_METADATA_CONFIDENCE_NOTE))

        # 6. Benchmark scene_style_dna selective loader
        with database.db_session() as conn:
            rid = conn.execute(
                """
                INSERT INTO book_deconstruct_reports (book_key, platform, title, chapters_analyzed, report_json, status, created_at, updated_at)
                VALUES ('scene_dna_test', 'qidian', '场景DNA测试书', 5, ?, 'done', '2026-12-22T00:00:00', '2026-12-22T00:00:00')
                """,
                (
                    json.dumps(
                        {
                            "scene_style_dna": {
                                "global": "白描克制",
                                "battle": "三招定胜负写清重心",
                                "daily": "市井烟火对话",
                            }
                        },
                        ensure_ascii=False,
                    ),
                ),
            ).lastrowid
        guide_battle = load_benchmark_pacing_guide(int(rid), scene_type="battle")
        self.assertIn("三招定胜负写清重心", guide_battle)
        self.assertNotIn("市井烟火对话", guide_battle)
        self.assertIn("三招定胜负写清重心", load_benchmark_scene_dna(int(rid), scene_type="battle"))

        # 7. Non-overlapping segmented split for close-loop ledger audit (overlap_chars=0 must not duplicate boundary paragraph)
        from app.services.agent_pipeline import split_chapter_for_lossless_audit

        long_paras = [f"第{i}段测试剧情消耗五百灵石用于炼丹推进情节。" + ("细节描写" * 40) for i in range(1, 55)]
        segs_no_overlap = split_chapter_for_lossless_audit("\n\n".join(long_paras), max_seg_chars=2200, overlap_chars=0)
        self.assertGreaterEqual(len(segs_no_overlap), 2)
        first_tail_para = segs_no_overlap[0].split("\n\n")[-1]
        self.assertNotIn(first_tail_para, segs_no_overlap[1])

    def test_fanqie_new_book_show_type_511_ssot_and_incremental_cloud_sync(self):
        """回归验证：1) 番茄APP新书榜 show_type=511 多层嵌套/DFS解析；2) shared/engine_rules.json 跨端 SSOT 一致性；3) 云同步按时间戳+哈希增量合并与非破坏性实体/账本保留。"""
        from pathlib import Path
        from app.services import cloud_sync_service as css
        from app.services import fanqie_app_rank_service as fars
        from app.services import moshu_service as ms

        # 1. Fanqie App 新书榜 (algo_type=108, show_type=511) nested sub-cells + multi-book + camelCase
        new_book_payload = json.dumps(
            {
                "code": 0,
                "data": {
                    "cell_view": {
                        "cell_id": "7098235271900037133",
                        "show_type": 511,
                        "cell_name": "新书榜",
                        "sub_cells": [
                            {
                                "tab_name": "热门新书",
                                "card_list": [
                                    {
                                        "book_data": [
                                            {
                                                "book_id": "7799001122",
                                                "book_name": "我在诡异世界修仙",
                                                "author": "青灯客",
                                                "category": "玄幻脑洞",
                                                "word_number": "126000",
                                                "read_count": "52000",
                                                "rank_score": "980万新书热度",
                                            },
                                            {
                                                "bookId": "7799003344",
                                                "bookName": "大明开局退婚锦衣卫",
                                                "authorName": "墨山河",
                                                "categoryName": "历史脑洞",
                                                "wordNumber": "89000",
                                                "readCount": "31000",
                                            },
                                        ]
                                    }
                                ],
                            }
                        ],
                    }
                },
            },
            ensure_ascii=False,
        )
        parsed_511 = fars.parse_fanqie_app_rank_json(new_book_payload, algo_type="108", top_n=20)
        self.assertEqual(len(parsed_511), 2)
        self.assertEqual(parsed_511[0]["title"], "我在诡异世界修仙")
        self.assertEqual(parsed_511[1]["title"], "大明开局退婚锦衣卫")
        self.assertEqual(parsed_511[1]["book_id"], "7799003344")

        # Deep JSON-string fallback (DFS path)
        deep_payload = json.dumps(
            {
                "code": 0,
                "data": {
                    "cell_view": {
                        "show_type": 511,
                        "extra_blob": json.dumps(
                            {
                                "wrapped": {
                                    "payload": [
                                        {
                                            "book_id": "7799005566",
                                            "book_name": "序列零号玩家",
                                            "author": "深空行者",
                                            "word_number": "150000",
                                        }
                                    ]
                                }
                            },
                            ensure_ascii=False,
                        ),
                    }
                },
            },
            ensure_ascii=False,
        )
        parsed_dfs = fars.parse_fanqie_app_rank_json(deep_payload, algo_type="108", top_n=10)
        self.assertEqual(len(parsed_dfs), 1)
        self.assertEqual(parsed_dfs[0]["title"], "序列零号玩家")

        # Must NEVER treat Fanqie `static_configs` UI DSL card templates ({'key': '#book_name_0'}) as real books
        dsl_template_payload = json.dumps(
            {
                "code": 0,
                "message": "SUCCESS",
                "data": {
                    "cell_view": {
                        "cell_id": 7098235271900037133,
                        "show_type": 511,
                        "cell_name": "新书榜",
                        "algo": 108,
                    },
                    "has_more": False,
                    "static_configs": {
                        "publishing_rank_card": {
                            "ConfigValue": {
                                "rootElement": {
                                    "displayEvent": {
                                        "reportMapper": {
                                            "book_name": {"key": "#book_name_0"},
                                            "book_id": {"key": "#book_id_0"},
                                        }
                                    }
                                }
                            }
                        }
                    },
                },
            },
            ensure_ascii=False,
        )
        self.assertEqual(fars.parse_fanqie_app_rank_json(dsl_template_payload, algo_type="108", top_n=20), [])

        # 2. P0 SSOT parity: shared/engine_rules.json == mobile_app/assets/engine_rules.json and loaded into moshu_service
        repo_root = Path(__file__).resolve().parents[2]
        shared_path = repo_root / "shared" / "engine_rules.json"
        mobile_path = repo_root / "mobile_app" / "assets" / "engine_rules.json"
        self.assertTrue(shared_path.is_file())
        self.assertTrue(mobile_path.is_file())
        self.assertEqual(shared_path.read_text(encoding="utf-8"), mobile_path.read_text(encoding="utf-8"))
        rules_data = json.loads(shared_path.read_text(encoding="utf-8"))
        self.assertEqual(len(ms.GENRE_TRACK_PROFILES), len(rules_data["genre_tracks"]))
        self.assertEqual(len(ms.POSITIVE_CRAFT_EXAMPLES), len(rules_data["positive_craft_examples"]))
        self.assertEqual(len(ms.AI_BLACKLIST_PATTERNS), len(rules_data["de_ai"]["blacklist_patterns"]))

        # 3. P1a Cloud Sync incremental merge: keeps newer local chapter + preserves remote conflict snapshot + preserves local entities
        with database.db_session() as conn:
            pid = conn.execute(
                """
                INSERT INTO projects (title, genre, logline, world_bible, created_at, updated_at)
                VALUES ('增量同步测试书', '悬疑诡异', '本地新版核心梗', '本地世界观', '2026-12-20T10:00:00', '2026-12-23T12:00:00')
                """
            ).lastrowid
            conn.execute(
                """
                INSERT INTO chapters (project_id, chapter_num, title, outline, content, summary, content_hash, word_count, updated_at)
                VALUES (?, 1, '第1章 本地新版', '细纲', '这是本地较新的第一章正文内容。', '摘要', '', 15, '2026-12-23T12:00:00')
                """,
                (pid,),
            )
            conn.execute(
                """
                INSERT INTO chapters (project_id, chapter_num, title, outline, content, summary, content_hash, word_count, updated_at)
                VALUES (?, 2, '第2章 本地旧版', '细纲', '这是本地较旧的第二章正文。', '摘要', '', 12, '2026-12-21T08:00:00')
                """,
                (pid,),
            )
            conn.execute(
                """
                INSERT INTO entities (project_id, name, category, status, description, updated_at)
                VALUES (?, '本地离线新角色', '角色', '活跃', '本地离线新建', '2026-12-23T11:00:00')
                """,
                (pid,),
            )

        incoming_bundle = {
            "projects": [
                {
                    "project": {
                        "title": "增量同步测试书",
                        "genre": "悬疑诡异",
                        "logline": "远端较旧核心梗",
                        "world_bible": "远端旧世界观",
                        "character_matrix": "远端补齐人物卡",
                        "updated_at": "2026-12-22T09:00:00",
                    },
                    "chapters": [
                        {
                            "chapter_num": 1,
                            "title": "第1章 远端旧版",
                            "outline": "细纲",
                            "content": "这是远端较旧的第一章正文。",
                            "summary": "摘要",
                            "word_count": 12,
                            "updated_at": "2026-12-22T09:00:00",
                        },
                        {
                            "chapter_num": 2,
                            "title": "第2章 远端新版",
                            "outline": "细纲",
                            "content": "这是远端较新的第二章完整正文。",
                            "summary": "新摘要",
                            "word_count": 15,
                            "updated_at": "2026-12-23T10:00:00",
                        },
                    ],
                    "entities": [
                        {
                            "name": "远端同步角色",
                            "category": "角色",
                            "status": "活跃",
                            "description": "来自云端",
                            "updated_at": "2026-12-23T10:00:00",
                        }
                    ],
                }
            ]
        }
        res1 = css.apply_core_sync_payload(incoming_bundle)
        self.assertEqual(res1["projects_skipped_count"], 1)
        self.assertEqual(res1["conflicts_preserved_count"], 2)

        # Re-applying identical bundle must skip unchanged chapters & NOT duplicate conflict snapshots
        res2 = css.apply_core_sync_payload(incoming_bundle)
        self.assertEqual(res2["conflicts_preserved_count"], 0)
        self.assertGreaterEqual(res2["chapters_unchanged_count"], 2)

        with database.db_session() as conn:
            proj = conn.execute("SELECT logline, character_matrix FROM projects WHERE id=?", (pid,)).fetchone()
            self.assertEqual(proj["logline"], "本地新版核心梗")
            self.assertEqual(proj["character_matrix"], "远端补齐人物卡")
            ch1 = conn.execute("SELECT content FROM chapters WHERE project_id=? AND chapter_num=1", (pid,)).fetchone()
            ch2 = conn.execute("SELECT content FROM chapters WHERE project_id=? AND chapter_num=2", (pid,)).fetchone()
            self.assertEqual(ch1["content"], "这是本地较新的第一章正文内容。")
            self.assertEqual(ch2["content"], "这是远端较新的第二章完整正文。")
            ent_names = {
                r["name"] for r in conn.execute("SELECT name FROM entities WHERE project_id=?", (pid,)).fetchall()
            }
            self.assertIn("本地离线新角色", ent_names)
            self.assertIn("远端同步角色", ent_names)


if __name__ == "__main__":
    unittest.main()
