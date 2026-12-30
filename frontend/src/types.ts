export type ThinkingMode = 'auto' | 'enabled' | 'disabled' | 'default';
export type WebSearchProvider = 'auto' | 'dashscope' | 'deepseek' | 'off';

export interface AppSettings {
  llm_base_url: string;
  llm_api_key: string;
  llm_model: string;
  architect_llm_base_url: string;
  architect_llm_api_key: string;
  architect_llm_model: string;
  fast_llm_base_url: string;
  fast_llm_api_key: string;
  fast_llm_model: string;
  architect_thinking_mode?: ThinkingMode;
  writer_thinking_mode?: ThinkingMode;
  fast_thinking_mode?: ThinkingMode;
  embedding_mode: 'local_hybrid' | 'api';
  embedding_base_url: string;
  embedding_api_key: string;
  embedding_model: string;
  compliance_enabled?: string;
  reviews_in_ai_enabled?: string;
  web_search_enabled?: string;
  web_search_provider?: WebSearchProvider;
  web_search_max_results?: number;
}

export interface Chapter {
  id: number;
  project_id: number;
  chapter_num: number;
  title: string;
  outline: string;
  content: string;
  summary: string;
  story_day?: string;
  story_location?: string;
  content_hash?: string;
  word_count: number;
  is_locked?: number;
  outline_locked?: number;
  content_locked?: number;
  dirty_flag?: number;
  dirty_reason?: string;
  dirty_source?: string;
  dirty_updated_at?: string;
  updated_at: string;
}

export interface NovelProject {
  id: number;
  title: string;
  genre: string;
  logline: string;
  outline_style: string;
  world_bible?: string;
  character_matrix?: string;
  total_outline?: string;
  volume_outlines?: string;
  style_fingerprint?: string;
  locked_fields_json?: string;
  dirty_fields_json?: string;
  benchmark_report_id?: number;
  benchmark_report_title?: string;
  created_at: string;
  updated_at: string;
  chapters?: Chapter[];
}

export interface RagBook {
  id: number;
  title: string;
  author: string;
  file_name: string;
  total_chunks: number;
  total_chars?: number;
  deep_analyzed_chunks?: number;
  auto_tagged: number;
  elapsed_ms?: number;
  book_report?: string;
  created_at: string;
}

export interface BookDeconstructionReport {
  story_overview: string;
  deconstruction_dimensions?: {
    genre_positioning?: string;
    pov_and_hook?: string;
    thrill_mechanism?: string;
    pacing_rhythm?: string;
  };
  world_bible: string;
  character_cards?: {
    name: string;
    role: string;
    personality: string;
    desire_and_flaw: string;
    ability: string;
    arc: string;
  }[];
  character_relations: string;
  golden_three_chapters: string;
  plot_and_pacing: string;
  style_and_techniques: string;
}

export interface RagJobStatus {
  job_id: string;
  stage: string;
  progress: number;
  detail: string;
  error?: string | null;
  book?: RagBook | null;
}

export interface RagChunk {
  id: number;
  book_id: number;
  book_title?: string;
  volume_title?: string;
  chapter_title: string;
  chunk_index: number;
  content: string;
  summary?: string;
  tags: string[];
  narrative_role?: string;
  dialogue_ratio?: number;
  avg_sentence_len?: number;
  action_density?: number;
  char_count: number;
  dimensions?: Record<string, string>;
  structural_patterns?: string[];
  score?: number;
  match_reasons?: string[];
}

export interface StyleMetricsSnapshot {
  avg_sentence_len: number;
  sentence_len_std: number;
  short_para_ratio: number;
  dialogue_ratio: number;
}

export interface SceneStateLedger {
  location?: string;
  present_characters?: string[];
  exited_characters?: string[];
  held_items?: string[];
  injuries_and_status?: string;
  revealed_info?: string[];
  spent_imagery?: string[];
}

export interface DeAiReport {
  total_chars: number;
  non_empty_paragraphs: number;
  score: number;
  total_hit_count: number;
  blacklist_hits: {
    line: number;
    match: string;
    count: number;
    tip: string;
    snippet: string;
  }[];
  psych_tell_hits?: {
    line: number;
    match: string;
    count: number;
    tip: string;
    snippet: string;
  }[];
  long_paragraphs: {
    line: number;
    length: number;
    snippet: string;
  }[];
  ending_warnings: string[];
  consecutive_subject_runs?: {
    start_line: number;
    subject: string;
    count: number;
  }[];
  repeated_phrases?: string[];
  structural_warnings?: string[];
  style_metrics?: StyleMetricsSnapshot;
}

export interface LorebookEntity {
  id: number;
  project_id: number;
  name: string;
  aliases: string;
  category: '角色' | '势力' | '功法' | '宝物' | '地点' | '伏笔';
  status: string;
  trigger_keywords: string;
  description: string;
  last_updated_chapter: number;
  updated_at: string;
}

export interface TropeFormula {
  id: number;
  title: string;
  category: string;
  source_book: string;
  steps_md: string;
  tags: string[];
  created_at: string;
}

export interface CloseLoopReport {
  de_ai_report: DeAiReport;
  summary: string;
  consistency_issues: {
    severity: 'high' | 'medium' | 'low';
    category?: string;
    evidence?: string;
    issue: string;
    suggestion: string;
  }[];
  entity_updates: {
    name: string;
    category: '角色' | '势力' | '功法' | '宝物' | '地点' | '伏笔';
    status: string;
    description: string;
  }[];
  relation_updates?: {
    source: string;
    target: string;
    relation_type: string;
    description: string;
  }[];
  ledger_updates?: {
    item_name: string;
    category: string;
    numeric_value: number;
    unit: string;
    text_value: string;
    notes: string;
  }[];
  applied_entities_count?: number;
  applied_relations_count?: number;
}

export interface ChapterVersion {
  id: number;
  chapter_id: number;
  label: string;
  content: string;
  created_at: string;
}

export interface PacingRadar {
  total_chapters: number;
  total_words: number;
  open_foreshadows: {
    id: number;
    name: string;
    description: string;
    last_updated_chapter: number;
  }[];
  warnings: string[];
}

