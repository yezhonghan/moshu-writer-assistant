from typing import Any, Dict, List, Optional, Literal
from pydantic import BaseModel, Field, field_validator


class SettingsUpdate(BaseModel):
    llm_base_url: str = Field(..., description="OpenAI-compatible base URL")
    llm_api_key: str = Field(default="")
    llm_model: str = Field(default="deepseek-chat")
    architect_llm_base_url: str = Field(default="")
    architect_llm_api_key: str = Field(default="")
    architect_llm_model: str = Field(default="")
    fast_llm_base_url: str = Field(default="")
    fast_llm_api_key: str = Field(default="")
    fast_llm_model: str = Field(default="")
    architect_thinking_mode: Literal["auto", "enabled", "disabled", "default"] = Field(default="auto")
    writer_thinking_mode: Literal["auto", "enabled", "disabled", "default"] = Field(default="auto")
    fast_thinking_mode: Literal["auto", "enabled", "disabled", "default"] = Field(default="auto")
    embedding_mode: Literal["local_hybrid", "api"] = Field(default="local_hybrid")
    embedding_base_url: str = Field(default="https://api.openai.com/v1")
    embedding_api_key: str = Field(default="")
    embedding_model: str = Field(default="text-embedding-3-small")
    compliance_enabled: str = Field(default="true")
    reviews_in_ai_enabled: str = Field(default="true")
    web_search_enabled: str = Field(default="false")
    web_search_provider: Literal["auto", "dashscope", "deepseek", "off"] = Field(default="auto")
    web_search_max_results: int = Field(default=5, ge=1, le=20)

    @field_validator("web_search_enabled", mode="before")
    @classmethod
    def _normalize_web_search_enabled(cls, v):
        if isinstance(v, bool):
            return "true" if v else "false"
        low = str(v if v is not None else "false").strip().lower()
        return "true" if low in ("true", "1", "yes", "on") else "false"

    @field_validator("web_search_max_results", mode="before")
    @classmethod
    def _normalize_web_search_max_results(cls, v):
        try:
            n = int(v)
        except Exception:
            return 5
        return max(1, min(20, n))


class ProjectCreate(BaseModel):
    title: str = Field(..., min_length=1)
    genre: str = Field(default="玄幻")
    logline: str = Field(default="")
    outline_style: str = Field(default="极简升级型")


class ProjectUpdate(BaseModel):
    title: Optional[str] = None
    genre: Optional[str] = None
    logline: Optional[str] = None
    outline_style: Optional[str] = None
    world_bible: Optional[str] = None
    character_matrix: Optional[str] = None
    total_outline: Optional[str] = None
    volume_outlines: Optional[str] = None
    style_fingerprint: Optional[str] = None
    benchmark_report_id: Optional[int] = None
    skip_post_check: Optional[bool] = None


class AssetGenerateRequest(BaseModel):
    asset_type: Literal["world_bible", "character_matrix", "total_outline", "volume_outlines"]
    extra_instruction: str = Field(default="")
    char_mode: Optional[Literal["lock_existing", "expand_new", "full_replace"]] = Field(default=None)
    append_mode: bool = Field(default=False)
    enable_web_search: Optional[bool] = Field(default=None)


class WorldAuditRequest(BaseModel):
    extra_focus: str = Field(default="")
    enable_web_search: Optional[bool] = Field(default=None)


class StyleExtractRequest(BaseModel):
    samples: str = Field(..., min_length=50)
    scene_type: str = Field(default="all")


class ChapterCreate(BaseModel):
    chapter_num: int = Field(..., ge=1)
    title: str = Field(default="")
    outline: str = Field(default="")
    content: str = Field(default="")
    summary: str = Field(default="")
    story_day: str = Field(default="")
    story_location: str = Field(default="")


class ChapterUpdate(BaseModel):
    chapter_num: Optional[int] = None
    title: Optional[str] = None
    outline: Optional[str] = None
    content: Optional[str] = None
    summary: Optional[str] = None
    story_day: Optional[str] = None
    story_location: Optional[str] = None
    skip_post_check: Optional[bool] = None


class ChapterOutlineGenerateRequest(BaseModel):
    chapter_num: int = Field(..., ge=1)
    title_hint: str = Field(default="")
    extra_instruction: str = Field(default="")


