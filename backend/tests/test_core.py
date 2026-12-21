r"""
Offline core unit tests for moshu-writer-assistant backend (core services & sync).
Run via:
    cd moshu-writer-assistant/backend
    .\.venv\Scripts\python.exe -B -m unittest discover -s tests -v
"""

import json
from pathlib import Path
import unittest

from _test_helpers import IsolatedDbTestCase, config, database  # noqa: E402
from app.services.agent_pipeline import (  # noqa: E402
    _clamp_score,
    _clean_prose_output,
    _parse_json_obj,
    _sample_text_for_critique,
)
from app.services.cloud_sync_service import (  # noqa: E402
    export_local_full_backup_gz,
    import_local_full_backup,
)
from app.services.json_utils import parse_json_robust  # noqa: E402
from app.services.llm_service import ThinkTagStreamFilter  # noqa: E402
from app.services.memory_service import (  # noqa: E402
    assemble_writer_memory,
    select_relevant_markdown_sections,
)
from app.services.moshu_service import (  # noqa: E402
    build_beat_expand_messages,
    infer_style_scene,
    run_compliance_check,
    run_de_ai_check,
)
from app.services.rag_service import (  # noqa: E402
    _fts_ranked_candidates,
    _strip_think_and_extract_json,
    analyze_chunk_local,
    tokenize_zh,
)
from app.services.task_manager import (  # noqa: E402
    cancel_task,
    clear_finished_tasks,
    complete_task,
    create_task,
    get_task,
    is_cancelled,
    list_tasks,
    mark_stale_tasks_on_startup,
    update_task,
)


class TestAgentAndJsonParsing(unittest.TestCase):
    def test_parse_json_with_think_tags_and_trailing_comma(self):
        raw = '<think>这里有 {花括号} 干扰</think>\n```json\n{"logic_score": 88, "issues": [],}\n```'
        parsed = _parse_json_obj(raw, {"logic_score": 0})
        self.assertEqual(parsed["logic_score"], 88)
        self.assertEqual(parsed["issues"], [])

    def test_rag_extract_json_array_with_think(self):
        raw = '<think>[干扰]</think>[{"index": 0, "summary": "主角一剑破阵", "tags": ["战斗"]}]'
        parsed = _strip_think_and_extract_json(raw, expect_array=True)
        self.assertIsInstance(parsed, list)
        self.assertEqual(parsed[0]["index"], 0)

    def test_clamp_score_variants(self):
        self.assertEqual(_clamp_score("85分", 70), 85)
        self.assertEqual(_clamp_score(120, 70), 100)
        self.assertEqual(_clamp_score(-5, 70), 0)
        self.assertEqual(_clamp_score(None, 72), 72)

    def test_sample_text_preserves_head_and_tail(self):
        long_text = "开篇" * 2000 + "中段" * 2000 + "章末钩子" * 500
        sampled = _sample_text_for_critique(long_text, max_chars=2000)
        self.assertTrue(sampled.startswith("开篇"))
        self.assertTrue(sampled.endswith("章末钩子"))
        self.assertIn("中段略去", sampled)

    def test_clean_prose_strips_fences(self):
        raw = "<think>思考</think>\n```markdown\n正文第一段。\n```"
        self.assertEqual(_clean_prose_output(raw), "正文第一段。")



class TestDeAiAndCompliance(unittest.TestCase):
    def test_de_ai_check_runs_and_scores(self):
        sample = "林渊猛地拔剑，剑锋擦着石壁划出火星。\n\n“滚出去。”他声音发冷。"
        rep = run_de_ai_check(sample)
        self.assertIn("score", rep)
        self.assertGreaterEqual(rep["score"], 0)
        self.assertLessEqual(rep["score"], 100)

    def test_compliance_check_returns_structure(self):
        rep = run_compliance_check("他推开木门，院子里落满枯叶。")
        self.assertIn("passed", rep)
        self.assertIn("hit_count", rep)