export interface EntityRelation {
  id: number;
  project_id: number;
  source_id: number;
  target_id: number;
  source_name?: string;
  target_name?: string;
  relation_type: string;
  description: string;
  effective_chapter: number;
}

export interface ChapterScene {
  id: number;
  chapter_id: number;
  scene_order: number;
  title: string;
  pov: string;
  location: string;
  conflict: string;
  target_words: number;
  content: string;
  updated_at: string;
}

export interface SurgicalPatch {
  id: number;
  issue_type: string;
  original_excerpt: string;
  revised_excerpt: string;
  reason: string;
  match_tier?: 'exact' | 'normalized' | 'anchor' | 'fuzzy' | string;
  applied?: boolean;
}

export interface DirectorBeatKnowledge {
  protagonist_knows?: string;
  protagonist_blind?: string;
  others_misjudge?: string;
}

export interface DirectorBeat {
  beat_no: number;
  scene_type?: string;
  pov_character?: string;
  emotion_level?: number;
  goal: string;
  character_knowledge?: DirectorBeatKnowledge;
  exit_handoff?: string;
  do_not_touch?: string;
  info_gap?: string;
  action_anchors?: string;
  dialogue_tone?: string;
  target_words?: number;
}

export interface DirectorReport {
  scores: {
    logic: number;
    thrill: number;
    craft: number;
    retention: number;
    voice: number;
  };
  audited_segments?: number;
  style_diagnostics?: {
    de_ai_score: number;
    style_metrics?: StyleMetricsSnapshot;
    structural_warnings?: string[];
  };
  critic_issues: { severity: string; detail: string; fix: string }[];
  reader_comments: { persona: string; score: number; comment: string }[];
  ooc_warnings: { character: string; line: string; reason: string }[];
  needs_patch: boolean;
  patched_text: string;
  surgical_patches?: SurgicalPatch[];
  post_patch_verification?: {
    before_de_ai_score: number;
    after_de_ai_score: number;
    score_delta: number;
    verified: boolean;
    warning?: string;
  };
}

export interface Golden3Report {
  metrics: {
    total_chars: number;
    dialogue_ratio: number;
    avg_sentence_len: number;
    action_density: number;
    rag_benchmark_dialogue: number;
    rag_benchmark_sentence_len: number;
  };
  report: string;
}

export interface LedgerItem {
  id: number;
  project_id: number;
  item_name: string;
  category: '境界' | '货币资产' | '底牌次数' | '坐标' | '其他';
  numeric_value: number;
  unit: string;
  text_value: string;
  notes: string;
  updated_at: string;
}

export interface ComplianceReport {
  passed: boolean;
  hit_count: number;
  skipped?: boolean;
  active_poison_rules?: string[];
  hits: {
    line: number;
    match: string;
    category: string;
    tip: string;
    snippet: string;
  }[];
}

export interface StoryAnalytics {
  total_chapters: number;
  total_words: number;
  total_entities: number;
  open_foreshadows: number;
  closed_foreshadows: number;
  ledger: LedgerItem[];
  xinghe_alerts?: string[];
  chapter_stats: {
    chapter_num: number;
    title: string;
    word_count: number;
    dialogue_ratio: number;
    de_ai_score: number;
    thrill_density: number;
    has_summary: boolean;
  }[];
}

export interface PresetBoard {
  id: string;
  platform: 'qidian' | 'fanqie' | 'custom' | string;
  name: string;
  url: string;
  desc: string;
}

export interface ChapterBeat {
  chapter_num: number;
  title: string;
  role: string;
  setup_cost?: string;
  info_asymmetry?: string;
  conflict: string;
  payoff: string;
  hook: string;
  pacing_score?: number;
}

export interface ReaderFeedbackHighlight {
  chapter_num?: number;
  excerpt_hint: string;
  heat_signal?: string;
  why_it_works: string;
}

export interface ReaderFeedbackPoison {
  location?: string;
  issue: string;
  reader_evidence?: string;
  avoidance_rule?: string;
}

export interface ReaderFeedbackAudit {
  sentiment_summary?: string;
  validated_highlights?: ReaderFeedbackHighlight[];
  poison_points?: ReaderFeedbackPoison[];
}

export interface ReaderFeedbackStats {
  reviews_count: number;
  positive_count: number;
  negative_count: number;
  hot_paragraphs_count: number;
  total_para_comments: number;
}

export interface BookReviewItem {
  review_id: string;
  author: string;
  rating: number;
  likes: number;
  sentiment: 'positive' | 'negative' | 'neutral' | string;
  title?: string;
  content: string;
  created_at?: string;
}

export interface BookReviewsResponse {
  book_key: string;
  platform: string;
  total_count: number;
  total_remote?: number;
  positive_count: number;
  negative_count: number;
  avg_rating: number;
  has_more?: boolean;
  next_offset?: number;
  notice?: string;
  reviews: BookReviewItem[];
  top_positive: BookReviewItem[];
  top_negative: BookReviewItem[];
}

export interface ParagraphCommentItem {
  id: string;
  author: string;
  content: string;
  likes: number;
  sentiment: 'positive' | 'negative' | 'neutral' | string;
  created_at?: string;
}

export interface ChapterParagraphCommentsItem {
  chapter_num?: number;
  chapter_id?: string;
  para_index: number;
  segment_id: number;
  comment_count: number;
  sentiment: 'highlight' | 'plot_hole' | 'controversy' | 'neutral' | string;
  top_comments: ParagraphCommentItem[];
  page?: number;
  sort?: 'hot' | 'latest' | string;
  has_more?: boolean;
}

export interface ChapterCommentsResponse {
  book_key: string;
  platform: string;
  chapter_num: number;
  chapter_id?: string;
  supported: boolean;
  total_comments: number;
  hot_paragraphs_count: number;
  notice?: string;
  paragraphs: ChapterParagraphCommentsItem[];
}