class BatchChapterOutlineRequest(BaseModel):
    start_chapter: int = Field(default=1, ge=1)
    count: int = Field(default=5, ge=2, le=10)
    extra_instruction: str = Field(default="")
    auto_create_chapters: bool = Field(default=True)
    overwrite_existing: bool = Field(default=False)


class RagSearchRequest(BaseModel):
    query: str = Field(..., min_length=1)
    book_ids: Optional[List[int]] = None
    tags: Optional[List[str]] = None
    style_filter: Optional[Literal["all", "fast_pacing", "high_dialogue", "high_action"]] = Field(
        default="all"
    )
    dimension: Optional[str] = Field(default=None)
    expand_query: bool = Field(default=True)
    use_ai_expand: bool = Field(default=False)
    mmr_dedup: bool = Field(default=True)
    top_k: int = Field(default=8, ge=1, le=30)


class RagDeepAnalyzeRequest(BaseModel):
    max_chunks: int = Field(default=40, ge=1, le=300)


class WriterGenerateRequest(BaseModel):
    project_id: Optional[int] = None
    chapter_id: Optional[int] = None
    mode: Literal["expand_outline", "continue", "imitate_style", "beat_sheet", "partial_rewrite", "director_craft"] = Field(
        default="expand_outline"
    )
    platform_style: Literal["qidian_classic", "fanqie_fast", "feilu_cool", "urban_brainhole", "fanfic_immersion"] = Field(
        default="qidian_classic"
    )
    reference_focus: Literal["rhythm_action", "plot_thrill", "dialogue_tension"] = Field(
        default="rhythm_action"
    )
    instruction: str = Field(default="")
    draft_text: str = Field(default="")
    selected_text: str = Field(default="")
    chapter_outline: str = Field(default="")
    reference_chunk_ids: List[int] = Field(default_factory=list)
    formula_ids: List[int] = Field(default_factory=list)
    target_words: int = Field(default=2000, ge=300, le=5000)
    include_world_bible: bool = Field(default=True)
    include_characters: bool = Field(default=True)
    include_prev_memory: bool = Field(default=True)
    include_style_fingerprint: bool = Field(default=True)
    style_scene: str = Field(default="auto")
    include_lorebook: bool = Field(default=True)
    custom_beats: Optional[List[Dict[str, Any]]] = None
    auto_de_ai_gate: bool = Field(default=True)
    balance_paragraphs: Optional[bool] = True


class WriterBeatPlanRequest(BaseModel):
    project_id: Optional[int] = None
    chapter_id: Optional[int] = None
    platform_style: Literal["qidian_classic", "fanqie_fast", "feilu_cool", "urban_brainhole", "fanfic_immersion"] = Field(
        default="qidian_classic"
    )
    reference_focus: Literal["rhythm_action", "plot_thrill", "dialogue_tension"] = Field(
        default="rhythm_action"
    )
    instruction: str = Field(default="")
    draft_text: str = Field(default="")
    chapter_outline: str = Field(default="")
    reference_chunk_ids: List[int] = Field(default_factory=list)
    formula_ids: List[int] = Field(default_factory=list)
    target_words: int = Field(default=2000, ge=300, le=5000)
    include_world_bible: bool = Field(default=True)
    include_characters: bool = Field(default=True)
    include_prev_memory: bool = Field(default=True)
    include_style_fingerprint: bool = Field(default=True)
    style_scene: str = Field(default="auto")
    include_lorebook: bool = Field(default=True)


class WriterExpandBeatRequest(BaseModel):
    project_id: Optional[int] = None
    chapter_id: Optional[int] = None
    platform_style: Literal["qidian_classic", "fanqie_fast", "feilu_cool", "urban_brainhole", "fanfic_immersion"] = Field(
        default="qidian_classic"
    )
    reference_focus: Literal["rhythm_action", "plot_thrill", "dialogue_tension"] = Field(
        default="rhythm_action"
    )
    instruction: str = Field(default="")
    chapter_outline: str = Field(default="")
    reference_chunk_ids: List[int] = Field(default_factory=list)
    formula_ids: List[int] = Field(default_factory=list)
    include_world_bible: bool = Field(default=True)
    include_characters: bool = Field(default=True)
    include_prev_memory: bool = Field(default=True)
    include_style_fingerprint: bool = Field(default=True)
    style_scene: str = Field(default="auto")
    include_lorebook: bool = Field(default=True)
    beat: Dict[str, Any] = Field(...)
    beat_index: int = Field(default=1, ge=1)
    total_beats: int = Field(default=1, ge=1)
    past_beats_summary: List[str] = Field(default_factory=list)
    written_so_far: str = Field(default="")
    scene_state: Optional[Dict[str, Any]] = None
    auto_de_ai_gate: bool = Field(default=True)


