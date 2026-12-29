import type {
  AppSettings,
  BatchChapterOutlineResult,
  ClearUnlockedOutlinesResult,
  BenchmarkScoreResult,
  BookDeconstructReportRecord,
  BookDeconstructionReport,
  Chapter,
  ChapterScene,
  ChapterVersion,
  ChatTurn,
  CloseLoopReport,
  CloudSyncSummary,
  CompetitorWatchItem,
  ComplianceReport,
  DailyMarketBriefing,
  DeAiReport,
  DirectorBeat,
  DirectorReport,
  DroughtFusionResult,
  DroughtSquareResponse,
  DroughtSquareStatus,
  DroughtTopic,
  DroughtTopicHistoryPoint,
  DroughtTopicPitchResult,
  EntityRelation,
  FusionHistoryRecord,
  FusionProposal,
  GachaHistoryRecord,
  GachaProposal,
  Golden3Report,
  LedgerItem,
  LlmMetricsQueryParams,
  LlmMetricsSummary,
  LlmPricingRule,
  LorebookEntity,
  MarketIntelAutoScanConfig,
  MarketIntelOverview,
  NovelProject,
  PacingRadar,
  PlatformCategoriesPayload,
  PresetBoard,
  RagBook,
  RagChunk,
  RagJobStatus,
  RankBookDeconstructReport,
  RankBookDetail,
  RankList,
  SmartImportResult,
  StorageConfig,
  StoryAnalytics,
  SystemLogsResponse,
  TrendBatchJob,
  UnreadLogAlerts,
  TrendWindReportRecord,
  TropeFormula,
} from './types';

export class ApiError extends Error {
  status: number;
  detail: unknown;

  constructor(status: number, message: string, detail: unknown) {
    super(message);
    this.name = 'ApiError';
    this.status = status;
    this.detail = detail;
  }
}

async function request<T>(url: string, options?: RequestInit): Promise<T> {
  const res = await fetch(url, {
    headers: { 'Content-Type': 'application/json', ...(options?.headers || {}) },
    ...options,
  });
  if (!res.ok) {
    const err = await res.json().catch(() => ({ detail: res.statusText }));
    const rawDetail = err?.detail ?? res.statusText;
    const msg =
      typeof rawDetail === 'string'
        ? rawDetail
        : typeof rawDetail === 'object' && rawDetail !== null && 'message' in rawDetail
          ? String((rawDetail as { message?: unknown }).message || res.statusText)
          : res.statusText;
    throw new ApiError(res.status, msg, rawDetail);
  }
  return res.json();
}

export async function streamSSE(
  url: string,
  body: unknown,
  onToken: (token: string) => void,
  onDone?: (fullText: string) => void,
  signal?: AbortSignal
): Promise<string> {
  const res = await fetch(url, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify(body),
    signal,
  });
  if (!res.ok) {
    const err = await res.json().catch(() => ({ detail: res.statusText }));
    throw new Error(err.detail || res.statusText);
  }

  const reader = res.body?.getReader();
  if (!reader) throw new Error('浏览器不支持流式响应');

  const decoder = new TextDecoder('utf-8');
  let buffer = '';
  let full = '';

  let completed = false;
  try {
    while (true) {
      const { done, value } = await reader.read();
      if (done) break;
      buffer += decoder.decode(value, { stream: true });
      const lines = buffer.split('\n\n');
      buffer = lines.pop() || '';

      for (const block of lines) {
        const dataLine = block.split('\n').find((l) => l.startsWith('data: '));
        if (!dataLine) continue;
        const payload = JSON.parse(dataLine.slice(6));
        if (payload.type === 'token') {
          full += payload.content;
          onToken(payload.content);
        } else if (payload.type === 'done') {
          full = payload.content ?? full;
          onDone?.(full);
        } else if (payload.type === 'error') {
          throw new Error(payload.detail || '生成失败');
        }
      }
    }
    if (buffer.trim()) {
      const dataLine = buffer.split(String.fromCharCode(10)).find((l) => l.startsWith("data: "));
      if (dataLine) {
        const payload = JSON.parse(dataLine.slice(6));
        if (payload.type === "token") {
          full += payload.content;
          onToken(payload.content);
        } else if (payload.type === "done") {
          full = payload.content ?? full;
          onDone?.(full);
        } else if (payload.type === "error") {
          throw new Error(payload.detail || "生成失败");
        }
      }
    }
    completed = true;
    return full;
  } finally {
    if (!completed) {
      await reader.cancel().catch(() => {});
    }
    try {
      reader.releaseLock();
    } catch {
      // reader may already be released
    }
  }
}