export interface RankBookDeconstructReport {
  book_title: string;
  author?: string;
  category?: string;
  tags?: string[];
  stats_text?: string;
  book_url?: string;
  rank_num: number;
  platform: string;
  source_mode: 'local_rag_fulltext' | 'online_free_chapters' | 'metadata_only' | string;
  requested_chapters: number;
  analyzed_chapters: number;
  generated_at?: string;
  metrics?: {
    chapters_count: number;
    total_chars: number;
    avg_chapter_chars: number;
    dialogue_ratio: number;
    avg_sentence_len: number;
    short_para_ratio: number;
    action_density: number;
    pacing_profile: string;
  };
  summary_verdict?: string;
  commercial_packaging?: {
    title_formula?: string;
    logline?: string;
    target_audience?: string;
    goldfinger_grade?: string;
    goldfinger_loop?: string;
  };
  golden_three_chapters?: {
    ch1?: string;
    ch2?: string;
    ch3?: string;
  };
  chapter_beats?: ChapterBeat[];
  pacing_and_expectation?: {
    climax_cycle?: string;
    expectation_ladder?: string;
    reaction_chain?: string;
  };
  world_and_characters?: {
    protagonist_profile?: string;
    antagonist_and_cast?: string;
    world_hook?: string;
  };
  style_dna_rules?: string[];
  scene_style_dna?: Record<string, string>;
  exemplars_count?: number;
  reusable_formulas?: string[];
  reader_feedback_audit?: ReaderFeedbackAudit;
  reader_feedback_stats?: ReaderFeedbackStats;
  raw_markdown?: string;
}

export interface BookDeconstructReportRecord {
  id: number;
  book_key: string;
  platform: 'qidian' | 'fanqie' | 'custom' | string;
  book_id: string;
  book_url: string;
  title: string;
  author: string;
  category: string;
  cover_url: string;
  synopsis: string;
  stats_text: string;
  tags?: string[];
  cached_chapters_count?: number;
  rag_book_id: number;
  status: 'queued' | 'running' | 'done' | 'error' | string;
  progress: number;
  progress_detail: string;
  chapters_analyzed: number;
  source_mode: string;
  report_json: string;
  error_msg: string;
  created_at: string;
  updated_at: string;
}

export interface FanqieCategoryItem {
  id: string;
  name: string;
}

export interface FanqieCategoryGroup {
  key: string;
  label: string;
  gender: '1' | '0' | string;
  rtype: '2' | '1' | string;
  categories: FanqieCategoryItem[];
}

export interface QidianBoardItem {
  id: string;
  name: string;
  url: string;
  group: 'hot' | 'new' | string;
}

export interface PlatformCategoriesPayload {
  fanqie_groups: FanqieCategoryGroup[];
  qidian_boards: QidianBoardItem[];
  updated_at: string;
  source: string;
  synced_counts?: { fanqie: number; qidian: number };
}

export interface TrendWindReportRecord {
  id: number;
  title: string;
  platform: 'qidian' | 'fanqie' | 'custom' | string;
  category_name: string;
  source_list_id: number;
  book_count: number;
  deconstructed_count: number;
  status?: 'running' | 'done' | 'error' | string;
  progress?: number;
  progress_detail?: string;
  error_msg?: string;
  report_md: string;
  created_at: string;
  updated_at: string;
}

export interface GachaHistoryRecord {
  id: number;
  genre: string;
  tags: string[];
  idea: string;
  note: string;
  proposals: GachaProposal[];
  created_at: string;
}

export interface TrendBatchJob {
  job_id: string;
  list_id: number;
  stage: 'running' | 'done' | 'error' | 'cancelled' | string;
  progress: number;
  completed: number;
  skipped?: number;
  continued?: number;
  failed: number;
  total: number;
  chapter_count: number;
  current_book?: string;
  detail: string;
  error?: string | null;
  trend_report?: string;
}

export interface RankItem {
  id: number;
  list_id: number;
  rank_num: number;
  title: string;
  author: string;
  category: string;
  synopsis: string;
  book_id?: string;
  book_url?: string;
  cover_url?: string;
  stats_text?: string;
  rag_book_id?: number;
  chapters_analyzed?: number;
  source_mode?: string;
  deconstruct_report?: string;
  detail_json?: string;
  updated_at?: string;
}

export interface RankBookDetail {
  item_id: number;
  rank_num: number;
  title: string;
  author: string;
  author_level?: string;
  category: string;
  synopsis: string;
  stats_text: string;
  book_id: string;
  book_url: string;
  cover_url: string;
  platform: string;
  source_name: string;
  tags: string[];
  word_count: string;
  word_num?: number;
  read_num?: number;
  read_count_all?: number;
  read_retention_pct?: number;
  bookshelf_num?: number;
  shelf_cnt_history?: number;
  shelf_retention_pct?: number;
  listen_count?: number;
  listen_ratio_pct?: number;
  keep_publish_days?: number;
  daily_avg_words?: number;
  quality_rate?: number;
  book_short_name?: string;
  ticket_num?: number;
  recommend_num?: number;
  week_recommend_num?: number;
  is_vip?: boolean;
  fans_num?: number;
  serial_count?: number;
  avg_chapter_words?: number;
  update_ts?: number;
  create_ts?: number;
  role?: string;
  score_num?: number;
  status: string;
  latest_chapter: string;
  detail_enriched: boolean;
}

export interface SearchFilterOption {
  label: string;
  value: string;
  url: string;
  active?: boolean;
}

export interface SearchFilterGroup {
  key: string;
  label: string;
  options: SearchFilterOption[];
}

export interface SearchSortOption {
  label: string;
  value: string;
  url: string;
  active?: boolean;
}

export interface SearchMeta {
  platform: 'qidian' | 'fanqie' | string;
  keyword?: string;
  total_text?: string;
  reset_url?: string;
  selected?: { label: string; remove_url: string }[];
  groups: SearchFilterGroup[];
  sorts: SearchSortOption[];
}

export interface RankList {
  id: number;
  source_name: string;
  url: string;
  platform?: 'qidian' | 'fanqie' | 'custom' | string;
  top_n?: number;
  status_code: number;
  notice: string;
  trend_report?: string;
  search_meta?: SearchMeta | null;
  items: RankItem[];
  item_count?: number;
  created_at: string;
}