class WriterVariantsRequest(BaseModel):
    project_id: Optional[int] = None
    chapter_id: Optional[int] = None
    action: Literal["expand_detail", "add_reaction", "shorten_pace", "rewrite_variants", "check_conflict"] = Field(
        default="rewrite_variants"
    )
    selected_text: str = Field(..., min_length=1)
    draft_context: str = Field(default="")
    instruction: str = Field(default="")


class EntityCreate(BaseModel):
    name: str = Field(..., min_length=1)
    aliases: str = Field(default="")
    category: Literal["角色", "势力", "功法", "宝物", "地点", "伏笔"] = Field(default="角色")
    status: str = Field(default="活跃")
    trigger_keywords: str = Field(default="")
    description: str = Field(default="")
    last_updated_chapter: int = Field(default=0)
    effective_chapter: int = Field(default=0)


class EntityUpdate(BaseModel):
    name: Optional[str] = None
    aliases: Optional[str] = None
    category: Optional[Literal["角色", "势力", "功法", "宝物", "地点", "伏笔"]] = None
    status: Optional[str] = None
    trigger_keywords: Optional[str] = None
    description: Optional[str] = None
    last_updated_chapter: Optional[int] = None
    effective_chapter: Optional[int] = None


class RelationCreate(BaseModel):
    source_id: int
    target_id: int
    relation_type: str = Field(..., min_length=1)
    description: str = Field(default="")
    effective_chapter: int = Field(default=0)


class SceneCreate(BaseModel):
    scene_order: int = Field(default=1, ge=1)
    title: str = Field(default="")
    pov: str = Field(default="主角")
    location: str = Field(default="")
    conflict: str = Field(default="")
    target_words: int = Field(default=700, ge=100, le=5000)
    content: str = Field(default="")


class SceneUpdate(BaseModel):
    scene_order: Optional[int] = None
    title: Optional[str] = None
    pov: Optional[str] = None
    location: Optional[str] = None
    conflict: Optional[str] = None
    target_words: Optional[int] = None
    content: Optional[str] = None


class DirectorRefineRequest(BaseModel):
    project_id: Optional[int] = None
    chapter_id: Optional[int] = None
    text: str = Field(..., min_length=50)
    auto_patch: bool = Field(default=True)


class SlashBeatRequest(BaseModel):
    project_id: Optional[int] = None
    chapter_id: Optional[int] = None
    beat_instruction: str = Field(..., min_length=2)
    preceding_text: str = Field(default="")
    following_text: str = Field(default="")


class FormulaExtractRequest(BaseModel):
    chunk_ids: List[int] = Field(..., min_length=1)
    title: str = Field(default="")


class DeAiCheckRequest(BaseModel):
    text: str = Field(..., min_length=1)
    world_bible: Optional[str] = None
    ch_num: int = 1
    title: Optional[str] = None
    recent_titles: Optional[List[str]] = None
    canon_names: Optional[List[str]] = None


class DeAiRewriteRequest(BaseModel):
    text: str = Field(..., min_length=1)
    issues_summary: str = Field(default="")


class LedgerItemCreate(BaseModel):
    item_name: str = Field(..., min_length=1)
    category: Literal["境界", "货币资产", "底牌次数", "坐标", "其他"] = Field(default="货币资产")
    numeric_value: float = Field(default=0)
    unit: str = Field(default="")
    text_value: str = Field(default="")
    notes: str = Field(default="")


class LedgerItemUpdate(BaseModel):
    item_name: Optional[str] = None
    category: Optional[Literal["境界", "货币资产", "底牌次数", "坐标", "其他"]] = None
    numeric_value: Optional[float] = None
    unit: Optional[str] = None
    text_value: Optional[str] = None
    notes: Optional[str] = None