class TestDatabaseAndFts5Weights(IsolatedDbTestCase):
    db_filename = "test_moshu.db"

    def test_fts5_four_column_bm25_query(self):
        with database.db_session() as conn:
            cur = conn.execute(
                "INSERT INTO rag_books (title, author, file_name, file_hash, total_chunks, total_chars, created_at) "
                "VALUES (?, ?, ?, ?, ?, ?, ?)",
                ("测试书", "作者", "test.txt", "hash1", 1, 200, "2026-12-14T00:00:00"),
            )
            book_id = cur.lastrowid
            content = "林渊一拳轰碎测灵碑，全场长老骇然失色。"
            meta = analyze_chunk_local(content)
            tok = tokenize_zh(content)
            mtok = tokenize_zh("测试卷 第一章 装逼打脸 测灵碑")
            c_cur = conn.execute(
                "INSERT INTO rag_chunks (book_id, volume_title, chapter_title, chunk_index, content, tags, narrative_role, tokens, char_count) "
                "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)",
                (book_id, "测试卷", "第一章", 0, content, "[]", meta["narrative_role"], tok, len(content)),
            )
            chunk_id = c_cur.lastrowid
            conn.execute(
                "INSERT INTO rag_chunks_fts (chunk_id, book_id, tokens, meta_tokens) VALUES (?, ?, ?, ?)",
                (chunk_id, book_id, tok, mtok),
            )

        ranked = _fts_ranked_candidates(["测灵碑"], ["骇然"], [book_id], limit=10)
        self.assertEqual(len(ranked), 1)
        self.assertEqual(ranked[0][0], chunk_id)