export interface DroughtTopicHistoryPoint {
  id?: number;
  topic_id?: string;
  recorded_at: string;
  post_count: number;
  saved_count: number;
  heat_score: number;
  post_count_text?: string;
  saved_count_text?: string;
  heat_text?: string;
  seen_count?: number;
}

export interface DroughtTopic {
  topic_id: string;
  title: string;
  description: string;
  post_count: number;
  post_count_text: string;
  saved_count: number;
  saved_count_text: string;
  heat_score: number;
  heat_text: string;
  topic_url: string;
  extra_metrics: Record<string, unknown>;
  seen_count: number;
  first_seen_at: string;
  last_seen_at: string;
  first_post_count: number;
  first_saved_count: number;
  post_delta: number;
  saved_delta: number;
  saved_24h_delta?: number;
  post_24h_delta?: number;
  heat_24h_delta?: number;
  saved_per_hour?: number;
  heat_per_hour?: number;
  save_per_post?: number;
  span_hours?: number;
  plateau_hours?: number;
  trend_stage?: 'exploding' | 'rising' | 'steady' | 'cooling' | string;
  trend_label?: string;
  topic_gender?: string;
  salvation_count_7d?: number;
  show_pv_1d?: number;
  show_pv_2d?: number;
  show_pv_7d?: number;
  show_pv_14d?: number;
  pv_week_wow_ratio?: number;
  pv_daily_accel?: number;
  retain_1day_pct?: number;
  with_book_count?: number;
  with_book_ratio_pct?: number;
  hot_book_ids?: string[];
  server_topic_tags?: string[];
  topic_create_ts?: number;
  newest_reply_ts?: number;
  high_single_intent?: boolean;
  is_low_info?: boolean;
  recent_history: DroughtTopicHistoryPoint[];
}

export interface DroughtSquareStatus {
  enabled: boolean;
  source_url: string;
  interval_sec: number;
  scheduler_active: boolean;
  last_fetch_at: string;
  last_fetch_ok: boolean;
  last_fetch_count: number;
  last_new_count: number;
  last_updated_count: number;
  last_error: string;
  last_raw_preview?: string;
  total_polls: number;
  last_cloud_sync_at: string;
  last_cloud_sync_status: string;
}

export interface DroughtSquareResponse {
  status: DroughtSquareStatus;
  summary: {
    total_topics: number;
    total_history_points: number;
    total_posts_sum: number;
    total_saved_sum: number;
    exploding_count?: number;
    rising_count?: number;
    male_count?: number;
    female_count?: number;
    top_cited_books?: Array<{ title: string; topic_count: number; total_saved: number }>;
  };
  topics: DroughtTopic[];
}

export interface MarketIntelConsensusBook {
  item_id: number;
  list_id: number;
  platform: string;
  book_id: string;
  title: string;
  author: string;
  author_level?: string;
  category: string;
  synopsis: string;
  book_url: string;
  cover_url: string;
  stats_text: string;
  word_num?: number;
  read_num?: number;
  ticket_num?: number;
  score_num?: number;
  serial_count?: number;
  avg_chapter_words?: number;
  status?: string;
  is_new_book?: boolean;
  update_freshness?: string;
  is_stalled?: boolean;
  tags?: string[];
  board_count: number;
  best_rank: number;
  avg_rank: number;
  boards: Array<{ name: string; rank: number }>;
  chapters_analyzed: number;
}

export interface MarketIntelRisingMover {
  item_id: number;
  platform: string;
  board_name: string;
  book_id: string;
  title: string;
  author: string;
  author_level?: string;
  category: string;
  book_url: string;
  cover_url: string;
  stats_text: string;
  word_num?: number;
  read_num?: number;
  ticket_num?: number;
  score_num?: number;
  avg_chapter_words?: number;
  status?: string;
  is_new_book?: boolean;
  update_freshness?: string;
  is_stalled?: boolean;
  current_rank: number;
  previous_rank: number | null;
  rank_delta: number | null;
  move_type: 'riser' | 'new_entry';
  cur_fetched_at: string;
  prev_fetched_at: string;
}

export interface MarketIntelBlueOcean {
  topic_id: string;
  title: string;
  description: string;
  keywords: string[];
  saved_count: number;
  saved_count_text: string;
  post_count: number;
  post_count_text: string;
  heat_score: number;
  seen_count: number;
  saved_delta: number;
  post_delta: number;
  saved_24h_delta?: number;
  post_24h_delta?: number;
  saved_per_hour?: number;
  save_per_post?: number;
  plateau_hours?: number;
  trend_stage?: 'exploding' | 'rising' | 'steady' | 'cooling' | string;
  trend_label?: string;
  topic_gender?: string;
  salvation_count_7d?: number;
  show_pv_1d?: number;
  show_pv_7d?: number;
  show_pv_14d?: number;
  pv_week_wow_ratio?: number;
  retain_1day_pct?: number;
  with_book_ratio_pct?: number;
  server_topic_tags?: string[];
  hot_book_ids?: string[];
  topic_url: string;
  supply_count: number;
  supply_new_book_count?: number;
  supply_new_book_ratio_pct?: number;
  supply_median_word_num?: number;
  supply_veteran_dominated?: boolean;
  gap_score: number;
  signal: 'blue_ocean' | 'rising_niche' | 'red_ocean';
  signal_label: string;
  matched_books: Array<{
    title: string;
    author: string;
    platform: string;
    board_name: string;
    rank_num: number;
    book_url: string;
    hit_cnt: number;
    word_num?: number;
    is_new_book?: boolean;
  }>;
  drought_sample_books?: string[];
}

export interface MarketIntelAutoScanConfig {
  enabled: boolean;
  interval_hours: number;
  last_scan_at: string;
  last_summary: string;
  core_boards_count: number;
  core_boards: Array<{ name: string; platform: string }>;
  scheduler_active: boolean;
  running_now: boolean;
  last_scan_ok: boolean;
  last_boards_ok: number;
  last_boards_total: number;
  last_error: string;
}

