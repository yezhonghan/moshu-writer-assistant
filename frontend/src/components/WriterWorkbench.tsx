import { useEffect, useMemo, useRef, useState } from 'react';
import {
  AlertTriangle,
  AlignLeft,
  Bookmark,
  Bot,
  Check,
  CheckCircle2,
  ChevronLeft,
  ChevronRight,
  Expand,
  EyeOff,
  Film,
  History,
  Layers,
  Loader2,
  Maximize2,
  MessageSquareText,
  Minimize2,
  MoreHorizontal,
  Plus,
  Save,
  Search,
  ShieldAlert,
  ShieldCheck,
  Slash,
  SlidersHorizontal,
  Sparkles,
  Square,
  Trash2,
  Type,
  Wand2,
  X,
  Zap,
} from 'lucide-react';
import { aiHistoryApi, api, chapterToolsApi, invalidateProjectCache, proApi, sceneApi, streamSSE, v4Api } from '../api';
import { formatLiveSpeedBadge, LiveSpeedTracker, type LiveSpeedSnapshot } from '../utils/streamSpeed';
import { DialogueTheaterModal } from './DialogueTheaterModal';
import { DirectorBeatPlannerPanel } from './DirectorBeatPlannerPanel';
import { ChapterElementsPanel } from './ChapterElementsPanel';
import { DirectorReportModal } from './DirectorReportModal';
import { NovelIdeEditor } from './NovelIdeEditor';
import { ResizableThreeColumns } from './ResizableColumns';
import { AiHistoryBar } from './ui/AiHistoryBar';
import { HistoryDiffModal } from './ui/HistoryDiffModal';
import { ModalShell } from './ui/ModalShell';
import { buildOutlineVolumeGroups, findStageForChapter, flattenStages } from '../utils/outlineStages';
import { computeCharDiff, formatWebnovelProse } from '../utils/diff';
import { toast as globalToast } from '../utils/toast';
import type {
  AiGenerationHistoryItem,
  BeatVariant,
  Chapter,
  ChapterElementsResponse,
  ChapterScene,
  ChapterVersion,
  AuditRepairResponse,
  CloseLoopReport,
  ComplianceReport,
  DeAiReport,
  DirectorBeat,
  DirectorReport,
  LorebookEntity,
  NovelProject,
  PlatformStyle,
  ProjectSearchHit,
  RagBook,
  RagChunk,
  SceneStateLedger,
  SelfBookRecall,
  StyleMetricsSnapshot,
  TropeFormula,
} from '../types';

interface Props {
  activeProjectId: number | null;
  activeChapterId: number | null;
  onSelectProject: (id: number | null) => void;
  onSelectChapter: (id: number | null) => void;
  onJumpToOutlines?: (projectId: number, opts?: { chapterNum?: number; stageStart?: number; stageEnd?: number }) => void;
}

type GenMode = 'director_craft' | 'expand_outline' | 'continue' | 'imitate_style' | 'beat_sheet' | 'partial_rewrite';
type RefFocus = 'rhythm_action' | 'plot_thrill' | 'dialogue_tension';