class TestCloudSyncFullBackup(IsolatedDbTestCase):
    db_filename = "test_sync.db"

    def test_full_backup_export_and_import_preserves_all_data_and_excludes_settings(self):
        now = "2026-12-15T12:00:00"
        with database.db_session() as conn:
            conn.execute(
                "INSERT INTO settings (key, value) VALUES ('llm_api_key', 'LOCAL_SECRET_KEY') "
                "ON CONFLICT(key) DO UPDATE SET value = excluded.value"
            )
            p_id = conn.execute(
                "INSERT INTO projects (title, genre, benchmark_report_id, created_at, updated_at) VALUES (?, ?, ?, ?, ?)",
                ("同步测试书", "仙侠", 7, now, now),
            ).lastrowid
            conn.execute(
                "INSERT INTO volume_memories (project_id, volume_index, chapter_start, chapter_end, summary, open_foreshadows, updated_at) "
                "VALUES (?, 1, 1, 5, '第一卷林渊筑基破宗门大阵', '青铜古镜来源未明', ?)",
                (p_id, now),
            )
            e_id = conn.execute(
                "INSERT INTO entities (project_id, name, category, status, description, last_updated_chapter, effective_chapter, updated_at) "
                "VALUES (?, '林渊', '角色', '筑基一层', '外门崛起', 5, 1, ?)",
                (p_id, now),
            ).lastrowid
            conn.execute(
                "INSERT INTO entity_snapshots (project_id, entity_id, chapter_num, status, description, created_at) "
                "VALUES (?, ?, 1, '炼气三层', '初入外门', ?)",
                (p_id, e_id, now),
            )
            ch_id = conn.execute(
                "INSERT INTO chapters (project_id, chapter_num, title, content, word_count, updated_at) "
                "VALUES (?, 1, '第一章', '正文内容', 4, ?)",
                (p_id, now),
            ).lastrowid
            conn.execute(
                "INSERT INTO chapter_versions (chapter_id, label, content, created_at) VALUES (?, '初稿', '正文内容', ?)",
                (ch_id, now),
            )
            conn.execute(
                "INSERT INTO trope_formulas (title, category, steps_md, created_at) VALUES ('退婚流公式', '开篇', '步骤1', ?)",
                (now,),
            )
            rl_id = conn.execute(
                "INSERT INTO rank_lists (source_name, url, platform, top_n, status_code, notice, created_at) "
                "VALUES ('起点月票榜', 'https://www.qidian.com/rank/yuepiao/', 'qidian', 20, 200, 'ok', ?)",
                (now,),
            ).lastrowid
            conn.execute(
                "INSERT INTO rank_items (list_id, rank_num, title, author, book_id, updated_at) "
                "VALUES (?, 1, '大明斩妖司', '青衫客', '10001', ?)",
                (rl_id, now),
            )
            rep_id = conn.execute(
                "INSERT INTO book_deconstruct_reports (book_key, platform, book_id, title, status, progress, chapters_analyzed, report_json, created_at, updated_at) "
                "VALUES ('qidian:10001', 'qidian', '10001', '大明斩妖司', 'done', 100, 10, '{\"summary_verdict\":\"强钩子\"}', ?, ?)",
                (now, now),
            ).lastrowid
            conn.execute(
                "INSERT INTO deconstruct_exemplars (report_id, book_title, chapter_num, scene_type, pattern_tag, technique_note, excerpt, created_at) "
                "VALUES (?, '大明斩妖司', 1, 'battle', '开篇立危', '短句爆破', '刀光劈开夜雨，血珠滚落青砖。', ?)",
                (rep_id, now),
            )
            rb_id = conn.execute(
                "INSERT INTO rag_books (title, author, file_name, file_hash, total_chunks, total_chars, created_at) "
                "VALUES ('参考标杆书', '名家', 'ref.txt', 'abc123', 1, 20, ?)",
                (now,),
            ).lastrowid
            conn.execute(
                "INSERT INTO rag_chunks (book_id, chapter_title, chunk_index, content, tokens, char_count) "
                "VALUES (?, '第一章', 0, '林渊一剑斩断天门。', ?, 9)",
                (rb_id, tokenize_zh("林渊一剑斩断天门。")),
            )

        backup_gz = export_local_full_backup_gz()

        # Switch to a brand-new empty DB with a different API key
        new_db = Path(self._tmpdir.name) / "test_sync_target.db"
        database.DB_PATH = new_db
        config.DB_PATH = new_db
        database.init_db()
        with database.db_session() as conn:
            conn.execute(
                "INSERT INTO settings (key, value) VALUES ('llm_api_key', 'TARGET_DEVICE_KEY') "
                "ON CONFLICT(key) DO UPDATE SET value = excluded.value"
            )

        res = import_local_full_backup(backup_gz)
        self.assertTrue(res["ok"])
        self.assertEqual(res["projects_count"], 1)
        self.assertEqual(res["chapters_count"], 1)
        self.assertEqual(res["versions_count"], 1)
        self.assertEqual(res["formulas_count"], 1)
        self.assertEqual(res["rank_lists_count"], 1)
        self.assertEqual(res["reports_count"], 1)
        self.assertEqual(res["volume_memories_count"], 1)
        self.assertEqual(res["entity_snapshots_count"], 1)
        self.assertEqual(res["exemplars_count"], 1)
        self.assertEqual(res["rag_books_count"], 1)
        self.assertEqual(res["rag_chunks_count"], 1)

        # Ensure settings were NOT overwritten, benchmark_report_id, volume_memories, entity_snapshots & exemplars restored, and FTS5 rebuilt
        with database.db_session() as conn:
            key_row = conn.execute("SELECT value FROM settings WHERE key = 'llm_api_key'").fetchone()
            self.assertEqual(key_row["value"], "TARGET_DEVICE_KEY")
            p_row = conn.execute("SELECT id, benchmark_report_id FROM projects WHERE title = '同步测试书'").fetchone()
            self.assertIsNotNone(p_row)
            self.assertEqual(p_row["benchmark_report_id"], 7)
            snap_row = conn.execute(
                "SELECT chapter_num, status, description FROM entity_snapshots WHERE project_id = ?",
                (p_row["id"],),
            ).fetchone()
            self.assertIsNotNone(snap_row)
            self.assertEqual(snap_row["chapter_num"], 1)
            self.assertEqual(snap_row["status"], "炼气三层")
            ex_row = conn.execute("SELECT excerpt FROM deconstruct_exemplars WHERE book_title = '大明斩妖司'").fetchone()
            self.assertIsNotNone(ex_row)
            self.assertIn("刀光劈开夜雨", ex_row["excerpt"])
            vm_row = conn.execute("SELECT summary, open_foreshadows FROM volume_memories WHERE project_id = ?", (p_row["id"],)).fetchone()
            self.assertIsNotNone(vm_row)
            self.assertIn("筑基破宗门大阵", vm_row["summary"])
            self.assertIn("青铜古镜", vm_row["open_foreshadows"])
            rb_row = conn.execute("SELECT id FROM rag_books WHERE title = '参考标杆书'").fetchone()
            self.assertIsNotNone(rb_row)
            fts_cnt = conn.execute("SELECT COUNT(*) FROM rag_chunks_fts WHERE book_id = ?", (rb_row["id"],)).fetchone()[0]
            self.assertEqual(fts_cnt, 1)



