import sqlite3
from contextlib import contextmanager
from .config import DB_PATH, DEFAULT_SETTINGS


def get_connection() -> sqlite3.Connection:
    conn = sqlite3.connect(str(DB_PATH), timeout=30.0, check_same_thread=False)
    conn.row_factory = sqlite3.Row
    conn.execute("PRAGMA foreign_keys = ON;")
    conn.execute("PRAGMA journal_mode = WAL;")
    conn.execute("PRAGMA synchronous = NORMAL;")
    conn.execute("PRAGMA busy_timeout = 15000;")
    conn.execute("PRAGMA temp_store = MEMORY;")
    conn.execute("PRAGMA cache_size = -64000;")
    conn.execute("PRAGMA mmap_size = 268435456;")
    return conn


@contextmanager
def db_session():
    conn = get_connection()
    try:
        yield conn
        conn.commit()
    except Exception:
        conn.rollback()
        raise
    finally:
        conn.close()


def _ensure_column(conn: sqlite3.Connection, table: str, column: str, col_def: str) -> None:
    cols = {row["name"] for row in conn.execute(f"PRAGMA table_info({table})").fetchall()}
    if column not in cols:
        conn.execute(f"ALTER TABLE {table} ADD COLUMN {column} {col_def}")


def init_db() -> None:
    with db_session() as conn:
        conn.executescript(
            """
            CREATE TABLE IF NOT EXISTS settings (
                key TEXT PRIMARY KEY,
                value TEXT NOT NULL
            );

            CREATE TABLE IF NOT EXISTS projects (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                title TEXT NOT NULL,
                genre TEXT DEFAULT '玄幻',
                logline TEXT DEFAULT '',
                outline_style TEXT DEFAULT '极简升级型',
                world_bible TEXT DEFAULT '',
                character_matrix TEXT DEFAULT '',
                total_outline TEXT DEFAULT '',
                volume_outlines TEXT DEFAULT '',
                style_fingerprint TEXT DEFAULT '',
                created_at TEXT NOT NULL,
                updated_at TEXT NOT NULL
            );

            CREATE TABLE IF NOT EXISTS chapters (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                project_id INTEGER NOT NULL,
                chapter_num INTEGER NOT NULL,
                title TEXT DEFAULT '',
                outline TEXT DEFAULT '',
                content TEXT DEFAULT '',
                summary TEXT DEFAULT '',
                word_count INTEGER DEFAULT 0,
                updated_at TEXT NOT NULL,
                FOREIGN KEY (project_id) REFERENCES projects(id) ON DELETE CASCADE
            );

            CREATE TABLE IF NOT EXISTS rag_books (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                title TEXT NOT NULL,
                author TEXT DEFAULT '',
                file_name TEXT DEFAULT '',
                file_hash TEXT DEFAULT '',
                total_chunks INTEGER DEFAULT 0,
                total_chars INTEGER DEFAULT 0,
                deep_analyzed_chunks INTEGER DEFAULT 0,
                auto_tagged INTEGER DEFAULT 0,
                created_at TEXT NOT NULL
            );

            CREATE TABLE IF NOT EXISTS rag_chunks (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                book_id INTEGER NOT NULL,
                volume_title TEXT DEFAULT '',
                chapter_title TEXT DEFAULT '',
                chunk_index INTEGER NOT NULL,
                content TEXT NOT NULL,
                summary TEXT DEFAULT '',
                tags TEXT DEFAULT '[]',
                narrative_role TEXT DEFAULT '',
                dialogue_ratio REAL DEFAULT 0,
                avg_sentence_len REAL DEFAULT 0,
                action_density REAL DEFAULT 0,
                tokens TEXT DEFAULT '',
                char_count INTEGER DEFAULT 0,
                embedding BLOB,
                FOREIGN KEY (book_id) REFERENCES rag_books(id) ON DELETE CASCADE
            );

            CREATE INDEX IF NOT EXISTS idx_chapters_project ON chapters(project_id, chapter_num);
            CREATE INDEX IF NOT EXISTS idx_chapters_project_updated ON chapters(project_id, updated_at DESC);
            CREATE INDEX IF NOT EXISTS idx_projects_updated ON projects(updated_at DESC);
            CREATE INDEX IF NOT EXISTS idx_rag_chunks_book ON rag_chunks(book_id, chunk_index);

            CREATE TABLE IF NOT EXISTS entities (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                project_id INTEGER NOT NULL,
                name TEXT NOT NULL,
                aliases TEXT DEFAULT '',
                category TEXT DEFAULT '角色',
                status TEXT DEFAULT '活跃',
                trigger_keywords TEXT DEFAULT '',
                description TEXT DEFAULT '',
                last_updated_chapter INTEGER DEFAULT 0,
                updated_at TEXT NOT NULL,
                FOREIGN KEY (project_id) REFERENCES projects(id) ON DELETE CASCADE
            );

            CREATE TABLE IF NOT EXISTS trope_formulas (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                title TEXT NOT NULL,
                category TEXT DEFAULT '爽点桥段',
                source_book TEXT DEFAULT '',
                steps_md TEXT NOT NULL,
                tags TEXT DEFAULT '[]',
                created_at TEXT NOT NULL
            );

            CREATE TABLE IF NOT EXISTS chapter_versions (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                chapter_id INTEGER NOT NULL,
                label TEXT DEFAULT '自动快照',
                content TEXT NOT NULL,
                created_at TEXT NOT NULL,
                FOREIGN KEY (chapter_id) REFERENCES chapters(id) ON DELETE CASCADE
            );

            CREATE TABLE IF NOT EXISTS entity_relations (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                project_id INTEGER NOT NULL,
                source_id INTEGER NOT NULL,
                target_id INTEGER NOT NULL,
                relation_type TEXT NOT NULL,
                description TEXT DEFAULT '',
                effective_chapter INTEGER DEFAULT 0,
                created_at TEXT NOT NULL,
                FOREIGN KEY (project_id) REFERENCES projects(id) ON DELETE CASCADE,
                FOREIGN KEY (source_id) REFERENCES entities(id) ON DELETE CASCADE,
                FOREIGN KEY (target_id) REFERENCES entities(id) ON DELETE CASCADE
            );

            CREATE TABLE IF NOT EXISTS chapter_scenes (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                chapter_id INTEGER NOT NULL,
                scene_order INTEGER NOT NULL,
                title TEXT DEFAULT '',
                pov TEXT DEFAULT '主角',
                location TEXT DEFAULT '',
                conflict TEXT DEFAULT '',
                target_words INTEGER DEFAULT 700,
                content TEXT DEFAULT '',
                updated_at TEXT NOT NULL,
                FOREIGN KEY (chapter_id) REFERENCES chapters(id) ON DELETE CASCADE
            );

            CREATE INDEX IF NOT EXISTS idx_entities_project ON entities(project_id, category);
            CREATE INDEX IF NOT EXISTS idx_chapter_versions ON chapter_versions(chapter_id, created_at);
            CREATE INDEX IF NOT EXISTS idx_entity_relations_proj ON entity_relations(project_id, effective_chapter);
            CREATE INDEX IF NOT EXISTS idx_chapter_scenes ON chapter_scenes(chapter_id, scene_order);

            CREATE TABLE IF NOT EXISTS ledger_items (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                project_id INTEGER NOT NULL,
                item_name TEXT NOT NULL,
                category TEXT DEFAULT '货币资产',
                numeric_value REAL DEFAULT 0,
                unit TEXT DEFAULT '',
                text_value TEXT DEFAULT '',
                notes TEXT DEFAULT '',
                updated_at TEXT NOT NULL,
                FOREIGN KEY (project_id) REFERENCES projects(id) ON DELETE CASCADE
            );

            CREATE INDEX IF NOT EXISTS idx_ledger_project ON ledger_items(project_id, category);

            CREATE TABLE IF NOT EXISTS rank_lists (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                source_name TEXT NOT NULL,
                url TEXT NOT NULL,
                status_code INTEGER DEFAULT 200,
                notice TEXT DEFAULT '',
                created_at TEXT NOT NULL
            );

            CREATE TABLE IF NOT EXISTS rank_items (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                list_id INTEGER NOT NULL,
                rank_num INTEGER NOT NULL,
                title TEXT NOT NULL,
                author TEXT DEFAULT '',
                category TEXT DEFAULT '',
                synopsis TEXT DEFAULT '',
                FOREIGN KEY (list_id) REFERENCES rank_lists(id) ON DELETE CASCADE
            );

            CREATE TABLE IF NOT EXISTS book_deconstruct_reports (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                book_key TEXT NOT NULL UNIQUE,
                platform TEXT DEFAULT 'custom',
                book_id TEXT DEFAULT '',
                book_url TEXT DEFAULT '',
                title TEXT NOT NULL,
                author TEXT DEFAULT '',
                category TEXT DEFAULT '',
                cover_url TEXT DEFAULT '',
                synopsis TEXT DEFAULT '',
                stats_text TEXT DEFAULT '',
                rag_book_id INTEGER DEFAULT 0,
                status TEXT DEFAULT 'done',
                progress INTEGER DEFAULT 0,
                progress_detail TEXT DEFAULT '',
                chapters_analyzed INTEGER DEFAULT 0,
                source_mode TEXT DEFAULT '',
                report_json TEXT DEFAULT '',
                error_msg TEXT DEFAULT '',
                created_at TEXT NOT NULL,
                updated_at TEXT NOT NULL
            );

            CREATE INDEX IF NOT EXISTS idx_book_reports_status ON book_deconstruct_reports(status, updated_at);
            CREATE INDEX IF NOT EXISTS idx_book_reports_platform ON book_deconstruct_reports(platform, updated_at);

            CREATE TABLE IF NOT EXISTS trend_wind_reports (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                title TEXT NOT NULL,
                platform TEXT DEFAULT 'custom',
                category_name TEXT DEFAULT '',
                source_list_id INTEGER DEFAULT 0,
                book_count INTEGER DEFAULT 0,
                deconstructed_count INTEGER DEFAULT 0,
                status TEXT DEFAULT 'done',
                progress INTEGER DEFAULT 100,
                progress_detail TEXT DEFAULT '',
                error_msg TEXT DEFAULT '',
                report_md TEXT NOT NULL,
                created_at TEXT NOT NULL,
                updated_at TEXT NOT NULL
            );

            CREATE INDEX IF NOT EXISTS idx_trend_wind_reports_updated ON trend_wind_reports(platform, updated_at);

            CREATE TABLE IF NOT EXISTS fanqie_drought_topics (
                topic_id TEXT PRIMARY KEY,
                title TEXT NOT NULL,
                description TEXT DEFAULT '',
                post_count INTEGER DEFAULT 0,
                post_count_text TEXT DEFAULT '',
                saved_count INTEGER DEFAULT 0,
                saved_count_text TEXT DEFAULT '',
                heat_score REAL DEFAULT 0,
                heat_text TEXT DEFAULT '',
                topic_url TEXT DEFAULT '',
                extra_metrics_json TEXT DEFAULT '{}',
                seen_count INTEGER DEFAULT 1,
                first_seen_at TEXT NOT NULL,
                last_seen_at TEXT NOT NULL,
                first_post_count INTEGER DEFAULT 0,
                first_saved_count INTEGER DEFAULT 0,
                post_delta INTEGER DEFAULT 0,
                saved_delta INTEGER DEFAULT 0,
                raw_json TEXT DEFAULT ''
            );

            CREATE INDEX IF NOT EXISTS idx_drought_topics_heat ON fanqie_drought_topics(heat_score DESC, saved_count DESC);
            CREATE INDEX IF NOT EXISTS idx_drought_topics_last_seen ON fanqie_drought_topics(last_seen_at DESC);

            CREATE TABLE IF NOT EXISTS fanqie_drought_topic_history (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                topic_id TEXT NOT NULL,
                recorded_at TEXT NOT NULL,
                post_count INTEGER DEFAULT 0,
                saved_count INTEGER DEFAULT 0,
                heat_score REAL DEFAULT 0,
                post_count_text TEXT DEFAULT '',
                saved_count_text TEXT DEFAULT '',
                heat_text TEXT DEFAULT '',
                seen_count INTEGER DEFAULT 1,
                FOREIGN KEY (topic_id) REFERENCES fanqie_drought_topics(topic_id) ON DELETE CASCADE
            );

            CREATE INDEX IF NOT EXISTS idx_drought_history_topic_time ON fanqie_drought_topic_history(topic_id, recorded_at DESC);

            CREATE TABLE IF NOT EXISTS gacha_history (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                genre TEXT DEFAULT '',
                tags_json TEXT DEFAULT '[]',
                idea TEXT DEFAULT '',
                note TEXT DEFAULT '',
                proposals_json TEXT NOT NULL,
                created_at TEXT NOT NULL
            );

            CREATE INDEX IF NOT EXISTS idx_gacha_history_created ON gacha_history(created_at);

            CREATE TABLE IF NOT EXISTS fusion_history (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                source_books_json TEXT DEFAULT '[]',
                extra_focus TEXT DEFAULT '',
                note TEXT DEFAULT '',
                proposals_json TEXT NOT NULL,
                created_at TEXT NOT NULL
            );

            CREATE INDEX IF NOT EXISTS idx_fusion_history_created ON fusion_history(created_at);

            CREATE TABLE IF NOT EXISTS volume_memories (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                project_id INTEGER NOT NULL,
                volume_index INTEGER DEFAULT 1,
                chapter_start INTEGER NOT NULL,
                chapter_end INTEGER NOT NULL,
                summary TEXT NOT NULL,
                open_foreshadows TEXT DEFAULT '',
                updated_at TEXT NOT NULL,
                FOREIGN KEY (project_id) REFERENCES projects(id) ON DELETE CASCADE
            );

            CREATE INDEX IF NOT EXISTS idx_volume_memories_proj ON volume_memories(project_id, chapter_start);

            CREATE TABLE IF NOT EXISTS background_tasks (
                id TEXT PRIMARY KEY,
                task_type TEXT NOT NULL,
                title TEXT DEFAULT '',
                status TEXT DEFAULT 'running',
                progress INTEGER DEFAULT 0,
                detail TEXT DEFAULT '',
                result_json TEXT DEFAULT '',
                error_msg TEXT DEFAULT '',
                created_at TEXT NOT NULL,
                updated_at TEXT NOT NULL
            );

            CREATE INDEX IF NOT EXISTS idx_bg_tasks_updated ON background_tasks(updated_at);

            CREATE TABLE IF NOT EXISTS deconstruct_exemplars (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                report_id INTEGER NOT NULL,
                book_title TEXT DEFAULT '',
                chapter_num INTEGER DEFAULT 0,
                scene_type TEXT DEFAULT 'global',
                pattern_tag TEXT DEFAULT '',
                technique_note TEXT DEFAULT '',
                excerpt TEXT NOT NULL,
                reader_heat INTEGER DEFAULT 0,
                reader_verdict TEXT DEFAULT '',
                created_at TEXT NOT NULL,
                FOREIGN KEY (report_id) REFERENCES book_deconstruct_reports(id) ON DELETE CASCADE
            );

            CREATE INDEX IF NOT EXISTS idx_exemplars_report_scene ON deconstruct_exemplars(report_id, scene_type);

            CREATE TABLE IF NOT EXISTS deconstruct_chapters (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                book_key TEXT NOT NULL,
                report_id INTEGER DEFAULT 0,
                chapter_num INTEGER NOT NULL,
                chapter_id TEXT DEFAULT '',
                title TEXT DEFAULT '',
                content TEXT NOT NULL,
                char_count INTEGER DEFAULT 0,
                source_mode TEXT DEFAULT '',
                created_at TEXT NOT NULL,
                UNIQUE(book_key, chapter_num)
            );

            CREATE INDEX IF NOT EXISTS idx_deconstruct_chapters_key ON deconstruct_chapters(book_key, chapter_num);
            CREATE INDEX IF NOT EXISTS idx_deconstruct_chapters_report ON deconstruct_chapters(report_id, chapter_num);

            CREATE TABLE IF NOT EXISTS book_reviews (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                book_key TEXT NOT NULL,
                platform TEXT DEFAULT 'custom',
                review_id TEXT NOT NULL,
                author TEXT DEFAULT '',
                rating REAL DEFAULT 0,
                likes INTEGER DEFAULT 0,
                sentiment TEXT DEFAULT 'neutral',
                title TEXT DEFAULT '',
                content TEXT NOT NULL,
                created_at TEXT NOT NULL,
                UNIQUE(book_key, review_id)
            );

            CREATE INDEX IF NOT EXISTS idx_book_reviews_key ON book_reviews(book_key, likes DESC);

            CREATE TABLE IF NOT EXISTS chapter_paragraph_comments (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                book_key TEXT NOT NULL,
                chapter_num INTEGER NOT NULL,
                chapter_id TEXT DEFAULT '',
                para_index INTEGER NOT NULL,
                segment_id INTEGER DEFAULT 0,
                comment_count INTEGER DEFAULT 0,
                top_comments_json TEXT DEFAULT '[]',
                sentiment TEXT DEFAULT 'neutral',
                updated_at TEXT NOT NULL,
                UNIQUE(book_key, chapter_num, para_index)
            );

            CREATE INDEX IF NOT EXISTS idx_ch_para_comments_lookup
                ON chapter_paragraph_comments(book_key, chapter_num, comment_count DESC);

            CREATE TABLE IF NOT EXISTS entity_snapshots (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                project_id INTEGER NOT NULL,
                entity_id INTEGER NOT NULL,
                chapter_num INTEGER NOT NULL,
                status TEXT DEFAULT '活跃',
                description TEXT DEFAULT '',
                created_at TEXT NOT NULL,
                UNIQUE(entity_id, chapter_num),
                FOREIGN KEY (project_id) REFERENCES projects(id) ON DELETE CASCADE,
                FOREIGN KEY (entity_id) REFERENCES entities(id) ON DELETE CASCADE
            );

            CREATE INDEX IF NOT EXISTS idx_entity_snapshots_lookup
                ON entity_snapshots(project_id, entity_id, chapter_num);

            CREATE TABLE IF NOT EXISTS llm_usage_logs (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                tier TEXT DEFAULT 'writer',
                model TEXT DEFAULT '',
                call_type TEXT DEFAULT 'chat',
                scene TEXT DEFAULT '',
                scene_label TEXT DEFAULT '',
                scene_category TEXT DEFAULT '',
                scene_detail TEXT DEFAULT '',
                latency_ms INTEGER DEFAULT 0,
                prompt_tokens INTEGER DEFAULT 0,
                completion_tokens INTEGER DEFAULT 0,
                cached_tokens INTEGER DEFAULT 0,
                cache_creation_tokens INTEGER DEFAULT 0,
                reasoning_tokens INTEGER DEFAULT 0,
                total_tokens INTEGER DEFAULT 0,
                usage_estimated INTEGER DEFAULT 0,
                raw_usage_json TEXT DEFAULT '',
                ok INTEGER DEFAULT 1,
                error_msg TEXT DEFAULT '',
                created_at TEXT NOT NULL
            );

            CREATE INDEX IF NOT EXISTS idx_llm_usage_created ON llm_usage_logs(created_at);

            CREATE TABLE IF NOT EXISTS project_chunks (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                project_id INTEGER NOT NULL,
                chapter_id INTEGER NOT NULL,
                chapter_num INTEGER NOT NULL,
                chapter_title TEXT DEFAULT '',
                chunk_index INTEGER NOT NULL,
                content TEXT NOT NULL,
                tokens TEXT DEFAULT '',
                char_count INTEGER DEFAULT 0,
                updated_at TEXT NOT NULL,
                FOREIGN KEY (project_id) REFERENCES projects(id) ON DELETE CASCADE,
                FOREIGN KEY (chapter_id) REFERENCES chapters(id) ON DELETE CASCADE
            );

            CREATE INDEX IF NOT EXISTS idx_project_chunks_proj_ch ON project_chunks(project_id, chapter_num);
            CREATE INDEX IF NOT EXISTS idx_project_chunks_ch ON project_chunks(chapter_id);

            CREATE TABLE IF NOT EXISTS author_exemplars (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                project_id INTEGER NOT NULL,
                scene_type TEXT DEFAULT 'global',
                label TEXT DEFAULT '',
                excerpt TEXT NOT NULL,
                avg_sentence_len REAL DEFAULT 0,
                dialogue_ratio REAL DEFAULT 0,
                action_density REAL DEFAULT 0,
                created_at TEXT NOT NULL,
                FOREIGN KEY (project_id) REFERENCES projects(id) ON DELETE CASCADE
            );

            CREATE INDEX IF NOT EXISTS idx_author_exemplars_proj ON author_exemplars(project_id, scene_type);

            CREATE TABLE IF NOT EXISTS ledger_transactions (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                project_id INTEGER NOT NULL,
                chapter_num INTEGER DEFAULT 0,
                item_name TEXT NOT NULL,
                category TEXT DEFAULT '货币资产',
                delta_value REAL DEFAULT 0,
                balance_after REAL DEFAULT 0,
                unit TEXT DEFAULT '',
                text_value TEXT DEFAULT '',
                reason TEXT DEFAULT '',
                created_at TEXT NOT NULL,
                FOREIGN KEY (project_id) REFERENCES projects(id) ON DELETE CASCADE
            );

            CREATE INDEX IF NOT EXISTS idx_ledger_tx_proj ON ledger_transactions(project_id, chapter_num, id);

            CREATE TABLE IF NOT EXISTS character_voices (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                project_id INTEGER NOT NULL,
                name TEXT NOT NULL,
                speech_pattern TEXT DEFAULT '',
                catchphrases TEXT DEFAULT '',
                taboos TEXT DEFAULT '',
                address_map_json TEXT DEFAULT '{}',
                sample_lines_json TEXT DEFAULT '[]',
                updated_at TEXT NOT NULL,
                UNIQUE(project_id, name),
                FOREIGN KEY (project_id) REFERENCES projects(id) ON DELETE CASCADE
            );

            CREATE INDEX IF NOT EXISTS idx_char_voices_proj ON character_voices(project_id);

            CREATE TABLE IF NOT EXISTS competitor_watchlist (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                book_key TEXT NOT NULL UNIQUE,
                platform TEXT DEFAULT 'fanqie',
                book_id TEXT DEFAULT '',
                book_url TEXT DEFAULT '',
                title TEXT NOT NULL,
                author TEXT DEFAULT '',
                category TEXT DEFAULT '',
                cover_url TEXT DEFAULT '',
                board_name TEXT DEFAULT '',
                initial_rank INTEGER DEFAULT 0,
                best_rank INTEGER DEFAULT 0,
                latest_rank INTEGER DEFAULT 0,
                latest_stats TEXT DEFAULT '',
                latest_chapter TEXT DEFAULT '',
                alert_level TEXT DEFAULT 'normal',
                alert_message TEXT DEFAULT '',
                notes TEXT DEFAULT '',
                history_json TEXT DEFAULT '[]',
                created_at TEXT NOT NULL,
                updated_at TEXT NOT NULL
            );

            CREATE INDEX IF NOT EXISTS idx_comp_watchlist_updated ON competitor_watchlist(updated_at DESC);

            CREATE TABLE IF NOT EXISTS daily_market_briefings (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                brief_date TEXT NOT NULL UNIQUE,
                title TEXT NOT NULL,
                summary_json TEXT DEFAULT '{}',
                report_md TEXT NOT NULL,
                mode TEXT DEFAULT 'deterministic',
                created_at TEXT NOT NULL,
                updated_at TEXT NOT NULL
            );

            CREATE INDEX IF NOT EXISTS idx_daily_briefings_date ON daily_market_briefings(brief_date DESC);

            CREATE TABLE IF NOT EXISTS system_logs (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                created_at TEXT NOT NULL,
                level TEXT DEFAULT 'ERROR',
                category TEXT DEFAULT 'system',
                source TEXT DEFAULT '',
                message TEXT NOT NULL,
                detail TEXT DEFAULT '',
                context_json TEXT DEFAULT '{}'
            );

            CREATE INDEX IF NOT EXISTS idx_system_logs_created ON system_logs(created_at DESC);
            CREATE INDEX IF NOT EXISTS idx_system_logs_level_cat ON system_logs(level, category, id DESC);

            CREATE TABLE IF NOT EXISTS fanqie_book_plain_cache (
                book_id TEXT PRIMARY KEY,
                title TEXT NOT NULL,
                author TEXT DEFAULT '',
                category TEXT DEFAULT '',
                synopsis TEXT DEFAULT '',
                cover_url TEXT DEFAULT '',
                detail_json TEXT DEFAULT '{}',
                updated_at TEXT NOT NULL
            );

            CREATE INDEX IF NOT EXISTS idx_fq_plain_cache_updated ON fanqie_book_plain_cache(updated_at DESC);

            CREATE TABLE IF NOT EXISTS sync_tombstones (
                entity_type TEXT NOT NULL,
                entity_key TEXT NOT NULL,
                deleted_at TEXT NOT NULL,
                PRIMARY KEY (entity_type, entity_key)
            );
            CREATE INDEX IF NOT EXISTS idx_sync_tombstones_deleted ON sync_tombstones(deleted_at DESC);
            CREATE TABLE IF NOT EXISTS cloud_sync_cache (
                scope_key TEXT NOT NULL,
                object_key TEXT NOT NULL,
                etag TEXT DEFAULT '',
                payload_sha256 TEXT DEFAULT '',
                compressed_size INTEGER DEFAULT 0,
                updated_at TEXT NOT NULL,
                PRIMARY KEY (scope_key, object_key)
            );


            CREATE TABLE IF NOT EXISTS ai_generation_history (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                record_uid TEXT UNIQUE NOT NULL,
                project_id INTEGER DEFAULT 0,
                project_title TEXT DEFAULT '',
                chapter_id INTEGER DEFAULT 0,
                chapter_num INTEGER DEFAULT 0,
                kind TEXT NOT NULL,
                title TEXT DEFAULT '',
                content TEXT NOT NULL,
                meta_json TEXT DEFAULT '{}',
                created_at TEXT NOT NULL
            );
            CREATE INDEX IF NOT EXISTS idx_ai_gen_hist_lookup ON ai_generation_history(kind, project_id, chapter_id, id DESC);
            CREATE INDEX IF NOT EXISTS idx_ai_gen_hist_created ON ai_generation_history(created_at DESC);
            """
        )

        # Safe migrations for existing databases
        _ensure_column(conn, "projects", "style_fingerprint", "TEXT DEFAULT ''")
        _ensure_column(conn, "projects", "benchmark_report_id", "INTEGER DEFAULT 0")
        _ensure_column(conn, "chapters", "summary", "TEXT DEFAULT ''")
        _ensure_column(conn, "chapters", "story_day", "TEXT DEFAULT ''")
        _ensure_column(conn, "chapters", "story_location", "TEXT DEFAULT ''")
        _ensure_column(conn, "chapters", "content_hash", "TEXT DEFAULT ''")
        _ensure_column(conn, "entities", "effective_chapter", "INTEGER DEFAULT 0")
        _ensure_column(conn, "projects", "locked_fields_json", "TEXT DEFAULT '[]'")
        _ensure_column(conn, "projects", "dirty_fields_json", "TEXT DEFAULT '{}'")
        _ensure_column(conn, "chapters", "is_locked", "INTEGER DEFAULT 0")
        _ensure_column(conn, "chapters", "outline_locked", "INTEGER DEFAULT 0")
        _ensure_column(conn, "chapters", "content_locked", "INTEGER DEFAULT 0")
        _ensure_column(conn, "chapters", "dirty_flag", "INTEGER DEFAULT 0")
        _ensure_column(conn, "chapters", "dirty_reason", "TEXT DEFAULT ''")
        _ensure_column(conn, "chapters", "dirty_source", "TEXT DEFAULT ''")
        _ensure_column(conn, "chapters", "dirty_updated_at", "TEXT DEFAULT ''")
        _ensure_column(conn, "entities", "is_locked", "INTEGER DEFAULT 0")
        _ensure_column(conn, "entities", "is_archived", "INTEGER DEFAULT 0")
        _ensure_column(conn, "entities", "dirty_flag", "INTEGER DEFAULT 0")
        _ensure_column(conn, "entities", "dirty_reason", "TEXT DEFAULT ''")
        _ensure_column(conn, "entities", "dirty_source", "TEXT DEFAULT ''")
        _ensure_column(conn, "entities", "dirty_updated_at", "TEXT DEFAULT ''")

        _ensure_column(conn, "rag_books", "file_hash", "TEXT DEFAULT ''")
        _ensure_column(conn, "rag_books", "total_chars", "INTEGER DEFAULT 0")
        _ensure_column(conn, "rag_books", "deep_analyzed_chunks", "INTEGER DEFAULT 0")
        _ensure_column(conn, "rag_books", "book_report", "TEXT DEFAULT ''")
        conn.execute("CREATE INDEX IF NOT EXISTS idx_rag_books_hash ON rag_books(file_hash)")

        _ensure_column(conn, "rag_chunks", "volume_title", "TEXT DEFAULT ''")
        _ensure_column(conn, "rag_chunks", "summary", "TEXT DEFAULT ''")
        _ensure_column(conn, "rag_chunks", "narrative_role", "TEXT DEFAULT ''")
        _ensure_column(conn, "rag_chunks", "dialogue_ratio", "REAL DEFAULT 0")
        _ensure_column(conn, "rag_chunks", "avg_sentence_len", "REAL DEFAULT 0")
        _ensure_column(conn, "rag_chunks", "action_density", "REAL DEFAULT 0")
        _ensure_column(conn, "rag_chunks", "dimensions_json", "TEXT DEFAULT '{}'")

        _ensure_column(conn, "rank_lists", "platform", "TEXT DEFAULT 'custom'")
        _ensure_column(conn, "rank_lists", "top_n", "INTEGER DEFAULT 20")
        _ensure_column(conn, "rank_lists", "trend_report", "TEXT DEFAULT ''")
        _ensure_column(conn, "rank_lists", "search_meta_json", "TEXT DEFAULT ''")

        _ensure_column(conn, "rank_items", "book_id", "TEXT DEFAULT ''")
        _ensure_column(conn, "rank_items", "book_url", "TEXT DEFAULT ''")
        _ensure_column(conn, "rank_items", "cover_url", "TEXT DEFAULT ''")
        _ensure_column(conn, "rank_items", "stats_text", "TEXT DEFAULT ''")
        _ensure_column(conn, "rank_items", "rag_book_id", "INTEGER DEFAULT 0")
        _ensure_column(conn, "rank_items", "chapters_analyzed", "INTEGER DEFAULT 0")
        _ensure_column(conn, "rank_items", "source_mode", "TEXT DEFAULT ''")
        _ensure_column(conn, "rank_items", "deconstruct_report", "TEXT DEFAULT ''")
        _ensure_column(conn, "rank_items", "detail_json", "TEXT DEFAULT ''")
        _ensure_column(conn, "rank_items", "updated_at", "TEXT DEFAULT ''")
        _ensure_column(conn, "book_deconstruct_reports", "tags_json", "TEXT DEFAULT '[]'")

        _ensure_column(conn, "trend_wind_reports", "status", "TEXT DEFAULT 'done'")
        _ensure_column(conn, "trend_wind_reports", "progress", "INTEGER DEFAULT 100")
        _ensure_column(conn, "trend_wind_reports", "progress_detail", "TEXT DEFAULT ''")
        _ensure_column(conn, "trend_wind_reports", "error_msg", "TEXT DEFAULT ''")
        _ensure_column(conn, "deconstruct_chapters", "chapter_id", "TEXT DEFAULT ''")
        _ensure_column(conn, "deconstruct_exemplars", "reader_heat", "INTEGER DEFAULT 0")
        _ensure_column(conn, "deconstruct_exemplars", "reader_verdict", "TEXT DEFAULT ''")

        _ensure_column(conn, "llm_usage_logs", "scene", "TEXT DEFAULT ''")
        _ensure_column(conn, "llm_usage_logs", "scene_label", "TEXT DEFAULT ''")
        _ensure_column(conn, "llm_usage_logs", "scene_category", "TEXT DEFAULT ''")
        _ensure_column(conn, "llm_usage_logs", "scene_detail", "TEXT DEFAULT ''")
        _ensure_column(conn, "llm_usage_logs", "cache_creation_tokens", "INTEGER DEFAULT 0")
        _ensure_column(conn, "llm_usage_logs", "reasoning_tokens", "INTEGER DEFAULT 0")
        _ensure_column(conn, "llm_usage_logs", "total_tokens", "INTEGER DEFAULT 0")
        _ensure_column(conn, "llm_usage_logs", "usage_estimated", "INTEGER DEFAULT 0")
        _ensure_column(conn, "llm_usage_logs", "raw_usage_json", "TEXT DEFAULT ''")
        conn.execute("CREATE INDEX IF NOT EXISTS idx_llm_usage_scene ON llm_usage_logs(scene, created_at)")
        conn.execute("CREATE INDEX IF NOT EXISTS idx_llm_usage_model ON llm_usage_logs(model, created_at)")
        conn.execute("CREATE INDEX IF NOT EXISTS idx_rank_items_list_rank ON rank_items(list_id, rank_num)")
        conn.execute("CREATE INDEX IF NOT EXISTS idx_rank_lists_platform_id ON rank_lists(platform, id DESC)")

        # Ensure multi-column FTS5 table (tokens + meta_tokens)
        fts_cols = {row["name"] for row in conn.execute("PRAGMA table_info(rag_chunks_fts)").fetchall()}
        if "meta_tokens" not in fts_cols:
            conn.execute("DROP TABLE IF EXISTS rag_chunks_fts")
            conn.execute(
                """
                CREATE VIRTUAL TABLE rag_chunks_fts USING fts5(
                    chunk_id UNINDEXED,
                    book_id UNINDEXED,
                    tokens,
                    meta_tokens,
                    tokenize='unicode61'
                )
                """
            )
            chunks_count = conn.execute("SELECT COUNT(*) FROM rag_chunks").fetchone()[0]
            if chunks_count > 0:
                conn.execute(
                    "INSERT INTO rag_chunks_fts (chunk_id, book_id, tokens, meta_tokens) "
                    "SELECT id, book_id, tokens, chapter_title FROM rag_chunks"
                )

        # Ensure Self-Book RAG FTS5 virtual table for authored chapters
        self_fts_exists = conn.execute(
            "SELECT name FROM sqlite_master WHERE type='table' AND name='project_chunks_fts'"
        ).fetchone()
        if not self_fts_exists:
            conn.execute(
                """
                CREATE VIRTUAL TABLE project_chunks_fts USING fts5(
                    chunk_id UNINDEXED,
                    project_id UNINDEXED,
                    chapter_num UNINDEXED,
                    tokens,
                    tokenize='unicode61'
                )
                """
            )

        for key, value in DEFAULT_SETTINGS.items():
            conn.execute(
                "INSERT OR IGNORE INTO settings (key, value) VALUES (?, ?)",
                (key, value),
            )