export const api = {
  // Settings
  getSettings: () => request<AppSettings>('/api/settings'),
  updateSettings: (data: AppSettings) =>
    request<AppSettings>('/api/settings', { method: 'PUT', body: JSON.stringify(data) }),
  testSettings: (tier: 'architect' | 'writer' | 'fast' | 'embedding' | 'all' = 'writer') =>
    request<{
      ok: boolean;
      reply?: string;
      model?: string;
      results?: Record<string, { ok: boolean; model: string; reply: string }>;
    }>('/api/settings/test', { method: 'POST', body: JSON.stringify({ tier }) }),
  getLlmMetrics: (limitOrParams: number | LlmMetricsQueryParams = 100) => {
    const params: LlmMetricsQueryParams =
      typeof limitOrParams === 'number' ? { limit: limitOrParams } : limitOrParams;
    const qs = new URLSearchParams();
    if (params.limit) qs.set('limit', String(params.limit));
    if (params.offset) qs.set('offset', String(params.offset));
    if (params.days && params.days > 0) qs.set('days', String(params.days));
    if (params.start_date) qs.set('start_date', params.start_date);
    if (params.end_date) qs.set('end_date', params.end_date);
    if (params.model && params.model !== 'all') qs.set('model', params.model);
    if (params.scene && params.scene !== 'all') qs.set('scene', params.scene);
    if (params.category && params.category !== 'all') qs.set('category', params.category);
    if (params.tier && params.tier !== 'all') qs.set('tier', params.tier);
    if (params.status && params.status !== 'all') qs.set('status', params.status);
    if (params.q?.trim()) qs.set('q', params.q.trim());
    qs.set('_ts', String(Date.now()));
    return request<LlmMetricsSummary>(`/api/settings/llm-metrics?${qs.toString()}`, { cache: 'no-store' });
  },
  getLlmMetricsExportUrl: (format: 'csv' | 'json' = 'csv', params?: LlmMetricsQueryParams) => {
    const qs = new URLSearchParams({ format });
    if (params?.days && params.days > 0) qs.set('days', String(params.days));
    if (params?.start_date) qs.set('start_date', params.start_date);
    if (params?.end_date) qs.set('end_date', params.end_date);
    if (params?.model && params.model !== 'all') qs.set('model', params.model);
    if (params?.scene && params.scene !== 'all') qs.set('scene', params.scene);
    if (params?.category && params.category !== 'all') qs.set('category', params.category);
    if (params?.tier && params.tier !== 'all') qs.set('tier', params.tier);
    if (params?.status && params.status !== 'all') qs.set('status', params.status);
    if (params?.q?.trim()) qs.set('q', params.q.trim());
    return `/api/settings/llm-metrics/export?${qs.toString()}`;
  },
  clearLlmMetrics: (keepDays?: number) => {
    const qs = keepDays && keepDays > 0 ? `?keep_days=${keepDays}` : '';
    return request<{ ok: boolean; deleted: number }>(`/api/settings/llm-metrics${qs}`, { method: 'DELETE' });
  },
  getLlmPricingRules: () => request<{ rules: LlmPricingRule[] }>('/api/settings/llm-pricing'),
  saveLlmPricingRules: (rules: LlmPricingRule[]) =>
    request<{ ok: boolean; rules: LlmPricingRule[] }>('/api/settings/llm-pricing', {
      method: 'PUT',
      body: JSON.stringify({ rules }),
    }),
  resetLlmPricingRules: () =>
    request<{ ok: boolean; rules: LlmPricingRule[] }>('/api/settings/llm-pricing', {
      method: 'DELETE',
    }),
  listSystemLogs: (params?: {
    level?: string;
    category?: string;
    q?: string;
    sort_by?: 'recent' | 'slowest';
    limit?: number;
    offset?: number;
  }) => {
    const qs = new URLSearchParams();
    if (params?.level && params.level !== 'all') qs.set('level', params.level);
    if (params?.category && params.category !== 'all') qs.set('category', params.category);
    if (params?.q?.trim()) qs.set('q', params.q.trim());
    if (params?.sort_by) qs.set('sort_by', params.sort_by);
    if (params?.limit) qs.set('limit', String(params.limit));
    if (params?.offset) qs.set('offset', String(params.offset));
    return request<SystemLogsResponse>(`/api/settings/logs?${qs.toString()}`);
  },
  getUnreadLogAlerts: (sinceId = 0) =>
    request<UnreadLogAlerts>(`/api/settings/logs/unread?since_id=${sinceId}`),
  clearSystemLogs: (keepDays?: number) => {
    const qs = keepDays && keepDays > 0 ? `?keep_days=${keepDays}` : '';
    return request<{ ok: boolean; deleted: number }>(`/api/settings/logs${qs}`, { method: 'DELETE' });
  },
  reportClientLog: (payload: {
    level?: string;
    category?: string;
    source?: string;
    message: string;
    detail?: string;
    context?: Record<string, unknown>;
  }) =>
    request<{ ok: boolean; id: number | null }>('/api/settings/logs/client', {
      method: 'POST',
      body: JSON.stringify(payload),
    }),
  getSystemLogsExportUrl: (
    format: 'md' | 'json' | 'log' = 'md',
    params?: { level?: string; category?: string; q?: string; limit?: number }
  ) => {
    const qs = new URLSearchParams();
    qs.set('format', format);
    if (params?.level && params.level !== 'all') qs.set('level', params.level);
    if (params?.category && params.category !== 'all') qs.set('category', params.category);
    if (params?.q?.trim()) qs.set('q', params.q.trim());
    if (params?.limit) qs.set('limit', String(params.limit));
    return `/api/settings/logs/export?${qs.toString()}`;
  },

  // Projects
  listProjects: () => request<NovelProject[]>('/api/projects'),
  createProject: (data: {
    title: string;
    genre: string;
    logline: string;
    outline_style?: string;
    platform_style?: string;
    target_words?: number;
  }) =>
    request<NovelProject>('/api/projects', {
      method: 'POST',
      body: JSON.stringify({ outline_style: '极简升级型', ...data }),
    }),
  gachaProposals: (data: { tags: string[]; idea: string; genre?: string; count?: number }) =>
    request<{ history_id?: number; proposals: GachaProposal[] }>('/api/projects/gacha-proposals', {
      method: 'POST',
      body: JSON.stringify(data),
    }),
  listGachaHistory: () => request<GachaHistoryRecord[]>('/api/projects/gacha-history'),
  deleteGachaHistory: (historyId: number) =>
    request<{ ok: boolean }>(`/api/projects/gacha-history/${historyId}`, { method: 'DELETE' }),
  refineGachaProposals: (data: {
    proposals: GachaProposal[];
    selected_indices: number[];
    instruction: string;
    genre?: string;
    tags?: string[];
    idea?: string;
  }) =>
    request<{ history_id: number; proposals: GachaProposal[] }>('/api/projects/gacha-refine', {
      method: 'POST',
      body: JSON.stringify(data),
    }),
  refineProjectAsset: (projectId: number, data: { field: string; current_content: string; instruction: string; enable_web_search?: boolean }) =>
    request<{ ok: boolean; field: string; content: string; updated_at: string }>(
      `/api/projects/${projectId}/refine-asset`,
      {
        method: 'POST',
        body: JSON.stringify(data),
      }
    ),
  getProject: (id: number) => request<NovelProject>(`/api/projects/${id}`),
  updateProject: (id: number, data: Partial<NovelProject> & { skip_post_check?: boolean }) =>
    request<NovelProject>(`/api/projects/${id}`, { method: 'PUT', body: JSON.stringify(data) }),
  deleteProject: (id: number) => request<{ ok: boolean }>(`/api/projects/${id}`, { method: 'DELETE' }),
  exportProject: (id: number) => request<{ ok: boolean; path: string }>(`/api/projects/${id}/export`, { method: 'POST' }),

  // Chapters
  createChapter: (
    projectId: number,
    data: {
      chapter_num: number;
      title: string;
      outline: string;
      content: string;
      story_day?: string;
      story_location?: string;
    }
  ) =>
    request<Chapter>(`/api/projects/${projectId}/chapters`, { method: 'POST', body: JSON.stringify(data) }),
  updateChapter: (projectId: number, chapterId: number, data: Partial<Chapter> & { skip_post_check?: boolean }) =>
    request<Chapter>(`/api/projects/${projectId}/chapters/${chapterId}`, {
      method: 'PUT',
      body: JSON.stringify(data),
    }),
  summarizeChapter: (projectId: number, chapterId: number) =>
    request<Chapter>(`/api/projects/${projectId}/chapters/${chapterId}/summarize`, { method: 'POST' }),
  deleteChapter: (projectId: number, chapterId: number) =>
    request<{ ok: boolean }>(`/api/projects/${projectId}/chapters/${chapterId}`, { method: 'DELETE' }),
  batchChapterOutlines: (
    projectId: number,
    data: { start_chapter: number; count?: number; extra_instruction?: string; auto_create_chapters?: boolean; overwrite_existing?: boolean }
  ) =>
    request<BatchChapterOutlineResult>(`/api/projects/${projectId}/chapters/batch-outlines`, {
      method: 'POST',
      body: JSON.stringify(data),
    }),
  clearUnlockedOutlines: (projectId: number, data?: { chapter_numbers?: number[]; chapter_ids?: number[]; delete_empty_chapters?: boolean }) =>
    request<ClearUnlockedOutlinesResult>(`/api/projects/${projectId}/chapters/clear-unlocked-outlines`, {
      method: 'POST',
      body: JSON.stringify(data || {}),
    }),

  // RAG
  listTags: () => request<{ tags: string[] }>('/api/rag/tags'),
  listDimensions: () => request<{ dimensions: { key: string; label: string }[] }>('/api/rag/dimensions'),
  listBooks: () => request<RagBook[]>('/api/rag/books'),
  listBookChunks: (bookId: number, limit = 50, offset = 0) =>
    request<RagChunk[]>(`/api/rag/books/${bookId}/chunks?limit=${limit}&offset=${offset}`),
  getChunkContext: (chunkId: number, window = 1) =>
    request<{ chunks: RagChunk[] }>(`/api/rag/chunks/${chunkId}/context?window=${window}`),
  importNovelAsync: async (formData: FormData) => {
    const res = await fetch('/api/rag/import', { method: 'POST', body: formData });
    if (!res.ok) {
      const err = await res.json().catch(() => ({ detail: res.statusText }));
      throw new Error(err.detail || res.statusText);
    }
    return res.json() as Promise<{ job_id?: string; async?: boolean } & Partial<RagBook>>;
  },
  getImportJob: (jobId: string) => request<RagJobStatus>(`/api/rag/jobs/${jobId}`),
  cancelRagJob: (jobId: string) => request<{ ok: boolean }>(`/api/rag/jobs/${jobId}/cancel`, { method: 'POST' }),
  deepAnalyzeBook: (bookId: number, maxChunks = 40) =>
    request<{ analyzed: number; message?: string }>(`/api/rag/books/${bookId}/deep-analyze`, {
      method: 'POST',
      body: JSON.stringify({ max_chunks: maxChunks }),
    }),
  deepAnalyzeBookAll: (bookId: number) =>
    request<{ job_id: string; async: boolean }>(`/api/rag/books/${bookId}/deep-analyze-all`, {
      method: 'POST',
    }),
  macroAnalyzeBook: (bookId: number) =>
    request<{ book_id: number; report: BookDeconstructionReport }>(`/api/rag/books/${bookId}/macro-analyze`, {
      method: 'POST',
    }),
  promoteRagBookToBenchmark: (bookId: number, projectId?: number) =>
    request<{
      ok: boolean;
      book_id: number;
      report_id: number;
      exemplars_count: number;
      title: string;
      reused_existing?: boolean;
      existing_chapters?: number;
      next_start_chapter?: number;
    }>(
      `/api/rag/books/${bookId}/promote-benchmark`,
      {
        method: 'POST',
        body: JSON.stringify(projectId ? { project_id: projectId } : {}),
      }
    ),
  importRagChunksFile: async (file: File) => {
    const fd = new FormData();
    fd.append('file', file);
    const res = await fetch('/api/rag/import-chunks', { method: 'POST', body: fd });
    if (!res.ok) {
      const err = await res.json().catch(() => ({ detail: res.statusText }));
      throw new Error(err.detail || res.statusText);
    }
    return res.json() as Promise<{ ok: boolean; imported: { book_id: number; title: string; chunks: number }[] }>;
  },
  uploadRagBookObjectStorage: (bookId: number) =>
    request<{ ok: boolean; url: string; chunks: number }>(`/api/rag/books/${bookId}/upload-object-storage`, {
      method: 'POST',
    }),
  syncPushRagLibrary: () =>
    request<{ ok: boolean; url: string; books_count: number }>('/api/rag/sync-push', { method: 'POST' }),
  syncPullRagLibrary: () =>
    request<{ ok: boolean; books_count: number }>('/api/rag/sync-pull', { method: 'POST' }),
  deleteBook: (bookId: number) => request<{ ok: boolean }>(`/api/rag/books/${bookId}`, { method: 'DELETE' }),
  searchRag: (data: {
    query: string;
    book_ids?: number[];
    tags?: string[];
    style_filter?: 'all' | 'fast_pacing' | 'high_dialogue' | 'high_action';
    dimension?: string;
    expand_query?: boolean;
    use_ai_expand?: boolean;
    mmr_dedup?: boolean;
    top_k?: number;
  }) => request<{ results: RagChunk[] }>('/api/rag/search', { method: 'POST', body: JSON.stringify(data) }),

  // De-AI check
  checkDeAi: (text: string) =>
    request<DeAiReport>('/api/writer/de-ai-check', { method: 'POST', body: JSON.stringify({ text }) }),

  // Lorebook Entities & Pacing Radar
  listEntities: (projectId: number, category = '') =>
    request<LorebookEntity[]>(`/api/projects/${projectId}/entities${category ? `?category=${encodeURIComponent(category)}` : ''}`),
  createEntity: (projectId: number, data: Partial<LorebookEntity>) =>
    request<LorebookEntity>(`/api/projects/${projectId}/entities`, { method: 'POST', body: JSON.stringify(data) }),
  updateEntity: (projectId: number, entityId: number, data: Partial<LorebookEntity>) =>
    request<LorebookEntity>(`/api/projects/${projectId}/entities/${entityId}`, {
      method: 'PUT',
      body: JSON.stringify(data),
    }),
  deleteEntity: (projectId: number, entityId: number) =>
    request<{ ok: boolean }>(`/api/projects/${projectId}/entities/${entityId}`, { method: 'DELETE' }),
  refineEntity: (projectId: number, entityId: number, instruction: string, enableWebSearch?: boolean) =>
    request<LorebookEntity>(`/api/projects/${projectId}/entities/${entityId}/refine`, {
      method: 'POST',
      body: JSON.stringify(enableWebSearch ? { instruction, enable_web_search: true } : { instruction }),
    }),
  extractEntitiesFromAssets: (projectId: number) =>
    request<{ inserted: number; relations_inserted?: number }>(`/api/projects/${projectId}/entities/extract-from-assets`, { method: 'POST' }),
  getPacingRadar: (projectId: number) => request<PacingRadar>(`/api/projects/${projectId}/pacing-radar`),

  // Close-loop & Versions
  closeLoopChapter: (projectId: number, chapterId: number) =>
    request<CloseLoopReport>(`/api/projects/${projectId}/chapters/${chapterId}/close-loop`, { method: 'POST' }),
  repairChapterAudit: (
    projectId: number,
    chapterId: number,
    payload?: { consistency_issues?: CloseLoopReport['consistency_issues']; apply?: boolean; max_patches?: number }
  ) =>
    request<import('./types').AuditRepairResponse>(
      `/api/projects/${projectId}/chapters/${chapterId}/repair-audit`,
      { method: 'POST', body: JSON.stringify(payload ?? {}) }
    ),
  listChapterVersions: (projectId: number, chapterId: number) =>
    request<ChapterVersion[]>(`/api/projects/${projectId}/chapters/${chapterId}/versions`),

  // Trope Formulas
  listFormulas: () => request<TropeFormula[]>('/api/rag/formulas'),
  extractFormula: (chunkIds: number[], title = '') =>
    request<TropeFormula>('/api/rag/extract-formula', {
      method: 'POST',
      body: JSON.stringify({ chunk_ids: chunkIds, title }),
    }),
  deleteFormula: (formulaId: number) =>
    request<{ ok: boolean }>(`/api/rag/formulas/${formulaId}`, { method: 'DELETE' }),

  // Inline AI Actions
  inlineAction: (data: {
    project_id?: number | null;
    chapter_id?: number | null;
    action: 'expand_detail' | 'add_reaction' | 'shorten_pace' | 'rewrite_variants' | 'check_conflict';
    selected_text: string;
    draft_context?: string;
    instruction?: string;
  }) =>
    request<{ variants: string[]; action: string }>('/api/writer/inline-action', {
      method: 'POST',
      body: JSON.stringify(data),
    }),
};