export interface MarketIntelArbitrage {
  trope: string;
  direction: 'qidian_to_fanqie' | 'fanqie_to_qidian';
  direction_label: string;
  source_platform: 'qidian' | 'fanqie';
  target_platform: 'qidian' | 'fanqie';
  qidian_count: number;
  fanqie_count: number;
  drought_topics: number;
  drought_saved: number;
  arbitrage_score: number;
  pitch_hint: string;
  source_books: Array<{ title: string; author: string; board_name: string; rank_num: number; book_url: string }>;
  target_books: Array<{ title: string; author: string; board_name: string; rank_num: number; book_url: string }>;
  drought_samples: string[];
}

export interface MarketIntelPoisonRule {
  id: string;
  label: string;
  rule: string;
  matched_count: number;
  saved_sum: number;
  post_sum: number;
  sample_topics: Array<{ topic_id: string; title: string; saved_count: number; post_count: number }>;
  anti_keywords: string[];
}

export interface MarketIntelTropeCombo {
  pair: string[];
  label: string;
  count: number;
  share_pct: number;
  new_book_count: number;
  new_book_ratio_pct: number;
  median_word_num: number;
  avg_read_num: number;
  avg_score: number;
  sample_books: string[];
}

export interface MarketIntelCategoryHealth {
  category: string;
  count: number;
  share_pct: number;
  new_book_count?: number;
  new_book_ratio_pct?: number;
  completed_count?: number;
  completed_ratio_pct?: number;
  median_word_num?: number;
  median_read_num?: number;
  median_ticket_num?: number;
  avg_chapter_words?: number;
  stalled_ratio_pct?: number;
  veteran_author_ratio_pct?: number;
  avg_score?: number;
  high_score_ratio_pct?: number;
  entry_signal?: 'rookie_friendly' | 'balanced' | 'veteran_heavy' | string;
  entry_label?: string;
}

export interface MarketIntelOverview {
  generated_at: string;
  platform: string;
  auto_scan?: MarketIntelAutoScanConfig;
  summary: {
    tracked_boards: number;
    unique_books: number;
    consensus_count: number;
    movers_count: number;
    drought_topics_count: number;
    blue_ocean_count: number;
    arbitrage_count: number;
    watchlist_count: number;
    deconstructed_books: number;
    new_book_count?: number;
    new_book_ratio_pct?: number;
    median_word_num?: number;
    median_read_num?: number;
    median_ticket_num?: number;
    avg_chapter_words_median?: number;
    stalled_book_count?: number;
    veteran_author_count?: number;
    high_score_ratio_pct?: number;
    combo_count?: number;
  };
  consensus_books: MarketIntelConsensusBook[];
  rising_movers: MarketIntelRisingMover[];
  blue_ocean_opportunities: MarketIntelBlueOcean[];
  arbitrage_opportunities: MarketIntelArbitrage[];
  poison_rules: MarketIntelPoisonRule[];
  hot_tropes: Array<{
    trope: string;
    count: number;
    share_pct: number;
    sample_books: string[];
  }>;
  trope_combos?: MarketIntelTropeCombo[];
  category_health?: MarketIntelCategoryHealth[];
  hot_categories: MarketIntelCategoryHealth[];
}

export interface CompetitorWatchItem {
  id: number;
  book_key: string;
  platform: string;
  book_id: string;
  book_url: string;
  title: string;
  author: string;
  category: string;
  cover_url: string;
  board_name: string;
  initial_rank: number;
  best_rank: number;
  latest_rank: number;
  latest_stats: string;
  latest_chapter: string;
  alert_level: 'surge' | 'new_milestone' | 'normal';
  alert_message: string;
  notes: string;
  history: Array<{
    recorded_at: string;
    rank: number;
    board_name: string;
    stats_text: string;
    latest_chapter: string;
  }>;
  created_at: string;
  updated_at: string;
}

export interface BenchmarkScoreResult {
  ok: boolean;
  platform: string;
  total_score: number;
  dimensions: {
    title_hook: number;
    market_demand: number;
    differentiation: number;
    pacing_and_hook: number;
  };
  hit_tropes: string[];
  drought_matched_tropes: string[];
  similar_books: Array<{
    title: string;
    author: string;
    board_name: string;
    rank_num: number;
    book_url: string;
    similarity_pct: number;
  }>;
  triggered_poisons: Array<{ rule: string; hits: string; advice: string }>;
  opening_metrics: {
    char_count?: number;
    short_para_pct?: number;
    dialogue_pct?: number;
    first500_conflict_hits?: number;
  };
  suggestions: string[];
  ai_review_md: string;
  benchmark_sample_size: number;
}

export interface DroughtFusionResult {
  ok: boolean;
  history_id: number;
  topic_id: string;
  topic_title: string;
  source_books: string[];
  proposals: FusionProposal[];
  generated_at: string;
}

export interface DailyMarketBriefing {
  id: number;
  brief_date: string;
  title: string;
  summary: Record<string, unknown>;
  report_md: string;
  mode: 'deterministic' | 'llm_enhanced';
  created_at: string;
  updated_at: string;
}

export interface DroughtTopicPitchResult {
  ok: boolean;
  topic_id: string;
  topic_title: string;
  generated_at: string;
  pitch_md: string;
  matched_books: MarketIntelBlueOcean['matched_books'];
}

export type PlatformStyle =
  | 'qidian_classic'
  | 'fanqie_fast'
  | 'feilu_cool'
  | 'urban_brainhole'
  | 'fanfic_immersion';

export interface FusionProposal {
  title: string;
  genre: string;
  logline: string;
  goldfinger: string;
  conflict: string;
  fusion_notes: string;
  viability_score?: number;
  risk_audit?: string;
}

export interface FusionHistoryRecord {
  id: number;
  source_books: string[];
  extra_focus: string;
  note: string;
  proposals: FusionProposal[];
  created_at: string;
}

export interface SmartImportResult {
  project: NovelProject;
  chapters_imported: number;
  ai_reverse_ok: boolean;
}