class TestJsonUtilsAndMemoryService(IsolatedDbTestCase):
    db_filename = "test_memory.db"

    def test_parse_json_robust_handles_bullets_inner_quotes_newlines_and_truncation(self):
        malformed = (
            '<think>思考过程</think>\n'
            '{\n'
            '- "summary_verdict": "主角靠"反套路"立威\n第二行补充",\n'
            '- "score": 92,\n'
            '"items": ["第一条", "第二条"'
        )
        parsed = parse_json_robust(malformed, expect_array=False)
        self.assertIsInstance(parsed, dict)
        self.assertIn("反套路", parsed["summary_verdict"])
        self.assertEqual(parsed["score"], 92)
        self.assertEqual(len(parsed["items"]), 2)

    def test_select_relevant_markdown_sections_preserves_late_sections(self):
        world_md = (
            "## 1. 核心梗与金手指\n基础金手指设定。\n\n"
            + "## 2. 庞大背景填充\n" + ("无关历史背景描述。" * 400) + "\n\n"
            + "## 3. 力量体系与化神境\n化神境可破碎虚空，需集齐九转星辰丹。"
        )
        selected = select_relevant_markdown_sections(
            world_md,
            query_blob="本章主角冲击化神境，服下九转星辰丹",
            max_chars=1200,
            always_include_hints=("核心梗", "金手指"),
        )
        self.assertIn("基础金手指设定", selected)
        self.assertIn("九转星辰丹", selected)

    def test_assemble_writer_memory_includes_l2_volume_and_benchmark(self):
        now = "2026-12-15T12:00:00"
        with database.db_session() as conn:
            rep_id = conn.execute(
                "INSERT INTO book_deconstruct_reports (book_key, platform, book_id, title, status, progress, chapters_analyzed, report_json, created_at, updated_at) "
                "VALUES ('qidian:999', 'qidian', '999', '爆款对标书', 'done', 100, 10, ?, ?, ?)",
                ('{"pacing_and_expectation":{"climax_cycle":"每3章一小爽"}}', now, now),
            ).lastrowid
            pid = conn.execute(
                "INSERT INTO projects (title, genre, world_bible, benchmark_report_id, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?)",
                ("长篇测试", "仙侠", "## 1. 核心梗\n斩妖加点\n\n## 2. 东海禁地\n东海有幽冥古船。", rep_id, now, now),
            ).lastrowid
            conn.execute(
                "INSERT INTO volume_memories (project_id, volume_index, chapter_start, chapter_end, summary, open_foreshadows, updated_at) "
                "VALUES (?, 1, 1, 5, '前五章逃出青云宗', '掌门令牌暗藏血契', ?)",
                (pid, now),
            )
            for idx in range(6, 10):
                conn.execute(
                    "INSERT INTO chapters (project_id, chapter_num, title, content, summary, word_count, updated_at) VALUES (?, ?, ?, ?, ?, 100, ?)",
                    (pid, idx, f"第{idx}章", f"第{idx}章正文内容结尾钩子。", f"第{idx}章摘要", now),
                )
            ch10_id = conn.execute(
                "INSERT INTO chapters (project_id, chapter_num, title, outline, content, word_count, updated_at) VALUES (?, 10, '第10章', '探索东海幽冥古船', '', 0, ?)",
                (pid, now),
            ).lastrowid
            conn.execute(
                "INSERT INTO ledger_items (project_id, item_name, category, numeric_value, unit, text_value, notes, updated_at) "
                "VALUES (?, '灵石', '货币资产', 500, '枚', '', '初期积蓄', ?)",
                (pid, now),
            )

        mem = assemble_writer_memory(
            project_id=pid,
            chapter_id=ch10_id,
            chapter_outline="",
            draft_text="",
            instruction="写东海古船遭遇战",
        )
        self.assertIn("幽冥古船", mem["world_bible"])
        self.assertIn("逃出青云宗", mem["volume_memory"])
        self.assertIn("掌门令牌暗藏血契", mem["volume_memory"])
        self.assertIn("第9章摘要", mem["prev_memory"])
        self.assertIn("爆款对标书", mem["benchmark_guide"])
        self.assertIn("每3章一小爽", mem["benchmark_guide"])
        self.assertEqual(len(mem["ledger_items"]), 1)