export const graphApi = {
  getGraph: (projectId: number, chapterNum = 9999) =>
    request<{ nodes: LorebookEntity[]; edges: EntityRelation[] }>(
      `/api/projects/${projectId}/graph?chapter_num=${chapterNum}`
    ),
  createRelation: (
    projectId: number,
    data: { source_id: number; target_id: number; relation_type: string; description: string; effective_chapter: number }
  ) =>
    request<EntityRelation>(`/api/projects/${projectId}/relations`, {
      method: 'POST',
      body: JSON.stringify(data),
    }),
  deleteRelation: (projectId: number, relationId: number) =>
    request<{ ok: boolean }>(`/api/projects/${projectId}/relations/${relationId}`, { method: 'DELETE' }),
};

export const sceneApi = {
  listScenes: (projectId: number, chapterId: number) =>
    request<ChapterScene[]>(`/api/projects/${projectId}/chapters/${chapterId}/scenes`),
  createScene: (projectId: number, chapterId: number, data: Partial<ChapterScene>) =>
    request<ChapterScene>(`/api/projects/${projectId}/chapters/${chapterId}/scenes`, {
      method: 'POST',
      body: JSON.stringify(data),
    }),
  updateScene: (projectId: number, chapterId: number, sceneId: number, data: Partial<ChapterScene>) =>
    request<ChapterScene>(`/api/projects/${projectId}/chapters/${chapterId}/scenes/${sceneId}`, {
      method: 'PUT',
      body: JSON.stringify(data),
    }),
  deleteScene: (projectId: number, chapterId: number, sceneId: number) =>
    request<{ ok: boolean }>(`/api/projects/${projectId}/chapters/${chapterId}/scenes/${sceneId}`, {
      method: 'DELETE',
    }),
  splitAi: (projectId: number, chapterId: number) =>
    request<ChapterScene[]>(`/api/projects/${projectId}/chapters/${chapterId}/scenes/split-ai`, {
      method: 'POST',
    }),
  golden3Diagnostic: (projectId: number) =>
    request<Golden3Report>(`/api/projects/${projectId}/golden-3-diagnostic`, { method: 'POST' }),
  directorRefine: (data: { project_id?: number | null; chapter_id?: number | null; text: string; auto_patch?: boolean }) =>
    request<DirectorReport>('/api/writer/director-refine', {
      method: 'POST',
      body: JSON.stringify(data),
    }),
  planDirectorBeats: (data: {
    project_id?: number | null;
    chapter_id?: number | null;
    platform_style: string;
    reference_focus: string;
    instruction: string;
    draft_text: string;
    chapter_outline: string;
    reference_chunk_ids: number[];
    formula_ids: number[];
    target_words: number;
    include_world_bible: boolean;
    include_characters: boolean;
    include_prev_memory: boolean;
    include_style_fingerprint: boolean;
    style_scene: string;
    include_lorebook: boolean;
  }) =>
    request<{ chapter_hook_goal: string; beats: DirectorBeat[]; triggered_entities: string[] }>(
      '/api/writer/plan-beats',
      {
        method: 'POST',
        body: JSON.stringify(data),
      }
    ),
};