export interface GachaProposal {
  title: string;
  genre: string;
  rarity?: 'SSR' | 'SR' | 'R' | string;
  hook_tags: string[];
  logline: string;
  goldfinger: string;
  opening_conflict: string;
}

export interface StorageConfig {
  pg_dsn: string;
  obj_provider: 's3' | 'supabase_storage';
  obj_endpoint: string;
  obj_bucket: string;
  obj_region: string;
  obj_access_key: string;
  obj_secret_key: string;
  auto_cloud_sync?: string;
}

export interface CloudSyncSummary {
  ok: boolean;
  url?: string;
  rag_url?: string;
  core_size?: number;
  rag_size?: number;
  projects_count: number;
  chapters_count: number;
  versions_count?: number;
  formulas_count?: number;
  rank_lists_count?: number;
  reports_count?: number;
  volume_memories_count?: number;
  entity_snapshots_count?: number;
  exemplars_count?: number;
  conflicts_preserved_count?: number;
  rag_books_count?: number;
  rag_chunks_count?: number;
}

export interface BackgroundTask {
  id: string;
  task_type: string;
  title: string;
  status: 'running' | 'queued' | 'done' | 'error' | 'cancelled' | string;
  progress: number;
  detail: string;
  result_json?: string;
  result?: Record<string, unknown> | null;
  error_msg?: string;
  created_at: string;
  updated_at: string;
}

export interface ChatTurn {
  role: 'user' | 'assistant';
  content: string;
}

export interface BatchChapterOutlineItem {
  id: number;
  chapter_num: number;
  title: string;
  pacing_role: string;
  tension_score: number;
  outline: string;
}

export interface BatchChapterOutlineResult {
  arc_theme: string;
  count: number;
  chapters: BatchChapterOutlineItem[];
  created_chapters?: number[];
  updated_chapters?: number[];
  skipped_locked?: number[];
  skipped_existing?: number[];
}

export interface ClearUnlockedOutlinesResult {
  ok: boolean;
  mode?: 'clear_outlines' | 'delete_empty_chapters';
  cleared_count: number;
  cleared_chapters: number[];
  deleted_count?: number;
  deleted_chapters?: number[];
  skipped_locked: number[];
  skipped_has_content: number[];
}

export interface LlmTierMetric {
  tier: string;
  calls: number;
  ok_calls?: number;
  success_rate: number;
  avg_latency_ms: number;
  prompt_tokens: number;
  completion_tokens: number;
  cached_tokens: number;
  cache_creation_tokens?: number;
  reasoning_tokens?: number;
  total_tokens?: number;
  cache_hit_ratio?: number;
}

export interface LlmPricingRates {
  inputPer1M: number;
  cachedPer1M: number;
  cacheCreationPer1M?: number;
  outputPer1M: number;
  reasoningPer1M?: number | null;
}

export interface LlmPricingContextTier extends LlmPricingRates {
  label: string;
  maxPromptTokens: number;
}

export interface LlmPricingPeakSchedule {
  enabled: boolean;
  mode: 'deepseek_cn_workday' | 'custom_offpeak_window';
  offPeakStart?: string;
  offPeakEnd?: string;
  offPeakRates: LlmPricingRates;
}

export interface LlmPricingRule extends LlmPricingRates {
  pattern: string;
  label: string;
  currency?: 'CNY' | 'USD';
  peakSchedule?: LlmPricingPeakSchedule;
  contextTiers?: LlmPricingContextTier[];
}

export interface LlmModelMetric {
  model: string;
  tiers: string[];
  calls: number;
  ok_calls: number;
  success_rate: number;
  avg_latency_ms: number;
  prompt_tokens: number;
  uncached_prompt_tokens: number;
  completion_tokens: number;
  cached_tokens: number;
  cache_creation_tokens: number;
  reasoning_tokens: number;
  total_tokens: number;
  cache_hit_ratio: number;
  estimated_cost_rmb?: number;
  cache_saved_rmb?: number;
  off_peak_saved_rmb?: number;
  pricing_matched?: boolean;
}

export interface LlmSceneMetric {
  scene: string;
  scene_label: string;
  scene_category: string;
  models: string[];
  calls: number;
  ok_calls: number;
  success_rate: number;
  avg_latency_ms: number;
  prompt_tokens: number;
  uncached_prompt_tokens: number;
  completion_tokens: number;
  cached_tokens: number;
  cache_creation_tokens: number;
  reasoning_tokens: number;
  total_tokens: number;
  cache_hit_ratio: number;
  estimated_cost_rmb?: number;
}

export interface LlmCategoryMetric {
  category: string;
  calls: number;
  ok_calls: number;
  prompt_tokens: number;
  completion_tokens: number;
  cached_tokens: number;
  cache_creation_tokens: number;
  reasoning_tokens: number;
  total_tokens: number;
  cache_hit_ratio: number;
}

export interface LlmDayMetric {
  day: string;
  calls: number;
  ok_calls: number;
  prompt_tokens: number;
  completion_tokens: number;
  cached_tokens: number;
  cache_creation_tokens: number;
  reasoning_tokens: number;
  total_tokens: number;
  cache_hit_ratio: number;
  estimated_cost_rmb?: number;
}

export interface LlmUsageLogEntry {
  id: number;
  tier: string;
  model: string;
  call_type: string;
  scene?: string;
  scene_label?: string;
  scene_category?: string;
  scene_detail?: string;
  latency_ms: number;
  prompt_tokens: number;
  completion_tokens: number;
  cached_tokens: number;
  cache_creation_tokens?: number;
  reasoning_tokens?: number;
  total_tokens?: number;
  usage_estimated?: number;
  raw_usage_json?: string;
  estimated_cost_rmb?: number;
  cache_saved_rmb?: number;
  off_peak_saved_rmb?: number;
  pricing_matched?: boolean;
  pricing_badge?: string;
  ok: number;
  error_msg: string;
  created_at: string;
}

export interface LlmMetricsFilterOptions {
  models: string[];
  scenes: { scene: string; label: string; category: string }[];
  categories: string[];
  tiers: string[];
}