export function WriterWorkbench({
  activeProjectId,
  activeChapterId,
  onSelectProject,
  onSelectChapter,
  onJumpToOutlines,
}: Props) {
  const [projects, setProjects] = useState<NovelProject[]>([]);
  const [project, setProject] = useState<NovelProject | null>(null);
  const [chapters, setChapters] = useState<Chapter[]>([]);
  const [chapterTitle, setChapterTitle] = useState('');
  const [chapterOutline, setChapterOutline] = useState('');
  const [loadingProject, setLoadingProject] = useState(false);
  const hydratedChapterIdRef = useRef<number | null>(null);
  const [draftText, setDraftText] = useState('');
  const [storyDay, setStoryDay] = useState('');
  const [storyLocation, setStoryLocation] = useState('');
  const [projectEntities, setProjectEntities] = useState<LorebookEntity[]>([]);
  const [showDialogueTheater, setShowDialogueTheater] = useState(false);

  // V4.0 Self-Book Full-Text RAG & Best-of-N Beat Variants
  const [leftSearchMode, setLeftSearchMode] = useState<'rag' | 'self'>('rag');
  const [selfQuery, setSelfQuery] = useState('');
  const [selfResults, setSelfResults] = useState<SelfBookRecall[]>([]);
  const [selfSearching, setSelfSearching] = useState(false);
  const [beatVariantsLoadingIdx, setBeatVariantsLoadingIdx] = useState<number | null>(null);
  const [beatVariantsModal, setBeatVariantsModal] = useState<{
    beatIdx: number;
    variants: BeatVariant[];
  } | null>(null);

  const editorRef = useRef<HTMLTextAreaElement | null>(null);
  const abortRef = useRef<AbortController | null>(null);

  // Inline AI Selection Palette
  const [selectionRange, setSelectionRange] = useState<{ start: number; end: number; text: string } | null>(null);
  const [inlineLoading, setInlineLoading] = useState(false);
  const [variantModal, setVariantModal] = useState<{
    original: string;
    variants: string[];
    action: string;
    start: number;
    end: number;
  } | null>(null);

  // RAG Search & Formulas
  const [books, setBooks] = useState<RagBook[]>([]);
  const [tags, setTags] = useState<string[]>([]);
  const [formulas, setFormulas] = useState<TropeFormula[]>([]);
  const [selectedFormulaIds, setSelectedFormulaIds] = useState<number[]>([]);
  const [ragQuery, setRagQuery] = useState('');
  const [filterBookId, setFilterBookId] = useState<string>('');
  const [filterTags, setFilterTags] = useState<string[]>([]);
  const [searchDimension, setSearchDimension] = useState<string>('all');
  const [styleFilter, setStyleFilter] = useState<'all' | 'fast_pacing' | 'high_dialogue' | 'high_action'>('all');
  const [outlineHeight, setOutlineHeight] = useState<number>(() => {
    const saved = Number(localStorage.getItem('moshu:outlineHeight'));
    return Number.isFinite(saved) && saved >= 80 && saved <= 480 ? saved : 160;
  });
  const [searchResults, setSearchResults] = useState<RagChunk[]>([]);
  const [searching, setSearching] = useState(false);
  const [contextChunks, setContextChunks] = useState<RagChunk[] | null>(null);

  // Reference Basket & Generation
  const [basket, setBasket] = useState<RagChunk[]>([]);
  const [mode, setMode] = useState<GenMode>('expand_outline');
  const [platformStyle, setPlatformStyle] = useState<PlatformStyle>('qidian_classic');
  const [moreToolsOpen, setMoreToolsOpen] = useState(false);
  const [referenceFocus, setReferenceFocus] = useState<RefFocus>('rhythm_action');
  const [targetWords, setTargetWords] = useState<number>(2000);
  const [lastGenerationStats, setLastGenerationStats] = useState<{
    actual_chars: number;
    target_words: number;
    elapsed_sec?: number;
    chars_per_sec?: number;
    est_tok_per_sec?: number;
  } | null>(null);
  const [liveSpeed, setLiveSpeed] = useState<LiveSpeedSnapshot | null>(null);
  const [includeWorldBible, setIncludeWorldBible] = useState(true);
  const [includeCharacters, setIncludeCharacters] = useState(true);
  const [includeStyleFingerprint, setIncludeStyleFingerprint] = useState(true);
  const [styleScene, setStyleScene] = useState('auto');
  const [includePrevMemory, setIncludePrevMemory] = useState(true);
  const [includeLorebook, setIncludeLorebook] = useState(true);
  const [triggeredEntities, setTriggeredEntities] = useState<string[]>([]);
  const [instruction, setInstruction] = useState('');
  const [appendMode, setAppendMode] = useState(true);
  const [generating, setGenerating] = useState(false);

  // Audits & Versions
  const [deAiReport, setDeAiReport] = useState<DeAiReport | null>(null);
  const [closeLoopReport, setCloseLoopReport] = useState<CloseLoopReport | null>(null);
  const [auditRepairPreview, setAuditRepairPreview] = useState<AuditRepairResponse | null>(null);
  const [auditRepairHistory, setAuditRepairHistory] = useState<AiGenerationHistoryItem[]>([]);
  const [activeAuditRepairHistId, setActiveAuditRepairHistId] = useState<number | null>(null);
  const [repairingAudit, setRepairingAudit] = useState(false);
  const [closingLoop, setClosingLoop] = useState(false);
  const [versions, setVersions] = useState<ChapterVersion[] | null>(null);
  const [directorReport, setDirectorReport] = useState<DirectorReport | null>(null);
  const [directorReportHistory, setDirectorReportHistory] = useState<AiGenerationHistoryItem[]>([]);
  const [activeDirectorRepHistId, setActiveDirectorRepHistId] = useState<number | null>(null);
  const [closeLoopHistory, setCloseLoopHistory] = useState<AiGenerationHistoryItem[]>([]);
  const [activeCloseLoopHistId, setActiveCloseLoopHistId] = useState<number | null>(null);
  const [directorBeatsHistory, setDirectorBeatsHistory] = useState<AiGenerationHistoryItem[]>([]);
  const [activeBeatsHistId, setActiveBeatsHistId] = useState<number | null>(null);
  const historyReqSeqRef = useRef<number>(0);
  const [directorLoading, setDirectorLoading] = useState(false);
  const [directorBeats, setDirectorBeats] = useState<DirectorBeat[]>([]);
  const [directorHookGoal, setDirectorHookGoal] = useState('');
  const [beatTexts, setBeatTexts] = useState<Record<number, string>>({});
  const [beatScores, setBeatScores] = useState<Record<number, number>>({});
  const [beatStyleMetrics, setBeatStyleMetrics] = useState<Record<number, StyleMetricsSnapshot>>({});
  const [sceneState, setSceneState] = useState<SceneStateLedger | null>(null);
  const [beatSceneStates, setBeatSceneStates] = useState<Record<number, SceneStateLedger>>({});
  const [activeBeatIdx, setActiveBeatIdx] = useState<number | null>(null);
  const [planningBeats, setPlanningBeats] = useState(false);
  const [batchPlanning, setBatchPlanning] = useState(false);
  const [rerollingBeatIdx, setRerollingBeatIdx] = useState<number | null>(null);
  const [autoDeAiGate, setAutoDeAiGate] = useState<boolean>(() => {
    try {
      const saved = localStorage.getItem('moshu:autoDeAiGate');
      return saved === null ? true : saved === 'true';
    } catch {
      return true;
    }
  });

  // Atomic Scenes & Slash Beat
  const [showScenes, setShowScenes] = useState(false);

  // Zero-token 本章要素面板
  const [showElementsPanel, setShowElementsPanel] = useState(false);
  const [chapterElements, setChapterElements] = useState<ChapterElementsResponse | null>(null);
  const [elementsLoading, setElementsLoading] = useState(false);

  // Unified History & Diff Modal (正文 / 细纲)
  const [historyModalKind, setHistoryModalKind] = useState<'content' | 'outline' | null>(null);
  const [historyModalItems, setHistoryModalItems] = useState<AiGenerationHistoryItem[]>([]);
  const [historyModalLoading, setHistoryModalLoading] = useState(false);
  const [historyModalSaving, setHistoryModalSaving] = useState(false);
  const [historyModalRestoring, setHistoryModalRestoring] = useState(false);

  // In-view search & Cross-project SQLite keyword search (zero-token)
  const [quickSearchOpen, setQuickSearchOpen] = useState(false);
  const [quickSearchTab, setQuickSearchTab] = useState<'chapter' | 'project'>('chapter');
  const [quickSearchQuery, setQuickSearchQuery] = useState('');
  const [quickSearchMatchIdx, setQuickSearchMatchIdx] = useState(0);
  const [projectSearchHits, setProjectSearchHits] = useState<ProjectSearchHit[]>([]);
  const [projectSearchLoading, setProjectSearchLoading] = useState(false);

  const chapterSearchMatches = useMemo(() => {
    const q = quickSearchQuery.trim();
    if (!q) return [] as Array<{ field: 'content' | 'outline'; start: number; end: number; snippet: string }>;
    const lowerQ = q.toLowerCase();
    const out: Array<{ field: 'content' | 'outline'; start: number; end: number; snippet: string }> = [];
    const scan = (field: 'content' | 'outline', text: string) => {
      if (!text) return;
      const lowerText = text.toLowerCase();
      let pos = 0;
      while (out.length < 300) {
        const idx = lowerText.indexOf(lowerQ, pos);
        if (idx === -1) break;
        const s0 = Math.max(0, idx - 14);
        const e0 = Math.min(text.length, idx + q.length + 14);
        out.push({ field, start: idx, end: idx + q.length, snippet: text.slice(s0, e0).replace(/\s+/g, ' ') });
        pos = idx + Math.max(1, q.length);
      }
    };
    scan('content', draftText);
    scan('outline', chapterOutline);
    return out;
  }, [quickSearchQuery, draftText, chapterOutline]);

  const jumpToSearchMatch = (idx: number, matchesOverride?: Array<{ field: 'content' | 'outline'; start: number; end: number; snippet: string }>) => {
    const list = matchesOverride ?? chapterSearchMatches;
    if (list.length === 0) return;
    const norm = ((idx % list.length) + list.length) % list.length;
    setQuickSearchMatchIdx(norm);
    const m = list[norm];
    if (m.field === 'content' && editorRef.current) {
      const el = editorRef.current;
      el.focus();
      el.setSelectionRange(m.start, m.end);
      const before = draftText.slice(0, m.start);
      const lineNum = before.split('\n').length;
      el.scrollTop = Math.max(0, (lineNum - 4) * 26);
    } else if (m.field === 'outline') {
      showToast(`命中细纲 (${norm + 1}/${list.length})：${m.snippet}`);
    }
  };

  const jumpToTermInEditor = (term: string) => {
    const q = term.trim();
    if (!q) return;
    setQuickSearchOpen(true);
    setQuickSearchTab('chapter');
    setQuickSearchQuery(q);
    const lowerQ = q.toLowerCase();
    const contentIdx = draftText.toLowerCase().indexOf(lowerQ);
    if (contentIdx >= 0 && editorRef.current) {
      setQuickSearchMatchIdx(0);
      const el = editorRef.current;
      el.focus();
      el.setSelectionRange(contentIdx, contentIdx + q.length);
      const lineNum = draftText.slice(0, contentIdx).split('\n').length;
      el.scrollTop = Math.max(0, (lineNum - 4) * 26);
    } else {
      const outlineIdx = chapterOutline.toLowerCase().indexOf(lowerQ);
      if (outlineIdx >= 0) {
        showToast(`细纲中包含「${q}」，正文暂未出现`);
      } else {
        showToast(`当前章节未定位到「${q}」`);
      }
    }
  };

  const loadChapterElements = async () => {
    if (!project?.id || !activeChapterId) return;
    setElementsLoading(true);
    try {
      const res = await chapterToolsApi.getChapterElements(project.id, activeChapterId);
      setChapterElements(res);
    } catch {
      showToast('读取本章要素失败');
    } finally {
      setElementsLoading(false);
    }
  };

  useEffect(() => {
    if (!showElementsPanel || !project?.id || !activeChapterId) return;
    void loadChapterElements();
  }, [showElementsPanel, project?.id, activeChapterId]);

  const runProjectSearch = async () => {
    if (!project?.id) return;
    const q = quickSearchQuery.trim();
    if (!q) {
      setProjectSearchHits([]);
      return;
    }
    setProjectSearchLoading(true);
    try {
      const res = await chapterToolsApi.searchProject(project.id, q, 40);
      setProjectSearchHits(res.items || []);
    } catch {
      showToast('跨项目检索失败');
    } finally {
      setProjectSearchLoading(false);
    }
  };

  const openHistoryDiff = async (kind: 'content' | 'outline') => {
    if (!project?.id || !activeChapterId) return;
    setHistoryModalKind(kind);
    setHistoryModalLoading(true);
    try {
      const histKind = kind === 'content' ? 'chapter_snapshot:content' : 'chapter_outline_snapshot';
      const res = await aiHistoryApi.list({ kind: histKind, project_id: project.id, chapter_id: activeChapterId, limit: 30 });
      setHistoryModalItems(res.items || []);
    } catch {
      setHistoryModalItems([]);
      showToast('加载快照历史失败');
    } finally {
      setHistoryModalLoading(false);
    }
  };

  const handleSaveManualSnapshot = async () => {
    if (!project?.id || !activeChapterId || !historyModalKind) return;
    setHistoryModalSaving(true);
    try {
      const histKind = historyModalKind === 'content' ? 'chapter_snapshot:content' : 'chapter_outline_snapshot';
      const text = historyModalKind === 'content' ? draftText : chapterOutline;
      const chNum = activeChapterObj?.chapter_num ?? 0;
      await aiHistoryApi.saveSnapshot(project.id, {
        kind: histKind,
        content: text,
        chapter_id: activeChapterId,
        title: historyModalKind === 'content' ? `第${chNum}章 正文快照` : `第${chNum}章 细纲快照`,
        trigger: '手存',
      });
      await openHistoryDiff(historyModalKind);
      showToast('已保存当前版本快照');
    } catch {
      showToast('保存快照失败');
    } finally {
      setHistoryModalSaving(false);
    }
  };

  const handleRestoreSnapshotItem = async (item: AiGenerationHistoryItem) => {
    if (!historyModalKind) return;
    setHistoryModalRestoring(true);
    try {
      const res = await aiHistoryApi.restore(item.id);
      const nextText = res.content || '';
      if (historyModalKind === 'content') {
        setDraftText(nextText);
        setSavedSnapshot((prev) => ({ ...prev, content: nextText }));
      } else {
        setChapterOutline(nextText);
        setSavedSnapshot((prev) => ({ ...prev, outline: nextText }));
      }
      await openHistoryDiff(historyModalKind);
      showToast('已恢复所选版本（原版本已自动备份）');
    } catch (err) {
      showToast(err instanceof Error && err.message ? err.message : '恢复快照失败');
    } finally {
      setHistoryModalRestoring(false);
    }
  };

  const handleDeleteSnapshotItem = async (item: AiGenerationHistoryItem) => {
    if (!historyModalKind) return;
    try {
      await aiHistoryApi.remove(item.id);
      setHistoryModalItems((prev) => prev.filter((x) => x.id !== item.id));
      showToast('已删除该条快照');
    } catch {
      showToast('删除快照失败');
    }
  };
  const [scenes, setScenes] = useState<ChapterScene[]>([]);
  const [splittingScenes, setSplittingScenes] = useState(false);
  const [generatingSceneId, setGeneratingSceneId] = useState<number | null>(null);
  const [slashOpen, setSlashOpen] = useState(false);
  const [slashInput, setSlashInput] = useState('');
  const [slashLoading, setSlashLoading] = useState(false);

  // Zen Mode, Compliance Toggle, Typing Speed, Typography & Ambient RAG
  const [zenMode, setZenMode] = useState(false);
  const [complianceEnabled, setComplianceEnabled] = useState(true);
  const [complianceReport, setComplianceReport] = useState<ComplianceReport | null>(null);
  const [ambientSuggestions, setAmbientSuggestions] = useState<RagChunk[]>([]);
  const [sessionStartChars, setSessionStartChars] = useState<number | null>(null);
  const [sessionStartTime] = useState<number>(() => Date.now());
  const [showDiff, setShowDiff] = useState(true);
  const [inspectChunk, setInspectChunk] = useState<RagChunk | null>(null);
  const [ragFiltersOpen, setRagFiltersOpen] = useState(false);
  const [typographyOpen, setTypographyOpen] = useState(false);
  const [editorFont, setEditorFont] = useState<'sans' | 'serif'>(() => {
    try {
      const saved = localStorage.getItem('moshu:editorFont');
      if (saved === 'serif' || saved === 'sans') return saved;
    } catch {}
    return 'serif';
  });
  const [editorFontSize, setEditorFontSize] = useState<number>(() => {
    try {
      const saved = Number(localStorage.getItem('moshu:editorFontSize'));
      if ([15, 16, 18].includes(saved)) return saved;
    } catch {}
    return 16;
  });
  const [editorMaxWidth, setEditorMaxWidth] = useState<number>(() => {
    try {
      const saved = localStorage.getItem('moshu:editorMaxWidth');
      if (saved !== null) {
        const n = Number(saved);
        if (!Number.isNaN(n) && (n === 0 || (n >= 520 && n <= 2400))) return n;
      }
    } catch {}
    return 960;
  });
  const [bottomPanelHeight, setBottomPanelHeight] = useState<number>(() => {
    try {
      const saved = Number(localStorage.getItem('moshu:bottomPanelHeight'));
      if (!Number.isNaN(saved) && saved >= 140 && saved <= 560) return saved;
    } catch {}
    return 240;
  });

  const handleChangeEditorMaxWidth = (next: number) => {
    setEditorMaxWidth(next);
    try {
      localStorage.setItem('moshu:editorMaxWidth', String(next));
    } catch {}
  };

  const startDragBottomPanelHeight = (e: React.MouseEvent) => {
    e.preventDefault();
    const startY = e.clientY;
    const startH = bottomPanelHeight;
    let latest = startH;
    document.body.style.cursor = 'row-resize';
    document.body.style.userSelect = 'none';
    const onMove = (ev: MouseEvent) => {
      latest = Math.max(140, Math.min(Math.floor(window.innerHeight * 0.65), startH + (startY - ev.clientY)));
      setBottomPanelHeight(latest);
    };
    const onUp = () => {
      document.body.style.cursor = '';
      document.body.style.userSelect = '';
      try {
        localStorage.setItem('moshu:bottomPanelHeight', String(Math.round(latest)));
      } catch {}
      window.removeEventListener('mousemove', onMove);
      window.removeEventListener('mouseup', onUp);
    };
    window.addEventListener('mousemove', onMove);
    window.addEventListener('mouseup', onUp);
  };
  const chapterDetailReqRef = useRef(0);
  const [savedSnapshot, setSavedSnapshot] = useState<{ title: string; outline: string; content: string }>({
    title: '',
    outline: '',
    content: '',
  });
  const [saving, setSaving] = useState(false);
  const [autoSaveEnabled, setAutoSaveEnabled] = useState<boolean>(() => {
    try {
      return localStorage.getItem('moshu:autoSave') !== 'false';
    } catch {
      return true;
    }
  });
  const [autoCloseLoop, setAutoCloseLoop] = useState<boolean>(() => {
    try {
      return localStorage.getItem('moshu:autoCloseLoop') === 'true';
    } catch {
      return false;
    }
  });
  const [unbindingBenchmark, setUnbindingBenchmark] = useState(false);
  const [recoverableDraft, setRecoverableDraft] = useState<string | null>(null);

  const showToast = (msg: string) => {
    globalToast.success(msg);
  };

  useEffect(() => {
    try {
      localStorage.setItem('moshu:autoSave', String(autoSaveEnabled));
    } catch {}
  }, [autoSaveEnabled]);

  useEffect(() => {
    try {
      localStorage.setItem('moshu:autoCloseLoop', String(autoCloseLoop));
    } catch {}
  }, [autoCloseLoop]);

  useEffect(() => {
    try {
      localStorage.setItem('moshu:editorFont', editorFont);
    } catch {}
  }, [editorFont]);

  useEffect(() => {
    try {
      localStorage.setItem('moshu:editorFontSize', String(editorFontSize));
    } catch {}
  }, [editorFontSize]);

  useEffect(() => {
    Promise.all([api.listProjects(), api.listBooks(), api.listTags(), api.listFormulas()])
      .then(([pList, bList, tRes, fList]) => {
        setProjects(pList);
        setBooks(bList);
        setTags(tRes.tags);
        setFormulas(fList);
        if (!activeProjectId && pList.length > 0) {
          onSelectProject(pList[0].id);
        }
      })
      .catch(() => {});
  }, []);

  useEffect(() => {
    if (!activeProjectId) {
      setProject(null);
      setChapters([]);
      setProjectEntities([]);
      setSelfResults([]);
      hydratedChapterIdRef.current = null;
      setLoadingProject(false);
      return;
    }
    let cancelled = false;
    setLoadingProject(true);
    hydratedChapterIdRef.current = null;
    api.listEntities(activeProjectId).then((ents) => {
      if (!cancelled) setProjectEntities(ents);
    }).catch(() => {
      if (!cancelled) setProjectEntities([]);
    });
    Promise.all([api.getProject(activeProjectId, { includeChapters: false }), api.getProjectChaptersMeta(activeProjectId)]).then(([p, chs]) => ({ ...p, chapters: chs })).then(async (detail) => {
      if (cancelled) return;
      setProject(detail);
      const chs = detail.chapters || [];
      setChapters(chs);
      const targetMeta = chs.find((c) => c.id === activeChapterId) || chs[0] || null;
      if (targetMeta) {
        const targetCh = await api.getChapterDetail(activeProjectId, targetMeta.id).catch(() => targetMeta);
        if (cancelled) return;
        setChapters((prev) => prev.map((x) => (x.id === targetCh.id ? { ...x, ...targetCh } : x)));
        onSelectChapter(targetCh.id);
        setChapterTitle(targetCh.title || '');
        setChapterOutline(targetCh.outline || '');
        setDraftText(targetCh.content || '');
        setStoryDay(targetCh.story_day || '');
        setStoryLocation(targetCh.story_location || '');
        setSavedSnapshot({
          title: targetCh.title || '',
          outline: targetCh.outline || '',
          content: targetCh.content || '',
        });
        hydratedChapterIdRef.current = targetCh.id;
        try {
          const cached = localStorage.getItem(`moshu_draft_${targetCh.id}`);
          setRecoverableDraft(cached && cached.trim() && cached !== targetCh.content ? cached : null);
        } catch {
          setRecoverableDraft(null);
        }
      } else {
        onSelectChapter(null);
        setChapterTitle('');
        setChapterOutline('');
        setDraftText('');
        setStoryDay('');
        setStoryLocation('');
        setSavedSnapshot({ title: '', outline: '', content: '' });
        setRecoverableDraft(null);
        hydratedChapterIdRef.current = null;
      }
    }).catch(() => {}).finally(() => {
      if (!cancelled) setLoadingProject(false);
    });
    return () => {
      cancelled = true;
    };
  }, [activeProjectId]);

  // Sync editor state whenever activeChapterId changes externally while project is already loaded
  useEffect(() => {
    if (loadingProject || !activeChapterId || hydratedChapterIdRef.current === activeChapterId) return;
    const targetCh = chapters.find((c) => c.id === activeChapterId);
    if (!targetCh) return;
    const mf = targetCh as { has_content?: boolean; has_outline?: boolean; has_summary?: boolean };
    const need = Boolean((mf.has_content && targetCh.content === undefined) || (mf.has_outline && targetCh.outline === undefined) || (mf.has_summary && targetCh.summary === undefined));
    const apply = (ch: typeof targetCh) => {
      const t = ch.title ?? ''; const o = ch.outline ?? ''; const c = ch.content ?? '';
      setChapterTitle(t); setChapterOutline(o); setDraftText(c);
      setStoryDay(ch.story_day ?? ''); setStoryLocation(ch.story_location ?? '');
      setSavedSnapshot({ title: t, outline: o, content: c });
      hydratedChapterIdRef.current = ch.id;
      try { const k = localStorage.getItem(`moshu_draft_${ch.id}`); setRecoverableDraft(k && k.trim() && k !== c ? k : null); } catch { setRecoverableDraft(null); }
    };
    if (need && project?.id) {
      const req = ++chapterDetailReqRef.current;
      api.getChapterDetail(project.id, targetCh.id).then((f) => { if (chapterDetailReqRef.current !== req) return; setChapters((prev) => prev.map((x) => (x.id === f.id ? { ...x, ...f } : x))); apply({ ...targetCh, ...f }); }).catch(() => { if (chapterDetailReqRef.current === req) apply(targetCh); });
      return;
    }
    apply(targetCh);
  }, [activeChapterId, chapters, loadingProject, project?.id]);

  // Listen for Zen Mode toggle from Command Palette / Alt+Z and Escape key
  useEffect(() => {
    const onToggle = () => setZenMode((v) => !v);
    const onKey = (e: KeyboardEvent) => {
      if (e.altKey && e.key.toLowerCase() === 'z') {
        e.preventDefault();
        setZenMode((v) => !v);
      } else if (e.key === 'Escape') {
        if (inspectChunk) setInspectChunk(null);
        else if (variantModal) setVariantModal(null);
        else if (directorReport) setDirectorReport(null);
        else if (versions) setVersions(null);
        else if (contextChunks) setContextChunks(null);
        else if (slashOpen) setSlashOpen(false);
        else if (typographyOpen) setTypographyOpen(false);
        else if (zenMode) setZenMode(false);
      }
    };
    window.addEventListener('moshu:toggle-zen', onToggle);
    window.addEventListener('keydown', onKey);
    return () => {
      window.removeEventListener('moshu:toggle-zen', onToggle);
      window.removeEventListener('keydown', onKey);
    };
  }, [inspectChunk, variantModal, directorReport, versions, contextChunks, slashOpen, typographyOpen, zenMode]);

  // Track session baseline word count
  useEffect(() => {
    if (sessionStartChars === null && draftText) {
      setSessionStartChars(draftText.replace(/\s+/g, '').length);
    }
  }, [draftText, sessionStartChars]);

  // Ambient RAG: silently suggest Top 2 snippets after 3s typing pause
  useEffect(() => {
    if (books.length === 0 || draftText.trim().length < 80 || generating) return;
    const tail = draftText.slice(-220).trim();
    const timer = setTimeout(() => {
      api
        .searchRag({ query: tail, top_k: 2, expand_query: true, mmr_dedup: true })
        .then((res) => {
          if (res.results.length > 0) setAmbientSuggestions(res.results);
        })
        .catch(() => {});
    }, 3000);
    return () => clearTimeout(timer);
  }, [draftText, books.length, generating]);

  // LocalStorage disaster recovery every 1.5s
  useEffect(() => {
    if (!activeChapterId || hydratedChapterIdRef.current !== activeChapterId) return;
    const timer = setTimeout(() => {
      localStorage.setItem(`moshu_draft_${activeChapterId}`, draftText ?? '');
    }, 1500);
    return () => clearTimeout(timer);
  }, [draftText, activeChapterId]);

  const handleSelectChapterId = (chId: number) => {
    onSelectChapter(chId);
    const found = chapters.find((c) => c.id === chId);
    if (found) {
      const mf = found as { has_content?: boolean; has_outline?: boolean; has_summary?: boolean };
      const need = Boolean((mf.has_content && found.content === undefined) || (mf.has_outline && found.outline === undefined) || (mf.has_summary && found.summary === undefined));
      const apply = (ch: typeof found) => {
        const t = ch.title ?? ''; const o = ch.outline ?? ''; const c = ch.content ?? '';
        setChapterTitle(t); setChapterOutline(o); setDraftText(c);
        setStoryDay(ch.story_day ?? ''); setStoryLocation(ch.story_location ?? '');
        setSavedSnapshot({ title: t, outline: o, content: c });
        hydratedChapterIdRef.current = ch.id;
        try { const k = localStorage.getItem(`moshu_draft_${chId}`); setRecoverableDraft(k && k.trim() && k !== c ? k : null); } catch { setRecoverableDraft(null); }
      };
      if (need && project?.id) {
        const req = ++chapterDetailReqRef.current;
        hydratedChapterIdRef.current = null;
        setChapterTitle(found.title ?? ''); setChapterOutline(found.outline ?? ''); setDraftText('');
        api.getChapterDetail(project.id, chId).then((f) => { if (chapterDetailReqRef.current !== req) return; setChapters((prev) => prev.map((x) => (x.id === f.id ? { ...x, ...f } : x))); apply({ ...found, ...f }); }).catch(() => { if (chapterDetailReqRef.current === req) apply(found); });
      } else {
        apply(found);
      }
      setDeAiReport(null);
      setCloseLoopReport(null);
      setDirectorReport(null);
      setDirectorBeats([]);
      setDirectorHookGoal('');
      setBeatTexts({});
      setBeatScores({});
      setBeatStyleMetrics({});
      setSceneState(null);
      setBeatSceneStates({});
      setActiveBeatsHistId(null);
      setActiveDirectorRepHistId(null);
      setActiveCloseLoopHistId(null);
      setSelectionRange(null);
      if (project) {
        sceneApi.listScenes(project.id, chId).then(setScenes).catch(() => {});
      }
    }
  };

  const handleCreateNewChapter = async () => {
    if (!project) {
      showToast('请先在左上角绑定一个小说项目');
      return;
    }
    const nextNum = chapters.length > 0 ? chapters[chapters.length - 1].chapter_num + 1 : 1;
    const defaultTitle = `第${nextNum}章 `;
    const created = await api.createChapter(project.id, {
      chapter_num: nextNum,
      title: defaultTitle,
      outline: '',
      content: '',
    });
    setChapters((prev) => [...prev, created]);
    onSelectChapter(created.id);
    setChapterTitle(created.title);
    setChapterOutline('');
    setDraftText('');
    setStoryDay('');
    setStoryLocation('');
    setSavedSnapshot({ title: created.title, outline: '', content: '' });
    setDeAiReport(null);
    setCloseLoopReport(null);
    setDirectorReport(null);
    setDirectorBeats([]);
    setDirectorHookGoal('');
    setBeatTexts({});
    setBeatScores({});
    setBeatStyleMetrics({});
    setSceneState(null);
    setBeatSceneStates({});
    setActiveBeatsHistId(null);
    setActiveDirectorRepHistId(null);
    setActiveCloseLoopHistId(null);
    setSelectionRange(null);
    setScenes([]);
    showToast(`已新建第 ${nextNum} 章`);
  };

  const handleBatchPlanOutlines = async (count = 5) => {
    if (!project) {
      showToast('请先在左上角绑定一个小说项目');
      return;
    }
    if (batchPlanning || generating) return;
    const startNum = chapters.length > 0 ? chapters[chapters.length - 1].chapter_num + 1 : 1;
    setBatchPlanning(true);
    try {
      const res = await api.batchChapterOutlines(project.id, {
        start_chapter: startNum,
        count,
        extra_instruction: instruction,
        auto_create_chapters: true,
      });
      const freshProj = await api.getProject(project.id);
      const nextChs = freshProj.chapters || [];
      setProject(freshProj);
      setChapters(nextChs);
      if (res.chapters.length > 0) {
        const firstNew = nextChs.find((c) => c.chapter_num === res.chapters[0].chapter_num);
        if (firstNew) {
          onSelectChapter(firstNew.id);
          setChapterTitle(firstNew.title);
          setChapterOutline(firstNew.outline);
          setDraftText(firstNew.content);
          setSavedSnapshot({ title: firstNew.title, outline: firstNew.outline, content: firstNew.content });
        }
      }
      const wave = res.chapters.map((c) => c.tension_score).join('→');
      showToast(`已连规第 ${startNum}–${startNum + res.count - 1} 章（张力曲线 ${wave}）${res.arc_theme ? `：${res.arc_theme}` : ''}`);
    } catch (err) {
      showToast(`批量章纲规划失败：${(err as Error).message}`);
    } finally {
      setBatchPlanning(false);
    }
  };

  useEffect(() => {
    if (project && activeChapterId) {
      sceneApi.listScenes(project.id, activeChapterId).then(setScenes).catch(() => {});
    } else {
      setScenes([]);
    }
  }, [project?.id, activeChapterId]);

  const loadChapterAiHistories = async (
    pid: number | null,
    cid: number | null,
    hydrateBeats = false,
    selectLatest?: 'director_report' | 'close_loop' | 'director_beats' | 'audit_repair'
  ) => {
    const seq = ++historyReqSeqRef.current;
    if (!pid || !cid) {
      setDirectorReportHistory([]);
      setCloseLoopHistory([]);
      setDirectorBeatsHistory([]);
      setAuditRepairHistory([]);
      setAuditRepairPreview(null);
      setActiveAuditRepairHistId(null);
      if (hydrateBeats) {
        setDirectorBeats([]);
        setDirectorHookGoal('');
        setActiveBeatsHistId(null);
      }
      return;
    }
    try {
      const [drRes, clRes, btRes, arRes] = await Promise.all([
        aiHistoryApi.list({ kind: 'director_report', project_id: pid, chapter_id: cid, limit: 15 }).catch(() => ({ items: [] })),
        aiHistoryApi.list({ kind: 'close_loop', project_id: pid, chapter_id: cid, limit: 15 }).catch(() => ({ items: [] })),
        aiHistoryApi.list({ kind: 'director_beats', project_id: pid, chapter_id: cid, limit: 15 }).catch(() => ({ items: [] })),
        aiHistoryApi.list({ kind: 'audit_repair', project_id: pid, chapter_id: cid, limit: 15 }).catch(() => ({ items: [] })),
      ]);
      if (historyReqSeqRef.current !== seq) return;
      const drItems = drRes.items || [];
      const clItems = clRes.items || [];
      const btItems = btRes.items || [];
      const arItems = arRes.items || [];
      setDirectorReportHistory(drItems);
      setCloseLoopHistory(clItems);
      setDirectorBeatsHistory(btItems);
      setAuditRepairHistory(arItems);
      if (hydrateBeats) {
        setAuditRepairPreview(null);
        setActiveAuditRepairHistId(null);
      }
      if (selectLatest === 'audit_repair' && arItems.length > 0) {
        setActiveAuditRepairHistId(arItems[0].id);
      }
      if (selectLatest === 'director_report' && drItems.length > 0) {
        setActiveDirectorRepHistId(drItems[0].id);
      }
      if (selectLatest === 'close_loop' && clItems.length > 0) {
        setActiveCloseLoopHistId(clItems[0].id);
      }
      if (selectLatest === 'director_beats' && btItems.length > 0) {
        setActiveBeatsHistId(btItems[0].id);
      }
      if (hydrateBeats) {
        if (btItems.length > 0) {
          try {
            const parsed = JSON.parse(btItems[0].content);
            if (parsed && Array.isArray(parsed.beats) && parsed.beats.length > 0) {
              setDirectorBeats(parsed.beats);
              setDirectorHookGoal(String(parsed.chapter_hook_goal || ''));
              setActiveBeatsHistId(btItems[0].id);
            } else {
              setDirectorBeats([]);
              setDirectorHookGoal('');
              setActiveBeatsHistId(null);
            }
          } catch {
            setDirectorBeats([]);
            setDirectorHookGoal('');
            setActiveBeatsHistId(null);
          }
        } else {
          setDirectorBeats([]);
          setDirectorHookGoal('');
          setActiveBeatsHistId(null);
        }
      }
    } catch {}
  };

  useEffect(() => {
    void loadChapterAiHistories(project?.id ?? null, activeChapterId ?? null, true);
  }, [project?.id, activeChapterId]);

  const handleRunDirector = async () => {
    if (!draftText.trim() || draftText.trim().length < 50) {
      showToast('正文至少 50 字才可执行导演级多智能体精修');
      return;
    }
    setDirectorLoading(true);
    try {
      const rep = await sceneApi.directorRefine({
        project_id: project?.id ?? null,
        chapter_id: activeChapterId ?? null,
        text: draftText,
        auto_patch: true,
      });
      setDirectorReport(rep);
      void loadChapterAiHistories(project?.id ?? null, activeChapterId ?? null, false, 'director_report');
    } catch (err) {
      showToast(`导演精修失败：${(err as Error).message}`);
    } finally {
      setDirectorLoading(false);
    }
  };

  const handleSlashBeat = async () => {
    if (!slashInput.trim()) return;
    const cursor = editorRef.current?.selectionStart ?? draftText.length;
    const before = draftText.slice(0, cursor);
    const after = draftText.slice(cursor);
    setSlashLoading(true);
    let inserted = '';
    try {
      await streamSSE(
        '/api/writer/slash-beat',
        {
          project_id: project?.id ?? null,
          chapter_id: activeChapterId ?? null,
          beat_instruction: slashInput.trim(),
          preceding_text: before,
          following_text: after,
        },
        (token) => {
          inserted += token;
          setDraftText(before + inserted + after);
        },
        (fullText) => {
          // 去AI闸门可能在流式结束后替换文本，用 done 事件的最终内容回填。
          if (fullText && fullText !== inserted) {
            inserted = fullText;
            setDraftText(before + inserted + after);
          }
        }
      );
      setSlashInput('');
      setSlashOpen(false);
    } catch (err) {
      showToast(`节拍插入失败：${(err as Error).message}`);
    } finally {
      setSlashLoading(false);
    }
  };

  const handleEditorSelect = () => {
    const el = editorRef.current;
    if (!el) return;
    const start = el.selectionStart;
    const end = el.selectionEnd;
    const text = draftText.slice(start, end);
    if (text.trim().length >= 8) {
      setSelectionRange({ start, end, text });
    } else {
      setSelectionRange(null);
    }
  };

  const handleInlineAction = async (
    action: 'expand_detail' | 'add_reaction' | 'shorten_pace' | 'rewrite_variants' | 'check_conflict'
  ) => {
    if (!selectionRange) return;
    setInlineLoading(true);
    try {
      const res = await api.inlineAction({
        project_id: project?.id ?? null,
        chapter_id: activeChapterId ?? null,
        action,
        selected_text: selectionRange.text,
        draft_context: draftText.slice(Math.max(0, selectionRange.start - 1000), selectionRange.start),
        instruction,
      });
      setVariantModal({
        original: selectionRange.text,
        variants: res.variants,
        action,
        start: selectionRange.start,
        end: selectionRange.end,
      });
    } catch (err) {
      showToast(`行内操作失败：${(err as Error).message}`);
    } finally {
      setInlineLoading(false);
    }
  };

  const handleSearchRag = async (overrideQuery?: string) => {
    const q = (overrideQuery ?? ragQuery).trim();
    if (!q) return;
    if (overrideQuery) setRagQuery(q.slice(0, 120));
    setSearching(true);
    try {
      const res = await api.searchRag({
        query: q,
        book_ids: filterBookId ? [Number(filterBookId)] : undefined,
        tags: filterTags.length ? filterTags : undefined,
        style_filter: styleFilter,
        dimension: searchDimension !== 'all' ? searchDimension : undefined,
        expand_query: true,
        mmr_dedup: true,
        top_k: 10,
      });
      setSearchResults(res.results);
    } finally {
      setSearching(false);
    }
  };

  const handleExpandContext = async (chunkId: number) => {
    const res = await api.getChunkContext(chunkId, 1);
    setContextChunks(res.chunks);
  };

  const toggleBasket = (chunk: RagChunk) => {
    setBasket((prev) =>
      prev.some((c) => c.id === chunk.id)
        ? prev.filter((c) => c.id !== chunk.id)
        : [...prev, chunk]
    );
  };

  const handleSearchSelfBook = async (overrideQuery?: string) => {
    if (!project) return;
    const q = (overrideQuery ?? selfQuery).trim();
    if (!q) return;
    if (overrideQuery) setSelfQuery(q.slice(0, 120));
    setSelfSearching(true);
    try {
      const curCh = chapters.find((c) => c.id === activeChapterId);
      const res = await v4Api.searchSelfBook(project.id, q, curCh?.chapter_num, 10);
      setSelfResults(res.results || []);
    } catch (err) {
      showToast(`本书前文检索失败：${(err as Error).message}`);
    } finally {
      setSelfSearching(false);
    }
  };

  const handleBestOfNBeat = async (beatIdx: number) => {
    const beat = directorBeats[beatIdx];
    if (!beat || generating || beatVariantsLoadingIdx !== null) return;
    const pastSummary = directorBeats.slice(0, beatIdx).map((pb, i) => {
      const emo = pb.emotion_level ?? 5;
      const exitH = pb.exit_handoff ? `（已停在：${pb.exit_handoff}）` : '';
      return `第${i + 1}拍 [情绪${emo}/10] 已写完：${pb.goal}${exitH}`;
    });
    const prevParts: string[] = [];
    for (let i = 0; i < beatIdx; i++) {
      if (beatTexts[i]) prevParts.push(beatTexts[i]);
    }
    const writtenSoFar = prevParts.length > 0 ? prevParts.join('\n\n') : draftText.slice(-1200);
    setBeatVariantsLoadingIdx(beatIdx);
    try {
      const res = await v4Api.generateBeatVariants({
        project_id: project?.id ?? null,
        chapter_id: activeChapterId ?? null,
        platform_style: platformStyle,
        beat: beat as unknown as Record<string, unknown>,
        beat_index: beatIdx + 1,
        total_beats: directorBeats.length,
        written_so_far: writtenSoFar,
        past_beats_summary: pastSummary,
        scene_state: beatIdx > 0 ? (beatSceneStates[beatIdx - 1] as unknown as Record<string, unknown>) ?? null : null,
        variant_count: (beat.emotion_level ?? 5) >= 8 ? 3 : 2,
      });
      setBeatVariantsModal({ beatIdx, variants: res.variants || [] });
    } catch (err) {
      showToast(`多版优选生成失败：${(err as Error).message}`);
    } finally {
      setBeatVariantsLoadingIdx(null);
    }
  };

  const saveChapterInternal = async (): Promise<Chapter | null> => {
    if (!project) return null;
    if (activeChapterId) {
      const updated = await api.updateChapter(project.id, activeChapterId, {
        title: chapterTitle,
        outline: chapterOutline,
        content: draftText,
        story_day: storyDay,
        story_location: storyLocation,
      });
      setChapters((prev) => prev.map((c) => (c.id === updated.id ? updated : c)));
      setSavedSnapshot({ title: chapterTitle, outline: chapterOutline, content: draftText });
      return updated;
    }
    const nextNum = chapters.length > 0 ? chapters[chapters.length - 1].chapter_num + 1 : 1;
    const created = await api.createChapter(project.id, {
      chapter_num: nextNum,
      title: chapterTitle || `第${nextNum}章`,
      outline: chapterOutline,
      content: draftText,
      story_day: storyDay,
      story_location: storyLocation,
    });
    setChapters((prev) => [...prev, created]);
    onSelectChapter(created.id);
    setSavedSnapshot({ title: created.title, outline: chapterOutline, content: draftText });
    return created;
  };

  const handleSaveChapter = async () => {
    if (saving) return;
    setSaving(true);
    try {
      const saved = await saveChapterInternal();
      if (saved) {
        if (autoCloseLoop && project && saved.content.trim() && !closingLoop) {
          showToast('已保存，正在后台自动执行闭环审计与记账...');
          setClosingLoop(true);
          api
            .closeLoopChapter(project.id, saved.id)
            .then((report) => {
              setCloseLoopReport(report);
              setDeAiReport(null);
              api.listEntities(project.id).then(setProjectEntities).catch(() => {});
              const luCount = report.ledger_updates?.length || 0;
              showToast(
                luCount > 0
                  ? `自动闭环完成：已更新剧情记忆与 ${luCount} 条硬账本变动`
                  : '自动闭环完成：已更新剧情记忆与版本快照'
              );
            })
            .catch(() => {})
            .finally(() => setClosingLoop(false));
        } else {
          showToast('已保存并同步 Markdown');
        }
      }
    } finally {
      setSaving(false);
    }
  };

  const handleCloseLoop = async () => {
    if (!project) return;
    const saved = await saveChapterInternal();
    if (!saved) return;
    if (!saved.content.trim()) {
      showToast('正文为空，无法执行闭环审计');
      return;
    }
    setClosingLoop(true);
    try {
      const report = await api.closeLoopChapter(project.id, saved.id);
      setCloseLoopReport(report);
      setDeAiReport(null);
      api.listEntities(project.id).then(setProjectEntities).catch(() => {});
      void loadChapterAiHistories(project.id, saved.id, false, 'close_loop');
      showToast('写后闭环审计完成！已自动更新剧情记忆与版本快照');
    } catch (err) {
      showToast(`闭环审计失败：${(err as Error).message}`);
    } finally {
      setClosingLoop(false);
    }
  };

  const handlePreviewAuditRepair = async () => {
    if (!project || !closeLoopReport || closeLoopReport.consistency_issues.length === 0 || repairingAudit) return;
    const saved = await saveChapterInternal();
    if (!saved) return;
    setRepairingAudit(true);
    try {
      const res = await api.repairChapterAudit(project.id, saved.id, {
        consistency_issues: closeLoopReport.consistency_issues,
        apply: false,
      });
      setAuditRepairPreview(res);
      showToast(res.patches_applied > 0 ? `已生成 ${res.patches_applied}/${res.patches_proposed} 处修补预览（保留率 ${(res.preservation_ratio * 100).toFixed(1)}%）` : `未命中可安全应用的精确修补补丁`);
    } catch (err) {
      showToast(`生成修补预览失败：${(err as Error).message}`);
    } finally {
      setRepairingAudit(false);
    }
  };

  const handleApplyAuditRepair = async () => {
    if (!project || !closeLoopReport || !auditRepairPreview || repairingAudit) return;
    const saved = await saveChapterInternal();
    if (!saved) return;
    setRepairingAudit(true);
    try {
      const res = await api.repairChapterAudit(project.id, saved.id, {
        consistency_issues: closeLoopReport.consistency_issues,
        apply: true,
      });
      if (res.applied_to_chapter) {
        setDraftText(res.patched_content);
        setAuditRepairPreview(null);
        void loadChapterAiHistories(project.id, saved.id, false, 'audit_repair');
        showToast(`已应用 ${res.patches_applied} 处外科修补并保存版本快照`);
      } else {
        showToast(`本次未修改正文`);
      }
    } catch (err) {
      showToast(`应用修补失败：${(err as Error).message}`);
    } finally {
      setRepairingAudit(false);
    }
  };

  const handleStopGenerate = () => {
    abortRef.current?.abort();
    abortRef.current = null;
    setGenerating(false);
    showToast('已手动停止生成');
  };

  const handlePlanDirectorBeats = async () => {
    if (planningBeats || generating) return;
    setPlanningBeats(true);
    try {
      const res = await sceneApi.planDirectorBeats({
        project_id: project?.id ?? null,
        chapter_id: activeChapterId ?? null,
        platform_style: platformStyle,
        reference_focus: referenceFocus,
        instruction,
        draft_text: draftText,
        chapter_outline: chapterOutline,
        reference_chunk_ids: basket.map((b) => b.id),
        formula_ids: selectedFormulaIds,
        target_words: targetWords,
        include_world_bible: includeWorldBible,
        include_characters: includeCharacters,
        include_prev_memory: includePrevMemory,
        include_style_fingerprint: includeStyleFingerprint,
        style_scene: styleScene,
        include_lorebook: includeLorebook,
      });
      setDirectorBeats(res.beats || []);
      setDirectorHookGoal(res.chapter_hook_goal || '');
      setBeatTexts({});
      setBeatScores({});
      setBeatStyleMetrics({});
      setSceneState(null);
      setBeatSceneStates({});
      if (Array.isArray(res.triggered_entities)) {
        setTriggeredEntities(res.triggered_entities);
      }
      void loadChapterAiHistories(project?.id ?? null, activeChapterId ?? null, false, 'director_beats');
      showToast(`已生成 ${res.beats.length} 拍认知隔离分镜，可展开微调后再精写`);
    } catch (err) {
      showToast(`分镜规划失败：${(err as Error).message}`);
    } finally {
      setPlanningBeats(false);
    }
  };

  const handleRerollBeat = async (beatIdx: number) => {
    const beat = directorBeats[beatIdx];
    if (!beat || generating || rerollingBeatIdx !== null) return;
    const oldText = beatTexts[beatIdx] || '';
    const pastSummary = directorBeats.slice(0, beatIdx).map((pb, i) => {
      const emo = pb.emotion_level ?? 5;
      const exitH = pb.exit_handoff ? `（已停在：${pb.exit_handoff}）` : '';
      return `第${i + 1}拍 [情绪${emo}/10] 已写完：${pb.goal}${exitH}`;
    });
    const prevParts: string[] = [];
    for (let i = 0; i < beatIdx; i++) {
      if (beatTexts[i]) prevParts.push(beatTexts[i]);
    }
    const writtenSoFar = prevParts.length > 0 ? prevParts.join('\n\n') : draftText.slice(-1200);

    setRerollingBeatIdx(beatIdx);
    const snapshotDraft = draftText;
    let newBeatBuf = '';
    try {
      const res = await fetch('/api/writer/expand-beat', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({
          project_id: project?.id ?? null,
          chapter_id: activeChapterId ?? null,
          platform_style: platformStyle,
          reference_focus: referenceFocus,
          instruction,
          chapter_outline: chapterOutline,
          reference_chunk_ids: basket.map((b) => b.id),
          formula_ids: selectedFormulaIds,
          include_world_bible: includeWorldBible,
          include_characters: includeCharacters,
          include_prev_memory: includePrevMemory,
          include_style_fingerprint: includeStyleFingerprint,
          style_scene: styleScene,
          include_lorebook: includeLorebook,
          beat,
          beat_index: beatIdx + 1,
          total_beats: directorBeats.length,
          past_beats_summary: pastSummary,
          written_so_far: writtenSoFar,
          scene_state: beatIdx > 0 ? beatSceneStates[beatIdx - 1] ?? undefined : undefined,
          auto_de_ai_gate: autoDeAiGate,
        }),
      });
      if (!res.ok) throw new Error(res.statusText);
      const reader = res.body?.getReader();
      if (!reader) throw new Error('不支持流式读取');
      const decoder = new TextDecoder('utf-8');
      let buf = '';
      const applyReplacement = (replacement: string) => {
        if (oldText && snapshotDraft.includes(oldText)) {
          setDraftText(snapshotDraft.replace(oldText, replacement));
        } else {
          const rebuilt = directorBeats
            .map((_, i) => (i === beatIdx ? replacement : beatTexts[i] || ''))
            .filter(Boolean)
            .join('\n\n');
          if (rebuilt) setDraftText(rebuilt);
        }
      };

      while (true) {
        const { done, value } = await reader.read();
        if (done) break;
        buf += decoder.decode(value, { stream: true });
        const blocks = buf.split('\n\n');
        buf = blocks.pop() || '';
        for (const blk of blocks) {
          const dl = blk.split('\n').find((l) => l.startsWith('data: '));
          if (!dl) continue;
          const p = JSON.parse(dl.slice(6));
          if (p.type === 'token') {
            newBeatBuf += p.content;
            applyReplacement(newBeatBuf);
          } else if (p.type === 'beat_refined' && typeof p.content === 'string') {
            newBeatBuf = p.content;
            applyReplacement(newBeatBuf);
          } else if (p.type === 'done') {
            const finalStr = typeof p.content === 'string' ? p.content : newBeatBuf.trim();
            applyReplacement(finalStr);
            setBeatTexts((prev) => ({ ...prev, [beatIdx]: finalStr }));
            if (typeof p.de_ai_score === 'number') {
              setBeatScores((prev) => ({ ...prev, [beatIdx]: p.de_ai_score }));
            }
            if (p.style_metrics && typeof p.style_metrics === 'object') {
              setBeatStyleMetrics((prev) => ({ ...prev, [beatIdx]: p.style_metrics as StyleMetricsSnapshot }));
            }
          } else if (p.type === 'error') {
            throw new Error(p.detail || '重写该拍失败');
          }
        }
      }
      showToast(`第 ${beatIdx + 1} 拍已原地重Roll完成`);
    } catch (err) {
      showToast(`重写第 ${beatIdx + 1} 拍失败：${(err as Error).message}`);
    } finally {
      setRerollingBeatIdx(null);
    }
  };

  const activeChapterObj = useMemo(
    () => chapters.find((c) => c.id === activeChapterId) || (project?.chapters || []).find((c) => c.id === activeChapterId) || null,
    [chapters, project?.chapters, activeChapterId]
  );
  const outlineStages = useMemo(
    () => flattenStages(buildOutlineVolumeGroups(project?.volume_outlines || '', project?.chapters || [])),
    [project?.volume_outlines, project?.chapters]
  );
  const currentOutlineStage = useMemo(
    () => (activeChapterObj ? findStageForChapter(outlineStages, activeChapterObj.chapter_num) : null),
    [outlineStages, activeChapterObj]
  );
  const nextOutlineStage = useMemo(() => {
    if (!currentOutlineStage) return null;
    const idx = outlineStages.findIndex((st) => st.id === currentOutlineStage.id);
    return idx >= 0 && idx + 1 < outlineStages.length ? outlineStages[idx + 1] : null;
  }, [outlineStages, currentOutlineStage]);
  const isOutlineMissing = Boolean(!loadingProject && activeChapterObj && !chapterOutline.trim() && !(activeChapterObj.outline || '').trim());
  const isStageCompletePrompt = Boolean(
    currentOutlineStage &&
      nextOutlineStage &&
      nextOutlineStage.outlineCount === 0 &&
      activeChapterObj &&
      currentOutlineStage.chapters.filter((c) => (c.outline || '').trim()).slice(-1)[0]?.id === activeChapterObj.id
  );

  const handleGenerate = async (useExistingBeats = false) => {
    if (isOutlineMissing) {
      showToast('当前章节尚未生成细纲，请先前往「02 大纲章节」补全本阶段章纲');
      return;
    }
    let selectedText = '';
    let selStart = 0;
    let selEnd = 0;
    if (mode === 'partial_rewrite' && editorRef.current) {
      selStart = editorRef.current.selectionStart;
      selEnd = editorRef.current.selectionEnd;
      selectedText = draftText.slice(selStart, selEnd);
      if (!selectedText.trim()) {
        showToast('「局部选中改写」模式请先在中间编辑器用鼠标选中一段文字');
        return;
      }
    }

    const controller = new AbortController();
    abortRef.current = controller;
    setGenerating(true);
    const speedTracker = new LiveSpeedTracker();
    setLiveSpeed(speedTracker.snapshot('waiting'));
    const speedTicker = window.setInterval(() => {
      setLiveSpeed(speedTracker.snapshot());
    }, 250);
    setDeAiReport(null);
    setActiveBeatIdx(null);
    const shouldUseCustom = mode === 'director_craft' && useExistingBeats && directorBeats.length > 0;
    if (!shouldUseCustom) {
      setDirectorBeats([]);
      setDirectorHookGoal('');
    }
    setBeatTexts({});
    setBeatScores({});
    setBeatStyleMetrics({});
    setSceneState(null);
    setBeatSceneStates({});

    const beforeSel = draftText.slice(0, selStart);
    const afterSel = draftText.slice(selEnd);
    const prefix = appendMode && draftText.trim() ? draftText.trimEnd() + '\n\n' : '';
    if (mode !== 'partial_rewrite' && mode !== 'beat_sheet' && !appendMode) setDraftText('');

    let generated = '';
    try {
      const res = await fetch('/api/writer/generate', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({
          project_id: project?.id ?? null,
          chapter_id: activeChapterId ?? null,
          mode,
          platform_style: platformStyle,
          reference_focus: referenceFocus,
          instruction,
          draft_text: draftText,
          selected_text: selectedText,
          chapter_outline: chapterOutline,
          reference_chunk_ids: basket.map((b) => b.id),
          formula_ids: selectedFormulaIds,
          target_words: targetWords,
          include_world_bible: includeWorldBible,
          include_characters: includeCharacters,
          include_style_fingerprint: includeStyleFingerprint,
          style_scene: styleScene,
          include_prev_memory: includePrevMemory,
          include_lorebook: includeLorebook,
          custom_beats: shouldUseCustom ? directorBeats : undefined,
          auto_de_ai_gate: autoDeAiGate,
        }),
        signal: controller.signal,
      });
      if (!res.ok) throw new Error(res.statusText);
      const reader = res.body?.getReader();
      if (!reader) throw new Error('不支持流式读取');
      const decoder = new TextDecoder('utf-8');
      let buf = '';
      while (true) {
        const { done, value } = await reader.read();
        if (done) break;
        buf += decoder.decode(value, { stream: true });
        const blocks = buf.split('\n\n');
        buf = blocks.pop() || '';
        for (const blk of blocks) {
          const dl = blk.split('\n').find((l) => l.startsWith('data: '));
          if (!dl) continue;
          const p = JSON.parse(dl.slice(6));
          if (p.type === 'beat_plan' && Array.isArray(p.beats)) {
            setDirectorBeats(p.beats);
            if (typeof p.chapter_hook_goal === 'string' && p.chapter_hook_goal) {
              setDirectorHookGoal(p.chapter_hook_goal);
            }
          } else if (p.type === 'beat_start' && typeof p.beat_index === 'number') {
            setActiveBeatIdx(p.beat_index);
          } else if (p.type === 'token') {
            generated += p.content;
            setLiveSpeed(speedTracker.onToken(p.content || ''));
            if (mode === 'partial_rewrite') {
              setDraftText(beforeSel + generated + afterSel);
            } else if (mode === 'beat_sheet') {
              setChapterOutline(generated);
            } else {
              setDraftText(prefix + generated);
            }
          } else if (p.type === 'beat_refined' && typeof p.full_content === 'string') {
            generated = p.full_content;
            if (mode === 'partial_rewrite') {
              setDraftText(beforeSel + generated + afterSel);
            } else if (mode !== 'beat_sheet') {
              setDraftText(prefix + generated);
            }
          } else if (p.type === 'scene_state' && p.state && typeof p.state === 'object') {
            const st = p.state as SceneStateLedger;
            setSceneState(st);
            if (typeof p.beat_index === 'number') {
              setBeatSceneStates((prev) => ({ ...prev, [p.beat_index - 1]: st }));
            }
          } else if (p.type === 'beat_done' && typeof p.beat_index === 'number') {
            const idx0 = p.beat_index - 1;
            setBeatTexts((prev) => ({ ...prev, [idx0]: String(p.content || '') }));
            if (typeof p.de_ai_score === 'number') {
              setBeatScores((prev) => ({ ...prev, [idx0]: p.de_ai_score }));
            }
            if (p.style_metrics && typeof p.style_metrics === 'object') {
              setBeatStyleMetrics((prev) => ({ ...prev, [idx0]: p.style_metrics as StyleMetricsSnapshot }));
            }
          } else if (p.type === 'done') {
            const finalText = typeof p.content === 'string' && p.content ? p.content : generated;
            if (typeof p.content === 'string' && p.content) {
              if (mode === 'partial_rewrite') {
                setDraftText(beforeSel + p.content + afterSel);
              } else if (mode === 'beat_sheet') {
                generated = p.content;
                setChapterOutline(p.content);
              } else {
                setDraftText(prefix + p.content);
              }
            }
            const cleanDoneChars = finalText.replace(/\s+/g, '').length;
            const fin = speedTracker.finish(cleanDoneChars);
            setLiveSpeed(fin);
            // P0 字数闭环：后端回写剔除空白后的实测字数与目标字数，供状态栏展示偏差与生成速度。
            const actChars = typeof p.actual_chars === 'number' ? p.actual_chars : cleanDoneChars;
            const tgtWords = typeof p.target_words === 'number' ? p.target_words : targetWords;
            setLastGenerationStats({
              actual_chars: actChars,
              target_words: tgtWords,
              elapsed_sec: fin.elapsedSec,
              chars_per_sec: fin.avgCharsPerSec,
              est_tok_per_sec: fin.estTokPerSec,
            });
            if (Array.isArray(p.beat_texts)) {
              const map: Record<number, string> = {};
              p.beat_texts.forEach((t: string, i: number) => {
                map[i] = t;
              });
              setBeatTexts(map);
            }
            if (Array.isArray(p.triggered_entities)) {
              setTriggeredEntities(p.triggered_entities);
            }
          } else if (p.type === 'error') {
            throw new Error(p.detail || '生成失败');
          }
        }
      }
      if (mode === 'beat_sheet' && generated.trim()) {
        if (activeChapterId) setChapters((prev) => prev.map((c) => (c.id === activeChapterId ? { ...c, outline: generated } : c)));
        if (project?.id) {
          try {
            invalidateProjectCache(project.id);
            const freshProj = await api.getProject(project.id);
            if (Array.isArray(freshProj.chapters)) {
              setChapters(freshProj.chapters);
              const freshCh = activeChapterId ? freshProj.chapters.find((c) => c.id === activeChapterId) : undefined;
              if (freshCh && typeof freshCh.outline === 'string' && freshCh.outline.trim()) setChapterOutline(freshCh.outline);
            }
          } catch {}
        }
      }
      showToast(
        mode === 'beat_sheet'
          ? '节拍骨架已替换并保存到左侧章纲框！'
          : mode === 'director_craft'
            ? '导演分拍精写完成！不满意的单个分拍可直接点「重Roll」原地重写'
            : '生成完成！可点击「完成闭环审计」检查 AI 味与吃书'
      );
    } catch (err) {
      if ((err as Error).name !== 'AbortError') {
        showToast(`生成失败：${(err as Error).message}`);
      }
    } finally {
      window.clearInterval(speedTicker);
      abortRef.current = null;
      setActiveBeatIdx(null);
      setGenerating(false);
    }
  };

  const activePoisonRules = useMemo(() => {
    const wb = project?.world_bible || '';
    const m = wb.match(/##\s*【市场读者毒点避坑红线】([\s\S]*?)(?=\n##\s+|$)/);
    if (!m) return [] as string[];
    return m[1]
      .split('\n')
      .map((ln) => ln.trim())
      .filter((ln) => /^\d+\.\s+/.test(ln))
      .map((ln) => ln.replace(/^\d+\.\s+/, '').replace(/\*\*/g, '').split('：')[0].trim())
      .filter(Boolean);
  }, [project?.world_bible]);

  const handleDeAiCheck = async () => {
    if (!draftText.trim()) return;
    const [report, comp] = await Promise.all([
      api.checkDeAi(draftText),
      proApi.checkCompliance(draftText, complianceEnabled, project?.id),
    ]);
    setDeAiReport(report);
    setComplianceReport(comp.skipped ? null : comp);
    setCloseLoopReport(null);
  };

  const handleGenerateScene = async (sc: ChapterScene) => {
    if (!project || !activeChapterId) return;
    setGeneratingSceneId(sc.id);
    let sceneText = '';
    try {
      await streamSSE(
        '/api/writer/generate',
        {
          project_id: project.id,
          chapter_id: activeChapterId,
          mode: 'expand_outline',
          platform_style: platformStyle,
          reference_focus: referenceFocus,
          instruction: `【原子场景 #${sc.scene_order}：${sc.title}】POV视角：${sc.pov}；地点：${sc.location}；本幕核心冲突：${sc.conflict}`,
          draft_text: draftText,
          chapter_outline: sc.conflict,
          reference_chunk_ids: basket.map((b) => b.id),
          formula_ids: selectedFormulaIds,
          target_words: sc.target_words,
          include_world_bible: includeWorldBible,
          include_characters: includeCharacters,
          include_style_fingerprint: includeStyleFingerprint,
          style_scene: styleScene,
          include_prev_memory: includePrevMemory,
          include_lorebook: includeLorebook,
        },
        (token) => {
          sceneText += token;
          setScenes((prev) => prev.map((x) => (x.id === sc.id ? { ...x, content: sceneText } : x)));
        },
        (fullText) => {
          if (fullText) {
            sceneText = fullText;
            setScenes((prev) => prev.map((x) => (x.id === sc.id ? { ...x, content: sceneText } : x)));
          }
        }
      );
      await sceneApi.updateScene(project.id, activeChapterId, sc.id, { content: sceneText });
      showToast(`场景 #${sc.scene_order} 生成并保存完成！`);
    } catch (err) {
      showToast(`场景生成失败：${(err as Error).message}`);
    } finally {
      setGeneratingSceneId(null);
    }
  };

  const handleDeAiRewrite = async () => {
    if (!draftText.trim()) return;
    const controller = new AbortController();
    abortRef.current = controller;
    setGenerating(true);
    const summary = deAiReport
      ? [
          ...deAiReport.blacklist_hits.map((h) => `第${h.line}行命中"${h.match}": ${h.tip}`),
          ...(deAiReport.psych_tell_hits || []).map((ph) => `第${ph.line}行心理直述"${ph.match}": ${ph.tip}`),
          ...(deAiReport.structural_warnings || []).map((sw) => `结构隐患: ${sw}`),
          ...deAiReport.long_paragraphs.map((p) => `第${p.line}行段落过长(${p.length}字)`),
          ...deAiReport.ending_warnings.map((w) => `章尾升华套话: ${w}`),
        ].join('\n')
      : '';
    let rewritten = '';
    try {
      await streamSSE(
        '/api/writer/de-ai-rewrite',
        { text: draftText, issues_summary: summary },
        (token) => {
          rewritten += token;
          setDraftText(rewritten);
        },
        undefined,
        controller.signal
      );
      setDeAiReport(null);
      showToast('去 AI 味终审改写完成！');
    } catch (err) {
      if ((err as Error).name !== 'AbortError') {
        showToast(`改写失败：${(err as Error).message}`);
      }
    } finally {
      abortRef.current = null;
      setGenerating(false);
    }
  };

  const cleanCharCount = useMemo(() => draftText.replace(/\s+/g, '').length, [draftText]);
  const actualCharDeviationPct = lastGenerationStats
    ? Math.round(
        ((lastGenerationStats.actual_chars - lastGenerationStats.target_words) /
          Math.max(1, lastGenerationStats.target_words)) * 100
      )
    : null;
  const actualCharDeviationLabel =
    actualCharDeviationPct === null ? '' : `${actualCharDeviationPct > 0 ? '+' : ''}${actualCharDeviationPct}%`;
  const paragraphCount = useMemo(
    () => draftText.split(/\n+/).filter((line) => line.trim().length > 0).length,
    [draftText]
  );
  const readingMinutes = Math.max(1, Math.round(cleanCharCount / 450));
  const sessionDelta = Math.max(0, cleanCharCount - (sessionStartChars ?? cleanCharCount));
  const elapsedHours = Math.max(1 / 60, (Date.now() - sessionStartTime) / 3600000);
  const typingSpeed = Math.round(sessionDelta / elapsedHours);
  const isDirty =
    chapterTitle !== savedSnapshot.title ||
    chapterOutline !== savedSnapshot.outline ||
    draftText !== savedSnapshot.content;

  // Warn before accidental browser close/refresh when unsaved changes exist
  useEffect(() => {
    if (!isDirty) return;
    const onBeforeUnload = (e: BeforeUnloadEvent) => {
      e.preventDefault();
      e.returnValue = '';
    };
    window.addEventListener('beforeunload', onBeforeUnload);
    return () => window.removeEventListener('beforeunload', onBeforeUnload);
  }, [isDirty]);

  // Silent debounced auto-save (4s after typing stops)
  useEffect(() => {
    if (!autoSaveEnabled || !isDirty || loadingProject || hydratedChapterIdRef.current !== activeChapterId || generating || saving || !project || !activeChapterId) return;
    const timer = setTimeout(() => {
      saveChapterInternal()
        .then(() => {
          try {
            localStorage.removeItem(`moshu_draft_${activeChapterId}`);
          } catch {}
        })
        .catch(() => {});
    }, 4000);
    return () => clearTimeout(timer);
  }, [autoSaveEnabled, isDirty, generating, saving, project, activeChapterId, chapterTitle, chapterOutline, draftText]);
  const currentChapterIndex = chapters.findIndex((c) => c.id === activeChapterId);
  const currentChapter = currentChapterIndex >= 0 ? chapters[currentChapterIndex] : null;
  const activeRagFilterCount =
    (filterBookId ? 1 : 0) +
    (styleFilter !== 'all' ? 1 : 0) +
    filterTags.length +
    (searchDimension !== 'all' ? 1 : 0);
  const activeContextCount = [
    includeLorebook,
    includePrevMemory,
    includeStyleFingerprint,
    includeWorldBible,
    includeCharacters,
  ].filter(Boolean).length;

  return (
    <>
    <ResizableThreeColumns
      storageKey="moshu_writer_widths"
      hideSides={zenMode}
      left={
      <div className="h-full border-r border-slate-800 bg-slate-900/60 flex flex-col overflow-hidden">
        <div className="p-3.5 border-b border-slate-800 space-y-3">
          <div className="space-y-1.5">
            <div className="flex items-center justify-between text-[11px] font-medium text-slate-500">
              <span>作品与章节</span>
              {project && (
                <div className="flex items-center gap-0.5">
                  <button
                    type="button"
                    disabled={currentChapterIndex <= 0}
                    onClick={() => {
                      if (currentChapterIndex > 0) {
                        handleSelectChapterId(chapters[currentChapterIndex - 1].id);
                      }
                    }}
                    title="上一章"
                    className="p-1 rounded hover:bg-slate-800 text-slate-400 hover:text-slate-100 disabled:opacity-30 cursor-pointer"
                  >
                    <ChevronLeft className="w-3.5 h-3.5" />
                  </button>
                  <button
                    type="button"
                    disabled={currentChapterIndex < 0 || currentChapterIndex >= chapters.length - 1}
                    onClick={() => {
                      if (currentChapterIndex >= 0 && currentChapterIndex < chapters.length - 1) {
                        handleSelectChapterId(chapters[currentChapterIndex + 1].id);
                      }
                    }}
                    title="下一章"
                    className="p-1 rounded hover:bg-slate-800 text-slate-400 hover:text-slate-100 disabled:opacity-30 cursor-pointer"
                  >
                    <ChevronRight className="w-3.5 h-3.5" />
                  </button>
                  <button
                    type="button"
                    onClick={handleCreateNewChapter}
                    title="新建下一章"
                    className="ml-1 inline-flex items-center gap-0.5 rounded-md border border-slate-800 bg-slate-950 px-1.5 py-0.5 text-[11px] text-slate-300 hover:text-slate-100 hover:border-slate-700 cursor-pointer"
                  >
                    <Plus className="w-3 h-3" />
                    新章
                  </button>
                  <button
                    type="button"
                    disabled={batchPlanning || generating}
                    onClick={() => handleBatchPlanOutlines(5)}
                    title="基于卷级记忆与未回收伏笔，连续规划下 5 章连贯章纲与张力曲线并入库"
                    className="ml-1 inline-flex items-center gap-0.5 rounded-md border border-slate-800 bg-slate-950 px-1.5 py-0.5 text-[11px] text-amber-300 hover:text-amber-200 hover:border-amber-500/40 disabled:opacity-40 cursor-pointer"
                  >
                    {batchPlanning ? <Loader2 className="w-3 h-3 animate-spin" /> : <Layers className="w-3 h-3" />}
                    {batchPlanning ? '规划中' : '连规5章'}
                  </button>
                </div>
              )}
            </div>
            <div className="grid grid-cols-2 gap-1.5">
              <select
                value={project?.id ?? ''}
                onChange={(e) => onSelectProject(e.target.value ? Number(e.target.value) : null)}
                className="rounded-lg border border-slate-800 bg-slate-950 px-2.5 py-1.5 text-xs text-slate-100"
              >
                <option value="">（无绑定项目）</option>
                {projects.map((p) => (
                  <option key={p.id} value={p.id}>
                    《{p.title}》
                  </option>
                ))}
              </select>
              <select
                value={activeChapterId ?? ''}
                onChange={(e) => e.target.value && handleSelectChapterId(Number(e.target.value))}
                className="rounded-lg border border-slate-800 bg-slate-950 px-2.5 py-1.5 text-xs text-slate-100"
              >
                <option value="">新建/未选章节</option>
                {chapters.map((c) => (
                  <option key={c.id} value={c.id}>
                    第{c.chapter_num}章 {c.title}
                  </option>
                ))}
              </select>
            </div>
            {project && (
              <div className="grid grid-cols-2 gap-1.5">
                <input
                  type="text"
                  value={storyDay}
                  onChange={(e) => setStoryDay(e.target.value)}
                  placeholder="书内时间(如 第3天夜)"
                  className="rounded-lg border border-slate-800/80 bg-slate-950 px-2 py-1 text-[11px] text-slate-200 placeholder:text-slate-600"
                />
                <input
                  type="text"
                  value={storyLocation}
                  onChange={(e) => setStoryLocation(e.target.value)}
                  placeholder="本章坐标(如 万宝楼)"
                  className="rounded-lg border border-slate-800/80 bg-slate-950 px-2 py-1 text-[11px] text-slate-200 placeholder:text-slate-600"
                />
              </div>
            )}
          </div>

          <div className="space-y-1.5">
            <div className="flex items-center justify-between text-[11px] text-slate-500 px-0.5">
              <span className="font-medium">本章细纲 · 节拍骨架</span>
              <button
                type="button"
                onClick={() => {
                  const next = outlineHeight >= 260 ? 150 : 280;
                  setOutlineHeight(next);
                  localStorage.setItem('moshu:outlineHeight', String(next));
                }}
                className="text-slate-400 hover:text-slate-100 transition cursor-pointer"
              >
                {outlineHeight >= 260 ? '收起' : '展开'}
              </button>
            </div>
            <textarea
              value={chapterOutline}
              onChange={(e) => setChapterOutline(e.target.value)}
              style={{ height: outlineHeight }}
              placeholder="输入本章细纲或冲突目标（也可在右侧选择「先出节拍骨架」自动生成）..."
              className="w-full rounded-lg border border-slate-800 bg-slate-950 p-2.5 text-xs text-slate-200 placeholder:text-slate-500 leading-relaxed resize-none"
            />
            <div
              onMouseDown={(e) => {
                e.preventDefault();
                const startY = e.clientY;
                const startH = outlineHeight;
                let latest = startH;
                const onMove = (ev: MouseEvent) => {
                  latest = Math.max(80, Math.min(480, startH + (ev.clientY - startY)));
                  setOutlineHeight(latest);
                };
                const onUp = () => {
                  localStorage.setItem('moshu:outlineHeight', String(latest));
                  window.removeEventListener('mousemove', onMove);
                  window.removeEventListener('mouseup', onUp);
                };
                window.addEventListener('mousemove', onMove);
                window.addEventListener('mouseup', onUp);
              }}
              title="上下拖拽调整章纲高度"
              className="h-2 w-full cursor-row-resize flex items-center justify-center group"
            >
              <div className="w-10 h-0.5 rounded-full bg-slate-800 group-hover:bg-slate-500 transition" />
            </div>
          </div>
        </div>

        {/* RAG & Self-Book Search Controls */}
        <div className="p-3.5 border-b border-slate-800 space-y-2.5 bg-slate-900">
          <div className="flex items-center justify-between gap-2">
            <div className="inline-flex rounded-lg border border-slate-800 bg-slate-950 p-0.5 text-[11px]">
              <button
                type="button"
                onClick={() => setLeftSearchMode('rag')}
                data-tip={"外库参考检索\n从已导入的参考小说书库中搜动作、打斗、对话等高质感切片，勾选后加入右侧素材篮供 AI 借鉴节奏。"}
                className={`rounded-md px-2 py-0.5 transition cursor-pointer ${
                  leftSearchMode === 'rag' ? 'bg-slate-100 text-slate-950 font-semibold' : 'text-slate-400 hover:text-slate-100'
                }`}
              >
                外库参考
              </button>
              <button
                type="button"
                onClick={() => setLeftSearchMode('self')}
                className={`rounded-md px-2 py-0.5 transition cursor-pointer ${
                  leftSearchMode === 'self' ? 'bg-slate-100 text-slate-950 font-semibold' : 'text-slate-400 hover:text-slate-100'
                }`}
                data-tip={"本书前文检索 (Self-Book RAG)\n仅在本书当前章之前的已写正文中检索人名、道具、伏笔原文，防止写着写着忘设定。"}
              >
                本书前文
              </button>
            </div>
            <div className="flex items-center gap-2">
              <button
                type="button"
                onClick={() =>
                  leftSearchMode === 'self' ? handleSearchSelfBook(chapterOutline) : handleSearchRag(chapterOutline)
                }
                disabled={!chapterOutline.trim() || (leftSearchMode === 'self' && !project)}
                data-tip={"按当前章纲一键检索\n用上方「本章细纲」作为查询词，自动匹配最相关的参考切片或前文伏笔。"}
                className="text-[11px] text-slate-400 hover:text-slate-100 disabled:opacity-35 transition cursor-pointer"
              >
                按章纲
              </button>
              <span className="text-slate-800">|</span>
              <button
                type="button"
                onClick={() =>
                  leftSearchMode === 'self'
                    ? handleSearchSelfBook(draftText.slice(-300))
                    : handleSearchRag(draftText.slice(-300))
                }
                disabled={!draftText.trim() || (leftSearchMode === 'self' && !project)}
                data-tip={"按正文末尾一键检索\n取当前草稿最后 300 字作为查询词，快速找衔接下一段可用的参考写法或前文细节。"}
                className="text-[11px] text-slate-400 hover:text-slate-100 disabled:opacity-35 transition cursor-pointer"
              >
                按末尾
              </button>
            </div>
          </div>

          {leftSearchMode === 'self' ? (
            <div className="flex gap-1.5">
              <input
                type="text"
                value={selfQuery}
                onChange={(e) => setSelfQuery(e.target.value)}
                onKeyDown={(e) => e.key === 'Enter' && handleSearchSelfBook()}
                placeholder="搜本书前文人名、宝物、誓言或伏笔原文..."
                className="flex-1 min-w-0 rounded-lg border border-slate-800 bg-slate-950 px-2.5 py-1.5 text-xs text-slate-100 placeholder:text-slate-500"
              />
              <button
                type="button"
                onClick={() => handleSearchSelfBook()}
                disabled={selfSearching || !project}
                className="rounded-lg bg-slate-100 px-2.5 py-1.5 text-xs font-medium text-slate-950 hover:opacity-90 disabled:opacity-40 transition cursor-pointer"
              >
                {selfSearching ? <Loader2 className="w-3.5 h-3.5 animate-spin" /> : <Search className="w-3.5 h-3.5" />}
              </button>
            </div>
          ) : (
          <div className="flex gap-1.5">
            <input
              type="text"
              value={ragQuery}
              onChange={(e) => setRagQuery(e.target.value)}
              onKeyDown={(e) => e.key === 'Enter' && handleSearchRag()}
              placeholder="搜动作、场景或桥段参考..."
              className="flex-1 min-w-0 rounded-lg border border-slate-800 bg-slate-950 px-2.5 py-1.5 text-xs text-slate-100 placeholder:text-slate-500"
            />
            <button
              type="button"
              onClick={() => setRagFiltersOpen((v) => !v)}
              title="展开/收起多维筛选"
              className={`inline-flex items-center gap-1 rounded-lg border px-2 py-1.5 text-[11px] transition cursor-pointer ${
                ragFiltersOpen || activeRagFilterCount > 0
                  ? 'border-slate-700 bg-slate-800 text-slate-100 font-medium'
                  : 'border-slate-800 bg-slate-950 text-slate-400 hover:text-slate-100'
              }`}
            >
              <SlidersHorizontal className="w-3 h-3" />
              {activeRagFilterCount > 0 && <span>{activeRagFilterCount}</span>}
            </button>
            <button
              type="button"
              onClick={() => handleSearchRag()}
              disabled={searching}
              title="执行检索"
              className="rounded-lg bg-slate-100 px-2.5 py-1.5 text-xs font-medium text-slate-950 hover:opacity-90 transition cursor-pointer"
            >
              {searching ? <Loader2 className="w-3.5 h-3.5 animate-spin" /> : <Search className="w-3.5 h-3.5" />}
            </button>
          </div>
          )}

          {ragFiltersOpen && (
            <div className="rounded-lg border border-slate-800 bg-slate-950/70 p-2.5 space-y-2">
              <div className="grid grid-cols-2 gap-1.5">
                <select
                  value={filterBookId}
                  onChange={(e) => setFilterBookId(e.target.value)}
                  className="rounded-md border border-slate-800 bg-slate-900 px-2 py-1 text-[11px] text-slate-300"
                >
                  <option value="">全部参考书</option>
                  {books.map((b) => (
                    <option key={b.id} value={b.id}>
                      {b.title}
                    </option>
                  ))}
                </select>
                <select
                  value={styleFilter}
                  onChange={(e) => setStyleFilter(e.target.value as typeof styleFilter)}
                  className="rounded-md border border-slate-800 bg-slate-900 px-2 py-1 text-[11px] text-slate-300"
                >
                  <option value="all">全部节奏</option>
                  <option value="fast_pacing">短句快节奏</option>
                  <option value="high_dialogue">高对话</option>
                  <option value="high_action">强动作</option>
                </select>
              </div>

              {tags.length > 0 && (
                <div className="flex flex-wrap gap-1">
                  {tags.map((t) => (
                    <button
                      key={t}
                      type="button"
                      onClick={() =>
                        setFilterTags((prev) =>
                          prev.includes(t) ? prev.filter((x) => x !== t) : [...prev, t]
                        )
                      }
                      className={`rounded-md px-1.5 py-0.5 text-[10px] border transition cursor-pointer ${
                        filterTags.includes(t)
                          ? 'border-slate-100 bg-slate-100 text-slate-950 font-medium'
                          : 'border-slate-800 bg-slate-900 text-slate-400 hover:text-slate-200'
                      }`}
                    >
                      {t}
                    </button>
                  ))}
                </div>
              )}

              <div className="flex flex-wrap items-center gap-1 pt-1 border-t border-slate-800/80">
                <span className="text-[10px] text-slate-500 mr-0.5">维度:</span>
                {[
                  ['all', '全部'],
                  ['characters', '人物'],
                  ['scene', '场景'],
                  ['action', '打斗'],
                  ['emotion', '情绪'],
                  ['expression', '微表情'],
                  ['plot', '情节'],
                  ['items', '物品'],
                  ['dialogue_style', '台词'],
                  ['sensory', '感官'],
                  ['technique', '技法'],
                ].map(([k, label]) => (
                  <button
                    key={k}
                    type="button"
                    onClick={() => setSearchDimension(k)}
                    className={`rounded-md px-1.5 py-0.5 text-[10px] border transition cursor-pointer ${
                      searchDimension === k
                        ? 'border-slate-100 bg-slate-100 text-slate-950 font-medium'
                        : 'border-slate-800 bg-slate-900 text-slate-400 hover:text-slate-200'
                    }`}
                  >
                    {label}
                  </button>
                ))}
              </div>

              {activeRagFilterCount > 0 && (
                <div className="flex justify-end">
                  <button
                    type="button"
                    onClick={() => {
                      setFilterBookId('');
                      setStyleFilter('all');
                      setFilterTags([]);
                      setSearchDimension('all');
                    }}
                    className="text-[10px] text-slate-400 hover:text-slate-100 underline cursor-pointer"
                  >
                    重置筛选
                  </button>
                </div>
              )}
            </div>
          )}
        </div>

        {/* Search Results (External RAG vs Self-Book RAG) */}
        <div className="flex-1 overflow-y-auto p-3.5 space-y-2.5">
          {leftSearchMode === 'self' ? (
            selfResults.length === 0 ? (
              <div className="text-center text-xs text-slate-500 py-10 px-4 leading-relaxed">
                输入关键词搜索本书已写历史章节原文（严格隔离于当前章之前），随时回溯早章伏笔与人物细节。
              </div>
            ) : (
              selfResults.map((sr) => (
                <div
                  key={sr.id}
                  className="rounded-xl border border-slate-800 bg-slate-900 hover:border-slate-700 p-3 space-y-1.5 transition"
                >
                  <div className="flex items-center justify-between gap-2">
                    <span className="text-[11px] font-semibold text-slate-200 truncate">
                      第{sr.chapter_num}章 · {sr.chapter_title}
                    </span>
                    <button
                      type="button"
                      onClick={() => handleSelectChapterId(sr.chapter_id)}
                      className="rounded-md border border-slate-800 bg-slate-950 px-2 py-0.5 text-[10px] text-slate-300 hover:border-slate-700 hover:text-slate-100 cursor-pointer shrink-0"
                    >
                      跳至该章
                    </button>
                  </div>
                  {sr.matched_terms.length > 0 && (
                    <div className="flex flex-wrap gap-1">
                      {sr.matched_terms.map((t) => (
                        <span key={t} className="rounded bg-slate-950 border border-slate-800 px-1.5 py-0.5 text-[10px] text-slate-400">
                          {t}
                        </span>
                      ))}
                    </div>
                  )}
                  <p className="text-[11px] text-slate-300 leading-relaxed whitespace-pre-wrap line-clamp-5">
                    {sr.content}
                  </p>
                </div>
              ))
            )
          ) : searchResults.length === 0 ? (
            <div className="text-center text-xs text-slate-500 py-10 px-4 leading-relaxed">
              输入关键词，或点击上方「按章纲 / 按草稿末尾」检索高质感参考片段。
            </div>
          ) : (
            searchResults.map((chunk) => {
              const selected = basket.some((b) => b.id === chunk.id);
              return (
                <div
                  key={chunk.id}
                  className={`rounded-xl border p-3 space-y-2 transition ${
                    selected
                      ? 'border-slate-400 bg-slate-900 shadow-xs'
                      : 'border-slate-800 bg-slate-900 hover:border-slate-700'
                  }`}
                >
                  <div className="flex items-center justify-between gap-1.5">
                    <span className="text-[11px] font-semibold text-slate-200 truncate">
                      《{chunk.book_title}》{chunk.chapter_title}
                    </span>
                    <div className="flex items-center gap-1 shrink-0">
                      <button
                        type="button"
                        onClick={() => handleExpandContext(chunk.id)}
                        title="查看前后上下文切片"
                        className="rounded-md border border-slate-800 bg-slate-950 p-1 text-slate-400 hover:text-slate-100 transition cursor-pointer"
                      >
                        <Expand className="w-3 h-3" />
                      </button>
                      <button
                        type="button"
                        onClick={() => toggleBasket(chunk)}
                        className={`inline-flex items-center gap-1 rounded-md px-2 py-0.5 text-[11px] font-medium transition cursor-pointer ${
                          selected
                            ? 'bg-slate-100 text-slate-950'
                            : 'border border-slate-800 bg-slate-950 text-slate-300 hover:text-slate-100 hover:border-slate-700'
                        }`}
                      >
                        {selected ? <Check className="w-3 h-3" /> : <Plus className="w-3 h-3" />}
                        {selected ? '已选' : '参考'}
                      </button>
                    </div>
                  </div>
                  {chunk.summary && (
                    <div className="text-[11px] text-slate-300 bg-slate-950 border border-slate-800/80 rounded-md px-2.5 py-1.5 leading-relaxed">
                      {chunk.summary}
                    </div>
                  )}
                  {(chunk.match_reasons?.length || (chunk.dimensions && Object.keys(chunk.dimensions).length > 0)) && (
                    <div className="flex flex-wrap gap-1">
                      {chunk.match_reasons?.map((r, i) => (
                        <span key={`mr-${i}`} className="text-[10px] text-slate-400 bg-slate-950 border border-slate-800 rounded px-1.5 py-0.5">
                          {r}
                        </span>
                      ))}
                      {chunk.dimensions &&
                        Object.entries(chunk.dimensions)
                          .slice(0, 3)
                          .map(([dk, dv]) => (
                            <span
                              key={dk}
                              className="text-[10px] text-slate-400 bg-slate-950 border border-slate-800 rounded px-1.5 py-0.5 truncate max-w-[165px]"
                              title={`${dk}: ${dv}`}
                            >
                              {dv}
                            </span>
                          ))}
                    </div>
                  )}
                  <p className="text-xs text-slate-300 line-clamp-5 leading-6 whitespace-pre-wrap">
                    {chunk.content}
                  </p>
                </div>
              );
            })
          )}
        </div>
      </div>
      }
      center={
      <div className="h-full flex flex-col overflow-hidden bg-slate-950 relative">
        {/* Top Utility Bar */}
        <div className="relative z-30 min-h-12 py-1.5 border-b border-slate-800 px-4 flex flex-wrap items-center justify-between gap-2 bg-slate-900/80 backdrop-blur-xs shrink-0">
          <div className="flex items-center gap-2 min-w-0 shrink">
            <span className="text-xs font-medium text-slate-400 truncate">
              {project ? `《${project.title}》` : '自由草稿'}
              {currentChapter ? ` · 第 ${currentChapter.chapter_num} 章` : ''}
            </span>
            <span
              className={`inline-flex items-center gap-1.5 rounded-full px-2 py-0.5 text-[11px] border whitespace-nowrap shrink-0 ${
                isDirty
                  ? 'border-amber-500/30 bg-amber-500/10 text-amber-300'
                  : 'border-slate-800 bg-slate-950 text-slate-500'
              }`}
            >
              <span className={`w-1.5 h-1.5 rounded-full ${isDirty ? 'bg-amber-400' : 'bg-emerald-500'}`} />
              {isDirty ? '未保存' : '已同步'}
            </span>
          </div>

          <div className="flex items-center gap-1.5 shrink-0">
            {/* Typography Popover */}
            <div className="relative">
              <button
                type="button"
                onClick={() => setTypographyOpen((v) => !v)}
                data-tip={"稿纸版式设置\n调整正文字体、字号及稿纸编辑区宽度（也可直接拖动稿纸左右边缘调宽）。"}
                className={`inline-flex items-center gap-1 rounded-lg border px-2 py-1.5 text-xs transition cursor-pointer ${
                  typographyOpen
                    ? 'border-slate-600 bg-slate-800 text-slate-100'
                    : 'border-slate-800 bg-slate-950 text-slate-300 hover:border-slate-700 hover:text-slate-100'
                }`}
              >
                <Type className="w-3.5 h-3.5" />
                <span className="hidden md:inline">版式</span>
              </button>
              {typographyOpen && (
                <div className="absolute right-0 mt-1.5 w-64 rounded-xl border border-slate-800 bg-slate-900 p-3 shadow-2xl z-30 space-y-3">
                  <div className="flex items-center justify-between">
                    <span className="text-[11px] font-semibold text-slate-300">稿纸字体、字号与栏宽</span>
                    <button
                      type="button"
                      onClick={() => setTypographyOpen(false)}
                      className="text-slate-400 hover:text-slate-100 cursor-pointer"
                    >
                      <X className="w-3.5 h-3.5" />
                    </button>
                  </div>
                  <div className="space-y-1">
                    <span className="text-[10px] text-slate-500">正文字体</span>
                    <div className="grid grid-cols-2 gap-1.5">
                      <button
                        type="button"
                        onClick={() => setEditorFont('serif')}
                        className={`rounded-lg border py-1.5 text-xs transition cursor-pointer ${
                          editorFont === 'serif'
                            ? 'border-slate-100 bg-slate-100 text-slate-950 font-semibold'
                            : 'border-slate-800 bg-slate-950 text-slate-400 hover:text-slate-100'
                        }`}
                      >
                        书卷宋体
                      </button>
                      <button
                        type="button"
                        onClick={() => setEditorFont('sans')}
                        className={`rounded-lg border py-1.5 text-xs transition cursor-pointer ${
                          editorFont === 'sans'
                            ? 'border-slate-100 bg-slate-100 text-slate-950 font-semibold'
                            : 'border-slate-800 bg-slate-950 text-slate-400 hover:text-slate-100'
                        }`}
                      >
                        现代无衬线
                      </button>
                    </div>
                  </div>
                  <div className="space-y-1">
                    <span className="text-[10px] text-slate-500">正文字号</span>
                    <div className="grid grid-cols-3 gap-1.5">
                      {(
                        [
                          [15, '紧凑'],
                          [16, '标准'],
                          [18, '大号'],
                        ] as const
                      ).map(([sz, label]) => (
                        <button
                          key={sz}
                          type="button"
                          onClick={() => setEditorFontSize(sz)}
                          className={`rounded-lg border py-1 text-xs transition cursor-pointer ${
                            editorFontSize === sz
                              ? 'border-slate-100 bg-slate-100 text-slate-950 font-semibold'
                              : 'border-slate-800 bg-slate-950 text-slate-400 hover:text-slate-100'
                          }`}
                        >
                          {label}
                        </button>
                      ))}
                    </div>
                  </div>
                  <div className="space-y-1.5">
                    <div className="flex items-center justify-between text-[10px]">
                      <span className="text-slate-500">稿纸正文宽度</span>
                      <span className="text-slate-300 tabular-nums">
                        {editorMaxWidth === 0 ? '铺满 100%' : `${editorMaxWidth}px`}
                      </span>
                    </div>
                    <div className="grid grid-cols-4 gap-1">
                      {(
                        [
                          [720, '紧凑'],
                          [960, '舒适'],
                          [1240, '宽屏'],
                          [0, '铺满'],
                        ] as const
                      ).map(([w, label]) => (
                        <button
                          key={w}
                          type="button"
                          onClick={() => handleChangeEditorMaxWidth(w)}
                          className={`rounded-lg border py-1 text-[11px] transition cursor-pointer ${
                            editorMaxWidth === w
                              ? 'border-slate-100 bg-slate-100 text-slate-950 font-semibold'
                              : 'border-slate-800 bg-slate-950 text-slate-400 hover:text-slate-100'
                          }`}
                        >
                          {label}
                        </button>
                      ))}
                    </div>
                    <input
                      type="range"
                      min={560}
                      max={1600}
                      step={40}
                      value={editorMaxWidth === 0 ? 1600 : editorMaxWidth}
                      onChange={(e) => {
                        const v = Number(e.target.value);
                        handleChangeEditorMaxWidth(v >= 1600 ? 0 : v);
                      }}
                      className="w-full accent-slate-100 cursor-pointer"
                    />
                  </div>
                </div>
              )}
            </div>

            <button
              type="button"
              onClick={() => setShowDialogueTheater(true)}
              className="inline-flex items-center gap-1 rounded-lg border border-slate-800 bg-slate-950 px-2.5 py-1.5 text-xs text-slate-300 hover:border-slate-700 hover:text-slate-100 transition cursor-pointer"
              data-tip={"小黑屋对话飙戏沙盒\n用法：选择 2~4 个角色并设定冲突与信息差，AI 按各角色口癖演练多轮对手戏，满意后一键插入正文。"}
            >
              <MessageSquareText className="w-3.5 h-3.5 opacity-80" />
              <span className="hidden lg:inline">飙戏</span>
            </button>

            <button
              type="button"
              onClick={() => setSlashOpen((v) => !v)}
              className={`inline-flex items-center gap-1 rounded-lg border px-2.5 py-1.5 text-xs transition cursor-pointer ${
                slashOpen
                  ? 'border-slate-600 bg-slate-800 text-slate-100'
                  : 'border-slate-800 bg-slate-950 text-slate-300 hover:border-slate-700 hover:text-slate-100'
              }`}
              data-tip={"光标处插入节拍 (Ctrl+/)\n用法：把光标放在正文任意位置，输入一句话动作/冲突指令，回车即在光标处无缝插入 150~350 字片段。"}
            >
              <Slash className="w-3.5 h-3.5 opacity-80" />
              <span>节拍</span>
            </button>

            {activePoisonRules.length > 0 && (
              <button
                type="button"
                onClick={handleDeAiCheck}
                data-tip={`市场读者毒点红线 (${activePoisonRules.length} 条)\n已注入世界观，生成与体检时自动避坑；点击立即扫描当前章节：\n${activePoisonRules.map((r, idx) => `${idx + 1}. ${r}`).join('\n')}`}
                className="hidden xl:inline-flex items-center gap-1 rounded-lg border border-amber-500/35 bg-amber-500/10 px-2 py-1.5 text-[11px] font-medium text-amber-400 hover:bg-amber-500/15 transition cursor-pointer"
              >
                <ShieldAlert className="w-3.5 h-3.5" />
                <span>毒点红线 · {activePoisonRules.length}条</span>
              </button>
            )}

            <button
              type="button"
              onClick={handleSaveChapter}
              disabled={saving}
              data-tip={"保存章节 (Ctrl+S)\n落盘至本地数据库并同步导出 Markdown；若开启「保存自动闭环」，还会后台更新摘要与记忆。"}
              className={`inline-flex items-center gap-1 rounded-lg border px-2.5 py-1.5 text-xs transition cursor-pointer ${
                isDirty
                  ? 'border-slate-600 bg-slate-900 text-slate-100 font-medium hover:border-slate-500'
                  : 'border-slate-800 bg-slate-950 text-slate-300 hover:border-slate-700 hover:text-slate-100'
              }`}
            >
              {saving ? <Loader2 className="w-3.5 h-3.5 animate-spin" /> : <Save className="w-3.5 h-3.5" />}
              <span>保存</span>
            </button>

            <button
              type="button"
              onClick={handleCloseLoop}
              disabled={closingLoop}
              data-tip={"写后闭环审计（推荐每章写完点一次）\n自动完成：保存本章 + 去AI体检 + 吃书/战力一致性审计 + 提炼本章记忆摘要 + 自动更新世界书实体、人物关系与主角硬账本。"}
              className="inline-flex items-center gap-1 rounded-lg bg-slate-100 px-3 py-1.5 text-xs font-medium text-slate-950 hover:opacity-90 disabled:opacity-50 transition cursor-pointer"
            >
              {closingLoop ? <Loader2 className="w-3.5 h-3.5 animate-spin" /> : <CheckCircle2 className="w-3.5 h-3.5" />}
              <span>闭环审计</span>
            </button>

            <button
              type="button"
              onClick={() => {
                setQuickSearchOpen((v) => !v);
              }}
              data-tip="检索（0 Token）：支持本章正文/细纲跳转与跨项目 SQLite 检索"
              className={`inline-flex items-center gap-1 rounded-lg border px-2 py-1.5 text-xs transition cursor-pointer ${
                quickSearchOpen
                  ? 'border-amber-500/50 bg-amber-500/15 text-amber-300'
                  : 'border-slate-800 bg-slate-950 text-slate-300 hover:border-slate-700 hover:text-slate-100'
              }`}
            >
              <Search className="w-3.5 h-3.5" />
              <span className="hidden lg:inline">检索</span>
            </button>

            <button
              type="button"
              onClick={() => setShowElementsPanel((v) => !v)}
              data-tip="本章要素（0 Token）：人物/地点/物品/事件匹配、冲突预警与衔接条"
              className={`inline-flex items-center gap-1 rounded-lg border px-2 py-1.5 text-xs transition cursor-pointer ${
                showElementsPanel
                  ? 'border-emerald-500/50 bg-emerald-500/15 text-emerald-300'
                  : 'border-slate-800 bg-slate-950 text-slate-300 hover:border-slate-700 hover:text-slate-100'
              }`}
            >
              <Bookmark className="w-3.5 h-3.5" />
              <span className="hidden lg:inline">要素</span>
            </button>

            <div className="relative">
              <button
                type="button"
                onClick={() => setMoreToolsOpen((v) => !v)}
                className="inline-flex items-center gap-1 rounded-lg border border-slate-800 bg-slate-950 px-2 py-1.5 text-xs text-slate-300 hover:border-slate-700 hover:text-slate-100 transition cursor-pointer"
                data-tip={"更多写作工具\n包含原子场景拆解、导演多智能体审稿精修、一键排版、历史版本快照与风控开关。"}
              >
                <MoreHorizontal className="w-3.5 h-3.5" />
                <span className="hidden lg:inline">工具与检测</span>
              </button>
              {moreToolsOpen && (
                <div
                  onMouseLeave={() => setMoreToolsOpen(false)}
                  className="absolute right-0 mt-1.5 w-48 rounded-xl border border-slate-800 bg-slate-900 p-1.5 shadow-2xl z-30 space-y-0.5"
                >
                  <button
                    type="button"
                    onClick={() => {
                      setMoreToolsOpen(false);
                      handleDeAiCheck();
                    }}
                    data-tip={"毒点与查杀体检\n瞬间查 AI 套壳词、五感直描、违禁词与毒点曲线"}
                    className="w-full flex items-center gap-2 rounded-lg px-2.5 py-1.5 text-xs text-slate-200 hover:bg-slate-800 cursor-pointer"
                  >
                    <ShieldCheck className="w-3.5 h-3.5 text-emerald-400" />
                    体检（去AI / 毒点）
                  </button>
                  <button
                    type="button"
                    onClick={() => {
                      setShowScenes((v) => !v);
                      setMoreToolsOpen(false);
                    }}
                    data-tip={"原子场景卡片\n把章纲拆成多个独立场景幕，支持逐幕生成后再一键拼合入主编辑器。"}
                    className="w-full flex items-center justify-between rounded-lg px-2.5 py-1.5 text-xs text-slate-200 hover:bg-slate-800 cursor-pointer"
                  >
                    <span className="inline-flex items-center gap-2">
                      <Film className="w-3.5 h-3.5 text-slate-400" />
                      原子场景 ({scenes.length})
                    </span>
                    {showScenes && <Check className="w-3.5 h-3.5 text-slate-100" />}
                  </button>
                  <button
                    type="button"
                    onClick={() => {
                      setMoreToolsOpen(false);
                      handleRunDirector();
                    }}
                    disabled={directorLoading}
                    data-tip={"导演多智能体审稿精修\n并发派出逻辑官、三人试读读者团与声纹官审计本章，自动给出局部 Diff 精修补丁供你逐条采纳。"}
                    className="w-full flex items-center gap-2 rounded-lg px-2.5 py-1.5 text-xs text-slate-200 hover:bg-slate-800 disabled:opacity-50 cursor-pointer"
                  >
                    {directorLoading ? <Loader2 className="w-3.5 h-3.5 animate-spin" /> : <Bot className="w-3.5 h-3.5 text-slate-400" />}
                    导演多智能体精修
                  </button>
                  <button
                    type="button"
                    onClick={() => {
                      setDraftText((prev) => formatWebnovelProse(prev));
                      showToast('已完成网文标准排版（段首缩进 + 空行/空格/符号/断行清理）');
                      setMoreToolsOpen(false);
                    }}
                    data-tip={"一键网文标准排版\n统一清洗多余空行、句中误插空格、装饰符号与半句误断行，并整理段落缩进，支持 Ctrl+Z 撤销。"}
                    className="w-full flex items-center gap-2 rounded-lg px-2.5 py-1.5 text-xs text-slate-200 hover:bg-slate-800 cursor-pointer"
                  >
                    <AlignLeft className="w-3.5 h-3.5 text-slate-400" />
                    一键标准排版
                  </button>
                  <button
                    type="button"
                    onClick={() => {
                      setAutoSaveEnabled((v) => !v);
                      setMoreToolsOpen(false);
                    }}
                    data-tip={"静默自动保存\n开启后停笔数秒自动保存至本地数据库，防止意外关闭丢稿。"}
                    className="w-full flex items-center justify-between rounded-lg px-2.5 py-1.5 text-xs text-slate-200 hover:bg-slate-800 cursor-pointer"
                  >
                    <span className="inline-flex items-center gap-2">
                      <Save className="w-3.5 h-3.5 text-slate-400" />
                      静默自动保存
                    </span>
                    <span className={`text-[10px] ${autoSaveEnabled ? 'text-emerald-400' : 'text-slate-500'}`}>
                      {autoSaveEnabled ? '开启' : '关闭'}
                    </span>
                  </button>
                  <button
                    type="button"
                    onClick={() => {
                      setComplianceEnabled((v) => !v);
                      setMoreToolsOpen(false);
                    }}
                    data-tip={"平台敏感词与毒点风控\n开启后体检与闭环审计将附带起点/番茄违禁词与读者避坑红线扫描。"}
                    className="w-full flex items-center justify-between rounded-lg px-2.5 py-1.5 text-xs text-slate-200 hover:bg-slate-800 cursor-pointer"
                  >
                    <span className="inline-flex items-center gap-2">
                      {complianceEnabled ? <ShieldAlert className="w-3.5 h-3.5 text-slate-400" /> : <EyeOff className="w-3.5 h-3.5 text-slate-500" />}
                      敏感词风控
                    </span>
                    <span className={`text-[10px] ${complianceEnabled ? 'text-emerald-400' : 'text-slate-500'}`}>
                      {complianceEnabled ? '开启' : '关闭'}
                    </span>
                  </button>
                  {project && activeChapterId && (
                    <button
                      type="button"
                      onClick={async () => {
                        setMoreToolsOpen(false);
                        const list = await api.listChapterVersions(project.id, activeChapterId);
                        setVersions(list);
                      }}
                      data-tip={"历史版本快照\n查看本章历次保存、AI 精修或云同步冲突前自动备份的历史版本，支持随时一键回滚。"}
                      className="w-full flex items-center gap-2 rounded-lg px-2.5 py-1.5 text-xs text-slate-200 hover:bg-slate-800 cursor-pointer"
                    >
                      <History className="w-3.5 h-3.5 text-slate-400" />
                      历史版本快照
                    </button>
                  )}
                  {project && activeChapterId && (
                    <>
                      <button
                        type="button"
                        onClick={() => {
                          setMoreToolsOpen(false);
                          void openHistoryDiff('content');
                        }}
                        data-tip="打开正文快照对比弹窗（统一/并排 Diff、手动存快照、一键恢复并自动备份）"
                        className="w-full flex items-center gap-2 rounded-lg px-2.5 py-1.5 text-xs text-slate-200 hover:bg-slate-800 cursor-pointer"
                      >
                        <History className="w-3.5 h-3.5 text-amber-400" />
                        正文历史对比
                      </button>
                      <button
                        type="button"
                        onClick={() => {
                          setMoreToolsOpen(false);
                          void openHistoryDiff('outline');
                        }}
                        data-tip="打开细纲快照对比弹窗（统一/并排 Diff、手动存快照、一键恢复并自动备份）"
                        className="w-full flex items-center gap-2 rounded-lg px-2.5 py-1.5 text-xs text-slate-200 hover:bg-slate-800 cursor-pointer"
                      >
                        <History className="w-3.5 h-3.5 text-sky-400" />
                        细纲历史对比
                      </button>
                    </>
                  )}
                  {directorReportHistory.length > 0 && (
                    <button
                      type="button"
                      onClick={() => {
                        setMoreToolsOpen(false);
                        try {
                          setActiveDirectorRepHistId(directorReportHistory[0].id);
                          setDirectorReport(JSON.parse(directorReportHistory[0].content) as DirectorReport);
                        } catch {}
                      }}
                      data-tip="打开本章已存档的历次导演多智能体审稿报告"
                      className="w-full flex items-center gap-2 rounded-lg px-2.5 py-1.5 text-xs text-slate-200 hover:bg-slate-800 cursor-pointer"
                    >
                      <Bot className="w-3.5 h-3.5 text-slate-400" />
                      审稿历史 ({directorReportHistory.length})
                    </button>
                  )}
                  {closeLoopHistory.length > 0 && (
                    <button
                      type="button"
                      onClick={() => {
                        setMoreToolsOpen(false);
                        try {
                          setActiveCloseLoopHistId(closeLoopHistory[0].id);
                          setCloseLoopReport(JSON.parse(closeLoopHistory[0].content) as CloseLoopReport);
                        } catch {}
                      }}
                      data-tip="查看本章已存档的历次写后闭环审计报告"
                      className="w-full flex items-center gap-2 rounded-lg px-2.5 py-1.5 text-xs text-slate-200 hover:bg-slate-800 cursor-pointer"
                    >
                      <CheckCircle2 className="w-3.5 h-3.5 text-slate-400" />
                      闭环历史 ({closeLoopHistory.length})
                    </button>
                  )}
                </div>
              )}
            </div>

            <button
              type="button"
              onClick={() => setZenMode((v) => !v)}
              className={`inline-flex items-center gap-1 rounded-lg border px-2.5 py-1.5 text-xs transition cursor-pointer ${
                zenMode
                  ? 'border-slate-100 bg-slate-100 text-slate-950 font-medium'
                  : 'border-slate-800 bg-slate-950 text-slate-300 hover:border-slate-700 hover:text-slate-100'
              }`}
              data-tip={"专注禅模式 (Alt+Z)\n隐藏左右辅助栏进入沉浸式码字界面，按 Esc 或 Alt+Z 随时退出。"}
            >
              {zenMode ? <Minimize2 className="w-3.5 h-3.5" /> : <Maximize2 className="w-3.5 h-3.5" />}
              <span className="hidden sm:inline">{zenMode ? '退出禅模式' : '禅模式'}</span>
            </button>
          </div>
        </div>

        {/* Atomic Scenes Strip */}
        {showScenes && project && activeChapterId && (
          <div className="border-b border-slate-800 bg-slate-900 p-3.5 space-y-2.5 max-h-56 overflow-y-auto shrink-0">
            <div className="flex items-center justify-between">
              <span className="text-xs font-semibold text-slate-200">原子场景卡片 ({scenes.length})</span>
              <div className="flex items-center gap-2">
                <button
                  type="button"
                  onClick={async () => {
                    setSplittingScenes(true);
                    try {
                      const list = await sceneApi.splitAi(project.id, activeChapterId);
                      setScenes(list);
                      showToast(`已将章纲拆解为 ${list.length} 个原子场景`);
                    } catch (err) {
                      showToast((err as Error).message);
                    } finally {
                      setSplittingScenes(false);
                    }
                  }}
                  disabled={splittingScenes}
                  className="rounded-lg bg-slate-100 px-2.5 py-1 text-[11px] font-medium text-slate-950 hover:opacity-90 disabled:opacity-50 cursor-pointer"
                >
                  {splittingScenes ? '拆解中...' : 'AI 拆解原子场景'}
                </button>
                <button
                  type="button"
                  onClick={async () => {
                    const nextOrder = scenes.length + 1;
                    const s = await sceneApi.createScene(project.id, activeChapterId, {
                      scene_order: nextOrder,
                      title: `场景 ${nextOrder}`,
                      pov: '主角',
                      target_words: 700,
                    });
                    setScenes((prev) => [...prev, s]);
                  }}
                  className="rounded-lg border border-slate-800 bg-slate-950 px-2 py-1 text-[11px] text-slate-300 hover:text-slate-100 cursor-pointer"
                >
                  + 加一幕
                </button>
                <button
                  type="button"
                  onClick={() => setShowScenes(false)}
                  className="text-slate-400 hover:text-slate-100 p-1 cursor-pointer"
                >
                  <X className="w-3.5 h-3.5" />
                </button>
              </div>
            </div>
            <div className="grid grid-cols-1 gap-2">
              {scenes.map((sc) => (
                <div key={sc.id} className="rounded-lg border border-slate-800 bg-slate-950 p-2.5 text-xs space-y-1.5">
                  <div className="flex items-center justify-between gap-2">
                    <span className="font-semibold text-slate-200">
                      #{sc.scene_order} {sc.title} · {sc.pov} · {sc.location || '未定地点'} ({sc.target_words}字)
                    </span>
                    <button
                      type="button"
                      onClick={() => handleGenerateScene(sc)}
                      disabled={generatingSceneId === sc.id}
                      className="rounded-md border border-slate-700 bg-slate-900 px-2 py-0.5 text-[10px] text-slate-200 hover:bg-slate-800 disabled:opacity-50 cursor-pointer"
                    >
                      {generatingSceneId === sc.id ? '生成中...' : '生成本幕'}
                    </button>
                  </div>
                  <p className="text-[11px] text-slate-400">{sc.conflict}</p>
                  <textarea
                    rows={2}
                    value={sc.content || ''}
                    onChange={(e) => {
                      const val = e.target.value;
                      setScenes((prev) => prev.map((x) => (x.id === sc.id ? { ...x, content: val } : x)));
                    }}
                    placeholder="本幕正文草稿..."
                    className="w-full rounded-md border border-slate-800 bg-slate-900 p-2 text-xs text-slate-200 resize-none"
                  />
                </div>
              ))}
            </div>
            {scenes.length > 0 && (
              <button
                type="button"
                onClick={async () => {
                  const ch = await proApi.assembleScenes(project.id, activeChapterId);
                  setDraftText(ch.content);
                  showToast('已将所有原子场景拼合入主编辑器');
                }}
                className="w-full rounded-lg border border-slate-700 bg-slate-950 py-1.5 text-xs font-medium text-slate-100 hover:bg-slate-800 cursor-pointer"
              >
                将以上所有场景拼合入主编辑器
              </button>
            )}
          </div>
        )}

        {/* / Slash Beat Quick Input */}
        {slashOpen && (
          <div className="border-b border-slate-800 bg-slate-900 px-4 py-2.5 flex items-center gap-2 shrink-0">
            <Slash className="w-3.5 h-3.5 text-slate-400 shrink-0" />
            <input
              autoFocus
              type="text"
              value={slashInput}
              onChange={(e) => setSlashInput(e.target.value)}
              onKeyDown={(e) => e.key === 'Enter' && handleSlashBeat()}
              placeholder="输入光标处节拍指令（如：加一段反派捏碎茶杯的动作与潜台词试探），回车即流式插入..."
              className="flex-1 bg-slate-950 border border-slate-800 rounded-lg px-3 py-1.5 text-xs text-slate-100 placeholder:text-slate-500"
            />
            <button
              type="button"
              onClick={handleSlashBeat}
              disabled={slashLoading}
              className="rounded-lg bg-slate-100 px-3 py-1.5 text-xs font-medium text-slate-950 hover:opacity-90 disabled:opacity-50 cursor-pointer"
            >
              {slashLoading ? '插入中...' : '插入节拍'}
            </button>
            <button
              type="button"
              onClick={() => setSlashOpen(false)}
              className="text-slate-400 hover:text-slate-100 p-1 cursor-pointer"
            >
              <X className="w-3.5 h-3.5" />
            </button>
          </div>
        )}

        {/* Inline AI Floating Toolbar when text is selected */}
        {selectionRange && (
          <div className="border-b border-slate-800 bg-slate-900 px-4 py-2 flex flex-wrap items-center justify-between gap-2 shrink-0">
            <span className="text-[11px] text-slate-400">
              已选中 <strong className="text-slate-100 font-semibold">{selectionRange.text.length}</strong> 字 · 局部精修：
            </span>
            <div className="flex flex-wrap items-center gap-1.5">
              {(
                [
                  ['expand_detail', '扩写物理细节', '把抽象概括扩写为具体动作、感官、呼吸与物件反馈，提升画面感。'],
                  ['add_reaction', '加配角反应', '在选中段落后补充旁观者/对手的错愕、误判与微动作反应链，放大爽点。'],
                  ['shorten_pace', '缩短提速', '删去冗余铺垫与水分，压缩为更紧凑利落的短句快节奏表达。'],
                  ['rewrite_variants', '生成双版对比', '同时输出两种不同风格改写版本，弹窗并排 Diff 对比后择优替换。'],
                  ['check_conflict', '查设定冲突', '对照本书世界观、人物卡与硬账本，排查选中片段是否存在吃书或 OOC。'],
                ] as const
              ).map(([act, label, tip]) => (
                <button
                  key={act}
                  type="button"
                  onClick={() => handleInlineAction(act)}
                  disabled={inlineLoading}
                  data-tip={tip}
                  className="rounded-md bg-slate-950 border border-slate-800 px-2.5 py-1 text-[11px] text-slate-200 hover:border-slate-600 hover:text-slate-100 transition disabled:opacity-50 cursor-pointer"
                >
                  {inlineLoading ? '处理中...' : label}
                </button>
              ))}
            </div>
          </div>
        )}

        {/* LocalStorage Disaster Recovery Banner */}
        {recoverableDraft && (
          <div className="border-b border-slate-800 bg-slate-900 px-4 py-2 flex flex-wrap items-center justify-between gap-2 shrink-0 text-xs">
            <span className="text-slate-300">
              检测到本地缓存的未同步草稿（约 {recoverableDraft.replace(/\s+/g, '').length} 字），是否恢复？
            </span>
            <div className="flex items-center gap-2">
              <button
                type="button"
                onClick={() => {
                  setDraftText(recoverableDraft);
                  setRecoverableDraft(null);
                  showToast('已从本地缓存恢复草稿，请按 Ctrl+S 保存');
                }}
                className="rounded-md bg-slate-100 px-2.5 py-1 text-[11px] font-semibold text-slate-950 hover:opacity-90 cursor-pointer"
              >
                一键恢复
              </button>
              <button
                type="button"
                onClick={() => {
                  setRecoverableDraft(null);
                  if (activeChapterId) {
                    try {
                      localStorage.removeItem(`moshu_draft_${activeChapterId}`);
                    } catch {}
                  }
                }}
                className="rounded-md border border-slate-800 bg-slate-950 px-2.5 py-1 text-[11px] text-slate-400 hover:text-slate-100 cursor-pointer"
              >
                忽略
              </button>
            </div>
          </div>
        )}

        {(isOutlineMissing || isStageCompletePrompt) && project && (
          <div className="mx-4 mt-3 rounded-xl border border-slate-700 bg-slate-900 px-3.5 py-2.5 flex flex-wrap items-center justify-between gap-2 text-xs">
            <div className="text-slate-200">
              {isOutlineMissing
                ? `第 ${activeChapterObj?.chapter_num ?? ''} 章尚无细纲：已暂停 AI 生成/续写/扩写（你仍可手动输入编辑正文）`
                : '本阶段正文已完成，后续章节细纲未生成'}
            </div>
            {onJumpToOutlines && (
              <button
                type="button"
                onClick={() => {
                  if (isOutlineMissing && activeChapterObj) {
                    onJumpToOutlines(project.id, { chapterNum: activeChapterObj.chapter_num, stageStart: currentOutlineStage?.startChapter, stageEnd: currentOutlineStage?.endChapter });
                  } else if (nextOutlineStage) {
                    onJumpToOutlines(project.id, { stageStart: nextOutlineStage.startChapter, stageEnd: nextOutlineStage.endChapter });
                  }
                }}
                className="shrink-0 rounded-lg bg-slate-100 px-3 py-1 text-[11px] font-semibold text-slate-950 hover:opacity-90 transition cursor-pointer"
              >
                {isOutlineMissing ? '前往 02 大纲章节生成细纲' : '前往下一阶段生成细纲'}
              </button>
            )}
          </div>
        )}

        {quickSearchOpen && (
          <div className="border-b border-slate-800 bg-slate-900/90 px-3 py-2 space-y-2 shrink-0">
            <div className="flex flex-wrap items-center gap-2">
              <div className="inline-flex rounded-lg border border-slate-700 overflow-hidden text-[11px] shrink-0">
                <button
                  type="button"
                  onClick={() => setQuickSearchTab('chapter')}
                  className={`px-2 py-1 cursor-pointer transition ${
                    quickSearchTab === 'chapter' ? 'bg-slate-700 text-slate-100' : 'bg-slate-950 text-slate-400 hover:text-slate-200'
                  }`}
                >
                  本章定位
                </button>
                <button
                  type="button"
                  onClick={() => setQuickSearchTab('project')}
                  className={`px-2 py-1 cursor-pointer transition ${
                    quickSearchTab === 'project' ? 'bg-slate-700 text-slate-100' : 'bg-slate-950 text-slate-400 hover:text-slate-200'
                  }`}
                >
                  跨项目检索
                </button>
              </div>
              <div className="relative flex-1 min-w-[180px]">
                <Search className="w-3.5 h-3.5 text-slate-500 absolute left-2.5 top-1/2 -translate-y-1/2" />
                <input
                  type="text"
                  value={quickSearchQuery}
                  onChange={(e) => {
                    setQuickSearchQuery(e.target.value);
                    setQuickSearchMatchIdx(0);
                  }}
                  onKeyDown={(e) => {
                    if (e.key === 'Enter') {
                      if (quickSearchTab === 'project') {
                        void runProjectSearch();
                      } else {
                        jumpToSearchMatch(e.shiftKey ? quickSearchMatchIdx - 1 : quickSearchMatchIdx + 1);
                      }
                    } else if (e.key === 'Escape') {
                      setQuickSearchOpen(false);
                    }
                  }}
                  placeholder={quickSearchTab === 'chapter' ? '在本章正文/细纲中查找关键词...' : '跨章节、设定资产与快照检索（0 Token）...'}
                  className="w-full rounded-lg border border-slate-700 bg-slate-950 pl-8 pr-2.5 py-1 text-xs text-slate-100 placeholder:text-slate-500 focus:outline-none focus:border-amber-500/60"
                />
              </div>
              {quickSearchTab === 'chapter' ? (
                <div className="flex items-center gap-1 text-[11px] text-slate-400 shrink-0">
                  <span className="tabular-nums min-w-[42px] text-center">
                    {chapterSearchMatches.length > 0 ? `${Math.min(quickSearchMatchIdx + 1, chapterSearchMatches.length)}/${chapterSearchMatches.length}` : '0/0'}
                  </span>
                  <button
                    type="button"
                    disabled={chapterSearchMatches.length === 0}
                    onClick={() => jumpToSearchMatch(quickSearchMatchIdx - 1)}
                    className="p-1 rounded border border-slate-700 hover:bg-slate-800 disabled:opacity-40 cursor-pointer"
                  >
                    <ChevronLeft className="w-3 h-3" />
                  </button>
                  <button
                    type="button"
                    disabled={chapterSearchMatches.length === 0}
                    onClick={() => jumpToSearchMatch(quickSearchMatchIdx + 1)}
                    className="p-1 rounded border border-slate-700 hover:bg-slate-800 disabled:opacity-40 cursor-pointer"
                  >
                    <ChevronRight className="w-3 h-3" />
                  </button>
                </div>
              ) : (
                <button
                  type="button"
                  disabled={projectSearchLoading}
                  onClick={() => void runProjectSearch()}
                  className="px-2.5 py-1 rounded-lg bg-amber-500/20 border border-amber-500/40 text-amber-200 text-[11px] hover:bg-amber-500/30 disabled:opacity-50 cursor-pointer shrink-0"
                >
                  {projectSearchLoading ? '检索中...' : '检索'}
                </button>
              )}
              <button
                type="button"
                onClick={() => setQuickSearchOpen(false)}
                className="p-1 rounded text-slate-500 hover:text-slate-200 cursor-pointer"
              >
                <X className="w-3.5 h-3.5" />
              </button>
            </div>
            {quickSearchTab === 'project' && projectSearchHits.length > 0 && (
              <div className="max-h-40 overflow-y-auto space-y-1 pt-1 border-t border-slate-800/80">
                {projectSearchHits.map((hit, idx) => (
                  <button
                    key={`${hit.source_type}-${hit.id}-${idx}`}
                    type="button"
                    onClick={() => {
                      if (hit.chapter_id && hit.chapter_id !== activeChapterId) {
                        handleSelectChapterId(hit.chapter_id);
                      }
                      setQuickSearchTab('chapter');
                    }}
                    className="w-full text-left px-2 py-1 rounded border border-slate-800 bg-slate-950/70 hover:border-amber-500/40 transition cursor-pointer"
                  >
                    <div className="flex items-center justify-between text-[10px] text-slate-400">
                      <span className="truncate font-medium text-amber-300">{hit.title}</span>
                      <span className="shrink-0 ml-2">{hit.source_type}</span>
                    </div>
                    <div className="text-[11px] text-slate-300 truncate">{hit.snippet}</div>
                  </button>
                ))}
              </div>
            )}
          </div>
        )}

        <div className="flex flex-1 min-h-0 overflow-hidden">
          <div className="flex-1 flex flex-col min-w-0 min-h-0 overflow-hidden">
        {/* V4.0 Novel IDE Editor (60-step Undo/Redo, Inline Highlights, Entity Inspector, Find/Replace, Ghost Text, Style Pin) */}
        <NovelIdeEditor
          editorRef={editorRef}
          projectId={project?.id ?? null}
          chapterId={activeChapterId}
          chapterTitle={chapterTitle}
          onChangeTitle={setChapterTitle}
          value={draftText}
          onChange={setDraftText}
          chapterOutline={chapterOutline}
          styleScene={styleScene}
          editorFont={editorFont}
          editorFontSize={editorFontSize}
          editorMaxWidth={editorMaxWidth}
          onChangeEditorMaxWidth={handleChangeEditorMaxWidth}
          generating={generating}
          entities={projectEntities}
          deAiReport={deAiReport}
          complianceReport={complianceReport}
          onSelectChange={handleEditorSelect}
          onSaveShortcut={handleSaveChapter}
          onToggleSlash={() => setSlashOpen((v) => !v)}
          onGenerateShortcut={() => handleGenerate()}
          onProjectReplaced={() => {
            if (project) {
              api.getProject(project.id).then((d) => {
                setProject(d);
                setChapters(d.chapters || []);
              }).catch(() => {});
              api.listEntities(project.id).then(setProjectEntities).catch(() => {});
            }
          }}
          onShowToast={showToast}
        />
          </div>
          {showElementsPanel && (
            <div className="w-72 shrink-0 min-h-0 overflow-hidden">
              <ChapterElementsPanel
                data={chapterElements}
                loading={elementsLoading}
                onRefresh={() => void loadChapterElements()}
                onJumpToTerm={jumpToTermInEditor}
                onClose={() => setShowElementsPanel(false)}
              />
            </div>
          )}
        </div>

        {/* Calm Bottom Writing Status Bar */}
        <div className="h-8 border-t border-slate-800/80 bg-slate-900/60 px-4 flex items-center justify-between text-[11px] text-slate-500 shrink-0 select-none">
          <div className="flex items-center gap-3">
            <span>{cleanCharCount.toLocaleString()} 字</span>
            <span>·</span>
            <span>{paragraphCount} 段</span>
            <span>·</span>
            <span>约 {readingMinutes} 分钟阅读</span>
            <span className="hidden sm:inline">·</span>
            <span className="hidden sm:inline" title="本次会话净增字数与平均时速">
              会话 +{sessionDelta} 字 ({typingSpeed} 字/h)
            </span>
            {generating && liveSpeed ? (
              <span
                className="inline-flex items-center gap-1 rounded bg-sky-500/15 border border-sky-500/30 px-1.5 py-0.5 text-[10.5px] font-medium text-sky-300 tabular-nums"
                title="AI 实时流式生成速度（字/秒 与 估算 token/秒）"
              >
                <Zap className="w-3 h-3 animate-pulse text-sky-400" />
                实时 {formatLiveSpeedBadge(liveSpeed)}
              </span>
            ) : (
              lastGenerationStats && (
                <span
                  className="hidden lg:inline tabular-nums"
                  title={`本次生成实测 ${lastGenerationStats.actual_chars} 字 / 目标 ${lastGenerationStats.target_words} 字 · 偏差 ${actualCharDeviationLabel}${lastGenerationStats.chars_per_sec ? ` · 均速 ${lastGenerationStats.chars_per_sec} 字/s` : ''}`}
                >
                  · 实测 {lastGenerationStats.actual_chars} 字 ({actualCharDeviationLabel})
                  {lastGenerationStats.chars_per_sec ? ` · 均速 ${lastGenerationStats.chars_per_sec} 字/s (≈${lastGenerationStats.est_tok_per_sec} tok/s)` : ''}
                </span>
              )
            )}
          </div>
          <div className="flex items-center gap-3">
            <div
              className="hidden md:flex items-center gap-2"
              title={`本章目标字数进度 (${cleanCharCount} / ${targetWords})${lastGenerationStats ? ` · 本次生成实测 ${lastGenerationStats.actual_chars} 字，偏差 ${actualCharDeviationLabel}` : ''}`}
            >
              <div className="w-20 h-1 rounded-full bg-slate-800 overflow-hidden">
                <div
                  className="h-full bg-slate-300 transition-all duration-300"
                  style={{ width: `${Math.min(100, Math.round((cleanCharCount / Math.max(1, targetWords)) * 100))}%` }}
                />
              </div>
              <span>{Math.min(100, Math.round((cleanCharCount / Math.max(1, targetWords)) * 100))}%</span>
            </div>
            {zenMode && (
              <button
                type="button"
                onClick={() => setZenMode(false)}
                className="text-slate-400 hover:text-slate-100 transition cursor-pointer"
              >
                按 Esc 退出禅模式
              </button>
            )}
          </div>
        </div>

        {/* Ambient RAG Silent Suggestion Pill */}
        {ambientSuggestions.length > 0 && !zenMode && (
          <div className="absolute bottom-11 right-4 z-20 max-w-xs rounded-xl border border-slate-800 bg-slate-900/95 backdrop-blur-xs p-3 shadow-xl space-y-2">
            <div className="flex items-center justify-between text-[11px] text-slate-400 font-medium">
              <span>伴随参考片段 ({ambientSuggestions.length})</span>
              <button
                type="button"
                onClick={() => setAmbientSuggestions([])}
                className="text-slate-500 hover:text-slate-100 cursor-pointer"
              >
                <X className="w-3.5 h-3.5" />
              </button>
            </div>
            {ambientSuggestions.map((s) => (
              <div key={s.id} className="text-[11px] text-slate-300 bg-slate-950 border border-slate-800/80 rounded-lg p-2 flex items-center justify-between gap-2">
                <span className="truncate">《{s.book_title}》{s.summary || s.content.slice(0, 28)}</span>
                <button
                  type="button"
                  onClick={() => {
                    if (!basket.some((b) => b.id === s.id)) setBasket((prev) => [...prev, s]);
                    showToast('已加入参考素材篮');
                  }}
                  className="shrink-0 rounded-md border border-slate-700 bg-slate-900 px-2 py-0.5 text-[10px] text-slate-200 hover:bg-slate-800 cursor-pointer"
                >
                  +参考
                </button>
              </div>
            ))}
          </div>
        )}

        {/* De-AI Report Panel */}
        {deAiReport && (
          <div style={{ height: bottomPanelHeight }} className="border-t border-slate-800 bg-slate-900/90 flex flex-col shrink-0">
            <div
              onMouseDown={startDragBottomPanelHeight}
              data-tip="上下拖拽调整体检报告面板高度"
              className="h-2 w-full cursor-row-resize flex items-center justify-center group shrink-0 border-b border-slate-800/50"
            >
              <div className="w-10 h-0.5 rounded-full bg-slate-700 group-hover:bg-slate-400 transition" />
            </div>
            <div className="flex-1 overflow-y-auto p-4 space-y-2.5">
            <div className="flex items-center justify-between">
              <div className="flex items-center gap-3">
                <span className="text-xs font-semibold text-slate-100">
                  去 AI 味体检得分：
                  <span className={deAiReport.score >= 85 ? 'text-emerald-400' : deAiReport.score >= 60 ? 'text-amber-400' : 'text-rose-400'}>
                    {deAiReport.score} 分
                  </span>
                </span>
                <span className="text-xs text-slate-400">
                  黑名单 {deAiReport.total_hit_count} 处 · 心理直述 {(deAiReport.psych_tell_hits || []).length} 处 · 超长段 {deAiReport.long_paragraphs.length} 处
                </span>
              </div>
              <div className="flex items-center gap-2">
                <button
                  onClick={handleDeAiRewrite}
                  disabled={generating}
                  className="inline-flex items-center gap-1 rounded-lg bg-emerald-500 px-2.5 py-1 text-xs font-semibold text-slate-950 hover:bg-emerald-400"
                >
                  <Wand2 className="w-3.5 h-3.5" />
                  一键去 AI 味终审改写
                </button>
                <button onClick={() => setDeAiReport(null)} className="text-xs text-slate-400 hover:text-slate-200">
                  关闭
                </button>
              </div>
            </div>
            {deAiReport.style_metrics && (
              <div className="flex flex-wrap items-center gap-2 text-[11px] text-slate-300 tabular-nums">
                <span className="rounded bg-slate-950 border border-slate-800 px-2 py-0.5">
                  均句长 {deAiReport.style_metrics.avg_sentence_len} 字 (波动 σ={deAiReport.style_metrics.sentence_len_std})
                </span>
                <span className="rounded bg-slate-950 border border-slate-800 px-2 py-0.5">
                  短段率 {Math.round(deAiReport.style_metrics.short_para_ratio * 100)}%
                </span>
                <span className="rounded bg-slate-950 border border-slate-800 px-2 py-0.5">
                  对话率 {Math.round(deAiReport.style_metrics.dialogue_ratio * 100)}%
                </span>
              </div>
            )}
            {deAiReport.structural_warnings && deAiReport.structural_warnings.length > 0 && (
              <div className="flex flex-wrap gap-1.5">
                {deAiReport.structural_warnings.map((sw, i) => (
                  <span
                    key={i}
                    className="rounded-md border border-amber-500/30 bg-amber-500/10 px-2.5 py-1 text-[11px] text-amber-300"
                  >
                    {sw}
                  </span>
                ))}
              </div>
            )}
            {deAiReport.ending_warnings.length > 0 && (
              <div className="flex items-center gap-2 text-xs text-rose-300 bg-rose-500/10 border border-rose-500/30 rounded-lg px-3 py-1.5">
                <AlertTriangle className="w-3.5 h-3.5 shrink-0" />
                <span>章尾疑似包含升华套话（{deAiReport.ending_warnings.join('、')}）</span>
              </div>
            )}
            <div className="grid grid-cols-1 md:grid-cols-2 gap-2">
              {deAiReport.blacklist_hits.map((h, i) => (
                <div key={`bl-${i}`} className="rounded-lg border border-slate-800 bg-slate-950/70 p-2 text-xs">
                  <div className="text-amber-400 font-medium">第 {h.line} 行命中「{h.match}」</div>
                  <div className="text-slate-400 mt-0.5">{h.tip}</div>
                </div>
              ))}
              {(deAiReport.psych_tell_hits || []).map((ph, i) => (
                <div key={`ps-${i}`} className="rounded-lg border border-slate-800 bg-slate-950/70 p-2 text-xs">
                  <div className="text-amber-400 font-medium">第 {ph.line} 行心理直述「{ph.match}」</div>
                  <div className="text-slate-400 mt-0.5">{ph.tip}</div>
                </div>
              ))}
            </div>
            {complianceReport && !complianceReport.passed && (
              <div className="space-y-1.5 pt-2 border-t border-slate-800">
                <div className="text-xs font-semibold text-rose-400">
                  平台违禁词 / 市场毒点红线风控预警（{complianceReport.hit_count} 处）：
                </div>
                {complianceReport.hits.map((ch, idx) => (
                  <div key={idx} className="rounded-lg border border-rose-500/30 bg-rose-500/10 p-2 text-xs">
                    <span className="text-rose-300 font-medium">第 {ch.line} 行 [{ch.category}] 「{ch.match}」</span>
                    <div className="text-slate-300 mt-0.5">{ch.tip}</div>
                  </div>
                ))}
              </div>
            )}
            </div>
          </div>
        )}

        {/* Closed-Loop Audit Panel */}
        {closeLoopReport && (
          <div style={{ height: bottomPanelHeight }} className="border-t border-emerald-500/40 bg-slate-900/95 flex flex-col shrink-0">
            <div
              onMouseDown={startDragBottomPanelHeight}
              data-tip="上下拖拽调整闭环审计面板高度"
              className="h-2 w-full cursor-row-resize flex items-center justify-center group shrink-0 border-b border-slate-800/50"
            >
              <div className="w-10 h-0.5 rounded-full bg-slate-700 group-hover:bg-slate-400 transition" />
            </div>
            <div className="flex-1 overflow-y-auto p-4 space-y-3">
            <div className="flex flex-wrap items-center justify-between gap-2">
              <span className="text-xs font-semibold text-emerald-400">
                写后闭环审计报告（去AI得分：{closeLoopReport.de_ai_report.score} 分）
              </span>
              <div className="flex items-center gap-2">
                {closeLoopHistory.length > 0 && (
                  <AiHistoryBar
                    compact
                    label="历史"
                    items={closeLoopHistory}
                    activeId={activeCloseLoopHistId}
                    onSelect={(item) => {
                      try {
                        setActiveCloseLoopHistId(item.id);
                        setCloseLoopReport(JSON.parse(item.content) as CloseLoopReport);
                      } catch {}
                    }}
                    onDelete={async (item) => {
                      try {
                        await aiHistoryApi.remove(item.id);
                        const next = closeLoopHistory.filter((x) => x.id !== item.id);
                        setCloseLoopHistory(next);
                        if (activeCloseLoopHistId === item.id) {
                          if (next.length > 0) {
                            setActiveCloseLoopHistId(next[0].id);
                            setCloseLoopReport(JSON.parse(next[0].content) as CloseLoopReport);
                          } else {
                            setActiveCloseLoopHistId(null);
                            setCloseLoopReport(null);
                          }
                        }
                      } catch {}
                    }}
                  />
                )}
                <button onClick={() => setCloseLoopReport(null)} className="text-xs text-slate-400 hover:text-slate-100 cursor-pointer">
                  收起
                </button>
              </div>
            </div>
            <div className="rounded-lg bg-slate-950/70 border border-slate-800 p-2.5 text-xs text-slate-300">
              <span className="text-sky-400 font-semibold">已存本章记忆卡：</span>
              {closeLoopReport.summary}
            </div>
            {closeLoopReport.consistency_issues.length > 0 && (
              <div className="space-y-1.5">
                <div className="flex items-center justify-between gap-2">
                  <div className="text-xs font-semibold text-rose-300">吃书/一致性排查：</div>
                  <button
                    onClick={handlePreviewAuditRepair}
                    disabled={repairingAudit}
                    className="px-2 py-1 rounded border border-emerald-500/40 bg-emerald-500/10 text-[11px] text-emerald-300 hover:bg-emerald-500/20 disabled:opacity-50 cursor-pointer"
                  >
                    {repairingAudit ? '生成中...' : '生成外科修补预览'}
                  </button>
                </div>
                {auditRepairPreview && (
                  <div className="rounded-lg border border-emerald-500/35 bg-slate-950/90 p-2.5 space-y-2 text-xs">
                    <div className="flex flex-wrap items-center justify-between gap-2">
                      <span className="text-emerald-300 font-medium">
                        命中 {auditRepairPreview.patches_applied}/{auditRepairPreview.patches_proposed} 处 · 原文保留率 {(auditRepairPreview.preservation_ratio * 100).toFixed(1)}%
                      </span>
                      <div className="flex items-center gap-1.5">
                        {!auditRepairPreview.applied_to_chapter && auditRepairPreview.patches_applied > 0 && (
                          <button
                            onClick={handleApplyAuditRepair}
                            disabled={repairingAudit}
                            className="px-2 py-0.5 rounded bg-emerald-600/80 text-white hover:bg-emerald-500 disabled:opacity-50 cursor-pointer"
                          >
                            应用修补到正文
                          </button>
                        )}
                        <button
                          onClick={() => setAuditRepairPreview(null)}
                          className="px-2 py-0.5 rounded border border-slate-700 text-slate-300 hover:bg-slate-800 cursor-pointer"
                        >
                          取消预览
                        </button>
                      </div>
                    </div>
                    {auditRepairPreview.applied_patches.map((pt, pidx) => {
                      const isCraft = pt.issue_type === 'craft' || pt.category === '去AI';
                      const typeLabel = isCraft ? '文笔' : '逻辑';
                      const catLabel = pt.category || '';
                      return (
                        <div key={pidx} className="rounded bg-slate-900/80 border border-slate-800 p-2 space-y-1">
                          <div className="flex flex-wrap items-center gap-1.5 text-[11px] text-slate-400">
                            <span className={`rounded px-1.5 py-0.5 text-[10px] font-medium border ${isCraft ? 'bg-amber-500/15 border-amber-500/30 text-amber-300' : 'bg-sky-500/15 border-sky-500/30 text-sky-300'}`}>
                              {typeLabel}
                            </span>
                            {catLabel && (
                              <span className="rounded px-1.5 py-0.5 text-[10px] bg-slate-800 border border-slate-700 text-slate-300">
                                {catLabel}
                              </span>
                            )}
                            <span>{pt.reason}</span>
                          </div>
                          <div className="text-rose-300 line-through">{pt.original_excerpt}</div>
                          <div className="text-emerald-300">{pt.revised_excerpt}</div>
                        </div>
                      );
                    })}
                  </div>
                )}
                {closeLoopReport.consistency_issues.map((c, idx) => (
                  <div key={idx} className="rounded bg-rose-500/10 border border-rose-500/30 p-2 text-xs">
                    <div className="text-rose-300 font-medium">[{c.severity}] {c.issue}</div>
                    <div className="text-slate-400 mt-0.5">建议：{c.suggestion}</div>
                  </div>
                ))}
              </div>
            )}
            {auditRepairHistory.length > 0 && (
              <div className="rounded-lg border border-emerald-500/25 bg-slate-950/60 p-2 space-y-1.5">
                <div className="flex items-center justify-between gap-2">
                  <span className="text-[11px] font-semibold text-emerald-300">修补历史 ({auditRepairHistory.length})</span>
                  <AiHistoryBar
                    compact
                    label="修补记录"
                    items={auditRepairHistory}
                    activeId={activeAuditRepairHistId}
                    onSelect={(item) => {
                      try {
                        const parsed = JSON.parse(item.content);
                        setActiveAuditRepairHistId(item.id);
                        setAuditRepairPreview({
                          patched_content: '',
                          applied_patches: Array.isArray(parsed?.applied_patches) ? parsed.applied_patches : [],
                          patches_proposed: Number(parsed?.patches_applied ?? 0) + Number(parsed?.skipped_count ?? 0),
                          patches_applied: Number(parsed?.patches_applied ?? 0),
                          skipped_count: Number(parsed?.skipped_count ?? 0),
                          preservation_ratio: Number(parsed?.preservation_ratio ?? 1),
                          applied_to_chapter: true,
                          source_issues_count: Number(parsed?.patches_applied ?? 0),
                        });
                      } catch {}
                    }}
                    onDelete={async (item) => {
                      try {
                        await aiHistoryApi.remove(item.id);
                        const next = auditRepairHistory.filter((x) => x.id !== item.id);
                        setAuditRepairHistory(next);
                        if (activeAuditRepairHistId === item.id) {
                          setActiveAuditRepairHistId(next.length > 0 ? next[0].id : null);
                        }
                      } catch {}
                    }}
                  />
                </div>
              </div>
            )}
            {closeLoopReport.ledger_updates && closeLoopReport.ledger_updates.length > 0 && (
              <div className="space-y-1.5">
                <div className="text-xs font-semibold text-emerald-300">
                  已自动同步主角硬账本变动（{closeLoopReport.ledger_updates.length} 项）：
                </div>
                <div className="grid grid-cols-1 md:grid-cols-2 gap-1.5">
                  {closeLoopReport.ledger_updates.map((lu, idx) => (
                    <div key={idx} className="rounded border border-emerald-500/25 bg-slate-950 p-2 text-xs">
                      <span className="text-emerald-300 font-medium">
                        [{lu.category}] {lu.item_name}
                      </span>
                      <span className="ml-1.5 text-slate-100 font-mono">
                        {lu.text_value || `${lu.numeric_value}${lu.unit || ''}`}
                      </span>
                      {lu.notes && <div className="text-slate-400 mt-0.5">{lu.notes}</div>}
                    </div>
                  ))}
                </div>
              </div>
            )}
            {closeLoopReport.entity_updates.length > 0 && project && (
              <div className="space-y-1.5">
                <div className="flex items-center justify-between">
                  <span className="text-xs font-semibold text-amber-300">
                    已自动演进动态图谱实体（{closeLoopReport.applied_entities_count ?? closeLoopReport.entity_updates.length} 项）：
                  </span>
                  <span className="text-[10px] text-emerald-400">真闭环已落库</span>
                </div>
                <div className="grid grid-cols-1 md:grid-cols-2 gap-1.5">
                  {closeLoopReport.entity_updates.map((u, idx) => (
                    <div key={idx} className="rounded border border-slate-800 bg-slate-950 p-2 text-xs">
                      <span className="text-amber-300 font-medium">[{u.category}] {u.name}</span>
                      <span className="ml-1.5 text-sky-400">({u.status})</span>
                      <div className="text-slate-400 mt-0.5">{u.description}</div>
                    </div>
                  ))}
                </div>
              </div>
            )}
            {closeLoopReport.relation_updates && closeLoopReport.relation_updates.length > 0 && (
              <div className="space-y-1.5">
                <div className="text-xs font-semibold text-sky-300">
                  已自动更新人物/势力关系边（{closeLoopReport.applied_relations_count ?? closeLoopReport.relation_updates.length} 条）：
                </div>
                <div className="grid grid-cols-1 md:grid-cols-2 gap-1.5">
                  {closeLoopReport.relation_updates.map((r, idx) => (
                    <div key={idx} className="rounded border border-sky-500/25 bg-slate-950 p-2 text-xs">
                      <span className="text-slate-100 font-medium">{r.source}</span>
                      <span className="mx-1.5 rounded bg-sky-500/15 px-1.5 py-0.5 text-[10px] text-sky-300">
                        {r.relation_type}
                      </span>
                      <span className="text-slate-100 font-medium">{r.target}</span>
                      {r.description && <div className="text-slate-400 mt-0.5">{r.description}</div>}
                    </div>
                  ))}
                </div>
              </div>
            )}
            </div>
          </div>
        )}
      </div>
      }
      right={
      <div className="h-full border-l border-slate-800 bg-slate-900/60 flex flex-col overflow-hidden">
        <div className="flex-1 overflow-y-auto p-3.5 space-y-4">
          {/* 1. Reference Basket */}
          <div className="space-y-2">
            <div className="flex items-center justify-between">
              <span className="text-[11px] font-semibold tracking-wide text-slate-400">
                参考素材篮 ({basket.length})
              </span>
              {basket.length > 0 && (
                <button
                  type="button"
                  onClick={() => setBasket([])}
                  className="text-[11px] text-slate-500 hover:text-rose-400 transition cursor-pointer"
                >
                  清空
                </button>
              )}
            </div>

            {basket.length === 0 ? (
              <div className="rounded-xl border border-dashed border-slate-800 px-3 py-2.5 text-[11px] text-slate-500 leading-relaxed">
                在左侧检索并勾选参考片段，生成时自动拆解借鉴其节奏与质感。
              </div>
            ) : (
              <div className="space-y-1.5 max-h-36 overflow-y-auto pr-0.5">
                {basket.map((item) => (
                  <div
                    key={item.id}
                    onClick={() => setInspectChunk(item)}
                    title="点击查看完整片段"
                    className="rounded-lg border border-slate-800 bg-slate-900 hover:border-slate-700 p-2 text-xs space-y-1 cursor-pointer transition"
                  >
                    <div className="flex items-center justify-between text-slate-200 font-medium">
                      <span className="truncate text-[11px]">《{item.book_title}》{item.chapter_title}</span>
                      <button
                        type="button"
                        onClick={(e) => {
                          e.stopPropagation();
                          toggleBasket(item);
                        }}
                        className="text-slate-500 hover:text-rose-400 shrink-0 ml-1 cursor-pointer"
                      >
                        <Trash2 className="w-3 h-3" />
                      </button>
                    </div>
                    <p className="text-[11px] text-slate-400 line-clamp-2">{item.summary || item.content}</p>
                  </div>
                ))}
              </div>
            )}

            {basket.length > 0 && (
              <select
                value={referenceFocus}
                onChange={(e) => setReferenceFocus(e.target.value as RefFocus)}
                className="w-full rounded-lg border border-slate-800 bg-slate-950 px-2.5 py-1.5 text-xs text-slate-200"
              >
                <option value="rhythm_action">借鉴重点：节奏与动作物理质感</option>
                <option value="plot_thrill">借鉴重点：先抑后扬与爽点反应链</option>
                <option value="dialogue_tension">借鉴重点：对话潜台词与张力</option>
              </select>
            )}
          </div>

          {/* 2. Trope Formulas */}
          {formulas.length > 0 && (
            <div className="space-y-2 border-t border-slate-800 pt-3">
              <div className="flex items-center gap-1.5 text-[11px] font-semibold tracking-wide text-slate-400">
                <Layers className="w-3.5 h-3.5 opacity-80" />
                <span>桥段公式 ({selectedFormulaIds.length})</span>
              </div>
              <div className="flex flex-wrap gap-1.5 max-h-24 overflow-y-auto">
                {formulas.map((fm) => {
                  const active = selectedFormulaIds.includes(fm.id);
                  return (
                    <button
                      key={fm.id}
                      type="button"
                      onClick={() =>
                        setSelectedFormulaIds((prev) =>
                          active ? prev.filter((id) => id !== fm.id) : [...prev, fm.id]
                        )
                      }
                      className={`rounded-md px-2 py-1 text-[11px] border transition cursor-pointer ${
                        active
                          ? 'border-slate-100 bg-slate-100 text-slate-950 font-medium'
                          : 'border-slate-800 bg-slate-950 text-slate-400 hover:text-slate-200 hover:border-slate-700'
                      }`}
                    >
                      {fm.title}
                    </button>
                  );
                })}
              </div>
            </div>
          )}

          {/* 3. Style & Mode */}
          <div className="space-y-3 border-t border-slate-800 pt-3">
            <div className="space-y-1.5">
              <label className="block text-[11px] font-semibold tracking-wide text-slate-400">平台流派</label>
              <select
                value={platformStyle}
                onChange={(e) => setPlatformStyle(e.target.value as PlatformStyle)}
                data-tip={"平台流派基调\n决定 AI 的段落长度上限、冲突节奏与钩子风格（如番茄强制极短段快节奏，起点偏铺垫与草蛇灰线）。"}
                className="w-full rounded-lg border border-slate-800 bg-slate-950 px-2.5 py-1.5 text-xs text-slate-200"
              >
                <option value="qidian_classic">起点经典慢热（世界观扎实·伏笔逻辑）</option>
                <option value="fanqie_fast">番茄快节奏短句（三行推进·强钩子）</option>
                <option value="feilu_cool">飞卢极致爽点（直白暴爽·零拖泥带水）</option>
                <option value="urban_brainhole">都市脑洞反套路（清奇切口·反差情绪）</option>
                <option value="fanfic_immersion">同人原著沉浸（考据严谨·不OOC）</option>
              </select>
            </div>

            <div className="space-y-1.5">
              <label className="block text-[11px] font-semibold tracking-wide text-slate-400">创作模式</label>
              <div className="grid grid-cols-2 gap-1.5">
                {(
                  [
                    [
                      'director_craft',
                      '导演分拍精写',
                      '工业化两段精写（最推荐写高潮章）\n先由 T1 拆成 4~6 个脱敏分镜拍，再由 T2 在信息隔离下逐拍精写并自动去AI。\n用法：填好章纲，点底部「先规划分镜」审核微调，或直接「一键精写」。',
                    ],
                    [
                      'expand_outline',
                      '按章纲扩写',
                      '标准一气呵成扩写\n直接根据左侧「本章细纲」与设定一次流式写出整章正文，速度最快、成本最低。\n用法：在左侧写好本章细纲后点「开始流式生成」。',
                    ],
                    [
                      'continue',
                      '接续草稿',
                      '顺着当前正文末尾无缝续写\n紧接你已写出的最后一段往下推剧情，不重复前文。\n用法：手写开篇或卡文时直接点「开始流式生成」。',
                    ],
                    [
                      'imitate_style',
                      '仿写桥段',
                      '深度借鉴参考片段节奏与结构\n把参考素材篮中切片的句长、动作密度与情绪节奏套用到本书人物中（绝不抄原著人名）。\n用法：先在左侧搜参考片段加入素材篮再生成。',
                    ],
                    [
                      'beat_sheet',
                      '先出节拍骨架',
                      '只出细纲不写正文\n先生成 6~9 拍干净的动作与冲突节拍表，确认剧情走向满意后再切回「按章纲扩写」。\n用法：选此模式生成后，细纲会自动填入左侧章纲框。',
                    ],
                    [
                      'partial_rewrite',
                      '局部选中改写',
                      '只重写划选中的段落\n保留其余正文不动，仅按补充指令重写或扩写你选中的文字。\n用法：先在中间稿纸鼠标划选一段文字，再点「开始流式生成」。',
                    ],
                  ] as const
                ).map(([k, label, tip]) => (
                  <button
                    key={k}
                    type="button"
                    onClick={() => setMode(k)}
                    data-tip={tip}
                    className={`rounded-lg border py-1.5 px-2 text-xs transition cursor-pointer ${
                      mode === k
                        ? 'border-slate-100 bg-slate-100 text-slate-950 font-semibold'
                        : 'border-slate-800 bg-slate-950 text-slate-400 hover:text-slate-100 hover:border-slate-700'
                    }`}
                  >
                    {label}
                  </button>
                ))}
              </div>
            </div>

            {/* 4. Target Words with Quick Presets */}
            <div className="space-y-1.5">
              <div className="flex items-center justify-between text-[11px]">
                <span className="font-semibold tracking-wide text-slate-400">目标篇幅</span>
                <span className="font-semibold text-slate-100">{targetWords} 字</span>
              </div>
              <div className="grid grid-cols-4 gap-1">
                {[1000, 2000, 3000, 4000].map((preset) => (
                  <button
                    key={preset}
                    type="button"
                    onClick={() => setTargetWords(preset)}
                    className={`rounded-md border py-1 text-[11px] transition cursor-pointer ${
                      targetWords === preset
                        ? 'border-slate-600 bg-slate-800 text-slate-100 font-medium'
                        : 'border-slate-800 bg-slate-950 text-slate-500 hover:text-slate-200'
                    }`}
                  >
                    {preset}
                  </button>
                ))}
              </div>
              <input
                type="range"
                min={300}
                max={5000}
                step={100}
                value={targetWords}
                onChange={(e) => setTargetWords(Number(e.target.value))}
                className="w-full accent-slate-100 cursor-pointer"
              />
              <p className="text-[10px] leading-tight text-slate-500">
                实测字数会在生成后回写，prompt 字数仅为软目标。
              </p>
            </div>
          </div>

          {/* 5. Context Injection Toggles */}
          <div className="space-y-2 border-t border-slate-800 pt-3">
            <div className="flex items-center justify-between text-[11px]">
              <span className="font-semibold tracking-wide text-slate-400">上下文防遗忘注入</span>
              <span className="text-slate-500">{activeContextCount}/5 项已启用</span>
            </div>
            <div className="grid grid-cols-2 gap-1.5">
              {[
                {
                  label: '动态世界书',
                  checked: includeLorebook,
                  tip: '动态世界书（L4 图谱与硬账本）\n按当前章号与正文关键词，自动注入出场角色状态、势力关系与主角资产底牌，防止吃书或提前剧透未出场设定。',
                  toggle: () => setIncludeLorebook((v) => !v),
                },
                {
                  label: '前 3 章记忆',
                  checked: includePrevMemory,
                  tip: '前文连续记忆（L1 + L2 + 自书召回）\n自动注入近 3 章摘要、上一章结尾 800 字、卷级总记忆及更早章节的关键伏笔原文，保证剧情无缝衔接。',
                  toggle: () => setIncludePrevMemory((v) => !v),
                },
                {
                  label: '文风指纹',
                  checked: includeStyleFingerprint,
                  tip: '专属文风指纹\n注入在「项目资产库 → 文风指纹」提取的句长节奏、个人禁忌与场景写法规则；开启后下方可指定具体场景。',
                  toggle: () => setIncludeStyleFingerprint((v) => !v),
                },
                {
                  label: '世界观设定',
                  checked: includeWorldBible,
                  tip: '世界观核心设定\n自动注入金手指规则、力量刻度尺与市场毒点避坑红线，并按当前章节智能匹配关联设定片段。',
                  toggle: () => setIncludeWorldBible((v) => !v),
                },
                {
                  label: '人物卡语气定位',
                  checked: includeCharacters,
                  tip: '人物卡与语气定位\n注入核心人物设定、称呼规则与说话语气/句式定位，防止群像对话千人一面或人物 OOC。',
                  toggle: () => setIncludeCharacters((v) => !v),
                },
                {
                  label: '追加至末尾',
                  checked: appendMode,
                  tip: '追加至正文末尾\n开启：新生成内容接在现有正文后面（适合续写/分拍）；\n关闭：直接覆盖替换当前整章草稿（可 Ctrl+Z 撤销）。',
                  toggle: () => setAppendMode((v) => !v),
                },
                {
                  label: '保存自动闭环',
                  checked: autoCloseLoop,
                  tip: '保存时自动执行写后闭环\n开启后每次点击「保存」或 Ctrl+S，后台自动提炼本章摘要并同步更新实体状态与主角账本（会额外调用一次快速模型）。',
                  toggle: () => setAutoCloseLoop((v) => !v),
                },
                {
                  label: '拍间去AI闸门',
                  checked: autoDeAiGate,
                  tip: '生成后自动去AI微手术闸门\n每拍或整章生成结束瞬间先做零成本体检，若命中 AI 套壳词/心理直述/升华尾巴，自动做局部微手术替换，分数只升不降。',
                  toggle: () =>
                    setAutoDeAiGate((v) => {
                      const next = !v;
                      try {
                        localStorage.setItem('moshu:autoDeAiGate', String(next));
                      } catch {}
                      return next;
                    }),
                },
              ].map((item) => (
                <button
                  key={item.label}
                  type="button"
                  onClick={item.toggle}
                  data-tip={item.tip}
                  className={`flex items-center justify-between rounded-lg border px-2.5 py-1.5 text-[11px] transition cursor-pointer ${
                    item.checked
                      ? 'border-slate-700 bg-slate-900 text-slate-100 font-medium'
                      : 'border-slate-800/80 bg-slate-950/60 text-slate-500 hover:text-slate-300'
                  }`}
                >
                  <span className="truncate">{item.label}</span>
                  <span
                    className={`w-1.5 h-1.5 rounded-full shrink-0 ml-1.5 ${
                      item.checked ? 'bg-emerald-500' : 'bg-slate-700'
                    }`}
                  />
                </button>
              ))}
            </div>

            {includeStyleFingerprint && (
              <select
                value={styleScene}
                onChange={(e) => setStyleScene(e.target.value)}
                data-tip={"文风场景路由\n选择本次写作所属场景（战斗/对话/打脸/悬疑等），自动匹配对应分场景文风指纹与采样参数；默认「自动匹配」会按章纲关键词识别。"}
                className="w-full rounded-lg border border-slate-800 bg-slate-950 px-2.5 py-1.5 text-[11px] text-slate-300"
              >
                <option value="auto">文风场景：自动匹配（按章纲/片段）</option>
                <option value="battle">文风场景：战斗 / 打斗交锋</option>
                <option value="dialogue">文风场景：群像对话 / 交锋</option>
                <option value="thrill">文风场景：装逼打脸 / 爆发</option>
                <option value="daily">文风场景：日常过渡 / 发育</option>
                <option value="suspense">文风场景：悬疑诡异 / 铺垫</option>
                <option value="scene">文风场景：环境 / 场景描写</option>
                <option value="global">文风场景：仅全局基础与禁忌</option>
              </select>
            )}
          </div>

          {project && (project.benchmark_report_id || 0) > 0 && (
            <div className="rounded-lg bg-slate-950 border border-slate-800 p-2.5 flex items-center justify-between gap-2 text-[11px]">
              <div className="min-w-0 truncate text-slate-200">
                <span className="text-slate-500">对标爆款节奏：</span>
                <span className="font-medium text-slate-100">
                  《{project.benchmark_report_title || `拆书报告 #${project.benchmark_report_id}`}》
                </span>
              </div>
              <button
                type="button"
                disabled={unbindingBenchmark}
                onClick={async () => {
                  setUnbindingBenchmark(true);
                  try {
                    const updated = await api.updateProject(project.id, { benchmark_report_id: 0 });
                    setProject(updated);
                    showToast('已解绑对标爆款节奏模板');
                  } catch (err) {
                    showToast(`解绑失败：${(err as Error).message}`);
                  } finally {
                    setUnbindingBenchmark(false);
                  }
                }}
                className="shrink-0 rounded border border-slate-700 bg-slate-900 px-2 py-0.5 text-[10px] text-slate-400 hover:text-rose-400 hover:border-rose-500/40 transition cursor-pointer"
              >
                {unbindingBenchmark ? '解绑中...' : '解绑'}
              </button>
            </div>
          )}

          {triggeredEntities.length > 0 && (
            <div className="rounded-lg bg-slate-950 border border-slate-800 p-2.5 text-[11px] text-slate-300">
              <span className="text-slate-500">已激活词条：</span>
              {triggeredEntities.join('、')}
            </div>
          )}

          {directorBeatsHistory.length > 0 && (
            <div className="rounded-lg bg-slate-950 border border-slate-800 px-2.5 py-1.5">
              <AiHistoryBar
                compact
                label="分镜历史"
                items={directorBeatsHistory}
                activeId={activeBeatsHistId}
                onSelect={(item) => {
                  try {
                    const parsed = JSON.parse(item.content);
                    if (parsed && Array.isArray(parsed.beats)) {
                      setActiveBeatsHistId(item.id);
                      setDirectorBeats(parsed.beats);
                      setDirectorHookGoal(String(parsed.chapter_hook_goal || ''));
                    }
                  } catch {}
                }}
                onDelete={async (item) => {
                  try {
                    await aiHistoryApi.remove(item.id);
                    setDirectorBeatsHistory((prev) => prev.filter((x) => x.id !== item.id));
                  } catch {}
                }}
              />
            </div>
          )}

          {directorBeats.length > 0 && (
            <DirectorBeatPlannerPanel
              beats={directorBeats}
              hookGoal={directorHookGoal}
              beatTexts={beatTexts}
              beatScores={beatScores}
              beatStyleMetrics={beatStyleMetrics}
              sceneState={sceneState}
              activeBeatIdx={activeBeatIdx}
              rerollingIdx={rerollingBeatIdx}
              variantsLoadingIdx={beatVariantsLoadingIdx}
              generating={generating}
              onChangeBeats={setDirectorBeats}
              onClear={() => {
                setDirectorBeats([]);
                setDirectorHookGoal('');
                setBeatTexts({});
                setBeatScores({});
                setBeatStyleMetrics({});
                setSceneState(null);
                setBeatSceneStates({});
              }}
              onRerollBeat={handleRerollBeat}
              onBestOfNBeat={handleBestOfNBeat}
              onStartWithBeats={() => handleGenerate(true)}
            />
          )}

          {/* 6. Extra Instruction */}
          <div className="space-y-1.5 border-t border-slate-800 pt-3">
            <label className="block text-[11px] font-semibold tracking-wide text-slate-400">补充指令</label>
            <textarea
              rows={2}
              value={instruction}
              onChange={(e) => setInstruction(e.target.value)}
              placeholder="补充本段细节要求、情绪转折或卡点提示（可选）..."
              className="w-full rounded-lg border border-slate-800 bg-slate-950 p-2.5 text-xs text-slate-100 placeholder:text-slate-500 resize-none"
            />
          </div>
        </div>

        {/* Sticky Bottom Generate Action Bar */}
        <div className="border-t border-slate-800 bg-slate-900 p-3.5 shrink-0 space-y-2">
          {generating ? (
            <div className="space-y-1.5">
              {liveSpeed && (
                <div className="flex items-center justify-between gap-2 rounded-lg border border-sky-500/30 bg-sky-500/10 px-2.5 py-1.5 text-[11px] text-sky-200 tabular-nums">
                  <span className="inline-flex items-center gap-1 font-medium">
                    <Zap className="w-3 h-3 animate-pulse text-sky-400" />
                    实时生成速度
                  </span>
                  <span className="font-mono text-[10.5px] text-sky-300">
                    {formatLiveSpeedBadge(liveSpeed)}
                  </span>
                </div>
              )}
              <button
                type="button"
                onClick={handleStopGenerate}
                className="w-full inline-flex items-center justify-center gap-2 rounded-lg bg-rose-500 px-4 py-2.5 text-xs font-semibold text-white hover:opacity-90 transition cursor-pointer"
              >
                <Square className="w-3.5 h-3.5 fill-current" />
                {activeBeatIdx ? `停止生成（正在写第 ${activeBeatIdx}/${directorBeats.length} 拍）` : '停止生成'}
              </button>
            </div>
          ) : mode === 'director_craft' ? (
            <div className="grid grid-cols-2 gap-2">
              <button
                type="button"
                disabled={planningBeats || rerollingBeatIdx !== null}
                onClick={handlePlanDirectorBeats}
                data-tip={"先规划分镜（推荐第一步）\n由 T1 架构模型先拆出可编辑的 4~6 拍分镜计划（含认知盲区与止步线），你改满意后再点右侧「按分镜开写」。"}
                className="inline-flex items-center justify-center gap-1.5 rounded-lg border border-slate-800 bg-slate-950 px-3 py-2.5 text-xs font-medium text-slate-200 hover:border-slate-700 hover:text-slate-100 disabled:opacity-50 transition cursor-pointer"
              >
                {planningBeats ? <Loader2 className="w-3.5 h-3.5 animate-spin" /> : <Film className="w-3.5 h-3.5" />}
                {planningBeats ? '规划分镜中...' : '先规划分镜'}
              </button>
              <button
                type="button"
                disabled={planningBeats || rerollingBeatIdx !== null}
                onClick={() => handleGenerate(directorBeats.length > 0)}
                data-tip={
                  directorBeats.length > 0
                    ? '按上方已确认的分镜逐拍流式生成正文（快捷键 Ctrl+Enter）。'
                    : '自动完成「T1 分镜规划 → T2 逐拍精写 → 拍间去AI闸门」全流程（快捷键 Ctrl+Enter）。'
                }
                className="inline-flex items-center justify-center gap-1.5 rounded-lg bg-slate-100 px-3 py-2.5 text-xs font-semibold text-slate-950 hover:opacity-90 disabled:opacity-50 transition cursor-pointer"
              >
                <Sparkles className="w-3.5 h-3.5" />
                {directorBeats.length > 0 ? '按分镜开写' : '一键精写'}
              </button>
            </div>
          ) : (
            <button
              type="button"
              onClick={() => handleGenerate(false)}
              className="w-full inline-flex items-center justify-center gap-2 rounded-lg bg-slate-100 px-4 py-2.5 text-xs font-semibold text-slate-950 hover:opacity-90 transition cursor-pointer"
            >
              <Sparkles className="w-3.5 h-3.5" />
              开始流式生成
            </button>
          )}
        </div>
      </div>
      }
    />

      {/* Inspect Reference Snippet Modal */}
      {inspectChunk && (
        <ModalShell
          onClose={() => setInspectChunk(null)}
          maxWidthClass="max-w-2xl"
          heightClass="max-h-[80vh]"
          title={
            <>
              <span className="truncate">
                《{inspectChunk.book_title}》{inspectChunk.chapter_title} #{inspectChunk.chunk_index + 1}
              </span>
              {inspectChunk.tags.map((t) => (
                <span key={t} className="rounded-md border border-slate-800 bg-slate-950 px-2 py-0.5 text-[10px] font-normal text-slate-400">
                  {t}
                </span>
              ))}
            </>
          }
          bodyClassName="flex-1 overflow-y-auto p-5 space-y-3"
          footer={
            <div className="flex justify-end gap-2">
              <button
                type="button"
                onClick={() => {
                  navigator.clipboard.writeText(inspectChunk.content);
                  showToast('已复制参考片段全文');
                }}
                className="rounded-lg border border-slate-800 bg-slate-950 px-3 py-1.5 text-xs text-slate-200 hover:border-slate-700 cursor-pointer"
              >
                复制全文
              </button>
              <button
                type="button"
                onClick={() => {
                  toggleBasket(inspectChunk);
                  setInspectChunk(null);
                }}
                className="rounded-lg bg-rose-500/15 border border-rose-500/30 px-3 py-1.5 text-xs text-rose-400 hover:bg-rose-500/25 cursor-pointer"
              >
                移出参考篮
              </button>
            </div>
          }
        >
          {inspectChunk.summary && (
            <div className="rounded-lg border border-slate-800 bg-slate-950 p-3 text-xs text-slate-300 leading-relaxed">
              <span className="font-semibold text-slate-100">桥段梗概：</span>{inspectChunk.summary}
            </div>
          )}
          <div className="text-xs text-slate-500 flex flex-wrap gap-3">
            <span>字数：{inspectChunk.char_count}</span>
            <span>对话占比：{Math.round((inspectChunk.dialogue_ratio || 0) * 100)}%</span>
            <span>均句长：{inspectChunk.avg_sentence_len || '-'} 字</span>
          </div>
          <p className="text-sm text-slate-200 whitespace-pre-wrap leading-8 nf-manuscript-serif">{inspectChunk.content}</p>
        </ModalShell>
      )}

      {/* Director Multi-Agent Critique & Auto-Patch Modal */}
      {directorReport && (
        <DirectorReportModal
          report={directorReport}
          draftText={draftText}
          historyItems={directorReportHistory}
          activeHistoryId={activeDirectorRepHistId}
          onSelectHistory={(item) => {
            try {
              setActiveDirectorRepHistId(item.id);
              setDirectorReport(JSON.parse(item.content) as DirectorReport);
            } catch {}
          }}
          onDeleteHistory={async (item) => {
            try {
              await aiHistoryApi.remove(item.id);
              const next = directorReportHistory.filter((x) => x.id !== item.id);
              setDirectorReportHistory(next);
              if (activeDirectorRepHistId === item.id) {
                if (next.length > 0) {
                  setActiveDirectorRepHistId(next[0].id);
                  setDirectorReport(JSON.parse(next[0].content) as DirectorReport);
                } else {
                  setActiveDirectorRepHistId(null);
                  setDirectorReport(null);
                }
              }
            } catch {}
          }}
          onApplyFullText={(text, toastMsg) => {
            setDraftText(text);
            setDirectorReport(null);
            showToast(toastMsg);
          }}
          onReplaceExcerpt={(original, revised) => {
            if (!draftText.includes(original)) return false;
            setDraftText((prev) => prev.replace(original, revised));
            return true;
          }}
          onShowToast={showToast}
          onClose={() => setDirectorReport(null)}
        />
      )}

      {/* Multi-Variant / Inline Diff Modal */}
      {variantModal && (
        <ModalShell
          onClose={() => setVariantModal(null)}
          maxWidthClass="max-w-4xl"
          heightClass="max-h-[85vh]"
          title="行内精修 / 多版本对比挑选"
          bodyClassName="flex-1 overflow-y-auto p-5 space-y-4"
        >
          <div className="rounded-xl border border-slate-800 bg-slate-950 p-3.5">
            <div className="text-[11px] text-slate-500 mb-1">原选中文本：</div>
            <p className="text-xs text-slate-300 whitespace-pre-wrap leading-6">{variantModal.original}</p>
          </div>
          <div className={`grid gap-3 ${variantModal.variants.length > 1 ? 'grid-cols-1 md:grid-cols-2' : 'grid-cols-1'}`}>
            {variantModal.variants.map((v, idx) => (
              <div key={idx} className="rounded-xl border border-slate-800 bg-slate-950 p-3.5 flex flex-col justify-between gap-3">
                <div>
                  <div className="text-xs font-semibold text-slate-100 mb-1.5">
                    {variantModal.variants.length > 1 ? `候选版本 ${idx === 0 ? 'A（快节奏）' : 'B（强张力）'}` : '生成结果'}
                  </div>
                  <p className="text-xs text-slate-200 whitespace-pre-wrap leading-7">{v}</p>
                </div>
                {variantModal.action !== 'check_conflict' && (
                  <button
                    type="button"
                    onClick={() => {
                      const next =
                        draftText.slice(0, variantModal.start) + v + draftText.slice(variantModal.end);
                      setDraftText(next);
                      setVariantModal(null);
                      setSelectionRange(null);
                      showToast('已采纳并替换选中段落');
                    }}
                    className="w-full rounded-lg bg-slate-100 py-1.5 text-xs font-medium text-slate-950 hover:opacity-90 cursor-pointer"
                  >
                    采纳并替换原文
                  </button>
                )}
              </div>
            ))}
          </div>
        </ModalShell>
      )}

      {/* Unified Snapshot & Diff Modal (正文 / 细纲) */}
      <HistoryDiffModal
        open={historyModalKind !== null}
        onClose={() => setHistoryModalKind(null)}
        title={historyModalKind === 'outline' ? '细纲历史快照对比' : '正文历史快照对比'}
        subtitle={activeChapterObj ? `第 ${activeChapterObj.chapter_num} 章 · ${chapterTitle || activeChapterObj.title}` : undefined}
        currentText={historyModalKind === 'outline' ? chapterOutline : draftText}
        items={historyModalItems}
        loading={historyModalLoading}
        saving={historyModalSaving}
        restoring={historyModalRestoring}
        onSaveSnapshot={() => void handleSaveManualSnapshot()}
        onRestore={(item) => void handleRestoreSnapshotItem(item)}
        onDelete={(item) => void handleDeleteSnapshotItem(item)}
      />

      {/* Version History Modal */}
      {versions && (
        <ModalShell
          onClose={() => setVersions(null)}
          maxWidthClass="max-w-2xl"
          heightClass="max-h-[80vh]"
          title="章节历史快照"
          bodyClassName="flex-1 overflow-y-auto p-5 space-y-3"
        >
          {versions.length === 0 ? (
            <div className="text-center text-xs text-slate-500 py-8">暂无历史快照（每次执行「闭环审计」会自动留存快照）</div>
          ) : (
            versions.map((ver) => (
              <div key={ver.id} className="rounded-xl border border-slate-800 bg-slate-950 p-3.5 space-y-2">
                <div className="flex items-center justify-between">
                  <span className="text-xs font-medium text-slate-200">{ver.label} · {ver.created_at}</span>
                  <button
                    type="button"
                    onClick={() => {
                      setDraftText(ver.content);
                      setVersions(null);
                      showToast('已回滚至该版本快照');
                    }}
                    className="rounded-lg bg-slate-100 px-2.5 py-1 text-xs font-medium text-slate-950 hover:opacity-90 cursor-pointer"
                  >
                    恢复此版本
                  </button>
                </div>
                <p className="text-xs text-slate-400 line-clamp-3 leading-relaxed">{ver.content}</p>
              </div>
            ))
          )}
        </ModalShell>
      )}

      {/* V4.0 Dialogue Theater Sandbox Modal */}
      {showDialogueTheater && (
        <DialogueTheaterModal
          projectId={project?.id ?? null}
          chapterId={activeChapterId}
          entities={projectEntities}
          onInsertDialogue={(dialogueText) => {
            const pos = editorRef.current?.selectionStart ?? draftText.length;
            const prefix = pos > 0 && !draftText.slice(0, pos).endsWith('\n') ? '\n\n' : '';
            setDraftText(draftText.slice(0, pos) + prefix + dialogueText + draftText.slice(pos));
            showToast('已将飙戏对话插入正文光标处');
          }}
          onClose={() => setShowDialogueTheater(false)}
        />
      )}

      {/* V4.0 Best-of-N Climax Beat Variants Modal */}
      {beatVariantsModal && (
        <ModalShell
          onClose={() => setBeatVariantsModal(null)}
          maxWidthClass="max-w-5xl"
          heightClass="max-h-[86vh]"
          title={`第 ${beatVariantsModal.beatIdx + 1} 拍 · Best-of-N 高潮优选对比（按去AI评分排序）`}
          bodyClassName="flex-1 overflow-y-auto p-5"
        >
          <div className={`grid gap-4 ${beatVariantsModal.variants.length >= 3 ? 'grid-cols-1 lg:grid-cols-3' : 'grid-cols-1 md:grid-cols-2'}`}>
            {beatVariantsModal.variants.map((v, i) => (
              <div key={i} className="rounded-xl border border-slate-800 bg-slate-950 p-4 flex flex-col justify-between gap-3">
                <div className="space-y-2">
                  <div className="flex items-center justify-between gap-2">
                    <span className="text-xs font-semibold text-slate-100">
                      #{i + 1} {v.label}
                    </span>
                    <span className="rounded bg-emerald-500/15 border border-emerald-500/30 px-2 py-0.5 text-[10px] font-semibold text-emerald-300 tabular-nums">
                      去AI {v.de_ai_score}分 · {v.char_count}字
                    </span>
                  </div>
                  <div className="text-xs text-slate-200 whitespace-pre-wrap leading-7 max-h-96 overflow-y-auto">
                    {v.content}
                  </div>
                </div>
                <button
                  type="button"
                  onClick={() => {
                    const bIdx = beatVariantsModal.beatIdx;
                    const oldText = beatTexts[bIdx] || '';
                    if (oldText && draftText.includes(oldText)) {
                      setDraftText(draftText.replace(oldText, v.content));
                    } else {
                      const rebuilt = directorBeats
                        .map((_, k) => (k === bIdx ? v.content : beatTexts[k] || ''))
                        .filter(Boolean)
                        .join('\n\n');
                      setDraftText(rebuilt || (draftText ? `${draftText}\n\n${v.content}` : v.content));
                    }
                    setBeatTexts((prev) => ({ ...prev, [bIdx]: v.content }));
                    setBeatScores((prev) => ({ ...prev, [bIdx]: v.de_ai_score }));
                    if (v.style_metrics) {
                      setBeatStyleMetrics((prev) => ({ ...prev, [bIdx]: v.style_metrics! }));
                    }
                    setBeatVariantsModal(null);
                    showToast(`已采纳「${v.label}」替换第 ${bIdx + 1} 拍`);
                  }}
                  className="w-full rounded-lg bg-slate-100 py-1.5 text-xs font-semibold text-slate-950 hover:opacity-90 cursor-pointer"
                >
                  采纳此版本
                </button>
              </div>
            ))}
          </div>
        </ModalShell>
      )}

      {/* Context Modal for RAG Snippet */}
      {contextChunks && (
        <ModalShell
          onClose={() => setContextChunks(null)}
          maxWidthClass="max-w-2xl"
          heightClass="max-h-[80vh]"
          title={`前后上下文切片（《${contextChunks[0]?.book_title}》）`}
          bodyClassName="flex-1 overflow-y-auto p-5 space-y-3"
        >
          {contextChunks.map((c) => {
            const selected = basket.some((b) => b.id === c.id);
            return (
              <div key={c.id} className="rounded-xl border border-slate-800 bg-slate-950 p-3.5 space-y-2">
                <div className="flex items-center justify-between">
                  <span className="text-xs font-medium text-slate-200">
                    {c.chapter_title} · 切片 #{c.chunk_index + 1}
                  </span>
                  <button
                    type="button"
                    onClick={() => toggleBasket(c)}
                    className={`rounded-lg px-2.5 py-1 text-xs font-medium transition cursor-pointer ${
                      selected ? 'bg-slate-100 text-slate-950' : 'border border-slate-800 bg-slate-900 text-slate-200 hover:border-slate-700'
                    }`}
                  >
                    {selected ? '已在参考篮' : '加入参考篮'}
                  </button>
                </div>
                <p className="text-xs text-slate-300 whitespace-pre-wrap leading-7">{c.content}</p>
              </div>
            );
          })}
        </ModalShell>
      )}
    </>
  );
}