export const proApi = {
  listLedger: (projectId: number) => request<LedgerItem[]>(`/api/projects/${projectId}/ledger`),
  createLedgerItem: (projectId: number, data: Partial<LedgerItem>) =>
    request<LedgerItem>(`/api/projects/${projectId}/ledger`, { method: 'POST', body: JSON.stringify(data) }),
  updateLedgerItem: (projectId: number, itemId: number, data: Partial<LedgerItem>) =>
    request<LedgerItem>(`/api/projects/${projectId}/ledger/${itemId}`, { method: 'PUT', body: JSON.stringify(data) }),
  deleteLedgerItem: (projectId: number, itemId: number) =>
    request<{ ok: boolean }>(`/api/projects/${projectId}/ledger/${itemId}`, { method: 'DELETE' }),
  assembleScenes: (projectId: number, chapterId: number) =>
    request<Chapter>(`/api/projects/${projectId}/chapters/${chapterId}/scenes/assemble`, { method: 'POST' }),
  getAnalytics: (projectId: number) => request<StoryAnalytics>(`/api/projects/${projectId}/analytics`),
  generatePackaging: (projectId: number) =>
    request<{ packaging: string }>(`/api/projects/${projectId}/generate-packaging`, { method: 'POST' }),
  checkCompliance: (text: string, enabled: boolean, projectId?: number | null) =>
    request<ComplianceReport>('/api/writer/compliance-check', {
      method: 'POST',
      body: JSON.stringify({ text, enabled, ...(projectId ? { project_id: projectId } : {}) }),
    }),
};