export interface LlmMetricsSummary {
  total_calls: number;
  total_filtered?: number;
  ok_calls?: number;
  failed_calls?: number;
  estimated_calls?: number;
  success_rate: number;
  avg_latency_ms: number;
  total_prompt_tokens: number;
  total_uncached_prompt_tokens?: number;
  total_completion_tokens: number;
  total_cached_tokens: number;
  total_cache_creation_tokens?: number;
  total_reasoning_tokens?: number;
  total_tokens?: number;
  cache_hit_ratio: number;
  estimated_cost_rmb?: number;
  cache_saved_rmb?: number;
  off_peak_saved_rmb?: number;
  unmatched_models?: string[];
  by_tier: LlmTierMetric[];
  by_model?: LlmModelMetric[];
  by_scene?: LlmSceneMetric[];
  by_category?: LlmCategoryMetric[];
  by_day?: LlmDayMetric[];
  filter_options?: LlmMetricsFilterOptions;
  items?: LlmUsageLogEntry[];
  recent: LlmUsageLogEntry[];
  limit?: number;
  offset?: number;
  log_file_path?: string;
}

export interface LlmMetricsQueryParams {
  limit?: number;
  offset?: number;
  days?: number;
  start_date?: string;
  end_date?: string;
  model?: string;
  scene?: string;
  category?: string;
  tier?: string;
  status?: string;
  q?: string;
}

export interface SelfBookRecall {
  id: number;
  chapter_id: number;
  chapter_num: number;
  chapter_title: string;
  chunk_index: number;
  content: string;
  char_count: number;
  matched_terms: string[];
  score: number;
}

export interface AuthorExemplar {
  id: number;
  project_id: number;
  scene_type: string;
  label: string;
  excerpt: string;
  avg_sentence_len: number;
  dialogue_ratio: number;
  action_density: number;
  created_at: string;
}

export interface CharacterVoice {
  id: number;
  project_id: number;
  name: string;
  speech_pattern: string;
  catchphrases: string;
  taboos: string;
  address_map: Record<string, string>;
  sample_lines: string[];
  updated_at: string;
}

export interface LedgerTransaction {
  id: number;
  project_id: number;
  chapter_num: number;
  item_name: string;
  category: string;
  delta_value: number;
  balance_after: number;
  unit: string;
  text_value: string;
  reason: string;
  created_at: string;
  overdraft_warning?: string;
}

export interface ForeshadowLifecycleItem {
  id: number;
  name: string;
  status: string;
  description: string;
  planted_chapter: number;
  last_updated_chapter: number;
  elapsed_chapters: number;
  urgency: 'healthy' | 'reminder' | 'overdue' | 'closed';
  updated_at: string;
}

export interface ForeshadowDashboard {
  latest_chapter: number;
  total_count: number;
  open_count: number;
  overdue_count: number;
  items: ForeshadowLifecycleItem[];
}

export interface PacingWavePoint {
  chapter_num: number;
  title: string;
  word_count: number;
  tension_score: number;
  dialogue_ratio: number;
  avg_sentence_len: number;
  de_ai_score: number;
  patterns: string[];
  story_day: string;
  story_location: string;
}

export interface PacingWaveReport {
  project_title: string;
  points: PacingWavePoint[];
  benchmark?: {
    title: string;
    metrics: Record<string, unknown>;
    beat_scores: { chapter_num: number; pacing_score: number }[];
  } | null;
}

export interface BeatVariant {
  label: string;
  content: string;
  de_ai_score: number;
  style_metrics?: StyleMetricsSnapshot;
  char_count: number;
}

export interface DeconstructChapter {
  chapter_num: number;
  title: string;
  content: string;
  char_count: number;
  source_mode: string;
  created_at?: string;
}

export interface TocChapterItem {
  chapter_num: number;
  title: string;
  volume?: string;
  is_related?: boolean;
  cached?: boolean;
  char_count?: number;
  word_count?: number;
  publish_time?: string;
}

export interface BookTocPacing {
  story_chapters: number;
  word_count_coverage: number;
  free_total_words: number;
  avg_chapter_words: number;
  golden3_words: number[];
  golden3_avg_words: number;
  update_span_days: number;
  avg_daily_chapters: number;
  avg_daily_words: number;
  cadence_label: string;
  free_tier_hint: string;
}

export interface BookTocResponse {
  book_key: string;
  title: string;
  author: string;
  category: string;
  stats_text: string;
  platform: string;
  book_id: string;
  book_url: string;
  source_mode: string;
  total_free_chapters: number;
  total_toc_chapters: number;
  related_chapters_count: number;
  cached_chapters_count: number;
  toc_pacing?: BookTocPacing;
  toc: TocChapterItem[];
}

export interface SingleChapterResponse {
  book_key: string;
  source_mode: string;
  chapter: DeconstructChapter;
}

export interface BookChaptersResponse {
  book_key: string;
  title: string;
  author: string;
  category: string;
  stats_text: string;
  platform: string;
  book_id: string;
  book_url: string;
  source_mode: string;
  all_free?: boolean;
  chapters_count: number;
  total_chars: number;
  chapters: DeconstructChapter[];
}

export interface SystemLogEntry {
  id: number;
  created_at: string;
  level: string;
  category: string;
  source: string;
  message: string;
  detail: string;
  context: Record<string, unknown>;
  elapsed_ms?: number;
}

export interface SystemLogsResponse {
  total: number;
  all_total: number;
  latest_id?: number;
  level_counts: Record<string, number>;
  category_counts: Record<string, number>;
  log_file_path: string;
  log_file_size: number;
  items: SystemLogEntry[];
}

export interface UnreadLogAlerts {
  unread_count: number;
  error_count: number;
  parse_count: number;
  latest_alert_id: number;
  latest_id: number;
}

export interface AiGenerationHistoryItem {
  id: number;
  record_uid: string;
  project_id: number;
  project_title: string;
  chapter_id: number;
  chapter_num: number;
  kind: string;
  title: string;
  content: string;
  meta_json: string;
  meta?: Record<string, unknown>;
  created_at: string;
}