class TestTaskManager(IsolatedDbTestCase):
    db_filename = "test_tasks.db"

    def test_task_lifecycle_cancel_and_startup_recovery(self):
        t1 = create_task(task_type="book_deconstruct", title="拆书测试", task_id="t_1", progress=10)
        self.assertEqual(t1["status"], "running")
        update_task("t_1", progress=60, detail="拆解中")
        fetched = get_task("t_1")
        self.assertIsNotNone(fetched)
        self.assertEqual(fetched["progress"], 60)

        complete_task("t_1", detail="完成")
        self.assertEqual(get_task("t_1")["status"], "done")

        create_task(task_type="batch_deconstruct", title="批量测试", task_id="t_2")
        self.assertTrue(cancel_task("t_2"))
        self.assertTrue(is_cancelled("t_2"))
        self.assertEqual(get_task("t_2")["status"], "cancelled")

        create_task(task_type="trend_wind_report", title="重启中断测试", task_id="t_3")
        recovered = mark_stale_tasks_on_startup()
        self.assertEqual(recovered["background_tasks"], 1)
        self.assertEqual(get_task("t_3")["status"], "error")

        all_tasks = list_tasks()
        self.assertEqual(len(all_tasks), 3)
        removed = clear_finished_tasks()
        self.assertEqual(removed, 3)
        self.assertEqual(len(list_tasks()), 0)