export const trendsApi = {
  listPresets: () => request<{ boards: PresetBoard[] }>('/api/trends/presets'),
  getCategories: () => request<PlatformCategoriesPayload>('/api/trends/categories'),
  syncCategories: (platform = 'all') =>
    request<PlatformCategoriesPayload>('/api/trends/categories/sync', {
      method: 'POST',
      body: JSON.stringify({ platform }),
    }),
  listBookReports: (params?: { platform?: string; status?: string; q?: string }) => {
    const qs = new URLSearchParams();
    if (params?.platform) qs.set('platform', params.platform);
    if (params?.status) qs.set('status', params.status);
    if (params?.q) qs.set('q', params.q);
    const suffix = qs.toString() ? `?${qs.toString()}` : '';
    return request<BookDeconstructReportRecord[]>(`/api/trends/reports${suffix}`);
  },
  getBookReport: (reportId: number) =>
    request<BookDeconstructReportRecord>(`/api/trends/reports/${reportId}`),
  deleteBookReport: (reportId: number) =>
    request<{ ok: boolean }>(`/api/trends/reports/${reportId}`, { method: 'DELETE' }),
  batchDeleteBookReports: (ids: number[]) =>
    request<{ ok: boolean; deleted: number }>('/api/trends/reports/batch-delete', {
      method: 'POST',
      body: JSON.stringify({ ids }),
    }),
  listWindReports: (params?: { platform?: string; q?: string }) => {
    const qs = new URLSearchParams();
    if (params?.platform) qs.set('platform', params.platform);
    if (params?.q) qs.set('q', params.q);
    const suffix = qs.toString() ? `?${qs.toString()}` : '';
    return request<TrendWindReportRecord[]>(`/api/trends/wind-reports${suffix}`);
  },
  renameWindReport: (reportId: number, title: string) =>
    request<TrendWindReportRecord>(`/api/trends/wind-reports/${reportId}`, {
      method: 'PUT',
      body: JSON.stringify({ title }),
    }),
  deleteWindReport: (reportId: number) =>
    request<{ ok: boolean }>(`/api/trends/wind-reports/${reportId}`, { method: 'DELETE' }),
  batchDeleteWindReports: (ids: number[]) =>
    request<{ ok: boolean; deleted: number }>('/api/trends/wind-reports/batch-delete', {
      method: 'POST',
      body: JSON.stringify({ ids }),
    }),
  continueBookReport: (reportId: number, add_chapters = 5, try_online_fetch = true) =>
    request<{ report_id: number; status: string; start_chapter: number; end_chapter: number }>(
      `/api/trends/reports/${reportId}/continue`,
      {
        method: 'POST',
        body: JSON.stringify({ add_chapters, try_online_fetch }),
      }
    ),
  saveFormulaFromReport: (reportId: number, data: { title: string; category?: string; steps_md: string }) =>
    request<TropeFormula>(`/api/trends/reports/${reportId}/save-formula`, {
      method: 'POST',
      body: JSON.stringify(data),
    }),
  listRanks: () => request<RankList[]>('/api/trends/lists'),
  getItemDetail: (itemId: number) => request<RankBookDetail>(`/api/trends/items/${itemId}/detail`),
  getItemReviews: (itemId: number, forceRefresh = false, offset = 0, sort: 'hot' | 'latest' = 'hot') =>
    request<import('./types').BookReviewsResponse>(
      `/api/trends/items/${itemId}/reviews?force_refresh=${forceRefresh}&offset=${offset}&sort=${sort}`
    ),
  getReportReviews: (reportId: number, forceRefresh = false, offset = 0, sort: 'hot' | 'latest' = 'hot') =>
    request<import('./types').BookReviewsResponse>(
      `/api/trends/reports/${reportId}/reviews?force_refresh=${forceRefresh}&offset=${offset}&sort=${sort}`
    ),
  getItemChapterComments: (itemId: number, chapterNum: number, forceRefresh = false) =>
    request<import('./types').ChapterCommentsResponse>(
      `/api/trends/items/${itemId}/chapters/${chapterNum}/comments?force_refresh=${forceRefresh}`
    ),
  getReportChapterComments: (reportId: number, chapterNum: number, forceRefresh = false) =>
    request<import('./types').ChapterCommentsResponse>(
      `/api/trends/reports/${reportId}/chapters/${chapterNum}/comments?force_refresh=${forceRefresh}`
    ),
  getItemParagraphComments: (
    itemId: number,
    chapterNum: number,
    paraIndex: number,
    segmentId = 0,
    page = 1,
    sort: 'hot' | 'latest' = 'hot',
    forceRefresh = false,
    pageSize = 20
  ) =>
    request<import('./types').ChapterParagraphCommentsItem>(
      `/api/trends/items/${itemId}/chapters/${chapterNum}/comments/${paraIndex}?segment_id=${segmentId}&page=${page}&page_size=${pageSize}&sort=${sort}&force_refresh=${forceRefresh}`
    ),
  getReportParagraphComments: (
    reportId: number,
    chapterNum: number,
    paraIndex: number,
    segmentId = 0,
    page = 1,
    sort: 'hot' | 'latest' = 'hot',
    forceRefresh = false,
    pageSize = 20
  ) =>
    request<import('./types').ChapterParagraphCommentsItem>(
      `/api/trends/reports/${reportId}/chapters/${chapterNum}/comments/${paraIndex}?segment_id=${segmentId}&page=${page}&page_size=${pageSize}&sort=${sort}&force_refresh=${forceRefresh}`
    ),
  getItemToc: (itemId: number, forceRefresh = false) =>
    request<import('./types').BookTocResponse>(
      `/api/trends/items/${itemId}/toc?force_refresh=${forceRefresh}`
    ),
  getReportToc: (reportId: number, forceRefresh = false) =>
    request<import('./types').BookTocResponse>(
      `/api/trends/reports/${reportId}/toc?force_refresh=${forceRefresh}`
    ),
  getItemSingleChapter: (itemId: number, chapterNum: number, forceFetch = false) =>
    request<import('./types').SingleChapterResponse>(
      `/api/trends/items/${itemId}/chapters/${chapterNum}?force_fetch=${forceFetch}`
    ),
  getReportSingleChapter: (reportId: number, chapterNum: number, forceFetch = false) =>
    request<import('./types').SingleChapterResponse>(
      `/api/trends/reports/${reportId}/chapters/${chapterNum}?force_fetch=${forceFetch}`
    ),
  getItemChapters: (
    itemId: number,
    chapterCount = 10,
    fetchIfMissing = true,
    forceFetch = false,
    allFree = false
  ) =>
    request<import('./types').BookChaptersResponse>(
      `/api/trends/items/${itemId}/chapters?chapter_count=${chapterCount}&fetch_if_missing=${fetchIfMissing}&force_fetch=${forceFetch}&all_free=${allFree}`
    ),
  getReportChapters: (
    reportId: number,
    chapterCount = 10,
    fetchIfMissing = true,
    forceFetch = false,
    allFree = false
  ) =>
    request<import('./types').BookChaptersResponse>(
      `/api/trends/reports/${reportId}/chapters?chapter_count=${chapterCount}&fetch_if_missing=${fetchIfMissing}&force_fetch=${forceFetch}&all_free=${allFree}`
    ),
  getItemChaptersDownloadUrl: (
    itemId: number,
    format: 'txt' | 'md' = 'txt',
    chapterCount = 20,
    allFree = false,
    includeReviews = false,
    skipPrefetch = false
  ) =>
    `/api/trends/items/${itemId}/chapters/download?format=${format}&chapter_count=${chapterCount}&all_free=${allFree}&include_reviews=${includeReviews}&skip_prefetch=${skipPrefetch}`,
  getReportChaptersDownloadUrl: (
    reportId: number,
    format: 'txt' | 'md' = 'txt',
    chapterCount = 20,
    allFree = false,
    includeReviews = false,
    skipPrefetch = false
  ) =>
    `/api/trends/reports/${reportId}/chapters/download?format=${format}&chapter_count=${chapterCount}&all_free=${allFree}&include_reviews=${includeReviews}&skip_prefetch=${skipPrefetch}`,
  startItemCommentsPrefetch: (
    itemId: number,
    data: {
      format?: 'txt' | 'md';
      chapter_count: number;
      all_free: boolean;
      comment_scope: 'cached_only' | 'first_10' | 'first_20' | 'all';
      top_hot_paras?: number;
    }
  ) =>
    request<{ task_id: string; status: string; title: string }>(`/api/trends/items/${itemId}/comments/prefetch`, {
      method: 'POST',
      body: JSON.stringify(data),
    }),
  startReportCommentsPrefetch: (
    reportId: number,
    data: {
      format?: 'txt' | 'md';
      chapter_count: number;
      all_free: boolean;
      comment_scope: 'cached_only' | 'first_10' | 'first_20' | 'all';
      top_hot_paras?: number;
    }
  ) =>
    request<{ task_id: string; status: string; title: string }>(`/api/trends/reports/${reportId}/comments/prefetch`, {
      method: 'POST',
      body: JSON.stringify(data),
    }),
  retryReport: (reportId: number, chapter_count?: number, try_online_fetch = true) =>
    request<{ report_id: number; task_id: string; status: string; title: string; chapter_count: number }>(
      `/api/trends/reports/${reportId}/retry`,
      {
        method: 'POST',
        body: JSON.stringify({
          ...(chapter_count ? { chapter_count } : {}),
          try_online_fetch,
        }),
      }
    ),
  fetchRank: (
    source_name: string,
    url: string,
    platform = 'auto',
    top_n = 20,
    force_refresh = false
  ) =>
    request<RankList>('/api/trends/fetch', {
      method: 'POST',
      body: JSON.stringify({ source_name, url, platform, top_n, force_refresh }),
    }),
  ingestRaw: (
    source_name: string,
    url: string,
    raw_content: string,
    platform = 'auto',
    top_n = 20,
    captured_links: { title: string; url: string }[] = []
  ) =>
    request<RankList>('/api/trends/ingest-raw', {
      method: 'POST',
      body: JSON.stringify({ source_name, url, raw_content, platform, top_n, captured_links }),
    }),
  deleteRank: (listId: number) =>
    request<{ ok: boolean }>(`/api/trends/lists/${listId}`, { method: 'DELETE' }),
  analyzeBooks: (item_ids: number[], list_id?: number, async_mode = true) =>
    request<{
      report?: string;
      status?: string;
      book_count: number;
      deconstructed_count?: number;
      wind_report_id?: number;
      title?: string;
    }>('/api/trends/analyze', {
      method: 'POST',
      body: JSON.stringify({ item_ids, list_id, async_mode }),
    }),
  deconstructItem: (itemId: number, chapter_count = 3, try_online_fetch = true, async_mode = true) =>
    request<{
      item_id?: number;
      report_id?: number;
      status?: string;
      title?: string;
      chapter_count?: number;
      report?: RankBookDeconstructReport;
      already_deconstructed?: boolean;
      already_running?: boolean;
      reused_existing?: boolean;
      action?: string;
      start_chapter?: number;
      end_chapter?: number;
      existing_chapters?: number;
      next_start_chapter?: number;
      message?: string;
    }>(`/api/trends/items/${itemId}/deconstruct`, {
      method: 'POST',
      body: JSON.stringify({ chapter_count, try_online_fetch, async_mode }),
    }),
  batchDeconstructList: (
    listId: number,
    data: {
      item_ids?: number[];
      top_n?: number;
      chapter_count: number;
      try_online_fetch?: boolean;
      auto_trend_report?: boolean;
    }
  ) =>
    request<{ job_id: string; total: number; chapter_count: number }>(
      `/api/trends/lists/${listId}/batch-deconstruct`,
      {
        method: 'POST',
        body: JSON.stringify(data),
      }
    ),
  getTrendJob: (jobId: string) => request<TrendBatchJob>(`/api/trends/jobs/${jobId}`),
  cancelTrendJob: (jobId: string) =>
    request<{ ok: boolean }>(`/api/trends/jobs/${jobId}/cancel`, { method: 'POST' }),
  bindItemRagBook: (itemId: number, rag_book_id: number) =>
    request<{ ok: boolean; item_id: number; rag_book_id: number }>(`/api/trends/items/${itemId}/bind-rag`, {
      method: 'POST',
      body: JSON.stringify({ rag_book_id }),
    }),
  uploadItemText: async (itemId: number, file: File): Promise<{ ok: boolean; rag_book_id: number }> => {
    const fd = new FormData();
    fd.append('file', file);
    fd.append('overwrite', 'true');
    const res = await fetch(`/api/trends/items/${itemId}/upload-text`, { method: 'POST', body: fd });
    if (!res.ok) {
      const err = await res.json().catch(() => ({ detail: res.statusText }));
      throw new Error(err.detail || res.statusText);
    }
    return res.json();
  },
  saveFormulaFromItem: (itemId: number, data: { title: string; category?: string; steps_md: string }) =>
    request<TropeFormula>(`/api/trends/items/${itemId}/save-formula`, {
      method: 'POST',
      body: JSON.stringify(data),
    }),
  applyReportToProject: (reportId: number, projectId: number, mode: 'benchmark' | 'style_dna' | 'both' = 'both') =>
    request<{ ok: boolean; project_id: number; report_id: number; report_title: string; detail: string }>(
      `/api/trends/reports/${reportId}/apply-to-project`,
      {
        method: 'POST',
        body: JSON.stringify({ project_id: projectId, mode }),
      }
    ),
  syncReportToRag: (reportId: number) =>
    request<{ ok: boolean; report_id: number; rag_book_id: number; chapters_synced: number }>(
      `/api/trends/reports/${reportId}/sync-to-rag`,
      { method: 'POST' }
    ),
  listDroughtTopics: (sort = 'heat', q = '', limit = 120, gender = 'all') => {
    const qs = new URLSearchParams();
    qs.set('sort', sort);
    if (q.trim()) qs.set('q', q.trim());
    if (gender && gender !== 'all') qs.set('gender', gender);
    qs.set('limit', String(limit));
    return request<DroughtSquareResponse>(`/api/trends/drought/topics?${qs.toString()}`);
  },
  getDroughtTopicHistory: (topicId: string, limit = 200) =>
    request<{ topic: DroughtTopic; history: DroughtTopicHistoryPoint[] }>(
      `/api/trends/drought/topics/${encodeURIComponent(topicId)}/history?limit=${limit}`
    ),
  deleteDroughtTopic: (topicId: string) =>
    request<{ ok: boolean }>(`/api/trends/drought/topics/${encodeURIComponent(topicId)}`, { method: 'DELETE' }),
  fetchDroughtNow: (source_url?: string, sync_cloud = false) =>
    request<{
      ok: boolean;
      fetched_at: string;
      fetched_count: number;
      new_count: number;
      updated_count: number;
      error?: string;
      cloud_sync?: { ok: boolean; detail?: string; skipped?: boolean };
    }>('/api/trends/drought/fetch', {
      method: 'POST',
      body: JSON.stringify({ ...(source_url ? { source_url } : {}), sync_cloud }),
    }),
  updateDroughtConfig: (data: { enabled?: boolean; source_url?: string; interval_sec?: number }) =>
    request<DroughtSquareStatus>('/api/trends/drought/config', {
      method: 'POST',
      body: JSON.stringify(data),
    }),
  syncDroughtCloud: (direction: 'push' | 'pull' = 'push') =>
    request<{ ok: boolean; detail: string; synced_at?: string }>('/api/trends/drought/sync-cloud', {
      method: 'POST',
      body: JSON.stringify({ direction }),
    }),
  analyzeDroughtSquare: (limit = 30) =>
    request<{ ok: boolean; topics_analyzed: number; generated_at: string; report: string }>(
      '/api/trends/drought/analyze',
      {
        method: 'POST',
        body: JSON.stringify({ limit }),
      }
    ),
  generateDroughtTopicPitch: (topicId: string) =>
    request<DroughtTopicPitchResult>(
      `/api/trends/drought/topics/${encodeURIComponent(topicId)}/pitch`,
      { method: 'POST' }
    ),
  getMarketIntelOverview: (platform = 'all', limit = 20) =>
    request<MarketIntelOverview>(
      `/api/trends/intel/overview?platform=${encodeURIComponent(platform)}&limit=${limit}`
    ),
  updateAutoScanConfig: (data: { enabled?: boolean; interval_hours?: number }) =>
    request<MarketIntelAutoScanConfig>('/api/trends/intel/auto-scan/config', {
      method: 'POST',
      body: JSON.stringify(data),
    }),
  runCoreAutoScanNow: (include_qidian = true) =>
    request<{
      ok: boolean;
      busy?: boolean;
      boards_ok?: number;
      boards_total?: number;
      scanned_books?: number;
      watchlist_alerts?: number;
      detail: string;
    }>('/api/trends/intel/auto-scan/run', {
      method: 'POST',
      body: JSON.stringify({ include_qidian }),
    }),
  injectPoisonRulesToProject: (project_id: number, rule_ids?: string[]) =>
    request<{ ok: boolean; project_id: number; project_title: string; rules_injected: number; detail: string }>(
      '/api/trends/intel/poison-rules/inject',
      {
        method: 'POST',
        body: JSON.stringify({ project_id, ...(rule_ids ? { rule_ids } : {}) }),
      }
    ),
  benchmarkScoreDraft: (data: {
    title: string;
    synopsis?: string;
    opening_text?: string;
    platform?: string;
    genre?: string;
    use_llm?: boolean;
  }) =>
    request<BenchmarkScoreResult>('/api/trends/intel/benchmark-score', {
      method: 'POST',
      body: JSON.stringify(data),
    }),
  listCompetitorWatchlist: () =>
    request<{ items: CompetitorWatchItem[] }>('/api/trends/intel/watchlist'),
  addCompetitorWatch: (data: {
    platform: string;
    title: string;
    book_id?: string;
    book_url?: string;
    author?: string;
    category?: string;
    cover_url?: string;
    board_name?: string;
    rank_num?: number;
    stats_text?: string;
    notes?: string;
  }) =>
    request<CompetitorWatchItem>('/api/trends/intel/watchlist', {
      method: 'POST',
      body: JSON.stringify(data),
    }),
  removeCompetitorWatch: (watchId: number) =>
    request<{ ok: boolean }>(`/api/trends/intel/watchlist/${watchId}`, { method: 'DELETE' }),
  refreshCompetitorWatchlist: () =>
    request<{ ok: boolean; updated: number; alerts_count: number; items: CompetitorWatchItem[] }>(
      '/api/trends/intel/watchlist/refresh',
      { method: 'POST' }
    ),
  deconstructCompetitorWatch: (watchId: number, chapter_count = 10, add_chapters = 10) =>
    request<{
      ok?: boolean;
      action?: string;
      message?: string;
      already_running?: boolean;
      start_chapter?: number;
      end_chapter?: number;
    }>(`/api/trends/intel/watchlist/${watchId}/deconstruct`, {
      method: 'POST',
      body: JSON.stringify({ chapter_count, add_chapters, try_online_fetch: true }),
    }),
  runDroughtTargetedFusion: (topic_id: string, extra_focus = '') =>
    request<DroughtFusionResult>('/api/trends/intel/drought-fusion', {
      method: 'POST',
      body: JSON.stringify({ topic_id, extra_focus }),
    }),
  listDailyBriefings: (limit = 14) =>
    request<{ briefings: DailyMarketBriefing[] }>(`/api/trends/intel/briefings?limit=${limit}`),
  generateDailyBriefing: (use_llm = false, force_refresh = true) =>
    request<DailyMarketBriefing>('/api/trends/intel/briefings/generate', {
      method: 'POST',
      body: JSON.stringify({ use_llm, force_refresh }),
    }),
  smartImportProject: async (formData: FormData): Promise<SmartImportResult> => {
    const res = await fetch('/api/projects/smart-import', { method: 'POST', body: formData });
    if (!res.ok) {
      const err = await res.json().catch(() => ({ detail: res.statusText }));
      throw new Error(err.detail || res.statusText);
    }
    return res.json();
  },
  fuseBooks: (book_ids: number[], extra_focus = '', report_ids: number[] = []) =>
    request<{ history_id?: number; proposals: FusionProposal[]; source_books: string[] }>('/api/rag/fuse-books', {
      method: 'POST',
      body: JSON.stringify({ book_ids, report_ids, extra_focus }),
    }),
  listFusionHistory: () => request<FusionHistoryRecord[]>('/api/rag/fusion-history'),
  deleteFusionHistory: (historyId: number) =>
    request<{ ok: boolean }>(`/api/rag/fusion-history/${historyId}`, { method: 'DELETE' }),
  refineFusionProposals: (data: {
    proposals: FusionProposal[];
    selected_indices: number[];
    instruction: string;
    source_books: string[];
    extra_focus?: string;
  }) =>
    request<{ history_id: number; proposals: FusionProposal[]; source_books: string[] }>('/api/rag/fusion-refine', {
      method: 'POST',
      body: JSON.stringify(data),
    }),
  getStorageConfig: () => request<StorageConfig>('/api/settings/storage'),
  updateStorageConfig: (data: StorageConfig) =>
    request<StorageConfig>('/api/settings/storage', { method: 'PUT', body: JSON.stringify(data) }),
  getPgSql: () => request<{ sql: string }>('/api/settings/pg/sql'),
  initPg: (pg_dsn?: string) =>
    request<{ ok: boolean; detail: string }>('/api/settings/pg/init', {
      method: 'POST',
      body: JSON.stringify({ pg_dsn }),
    }),
  pushPg: (pg_dsn?: string) =>
    request<{ ok: boolean; synced_projects: number; synced_chapters: number }>('/api/settings/pg/push', {
      method: 'POST',
      body: JSON.stringify({ pg_dsn }),
    }),
  testObjectStorage: () =>
    request<{ ok: boolean; url: string; key: string; size: number }>('/api/settings/object-storage/test', {
      method: 'POST',
    }),
  syncPushObjectStorage: () =>
    request<CloudSyncSummary>(
      '/api/settings/object-storage/sync-push',
      { method: 'POST' }
    ),
  syncPullObjectStorage: () =>
    request<CloudSyncSummary>(
      '/api/settings/object-storage/sync-pull',
      { method: 'POST' }
    ),
  exportFullDataBackup: async (): Promise<Blob> => {
    const res = await fetch('/api/settings/data/export');
    if (!res.ok) {
      const err = await res.json().catch(() => ({ detail: res.statusText }));
      throw new Error(err.detail || res.statusText);
    }
    return res.blob();
  },
  importFullDataBackup: async (file: File): Promise<CloudSyncSummary> => {
    const fd = new FormData();
    fd.append('file', file);
    const res = await fetch('/api/settings/data/import', { method: 'POST', body: fd });
    if (!res.ok) {
      const err = await res.json().catch(() => ({ detail: res.statusText }));
      throw new Error(err.detail || res.statusText);
    }
    return res.json();
  },
  exportAllSettings: (redactSecrets = false) =>
    request<{ app: string; redacted?: boolean; settings: Record<string, string> }>(
      `/api/settings/export${redactSecrets ? '?redact_secrets=true' : ''}`
    ),
  importAllSettings: (settings: Record<string, string>) =>
    request<{ ok: boolean; settings: Record<string, string> }>('/api/settings/import', {
      method: 'POST',
      body: JSON.stringify({ settings }),
    }),
  architectChat: (messages: ChatTurn[], genre = '', enableWebSearch?: boolean) =>
    request<{ reply: string; web_search?: boolean }>('/api/projects/architect-chat', {
      method: 'POST',
      body: JSON.stringify(enableWebSearch ? { messages, genre, enable_web_search: true } : { messages, genre }),
    }),
  architectCommit: (
    messages: ChatTurn[],
    genre = '',
    options?: { mode?: 'minimal' | 'full'; outline_style?: string; enable_web_search?: boolean }
  ) =>
    request<{ project: NovelProject; mode?: 'minimal' | 'full'; web_search?: boolean; constraints_summary?: string }>(
      '/api/projects/architect-commit',
      {
        method: 'POST',
        body: JSON.stringify({
          messages,
          genre,
          mode: options?.mode || 'minimal',
          ...(options?.outline_style ? { outline_style: options.outline_style } : {}),
          ...(options?.enable_web_search ? { enable_web_search: true } : {}),
        }),
      }
    ),
  uploadProjectObjectStorage: (projectId: number) =>
    request<{ ok: boolean; epub: { url: string }; backup: { url: string } }>(
      `/api/projects/${projectId}/upload-object-storage`,
      { method: 'POST' }
    ),
};

