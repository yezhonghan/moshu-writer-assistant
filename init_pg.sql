-- 墨枢作家助手 PostgreSQL 初始化脚本
-- 适用于：Supabase / Neon / 阿里云 RDS PostgreSQL / 腾讯云 PostgreSQL / 自建 Docker PG
-- 说明：如果使用本工程后端「一键自动初始化」，程序会自动执行本脚本；若直连 Supabase REST，可在 SQL Editor 中执行一次。

CREATE TABLE IF NOT EXISTS settings (
    key TEXT PRIMARY KEY,
    value TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS projects (
    id BIGSERIAL PRIMARY KEY,
    title TEXT NOT NULL,
    genre TEXT DEFAULT '玄幻',
    logline TEXT DEFAULT '',
    outline_style TEXT DEFAULT '极简升级型',
    world_bible TEXT DEFAULT '',
    character_matrix TEXT DEFAULT '',
    total_outline TEXT DEFAULT '',
    volume_outlines TEXT DEFAULT '',
    style_fingerprint TEXT DEFAULT '',
    benchmark_report_id INTEGER DEFAULT 0,
    created_at TEXT NOT NULL,
    updated_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS chapters (
    id BIGSERIAL PRIMARY KEY,
    project_id BIGINT NOT NULL REFERENCES projects(id) ON DELETE CASCADE,
    chapter_num INTEGER NOT NULL,
    title TEXT DEFAULT '',
    outline TEXT DEFAULT '',
    content TEXT DEFAULT '',
    summary TEXT DEFAULT '',
    story_day TEXT DEFAULT '',
    story_location TEXT DEFAULT '',
    content_hash TEXT DEFAULT '',
    word_count INTEGER DEFAULT 0,
    updated_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS rag_books (
    id BIGSERIAL PRIMARY KEY,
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
    id BIGSERIAL PRIMARY KEY,
    book_id BIGINT NOT NULL REFERENCES rag_books(id) ON DELETE CASCADE,
    volume_title TEXT DEFAULT '',
    chapter_title TEXT DEFAULT '',
    chunk_index INTEGER NOT NULL,
    content TEXT NOT NULL,
    summary TEXT DEFAULT '',
    tags TEXT DEFAULT '[]',
    narrative_role TEXT DEFAULT '',
    dialogue_ratio DOUBLE PRECISION DEFAULT 0,
    avg_sentence_len DOUBLE PRECISION DEFAULT 0,
    action_density DOUBLE PRECISION DEFAULT 0,
    tokens TEXT DEFAULT '',
    char_count INTEGER DEFAULT 0
);

CREATE TABLE IF NOT EXISTS entities (
    id BIGSERIAL PRIMARY KEY,
    project_id BIGINT NOT NULL REFERENCES projects(id) ON DELETE CASCADE,
    name TEXT NOT NULL,
    aliases TEXT DEFAULT '',
    category TEXT DEFAULT '角色',
    status TEXT DEFAULT '活跃',
    trigger_keywords TEXT DEFAULT '',
    description TEXT DEFAULT '',
    last_updated_chapter INTEGER DEFAULT 0,
    updated_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS entity_relations (
    id BIGSERIAL PRIMARY KEY,
    project_id BIGINT NOT NULL REFERENCES projects(id) ON DELETE CASCADE,
    source_id BIGINT NOT NULL REFERENCES entities(id) ON DELETE CASCADE,
    target_id BIGINT NOT NULL REFERENCES entities(id) ON DELETE CASCADE,
    relation_type TEXT NOT NULL,
    description TEXT DEFAULT '',
    effective_chapter INTEGER DEFAULT 0,
    created_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS ledger_items (
    id BIGSERIAL PRIMARY KEY,
    project_id BIGINT NOT NULL REFERENCES projects(id) ON DELETE CASCADE,
    item_name TEXT NOT NULL,
    category TEXT DEFAULT '货币资产',
    numeric_value DOUBLE PRECISION DEFAULT 0,
    unit TEXT DEFAULT '',
    text_value TEXT DEFAULT '',
    notes TEXT DEFAULT '',
    updated_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS trope_formulas (
    id BIGSERIAL PRIMARY KEY,
    title TEXT NOT NULL,
    category TEXT DEFAULT '爽点桥段',
    source_book TEXT DEFAULT '',
    steps_md TEXT NOT NULL,
    tags TEXT DEFAULT '[]',
    created_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS volume_memories (
    id BIGSERIAL PRIMARY KEY,
    project_id BIGINT NOT NULL REFERENCES projects(id) ON DELETE CASCADE,
    volume_index INTEGER DEFAULT 1,
    chapter_start INTEGER NOT NULL,
    chapter_end INTEGER NOT NULL,
    summary TEXT NOT NULL,
    open_foreshadows TEXT DEFAULT '',
    updated_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS entity_snapshots (
    id BIGSERIAL PRIMARY KEY,
    project_id BIGINT NOT NULL REFERENCES projects(id) ON DELETE CASCADE,
    entity_id BIGINT NOT NULL REFERENCES entities(id) ON DELETE CASCADE,
    chapter_num INTEGER NOT NULL,
    status TEXT DEFAULT '活跃',
    description TEXT DEFAULT '',
    created_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS ledger_transactions (
    id BIGSERIAL PRIMARY KEY,
    project_id BIGINT NOT NULL REFERENCES projects(id) ON DELETE CASCADE,
    chapter_num INTEGER DEFAULT 0,
    item_name TEXT NOT NULL,
    category TEXT DEFAULT '货币资产',
    delta_value DOUBLE PRECISION DEFAULT 0,
    balance_after DOUBLE PRECISION DEFAULT 0,
    unit TEXT DEFAULT '',
    text_value TEXT DEFAULT '',
    reason TEXT DEFAULT '',
    created_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS author_exemplars (
    id BIGSERIAL PRIMARY KEY,
    project_id BIGINT NOT NULL REFERENCES projects(id) ON DELETE CASCADE,
    scene_type TEXT DEFAULT 'global',
    label TEXT DEFAULT '',
    excerpt TEXT NOT NULL,
    avg_sentence_len DOUBLE PRECISION DEFAULT 0,
    dialogue_ratio DOUBLE PRECISION DEFAULT 0,
    action_density DOUBLE PRECISION DEFAULT 0,
    created_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS character_voices (
    id BIGSERIAL PRIMARY KEY,
    project_id BIGINT NOT NULL REFERENCES projects(id) ON DELETE CASCADE,
    name TEXT NOT NULL,
    speech_pattern TEXT DEFAULT '',
    catchphrases TEXT DEFAULT '',
    taboos TEXT DEFAULT '',
    address_map_json TEXT DEFAULT '{}',
    sample_lines_json TEXT DEFAULT '[]',
    updated_at TEXT NOT NULL
);

ALTER TABLE projects ADD COLUMN IF NOT EXISTS benchmark_report_id INTEGER DEFAULT 0;
ALTER TABLE chapters ADD COLUMN IF NOT EXISTS story_day TEXT DEFAULT '';
ALTER TABLE chapters ADD COLUMN IF NOT EXISTS story_location TEXT DEFAULT '';
ALTER TABLE chapters ADD COLUMN IF NOT EXISTS content_hash TEXT DEFAULT '';
ALTER TABLE entities ADD COLUMN IF NOT EXISTS effective_chapter INTEGER DEFAULT 0;

CREATE INDEX IF NOT EXISTS idx_chapters_project ON chapters(project_id, chapter_num);
CREATE INDEX IF NOT EXISTS idx_rag_chunks_book ON rag_chunks(book_id, chunk_index);
CREATE INDEX IF NOT EXISTS idx_entities_project ON entities(project_id, category);