class ComplianceCheckRequest(BaseModel):
    text: str = Field(..., min_length=1)
    enabled: bool = Field(default=True)
    project_id: Optional[int] = Field(default=None)


class GhostCompleteRequest(BaseModel):
    project_id: Optional[int] = None
    chapter_id: Optional[int] = None
    preceding_text: str = Field(..., min_length=10)
    chapter_outline: str = Field(default="")
    style_scene: str = Field(default="auto")


class BeatVariantsRequest(BaseModel):
    project_id: Optional[int] = None
    chapter_id: Optional[int] = None
    platform_style: str = Field(default="qidian_classic")
    beat: Dict[str, Any] = Field(...)
    beat_index: int = Field(default=1, ge=1)
    total_beats: int = Field(default=1, ge=1)
    written_so_far: str = Field(default="")
    past_beats_summary: List[str] = Field(default_factory=list)
    scene_state: Optional[Dict[str, Any]] = None
    variant_count: int = Field(default=2, ge=2, le=3)


class DialogueTheaterRequest(BaseModel):
    project_id: Optional[int] = None
    chapter_id: Optional[int] = None
    characters: List[str] = Field(..., min_length=2, max_length=4)
    conflict_setup: str = Field(..., min_length=4)
    hidden_info_gap: str = Field(default="")
    turns: int = Field(default=6, ge=4, le=12)
    tone: str = Field(default="试探拉扯与潜台词交锋")


class PlatformFormatRequest(BaseModel):
    text: str = Field(..., min_length=1)
    platform: Literal["qidian", "fanqie", "feilu"] = Field(default="qidian")


class ProjectFindReplaceRequest(BaseModel):
    find_text: str = Field(..., min_length=1)
    replace_text: str = Field(default="")
    include_assets: bool = Field(default=True)
    sync_entities: bool = Field(default=True)


class AuthorExemplarCreate(BaseModel):
    scene_type: str = Field(default="global")
    label: str = Field(default="")
    excerpt: str = Field(..., min_length=20)


class CharacterVoiceUpsert(BaseModel):
    name: str = Field(..., min_length=1)
    speech_pattern: str = Field(default="")
    catchphrases: str = Field(default="")
    taboos: str = Field(default="")
    address_map: Dict[str, str] = Field(default_factory=dict)
    sample_lines: List[str] = Field(default_factory=list)


class LedgerTransactionCreate(BaseModel):
    chapter_num: int = Field(default=0, ge=0)
    item_name: str = Field(..., min_length=1)
    category: Literal["境界", "货币资产", "底牌次数", "坐标", "其他"] = Field(default="货币资产")
    delta_value: Optional[float] = None
    absolute_value: Optional[float] = None
    unit: str = Field(default="")
    text_value: str = Field(default="")
    reason: str = Field(default="")



class GuardLockRequest(BaseModel):
    target_type: Literal["asset", "chapter", "entity"]
    target_id: int = Field(default=0)
    field: str = Field(default="")
    locked: bool = Field(...)
    scope: Literal["all", "outline", "content"] = Field(default="all")


class GuardImpactPreviewRequest(BaseModel):
    target_type: Literal["asset", "entity", "chapter_outline"]
    target_key: str = Field(default="")
    new_text: str = Field(default="")
    keywords: List[str] = Field(default_factory=list)


class GuardPostCheckRequest(BaseModel):
    target_type: Literal["asset", "chapter_outline", "chapter_content", "entity"]
    target_key: str = Field(default="")
    old_text: str = Field(default="")
    new_text: str = Field(default="")


class GuardDirtyClearRequest(BaseModel):
    target_type: Literal["all", "asset", "chapter", "entity"] = Field(default="all")
    target_id: int = Field(default=0)
    field: str = Field(default="")


class GuardBatchSnapshotRequest(BaseModel):
    label: str = Field(default="")
    trigger: str = Field(default="手存")
    chapter_ids: Optional[List[int]] = None

class ClearUnlockedOutlinesRequest(BaseModel):
    chapter_numbers: Optional[List[int]] = None
    chapter_ids: Optional[List[int]] = None
    delete_empty_chapters: bool = False