export const tasksApi = {
  list: (status = 'all', limit = 40) =>
    request<import('./types').BackgroundTask[]>(
      `/api/tasks?status=${encodeURIComponent(status)}&limit=${limit}`
    ),
  cancel: (taskId: string) =>
    request<{ ok: boolean }>(`/api/tasks/${encodeURIComponent(taskId)}/cancel`, { method: 'POST' }),
  retry: (taskId: string) =>
    request<{ ok: boolean; task_id?: string }>(`/api/tasks/${encodeURIComponent(taskId)}/retry`, { method: 'POST' }),
  remove: (taskId: string) =>
    request<{ ok: boolean }>(`/api/tasks/${encodeURIComponent(taskId)}`, { method: 'DELETE' }),
  clearFinished: () =>
    request<{ ok: boolean; removed: number }>('/api/tasks/clear-finished', { method: 'POST' }),
};

export const v4Api = {
  // Self-Book RAG & Full-Book Find/Replace
  searchSelfBook: (projectId: number, q: string, maxChapter?: number, topK = 8) =>
    request<{ results: import('./types').SelfBookRecall[] }>(
      `/api/projects/${projectId}/self-search?q=${encodeURIComponent(q)}&top_k=${topK}${
        maxChapter !== undefined ? `&max_chapter=${maxChapter}` : ''
      }`
    ),
  findReplaceProject: (
    projectId: number,
    data: { find_text: string; replace_text: string; include_assets?: boolean; sync_entities?: boolean }
  ) =>
    request<{ ok: boolean; chapters_updated: number; occurrences_replaced: number; entities_updated: number }>(
      `/api/projects/${projectId}/find-replace`,
      { method: 'POST', body: JSON.stringify(data) }
    ),

  // Author Style Clone Exemplars
  listAuthorExemplars: (projectId: number) =>
    request<import('./types').AuthorExemplar[]>(`/api/projects/${projectId}/author-exemplars`),
  createAuthorExemplar: (projectId: number, data: { scene_type: string; label: string; excerpt: string }) =>
    request<import('./types').AuthorExemplar>(`/api/projects/${projectId}/author-exemplars`, {
      method: 'POST',
      body: JSON.stringify(data),
    }),
  deleteAuthorExemplar: (projectId: number, exemplarId: number) =>
    request<{ ok: boolean }>(`/api/projects/${projectId}/author-exemplars/${exemplarId}`, { method: 'DELETE' }),

  // Structured Character Voices
  listCharacterVoices: (projectId: number) =>
    request<import('./types').CharacterVoice[]>(`/api/projects/${projectId}/character-voices`),
  upsertCharacterVoice: (
    projectId: number,
    data: {
      name: string;
      speech_pattern: string;
      catchphrases: string;
      taboos: string;
      address_map: Record<string, string>;
      sample_lines: string[];
    }
  ) =>
    request<import('./types').CharacterVoice>(`/api/projects/${projectId}/character-voices`, {
      method: 'POST',
      body: JSON.stringify(data),
    }),
  deleteCharacterVoice: (projectId: number, voiceId: number) =>
    request<{ ok: boolean }>(`/api/projects/${projectId}/character-voices/${voiceId}`, { method: 'DELETE' }),

  // Deterministic Ledger Transactions
  listLedgerTransactions: (projectId: number, limit = 80) =>
    request<import('./types').LedgerTransaction[]>(`/api/projects/${projectId}/ledger/transactions?limit=${limit}`),
  createLedgerTransaction: (
    projectId: number,
    data: {
      chapter_num?: number;
      item_name: string;
      category: string;
      delta_value?: number | null;
      absolute_value?: number | null;
      unit?: string;
      text_value?: string;
      reason?: string;
    }
  ) =>
    request<import('./types').LedgerTransaction>(`/api/projects/${projectId}/ledger/transactions`, {
      method: 'POST',
      body: JSON.stringify(data),
    }),

  // Foreshadow Lifecycle & Pacing Waveform
  getForeshadowDashboard: (projectId: number) =>
    request<import('./types').ForeshadowDashboard>(`/api/projects/${projectId}/foreshadow-dashboard`),
  getPacingWave: (projectId: number) =>
    request<import('./types').PacingWaveReport>(`/api/projects/${projectId}/pacing-wave`),

  // Writer Copilot Ghost Text, Best-of-N Beat Variants, Dialogue Theater & Platform Format
  ghostComplete: (data: {
    project_id?: number | null;
    chapter_id?: number | null;
    preceding_text: string;
    chapter_outline?: string;
    style_scene?: string;
  }) =>
    request<{ suggestion: string }>('/api/writer/ghost-complete', {
      method: 'POST',
      body: JSON.stringify(data),
    }),
  generateBeatVariants: (data: {
    project_id?: number | null;
    chapter_id?: number | null;
    platform_style: string;
    beat: Record<string, unknown>;
    beat_index: number;
    total_beats: number;
    written_so_far: string;
    past_beats_summary: string[];
    scene_state?: Record<string, unknown> | null;
    variant_count?: number;
  }) =>
    request<{ variants: import('./types').BeatVariant[] }>('/api/writer/beat-variants', {
      method: 'POST',
      body: JSON.stringify(data),
    }),
  dialogueTheater: (data: {
    project_id?: number | null;
    chapter_id?: number | null;
    characters: string[];
    conflict_setup: string;
    hidden_info_gap?: string;
    turns?: number;
    tone?: string;
  }) =>
    request<{ dialogue_text: string; de_ai_score: number; style_metrics?: import('./types').StyleMetricsSnapshot }>(
      '/api/writer/dialogue-theater',
      { method: 'POST', body: JSON.stringify(data) }
    ),
  platformFormat: (text: string, platform: 'qidian' | 'fanqie' | 'feilu') =>
    request<{
      platform: string;
      formatted_text: string;
      char_count: number;
      paragraph_count: number;
      avg_sentence_len: number;
      dialogue_ratio: number;
    }>('/api/writer/platform-format', {
      method: 'POST',
      body: JSON.stringify({ text, platform }),
    }),
};