export interface AuditRepairPatch {
  id: number;
  issue_type: string;
  category?: string;
  original_excerpt: string;
  revised_excerpt: string;
  reason: string;
  match_tier: string;
  applied: boolean;
}

export interface AuditRepairResponse {
  patched_content: string;
  applied_patches: AuditRepairPatch[];
  patches_proposed: number;
  patches_applied: number;
  skipped_count: number;
  preservation_ratio: number;
  applied_to_chapter: boolean;
  source_issues_count: number;
}

export interface ProjectSearchHit {
  source_type: string;
  source_key: string;
  id: number;
  chapter_id: number | null;
  chapter_num: number | null;
  title: string;
  match_count: number;
  snippet: string;
  updated_at: string;
}

export interface ProjectSearchResponse {
  query: string;
  total: number;
  items: ProjectSearchHit[];
}

export interface ChapterElementEntry {
  name: string;
  category: 'characters' | 'locations' | 'items' | 'events';
  source: string;
  outline_count: number;
  content_count: number;
  total_count: number;
  snippet: string;
}

export interface ChapterElementCandidate {
  term: string;
  count: number;
  snippet: string;
}

export interface ChapterElementConflict {
  kind: 'stale_name' | 'repeated_number';
  severity: 'warn' | 'info';
  term: string;
  count: number;
  message: string;
  snippet: string;
}

export interface ChapterContinuityStrip {
  stage_title: string;
  stage_range: string;
  monetize_item: string;
  hook_summary: string;
}

export interface ChapterElementsResponse {
  project_id: number;
  chapter_id: number;
  chapter_num: number;
  groups: {
    characters: ChapterElementEntry[];
    locations: ChapterElementEntry[];
    items: ChapterElementEntry[];
    events: ChapterElementEntry[];
  };
  candidates: ChapterElementCandidate[];
  conflicts: ChapterElementConflict[];
  continuity: ChapterContinuityStrip | null;
}

export interface SnapshotRestoreResponse {
  ok: boolean;
  target_type: 'chapter_content' | 'chapter_outline' | 'asset';
  field?: string;
  project_id: number;
  chapter_id?: number;
  content: string;
  word_count?: number;
  backup_item?: AiGenerationHistoryItem;
}


export type CharacterRelationKind = 'hostile' | 'ally' | 'interest' | 'secret';

export interface CharacterGraphNode {
  id: string;
  entity_id: number | null;
  name: string;
  category: string;
  status: string;
  is_core: boolean;
  is_protagonist: boolean;
  stance: string;
  power_level: string;
  stage_label: string;
  description: string;
  appeared_chapters: number[];
  mention_count: number;
  degree: number;
}

export interface CharacterGraphEdge {
  id: string;
  source: string;
  target: string;
  source_name: string;
  target_name: string;
  label: string;
  relation_type: string;
  semantic_kind: CharacterRelationKind;
  description: string;
  directed: boolean;
  is_dashed: boolean;
  is_manual: boolean;
  origin: string;
  relation_id: number | null;
  edge_key: string;
  effective_chapter: number;
}

export interface CharacterGraphStats {
  total_nodes: number;
  core_nodes: number;
  total_edges: number;
  hostile_count: number;
  ally_count: number;
  interest_count: number;
  secret_count: number;
  manual_count: number;
  parsed_count: number;
}

export interface CharacterGraphResponse {
  nodes: CharacterGraphNode[];
  edges: CharacterGraphEdge[];
  stats: CharacterGraphStats;
}


export interface GuardImpactAsset {
  field: string;
  label: string;
  is_locked: boolean;
  matched_terms: string[];
  char_count: number;
}

export interface GuardImpactChapter {
  id: number;
  chapter_num: number;
  title: string;
  has_outline: boolean;
  has_content: boolean;
  is_locked: boolean;
  matched_terms: string[];
  snippet: string;
}

export interface GuardImpactEntity {
  id: number;
  name: string;
  category: string;
  is_locked: boolean;
  matched_terms: string[];
}

export interface GuardImpactPreviewResult {
  target_type: string;
  target_key: string;
  terms_scanned: string[];
  affected_assets: GuardImpactAsset[];
  affected_chapters: GuardImpactChapter[];
  affected_entities: GuardImpactEntity[];
  summary: {
    assets_count: number;
    chapters_count: number;
    entities_count: number;
    locked_count: number;
    total_count: number;
  };
}

export interface GuardPostCheckIssue {
  code: string;
  severity: 'block' | 'warn';
  message: string;
  detail?: string;
}

export interface GuardPostCheckResult {
  ok: boolean;
  level: 'pass' | 'warn' | 'block';
  issues: GuardPostCheckIssue[];
}

export interface GuardBatchSnapshot {
  id: number;
  record_uid: string;
  project_id: number;
  title: string;
  created_at: string;
  meta: {
    trigger?: string;
    chapter_count?: number;
    char_count?: number;
    asset_fields?: string[];
  };
}

export interface GuardDirtyFieldInfo {
  source: string;
  reason: string;
  updated_at: string;
}

export interface GuardStatus {
  project_id: number;
  locked_fields: string[];
  dirty_fields: Record<string, GuardDirtyFieldInfo>;
  locked_chapters: Array<{
    id: number;
    chapter_num: number;
    title: string;
    is_locked: number;
    outline_locked: number;
    content_locked: number;
  }>;
  dirty_chapters: Array<{
    id: number;
    chapter_num: number;
    title: string;
    dirty_flag: number;
    dirty_reason: string;
    dirty_source: string;
    dirty_updated_at: string;
  }>;
  locked_entities: Array<{ id: number; name: string; category: string; is_locked: number }>;
  dirty_entities: Array<{
    id: number;
    name: string;
    category: string;
    dirty_flag: number;
    dirty_reason: string;
    dirty_source: string;
    dirty_updated_at: string;
  }>;
  summary: {
    locked_total: number;
    dirty_total: number;
  };
  recent_snapshots: GuardBatchSnapshot[];
}