class TestDirectorCraft2AndStreamFilter(unittest.TestCase):
    def test_think_tag_stream_filter_across_chunk_boundaries(self):
        flt = ThinkTagStreamFilter()
        chunks = [
            "开篇",
            "<th",
            "ink>这是推理模型的内部思考，",
            "不应该出现在正文</thi",
            "nk>\n\n他抬手掀翻了茶盏。",
            "<THINK>第二段思考</THINK>",
            "碎瓷滚落台阶。",
        ]
        out = "".join(flt.feed(c) for c in chunks) + flt.flush()
        self.assertEqual(out, "开篇\n\n他抬手掀翻了茶盏。碎瓷滚落台阶。")
        self.assertNotIn("内部思考", out)
        self.assertNotIn("第二段思考", out)

    def test_beat_expand_epistemic_isolation_and_prefix_cache_stability(self):
        common_kwargs = dict(
            total_beats=3,
            platform_style="qidian_classic",
            style_block="",
            global_style_block="【全局基础文风】短句凌厉",
            scene_style_block="",
            world_bible="## 1. 境界刻度\n筑基境可御剑飞行。",
            prev_memory="上一章结尾：主角刚踏进山门。",
            character_matrix="## 主角\n冷静克制，说话简短。",
            lorebook_text="- [角色] 张长老(怀疑)：外门执事",
            ledger_text="- [货币资产] 下品灵石：120枚",
            benchmark_guide="【对标爆款节奏】章均2200字",
            reference_snippets=[{"book_title": "标杆神作", "content": "刀光一闪，酒碗裂成两半。"}],
            formulas=[{"title": "先抑后扬反杀", "steps_md": "1.轻视 2.亮牌"}],
        )
        beat1 = {
            "beat_no": 1,
            "scene_type": "dialogue",
            "pov_character": "林寒",
            "emotion_level": 4,
            "goal": "林寒交接任务玉简，面对执事刁难保持克制",
            "character_knowledge": {
                "protagonist_knows": "自己袖中藏有真传令牌",
                "protagonist_blind": "执事已在账簿上做了手脚准备诬陷",
                "others_misjudge": "执事以为林寒只是无背景的杂役",
            },
            "exit_handoff": "写到执事合上账簿抬头冷笑即止",
            "do_not_touch": "本拍严禁亮出真传令牌，严禁动手",
        }
        beat2 = {
            "beat_no": 2,
            "scene_type": "thrill",
            "pov_character": "林寒",
            "emotion_level": 8,
            "goal": "执事拍案发难，林寒反问三句拆穿破绽",
            "character_knowledge": {
                "protagonist_knows": "执事刻意压低了灵石折算价",
                "protagonist_blind": "殿外有长老正在旁听",
                "others_misjudge": "执事以为林寒不敢顶撞",
            },
            "exit_handoff": "写到林寒伸手按在账簿上即止",
            "do_not_touch": "严禁提前引出殿外长老",
        }

        m1 = build_beat_expand_messages(beat=beat1, beat_index=1, written_so_far="", past_beats_summary=[], **common_kwargs)
        m2 = build_beat_expand_messages(
            beat=beat2,
            beat_index=2,
            written_so_far="林寒递上玉简……",
            past_beats_summary=["第1拍 [情绪4/10] 已写完：林寒交接任务玉简"],
            **common_kwargs,
        )

        # Prompt Prefix Caching: system prompt must be byte-identical across beats
        self.assertEqual(m1[0]["content"], m2[0]["content"])
        # All assets (world_bible / references / formulas / L1 prev_memory) must be preserved
        self.assertIn("筑基境可御剑飞行", m1[1]["content"])
        self.assertIn("刀光一闪，酒碗裂成两半", m1[1]["content"])
        self.assertIn("先抑后扬反杀", m1[1]["content"])
        self.assertIn("上一章结尾：主角刚踏进山门", m1[1]["content"])
        # Epistemic isolation fields present, and beat 1 must NEVER see beat 2's future plot
        self.assertIn("主角此刻未知", m1[1]["content"])
        self.assertIn("脱敏止步线", m1[1]["content"])
        self.assertIn("负向禁区", m1[1]["content"])
        self.assertNotIn("殿外有长老", m1[1]["content"])
        # Beat 2 sees past consumed beat ledger, not beat 1's prev_memory duplicate
        self.assertIn("前拍已消耗桥段清单", m2[1]["content"])
        self.assertIn("第1拍 [情绪4/10] 已写完", m2[1]["content"])

    def test_infer_style_scene_defaults_to_global_not_battle(self):
        self.assertEqual(infer_style_scene("rhythm_action", "主角在客栈里盘算接下来的计划"), "global")
        self.assertEqual(infer_style_scene("rhythm_action", "两人拔剑交手，剑气纵横"), "battle")