export const aiHistoryApi = {
  list: (params: { kind?: string; project_id?: number; chapter_id?: number; limit?: number }) => {
    const qs = new URLSearchParams();
    if (params.kind) qs.set('kind', params.kind);
    if (params.project_id !== undefined) qs.set('project_id', String(params.project_id));
    if (params.chapter_id !== undefined) qs.set('chapter_id', String(params.chapter_id));
    if (params.limit !== undefined) qs.set('limit', String(params.limit));
    return request<{ items: import('./types').AiGenerationHistoryItem[] }>(
      `/api/projects/ai-history?${qs.toString()}`
    );
  },
  save: (data: {
    kind: string;
    content: unknown;
    title?: string;
    project_id?: number | null;
    chapter_id?: number | null;
    meta?: Record<string, unknown>;
    record_uid?: string;
  }) =>
    request<{ ok: boolean; item: import('./types').AiGenerationHistoryItem }>('/api/projects/ai-history', {
      method: 'POST',
      body: JSON.stringify(data),
    }),
  remove: (historyId: number) =>
    request<{ ok: boolean }>(`/api/projects/ai-history/${historyId}`, { method: 'DELETE' }),
  saveSnapshot: (
    projectId: number,
    data: {
      kind: string;
      content: string;
      title?: string;
      trigger?: string;
      chapter_id?: number | null;
      model_name?: string;
    }
  ) =>
    request<{ ok: boolean; item: import('./types').AiGenerationHistoryItem }>(
      `/api/projects/${projectId}/snapshots`,
      { method: 'POST', body: JSON.stringify(data) }
    ),
  restore: (historyId: number) =>
    request<import('./types').SnapshotRestoreResponse>(
      `/api/projects/ai-history/${historyId}/restore`,
      { method: 'POST' }
    ),
};

export const chapterToolsApi = {
  searchProject: (projectId: number, q: string, limit = 40) => {
    const qs = new URLSearchParams({ q, limit: String(limit) });
    return request<import('./types').ProjectSearchResponse>(
      `/api/projects/${projectId}/search?${qs.toString()}`
    );
  },
  getChapterElements: (projectId: number, chapterId: number) =>
    request<import('./types').ChapterElementsResponse>(
      `/api/projects/${projectId}/chapters/${chapterId}/elements`
    ),
};




export const characterGraphApi = {
  getGraph: (projectId: number, chapterNum = 9999) =>
    request<import('./types').CharacterGraphResponse>(
      `/api/projects/${projectId}/character-graph?chapter_num=${chapterNum}`
    ),
  upsertEdge: (
    projectId: number,
    data: {
      source_name: string;
      target_name: string;
      relation_type: string;
      description?: string;
      effective_chapter?: number;
      relation_id?: number | null;
    }
  ) =>
    request<Record<string, unknown>>(`/api/projects/${projectId}/character-graph/edges`, {
      method: 'POST',
      body: JSON.stringify(data),
    }),
  deleteRelation: (projectId: number, relationId: number) =>
    request<{ ok: boolean }>(`/api/projects/${projectId}/relations/${relationId}`, {
      method: 'DELETE',
    }),
  hideParsedEdge: (projectId: number, edgeKey: string) =>
    request<{ ok: boolean; hidden_count: number }>(
      `/api/projects/${projectId}/character-graph/edges/hide`,
      {
        method: 'POST',
        body: JSON.stringify({ edge_key: edgeKey }),
      }
    ),
};


export const guardApi = {
  getStatus: (projectId: number) =>
    request<import('./types').GuardStatus>(`/api/projects/${projectId}/guard/status`),
  setLock: (
    projectId: number,
    data: {
      target_type: 'asset' | 'chapter' | 'entity';
      target_id?: number;
      field?: string;
      locked: boolean;
      scope?: 'all' | 'outline' | 'content';
    }
  ) =>
    request<{ ok: boolean; locked_fields?: string[] }>(`/api/projects/${projectId}/guard/lock`, {
      method: 'PUT',
      body: JSON.stringify(data),
    }),
  previewImpact: (
    projectId: number,
    data: {
      target_type: 'asset' | 'chapter_outline' | 'entity';
      target_key: string;
      new_text?: string;
      keywords?: string[];
    }
  ) =>
    request<import('./types').GuardImpactPreviewResult>(
      `/api/projects/${projectId}/guard/impact-preview`,
      {
        method: 'POST',
        body: JSON.stringify(data),
      }
    ),
  postCheck: (
    projectId: number,
    data: {
      target_type: 'asset' | 'chapter_outline' | 'chapter_content';
      target_key?: string;
      old_text?: string;
      new_text?: string;
    }
  ) =>
    request<import('./types').GuardPostCheckResult>(
      `/api/projects/${projectId}/guard/post-check`,
      {
        method: 'POST',
        body: JSON.stringify(data),
      }
    ),
  clearDirty: (
    projectId: number,
    data: {
      target_type?: 'all' | 'asset' | 'chapter' | 'entity';
      target_id?: number;
      field?: string;
    }
  ) =>
    request<{ ok: boolean }>(`/api/projects/${projectId}/guard/dirty/clear`, {
      method: 'POST',
      body: JSON.stringify(data),
    }),
  listBatchSnapshots: (projectId: number, limit = 20) =>
    request<{ items: import('./types').GuardBatchSnapshot[] }>(
      `/api/projects/${projectId}/guard/batch-snapshots?limit=${limit}`
    ),
  createBatchSnapshot: (
    projectId: number,
    data: { label?: string; trigger?: string; chapter_ids?: number[] }
  ) =>
    request<{ ok: boolean; item: import('./types').GuardBatchSnapshot }>(
      `/api/projects/${projectId}/guard/batch-snapshots`,
      {
        method: 'POST',
        body: JSON.stringify(data),
      }
    ),
  restoreBatchSnapshot: (historyId: number) =>
    request<{ ok: boolean; project_id: number; restored_chapters: number }>(
      `/api/projects/guard/batch-snapshots/${historyId}/restore`,
      {
        method: 'POST',
      }
    ),
};
