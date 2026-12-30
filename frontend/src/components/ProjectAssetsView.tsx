import { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import { GuidedCreationWizard } from './GuidedCreationWizard';
import { buildOutlineVolumeGroups, findStageForChapter, flattenStages, type OutlineDeepLink, type OutlineStage } from '../utils/outlineStages';
import {
  Activity,
  Award,
  BarChart3,
  BookDown,
  BookOpenCheck,
  BookPlus,
  Check,
  ChevronLeft,
  ChevronRight,
  CloudUpload,
  Coins,
  Compass,
  Dices,
  Eye,
  FileText,
  Fingerprint,
  FolderOutput,
  Globe2,
  History,
  ListTree,
  Lock,
  Loader2,
  MessageSquarePlus,
  MoreHorizontal,
  Network,
  PenLine,
  PenTool,
  Plus,
  RotateCcw,
  Save,
  Search,
  Send,
  ShieldAlert,
  ShieldCheck,
  Unlock,
  Sparkles,
  Trash2,
  Upload,
  Users,
  Wand2,
  X,
  Zap,
} from 'lucide-react';
import { ApiError, aiHistoryApi, api, graphApi, guardApi, invalidateProjectCache, peekApiCache, proApi, sceneApi, streamSSE, trendsApi, v4Api } from '../api';
import { formatLiveSpeedBadge, type LiveSpeedSnapshot } from '../utils/streamSpeed';
import {
  clearGachaBgError,
  consumeGachaBgToast,
  GachaWorkshopModal,
  getGachaBgSnapshot,
  refreshGachaBgHistory,
  subscribeGachaBg,
} from './GachaWorkshopModal';
import { MarkdownViewer } from './MarkdownViewer';
import {
  CharacterCardsView,
  TotalOutlineLanesView,
  VolumeStoryCardsView,
  WorldBibleWikiView,
} from './AssetStructuredViews';
import { PacingWavePanel } from './PacingWavePanel';
import { ResizableTwoColumns } from './ResizableColumns';
import { AiHistoryBar } from './ui/AiHistoryBar';
import { HistoryDiffModal } from './ui/HistoryDiffModal';
import { SafetyGuardModal, type SafetyGuardModalMode } from './ui/SafetyGuardModal';
import { CharacterNetworkGraphModal } from './CharacterNetworkGraphModal';
import { ModalShell } from './ui/ModalShell';
import { toast as globalToast } from '../utils/toast';
import type { GuardBatchSnapshot, GuardImpactPreviewResult, GuardPostCheckResult, GuardStatus,
  AiGenerationHistoryItem,
  AuthorExemplar,
  Chapter,
  CharacterVoice,
  ChatTurn,
  EntityRelation,
  ForeshadowDashboard,
  Golden3Report,
  LedgerItem,
  LedgerTransaction,
  LorebookEntity,
  NovelProject,
  PacingRadar,
  PacingWaveReport,
  StoryAnalytics,
} from '../types';

interface Props {
  activeProjectId: number | null;
  onSelectProject: (id: number | null) => void;
  onJumpToWriter: (projectId: number, chapterId?: number) => void;
  outlineDeepLink?: OutlineDeepLink | null;
  onConsumeOutlineDeepLink?: () => void;
}

type AssetTab =
  | 'world_bible'
  | 'character_matrix'
  | 'total_outline'
  | 'volume_outlines'
  | 'style_fingerprint'
  | 'lorebook'
  | 'ledger'
  | 'analytics'
  | 'chapters';

type StyleSceneKey = 'global' | 'battle' | 'dialogue' | 'thrill' | 'daily' | 'suspense' | 'scene';

const STYLE_SCENE_META: { key: StyleSceneKey; label: string; short: string; desc: string }[] = [
  { key: 'global', label: '全局基础与禁忌', short: '全局', desc: '叙事视角、人味来源、全局句式习惯与禁用词反例' },
  { key: 'battle', label: '战斗 / 打斗交锋', short: '战斗', desc: '短句密度、重心与招式物理链、受击反馈、杀伐节奏' },
  { key: 'dialogue', label: '群像对话 / 交锋', short: '对话', desc: '口癖区分、潜台词比例、台词带动作、去“XXX道”' },
  { key: 'thrill', label: '装逼打脸 / 爆发', short: '爽点', desc: '先抑后扬铺垫、信息差揭晓、旁观者震惊反应链' },
  { key: 'daily', label: '日常过渡 / 发育', short: '日常', desc: '生活烟火气、舒缓吐槽感、资源收获落袋节奏' },
  { key: 'suspense', label: '悬疑诡异 / 铺垫', short: '悬疑', desc: '感官细节、信息留白、压迫感递进与章末钩子' },
  { key: 'scene', label: '环境 / 场景描写', short: '环境', desc: '五感锚点、空间动线、环境与人物交互' },
];

function parseStyleScenes(raw: string): Record<StyleSceneKey, string> {
  const out: Record<StyleSceneKey, string> = {
    global: '',
    battle: '',
    dialogue: '',
    thrill: '',
    daily: '',
    suspense: '',
    scene: '',
  };
  const trimmed = (raw || '').trim();
  if (!trimmed) return out;
  if (trimmed.startsWith('{')) {
    try {
      const obj = JSON.parse(trimmed);
      const src = obj?.scenes && typeof obj.scenes === 'object' ? obj.scenes : obj;
      let matched = false;
      for (const item of STYLE_SCENE_META) {
        if (typeof src?.[item.key] === 'string') {
          out[item.key] = src[item.key];
          matched = true;
        }
      }
      if (matched) return out;
    } catch {
      // fallback to legacy text
    }
  }
  out.global = raw;
  return out;
}

function serializeStyleScenes(scenes: Record<StyleSceneKey, string>): string {
  const clean: Record<StyleSceneKey, string> = {
    global: (scenes.global || '').trim(),
    battle: (scenes.battle || '').trim(),
    dialogue: (scenes.dialogue || '').trim(),
    thrill: (scenes.thrill || '').trim(),
    daily: (scenes.daily || '').trim(),
    suspense: (scenes.suspense || '').trim(),
    scene: (scenes.scene || '').trim(),
  };
  const hasSubScenes = STYLE_SCENE_META.some((m) => m.key !== 'global' && clean[m.key].length > 0);
  if (!hasSubScenes) return clean.global;
  return JSON.stringify({ __scene_styles__: true, scenes: clean }, null, 2);
}

const ASSET_META: Record<
  Exclude<AssetTab, 'chapters' | 'lorebook' | 'ledger' | 'analytics'>,
  { label: string; desc: string; icon: React.ComponentType<{ className?: string }> }
> = {
  world_bible: {
    label: '世界观设定集',
    desc: '市场定位、金手指闭环、地图四根柱子、百格战力刻度尺与核心要素库',
    icon: Globe2,
  },
  character_matrix: {
    label: '人物卡与关系网',
    desc: '正/反/中三方阵营、九项人设、三线时间法与网状四阶关系进度表',
    icon: Users,
  },
  total_outline: {
    label: '天地双线总纲',
    desc: '天地双线、三线并行、极简升级六栏表/高潮反推序列与黄金三章设计',
    icon: ListTree,
  },
  volume_outlines: {
    label: '分卷故事卡与细纲',
    desc: '2~3万字高潮反推故事卡、配角反应链、下幕变现物品与时间线细纲',
    icon: FileText,
  },
  style_fingerprint: {
    label: '文风指纹与禁忌',
    desc: '从标杆样章中提取的叙事节奏、句长密度与个人禁用词清单，写作时自动注入',
    icon: Fingerprint,
  },
};

function mergeFreshProjectState(
  prev: NovelProject,
  fresh: NovelProject,
  opts?: { assetKey?: keyof NovelProject; assetFallback?: string; syncUpdatedAt?: boolean },
): NovelProject {
  const next: NovelProject = {
    ...prev,
    chapters: fresh.chapters,
    dirty_fields_json: fresh.dirty_fields_json,
    locked_fields_json: fresh.locked_fields_json,
    ...(opts?.syncUpdatedAt === false ? {} : { updated_at: fresh.updated_at }),
  };
  if (opts?.assetKey) {
    const k = opts.assetKey;
    const raw = fresh[k];
    (next as unknown as Record<string, unknown>)[k as string] =
      (typeof raw === 'string' && raw) ? raw : (opts.assetFallback ?? raw ?? '');
  }
  return next;
}

export function ProjectAssetsView({ activeProjectId, onSelectProject, onJumpToWriter, outlineDeepLink, onConsumeOutlineDeepLink }: Props) {
  const [projects, setProjects] = useState<NovelProject[]>(
    () => peekApiCache<NovelProject[]>('projects:list', 60_000)?.data || []
  );
  const [project, setProject] = useState<NovelProject | null>(() => {
    if (!activeProjectId) return null;
    const meta = peekApiCache<NovelProject>(`proj:${activeProjectId}:meta`, 60_000)?.data;
    if (!meta) return null;
    const chs = peekApiCache<Chapter[]>(`proj:${activeProjectId}:chapters:meta`, 60_000)?.data;
    return { ...meta, chapters: chs || meta.chapters || [] };
  });
  const [tab, setTab] = useState<AssetTab>('world_bible');
  const [extraInstruction, setExtraInstruction] = useState('');
  const [showInstrModal, setShowInstrModal] = useState(false);
  const [instrDraft, setInstrDraft] = useState('');
  const [styleExtractTarget, setStyleExtractTarget] = useState<'all' | StyleSceneKey>('all');
  const [activeStyleScene, setActiveStyleScene] = useState<StyleSceneKey>('global');
  const [styleStreamRaw, setStyleStreamRaw] = useState('');
  const [generating, setGenerating] = useState(false);
  const [liveAssetSpeed, setLiveAssetSpeed] = useState<LiveSpeedSnapshot | null>(null);
  const [activeStageId, setActiveStageId] = useState<string | null>(null);
  const [batchGenerating, setBatchGenerating] = useState(false);
  const [batchOverwriteExisting, setBatchOverwriteExisting] = useState(false);
  const [clearingOutlines, setClearingOutlines] = useState(false);
  const [selectedChapterIds, setSelectedChapterIds] = useState<number[]>([]);
  const [showBatchClearModal, setShowBatchClearModal] = useState(false);
  const [batchClearMode, setBatchClearMode] = useState<'clear_outlines' | 'delete_empty_chapters'>('clear_outlines');
  const [batchClearScope, setBatchClearScope] = useState<{ label: string; chapterNumbers?: number[]; chapterIds?: number[] } | null>(null);

  // Smart Import modal state
  const [showImport, setShowImport] = useState(false);
  const [importFile, setImportFile] = useState<File | null>(null);
  const [importTitle, setImportTitle] = useState('');
  const [importGenre, setImportGenre] = useState('');
  const [importAutoReverse, setImportAutoReverse] = useState(true);
  const [importing, setImporting] = useState(false);
  const [importError, setImportError] = useState('');

  // Gacha Proposal modal state (backed by module-level store in GachaWorkshopModal)
  const [showGacha, setShowGacha] = useState(false);
  const [gachaBusy, setGachaBusy] = useState(() => {
    const s = getGachaBgSnapshot();
    return s.loading || s.refining;
  });
  const [refiningAsset, setRefiningAsset] = useState(false);
  const [entityRefineOpenId, setEntityRefineOpenId] = useState<number | null>(null);
  const [entityRefineInput, setEntityRefineInput] = useState('');
  const [refiningEntityId, setRefiningEntityId] = useState<number | null>(null);

  useEffect(() => {
    const syncFromBg = () => {
      const s = getGachaBgSnapshot();
      setGachaBusy(s.loading || s.refining);
      const msg = consumeGachaBgToast();
      if (msg) {
        globalToast.success(msg, 4200);
      }
    };
    const unsubscribe = subscribeGachaBg(syncFromBg);
    return unsubscribe;
  }, []);

  // Conversational 5-step Architect Chat state (draft persisted in localStorage, non-locking modal)
  const ARCH_DRAFT_KEY = 'moshu_arch_chat_draft_v1';
  const ARCH_DEFAULT_GREETING: ChatTurn = {
    role: 'assistant',
    content:
      '你好！我是你的金牌策划编辑。我们可以像聊天一样把新书的「核心卖点与金手指 → 世界观 → 人物网 → 天地双线总纲 → 黄金三章」一步步聊透。\n\n请先告诉我：你想写什么题材、主角大概是什么人设，或者你脑子里现在最想写的一个名场面是什么？',
  };
  const loadArchDraft = () => {
    try {
      const raw = window.localStorage.getItem(ARCH_DRAFT_KEY);
      if (!raw) return null;
      const parsed = JSON.parse(raw) as { genre?: string; messages?: ChatTurn[]; mode?: 'minimal' | 'full' };
      if (parsed && Array.isArray(parsed.messages) && parsed.messages.length > 0) {
        return parsed;
      }
    } catch {}
    return null;
  };
  const [showArchChat, setShowArchChat] = useState(false);
  const [archGenre, setArchGenre] = useState<string>(() => loadArchDraft()?.genre || '玄幻');
  const [archMode, setArchMode] = useState<'minimal' | 'full'>(() => (loadArchDraft()?.mode === 'full' ? 'full' : 'minimal'));
  const readWebSearchPref = (key: string): boolean => {
    try {
      return window.localStorage.getItem(key) === 'true';
    } catch {
      return false;
    }
  };
  const saveWebSearchPref = (key: string, val: boolean) => {
    try {
      window.localStorage.setItem(key, val ? 'true' : 'false');
    } catch {}
  };
  const [archWebSearch, setArchWebSearch] = useState<boolean>(() => readWebSearchPref('moshu:web_search:arch'));
  useEffect(() => { saveWebSearchPref('moshu:web_search:arch', archWebSearch); }, [archWebSearch]);
  const [archConfirmOpen, setArchConfirmOpen] = useState(false);
  const [archMessages, setArchMessages] = useState<ChatTurn[]>(() => loadArchDraft()?.messages || [ARCH_DEFAULT_GREETING]);
  const [archInput, setArchInput] = useState('');
  const [archLoading, setArchLoading] = useState(false);
  const [archCommitting, setArchCommitting] = useState(false);
  const [archError, setArchError] = useState('');
  useEffect(() => {
    try {
      window.localStorage.setItem(
        ARCH_DRAFT_KEY,
        JSON.stringify({ genre: archGenre, messages: archMessages, mode: archMode })
      );
    } catch {}
  }, [archGenre, archMessages, archMode]);
  const [saving, setSaving] = useState(false);
  const [assetViewMode, setAssetViewMode] = useState<'structured' | 'visual' | 'edit'>('structured');
  const [assetSearchQuery, setAssetSearchQuery] = useState('');
  useEffect(() => {
    setAssetSearchQuery('');
    setPreviewingSnapshot(null);
  }, [tab]);
  const [projectSearch, setProjectSearch] = useState('');
  const [projectActionsOpen, setProjectActionsOpen] = useState(false);

  // World Audit & Style Extract
  const [auditResult, setAuditResult] = useState('');
  const [auditHistory, setAuditHistory] = useState<AiGenerationHistoryItem[]>([]);
  const [activeAuditHistId, setActiveAuditHistId] = useState<number | null>(null);
  const [golden3History, setGolden3History] = useState<AiGenerationHistoryItem[]>([]);
  const [activeGolden3HistId, setActiveGolden3HistId] = useState<number | null>(null);
  const [packagingHistory, setPackagingHistory] = useState<AiGenerationHistoryItem[]>([]);
  const [activePackagingHistId, setActivePackagingHistId] = useState<number | null>(null);
  const [assetSnapshots, setAssetSnapshots] = useState<AiGenerationHistoryItem[]>([]);
  const [previewingSnapshot, setPreviewingSnapshot] = useState<{
    id: number;
    createdAt: string;
    prePreviewContent: string;
  } | null>(null);
  const [showCharModeModal, setShowCharModeModal] = useState(false);
  const [webSearchOptIn, setWebSearchOptIn] = useState<boolean>(() => readWebSearchPref('moshu:web_search:assets'));
  const [entityRefineWebSearch, setEntityRefineWebSearch] = useState<boolean>(() => readWebSearchPref('moshu:web_search:entity_refine'));
  const [wizWebSearch, setWizWebSearch] = useState<boolean>(() => readWebSearchPref('moshu:web_search:wizard'));
  useEffect(() => { saveWebSearchPref('moshu:web_search:assets', webSearchOptIn); }, [webSearchOptIn]);
  useEffect(() => { saveWebSearchPref('moshu:web_search:entity_refine', entityRefineWebSearch); }, [entityRefineWebSearch]);
  useEffect(() => { saveWebSearchPref('moshu:web_search:wizard', wizWebSearch); }, [wizWebSearch]);
  useEffect(() => {
    setPreviewingSnapshot(null);
  }, [project?.id]);
  const [assetHistoryOpen, setAssetHistoryOpen] = useState(false);
  const [guardStatus, setGuardStatus] = useState<GuardStatus | null>(null);
  const [guardModalOpen, setGuardModalOpen] = useState(false);
  const [guardModalMode, setGuardModalMode] = useState<SafetyGuardModalMode>('snapshots');
  const [guardImpact, setGuardImpact] = useState<GuardImpactPreviewResult | null>(null);
  const [guardImpactLoading, setGuardImpactLoading] = useState(false);
  const [guardPostCheck, setGuardPostCheck] = useState<GuardPostCheckResult | null>(null);
  const [guardPendingSave, setGuardPendingSave] = useState<(() => Promise<void>) | null>(null);
  const [guardSnapshots, setGuardSnapshots] = useState<GuardBatchSnapshot[]>([]);
  const [guardSnapshotsLoading, setGuardSnapshotsLoading] = useState(false);
  const [assetHistorySaving, setAssetHistorySaving] = useState(false);
  const [assetHistoryRestoring, setAssetHistoryRestoring] = useState(false);
  const [styleSamples, setStyleSamples] = useState('');
  const [auditPanelWidth, setAuditPanelWidth] = useState<number>(() => {
    try {
      const n = Number(localStorage.getItem('moshu:auditPanelWidth'));
      if (!Number.isNaN(n) && n >= 260 && n <= 820) return n;
    } catch {}
    return 400;
  });
  const [chaptersListWidth, setChaptersListWidth] = useState<number>(() => {
    try {
      const n = Number(localStorage.getItem('moshu:chaptersListWidth'));
      if (!Number.isNaN(n) && n >= 220 && n <= 640) return n;
    } catch {}
    return 320;
  });

  const startDragAuditWidth = (e: React.MouseEvent) => {
    e.preventDefault();
    const startX = e.clientX;
    const startW = auditPanelWidth;
    let latest = startW;
    document.body.style.cursor = 'col-resize';
    document.body.style.userSelect = 'none';
    const onMove = (ev: MouseEvent) => {
      latest = Math.max(260, Math.min(Math.max(820, Math.floor(window.innerWidth * 0.55)), startW + (startX - ev.clientX)));
      setAuditPanelWidth(latest);
    };
    const onUp = () => {
      document.body.style.cursor = '';
      document.body.style.userSelect = '';
      try {
        localStorage.setItem('moshu:auditPanelWidth', String(Math.round(latest)));
      } catch {}
      window.removeEventListener('mousemove', onMove);
      window.removeEventListener('mouseup', onUp);
    };
    window.addEventListener('mousemove', onMove);
    window.addEventListener('mouseup', onUp);
  };

  const startDragChaptersWidth = (e: React.MouseEvent) => {
    e.preventDefault();
    const startX = e.clientX;
    const startW = chaptersListWidth;
    let latest = startW;
    document.body.style.cursor = 'col-resize';
    document.body.style.userSelect = 'none';
    const onMove = (ev: MouseEvent) => {
      latest = Math.max(220, Math.min(Math.max(640, Math.floor(window.innerWidth * 0.5)), startW + (ev.clientX - startX)));
      setChaptersListWidth(latest);
    };
    const onUp = () => {
      document.body.style.cursor = '';
      document.body.style.userSelect = '';
      try {
        localStorage.setItem('moshu:chaptersListWidth', String(Math.round(latest)));
      } catch {}
      window.removeEventListener('mousemove', onMove);
      window.removeEventListener('mouseup', onUp);
    };
    window.addEventListener('mousemove', onMove);
    window.addEventListener('mouseup', onUp);
  };

  // Create modal state
  const [showCreate, setShowCreate] = useState(false);
  const [newTitle, setNewTitle] = useState('');
  const [newGenre, setNewGenre] = useState('玄幻');
  const [newStyle, setNewStyle] = useState('极简升级型');
  const [newLogline, setNewLogline] = useState('');

  // Chapter state
  const [selectedChapter, setSelectedChapter] = useState<Chapter | null>(null);
  const [newChNum, setNewChNum] = useState(1);
  const [newChTitle, setNewChTitle] = useState('');

  // Lorebook & Pacing Radar state
  const [entities, setEntities] = useState<LorebookEntity[]>([]);
  const [entityCat, setEntityCat] = useState<string>('');
  const [newEntName, setNewEntName] = useState('');
  const [newEntCat, setNewEntCat] = useState<LorebookEntity['category']>('角色');
  const [newEntStatus, setNewEntStatus] = useState('活跃');
  const [newEntDesc, setNewEntDesc] = useState('');
  const [newEntEffCh, setNewEntEffCh] = useState(0);
  const [relations, setRelations] = useState<EntityRelation[]>([]);
  const [relSourceId, setRelSourceId] = useState<number | ''>('');
  const [relTargetId, setRelTargetId] = useState<number | ''>('');
  const [relType, setRelType] = useState('师徒');
  const [relEffCh, setRelEffCh] = useState(0);
  const [showGraphModal, setShowGraphModal] = useState(false);
  const [graphChapterNum, setGraphChapterNum] = useState<number>(9999);
  const [showDiagChapters, setShowDiagChapters] = useState<boolean>(false);
  const [graphNodes, setGraphNodes] = useState<LorebookEntity[]>([]);
  const [graphEdges, setGraphEdges] = useState<EntityRelation[]>([]);
  const [graphLoading, setGraphLoading] = useState(false);
  const [selectedGraphNodeId, setSelectedGraphNodeId] = useState<number | null>(null);
  const graphReqSeqRef = useRef<number>(0);

  const [dirtyTabs, setDirtyTabs] = useState<Partial<Record<AssetTab, boolean>>>({});
  const mountedRef = useRef(true);
  const projectReqSeqRef = useRef<number>(0);
  const [golden3, setGolden3] = useState<Golden3Report | null>(null);
  const [packagingResult, setPackagingResult] = useState<string | null>(null);
  const [radar, setRadar] = useState<PacingRadar | null>(null);

  // Ledger & Analytics & V4.0 state
  const [ledger, setLedger] = useState<LedgerItem[]>([]);
  const [ledgerTxs, setLedgerTxs] = useState<LedgerTransaction[]>([]);
  const [ledName, setLedName] = useState('');
  const [ledCat, setLedCat] = useState<LedgerItem['category']>('货币资产');
  const [ledNum, setLedNum] = useState(0);
  const [ledUnit, setLedUnit] = useState('');
  const [ledText, setLedText] = useState('');
  const [txItemName, setTxItemName] = useState('');
  const [txDelta, setTxDelta] = useState<string>('');
  const [txReason, setTxReason] = useState('');
  const [analytics, setAnalytics] = useState<StoryAnalytics | null>(null);
  const [pacingWave, setPacingWave] = useState<PacingWaveReport | null>(null);
  const [analyticsLoading, setAnalyticsLoading] = useState(false);
  const analyticsReqSeqRef = useRef(0);
  const analyticsLoadedPidRef = useRef<number | null>(null);
  const lastProjectFetchRef = useRef<{ id: number; at: number } | null>(null);
  const [foreshadowDashboard, setForeshadowDashboard] = useState<ForeshadowDashboard | null>(null);

  // V4.0 Author Style Clone Exemplars & Character Voices
  const [authorExemplars, setAuthorExemplars] = useState<AuthorExemplar[]>([]);
  const [exLabel, setExLabel] = useState('');
  const [exScene, setExScene] = useState<StyleSceneKey>('global');
  const [exExcerpt, setExExcerpt] = useState('');

  const [charVoices, setCharVoices] = useState<CharacterVoice[]>([]);
  const [showVoicesPanel, setShowVoicesPanel] = useState(false);
  const [voiceName, setVoiceName] = useState('');
  const [voicePattern, setVoicePattern] = useState('');
  const [voiceCatch, setVoiceCatch] = useState('');
  const [voiceTaboo, setVoiceTaboo] = useState('');
  const [voiceAddrRaw, setVoiceAddrRaw] = useState('');
  const [voiceSampleRaw, setVoiceSampleRaw] = useState('');

  // 5-Step Onboarding Wizard
  const [showWizard, setShowWizard] = useState(false);
  const [showGuidedWizard, setShowGuidedWizard] = useState(false);
  const [wizStep, setWizStep] = useState(1);
  const [wizTitle, setWizTitle] = useState('');
  const [wizGenre, setWizGenre] = useState('玄幻');
  const [wizLogline, setWizLogline] = useState('');
  const [wizProjId, setWizProjId] = useState<number | null>(null);
  const [wizContent, setWizContent] = useState('');
  const [wizChatInput, setWizChatInput] = useState('');
  const [wizLog, setWizLog] = useState('');
  const [wizGeneratingField, setWizGeneratingField] = useState<'world_bible' | 'character_matrix' | 'total_outline' | null>(null);
  const [wizStepByProj, setWizStepByProj] = useState<Record<number, number>>({});

  const openWizardForProject = (target?: NovelProject | null) => {
    if (generating) {
      setShowWizard(true);
      return;
    }
    if (target) {
      const savedStep = wizStepByProj[target.id];
      const nextStep =
        savedStep ??
        (!target.world_bible?.trim()
          ? 2
          : !target.character_matrix?.trim()
            ? 3
            : !target.total_outline?.trim()
              ? 4
              : 2);
      const assetMap = { 2: 'world_bible', 3: 'character_matrix', 4: 'total_outline' } as const;
      setWizProjId(target.id);
      setWizTitle(target.title);
      setWizGenre(target.genre);
      setWizLogline(target.logline || '');
      setWizStep(nextStep);
      setWizLog('');
      setWizChatInput('');
      if (nextStep >= 2 && nextStep <= 4) {
        setWizContent(target[assetMap[nextStep as 2 | 3 | 4]] || '');
      } else {
        setWizContent('');
      }
    }
    setShowWizard(true);
  };

  const applyPendingWizardPrefill = (): boolean => {
    try {
      const raw = sessionStorage.getItem('moshu:wizard_prefill');
      if (!raw) return false;
      sessionStorage.removeItem('moshu:wizard_prefill');
      const parsed = JSON.parse(raw) as { title?: string; genre?: string; logline?: string };
      if (!parsed || (!parsed.title && !parsed.genre && !parsed.logline)) return false;
      setWizStep(1);
      setWizProjId(null);
      setWizTitle((parsed.title || '').trim().slice(0, 40));
      setWizGenre((parsed.genre || '玄幻').trim().slice(0, 20));
      setWizLogline((parsed.logline || '').trim().slice(0, 950));
      setWizContent('');
      setWizChatInput('');
      setWizLog('');
      setShowWizard(true);
      return true;
    } catch {
      return false;
    }
  };

  const openWizard = () => {
    if (!generating && applyPendingWizardPrefill()) {
      return;
    }
    if (!generating && project && wizProjId !== project.id) {
      openWizardForProject(project);
      return;
    }
    setShowWizard(true);
  };

  const resetWizard = () => {
    if (generating) return;
    setWizStep(1);
    setWizTitle('');
    setWizGenre('玄幻');
    setWizLogline('');
    setWizProjId(null);
    setWizContent('');
    setWizChatInput('');
    setWizLog('');
  };

  const goToWizStep = async (targetStep: number, autoSaveCurrent = true) => {
    if (generating || targetStep === wizStep) return;
    if (targetStep >= 2 && !wizProjId) {
      setWizLog('请先在第 1 步创建项目后再进入后续步骤');
      return;
    }
    const assetMap = { 2: 'world_bible', 3: 'character_matrix', 4: 'total_outline' } as const;
    if (autoSaveCurrent && wizProjId && wizStep >= 2 && wizStep <= 4 && wizContent.trim()) {
      const currentField = assetMap[wizStep as 2 | 3 | 4];
      await api.updateProject(wizProjId, { [currentField]: wizContent });
      if (wizStep === 3) {
        await api.extractEntitiesFromAssets(wizProjId).catch(() => {});
      }
      await loadProjectDetail(wizProjId);
    }
    setWizStep(targetStep);
    if (wizProjId) {
      setWizStepByProj((prev) => ({ ...prev, [wizProjId]: targetStep }));
    }
    setWizLog('');
    if (targetStep >= 2 && targetStep <= 4 && wizProjId) {
      const targetField = assetMap[targetStep as 2 | 3 | 4];
      const detail = project?.id === wizProjId ? project : await api.getProject(wizProjId);
      setWizContent(detail[targetField] || '');
    }
  };

  const showToast = (msg: string) => {
    globalToast.success(msg);
  };

  const hydrateProjectFromCache = useCallback((id: number): { hasMeta: boolean; allFresh: boolean } => {
    const metaHit = peekApiCache<NovelProject>(`proj:${id}:meta`, 60_000);
    if (!metaHit) return { hasMeta: false, allFresh: false };
    const chHit = peekApiCache<Chapter[]>(`proj:${id}:chapters:meta`, 60_000);
    const entHit = peekApiCache<LorebookEntity[]>(`proj:${id}:entities:all`, 60_000);
    const radarHit = peekApiCache<PacingRadar>(`proj:${id}:radar`, 60_000);
    const graphHit = peekApiCache<{ nodes: LorebookEntity[]; edges: EntityRelation[] }>(`proj:${id}:graph:9999`, 60_000);
    const ledgerHit = peekApiCache<LedgerItem[]>(`proj:${id}:ledger`, 60_000);
    const txHit = peekApiCache<LedgerTransaction[]>(`proj:${id}:ledger:tx:80`, 60_000);
    const fsHit = peekApiCache<ForeshadowDashboard | null>(`proj:${id}:foreshadow`, 60_000);
    const exHit = peekApiCache<AuthorExemplar[]>(`proj:${id}:exemplars`, 60_000);
    const vcHit = peekApiCache<CharacterVoice[]>(`proj:${id}:voices`, 60_000);
    const guardHit = peekApiCache<GuardStatus>(`proj:${id}:guard`, 30_000);
    const anHit = peekApiCache<StoryAnalytics | null>(`proj:${id}:analytics`, 60_000);
    const pwHit = peekApiCache<PacingWaveReport | null>(`proj:${id}:pacing_wave`, 60_000);
    const chapters = chHit?.data || metaHit.data.chapters || [];
    const detail: NovelProject = { ...metaHit.data, chapters };
    setProject(detail);
    if (entHit) setEntities(entHit.data);
    if (radarHit) setRadar(radarHit.data);
    if (graphHit) {
      setRelations(graphHit.data.edges);
      setGraphNodes(graphHit.data.nodes);
      setGraphEdges(graphHit.data.edges);
    }
    if (ledgerHit) setLedger(ledgerHit.data);
    if (txHit) setLedgerTxs(txHit.data);
    if (fsHit) setForeshadowDashboard(fsHit.data);
    if (exHit) setAuthorExemplars(exHit.data);
    if (vcHit) setCharVoices(vcHit.data);
    if (guardHit) setGuardStatus(guardHit.data);
    if (anHit && pwHit) {
      setAnalytics(anHit.data);
      setPacingWave(pwHit.data);
      analyticsLoadedPidRef.current = id;
    } else {
      analyticsLoadedPidRef.current = null;
    }
    setAnalyticsLoading(false);
    setDirtyTabs({});
    setNewChNum(chapters.length > 0 ? chapters[chapters.length - 1].chapter_num + 1 : 1);
    setSelectedChapterIds((prev) => {
      const alive = new Set(chapters.map((c) => c.id));
      return prev.filter((cid) => alive.has(cid));
    });
    setSelectedChapter((prev) => {
      if (chapters.length === 0) return null;
      if (!prev) return chapters[0];
      return chapters.find((c) => c.id === prev.id) || chapters[0];
    });
    lastProjectFetchRef.current = { id, at: Date.now() };
    const allFresh = Boolean(
      metaHit.fresh &&
      chHit?.fresh &&
      entHit?.fresh &&
      radarHit?.fresh &&
      graphHit?.fresh &&
      ledgerHit?.fresh &&
      txHit?.fresh &&
      fsHit?.fresh &&
      exHit?.fresh &&
      vcHit?.fresh
    );
    return { hasMeta: true, allFresh };
  }, []);

  const loadProjects = async () => {
    const cachedList = peekApiCache<NovelProject[]>('projects:list', 60_000);
    if (cachedList?.data?.length) {
      setProjects(cachedList.data);
      if (!activeProjectId) onSelectProject(cachedList.data[0].id);
      if (cachedList.fresh) return;
    }
    const list = await api.listProjects();
    setProjects(list);
    if (!activeProjectId && list.length > 0) {
      onSelectProject(list[0].id);
    }
  };

  const loadProjectDetail = async (id: number) => {
    const cached = hydrateProjectFromCache(id);
    if (cached.allFresh) return;
    const seq = ++projectReqSeqRef.current;
    const [
      detail,
      entList,
      radarData,
      graphData,
      ledgerData,
      txList,
      fsData,
      exemplarList,
      voiceList,
    ] = await Promise.all([
      Promise.all([api.getProject(id, { includeChapters: false }), api.getProjectChaptersMeta(id)]).then(([p, chs]) => ({ ...p, chapters: chs })),
      api.listEntities(id),
      api.getPacingRadar(id),
      graphApi.getGraph(id),
      proApi.listLedger(id),
      v4Api.listLedgerTransactions(id).catch(() => []),
      v4Api.getForeshadowDashboard(id).catch(() => null),
      v4Api.listAuthorExemplars(id).catch(() => []),
      v4Api.listCharacterVoices(id).catch(() => []),
    ]);
    if (!mountedRef.current || projectReqSeqRef.current !== seq) return;
    lastProjectFetchRef.current = { id, at: Date.now() };
    analyticsLoadedPidRef.current = null;
    analyticsReqSeqRef.current += 1;
    setAnalytics(null);
    setPacingWave(null);
    setAnalyticsLoading(false);
    setProject(detail);
    setEntities(entList);
    setRadar(radarData);
    setRelations(graphData.edges);
    setGraphNodes(graphData.nodes);
    setGraphEdges(graphData.edges);
    setLedger(ledgerData);
    setLedgerTxs(txList);
    setForeshadowDashboard(fsData);
    setAuthorExemplars(exemplarList);
    setCharVoices(voiceList);
    setDirtyTabs({});
    const chapters = detail.chapters || [];
    setNewChNum(chapters.length > 0 ? chapters[chapters.length - 1].chapter_num + 1 : 1);
    setSelectedChapterIds((prev) => {
      const alive = new Set(chapters.map((c) => c.id));
      return prev.filter((id) => alive.has(id));
    });
    setSelectedChapter((prev) => {
      if (chapters.length === 0) return null;
      if (!prev) return chapters[0];
      return chapters.find((c) => c.id === prev.id) || chapters[0];
    });
  };

  const ensureChapterDetailLoaded = (ch: Chapter | null | undefined, pidOverride?: number) => {
    const pid = pidOverride ?? project?.id;
    if (!pid || !ch) return;
    const mf = ch as { has_content?: boolean; has_outline?: boolean; has_summary?: boolean };
    const needsDetail = Boolean(
      (mf.has_content && ch.content === undefined) ||
      (mf.has_outline && ch.outline === undefined) ||
      (mf.has_summary && ch.summary === undefined)
    );
    if (!needsDetail) return;
    api.getChapterDetail(pid, ch.id).then((full) => {
      if (!mountedRef.current) return;
      setSelectedChapter((prev) => (prev?.id === full.id ? { ...prev, ...full } : prev));
      setProject((prev) => {
        if (!prev || prev.id !== pid || !Array.isArray(prev.chapters)) return prev;
        return { ...prev, chapters: prev.chapters.map((x) => (x.id === full.id ? { ...x, ...full } : x)) };
      });
    }).catch(() => {});
  };

  useEffect(() => {
    if (project?.id && selectedChapter) ensureChapterDetailLoaded(selectedChapter, project.id);
  }, [project?.id, selectedChapter?.id]);

  const openWizardRef = useRef(openWizard);
  openWizardRef.current = openWizard;

  useEffect(() => {
    mountedRef.current = true;
    loadProjects().catch(() => {});
    // Consume wizard prefill immediately when ProjectAssetsView mounts lazily via MarketIntel jump
    applyPendingWizardPrefill();
    const onOpenWiz = () => {
      openWizardRef.current();
    };
    window.addEventListener('moshu:open-wizard', onOpenWiz);
    return () => {
      mountedRef.current = false;
      window.removeEventListener('moshu:open-wizard', onOpenWiz);
    };
  }, []);

  const loadProjectAiHistories = useCallback(
    async (pid: number, selectLatest?: 'world_audit' | 'golden_3' | 'packaging') => {
      try {
        const [audRes, g3Res, pkgRes] = await Promise.all([
          aiHistoryApi.list({ kind: 'world_audit', project_id: pid, limit: 20 }).catch(() => ({ items: [] })),
          aiHistoryApi.list({ kind: 'golden_3', project_id: pid, limit: 15 }).catch(() => ({ items: [] })),
          aiHistoryApi.list({ kind: 'packaging', project_id: pid, limit: 15 }).catch(() => ({ items: [] })),
        ]);
        if (!mountedRef.current) return;
        const audItems = audRes.items || [];
        const g3Items = g3Res.items || [];
        const pkgItems = pkgRes.items || [];
        setAuditHistory(audItems);
        if (audItems.length > 0) {
          if (selectLatest === 'world_audit') {
            setActiveAuditHistId(audItems[0].id);
          } else {
            setAuditResult((prev) => (prev ? prev : audItems[0].content));
            setActiveAuditHistId((prev) => (prev ? prev : audItems[0].id));
          }
        }
        setGolden3History(g3Items);
        if (selectLatest === 'golden_3' && g3Items.length > 0) {
          setActiveGolden3HistId(g3Items[0].id);
        }
        setPackagingHistory(pkgItems);
        if (selectLatest === 'packaging' && pkgItems.length > 0) {
          setActivePackagingHistId(pkgItems[0].id);
        }
      } catch {
        // non-fatal
      }
    },
    []
  );

  const refreshAssetSnapshots = useCallback(async (pid: number, assetField: AssetTab) => {
    if (!['world_bible', 'character_matrix', 'total_outline', 'volume_outlines', 'style_fingerprint'].includes(assetField)) {
      setAssetSnapshots([]);
      return;
    }
    try {
      const res = await aiHistoryApi.list({ kind: `asset_snapshot:${assetField}`, project_id: pid, limit: 30 });
      if (mountedRef.current) setAssetSnapshots(res.items || []);
    } catch {
      // non-fatal
    }
  }, []);

  useEffect(() => {
    if (!project?.id) {
      setAssetSnapshots([]);
      return;
    }
    // Guard against stale snapshot fetch while switching activeProjectId -> project state catches up
    if (activeProjectId && project.id !== activeProjectId) return;
    const pid = project.id;
    const curTab = tab;
    void refreshAssetSnapshots(pid, curTab);
    if (generating || refiningAsset || dirtyTabs[curTab]) return;
    const isAssetTab = ["world_bible", "character_matrix", "total_outline", "volume_outlines", "style_fingerprint"].includes(curTab);
    if (!isAssetTab && curTab !== "chapters") return;
    const assetKey = isAssetTab ? (curTab as "world_bible" | "character_matrix" | "total_outline" | "volume_outlines" | "style_fingerprint") : null;
    const lastFetch = lastProjectFetchRef.current;
    if (lastFetch && lastFetch.id === pid && Date.now() - lastFetch.at < 30000) return;
    let cancelled = false;
    const chaptersSig = (chs?: Chapter[]) =>
      (chs || []).map((c) => `${c.id}:${c.chapter_num}:${c.title}:${c.updated_at}:${(c.outline || "").length}:${c.word_count}:${c.dirty_flag || 0}`).join("|");
    Promise.all([api.getProject(pid, { includeChapters: false }), api.getProjectChaptersMeta(pid)]).then(([p, chs]) => ({ ...p, chapters: chs })).then((fresh) => {
      lastProjectFetchRef.current = { id: pid, at: Date.now() };
      if (cancelled || !mountedRef.current) return;
      setProject((prev) => {
        if (!prev || prev.id !== pid) return prev;
        const chChanged = chaptersSig(prev.chapters) !== chaptersSig(fresh.chapters);
        const metaChanged =
          (prev.dirty_fields_json || "") !== (fresh.dirty_fields_json || "") ||
          (prev.locked_fields_json || "") !== (fresh.locked_fields_json || "");
        if (assetKey) {
          if (dirtyTabs[assetKey]) {
            if (!chChanged && !metaChanged) return prev;
            return mergeFreshProjectState(prev, fresh, { syncUpdatedAt: false });
          }
          const freshVal = fresh[assetKey] || "";
          if (
            (prev[assetKey] || "") === freshVal &&
            (prev.updated_at || "") === (fresh.updated_at || "") &&
            !chChanged &&
            !metaChanged
          ) {
            return prev;
          }
          return mergeFreshProjectState(prev, fresh, { assetKey, assetFallback: freshVal });
        }
        if (!chChanged && !metaChanged && (prev.updated_at || "") === (fresh.updated_at || "")) return prev;
        return mergeFreshProjectState(prev, fresh);
      });
    }).catch(() => {});
    return () => { cancelled = true; };
  }, [activeProjectId, project?.id, tab, refreshAssetSnapshots, generating, refiningAsset, dirtyTabs]);

  useEffect(() => {
    if (activeProjectId) {
      const audHit = peekApiCache<{ items: AiGenerationHistoryItem[] }>(`aihist:${activeProjectId}:world_audit:20`, 30_000);
      if (audHit?.data?.items?.length) {
        setAuditHistory(audHit.data.items);
        setAuditResult(audHit.data.items[0].content);
        setActiveAuditHistId(audHit.data.items[0].id);
      } else {
        setAuditResult('');
        setActiveAuditHistId(null);
      }
      setDirtyTabs({});
      setSelectedGraphNodeId(null);
      loadProjectDetail(activeProjectId).catch(() => {});
      void loadProjectAiHistories(activeProjectId);
    } else {
      projectReqSeqRef.current += 1;
      setProject(null);
      setAuditHistory([]);
      setGolden3History([]);
      setPackagingHistory([]);
      setDirtyTabs({});
    }
  }, [activeProjectId, loadProjectAiHistories]);

  useEffect(() => {
    if (tab !== 'analytics' || !project?.id) return;
    const pid = project.id;
    if (analyticsLoadedPidRef.current === pid) return;
    const anHit = peekApiCache<StoryAnalytics | null>(`proj:${pid}:analytics`, 60_000);
    const pwHit = peekApiCache<PacingWaveReport | null>(`proj:${pid}:pacing_wave`, 60_000);
    if (anHit && pwHit) {
      setAnalytics(anHit.data);
      setPacingWave(pwHit.data);
      analyticsLoadedPidRef.current = pid;
      setAnalyticsLoading(false);
      if (anHit.fresh && pwHit.fresh) return;
    }
    const seq = ++analyticsReqSeqRef.current;
    if (!anHit || !pwHit) setAnalyticsLoading(true);
    Promise.all([
      proApi.getAnalytics(pid).catch(() => null),
      v4Api.getPacingWave(pid).catch(() => null),
    ]).then(([analyticsData, waveData]) => {
      if (!mountedRef.current || analyticsReqSeqRef.current !== seq) return;
      setAnalytics(analyticsData);
      setPacingWave(waveData);
      analyticsLoadedPidRef.current = pid;
    }).finally(() => {
      if (!mountedRef.current || analyticsReqSeqRef.current !== seq) return;
      setAnalyticsLoading(false);
    });
  }, [tab, project?.id]);

  const handleCreateProject = async (e: React.FormEvent) => {
    e.preventDefault();
    if (!newTitle.trim()) return;
    const created = await api.createProject({
      title: newTitle.trim(),
      genre: newGenre,
      outline_style: newStyle,
      logline: newLogline.trim(),
    });
    setShowCreate(false);
    setNewTitle('');
    setNewLogline('');
    await loadProjects();
    onSelectProject(created.id);
    showToast(`已立项《${created.title}》，并初始化本地 Markdown 资产目录`);
  };

  const hasDirtyAssets = useMemo(() => Object.values(dirtyTabs).some(Boolean), [dirtyTabs]);
  const maxChapterNum = useMemo(() => {
    const chs = project?.chapters || [];
    const maxCh = chs.reduce((acc, c) => Math.max(acc, c.chapter_num || 0), 0);
    const maxEnt = entities.reduce((acc, e) => Math.max(acc, e.last_updated_chapter || 0), 0);
    return Math.max(maxCh, maxEnt, 1);
  }, [project?.chapters, entities]);

  const filteredProjects = useMemo(() => {
    const q = projectSearch.trim().toLowerCase();
    if (!q) return projects;
    return projects.filter(
      (p) =>
        p.title.toLowerCase().includes(q) ||
        (p.genre || '').toLowerCase().includes(q) ||
        (p.logline || '').toLowerCase().includes(q)
    );
  }, [projects, projectSearch]);

  const filteredEntities = useMemo(
    () => (entityCat ? entities.filter((e) => e.category === entityCat) : entities),
    [entities, entityCat]
  );

  // Temporal GraphRAG Snapshot loader (180ms debounced + request seq guard)
  useEffect(() => {
    if (!showGraphModal || !project?.id) return;
    const seq = ++graphReqSeqRef.current;
    setGraphLoading(true);
    const timer = window.setTimeout(() => {
      graphApi
        .getGraph(project.id, graphChapterNum)
        .then((res) => {
          if (!mountedRef.current || graphReqSeqRef.current !== seq) return;
          setGraphNodes(res.nodes || []);
          setGraphEdges(res.edges || []);
          setSelectedGraphNodeId((prev) =>
            prev && (res.nodes || []).some((n) => n.id === prev) ? prev : null
          );
        })
        .catch(() => {})
        .finally(() => {
          if (mountedRef.current && graphReqSeqRef.current === seq) {
            setGraphLoading(false);
          }
        });
    }, 180);
    return () => window.clearTimeout(timer);
  }, [showGraphModal, project?.id, graphChapterNum]);

  const refreshGuardStatus = useCallback(async (pid: number) => {
    try {
      const st = await guardApi.getStatus(pid);
      if (mountedRef.current) setGuardStatus(st);
    } catch {
      // ignore non-blocking guard status refresh failure
    }
  }, []);

  useEffect(() => {
    if (project?.id) {
      if (activeProjectId && project.id !== activeProjectId) return;
      void refreshGuardStatus(project.id);
    } else {
      setGuardStatus(null);
    }
  }, [activeProjectId, project?.id, refreshGuardStatus]);

  const handleToggleAssetLock = useCallback(
    async (field: string) => {
      if (!project) return;
      const isCurrentlyLocked = Boolean(guardStatus?.locked_fields?.includes(field));
      try {
        await guardApi.setLock(project.id, {
          target_type: 'asset',
          field,
          locked: !isCurrentlyLocked,
        });
        await refreshGuardStatus(project.id);
        showToast(!isCurrentlyLocked ? '已锁定该设定（拦截误改与 AI 覆盖）' : '已解除锁定');
      } catch (e) {
        showToast((e as Error).message || '锁定状态切换失败');
      }
    },
    [project, guardStatus?.locked_fields, refreshGuardStatus]
  );

  const handleToggleChapterLock = useCallback(
    async (ch: Chapter, scope: 'all' | 'outline' | 'content' = 'outline') => {
      if (!project) return;
      const isCurrentlyLocked =
        scope === 'outline'
          ? Boolean(ch.outline_locked || ch.is_locked)
          : scope === 'content'
            ? Boolean(ch.content_locked || ch.is_locked)
            : Boolean(ch.is_locked);
      try {
        await guardApi.setLock(project.id, {
          target_type: 'chapter',
          target_id: ch.id,
          locked: !isCurrentlyLocked,
          scope,
        });
        await loadProjectDetail(project.id);
        await refreshGuardStatus(project.id);
        showToast(!isCurrentlyLocked ? `已锁定第${ch.chapter_num}章${scope === 'outline' ? '细纲' : ''}` : `已解锁第${ch.chapter_num}章`);
      } catch (e) {
        showToast((e as Error).message || '章节锁定切换失败');
      }
    },
    [project, refreshGuardStatus]
  );

  const handlePreviewAssetImpact = useCallback(
    async (field: string) => {
      if (!project) return;
      const text = String((project as unknown as Record<string, unknown>)[field] || '');
      setGuardModalMode('impact');
      setGuardModalOpen(true);
      setGuardImpact(null);
      setGuardImpactLoading(true);
      try {
        const res = await guardApi.previewImpact(project.id, {
          target_type: 'asset',
          target_key: field,
          new_text: text,
        });
        setGuardImpact(res);
        setGuardPendingSave(() => async () => {
          setGuardModalOpen(false);
          await api.updateProject(project.id, { [field]: text });
          await refreshGuardStatus(project.id);
          setDirtyTabs((prev) => ({ ...prev, [field]: false }));
          showToast('已保存并仅对关联下游打上待同步标记');
        });
      } catch (e) {
        showToast((e as Error).message || '波及扫描失败');
        setGuardModalOpen(false);
      } finally {
        setGuardImpactLoading(false);
      }
    },
    [project, refreshGuardStatus]
  );

  const handleClearAssetDirty = useCallback(
    async (field: string) => {
      if (!project) return;
      try {
        await guardApi.clearDirty(project.id, { target_type: 'asset', field });
        await refreshGuardStatus(project.id);
        showToast('已清除上游更新提示');
      } catch (e) {
        showToast((e as Error).message || '清除失败');
      }
    },
    [project, refreshGuardStatus]
  );

  const handleClearChapterDirty = useCallback(
    async (chapterId: number) => {
      if (!project) return;
      try {
        await guardApi.clearDirty(project.id, { target_type: 'chapter', target_id: chapterId });
        await loadProjectDetail(project.id);
        await refreshGuardStatus(project.id);
        showToast('已清除章节待同步标记');
      } catch (e) {
        showToast((e as Error).message || '清除失败');
      }
    },
    [project, refreshGuardStatus]
  );

  const handleOpenDualBiosSnapshots = useCallback(async () => {
    if (!project) return;
    setGuardModalMode('snapshots');
    setGuardModalOpen(true);
    setGuardSnapshotsLoading(true);
    try {
      const res = await guardApi.listBatchSnapshots(project.id, 20);
      setGuardSnapshots(res.items || []);
    } catch (e) {
      showToast((e as Error).message || '加载双 BIOS 快照失败');
    } finally {
      setGuardSnapshotsLoading(false);
    }
  }, [project]);

  const handleCreateDualBiosSnapshot = useCallback(
    async (label: string) => {
      if (!project) return;
      try {
        await guardApi.createBatchSnapshot(project.id, { label, trigger: '手存' });
        const res = await guardApi.listBatchSnapshots(project.id, 20);
        setGuardSnapshots(res.items || []);
        await refreshGuardStatus(project.id);
        showToast('已创建批次级双 BIOS 快照');
      } catch (e) {
        showToast((e as Error).message || '创建快照失败');
      }
    },
    [project, refreshGuardStatus]
  );

  const handleRestoreDualBiosSnapshot = useCallback(
    async (historyId: number) => {
      if (!project) return;
      try {
        const res = await guardApi.restoreBatchSnapshot(historyId);
        await loadProjectDetail(project.id);
        await refreshGuardStatus(project.id);
        const listRes = await guardApi.listBatchSnapshots(project.id, 20);
        setGuardSnapshots(listRes.items || []);
        showToast(`已回滚至快照（恢复 ${res.restored_chapters} 章，并已自动留存恢复前备份）`);
      } catch (e) {
        showToast((e as Error).message || '回滚失败');
      }
    },
    [project, refreshGuardStatus]
  );

  const handleSaveAsset = useCallback(async (skipPostCheck = false) => {
    if (!project || tab === 'chapters' || tab === 'lorebook' || tab === 'ledger' || tab === 'analytics') return;
    setSaving(true);
    try {
      const updated = await api.updateProject(project.id, {
        [tab]: project[tab] || '',
        ...(skipPostCheck ? { skip_post_check: true } : {}),
      });
      if (!mountedRef.current) return;
      setProject(updated);
      setDirtyTabs((prev) => ({ ...prev, [tab]: false }));
      setGuardPostCheck(null);
      setGuardPendingSave(null);
      void refreshGuardStatus(project.id);
      showToast('已保存并同步导出到 Markdown 文件');
    } catch (err) {
      if (err instanceof ApiError && err.status === 423) {
        showToast(err.message || '当前资产已定稿锁定，请先解锁后再保存');
      } else if (err instanceof ApiError && err.status === 409) {
        const d = err.detail as { message?: string; issues?: GuardPostCheckResult['issues'] } | null;
        setGuardPostCheck({
          ok: false,
          level: 'block',
          issues: Array.isArray(d?.issues) ? d!.issues! : [{ code: 'post_check', severity: 'block', message: err.message }],
        });
        setGuardPendingSave(() => async () => {
          setGuardModalOpen(false);
          await handleSaveAsset(true);
        });
        setGuardModalMode('post_check');
        setGuardModalOpen(true);
      } else {
        showToast(`保存失败：${(err as Error).message}`);
      }
    } finally {
      if (mountedRef.current) setSaving(false);
    }
  }, [project, tab, refreshGuardStatus]);

  const handleSaveAssetRef = useRef(handleSaveAsset);
  handleSaveAssetRef.current = handleSaveAsset;

  useEffect(() => {
    const onKeyDown = (e: KeyboardEvent) => {
      if ((e.ctrlKey || e.metaKey) && e.key.toLowerCase() === 's') {
        if (
          project &&
          tab !== 'chapters' &&
          tab !== 'lorebook' &&
          tab !== 'ledger' &&
          tab !== 'analytics'
        ) {
          e.preventDefault();
          void handleSaveAssetRef.current();
        }
      }
    };
    window.addEventListener('keydown', onKeyDown);
    return () => window.removeEventListener('keydown', onKeyDown);
  }, [project, tab]);

  const handleGenerateAsset = async (
    charMode?: 'lock_existing' | 'expand_new' | 'full_replace',
    appendMode?: boolean
  ) => {
    if (!project || tab === 'chapters' || tab === 'style_fingerprint' || tab === 'lorebook' || tab === 'ledger' || tab === 'analytics') return;
    const targetPid = project.id;
    const targetTab = tab;
    const instr = extraInstruction;
    const isExpandNew = targetTab === 'character_matrix' && charMode === 'expand_new';
    const isAppend = Boolean(appendMode) && ['world_bible', 'total_outline', 'volume_outlines'].includes(targetTab);
    const keepExistingDuringStream = isExpandNew || isAppend;
    const prevBaseContent = keepExistingDuringStream ? String(project[targetTab as keyof NovelProject] || '').trim() : '';
    setPreviewingSnapshot(null);
    setGenerating(true);
    if (!keepExistingDuringStream) {
      setProject((prev) => (prev && prev.id === targetPid ? { ...prev, [targetTab]: '' } : prev));
    }
    try {
      let doneFired = false;
      const body: Record<string, unknown> = { asset_type: targetTab, extra_instruction: instr };
      if (targetTab === 'character_matrix' && charMode) {
        body.char_mode = charMode;
      }
      if (isAppend) {
        body.append_mode = true;
      }
      if (webSearchOptIn) {
        body.enable_web_search = true;
      }
      setLiveAssetSpeed(null);
      await streamSSE(
        `/api/projects/${targetPid}/generate-asset`,
        body,
        (token) => {
          if (keepExistingDuringStream && prevBaseContent) return;
          setProject((prev) => (prev && prev.id === targetPid ? { ...prev, [targetTab]: (prev[targetTab] || '') + token } : prev));
        },
        async (full) => {
          doneFired = true;
          setProject((prev) => (prev && prev.id === targetPid ? { ...prev, [targetTab]: full } : prev));
          setDirtyTabs((prev) => ({ ...prev, [targetTab]: false }));
          void refreshAssetSnapshots(targetPid, targetTab);
          void refreshGuardStatus(targetPid);
          let toastMsg = '生成完成并已自动保存 + 同步 Markdown';
          try {
            invalidateProjectCache(targetPid);
            const fresh = await api.getProject(targetPid);
            if (mountedRef.current) {
              setProject((prev) => (prev && prev.id === targetPid ? mergeFreshProjectState(prev, fresh, { assetKey: targetTab, assetFallback: full }) : prev));
            }
            if (targetTab === 'volume_outlines') {
              const outlinedCnt = (fresh.chapters || []).filter((c) => c.outline?.trim()).length;
              if (outlinedCnt > 0) {
                toastMsg = `分卷大纲已更新并保存；已有 ${outlinedCnt} 章细纲未被自动覆盖（如需按新分卷重写请前往「章节与诊断」）`;
              }
            }
          } catch {}
          showToast(toastMsg);
        },
        undefined,
        (snap) => {
          if (mountedRef.current) setLiveAssetSpeed(snap);
        }
      );
      if (!doneFired) {
        try {
          const fresh = await api.getProject(targetPid);
          if (mountedRef.current) {
            setProject((prev) => (prev && prev.id === targetPid ? mergeFreshProjectState(prev, fresh, { assetKey: targetTab, assetFallback: '' }) : prev));
            setDirtyTabs((prev) => ({ ...prev, [targetTab]: false }));
          }
        } catch {}
        void refreshAssetSnapshots(targetPid, targetTab);
      }
    } catch (err) {
      showToast(`生成失败：${(err as Error).message}`);
      try {
        const fresh = await api.getProject(targetPid);
        if (mountedRef.current) {
          setProject((prev) => (prev && prev.id === targetPid ? mergeFreshProjectState(prev, fresh, { assetKey: targetTab, assetFallback: '' }) : prev));
        }
      } catch {}
      void refreshAssetSnapshots(targetPid, targetTab);
    } finally {
      setGenerating(false);
      setLiveAssetSpeed(null);
    }
  };

  const handleAuditWorld = async () => {
    if (!project) return;
    setGenerating(true);
    setAuditResult('');
    setLiveAssetSpeed(null);
    try {
      await streamSSE(
        `/api/projects/${project.id}/audit-world`,
        webSearchOptIn ? { extra_focus: extraInstruction, enable_web_search: true } : { extra_focus: extraInstruction },
        (token) => setAuditResult((prev) => prev + token),
        async () => {
          await loadProjectAiHistories(project.id, 'world_audit');
        },
        undefined,
        (snap) => {
          if (mountedRef.current) setLiveAssetSpeed(snap);
        }
      );
    } catch (err) {
      showToast(`排雷失败：${(err as Error).message}`);
    } finally {
      setGenerating(false);
      setLiveAssetSpeed(null);
    }
  };

  const handleExtractStyle = async () => {
    if (!project || styleSamples.trim().length < 50) {
      showToast('请先粘贴至少 50 字的标杆文风样本');
      return;
    }
    setGenerating(true);
    setLiveAssetSpeed(null);
    const target = styleExtractTarget;
    if (target !== 'all') {
      setActiveStyleScene(target);
    } else {
      setStyleStreamRaw('');
    }
    try {
      let acc = '';
      await streamSSE(
        `/api/projects/${project.id}/extract-style`,
        { samples: styleSamples, scene_type: target },
        (token) => {
          acc += token;
          if (target === 'all') {
            setStyleStreamRaw(acc);
          } else {
            setProject((prev) => {
              if (!prev) return prev;
              const parsed = parseStyleScenes(prev.style_fingerprint || '');
              parsed[target] = acc;
              return { ...prev, style_fingerprint: serializeStyleScenes(parsed) };
            });
          }
        },
        async () => {
          setStyleStreamRaw('');
          invalidateProjectCache(project.id);
          await loadProjectDetail(project.id);
          showToast(target === 'all' ? '全场景文风指纹已拆解并保存！' : '指定场景文风指纹已提取并保存！');
        },
        undefined,
        (snap) => {
          if (mountedRef.current) setLiveAssetSpeed(snap);
        }
      );
    } catch (err) {
      showToast(`提取失败：${(err as Error).message}`);
    } finally {
      setGenerating(false);
      setLiveAssetSpeed(null);
    }
  };

  const handleCreateChapter = async () => {
    if (!project) return;
    const ch = await api.createChapter(project.id, {
      chapter_num: newChNum,
      title: newChTitle.trim() || `第${newChNum}章`,
      outline: '',
      content: '',
    });
    setNewChTitle('');
    await loadProjectDetail(project.id);
    setSelectedChapter(ch);
  };

  const handleSaveChapter = async (skipPostCheck = false) => {
    if (!project || !selectedChapter) return;
    setSaving(true);
    try {
      const ch = await api.updateChapter(project.id, selectedChapter.id, {
        title: selectedChapter.title,
        outline: selectedChapter.outline,
        summary: selectedChapter.summary,
        ...(skipPostCheck ? { skip_post_check: true } : {}),
      });
      setSelectedChapter(ch);
      setGuardPostCheck(null);
      setGuardPendingSave(null);
      await loadProjectDetail(project.id);
      showToast('章纲与摘要已保存并同步 Markdown');
    } catch (err) {
      if (err instanceof ApiError && err.status === 423) {
        showToast(err.message || '本章已锁定，请先解锁后再保存');
      } else if (err instanceof ApiError && err.status === 409) {
        const d = err.detail as { message?: string; issues?: GuardPostCheckResult['issues'] } | null;
        setGuardPostCheck({
          ok: false,
          level: 'block',
          issues: Array.isArray(d?.issues) ? d!.issues! : [{ code: 'post_check', severity: 'block', message: err.message }],
        });
        setGuardPendingSave(() => async () => {
          setGuardModalOpen(false);
          await handleSaveChapter(true);
        });
        setGuardModalMode('post_check');
        setGuardModalOpen(true);
      } else {
        showToast(`保存章节失败：${(err as Error).message}`);
      }
    } finally {
      setSaving(false);
    }
  };

  const outlineVolumeGroups = useMemo(
    () => buildOutlineVolumeGroups(project?.volume_outlines || '', project?.chapters || []),
    [project?.volume_outlines, project?.chapters]
  );
  const allOutlineStages = useMemo(() => flattenStages(outlineVolumeGroups), [outlineVolumeGroups]);
  const activeOutlineStage = useMemo(
    () => allOutlineStages.find((st) => st.id === activeStageId) || allOutlineStages[0] || null,
    [allOutlineStages, activeStageId]
  );

  useEffect(() => {
    if (!outlineDeepLink || !project || project.id !== outlineDeepLink.projectId) return;
    setTab('chapters');
    let targetStage: OutlineStage | null = null;
    if (outlineDeepLink.stageStart && outlineDeepLink.stageEnd) {
      targetStage = allOutlineStages.find((st) => st.startChapter === outlineDeepLink.stageStart && st.endChapter === outlineDeepLink.stageEnd) || null;
    }
    if (!targetStage && outlineDeepLink.chapterNum) {
      targetStage = findStageForChapter(allOutlineStages, outlineDeepLink.chapterNum);
    }
    if (targetStage) setActiveStageId(targetStage.id);
    if (outlineDeepLink.chapterNum) {
      const ch = (project.chapters || []).find((c) => c.chapter_num === outlineDeepLink.chapterNum);
      if (ch) setSelectedChapter(ch);
    }
    onConsumeOutlineDeepLink?.();
  }, [outlineDeepLink, project, allOutlineStages, onConsumeOutlineDeepLink]);

  const handleBatchGenerateStage = async (stage: OutlineStage) => {
    if (!project || batchGenerating) return;
    setBatchGenerating(true);
    try {
      const count = Math.min(10, Math.max(3, stage.endChapter - stage.startChapter + 1));
      const res = await api.batchChapterOutlines(project.id, {
        start_chapter: stage.startChapter,
        count,
        extra_instruction: extraInstruction || `围绕阶段「${stage.title}」生成连贯章纲，保证爽点与情绪波峰波谷`,
        auto_create_chapters: true,
        overwrite_existing: batchOverwriteExisting,
      });
      await loadProjectDetail(project.id);
      void refreshGuardStatus(project.id);
      setActiveStageId(stage.id);
      const createdCnt = res.created_chapters?.length ?? 0;
      const updatedCnt = res.updated_chapters?.length ?? 0;
      const skipLockedCnt = res.skipped_locked?.length ?? 0;
      const skipExistCnt = res.skipped_existing?.length ?? 0;
      showToast(
        `第 ${stage.startChapter}–${stage.startChapter + count - 1} 章完成：新建 ${createdCnt} / 覆盖 ${updatedCnt} / 跳过已锁 ${skipLockedCnt} / 跳过已有 ${skipExistCnt}`
      );
    } catch (err) {
      showToast(`阶段批量生成失败：${(err as Error).message}`);
    } finally {
      setBatchGenerating(false);
    }
  };

  const openBatchClearModal = (scope?: { label: string; chapterNumbers?: number[]; chapterIds?: number[] }) => {
    if (!project || clearingOutlines) return;
    const allChs = project.chapters || [];
    if (allChs.length === 0) {
      showToast('当前项目暂无章节');
      return;
    }
    if (scope) {
      setBatchClearScope(scope);
    } else if (selectedChapterIds.length > 0) {
      setBatchClearScope({ label: `已勾选的 ${selectedChapterIds.length} 章`, chapterIds: [...selectedChapterIds] });
    } else {
      setBatchClearScope({ label: `全部章节（共 ${allChs.length} 章）` });
    }
    setBatchClearMode('clear_outlines');
    setShowBatchClearModal(true);
  };

  const handleClearStageUnlockedOutlines = (stage: OutlineStage) => {
    const nums: number[] = [];
    for (let n = stage.startChapter; n <= stage.endChapter; n++) nums.push(n);
    openBatchClearModal({ label: `本阶段第 ${stage.startChapter}–${stage.endChapter} 章`, chapterNumbers: nums });
  };

  const handleConfirmBatchClear = async () => {
    if (!project || !batchClearScope || clearingOutlines) return;
    const targetPid = project.id;
    setClearingOutlines(true);
    try {
      const payload: { chapter_numbers?: number[]; chapter_ids?: number[]; delete_empty_chapters: boolean } = {
        delete_empty_chapters: batchClearMode === 'delete_empty_chapters',
      };
      if (batchClearScope.chapterIds && batchClearScope.chapterIds.length > 0) {
        payload.chapter_ids = batchClearScope.chapterIds;
      }
      if (batchClearScope.chapterNumbers && batchClearScope.chapterNumbers.length > 0) {
        payload.chapter_numbers = batchClearScope.chapterNumbers;
      }
      const res = await api.clearUnlockedOutlines(targetPid, payload);
      const fresh = await api.getProject(targetPid);
      const freshChapters = fresh.chapters || [];
      setProject((prev) => (prev && prev.id === targetPid ? mergeFreshProjectState(prev, fresh) : prev));
      setSelectedChapter((prev) => {
        if (freshChapters.length === 0) return null;
        if (!prev) return freshChapters[0];
        return freshChapters.find((c) => c.id === prev.id) || freshChapters[0];
      });
      setSelectedChapterIds((prev) => {
        const alive = new Set(freshChapters.map((c) => c.id));
        return prev.filter((id) => alive.has(id));
      });
      void refreshGuardStatus(targetPid);
      setShowBatchClearModal(false);
      const skipLockedCnt = res.skipped_locked?.length ?? 0;
      const skipProseCnt = res.skipped_has_content?.length ?? 0;
      if (batchClearMode === 'delete_empty_chapters') {
        showToast(`已删除 ${res.deleted_count ?? 0} 章 / 跳过已锁 ${skipLockedCnt} / 跳过有正文 ${skipProseCnt}`);
      } else {
        showToast(`已清空 ${res.cleared_count} 章细纲 / 跳过已锁 ${skipLockedCnt} / 跳过有正文 ${skipProseCnt}`);
      }
    } catch (err) {
      showToast(`批量清除失败：${(err as Error).message}`);
    } finally {
      setClearingOutlines(false);
    }
  };

  const handleClearSingleChapterOutline = async () => {
    if (!project || !selectedChapter) return;
    if (selectedChapter.outline_locked || selectedChapter.is_locked) {
      showToast('本章细纲已锁定，请先解锁后再清空');
      return;
    }
    if (!selectedChapter.outline?.trim()) return;
    if (!window.confirm(`确认清空第 ${selectedChapter.chapter_num} 章「${selectedChapter.title}」的细纲？（保留章号与标题）`)) return;
    setSaving(true);
    try {
      const ch = await api.updateChapter(project.id, selectedChapter.id, { outline: '', skip_post_check: true });
      setSelectedChapter(ch);
      await loadProjectDetail(project.id);
      showToast(`已清空第 ${selectedChapter.chapter_num} 章细纲`);
    } catch (err) {
      showToast(err instanceof ApiError && err.status === 423 ? err.message : `清空细纲失败：${(err as Error).message}`);
    } finally {
      setSaving(false);
    }
  };

  const handleDeleteSingleChapter = async () => {
    if (!project || !selectedChapter) return;
    if (selectedChapter.outline_locked || selectedChapter.is_locked) {
      showToast('本章存在锁定保护，禁止删除（请先解锁）');
      return;
    }
    if (!window.confirm(`确认永久删除第 ${selectedChapter.chapter_num} 章「${selectedChapter.title}」？此操作不可撤销。`)) return;
    setSaving(true);
    try {
      await api.deleteChapter(project.id, selectedChapter.id);
      const removedId = selectedChapter.id;
      setSelectedChapter(null);
      await loadProjectDetail(project.id);
      void refreshGuardStatus(project.id);
      showToast(`已删除章节 #${removedId}`);
    } catch (err) {
      showToast(err instanceof ApiError && err.status === 423 ? err.message : `删除章节失败：${(err as Error).message}`);
    } finally {
      setSaving(false);
    }
  };

  const handleGenerateChapterOutline = async () => {
    if (!project || !selectedChapter) return;
    if (selectedChapter.outline_locked || selectedChapter.is_locked) {
      showToast('本章细纲已锁定，请先解锁后再重新生成');
      return;
    }
    setGenerating(true);
    setSelectedChapter((prev) => (prev ? { ...prev, outline: '' } : prev));
    try {
      await streamSSE(
        `/api/projects/${project.id}/generate-chapter-outline`,
        {
          chapter_num: selectedChapter.chapter_num,
          title_hint: selectedChapter.title,
          extra_instruction: extraInstruction,
        },
        (token) => {
          setSelectedChapter((prev) => (prev ? { ...prev, outline: prev.outline + token } : prev));
        }
      );
      showToast('章纲生成完毕（已自动参考前文记忆），请点击保存');
    } catch (err) {
      showToast(`生成失败：${(err as Error).message}`);
    } finally {
      setGenerating(false);
    }
  };

  const handleSummarizeChapter = async () => {
    if (!project || !selectedChapter) return;
    setGenerating(true);
    try {
      const updated = await api.summarizeChapter(project.id, selectedChapter.id);
      setSelectedChapter(updated);
      await loadProjectDetail(project.id);
      showToast('剧情记忆摘要已提取保存！');
    } catch (err) {
      showToast(`提取失败：${(err as Error).message}`);
    } finally {
      setGenerating(false);
    }
  };

  return (
    <>
    <ResizableTwoColumns
      storageKey="moshu_assets_left_w"
      defaultLeftWidth={280}
      minLeft={220}
      maxLeft={480}
      left={
      <div className="h-full border-r border-slate-800 bg-slate-900/60 flex flex-col overflow-hidden">
        {/* Creation Action Cluster */}
        <div className="p-3.5 border-b border-slate-800 space-y-2 shrink-0">
          <div className="grid grid-cols-2 gap-1.5">
            <button
              type="button"
              onClick={() => setShowCreate(true)}
              className="inline-flex items-center justify-center gap-1.5 rounded-lg bg-slate-100 px-3 py-2 text-xs font-semibold text-slate-950 hover:opacity-90 transition cursor-pointer"
            >
              <BookPlus className="w-3.5 h-3.5" />
              快速立项
            </button>
            <button
              type="button"
              onClick={openWizard}
              className="inline-flex items-center justify-center gap-1.5 rounded-lg border border-slate-800 bg-slate-950 px-3 py-2 text-xs font-medium text-slate-200 hover:border-slate-700 hover:text-slate-100 transition cursor-pointer"
            >
              <Wand2 className="w-3.5 h-3.5 opacity-80" />
              5步向导
            </button>
          </div>

          <div className="grid grid-cols-3 gap-1.5">
            <button
              type="button"
              onClick={() => {
                setShowImport(true);
                setImportError('');
              }}
              title="导入已有 TXT/MD 半成品小说续写"
              className="inline-flex flex-col items-center justify-center gap-1 rounded-lg border border-slate-800 bg-slate-950/70 py-1.5 px-1 text-[11px] text-slate-400 hover:text-slate-100 hover:border-slate-700 transition cursor-pointer"
            >
              <Upload className="w-3.5 h-3.5" />
              <span>导入续写</span>
            </button>
            <button
              type="button"
              onClick={() => {
                setShowGacha(true);
                clearGachaBgError();
                refreshGachaBgHistory();
              }}
              title="立项灵感抽卡（支持后台异步推演）"
              className="inline-flex flex-col items-center justify-center gap-1 rounded-lg border border-slate-800 bg-slate-950/70 py-1.5 px-1 text-[11px] text-slate-400 hover:text-slate-100 hover:border-slate-700 transition cursor-pointer"
            >
              {gachaBusy ? (
                <Loader2 className="w-3.5 h-3.5 animate-spin text-amber-400" />
              ) : (
                <Dices className="w-3.5 h-3.5" />
              )}
              <span>{gachaBusy ? '抽卡中...' : '灵感抽卡'}</span>
            </button>
            <button
              type="button"
              onClick={() => {
                setShowArchChat(true);
                setArchError('');
              }}
              title="AI 对话立项（五步共创）"
              className="inline-flex flex-col items-center justify-center gap-1 rounded-lg border border-slate-800 bg-slate-950/70 py-1.5 px-1 text-[11px] text-slate-400 hover:text-slate-100 hover:border-slate-700 transition cursor-pointer"
            >
              <MessageSquarePlus className="w-3.5 h-3.5" />
              <span>对话共创</span>
            </button>
          </div>
        </div>

        {/* Project List Header & Filter */}
        <div className="px-3.5 pt-3 pb-2 space-y-2 shrink-0">
          <div className="flex items-center justify-between text-[11px] font-semibold tracking-wide text-slate-400 px-0.5">
            <span>已立项作品</span>
            <span className="rounded-full bg-slate-950 border border-slate-800 px-2 py-0.5 text-[10px] font-medium text-slate-400">
              {projects.length}
            </span>
          </div>
          {projects.length >= 4 && (
            <div className="relative">
              <Search className="w-3.5 h-3.5 text-slate-500 absolute left-2.5 top-1/2 -translate-y-1/2 pointer-events-none" />
              <input
                type="text"
                value={projectSearch}
                onChange={(e) => setProjectSearch(e.target.value)}
                placeholder="筛选书名或题材..."
                className="w-full rounded-lg border border-slate-800 bg-slate-950 pl-8 pr-2.5 py-1.5 text-xs text-slate-100 placeholder:text-slate-500"
              />
            </div>
          )}
        </div>

        {/* Project Cards */}
        <div className="flex-1 overflow-y-auto px-3.5 pb-4 space-y-1.5">
          {filteredProjects.map((p) => {
              const active = project?.id === p.id;
              return (
                <div
                  key={p.id}
                  onClick={() => {
                    if (project?.id !== p.id && hasDirtyAssets) {
                      const ok = window.confirm('当前项目有未保存的设定修改，确定切换并丢弃未保存内容吗？');
                      if (!ok) return;
                    }
                    setSelectedChapter(null);
                    onSelectProject(p.id);
                  }}
                  className={`group rounded-xl border p-3 cursor-pointer transition ${
                    active
                      ? 'border-slate-500 bg-slate-900 shadow-xs'
                      : 'border-slate-800/80 bg-slate-900/40 hover:bg-slate-900 hover:border-slate-700'
                  }`}
                >
                  <div className="flex items-center justify-between gap-2">
                    <span className={`text-[13px] truncate ${active ? 'font-semibold text-slate-100' : 'font-medium text-slate-200'}`}>
                      {p.title}
                    </span>
                    <button
                      type="button"
                      title="删除项目"
                      onClick={async (e) => {
                        e.stopPropagation();
                        await api.deleteProject(p.id);
                        if (project?.id === p.id) onSelectProject(null);
                        await loadProjects();
                      }}
                      className="opacity-0 group-hover:opacity-100 text-slate-500 hover:text-rose-400 transition cursor-pointer shrink-0"
                    >
                      <Trash2 className="w-3.5 h-3.5" />
                    </button>
                  </div>
                  <div className="flex items-center gap-1.5 mt-1.5 text-[11px] text-slate-500">
                    <span className="rounded bg-slate-950 border border-slate-800 px-1.5 py-0.5 text-[10px] text-slate-400">
                      {p.genre}
                    </span>
                    <span className="truncate">{p.outline_style}</span>
                  </div>
                  {p.logline && (
                    <p className="text-[11px] text-slate-500 mt-1.5 line-clamp-2 leading-relaxed">{p.logline}</p>
                  )}
                </div>
              );
            })}
        </div>
      </div>
      }
      right={
      <div className="h-full flex flex-col overflow-hidden bg-slate-950">
        {!project ? (
          <div className="flex-1 flex flex-col items-center justify-center p-8 overflow-y-auto">
            <div className="max-w-3xl w-full space-y-6">
              <div className="text-center space-y-1.5">
                <h2 className="text-lg font-semibold tracking-tight text-slate-100">开始你的下一部长篇作品</h2>
                <p className="text-xs text-slate-500">
                  从左侧选择已有项目，或从下方四种高频开书路径中任选其一起步
                </p>
              </div>
              <div className="grid grid-cols-1 md:grid-cols-2 gap-3.5">
                {[
                  {
                    title: gachaBusy ? '灵感抽卡（后台推演中...）' : '灵感抽卡开书',
                    desc: '勾选金手指与风格标签，一次抽取多套差异化新书方案，支持后台异步抽卡与历史回溯。',
                    icon: gachaBusy ? Loader2 : Dices,
                    onClick: () => {
                      setShowGacha(true);
                      clearGachaBgError();
                      refreshGachaBgHistory();
                    },
                  },
                  {
                    title: '向导式开新书（推荐）',
                    desc: '灵感卡片起步 → 两轮追问选择题 → 锁卡蓝图生成 → 前3章细纲衔接 → 直达写作台第一章。',
                    icon: Sparkles,
                    onClick: () => setShowGuidedWizard(true),
                  },
                  {
                    title: '5步从零开新书',
                    desc: '卖点定位 → 世界观 → 人物网 → 天地总纲 → 黄金三章，每步支持手改或对话微调。',
                    icon: Wand2,
                    onClick: openWizard,
                  },
                  {
                    title: '导入半成品续写',
                    desc: '上传已写好的 TXT/MD 草稿，自动切分章节并反推世界观、人物卡与近三章摘要。',
                    icon: Upload,
                    onClick: () => {
                      setShowImport(true);
                      setImportError('');
                    },
                  },
                  {
                    title: '多本融合找灵感',
                    desc: '勾选书库中 2–5 本标杆小说，杂交金手指与核心冲突，一键生成 3 套差异化方案。',
                    icon: Compass,
                    onClick: () =>
                      window.dispatchEvent(new CustomEvent('moshu:open-discover', { detail: { subTab: 'fusion' } })),
                  },
                ].map((card) => {
                  const Icon = card.icon;
                  return (
                    <button
                      key={card.title}
                      type="button"
                      onClick={card.onClick}
                      className="text-left rounded-xl border border-slate-800 bg-slate-900 hover:border-slate-600 p-5 space-y-2.5 transition cursor-pointer"
                    >
                      <div className="w-8 h-8 rounded-lg border border-slate-800 bg-slate-950 text-slate-200 flex items-center justify-center">
                        <Icon className="w-4 h-4" />
                      </div>
                      <div className="text-sm font-semibold text-slate-100">{card.title}</div>
                      <p className="text-xs text-slate-400 leading-relaxed">{card.desc}</p>
                    </button>
                  );
                })}
              </div>
            </div>
          </div>
        ) : (
          <>
            {/* Top Project Header */}
            <div className="relative z-30 border-b border-slate-800 bg-slate-900/80 px-5 py-3 flex flex-wrap items-center justify-between gap-3 shrink-0">
              <div className="min-w-0">
                <div className="flex items-center gap-2 flex-wrap">
                  <h2 className="text-[15px] font-semibold tracking-tight text-slate-100 truncate">
                    《{project.title}》
                  </h2>
                  <span className="rounded-md border border-slate-800 bg-slate-950 px-2 py-0.5 text-[11px] text-slate-400">
                    {project.genre} · {project.outline_style}
                  </span>
                </div>
                <p className="text-xs text-slate-500 truncate max-w-2xl mt-0.5">
                  {project.logline || '暂无一句话核心梗，可在「5步向导」中完善'}
                </p>
              </div>

              <div className="flex items-center gap-2 shrink-0">
                <div className="relative">
                  <button
                    type="button"
                    onClick={() => setProjectActionsOpen((v) => !v)}
                    className="inline-flex items-center gap-1.5 rounded-lg border border-slate-800 bg-slate-950 px-3 py-1.5 text-xs text-slate-300 hover:border-slate-700 hover:text-slate-100 transition cursor-pointer"
                  >
                    <MoreHorizontal className="w-3.5 h-3.5" />
                    导出与工具
                  </button>
                  {projectActionsOpen && (
                    <div
                      onMouseLeave={() => setProjectActionsOpen(false)}
                      className="absolute right-0 mt-1.5 w-48 rounded-xl border border-slate-800 bg-slate-900 p-1.5 shadow-2xl z-30 space-y-0.5"
                    >
                      <button
                        type="button"
                        onClick={() => {
                          setProjectActionsOpen(false);
                          setShowGuidedWizard(true);
                        }}
                        className="w-full flex items-center gap-2 rounded-lg px-2.5 py-1.5 text-xs text-slate-200 hover:bg-slate-800 cursor-pointer"
                      >
                        <Sparkles className="w-3.5 h-3.5 text-amber-400" />
                        向导式开新书
                      </button>
                      <button
                        type="button"
                        onClick={async () => {
                          setProjectActionsOpen(false);
                          const res = await api.exportProject(project.id);
                          showToast(`已同步 Markdown 与全本 TXT 至: ${res.path}`);
                        }}
                        className="w-full flex items-center gap-2 rounded-lg px-2.5 py-1.5 text-xs text-slate-200 hover:bg-slate-800 cursor-pointer"
                      >
                        <FolderOutput className="w-3.5 h-3.5 text-slate-400" />
                        同步本地 MD / TXT
                      </button>
                      <a
                        href={`/api/projects/${project.id}/export-epub`}
                        onClick={() => setProjectActionsOpen(false)}
                        className="w-full flex items-center gap-2 rounded-lg px-2.5 py-1.5 text-xs text-slate-200 hover:bg-slate-800 cursor-pointer"
                      >
                        <BookDown className="w-3.5 h-3.5 text-slate-400" />
                        导出 EPUB 电子书
                      </a>
                      <button
                        type="button"
                        onClick={async () => {
                          setProjectActionsOpen(false);
                          try {
                            const res = await trendsApi.uploadProjectObjectStorage(project.id);
                            showToast(`已备份至对象存储: ${res.epub.url}`);
                          } catch (err) {
                            showToast(`对象存储上传失败: ${(err as Error).message}`);
                          }
                        }}
                        className="w-full flex items-center gap-2 rounded-lg px-2.5 py-1.5 text-xs text-slate-200 hover:bg-slate-800 cursor-pointer"
                      >
                        <CloudUpload className="w-3.5 h-3.5 text-slate-400" />
                        云端对象存储备份
                      </button>
                      <div className="my-1 border-t border-slate-800" />
                      <button
                        type="button"
                        disabled={generating}
                        onClick={async () => {
                          setProjectActionsOpen(false);
                          setGenerating(true);
                          try {
                            const res = await proApi.generatePackaging(project.id);
                            setPackagingResult(res.packaging);
                            void loadProjectAiHistories(project.id, 'packaging');
                          } catch (err) {
                            showToast((err as Error).message);
                          } finally {
                            setGenerating(false);
                          }
                        }}
                        className="w-full flex items-center gap-2 rounded-lg px-2.5 py-1.5 text-xs text-slate-200 hover:bg-slate-800 disabled:opacity-50 cursor-pointer"
                      >
                        <Sparkles className="w-3.5 h-3.5 text-slate-400" />
                        书名 / 简介商业包装
                      </button>
                      {packagingHistory.length > 0 && (
                        <button
                          type="button"
                          onClick={() => {
                            setProjectActionsOpen(false);
                            setActivePackagingHistId(packagingHistory[0].id);
                            setPackagingResult(packagingHistory[0].content);
                          }}
                          className="w-full flex items-center gap-2 rounded-lg px-2.5 py-1.5 text-xs text-slate-300 hover:bg-slate-800 cursor-pointer"
                        >
                          <RotateCcw className="w-3.5 h-3.5 text-slate-400" />
                          查看历史包装 ({packagingHistory.length})
                        </button>
                      )}
                    </div>
                  )}
                </div>

                <button
                  type="button"
                  onClick={() => openWizardForProject(project)}
                  className="inline-flex items-center gap-1.5 rounded-lg border border-slate-800 bg-slate-950 px-3 py-1.5 text-xs font-medium text-slate-200 hover:border-slate-700 hover:text-slate-100 transition cursor-pointer"
                >
                  <Wand2 className="w-3.5 h-3.5 opacity-80" />
                  5步向导
                </button>

                <button
                  type="button"
                  onClick={() => onJumpToWriter(project.id, selectedChapter?.id)}
                  className="inline-flex items-center gap-1.5 rounded-lg bg-slate-100 px-3.5 py-1.5 text-xs font-semibold text-slate-950 hover:opacity-90 transition cursor-pointer"
                >
                  <PenTool className="w-3.5 h-3.5" />
                  进入写作台
                </button>
              </div>
            </div>

            {/* Grouped Stage & Underline Sub-Tab Navigation */}
            {(() => {
              const stage: 'setup' | 'outline' | 'guard' =
                tab === 'world_bible' || tab === 'character_matrix' || tab === 'style_fingerprint'
                  ? 'setup'
                  : tab === 'total_outline' || tab === 'volume_outlines' || tab === 'chapters'
                    ? 'outline'
                    : 'guard';
              const subTabs: { id: AssetTab; label: string; count?: number; icon: React.ComponentType<{ className?: string }> }[] =
                stage === 'setup'
                  ? [
                      { id: 'world_bible', label: ASSET_META.world_bible.label, icon: Globe2 },
                      { id: 'character_matrix', label: ASSET_META.character_matrix.label, icon: Users },
                      { id: 'style_fingerprint', label: ASSET_META.style_fingerprint.label, icon: Fingerprint },
                    ]
                  : stage === 'outline'
                    ? [
                        { id: 'total_outline', label: ASSET_META.total_outline.label, icon: ListTree },
                        { id: 'volume_outlines', label: ASSET_META.volume_outlines.label, icon: FileText },
                        { id: 'chapters', label: '章节与诊断', count: project.chapters?.length || 0, icon: PenTool },
                      ]
                    : [
                        { id: 'lorebook', label: '世界书图谱', count: entities.length, icon: BookOpenCheck },
                        { id: 'ledger', label: '数值账本', count: ledger.length, icon: Coins },
                        { id: 'analytics', label: '数据大盘', icon: BarChart3 },
                      ];
              return (
                <div className="border-b border-slate-800 bg-slate-900/40 px-5 flex flex-wrap items-center justify-between gap-4 shrink-0">
                  <div className="flex items-center gap-5 overflow-x-auto">
                    {subTabs.map((st) => {
                      const Icon = st.icon;
                      const active = tab === st.id;
                      return (
                        <button
                          key={st.id}
                          type="button"
                          onClick={() => setTab(st.id)}
                          className={`inline-flex items-center gap-1.5 py-2.5 border-b-2 text-xs transition whitespace-nowrap cursor-pointer ${
                            active
                              ? 'border-slate-100 text-slate-100 font-semibold'
                              : 'border-transparent text-slate-400 hover:text-slate-100'
                          }`}
                        >
                          <Icon className="w-3.5 h-3.5 opacity-80" />
                          <span>{st.label}</span>
                          {typeof st.count === 'number' && (
                            <span className="rounded-full bg-slate-950 border border-slate-800 px-1.5 py-0.2 text-[10px] text-slate-400">
                              {st.count}
                            </span>
                          )}
                        </button>
                      );
                    })}
                  </div>

                  <div className="inline-flex items-center rounded-lg bg-slate-950 border border-slate-800 p-0.5 gap-0.5 my-1.5">
                    {[
                      { id: 'setup', label: '01 设定建库', defaultTab: 'world_bible' as AssetTab, tip: '开书设定建库\n管理世界观、人物卡矩阵与分场景文风指纹，写作时自动注入。' },
                      { id: 'outline', label: '02 大纲章节', defaultTab: 'total_outline' as AssetTab, tip: '全书大纲与章节管理\n维护天地双线总纲、分卷细纲、章节列表及黄金三章商业诊断。' },
                      { id: 'guard', label: '03 防崩大盘', defaultTab: 'lorebook' as AssetTab, tip: '长篇防吃书监控大盘\n维护动态世界书图谱、主角数值/底牌硬账本与节奏/伏笔数据大盘。' },
                    ].map((s) => {
                      const active = stage === s.id;
                      return (
                        <button
                          key={s.id}
                          type="button"
                          onClick={() => {
                            if (!active) setTab(s.defaultTab);
                          }}
                          data-tip={s.tip}
                          className={`rounded-md px-2.5 py-1 text-[11px] transition cursor-pointer ${
                            active
                              ? 'bg-slate-900 text-slate-100 font-semibold shadow-xs border border-slate-800'
                              : 'text-slate-500 hover:text-slate-200 border border-transparent'
                          }`}
                        >
                          {s.label}
                        </button>
                      );
                    })}
                  </div>
                </div>
              );
            })()}

            {/* Tab Content */}
            {tab === 'ledger' ? (
              <div className="flex-1 flex flex-col p-5 gap-4 overflow-y-auto">
                <div className="text-xs text-slate-500">
                  记录主角精确境界、灵石/资金余额、保命底牌剩余次数与所在坐标；每次生成正文时硬性注入，防止数值透支或底牌失忆。
                </div>
                <div className="grid grid-cols-12 gap-2 rounded-xl border border-slate-800 bg-slate-900 p-3">
                  <input
                    type="text"
                    value={ledName}
                    onChange={(e) => setLedName(e.target.value)}
                    placeholder="项目名（如：下品灵石 / 替死符 / 当前境界）"
                    className="col-span-3 rounded-lg border border-slate-800 bg-slate-950 px-2.5 py-1.5 text-xs text-slate-100 placeholder:text-slate-500"
                  />
                  <select
                    value={ledCat}
                    onChange={(e) => setLedCat(e.target.value as LedgerItem['category'])}
                    className="col-span-2 rounded-lg border border-slate-800 bg-slate-950 px-2 py-1.5 text-xs text-slate-100"
                  >
                    <option value="境界">境界</option>
                    <option value="货币资产">货币资产</option>
                    <option value="底牌次数">底牌次数</option>
                    <option value="坐标">坐标</option>
                    <option value="其他">其他</option>
                  </select>
                  <input
                    type="number"
                    value={ledNum}
                    onChange={(e) => setLedNum(Number(e.target.value))}
                    placeholder="数值"
                    className="col-span-2 rounded-lg border border-slate-800 bg-slate-950 px-2.5 py-1.5 text-xs text-slate-100"
                  />
                  <input
                    type="text"
                    value={ledUnit}
                    onChange={(e) => setLedUnit(e.target.value)}
                    placeholder="单位(块/张)"
                    className="col-span-2 rounded-lg border border-slate-800 bg-slate-950 px-2.5 py-1.5 text-xs text-slate-100 placeholder:text-slate-500"
                  />
                  <input
                    type="text"
                    value={ledText}
                    onChange={(e) => setLedText(e.target.value)}
                    placeholder="文本值(如筑基二层)"
                    className="col-span-2 rounded-lg border border-slate-800 bg-slate-950 px-2.5 py-1.5 text-xs text-slate-100 placeholder:text-slate-500"
                  />
                  <button
                    type="button"
                    onClick={async () => {
                      if (!ledName.trim()) return;
                      await proApi.createLedgerItem(project.id, {
                        item_name: ledName.trim(),
                        category: ledCat,
                        numeric_value: ledNum,
                        unit: ledUnit.trim(),
                        text_value: ledText.trim(),
                      });
                      setLedName('');
                      setLedText('');
                      await loadProjectDetail(project.id);
                    }}
                    className="col-span-1 rounded-lg bg-slate-100 text-slate-950 font-semibold text-xs hover:opacity-90 transition cursor-pointer"
                  >
                    添加
                  </button>
                </div>
                {ledger.length === 0 ? (
                  <div className="rounded-xl border border-dashed border-slate-800 p-10 text-center text-xs text-slate-500">
                    暂无数值账本条目，可在上方添加主角核心边界与资产。
                  </div>
                ) : (
                  <div className="grid grid-cols-1 md:grid-cols-3 gap-3">
                    {ledger.map((it) => (
                      <div key={it.id} className="group rounded-xl border border-slate-800 bg-slate-900 hover:border-slate-700 p-4 flex items-start justify-between gap-2 transition">
                        <div className="min-w-0">
                          <span className="inline-block text-[10px] rounded-md border border-slate-800 bg-slate-950 text-slate-400 px-1.5 py-0.5">
                            {it.category}
                          </span>
                          <div className="text-xs font-medium text-slate-400 mt-2 truncate">{it.item_name}</div>
                          <div className="text-base font-semibold tracking-tight text-slate-100 mt-0.5 truncate">
                            {it.text_value || `${it.numeric_value} ${it.unit}`}
                          </div>
                        </div>
                        <button
                          type="button"
                          onClick={async () => {
                            await proApi.deleteLedgerItem(project.id, it.id);
                            await loadProjectDetail(project.id);
                          }}
                          className="opacity-0 group-hover:opacity-100 text-slate-500 hover:text-rose-400 transition cursor-pointer"
                        >
                          <Trash2 className="w-3.5 h-3.5" />
                        </button>
                      </div>
                    ))}
                  </div>
                )}

                {/* V4.0 Deterministic Delta Transaction Bar & Audit Trail */}
                <div className="rounded-xl border border-slate-800 bg-slate-900 p-4 space-y-3">
                  <div className="text-xs font-semibold text-slate-200">
                    确定性事务记账流水（支持 +/- 增量自动核算余额与透支拦截）
                  </div>
                  <div className="grid grid-cols-12 gap-2">
                    <input
                      type="text"
                      list="ledger-item-names"
                      value={txItemName}
                      onChange={(e) => setTxItemName(e.target.value)}
                      placeholder="账本项目名（如：下品灵石）"
                      className="col-span-3 rounded-lg border border-slate-800 bg-slate-950 px-2.5 py-1.5 text-xs text-slate-100"
                    />
                    <datalist id="ledger-item-names">
                      {ledger.map((it) => (
                        <option key={it.id} value={it.item_name} />
                      ))}
                    </datalist>
                    <input
                      type="number"
                      value={txDelta}
                      onChange={(e) => setTxDelta(e.target.value)}
                      placeholder="变动增量(如 -300 / +500)"
                      className="col-span-3 rounded-lg border border-slate-800 bg-slate-950 px-2.5 py-1.5 text-xs text-slate-100"
                    />
                    <input
                      type="text"
                      value={txReason}
                      onChange={(e) => setTxReason(e.target.value)}
                      placeholder="收支原因（如：拍卖会购入残片）"
                      className="col-span-4 rounded-lg border border-slate-800 bg-slate-950 px-2.5 py-1.5 text-xs text-slate-100"
                    />
                    <button
                      type="button"
                      onClick={async () => {
                        const nm = txItemName.trim();
                        const dv = Number(txDelta);
                        if (!nm || !Number.isFinite(dv) || dv === 0) {
                          showToast('请填写项目名及非零变动增量（如 -300 或 +500）');
                          return;
                        }
                        const matched = ledger.find((x) => x.item_name === nm);
                        const res = await v4Api.createLedgerTransaction(project.id, {
                          chapter_num: (project.chapters || []).length,
                          item_name: nm,
                          category: matched?.category || '货币资产',
                          delta_value: dv,
                          unit: matched?.unit || '',
                          reason: txReason.trim() || '手动记账',
                        });
                        setTxDelta('');
                        setTxReason('');
                        await loadProjectDetail(project.id);
                        if (res.overdraft_warning) {
                          globalToast.error(res.overdraft_warning);
                        } else {
                          showToast(`已入账：${res.item_name} ${res.delta_value > 0 ? '+' : ''}${res.delta_value} -> 余额 ${res.balance_after}${res.unit}`);
                        }
                      }}
                      className="col-span-2 rounded-lg bg-slate-100 text-slate-950 font-semibold text-xs hover:opacity-90 transition cursor-pointer"
                    >
                      记一笔流水
                    </button>
                  </div>
                  {ledgerTxs.length > 0 && (
                    <div className="max-h-48 overflow-y-auto divide-y divide-slate-800/70 rounded-lg border border-slate-800 bg-slate-950 text-[11px]">
                      {ledgerTxs.slice(0, 20).map((tx) => (
                        <div key={tx.id} className="px-3 py-2 flex flex-wrap items-center justify-between gap-2 tabular-nums">
                          <div className="flex items-center gap-2 min-w-0">
                            <span className="text-slate-500">第{tx.chapter_num}章</span>
                            <span className="font-medium text-slate-200">{tx.item_name}</span>
                            <span className={tx.delta_value < 0 ? 'text-rose-400 font-semibold' : 'text-emerald-400 font-semibold'}>
                              {tx.delta_value > 0 ? `+${tx.delta_value}` : tx.delta_value}{tx.unit}
                            </span>
                            <span className="text-slate-400 truncate">{tx.reason}</span>
                          </div>
                          <span className="text-slate-300 font-mono">
                            结余：{tx.text_value || `${tx.balance_after}${tx.unit}`}
                          </span>
                        </div>
                      ))}
                    </div>
                  )}
                </div>
              </div>
            ) : tab === 'analytics' ? (
              analytics ? (
              <div className="flex-1 p-5 overflow-y-auto space-y-5">
                <div className="grid grid-cols-2 md:grid-cols-4 gap-3">
                  <div className="rounded-xl border border-slate-800 bg-slate-900 p-4">
                    <div className="text-[11px] font-medium text-slate-500">总章节 · 总字数</div>
                    <div className="text-xl font-semibold tracking-tight text-slate-100 mt-1.5">
                      {analytics.total_chapters} 章 · {(analytics.total_words / 10000).toFixed(2)} 万
                    </div>
                  </div>
                  <div className="rounded-xl border border-slate-800 bg-slate-900 p-4">
                    <div className="text-[11px] font-medium text-slate-500">GraphRAG 实体数</div>
                    <div className="text-xl font-semibold tracking-tight text-slate-100 mt-1.5">{analytics.total_entities} 个</div>
                  </div>
                  <div className="rounded-xl border border-slate-800 bg-slate-900 p-4">
                    <div className="text-[11px] font-medium text-slate-500">未回收 / 已回收伏笔</div>
                    <div className="text-xl font-semibold tracking-tight text-slate-100 mt-1.5">
                      {analytics.open_foreshadows} <span className="text-slate-500 font-normal">/ {analytics.closed_foreshadows}</span>
                    </div>
                  </div>
                  <div className="rounded-xl border border-slate-800 bg-slate-900 p-4">
                    <div className="text-[11px] font-medium text-slate-500">账本硬约束项</div>
                    <div className="text-xl font-semibold tracking-tight text-slate-100 mt-1.5">{analytics.ledger.length} 项</div>
                  </div>
                </div>
                {analytics.xinghe_alerts && analytics.xinghe_alerts.length > 0 && (
                  <div className="rounded-xl border border-rose-500/30 bg-rose-500/10 p-3.5 space-y-1">
                    <div className="text-xs font-semibold text-rose-400">商业化节奏与止损预警</div>
                    {analytics.xinghe_alerts.map((al, i) => (
                      <div key={i} className="text-xs text-rose-300 leading-relaxed">• {al}</div>
                    ))}
                  </div>
                )}
                <PacingWavePanel wave={pacingWave} foreshadows={foreshadowDashboard} />

                <div className="rounded-xl border border-slate-800 bg-slate-900 p-4 space-y-3">
                  <div className="text-xs font-semibold text-slate-200">各章字数、爽点密度与去 AI 味健康度</div>
                  <div className="space-y-2.5">
                    {analytics.chapter_stats.map((cs, idx) => (
                      <div key={`${(cs as { id?: number }).id ?? cs.chapter_num}-${idx}`} className="grid grid-cols-12 items-center gap-3 text-xs">
                        <div className="col-span-3 truncate text-slate-200 font-medium">
                          第{cs.chapter_num}章 {cs.title}
                        </div>
                        <div className="col-span-5 h-2 rounded-full bg-slate-800 overflow-hidden">
                          <div
                            className="h-full bg-slate-200 rounded-full"
                            style={{ width: `${Math.min(100, (cs.word_count / 4000) * 100)}%` }}
                          />
                        </div>
                        <div className="col-span-4 text-right text-[11px] text-slate-500 tabular-nums">
                          {cs.word_count}字 · 爽点 {cs.thrill_density}/千字 · 去AI {cs.de_ai_score}分
                        </div>
                      </div>
                    ))}
                  </div>
                </div>
              </div>
              ) : (
                <div className="flex-1 flex items-center justify-center text-xs text-slate-500">正在统计全书数据...</div>
              )
            ) : tab === 'lorebook' ? (
              <div className="flex-1 flex flex-col p-5 gap-3.5 overflow-hidden">
                <div className="flex flex-wrap items-center justify-between gap-2 shrink-0">
                  <div className="flex items-center gap-1 flex-wrap">
                    {['', '角色', '势力', '功法', '宝物', '地点', '伏笔'].map((cat) => (
                      <button
                        key={cat}
                        type="button"
                        onClick={() => setEntityCat(cat)}
                        className={`rounded-md px-2.5 py-1 text-xs border transition cursor-pointer ${
                          entityCat === cat
                            ? 'border-slate-100 bg-slate-100 text-slate-950 font-semibold'
                            : 'border-slate-800 bg-slate-900 text-slate-400 hover:text-slate-100'
                        }`}
                      >
                        {cat || '全部'}
                      </button>
                    ))}
                  </div>
                  <div className="flex items-center gap-2">
                    <button
                      type="button"
                      onClick={() => setShowVoicesPanel((v) => !v)}
                      className={`inline-flex items-center gap-1.5 rounded-lg border px-3 py-1.5 text-xs font-medium transition cursor-pointer ${
                        showVoicesPanel
                          ? 'border-slate-600 bg-slate-800 text-slate-100'
                          : 'border-slate-800 bg-slate-900 text-slate-200 hover:border-slate-700'
                      }`}
                    >
                      <MessageSquarePlus className="w-3.5 h-3.5 opacity-80" />
                      角色声纹卡 ({charVoices.length})
                    </button>
                    <button
                      type="button"
                      onClick={() => {
                        setGraphChapterNum(9999);
                        setSelectedGraphNodeId(null);
                        setShowGraphModal(true);
                      }}
                      className="inline-flex items-center gap-1.5 rounded-lg border border-slate-800 bg-slate-900 px-3 py-1.5 text-xs font-medium text-slate-200 hover:border-slate-700 transition cursor-pointer"
                    >
                      <Network className="w-3.5 h-3.5 opacity-80" />
                      关系星系图 ({relations.length})
                    </button>
                    <button
                      type="button"
                      onClick={async () => {
                        setGenerating(true);
                        try {
                          const res = await api.extractEntitiesFromAssets(project.id);
                          await loadProjectDetail(project.id);
                          const relNote =
                            res.relations_inserted && res.relations_inserted > 0
                              ? `、${res.relations_inserted} 条关系边`
                              : '';
                          showToast(`已从世界观/人物卡自动提取 ${res.inserted} 个实体${relNote}并初始化账本`);
                        } catch (err) {
                          showToast((err as Error).message);
                        } finally {
                          setGenerating(false);
                        }
                      }}
                      disabled={generating}
                      className="inline-flex items-center gap-1.5 rounded-lg bg-slate-100 px-3 py-1.5 text-xs font-semibold text-slate-950 hover:opacity-90 disabled:opacity-50 transition cursor-pointer"
                    >
                      {generating ? <Loader2 className="w-3.5 h-3.5 animate-spin" /> : <Sparkles className="w-3.5 h-3.5" />}
                      一键提取实体
                    </button>
                  </div>
                </div>

                {/* V4.0 Structured Character Voice & Address Matrix */}
                {showVoicesPanel && (
                  <div className="rounded-xl border border-slate-800 bg-slate-900/90 p-3.5 space-y-3 shrink-0">
                    <div className="flex items-center justify-between text-xs">
                      <span className="font-semibold text-slate-100">
                        结构化角色声纹与称呼卡（写书与飙戏沙盒自动强制注入，杜绝千人一面）
                      </span>
                      <button
                        type="button"
                        onClick={() => setShowVoicesPanel(false)}
                        className="text-slate-400 hover:text-slate-100 cursor-pointer"
                      >
                        收起
                      </button>
                    </div>
                    <div className="grid grid-cols-12 gap-2 text-xs">
                      <input
                        type="text"
                        value={voiceName}
                        onChange={(e) => setVoiceName(e.target.value)}
                        placeholder="角色名(如 林渊)"
                        className="col-span-2 rounded-lg border border-slate-700 bg-slate-950 px-2.5 py-1.5 text-slate-100"
                      />
                      <input
                        type="text"
                        value={voicePattern}
                        onChange={(e) => setVoicePattern(e.target.value)}
                        placeholder="语风(如 惜字如金、反问压迫)"
                        className="col-span-3 rounded-lg border border-slate-700 bg-slate-950 px-2.5 py-1.5 text-slate-100"
                      />
                      <input
                        type="text"
                        value={voiceCatch}
                        onChange={(e) => setVoiceCatch(e.target.value)}
                        placeholder="口癖(如 价钱不对/少废话)"
                        className="col-span-2 rounded-lg border border-slate-700 bg-slate-950 px-2.5 py-1.5 text-slate-100"
                      />
                      <input
                        type="text"
                        value={voiceTaboo}
                        onChange={(e) => setVoiceTaboo(e.target.value)}
                        placeholder="禁区(如 绝不求饶)"
                        className="col-span-2 rounded-lg border border-slate-700 bg-slate-950 px-2.5 py-1.5 text-slate-100"
                      />
                      <input
                        type="text"
                        value={voiceAddrRaw}
                        onChange={(e) => setVoiceAddrRaw(e.target.value)}
                        placeholder="称呼(师父:老头,苏雪:师姐)"
                        className="col-span-3 rounded-lg border border-slate-700 bg-slate-950 px-2.5 py-1.5 text-slate-100"
                      />
                      <input
                        type="text"
                        value={voiceSampleRaw}
                        onChange={(e) => setVoiceSampleRaw(e.target.value)}
                        placeholder="代表台词例句（多句用 | 分隔，如：价钱不对。| 账不是这么算的。）"
                        className="col-span-10 rounded-lg border border-slate-700 bg-slate-950 px-2.5 py-1.5 text-slate-100"
                      />
                      <button
                        type="button"
                        onClick={async () => {
                          if (!voiceName.trim()) return;
                          const addrMap: Record<string, string> = {};
                          for (const pair of voiceAddrRaw.split(/[,，;；]/)) {
                            const [k, v] = pair.split(/[:：]/);
                            if (k?.trim() && v?.trim()) addrMap[k.trim()] = v.trim();
                          }
                          const samples = voiceSampleRaw
                            .split('|')
                            .map((s) => s.trim())
                            .filter(Boolean);
                          await v4Api.upsertCharacterVoice(project.id, {
                            name: voiceName.trim(),
                            speech_pattern: voicePattern.trim(),
                            catchphrases: voiceCatch.trim(),
                            taboos: voiceTaboo.trim(),
                            address_map: addrMap,
                            sample_lines: samples,
                          });
                          setVoiceName('');
                          setVoicePattern('');
                          setVoiceCatch('');
                          setVoiceTaboo('');
                          setVoiceAddrRaw('');
                          setVoiceSampleRaw('');
                          await loadProjectDetail(project.id);
                          showToast('已保存角色声纹卡');
                        }}
                        className="col-span-2 rounded-lg bg-slate-100 text-slate-950 font-semibold hover:opacity-90 transition cursor-pointer"
                      >
                        保存声纹
                      </button>
                    </div>
                    {charVoices.length > 0 && (
                      <div className="grid grid-cols-1 md:grid-cols-2 gap-2 max-h-40 overflow-y-auto">
                        {charVoices.map((cv) => (
                          <div key={cv.id} className="rounded-lg border border-slate-800 bg-slate-950 p-2.5 text-[11px] flex items-start justify-between gap-2">
                            <div className="space-y-0.5 min-w-0">
                              <div className="font-semibold text-slate-100">{cv.name}</div>
                              {cv.speech_pattern && <div className="text-slate-300">语风：{cv.speech_pattern}</div>}
                              {cv.catchphrases && <div className="text-slate-400">口癖：{cv.catchphrases}</div>}
                              {cv.sample_lines.length > 0 && (
                                <div className="text-slate-500 truncate">例句：{cv.sample_lines.join(' / ')}</div>
                              )}
                            </div>
                            <button
                              type="button"
                              onClick={async () => {
                                await v4Api.deleteCharacterVoice(project.id, cv.id);
                                await loadProjectDetail(project.id);
                              }}
                              className="text-slate-500 hover:text-rose-400 cursor-pointer shrink-0"
                            >
                              <Trash2 className="w-3.5 h-3.5" />
                            </button>
                          </div>
                        ))}
                      </div>
                    )}
                  </div>
                )}

                {/* Add Relation Bar */}
                {entities.length >= 2 && (
                  <div className="grid grid-cols-12 gap-2 rounded-xl border border-slate-800 bg-slate-900/50 p-2.5">
                    <select
                      value={relSourceId}
                      onChange={(e) => setRelSourceId(e.target.value ? Number(e.target.value) : '')}
                      className="col-span-3 rounded-lg border border-slate-700 bg-slate-950 px-2 py-1 text-xs text-slate-100"
                    >
                      <option value="">源实体...</option>
                      {entities.map((e) => (
                        <option key={e.id} value={e.id}>{e.name}</option>
                      ))}
                    </select>
                    <input
                      type="text"
                      value={relType}
                      onChange={(e) => setRelType(e.target.value)}
                      placeholder="关系(师徒/死敌/持有)"
                      className="col-span-2 rounded-lg border border-slate-700 bg-slate-950 px-2 py-1 text-xs text-slate-100"
                    />
                    <select
                      value={relTargetId}
                      onChange={(e) => setRelTargetId(e.target.value ? Number(e.target.value) : '')}
                      className="col-span-3 rounded-lg border border-slate-700 bg-slate-950 px-2 py-1 text-xs text-slate-100"
                    >
                      <option value="">目标实体...</option>
                      {entities.map((e) => (
                        <option key={e.id} value={e.id}>{e.name}</option>
                      ))}
                    </select>
                    <input
                      type="number"
                      min={0}
                      value={relEffCh}
                      onChange={(e) => setRelEffCh(Number(e.target.value))}
                      title="生效章节（0=开局即生效，防剧透隔离）"
                      placeholder="生效章"
                      className="col-span-2 rounded-lg border border-slate-700 bg-slate-950 px-2 py-1 text-xs text-slate-100"
                    />
                    <button
                      onClick={async () => {
                        if (!relSourceId || !relTargetId || !relType.trim()) return;
                        await graphApi.createRelation(project.id, {
                          source_id: Number(relSourceId),
                          target_id: Number(relTargetId),
                          relation_type: relType.trim(),
                          description: '',
                          effective_chapter: relEffCh,
                        });
                        await loadProjectDetail(project.id);
                        showToast('关系边已添加到 GraphRAG 图谱');
                      }}
                      className="col-span-2 rounded-lg bg-slate-100 text-slate-950 text-xs font-semibold hover:opacity-90 transition cursor-pointer"
                    >
                      + 添加关系边
                    </button>
                  </div>
                )}

                <div className="grid grid-cols-12 gap-2 rounded-xl border border-slate-800 bg-slate-900/70 p-3">
                  <input
                    type="text"
                    value={newEntName}
                    onChange={(e) => setNewEntName(e.target.value)}
                    placeholder="实体/伏笔名称"
                    className="col-span-3 rounded-lg border border-slate-700 bg-slate-950 px-2.5 py-1.5 text-xs text-slate-100"
                  />
                  <select
                    value={newEntCat}
                    onChange={(e) => setNewEntCat(e.target.value as LorebookEntity['category'])}
                    className="col-span-2 rounded-lg border border-slate-700 bg-slate-950 px-2 py-1.5 text-xs text-slate-100"
                  >
                    <option value="角色">角色</option>
                    <option value="势力">势力</option>
                    <option value="功法">功法</option>
                    <option value="宝物">宝物</option>
                    <option value="地点">地点</option>
                    <option value="伏笔">伏笔</option>
                  </select>
                  <input
                    type="text"
                    value={newEntStatus}
                    onChange={(e) => setNewEntStatus(e.target.value)}
                    placeholder="状态(活跃/未回收/筑基)"
                    className="col-span-2 rounded-lg border border-slate-700 bg-slate-950 px-2.5 py-1.5 text-xs text-slate-100"
                  />
                  <input
                    type="text"
                    value={newEntDesc}
                    onChange={(e) => setNewEntDesc(e.target.value)}
                    placeholder="核心设定与状态描述（触发关键词自动注入写作台）"
                    className="col-span-4 rounded-lg border border-slate-700 bg-slate-950 px-2.5 py-1.5 text-xs text-slate-100"
                  />
                  <button
                    onClick={async () => {
                      if (!newEntName.trim()) return;
                      await api.createEntity(project.id, {
                        name: newEntName.trim(),
                        category: newEntCat,
                        status: newEntStatus.trim() || '活跃',
                        description: newEntDesc.trim(),
                      });
                      setNewEntName('');
                      setNewEntDesc('');
                      await loadProjectDetail(project.id);
                    }}
                    className="col-span-1 rounded-lg bg-slate-100 text-slate-950 font-semibold text-xs hover:opacity-90 transition cursor-pointer"
                  >
                    添加
                  </button>
                </div>

                <div className="flex-1 overflow-y-auto grid grid-cols-1 md:grid-cols-2 gap-3 content-start">
                  {filteredEntities.map((ent) => {
                      const isRefineOpen = entityRefineOpenId === ent.id;
                      const isEntityRefining = refiningEntityId === ent.id;
                      return (
                      <div key={ent.id} className="group rounded-xl border border-slate-800 bg-slate-900 hover:border-slate-700 p-3.5 space-y-2 transition">
                        <div className="flex items-center justify-between gap-2">
                          <div className="flex items-center gap-1.5 min-w-0">
                            <span className="rounded-md border border-slate-800 bg-slate-950 px-1.5 py-0.5 text-[10px] text-slate-400 shrink-0">
                              {ent.category}
                            </span>
                            <span className="text-[13px] font-semibold text-slate-100 truncate">{ent.name}</span>
                            <span className="rounded-md bg-slate-950 border border-slate-800 px-1.5 py-0.5 text-[10px] text-slate-400 shrink-0">
                              {ent.status}
                            </span>
                          </div>
                          <div className="flex items-center gap-1.5 shrink-0">
                            <button
                              type="button"
                              onClick={() => {
                                if (isRefineOpen) {
                                  setEntityRefineOpenId(null);
                                } else {
                                  setEntityRefineOpenId(ent.id);
                                  setEntityRefineInput('');
                                }
                              }}
                              className="inline-flex items-center gap-1 rounded-md border border-slate-800 bg-slate-950 px-2 py-0.5 text-[10px] text-slate-300 hover:text-slate-100 hover:border-slate-700 transition cursor-pointer"
                              title="输入要求让 AI 微调该设定条目"
                            >
                              <Wand2 className="w-3 h-3" />
                              微调
                            </button>
                            <button
                              type="button"
                              onClick={async () => {
                                await api.deleteEntity(project.id, ent.id);
                                await loadProjectDetail(project.id);
                              }}
                              className="opacity-0 group-hover:opacity-100 text-slate-500 hover:text-rose-400 transition cursor-pointer shrink-0"
                            >
                              <Trash2 className="w-3.5 h-3.5" />
                            </button>
                          </div>
                        </div>
                        <p className="text-xs text-slate-400 leading-relaxed">{ent.description || '（无描述）'}</p>
                        {isRefineOpen && (
                          <div className="pt-2 border-t border-slate-800 flex items-center gap-1.5">
                            <input
                              type="text"
                              value={entityRefineInput}
                              onChange={(e) => setEntityRefineInput(e.target.value)}
                              placeholder="输入调整要求（如：增加隐藏弱点、状态改为重伤）..."
                              className="flex-1 min-w-0 rounded-lg border border-slate-700 bg-slate-950 px-2.5 py-1 text-xs text-slate-100 placeholder:text-slate-500"
                            />
                            <label
                              title="手动勾选：默认关闭，勾选后持续保持开启，直到你手动取消"
                              className={`inline-flex items-center gap-1 rounded-lg border px-2 py-1 text-[11px] cursor-pointer select-none shrink-0 transition ${
                                entityRefineWebSearch
                                  ? 'border-amber-500/50 bg-amber-500/10 text-amber-300'
                                  : 'border-slate-700 bg-slate-950 text-slate-400 hover:text-slate-200'
                              }`}
                            >
                              <input
                                type="checkbox"
                                checked={entityRefineWebSearch}
                                onChange={(e) => setEntityRefineWebSearch(e.target.checked)}
                                className="accent-amber-400 w-3 h-3"
                              />
                              <span>联网</span>
                            </label>
                            <button
                              type="button"
                              disabled={isEntityRefining || !entityRefineInput.trim()}
                              onClick={async () => {
                                setRefiningEntityId(ent.id);
                                try {
                                  await api.refineEntity(project.id, ent.id, entityRefineInput.trim(), entityRefineWebSearch);
                                  await loadProjectDetail(project.id);
                                  setEntityRefineOpenId(null);
                                  setEntityRefineInput('');
                                  showToast(`已微调设定条目「${ent.name}」`);
                                } catch (err) {
                                  showToast(`微调失败：${(err as Error).message}`);
                                } finally {
                                  setRefiningEntityId(null);
                                }
                              }}
                              className="inline-flex items-center gap-1 rounded-lg bg-slate-100 px-2.5 py-1 text-[11px] font-semibold text-slate-950 hover:opacity-90 disabled:opacity-50 transition cursor-pointer shrink-0"
                            >
                              {isEntityRefining ? <Loader2 className="w-3 h-3 animate-spin" /> : <Sparkles className="w-3 h-3" />}
                              应用
                            </button>
                          </div>
                        )}
                      </div>
                      );
                    })}
                </div>
              </div>
            ) : tab === 'style_fingerprint' ? (
              (() => {
                const parsedScenes = parseStyleScenes(project.style_fingerprint || '');
                const activeMeta = STYLE_SCENE_META.find((m) => m.key === activeStyleScene) || STYLE_SCENE_META[0];
                const isStreamingAll = generating && styleExtractTarget === 'all' && styleStreamRaw.length > 0;
                return (
                  <div className="flex-1 grid grid-cols-12 gap-4 p-5 overflow-hidden">
                    <div className="col-span-5 flex flex-col gap-3 overflow-hidden">
                      <div className="text-xs text-slate-400">
                        粘贴标杆片段，可选择「一键全场景拆解」或针对特定场景（战斗/对话/打脸/日常/悬疑/环境）单独提取：
                      </div>
                      <select
                        value={styleExtractTarget}
                        onChange={(e) => setStyleExtractTarget(e.target.value as 'all' | StyleSceneKey)}
                        className="rounded-lg border border-slate-700 bg-slate-900 px-3 py-2 text-xs text-slate-100 focus:border-amber-500 focus:outline-none"
                      >
                        <option value="all">一键全场景拆解（7 个场景同时生成）</option>
                        {STYLE_SCENE_META.map((m) => (
                          <option key={m.key} value={m.key}>
                            仅提取：{m.label}
                          </option>
                        ))}
                      </select>
                      <textarea
                        value={styleSamples}
                        onChange={(e) => setStyleSamples(e.target.value)}
                        placeholder="在这里粘贴 500~5000 字文风样章（若只提取某场景，可贴该场景最经典的片段）..."
                        className="flex-1 rounded-xl border border-slate-800 bg-slate-900/70 p-3 text-xs text-slate-200 leading-relaxed focus:outline-none resize-none"
                      />
                      <button
                        onClick={handleExtractStyle}
                        disabled={generating}
                        className="inline-flex items-center justify-center gap-2 rounded-lg bg-slate-100 px-4 py-2 text-xs font-semibold text-slate-950 hover:opacity-90 disabled:opacity-50 transition cursor-pointer"
                      >
                        {generating ? <Loader2 className="w-3.5 h-3.5 animate-spin" /> : <Fingerprint className="w-3.5 h-3.5" />}
                        {styleExtractTarget === 'all' ? '一键拆解全部分场景指纹' : `提取「${STYLE_SCENE_META.find((m) => m.key === styleExtractTarget)?.short}」场景指纹`}
                      </button>
                    </div>
                    <div className="col-span-7 flex flex-col gap-3 overflow-hidden">
                      <div className="flex items-center justify-between gap-2">
                        <span className="text-xs font-semibold text-slate-100">分场景文风指纹库（写作台按场景精准注入）</span>
                        <button
                          onClick={() => void handleSaveAsset()}
                          disabled={saving}
                          title="快捷键 Ctrl+S / Cmd+S"
                          className={`inline-flex items-center gap-1.5 rounded-lg border px-3 py-1.5 text-xs transition cursor-pointer ${
                            dirtyTabs.style_fingerprint
                              ? 'border-amber-500/60 bg-amber-500/15 text-amber-300 font-semibold hover:bg-amber-500/25'
                              : 'border-slate-800 bg-slate-950 text-slate-200 hover:border-slate-700 hover:text-slate-100'
                          }`}
                        >
                          <Save className="w-3.5 h-3.5" />
                          {dirtyTabs.style_fingerprint ? '保存修改*' : '保存全部分场景指纹'}
                        </button>
                      </div>
                      <div className="flex flex-wrap gap-1.5">
                        {STYLE_SCENE_META.map((m) => {
                          const hasContent = parsedScenes[m.key].trim().length > 0;
                          const isActive = activeStyleScene === m.key;
                          return (
                            <button
                              key={m.key}
                              type="button"
                              onClick={() => setActiveStyleScene(m.key)}
                              className={`inline-flex items-center gap-1.5 rounded-lg px-2.5 py-1 text-xs transition cursor-pointer ${
                                isActive
                                  ? 'bg-slate-100 text-slate-950 font-semibold'
                                  : 'bg-slate-900 border border-slate-800 text-slate-300 hover:border-slate-700 hover:text-slate-100'
                              }`}
                            >
                              <span
                                className={`w-1.5 h-1.5 rounded-full ${
                                  hasContent ? (isActive ? 'bg-slate-950' : 'bg-emerald-400') : 'bg-slate-600'
                                }`}
                              />
                              {m.short}
                            </button>
                          );
                        })}
                      </div>
                      <div className="text-[11px] text-slate-400 px-1">
                        {isStreamingAll
                          ? '正在后台拆解全部分场景，完成后将自动分拆填充到上方各场景页签...'
                          : `${activeMeta.label}：${activeMeta.desc}`}
                      </div>
                      <textarea
                        value={isStreamingAll ? styleStreamRaw : parsedScenes[activeStyleScene]}
                        readOnly={isStreamingAll}
                        onChange={(e) => {
                          const next = { ...parsedScenes, [activeStyleScene]: e.target.value };
                          setProject({ ...project, style_fingerprint: serializeStyleScenes(next) });
                          setDirtyTabs((prev) => ({ ...prev, style_fingerprint: true }));
                        }}
                        placeholder={`这里保存【${activeMeta.label}】的量化指标与禁忌，可直接手动编辑，或从左侧提取...`}
                        className="flex-1 rounded-xl border border-slate-800 bg-slate-900/70 p-4 text-sm text-slate-200 font-mono leading-relaxed focus:border-amber-500/60 focus:outline-none resize-none"
                      />

                      {/* V4.0 Author Style Clone Personal Exemplars */}
                      <div className="rounded-xl border border-slate-800 bg-slate-900/80 p-3 space-y-2 max-h-56 overflow-y-auto shrink-0">
                        <div className="flex items-center justify-between text-xs">
                          <span className="font-semibold text-slate-100">
                            个人高光文风标本库（Author Style Clone · {authorExemplars.length} 段 · 最高优先级注入）
                          </span>
                        </div>
                        <div className="grid grid-cols-12 gap-1.5 text-xs">
                          <input
                            type="text"
                            value={exLabel}
                            onChange={(e) => setExLabel(e.target.value)}
                            placeholder="标签(如 打脸短句)"
                            className="col-span-3 rounded border border-slate-800 bg-slate-950 px-2 py-1 text-[11px] text-slate-100"
                          />
                          <select
                            value={exScene}
                            onChange={(e) => setExScene(e.target.value as StyleSceneKey)}
                            className="col-span-3 rounded border border-slate-800 bg-slate-950 px-2 py-1 text-[11px] text-slate-200"
                          >
                            {STYLE_SCENE_META.map((m) => (
                              <option key={m.key} value={m.key}>{m.short}</option>
                            ))}
                          </select>
                          <input
                            type="text"
                            value={exExcerpt}
                            onChange={(e) => setExExcerpt(e.target.value)}
                            placeholder="粘贴自己最满意的手写原文片段（>=20字）..."
                            className="col-span-4 rounded border border-slate-800 bg-slate-950 px-2 py-1 text-[11px] text-slate-100"
                          />
                          <button
                            type="button"
                            onClick={async () => {
                              if (exExcerpt.trim().length < 20) {
                                showToast('请粘贴至少 20 字的个人满意片段');
                                return;
                              }
                              await v4Api.createAuthorExemplar(project.id, {
                                scene_type: exScene,
                                label: exLabel.trim() || '手写高光',
                                excerpt: exExcerpt.trim(),
                              });
                              setExLabel('');
                              setExExcerpt('');
                              await loadProjectDetail(project.id);
                              showToast('已存入个人文风标本库');
                            }}
                            className="col-span-2 rounded-lg bg-slate-100 text-slate-950 font-semibold text-[11px] hover:opacity-90 transition cursor-pointer"
                          >
                            + 入库
                          </button>
                        </div>
                        {authorExemplars.length > 0 && (
                          <div className="space-y-1.5">
                            {authorExemplars.map((ex) => (
                              <div key={ex.id} className="rounded-lg border border-slate-800 bg-slate-950 p-2 text-[11px] flex items-start justify-between gap-2">
                                <div className="min-w-0 space-y-0.5">
                                  <div className="flex items-center gap-1.5 text-[10px] text-slate-400">
                                    <span className="rounded border border-slate-800 bg-slate-900 text-slate-300 px-1.5 py-0.2">{ex.scene_type}</span>
                                    <span className="text-slate-200 font-medium">{ex.label}</span>
                                    <span>均句 {ex.avg_sentence_len}字 · 对话 {Math.round(ex.dialogue_ratio * 100)}%</span>
                                  </div>
                                  <p className="text-slate-300 line-clamp-2">{ex.excerpt}</p>
                                </div>
                                <button
                                  type="button"
                                  onClick={async () => {
                                    await v4Api.deleteAuthorExemplar(project.id, ex.id);
                                    await loadProjectDetail(project.id);
                                  }}
                                  className="text-slate-500 hover:text-rose-400 cursor-pointer shrink-0"
                                >
                                  <Trash2 className="w-3 h-3" />
                                </button>
                              </div>
                            ))}
                          </div>
                        )}
                      </div>
                    </div>
                  </div>
                );
              })()
            ) : tab !== 'chapters' ? (
              <div className="flex-1 flex flex-col p-5 gap-3.5 overflow-hidden">
                {project && ['world_bible', 'character_matrix', 'total_outline', 'volume_outlines'].includes(tab) && (() => {
                  const lockedSet = new Set(guardStatus?.locked_fields || []);
                  const steps: Array<{ key: string; label: string; done: boolean; locked: boolean; target?: AssetTab }> = [
                    { key: 'logline', label: '立项卡', done: Boolean((project.logline || '').trim()), locked: false },
                    { key: 'world_bible', label: '世界观', done: Boolean((project.world_bible || '').trim()), locked: Boolean(guardStatus?.locked_fields?.includes('world_bible')), target: 'world_bible' },
                    { key: 'character_matrix', label: '人物卡', done: Boolean((project.character_matrix || '').trim()), locked: Boolean(guardStatus?.locked_fields?.includes('character_matrix')), target: 'character_matrix' },
                    { key: 'total_outline', label: '总纲', done: Boolean((project.total_outline || '').trim()), locked: Boolean(guardStatus?.locked_fields?.includes('total_outline')), target: 'total_outline' },
                    { key: 'volume_outlines', label: '分卷与章纲', done: Boolean((project.volume_outlines || '').trim()), locked: Boolean(guardStatus?.locked_fields?.includes('volume_outlines')), target: 'volume_outlines' },
                  ];
                  return (
                    <div className="shrink-0 flex flex-wrap items-center justify-between gap-2 rounded-lg border border-slate-800 bg-slate-900/70 px-3 py-1.5 text-[11px]">
                      <div className="flex flex-wrap items-center gap-1.5">
                        {steps.map((st, idx) => (
                          <div key={st.key} className="inline-flex items-center gap-1.5">
                            {idx > 0 && <ChevronRight className="w-3 h-3 text-slate-600" />}
                            <button
                              type="button"
                              onClick={() => st.target && setTab(st.target)}
                              className={`inline-flex items-center gap-1 rounded px-1.5 py-0.5 transition ${
                                st.target ? 'cursor-pointer hover:bg-slate-800' : 'cursor-default'
                              } ${
                                tab === st.key
                                  ? 'bg-slate-800 text-slate-100 font-semibold'
                                  : st.done
                                  ? 'text-emerald-300'
                                  : 'text-slate-500'
                              }`}
                            >
                              {st.locked ? <Lock className="w-2.5 h-2.5 text-amber-400" /> : st.done ? <Check className="w-2.5 h-2.5 text-emerald-400" /> : null}
                              <span>{st.label}</span>
                            </button>
                          </div>
                        ))}
                      </div>
                      <span className="text-slate-500">建议：上一层满意后点「锁定」，再生成下一层（不强制阻断）</span>
                    </div>
                  );
                })()}
                <div className="flex flex-wrap items-center justify-between gap-3 shrink-0">
                  <div className="flex items-center gap-3 min-w-0">
                    <div className="inline-flex rounded-lg border border-slate-800 bg-slate-900 p-0.5">
                      {['world_bible', 'character_matrix', 'total_outline', 'volume_outlines'].includes(tab) && (
                        <button
                          type="button"
                          onClick={() => setAssetViewMode('structured')}
                          className={`inline-flex items-center gap-1 rounded-md px-2.5 py-1 text-xs transition cursor-pointer ${
                            assetViewMode === 'structured' ? 'bg-slate-100 text-slate-950 font-semibold' : 'text-slate-400 hover:text-slate-100'
                          }`}
                        >
                          <ListTree className="w-3.5 h-3.5" />
                          结构视图
                        </button>
                      )}
                      <button
                        type="button"
                        onClick={() => setAssetViewMode('visual')}
                        className={`inline-flex items-center gap-1 rounded-md px-2.5 py-1 text-xs transition cursor-pointer ${
                          assetViewMode === 'visual' ? 'bg-slate-100 text-slate-950 font-semibold' : 'text-slate-400 hover:text-slate-100'
                        }`}
                      >
                        <Eye className="w-3.5 h-3.5" />
                        文档预览
                      </button>
                      <button
                        type="button"
                        onClick={() => setAssetViewMode('edit')}
                        className={`inline-flex items-center gap-1 rounded-md px-2.5 py-1 text-xs transition cursor-pointer ${
                          assetViewMode === 'edit' ? 'bg-slate-100 text-slate-950 font-semibold' : 'text-slate-400 hover:text-slate-100'
                        }`}
                      >
                        <PenLine className="w-3.5 h-3.5" />
                        Markdown 编辑
                      </button>
                    </div>
              {assetViewMode === 'structured' && ['world_bible', 'character_matrix', 'total_outline', 'volume_outlines'].includes(tab) && (
                      <div className="relative flex items-center">
                        <Search className="w-3.5 h-3.5 text-slate-500 absolute left-2.5 pointer-events-none" />
                        <input
                          type="text"
                          value={assetSearchQuery}
                          onChange={(e) => setAssetSearchQuery(e.target.value)}
                          placeholder="筛选本资产..."
                          className="w-36 lg:w-44 rounded-lg border border-slate-800 bg-slate-900 pl-8 pr-7 py-1 text-xs text-slate-100 placeholder:text-slate-500"
                        />
                        {assetSearchQuery && (
                          <button
                            type="button"
                            onClick={() => setAssetSearchQuery('')}
                            title="清除筛选"
                            className="absolute right-2 text-slate-500 hover:text-slate-200 cursor-pointer"
                          >
                            <X className="w-3 h-3" />
                          </button>
                        )}
                      </div>
                    )}
                    <span className="text-xs text-slate-500 truncate hidden xl:inline">{ASSET_META[tab].desc}</span>
                  </div>
                  <div className="flex flex-wrap items-center gap-2">
                    <div className="inline-flex items-center gap-1">
                      <button
                        type="button"
                        onClick={() => {
                          setInstrDraft(extraInstruction);
                          setShowInstrModal(true);
                        }}
                        title={extraInstruction.trim() || '点击打开多行窗口填写补充要求或微调指令'}
                        className={`inline-flex items-center gap-1.5 rounded-lg border px-2.5 py-1.5 text-xs transition cursor-pointer ${
                          extraInstruction.trim()
                            ? 'border-amber-500/50 bg-amber-500/10 text-amber-300 hover:bg-amber-500/20'
                            : 'border-slate-800 bg-slate-900 text-slate-300 hover:text-slate-100 hover:border-slate-700'
                        }`}
                      >
                        <MessageSquarePlus className="w-3.5 h-3.5 shrink-0" />
                        <span>{extraInstruction.trim() ? '补充要求已设' : '补充要求'}</span>
                        {extraInstruction.trim() && (
                          <span className="max-w-[120px] truncate rounded bg-slate-950/60 px-1.5 py-0.5 text-[10px] text-amber-200">
                            {extraInstruction.trim()}
                          </span>
                        )}
                      </button>
                      {extraInstruction.trim() && (
                        <button
                          type="button"
                          onClick={() => setExtraInstruction('')}
                          title="清空补充要求"
                          className="inline-flex items-center justify-center rounded-lg border border-slate-800 bg-slate-900 p-1.5 text-slate-400 hover:text-rose-400 hover:border-rose-500/40 cursor-pointer"
                        >
                          <X className="w-3 h-3" />
                        </button>
                      )}
                    </div>
                    <label
                      title="手动勾选：默认关闭，勾选后在设定生成 / 微调 / 续写 / 排雷中持续保持开启，直到你手动取消"
                      className={`inline-flex items-center gap-1.5 rounded-lg border px-2.5 py-1.5 text-xs cursor-pointer select-none transition ${
                        webSearchOptIn
                          ? 'border-amber-500/50 bg-amber-500/15 text-amber-300'
                          : 'border-slate-800 bg-slate-900 text-slate-400 hover:text-slate-200 hover:border-slate-700'
                      }`}
                    >
                      <input
                        type="checkbox"
                        checked={webSearchOptIn}
                        onChange={(e) => setWebSearchOptIn(e.target.checked)}
                        className="accent-amber-400 w-3.5 h-3.5"
                      />
                      <Globe2 className="w-3.5 h-3.5 shrink-0" />
                      <span>联网检索</span>
                      {webSearchOptIn && (
                        <span className="rounded bg-amber-500/20 px-1 py-0.5 text-[10px] font-medium text-amber-200">
                          已启用
                        </span>
                      )}
                    </label>
                    {tab === 'character_matrix' && (project.character_matrix || '').trim() && (
                      <button
                        type="button"
                        onClick={() => void handleGenerateAsset('expand_new')}
                        disabled={generating || refiningAsset}
                        title="结合世界观、大纲与已有章节，增量生成 3~6 位全新角色并追加到现有角色库（自动备份快照）"
                        className="inline-flex items-center gap-1.5 rounded-lg border border-amber-500/40 bg-amber-500/10 px-3 py-1.5 text-xs font-medium text-amber-300 hover:bg-amber-500/20 disabled:opacity-50 transition cursor-pointer"
                      >
                        <Sparkles className="w-3.5 h-3.5" />
                        扩展新人物
                      </button>
                    )}
                    {['world_bible', 'total_outline', 'volume_outlines'].includes(tab) &&
                      Boolean((project[tab as keyof NovelProject] as string)?.trim()) && (
                        <button
                          type="button"
                          onClick={() => void handleGenerateAsset(undefined, true)}
                          disabled={generating || refiningAsset}
                          title={
                            tab === 'total_outline'
                              ? '自动识别当前最高卷号并续写后续 2~3 卷（自动备份快照并追加）'
                              : tab === 'volume_outlines'
                              ? '承接上一卷卷末钩子与下幕变现物品，续写下一卷故事卡与细纲节点（自动备份快照并追加）'
                              : '补充新地图/新势力/新规则/新道具设定并追加到末尾（自动备份快照）'
                          }
                          className="inline-flex items-center gap-1.5 rounded-lg border border-amber-500/40 bg-amber-500/10 px-3 py-1.5 text-xs font-medium text-amber-300 hover:bg-amber-500/20 disabled:opacity-50 transition cursor-pointer"
                        >
                          <Sparkles className="w-3.5 h-3.5" />
                          {tab === 'total_outline'
                            ? '续写后续卷'
                            : tab === 'volume_outlines'
                            ? '续写下一卷'
                            : '补充新设定'}
                        </button>
                      )}
                    <button
                      type="button"
                      onClick={() => {
                        const hasDownstream = Boolean(
                          (project.total_outline || '').trim() ||
                          (project.volume_outlines || '').trim() ||
                          (project.chapters?.length ?? 0) > 0
                        );
                        if (tab === 'character_matrix' && (project.character_matrix || '').trim() && hasDownstream) {
                          setShowCharModeModal(true);
                          return;
                        }
                        void handleGenerateAsset();
                      }}
                      disabled={generating || refiningAsset}
                      className="inline-flex items-center gap-1.5 rounded-lg bg-slate-100 px-3 py-1.5 text-xs font-semibold text-slate-950 hover:opacity-90 disabled:opacity-50 transition cursor-pointer"
                    >
                      {generating ? <Loader2 className="w-3.5 h-3.5 animate-spin" /> : <Sparkles className="w-3.5 h-3.5" />}
                      AI 模板生成
                    </button>
                    {['world_bible', 'character_matrix', 'total_outline', 'volume_outlines'].includes(tab) && (
                      <button
                        type="button"
                        disabled={generating || refiningAsset || !(project[tab as keyof NovelProject] as string)?.trim()}
                        title="在当前内容基础上，按左侧输入框的要求进行定向二次微调"
                        onClick={async () => {
                          if (!project) return;
                          const instr = extraInstruction.trim();
                          if (!instr) {
                            setInstrDraft('');
                            setShowInstrModal(true);
                            return;
                          }
                          setRefiningAsset(true);
                          try {
                            const res = await api.refineProjectAsset(project.id, {
                              field: tab,
                              current_content: String(project[tab as keyof NovelProject] || ''),
                              instruction: instr,
                              ...(webSearchOptIn ? { enable_web_search: true } : {}),
                            });
                            const targetPid = project.id;
                            const targetTab = tab;
                            setProject((prev) => (prev && prev.id === targetPid ? { ...prev, [targetTab]: res.content } : prev));
                            setDirtyTabs((prev) => ({ ...prev, [targetTab]: false }));
                            setExtraInstruction('');
                            void refreshAssetSnapshots(targetPid, targetTab);
                            showToast(`已按要求微调并保存「${ASSET_META[targetTab].label}」`);
                          } catch (err) {
                            showToast(`微调失败：${(err as Error).message}`);
                          } finally {
                            setRefiningAsset(false);
                          }
                        }}
                        className="inline-flex items-center gap-1.5 rounded-lg border border-slate-700 bg-slate-900 px-3 py-1.5 text-xs font-medium text-slate-100 hover:bg-slate-800 disabled:opacity-45 transition cursor-pointer"
                      >
                        {refiningAsset ? <Loader2 className="w-3.5 h-3.5 animate-spin" /> : <Wand2 className="w-3.5 h-3.5" />}
                        {refiningAsset ? '微调中...' : 'AI 按要求微调'}
                      </button>
                    )}
                    {tab === 'volume_outlines' && (
                      <button
                        type="button"
                        disabled={generating || saving || Boolean(guardStatus?.locked_fields?.includes('volume_outlines')) || !(project.volume_outlines || '').trim()}
                        title={Boolean(guardStatus?.locked_fields?.includes('volume_outlines')) ? '分卷大纲已锁定，请先解锁' : '清空当前分卷大纲以便重新规划'}
                        onClick={async () => {
                          if (!project || Boolean(guardStatus?.locked_fields?.includes('volume_outlines'))) return;
                          if (!window.confirm('确认清空当前分卷大纲？系统不会自动删除已有章节细纲，请确认后再执行。')) return;
                          setSaving(true);
                          try {
                            const updated = await api.updateProject(project.id, { volume_outlines: '', skip_post_check: true });
                            setProject(updated);
                            setDirtyTabs((prev) => ({ ...prev, volume_outlines: false }));
                            void refreshGuardStatus(project.id);
                            showToast('已清空分卷大纲');
                          } catch (err) {
                            showToast(err instanceof ApiError && err.status === 423 ? err.message : `清空失败：${(err as Error).message}`);
                          } finally {
                            setSaving(false);
                          }
                        }}
                        className="inline-flex items-center gap-1.5 rounded-lg border border-rose-500/35 bg-rose-500/10 px-3 py-1.5 text-xs font-medium text-rose-400 hover:bg-rose-500/20 disabled:opacity-40 transition cursor-pointer"
                      >
                        <Trash2 className="w-3.5 h-3.5" />
                        清空分卷
                      </button>
                    )}
                    {tab === 'world_bible' && (
                      <>
                        <button
                          type="button"
                          onClick={handleAuditWorld}
                          disabled={generating}
                          data-tip={"毒舌编辑排雷 (10问)\n用 T1 架构模型按起点/番茄商业签书标准，从金手指漏洞、战力崩坏、毒点雷区等 10 个维度深挖世界观隐患，结果自动存档并支持查看历次版本。"}
                          className="inline-flex items-center gap-1.5 rounded-lg border border-rose-500/30 bg-rose-500/10 px-3 py-1.5 text-xs font-medium text-rose-400 hover:bg-rose-500/20 transition cursor-pointer"
                        >
                          <ShieldAlert className="w-3.5 h-3.5" />
                          编辑排雷(10问)
                        </button>
                        {!auditResult && auditHistory.length > 0 && (
                          <button
                            type="button"
                            onClick={() => {
                              setActiveAuditHistId(auditHistory[0].id);
                              setAuditResult(auditHistory[0].content);
                            }}
                            data-tip="打开已存档的历次排雷 10 问报告"
                            className="inline-flex items-center gap-1 rounded-lg border border-slate-800 bg-slate-900 px-2.5 py-1.5 text-xs text-slate-300 hover:border-slate-700 cursor-pointer"
                          >
                            <RotateCcw className="w-3 h-3" />
                            排雷历史({auditHistory.length})
                          </button>
                        )}
                      </>
                    )}
                    {assetSnapshots.length > 0 && (
                      <select
                        value={previewingSnapshot ? String(previewingSnapshot.id) : ''}
                        onChange={(e) => {
                          const val = e.target.value;
                          if (!project) return;
                          if (val === '__return__' || val === '') {
                            if (previewingSnapshot) {
                              setProject({ ...project, [tab]: previewingSnapshot.prePreviewContent });
                              setPreviewingSnapshot(null);
                              showToast('已返回当前版本');
                            }
                            return;
                          }
                          const picked = assetSnapshots.find((s) => String(s.id) === val);
                          if (!picked) return;
                          const preContent = previewingSnapshot
                            ? previewingSnapshot.prePreviewContent
                            : String(project[tab as keyof NovelProject] || '');
                          setPreviewingSnapshot({
                            id: picked.id,
                            createdAt: picked.created_at.replace('T', ' ').slice(5, 16),
                            prePreviewContent: preContent,
                          });
                          setProject({ ...project, [tab]: picked.content });
                        }}
                        data-tip={"设定覆盖前历史快照\n选择后仅进入只读预览，不会直接覆盖当前草稿，可随时一键返回当前版本。"}
                        className={`rounded-lg border px-2 py-1.5 text-xs cursor-pointer max-w-[160px] ${
                          previewingSnapshot
                            ? 'border-amber-500/60 bg-amber-500/10 text-amber-300'
                            : 'border-slate-800 bg-slate-900 text-slate-300'
                        }`}
                      >
                        {previewingSnapshot && <option value="__return__">↩ 返回当前版本</option>}
                        <option value="">历史快照 ({assetSnapshots.length})</option>
                        {assetSnapshots.map((s) => (
                          <option key={s.id} value={String(s.id)}>
                            {s.created_at.replace('T', ' ').slice(5, 16)} · 预览旧版
                          </option>
                        ))}
                      </select>
                    )}
                    {project && ['world_bible', 'character_matrix', 'total_outline', 'volume_outlines'].includes(tab) && (
                      <button
                        type="button"
                        onClick={() => {
                          void refreshAssetSnapshots(project.id, tab);
                          setAssetHistoryOpen(true);
                        }}
                        data-tip="打开资产历史快照对比（统一/并排 Diff、手动存快照、一键恢复并自动备份）"
                        className="inline-flex items-center gap-1 rounded-lg border border-slate-800 bg-slate-900 px-2.5 py-1.5 text-xs text-slate-200 hover:border-amber-500/40 hover:text-amber-300 transition cursor-pointer"
                      >
                        <History className="w-3.5 h-3.5" />
                        <span>快照对比{assetSnapshots.length > 0 ? ` (${assetSnapshots.length})` : ''}</span>
                      </button>
                    )}
                    {project && ['world_bible', 'character_matrix', 'total_outline', 'volume_outlines', 'style_fingerprint'].includes(tab) && (
                      <>
                        <button
                          type="button"
                          onClick={() => void handleToggleAssetLock(tab)}
                          title={guardStatus?.locked_fields?.includes(tab) ? '点击解锁该设定' : '点击锁定该设定（防止误改或 AI 覆盖）'}
                          className={`inline-flex items-center gap-1 rounded-lg border px-2.5 py-1.5 text-xs transition cursor-pointer ${
                            guardStatus?.locked_fields?.includes(tab)
                              ? 'border-amber-500/50 bg-amber-500/15 text-amber-300'
                              : 'border-slate-800 bg-slate-900 text-slate-300 hover:border-slate-700'
                          }`}
                        >
                          {guardStatus?.locked_fields?.includes(tab) ? <Lock className="w-3.5 h-3.5" /> : <Unlock className="w-3.5 h-3.5" />}
                          <span>{guardStatus?.locked_fields?.includes(tab) ? '已锁定' : '锁定'}</span>
                        </button>
                        <button
                          type="button"
                          onClick={() => void handlePreviewAssetImpact(tab)}
                          title="零 Token 扫描修改当前资产会波及哪些下游卷、章纲与正文"
                          className="inline-flex items-center gap-1 rounded-lg border border-slate-800 bg-slate-900 px-2.5 py-1.5 text-xs text-slate-300 hover:border-amber-500/40 hover:text-amber-300 transition cursor-pointer"
                        >
                          <ShieldCheck className="w-3.5 h-3.5" />
                          <span>波及预览</span>
                        </button>
                        <button
                          type="button"
                          onClick={() => void handleOpenDualBiosSnapshots()}
                          title="批次级双 BIOS 快照中心（支持一键整体回滚）"
                          className="inline-flex items-center gap-1 rounded-lg border border-slate-800 bg-slate-900 px-2.5 py-1.5 text-xs text-slate-300 hover:border-indigo-500/40 hover:text-indigo-300 transition cursor-pointer"
                        >
                          <History className="w-3.5 h-3.5" />
                          <span>双BIOS</span>
                        </button>
                      </>
                    )}
                    <button
                      type="button"
                      onClick={() => void handleSaveAsset()}
                      disabled={saving}
                      title="快捷键 Ctrl+S / Cmd+S"
                      className={`inline-flex items-center gap-1.5 rounded-lg border px-3 py-1.5 text-xs font-medium transition cursor-pointer ${
                        dirtyTabs[tab]
                          ? 'border-amber-500/60 bg-amber-500/15 text-amber-300 hover:bg-amber-500/25'
                          : 'border-slate-800 bg-slate-900 text-slate-200 hover:border-slate-700'
                      }`}
                    >
                      <Save className="w-3.5 h-3.5" />
                      {dirtyTabs[tab] ? '保存*' : '保存'}
                    </button>
                  </div>
                </div>

                {previewingSnapshot && (
                  <div className="shrink-0 flex flex-wrap items-center justify-between gap-2 rounded-xl border border-amber-500/40 bg-amber-500/10 px-3.5 py-2 text-xs text-amber-200">
                    <span>
                      正在预览旧版快照（{previewingSnapshot.createdAt}），尚未覆盖当前版本
                    </span>
                    <div className="flex items-center gap-2">
                      <button
                        type="button"
                        onClick={() => {
                          if (!project) return;
                          setProject({ ...project, [tab]: previewingSnapshot.prePreviewContent });
                          setPreviewingSnapshot(null);
                          showToast('已返回当前版本');
                        }}
                        className="rounded-lg border border-amber-400/50 bg-slate-900 px-2.5 py-1 text-xs font-medium text-amber-200 hover:bg-slate-800 cursor-pointer"
                      >
                        返回当前版本
                      </button>
                      <button
                        type="button"
                        onClick={() => {
                          setDirtyTabs((prev) => ({ ...prev, [tab]: true }));
                          setPreviewingSnapshot(null);
                          showToast('已载入该快照到草稿，请点击右上角「保存」正式生效');
                        }}
                        className="rounded-lg bg-amber-500 px-2.5 py-1 text-xs font-semibold text-slate-950 hover:opacity-90 cursor-pointer"
                      >
                        确认恢复此版本
                      </button>
                    </div>
                  </div>
                )}

                {project && (() => {
                  const currentDirty = guardStatus?.dirty_fields?.[tab];
                  const order: Array<{ key: 'character_matrix' | 'total_outline' | 'volume_outlines'; label: string }> = [
                    { key: 'character_matrix', label: '人物卡矩阵' },
                    { key: 'total_outline', label: '全书总纲' },
                    { key: 'volume_outlines', label: '分卷大纲' },
                  ];
                  const staleDown = order.filter((o) => o.key !== tab && guardStatus?.dirty_fields?.[o.key]);
                  if (!currentDirty && staleDown.length === 0) return null;
                  return (
                    <div className="flex flex-wrap items-center justify-between gap-x-3 gap-y-1.5 rounded-xl border border-amber-500/40 bg-amber-500/10 px-3.5 py-2 text-xs text-amber-200 shrink-0">
                      <div className="flex flex-wrap items-center gap-x-3 gap-y-1.5 min-w-0">
                        {currentDirty && (
                          <span className="leading-snug">
                            当前待同步：{currentDirty.reason || '上游设定已更新（未自动覆盖当前内容）'}
                          </span>
                        )}
                        {staleDown.length > 0 && (
                          <div className="flex flex-wrap items-center gap-1.5">
                            <span className="text-amber-300 shrink-0">
                              {currentDirty ? '其他待同步：' : '待同步下游：'}
                            </span>
                            {staleDown.map((d) => (
                              <button
                                key={d.key}
                                type="button"
                                onClick={() => setTab(d.key)}
                                className="rounded border border-amber-500/40 bg-amber-500/15 px-2 py-0.5 text-[11px] font-medium text-amber-300 hover:bg-amber-500/25 cursor-pointer"
                              >
                                去同步「{d.label}」{Boolean(guardStatus?.locked_fields?.includes(d.key)) ? '（已锁）' : ''}
                              </button>
                            ))}
                          </div>
                        )}
                      </div>
                      {currentDirty && (
                        <button
                          type="button"
                          onClick={() => void handleClearAssetDirty(tab)}
                          className="rounded border border-amber-500/40 bg-amber-500/15 px-2 py-0.5 text-[11px] font-medium text-amber-200 hover:bg-amber-500/25 cursor-pointer shrink-0"
                        >
                          清除标记
                        </button>
                      )}
                    </div>
                  );
                })()}

                {generating && (
                  <div className="flex flex-wrap items-center justify-between gap-2 rounded-xl border border-slate-800 bg-slate-900 px-3.5 py-2 text-xs text-slate-300 shrink-0">
                    <div className="flex items-center gap-2 flex-wrap">
                      <Loader2 className="w-3.5 h-3.5 animate-spin text-slate-300" />
                      <span>
                        正在后台流式生成「{ASSET_META[wizGeneratingField || tab]?.label || ASSET_META[tab as keyof typeof ASSET_META].label}」
                        （已生成 {(project[wizGeneratingField || tab] || '').length} 字）...
                      </span>
                      {liveAssetSpeed && (
                        <span className="inline-flex items-center gap-1 rounded-md border border-emerald-500/30 bg-emerald-500/10 px-2 py-0.5 text-[11px] font-mono text-emerald-300">
                          <Zap className="w-3 h-3 shrink-0" />
                          {formatLiveSpeedBadge(liveAssetSpeed)}
                        </span>
                      )}
                    </div>
                    {wizProjId === project.id && (
                      <button
                        type="button"
                        onClick={openWizard}
                        className="rounded-lg border border-slate-700 bg-slate-950 px-2.5 py-1 text-[11px] font-medium text-slate-200 hover:border-slate-600 cursor-pointer"
                      >
                        回到 5 步向导
                      </button>
                    )}
                  </div>
                )}

                <div className="flex-1 flex overflow-hidden">
                  <div className="flex-1 min-w-0 h-full flex flex-col overflow-hidden">
                    {assetViewMode === 'structured' && tab === 'world_bible' ? (
                      <WorldBibleWikiView
                        content={project.world_bible || ''}
                        searchQuery={assetSearchQuery}
                        onClearSearch={() => setAssetSearchQuery('')}
                        onChangeContent={(nextMd, label) => {
                          setProject((prev) => (prev ? { ...prev, world_bible: nextMd } : prev));
                          setDirtyTabs((prev) => ({ ...prev, world_bible: true }));
                          showToast(`已更新「${label || '世界观条目'}」（请点击右上角保存写入库）`);
                        }}
                      />
                    ) : assetViewMode === 'structured' && tab === 'character_matrix' ? (
                      <CharacterCardsView
                        content={project.character_matrix || ''}
                        searchQuery={assetSearchQuery}
                        onFocusInGraph={() => setShowGraphModal(true)}
                        onToast={showToast}
                        onClearSearch={() => setAssetSearchQuery('')}
                        onChangeContent={(nextMd, label) => {
                          setProject((prev) => (prev ? { ...prev, character_matrix: nextMd } : prev));
                          setDirtyTabs((prev) => ({ ...prev, character_matrix: true }));
                          showToast(`已更新「${label || '人物卡'}」（请点击右上角保存写入库）`);
                        }}
                      />
                    ) : assetViewMode === 'structured' && tab === 'total_outline' ? (
                      <TotalOutlineLanesView
                        content={project.total_outline || ''}
                        searchQuery={assetSearchQuery}
                        onClearSearch={() => setAssetSearchQuery('')}
                        onChangeContent={(nextMd, label) => {
                          setProject((prev) => (prev ? { ...prev, total_outline: nextMd } : prev));
                          setDirtyTabs((prev) => ({ ...prev, total_outline: true }));
                          showToast(`已更新「${label || '卷级泳道'}」（请点击右上角保存写入库）`);
                        }}
                      />
                    ) : assetViewMode === 'structured' && tab === 'volume_outlines' ? (
                      <VolumeStoryCardsView
                        content={project.volume_outlines || ''}
                        chapters={project.chapters || []}
                        searchQuery={assetSearchQuery}
                        onJumpToWriter={(chapterId) => onJumpToWriter(project.id, chapterId)}
                        onJumpToChapters={() => setTab('chapters')}
                        onClearSearch={() => setAssetSearchQuery('')}
                        onChangeContent={(nextMd, label) => {
                          setProject((prev) => (prev ? { ...prev, volume_outlines: nextMd } : prev));
                          setDirtyTabs((prev) => ({ ...prev, volume_outlines: true }));
                          showToast(`已更新「${label || '故事卡'}」（请点击右上角保存写入库）`);
                        }}
                      />
                    ) : assetViewMode === 'visual' || assetViewMode === 'structured' ? (
                      <MarkdownViewer content={project[tab] || ''} />
                    ) : (
                      <textarea
                        value={project[tab] || ''}
                        onChange={(e) => {
                          setProject({ ...project, [tab]: e.target.value });
                          setDirtyTabs((prev) => ({ ...prev, [tab]: true }));
                        }}
                        placeholder={`这里将保存《${project.title}》的${ASSET_META[tab as keyof typeof ASSET_META].label}（支持 Markdown），可点击右上角 AI 一键生成，也可手动编辑。`}
                        className="flex-1 h-full rounded-xl border border-slate-800 bg-slate-900 p-5 text-[13px] text-slate-200 font-mono leading-7 resize-none"
                      />
                    )}
                  </div>
                  {tab === 'world_bible' && auditResult && (
                    <>
                      <div
                        onMouseDown={startDragAuditWidth}
                        onDoubleClick={() => {
                          setAuditPanelWidth(400);
                          try {
                            localStorage.setItem('moshu:auditPanelWidth', '400');
                          } catch {}
                        }}
                        data-tip={"左右拖拽调整排雷报告宽度\n双击恢复默认宽度。"}
                        className="nf-resizer mx-1.5"
                      />
                      <div
                        style={{ width: auditPanelWidth }}
                        className="shrink-0 rounded-xl border border-slate-800 bg-slate-900 p-4 overflow-y-auto space-y-2.5"
                      >
                        <div className="flex items-center justify-between gap-2 text-xs font-semibold text-rose-400">
                          <span>毒舌编辑排雷报告</span>
                          <button onClick={() => setAuditResult('')} className="text-slate-400 hover:text-slate-100 cursor-pointer">
                            收起
                          </button>
                        </div>
                        {auditHistory.length > 0 && (
                          <AiHistoryBar
                            compact
                            label="排雷记录"
                            items={auditHistory}
                            activeId={activeAuditHistId}
                            onSelect={(item) => {
                              setActiveAuditHistId(item.id);
                              setAuditResult(item.content);
                            }}
                            onDelete={async (item) => {
                              try {
                                await aiHistoryApi.remove(item.id);
                                const next = auditHistory.filter((x) => x.id !== item.id);
                                setAuditHistory(next);
                                if (activeAuditHistId === item.id) {
                                  if (next.length > 0) {
                                    setActiveAuditHistId(next[0].id);
                                    setAuditResult(next[0].content);
                                  } else {
                                    setActiveAuditHistId(null);
                                    setAuditResult('');
                                  }
                                }
                              } catch {
                                // ignore
                              }
                            }}
                          />
                        )}
                        <div className="text-xs text-slate-300 whitespace-pre-wrap leading-relaxed">
                          {auditResult}
                        </div>
                      </div>
                    </>
                  )}
                </div>
              </div>
            ) : (
              <div className="flex-1 flex overflow-hidden">
                <div
                  style={{ width: chaptersListWidth }}
                  className="shrink-0 border-r border-slate-800 bg-slate-900/40 p-4 flex flex-col gap-3 overflow-y-auto"
                >
                  {radar && (radar.warnings.length > 0 || radar.open_foreshadows.length > 0) && (
                    <div className="rounded-xl border border-slate-800 bg-slate-900 p-3 text-[11px] space-y-1.5">
                      <div className="flex items-center gap-1.5 font-semibold text-slate-200">
                        <Activity className="w-3.5 h-3.5 text-slate-400" />
                        <span>爽点雷达与伏笔提醒</span>
                      </div>
                      {radar.warnings.map((w, idx) => (
                        <div key={idx} className="text-rose-400 leading-relaxed">• {w}</div>
                      ))}
                      {radar.open_foreshadows.length > 0 && (
                        <div className="text-slate-400 leading-relaxed">
                          • 未回收伏笔 ({radar.open_foreshadows.length})：{radar.open_foreshadows.map((f) => f.name).join('、')}
                        </div>
                      )}
                      <div className="flex flex-wrap items-center gap-1.5 mt-1">
                        <button
                          type="button"
                          onClick={async () => {
                            setGenerating(true);
                            try {
                              const rep = await sceneApi.golden3Diagnostic(project.id);
                              setGolden3(rep);
                              void loadProjectAiHistories(project.id, 'golden_3');
                            } catch (err) {
                              showToast((err as Error).message);
                            } finally {
                              setGenerating(false);
                            }
                          }}
                          disabled={generating}
                          data-tip={"黄金三章商业对标诊断\n对照起点/番茄前 1 万字留存标准，逐章诊断第 1~3 章开篇切入、危机感、金手指兑现与章末钩子，结果自动存档。"}
                          className="inline-flex items-center gap-1 rounded-md border border-slate-800 bg-slate-950 px-2.5 py-1 text-[11px] font-medium text-slate-200 hover:border-slate-700 cursor-pointer"
                        >
                          <Award className="w-3 h-3" />
                          黄金三章商业对标诊断
                        </button>
                        {golden3History.length > 0 && (
                          <button
                            type="button"
                            onClick={() => {
                              try {
                                const parsed = JSON.parse(golden3History[0].content) as Golden3Report;
                                setActiveGolden3HistId(golden3History[0].id);
                                setGolden3(parsed);
                              } catch {
                                // ignore
                              }
                            }}
                            data-tip="查看历次黄金三章商业对标诊断报告"
                            className="inline-flex items-center gap-1 rounded-md border border-slate-800 bg-slate-950 px-2 py-1 text-[11px] text-slate-400 hover:text-slate-100 cursor-pointer"
                          >
                            <RotateCcw className="w-3 h-3" />
                            历史({golden3History.length})
                          </button>
                        )}
                      </div>
                    </div>
                  )}
                  <div className="flex gap-1.5">
                    <input
                      type="number"
                      min={1}
                      value={newChNum}
                      onChange={(e) => setNewChNum(Number(e.target.value))}
                      className="w-16 rounded-lg border border-slate-800 bg-slate-950 px-2 py-1.5 text-xs text-slate-100"
                    />
                    <input
                      type="text"
                      value={newChTitle}
                      onChange={(e) => setNewChTitle(e.target.value)}
                      placeholder="新章节标题..."
                      className="flex-1 min-w-0 rounded-lg border border-slate-800 bg-slate-950 px-2.5 py-1.5 text-xs text-slate-100 placeholder:text-slate-500"
                    />
                    <button
                      type="button"
                      onClick={handleCreateChapter}
                      title="新增章节"
                      className="rounded-lg bg-slate-100 px-2.5 py-1.5 text-xs font-semibold text-slate-950 hover:opacity-90 transition cursor-pointer"
                    >
                      <Plus className="w-4 h-4" />
                    </button>
                  </div>

                  {outlineVolumeGroups.length > 0 && (
                    <div className="rounded-xl border border-slate-800 bg-slate-900/60 p-2.5 space-y-2">
                      <div className="flex items-center justify-between gap-2">
                        <span className="text-[11px] font-semibold text-slate-200">卷 → 阶段导航</span>
                        {activeOutlineStage && (
                          <span className="text-[10px] text-slate-400">
                            第 {activeOutlineStage.startChapter}–{activeOutlineStage.endChapter} 章
                          </span>
                        )}
                      </div>
                      <div className="space-y-1.5 max-h-48 overflow-y-auto pr-0.5">
                        {outlineVolumeGroups.map((vg) => (
                          <div key={vg.volumeTitle} className="space-y-1">
                            <div className="text-[10px] font-medium text-slate-500 px-1 truncate">{vg.volumeTitle}</div>
                            {vg.stages.map((st) => {
                              const isSel = activeOutlineStage?.id === st.id;
                              const badge = st.status === 'completed' ? `已完稿 ${st.writtenCount} 章` : st.status === 'outlined' ? `已有细纲 ${st.outlineCount} 章` : '未出细纲';
                              const badgeCls = st.status === 'completed' ? 'bg-emerald-500/15 text-emerald-400' : st.status === 'outlined' ? 'bg-slate-800 text-slate-200' : 'bg-rose-500/10 text-rose-400';
                              return (
                                <button
                                  key={st.id}
                                  type="button"
                                  onClick={() => {
                                    setActiveStageId(st.id);
                                    if (st.chapters.length > 0) setSelectedChapter(st.chapters[0]);
                                  }}
                                  className={`w-full text-left rounded-lg border px-2 py-1.5 text-[11px] transition cursor-pointer ${isSel ? 'border-slate-500 bg-slate-900 text-slate-100' : 'border-slate-800/80 bg-slate-950/60 text-slate-300 hover:border-slate-700'}`}
                                >
                                  <div className="flex items-center justify-between gap-1.5">
                                    <span className="truncate font-medium">{st.title}</span>
                                    <span className={`shrink-0 rounded px-1.5 py-0.5 text-[9px] font-medium ${badgeCls}`}>{badge}</span>
                                  </div>
                                </button>
                              );
                            })}
                          </div>
                        ))}
                      </div>
                      {activeOutlineStage && (
                        <div className="space-y-1.5">
                          <label className="flex items-center justify-between gap-2 rounded-lg border border-slate-800 bg-slate-950/60 px-2 py-1 text-[10px] text-slate-300 cursor-pointer">
                            <span>生成模式：{batchOverwriteExisting ? '覆盖未锁定旧细纲' : '仅补空（跳过已有）'}</span>
                            <input
                              type="checkbox"
                              checked={batchOverwriteExisting}
                              onChange={(e) => setBatchOverwriteExisting(e.target.checked)}
                              className="accent-amber-500 cursor-pointer"
                            />
                          </label>
                          <button
                            type="button"
                            disabled={batchGenerating || generating || clearingOutlines}
                            onClick={() => void handleBatchGenerateStage(activeOutlineStage)}
                            className={`w-full inline-flex items-center justify-center gap-1.5 rounded-lg px-2.5 py-1.5 text-[11px] font-semibold transition cursor-pointer disabled:opacity-50 ${activeOutlineStage.status === 'empty' ? 'bg-slate-100 text-slate-950 hover:opacity-90' : 'border border-slate-700 bg-slate-950 text-slate-200 hover:border-slate-500'}`}
                          >
                            {batchGenerating ? <Loader2 className="w-3 h-3 animate-spin" /> : <Sparkles className="w-3 h-3" />}
                            {batchGenerating ? '正在生成阶段章纲...' : activeOutlineStage.status === 'empty' ? `生成一个阶段的章纲（第 ${activeOutlineStage.startChapter}–${activeOutlineStage.endChapter} 章）` : batchOverwriteExisting ? `覆盖重写未锁定章纲（第 ${activeOutlineStage.startChapter}–${activeOutlineStage.endChapter} 章）` : `补全本阶段空缺章纲（第 ${activeOutlineStage.startChapter}–${activeOutlineStage.endChapter} 章）`}
                          </button>
                          <button
                            type="button"
                            disabled={batchGenerating || generating || clearingOutlines}
                            onClick={() => handleClearStageUnlockedOutlines(activeOutlineStage)}
                            className="w-full inline-flex items-center justify-center gap-1.5 rounded-lg border border-rose-500/35 bg-rose-500/10 px-2.5 py-1 text-[10px] font-medium text-rose-400 hover:bg-rose-500/20 disabled:opacity-50 transition cursor-pointer"
                          >
                            {clearingOutlines ? <Loader2 className="w-3 h-3 animate-spin" /> : <Trash2 className="w-3 h-3" />}
                            批量清除本阶段
                          </button>
                        </div>
                      )}
                    </div>
                  )}
                  {(project.chapters || []).length > 0 && (
                    <details className="rounded-lg border border-slate-800 bg-slate-900 text-[11px]">
                      <summary className="cursor-pointer select-none px-2.5 py-1.5 text-slate-300 hover:text-slate-100 flex items-center justify-between"><span>批量与维护</span><span className="text-[10px] text-slate-500">{selectedChapterIds.length > 0 ? `已选 ${selectedChapterIds.length} 章` : "展开"}</span></summary>
                      <div className="flex items-center justify-between gap-2 border-t border-slate-800 px-2.5 py-1.5">
                      <div className="flex items-center gap-2 min-w-0">
                        <button
                          type="button"
                          onClick={() => {
                            const allIds = (project.chapters || []).map((c) => c.id);
                            if (selectedChapterIds.length === allIds.length) {
                              setSelectedChapterIds([]);
                            } else {
                              setSelectedChapterIds(allIds);
                            }
                          }}
                          className="text-slate-200 hover:text-slate-100 font-medium cursor-pointer shrink-0"
                        >
                          {selectedChapterIds.length === (project.chapters || []).length ? '取消全选' : '全选'}
                        </button>
                        {selectedChapterIds.length > 0 && (
                          <span className="rounded border border-slate-700 bg-slate-950 px-1.5 py-0.5 text-[10px] text-slate-300 shrink-0">
                            已选 {selectedChapterIds.length} 章
                          </span>
                        )}
                      </div>
                      <button
                        type="button"
                        disabled={batchGenerating || generating || clearingOutlines}
                        onClick={() => openBatchClearModal()}
                        className="inline-flex items-center gap-1 rounded-md border border-slate-700 bg-slate-950 px-2 py-0.5 text-[11px] font-medium text-rose-400 hover:border-rose-500/50 disabled:opacity-50 transition cursor-pointer shrink-0"
                      >
                        {clearingOutlines ? <Loader2 className="w-3 h-3 animate-spin" /> : <Trash2 className="w-3 h-3" />}
                        批量清除
                      </button>
                      </div>
                    </details>
                  )}
                  <div className="space-y-1.5">
                    {(() => {
                      const allChs = project.chapters || [];
                      const diagCount = allChs.filter((c) => c.chapter_num === 999).length;
                      const visibleChs = showDiagChapters ? allChs : allChs.filter((c) => c.chapter_num !== 999);
                      return (
                        <>
                          {diagCount > 0 && (
                            <button
                              type="button"
                              onClick={() => setShowDiagChapters((v) => !v)}
                              className="w-full rounded-lg border border-slate-800 bg-slate-900/60 px-2.5 py-1.5 text-left text-[11px] text-slate-300 hover:bg-slate-900 hover:border-slate-700 transition cursor-pointer"
                            >
                              {showDiagChapters ? `收起诊断记录 (${diagCount})` : `展开诊断记录 (${diagCount})`}
                            </button>
                          )}
                          {visibleChs.map((ch) => {
                      const active = selectedChapter?.id === ch.id;
                      const checked = selectedChapterIds.includes(ch.id);
                      return (
                        <div
                          key={ch.id}
                          onClick={() => {
                            setSelectedChapter(ch);
                            ensureChapterDetailLoaded(ch, project?.id);
                          }}
                          className={`rounded-xl border p-3 cursor-pointer text-xs transition ${
                            active
                              ? 'border-slate-500 bg-slate-900 shadow-xs'
                              : 'border-slate-800/80 bg-slate-900/40 hover:bg-slate-900 hover:border-slate-700'
                          }`}
                        >
                          <div className="flex items-start gap-2">
                            <input
                              type="checkbox"
                              checked={checked}
                              aria-label={`选择第 ${ch.chapter_num} 章`}
                              onClick={(e) => e.stopPropagation()}
                              onChange={(e) => {
                                e.stopPropagation();
                                setSelectedChapterIds((prev) =>
                                  e.target.checked ? (prev.includes(ch.id) ? prev : [...prev, ch.id]) : prev.filter((id) => id !== ch.id)
                                );
                              }}
                              className="mt-0.5 accent-amber-500 cursor-pointer shrink-0"
                            />
                            <div className="min-w-0 flex-1">
                              <div className={active ? 'font-semibold text-slate-100' : 'font-medium text-slate-200'}>
                                第 {ch.chapter_num} 章 · {ch.title}
                              </div>
                              <div className="text-[11px] text-slate-400 mt-1 flex items-center justify-between">
                                <span>{ch.word_count} 字</span>
                                {ch.summary && (
                                  <span className="rounded bg-emerald-500/10 px-1.5 py-0.5 text-[10px] text-emerald-400">
                                    已存记忆
                                  </span>
                                )}
                              </div>
                            </div>
                          </div>
                        </div>
                      );
                    })}
                        </>
                      );
                    })()}
                  </div>
                </div>
                <div
                  onMouseDown={startDragChaptersWidth}
                  onDoubleClick={() => {
                    setChaptersListWidth(320);
                    try {
                      localStorage.setItem('moshu:chaptersListWidth', '320');
                    } catch {}
                  }}
                  data-tip={"左右拖拽调整章节列表宽度\n双击恢复默认宽度。"}
                  className="nf-resizer"
                />

                <div className="flex-1 min-w-0 p-5 flex flex-col gap-3.5 overflow-hidden bg-slate-950">
                  {selectedChapter ? (
                    <>
                      <div className="flex flex-wrap items-center justify-between gap-2 shrink-0">
                        <input
                          type="text"
                          value={selectedChapter.title}
                          onChange={(e) =>
                            setSelectedChapter({ ...selectedChapter, title: e.target.value })
                          }
                          className="min-w-44 flex-1 rounded-lg border border-slate-800 bg-slate-900 px-3 py-1.5 text-sm font-semibold text-slate-100"
                        />
                        <div className="flex flex-wrap items-center gap-1.5">
                          <button
                            type="button"
                            onClick={handleGenerateChapterOutline}
                            disabled={generating || Boolean(selectedChapter.outline_locked || selectedChapter.is_locked)}
                            title={selectedChapter.outline_locked || selectedChapter.is_locked ? '细纲已锁定，请先解锁后再 AI 重生成' : 'AI 生成本章细纲'}
                            className="inline-flex items-center gap-1.5 rounded-lg border border-slate-800 bg-slate-900 px-3 py-1.5 text-xs font-medium text-slate-200 hover:border-slate-700 disabled:opacity-50 transition cursor-pointer"
                          >
                            {generating ? (
                              <Loader2 className="w-3.5 h-3.5 animate-spin" />
                            ) : (
                              <Sparkles className="w-3.5 h-3.5" />
                            )}
                            AI 生成章纲
                          </button>
                          <button
                            type="button"
                            onClick={handleSummarizeChapter}
                            disabled={generating || !selectedChapter.content?.trim()}
                            className="inline-flex items-center gap-1.5 rounded-lg border border-slate-800 bg-slate-900 px-3 py-1.5 text-xs text-slate-300 hover:border-slate-700 disabled:opacity-40 transition cursor-pointer"
                          >
                            提取记忆摘要
                          </button>
                          {selectedChapter.dirty_flag ? (
                            <button
                              type="button"
                              onClick={() => void handleClearChapterDirty(selectedChapter.id)}
                              title={selectedChapter.dirty_reason || '上游已更新（未自动覆盖）'}
                              className="inline-flex items-center gap-1 rounded-lg border border-amber-500/40 bg-amber-500/15 px-2.5 py-1.5 text-xs text-amber-200 hover:bg-amber-500/25 transition cursor-pointer"
                            >
                              待同步 · 清除
                            </button>
                          ) : null}
                          <button
                            type="button"
                            onClick={() => void handleToggleChapterLock(selectedChapter, 'outline')}
                            title={selectedChapter.outline_locked || selectedChapter.is_locked ? '点击解锁本章细纲' : '点击锁定本章细纲（防误改/AI 覆盖）'}
                            className={`inline-flex items-center gap-1 rounded-lg border px-2.5 py-1.5 text-xs transition cursor-pointer ${
                              selectedChapter.outline_locked || selectedChapter.is_locked
                                ? 'border-amber-500/50 bg-amber-500/15 text-amber-300'
                                : 'border-slate-800 bg-slate-900 text-slate-300 hover:border-slate-700'
                            }`}
                          >
                            {selectedChapter.outline_locked || selectedChapter.is_locked ? <Lock className="w-3.5 h-3.5" /> : <Unlock className="w-3.5 h-3.5" />}
                            <span>{selectedChapter.outline_locked || selectedChapter.is_locked ? '已锁细纲' : '锁细纲'}</span>
                          </button>
                          <button
                            type="button"
                            onClick={() => void handleClearSingleChapterOutline()}
                            disabled={saving || generating || Boolean(selectedChapter.outline_locked || selectedChapter.is_locked) || !selectedChapter.outline?.trim()}
                            title={selectedChapter.outline_locked || selectedChapter.is_locked ? '细纲已锁定，请先解锁' : '保留章号与标题，仅清空细纲'}
                            className="inline-flex items-center gap-1 rounded-lg border border-slate-800 bg-slate-900 px-2.5 py-1.5 text-xs text-slate-300 hover:border-slate-700 disabled:opacity-40 transition cursor-pointer"
                          >
                            清空细纲
                          </button>
                          <button
                            type="button"
                            onClick={() => void handleDeleteSingleChapter()}
                            disabled={saving || generating || Boolean(selectedChapter.outline_locked || selectedChapter.is_locked)}
                            title={selectedChapter.outline_locked || selectedChapter.is_locked ? '章节已锁定，请先解锁' : '永久删除本章'}
                            className="inline-flex items-center gap-1 rounded-lg border border-rose-500/35 bg-rose-500/10 px-2.5 py-1.5 text-xs text-rose-400 hover:bg-rose-500/20 disabled:opacity-40 transition cursor-pointer"
                          >
                            <Trash2 className="w-3.5 h-3.5" />
                            删除章节
                          </button>
                          <button
                            type="button"
                            onClick={() => void handleSaveChapter()}
                            className="inline-flex items-center gap-1.5 rounded-lg border border-slate-800 bg-slate-900 px-3 py-1.5 text-xs text-slate-200 hover:border-slate-700 transition cursor-pointer"
                          >
                            <Save className="w-3.5 h-3.5" />
                            保存
                          </button>
                          <button
                            type="button"
                            onClick={() => onJumpToWriter(project.id, selectedChapter.id)}
                            className="inline-flex items-center gap-1.5 rounded-lg bg-slate-100 px-3 py-1.5 text-xs font-semibold text-slate-950 hover:opacity-90 transition cursor-pointer"
                          >
                            <PenTool className="w-3.5 h-3.5" />
                            去写正文
                          </button>
                        </div>
                      </div>
                      <textarea
                        value={selectedChapter.outline}
                        onChange={(e) =>
                          setSelectedChapter({ ...selectedChapter, outline: e.target.value })
                        }
                        placeholder="编写或 AI 生成本章 5~8 镜章纲（含信息差边界与下幕变现物品）..."
                        className="flex-1 w-full rounded-xl border border-slate-800 bg-slate-900 p-4 text-[13px] text-slate-200 font-mono leading-7 resize-none"
                      />
                      <div className="shrink-0">
                        <label className="block text-[11px] font-medium text-slate-500 mb-1.5">
                          本章节拍记忆摘要（写后续章节时自动注入上下文防失忆）
                        </label>
                        <textarea
                          rows={3}
                          value={selectedChapter.summary || ''}
                          onChange={(e) =>
                            setSelectedChapter({ ...selectedChapter, summary: e.target.value })
                          }
                          placeholder="正文写完后点击「提取记忆摘要」，或手动记录本章核心事件与遗留钩子..."
                          className="w-full rounded-xl border border-slate-800 bg-slate-900 p-3 text-xs text-slate-300 leading-relaxed resize-none"
                        />
                      </div>
                    </>
                  ) : (
                    <div className="flex-1 flex items-center justify-center text-xs text-slate-500">
                      请在左侧新增或选择一个章节
                    </div>
                  )}
                </div>
              </div>
            )}
          </>
        )}
      </div>
      }
    />

      {/* Interactive Character Relationship Network Graph Modal */}
      {showBatchClearModal && batchClearScope && (
        <ModalShell
          open={showBatchClearModal}
          onClose={() => { if (!clearingOutlines) setShowBatchClearModal(false); }}
          title="批量清除章节 / 细纲"
          subtitle={`作用范围：${batchClearScope.label}`}
          maxWidthClass="max-w-lg"
          footer={
            <div className="flex items-center justify-end gap-2">
              <button
                type="button"
                disabled={clearingOutlines}
                onClick={() => setShowBatchClearModal(false)}
                className="rounded-lg border border-slate-700 bg-slate-900 px-3 py-1.5 text-xs text-slate-200 hover:text-slate-100 cursor-pointer disabled:opacity-50"
              >
                取消
              </button>
              <button
                type="button"
                disabled={clearingOutlines}
                onClick={() => void handleConfirmBatchClear()}
                className="inline-flex items-center gap-1.5 rounded-lg bg-slate-100 px-4 py-1.5 text-xs font-semibold text-slate-950 hover:opacity-90 cursor-pointer disabled:opacity-50"
              >
                {clearingOutlines ? <Loader2 className="w-3.5 h-3.5 animate-spin" /> : <Trash2 className="w-3.5 h-3.5" />}
                {batchClearMode === 'delete_empty_chapters' ? '确认删除空章' : '确认清空细纲'}
              </button>
            </div>
          }
        >
          <div className="space-y-3 text-xs">
            <div className="rounded-lg border border-slate-800 bg-slate-950 px-3 py-2 text-[11px] leading-relaxed text-slate-300">
              保护规则：已锁定章节（含细纲锁/正文锁）与已有正文的章节始终跳过，执行前会自动创建双 BIOS 备份快照。
            </div>
            <label className={`flex items-start gap-2.5 rounded-xl border p-3 cursor-pointer transition ${batchClearMode === 'clear_outlines' ? 'border-slate-500 bg-slate-900' : 'border-slate-800 bg-slate-950 hover:border-slate-700'}`}>
              <input
                type="radio"
                name="batchClearMode"
                checked={batchClearMode === 'clear_outlines'}
                onChange={() => setBatchClearMode('clear_outlines')}
                className="mt-0.5 accent-amber-500 cursor-pointer"
              />
              <div className="space-y-0.5">
                <div className="font-semibold text-slate-100">仅清空细纲</div>
                <div className="text-[11px] text-slate-400">保留章号和标题，只置空细纲</div>
              </div>
            </label>
            <label className={`flex items-start gap-2.5 rounded-xl border p-3 cursor-pointer transition ${batchClearMode === 'delete_empty_chapters' ? 'border-slate-500 bg-slate-900' : 'border-slate-800 bg-slate-950 hover:border-slate-700'}`}>
              <input
                type="radio"
                name="batchClearMode"
                checked={batchClearMode === 'delete_empty_chapters'}
                onChange={() => setBatchClearMode('delete_empty_chapters')}
                className="mt-0.5 accent-amber-500 cursor-pointer"
              />
              <div className="space-y-0.5">
                <div className="font-semibold text-slate-100">连未锁定空章一起删除</div>
                <div className="text-[11px] text-slate-400">彻底移除无正文且未锁定的章节行</div>
              </div>
            </label>
          </div>
        </ModalShell>
      )}

      {showInstrModal && (
        <ModalShell
          open={showInstrModal}
          onClose={() => setShowInstrModal(false)}
          title="补充要求 / 定向微调指令"
          subtitle="用于「AI 模板生成」和「AI 按要求微调」，支持多行输入，Ctrl+Enter 确认保存。"
          maxWidthClass="max-w-2xl"
          footer={
            <div className="flex flex-wrap items-center justify-between gap-2">
              <div className="flex items-center gap-2">
                <button
                  type="button"
                  onClick={() => setInstrDraft('')}
                  className="rounded-lg border border-slate-700 bg-slate-900 px-3 py-1.5 text-xs text-slate-300 hover:text-rose-400 hover:border-rose-500/40 cursor-pointer"
                >
                  清空内容
                </button>
                <span className="text-[11px] text-slate-500">{instrDraft.length} 字</span>
              </div>
              <div className="flex items-center gap-2">
                <button
                  type="button"
                  onClick={() => setShowInstrModal(false)}
                  className="rounded-lg border border-slate-700 bg-slate-900 px-3 py-1.5 text-xs text-slate-300 hover:text-slate-100 cursor-pointer"
                >
                  取消
                </button>
                <button
                  type="button"
                  onClick={() => {
                    setExtraInstruction(instrDraft.trim());
                    setShowInstrModal(false);
                    showToast(instrDraft.trim() ? '已保存补充要求' : '已清空补充要求');
                  }}
                  className="rounded-lg bg-slate-100 px-4 py-1.5 text-xs font-semibold text-slate-950 hover:opacity-90 cursor-pointer"
                >
                  保存要求
                </button>
              </div>
            </div>
          }
        >
          <div className="space-y-3">
            <div className="flex flex-wrap gap-1.5">
              {[
                '主角金手指是熟练度面板，强调“有效重复”与样本缺口',
                '强化前3章冲突与章末钩子，减少旁白解说',
                '补全跨阶战力红线、资源代价与配角利益算式',
                '精简冗余修饰，突出动作推进与爽点兑现节奏',
              ].map((hint) => (
                <button
                  key={hint}
                  type="button"
                  onClick={() =>
                    setInstrDraft((prev) => (prev.trim() ? `${prev.trim()}\n${hint}` : hint))
                  }
                  className="rounded-full border border-slate-700 bg-slate-950 px-2.5 py-1 text-[11px] text-slate-300 hover:border-amber-500/50 hover:text-amber-300 transition cursor-pointer"
                >
                  + {hint}
                </button>
              ))}
            </div>
            <textarea
              value={instrDraft}
              onChange={(e) => setInstrDraft(e.target.value)}
              onKeyDown={(e) => {
                if ((e.ctrlKey || e.metaKey) && e.key === 'Enter') {
                  e.preventDefault();
                  setExtraInstruction(instrDraft.trim());
                  setShowInstrModal(false);
                  showToast(instrDraft.trim() ? '已保存补充要求' : '已清空补充要求');
                }
              }}
              rows={8}
              autoFocus
              placeholder="在此详细填写你的补充要求或二次微调指令，例如：&#10;1. 主角金手指规则与升级限制&#10;2. 希望重点调整的卷/章节/角色&#10;3. 禁止出现的老套桥段或文风要求"
              className="w-full min-h-[200px] rounded-xl border border-slate-700 bg-slate-950 p-3.5 text-[13px] leading-6 text-slate-100 placeholder:text-slate-500 focus:outline-none focus:border-amber-500/60 resize-y"
            />
          </div>
        </ModalShell>
      )}
      {showCharModeModal && (
        <ModalShell
          open={showCharModeModal}
          onClose={() => setShowCharModeModal(false)}
          title="人物卡生成方式"
          subtitle="检测到当前项目已有大纲或章节进度，请选择不会破坏剧情一致性的生成方式。"
          maxWidthClass="max-w-lg"
          footer={
            <div className="flex justify-end">
              <button
                type="button"
                onClick={() => setShowCharModeModal(false)}
                className="rounded-lg border border-slate-700 bg-slate-900 px-3 py-1.5 text-xs text-slate-300 hover:text-slate-100 cursor-pointer"
              >
                取消
              </button>
            </div>
          }
        >
          <div className="space-y-2.5">
            <button
              type="button"
              onClick={() => {
                setShowCharModeModal(false);
                void handleGenerateAsset('lock_existing');
              }}
              className="w-full text-left rounded-xl border border-amber-500/50 bg-amber-500/10 p-3.5 hover:bg-amber-500/15 transition cursor-pointer"
            >
              <div className="text-sm font-semibold text-amber-300">锁定已有角色，补全/重排关系（推荐）</div>
              <div className="mt-1 text-xs text-slate-300">保留全部核心角色姓名不变，只补全缺失设定与网状关系。</div>
            </button>
            <button
              type="button"
              onClick={() => {
                setShowCharModeModal(false);
                void handleGenerateAsset('expand_new');
              }}
              className="w-full text-left rounded-xl border border-slate-700 bg-slate-900 p-3.5 hover:border-amber-500/40 transition cursor-pointer"
            >
              <div className="text-sm font-semibold text-slate-100">增量扩展一批新人物（结合已有章节与设定）</div>
              <div className="mt-1 text-xs text-slate-400">自动备份快照，结合大纲与章节进度新增 3~6 位新角色并追加到末尾。</div>
            </button>
            <button
              type="button"
              onClick={() => {
                setShowCharModeModal(false);
                void handleGenerateAsset('full_replace');
              }}
              className="w-full text-left rounded-xl border border-rose-500/35 bg-rose-500/10 p-3.5 hover:bg-rose-500/15 transition cursor-pointer"
            >
              <div className="text-sm font-semibold text-rose-300">彻底换一批新人</div>
              <div className="mt-1 text-xs text-rose-200/80">覆盖前会自动备份快照，但 02 大纲与已有章节中的人物可能出现不同步。</div>
            </button>
          </div>
        </ModalShell>
      )}
      {showGraphModal && project?.id && (
        <CharacterNetworkGraphModal
          projectId={project.id}
          projectTitle={project.title}
          maxChapterNum={maxChapterNum}
          onClose={() => setShowGraphModal(false)}
          onRelationsChanged={() => {
            void loadProjectDetail(project.id);
          }}
          onToast={showToast}
        />
      )}

      {/* Packaging Generator Modal */}
      {packagingResult && (
        <ModalShell
          onClose={() => setPackagingResult(null)}
          maxWidthClass="max-w-3xl"
          heightClass="max-h-[85vh]"
          title="2026 商业包装三件套（书名 / 简介 / S级关系校验）"
          bodyClassName="flex-1 overflow-y-auto p-5 space-y-3"
        >
          {packagingHistory.length > 0 && (
            <div className="rounded-lg border border-slate-800 bg-slate-950/70 px-3 py-2">
              <AiHistoryBar
                label="包装历史"
                items={packagingHistory}
                activeId={activePackagingHistId}
                onSelect={(item) => {
                  setActivePackagingHistId(item.id);
                  setPackagingResult(item.content);
                }}
                onDelete={async (item) => {
                  try {
                    await aiHistoryApi.remove(item.id);
                    const next = packagingHistory.filter((x) => x.id !== item.id);
                    setPackagingHistory(next);
                    if (activePackagingHistId === item.id) {
                      if (next.length > 0) {
                        setActivePackagingHistId(next[0].id);
                        setPackagingResult(next[0].content);
                      } else {
                        setActivePackagingHistId(null);
                        setPackagingResult(null);
                      }
                    }
                  } catch {}
                }}
              />
            </div>
          )}
          <div className="rounded-xl border border-slate-800 bg-slate-950/70 p-4">
            <MarkdownViewer content={packagingResult} />
          </div>
        </ModalShell>
      )}

      {/* Golden 3 Chapters Diagnostic Modal */}
      {golden3 && (
        <ModalShell
          onClose={() => setGolden3(null)}
          maxWidthClass="max-w-3xl"
          heightClass="max-h-[85vh]"
          title="黄金三章商业对标诊断报告"
          bodyClassName="flex-1 overflow-y-auto p-5 space-y-4"
        >
          {golden3History.length > 0 && (
            <div className="rounded-lg border border-slate-800 bg-slate-950/70 px-3 py-2">
              <AiHistoryBar
                label="诊断历史"
                items={golden3History}
                activeId={activeGolden3HistId}
                onSelect={(item) => {
                  try {
                    setActiveGolden3HistId(item.id);
                    setGolden3(JSON.parse(item.content) as Golden3Report);
                  } catch {}
                }}
                onDelete={async (item) => {
                  try {
                    await aiHistoryApi.remove(item.id);
                    const next = golden3History.filter((x) => x.id !== item.id);
                    setGolden3History(next);
                    if (activeGolden3HistId === item.id) {
                      if (next.length > 0) {
                        setActiveGolden3HistId(next[0].id);
                        setGolden3(JSON.parse(next[0].content) as Golden3Report);
                      } else {
                        setActiveGolden3HistId(null);
                        setGolden3(null);
                      }
                    }
                  } catch {}
                }}
              />
            </div>
          )}
          <div className="grid grid-cols-3 gap-3 text-center">
            <div className="rounded-xl bg-slate-950 border border-slate-800 p-3">
              <div className="text-[11px] text-slate-400">前3章总字数</div>
              <div className="text-lg font-bold text-slate-100">{golden3.metrics.total_chars} 字</div>
            </div>
            <div className="rounded-xl bg-slate-950 border border-slate-800 p-3">
              <div className="text-[11px] text-slate-400">对话占比 vs RAG标杆</div>
              <div className="text-lg font-bold text-sky-400">
                {Math.round(golden3.metrics.dialogue_ratio * 100)}% / {Math.round(golden3.metrics.rag_benchmark_dialogue * 100)}%
              </div>
            </div>
            <div className="rounded-xl bg-slate-950 border border-slate-800 p-3">
              <div className="text-[11px] text-slate-400">平均句长 vs RAG标杆</div>
              <div className="text-lg font-bold text-amber-400">
                {golden3.metrics.avg_sentence_len}字 / {golden3.metrics.rag_benchmark_sentence_len}字
              </div>
            </div>
          </div>
          <div className="rounded-xl border border-slate-800 bg-slate-950/70 p-4">
            <MarkdownViewer content={golden3.report} />
          </div>
        </ModalShell>
      )}

      <GuidedCreationWizard
        open={showGuidedWizard}
        onClose={(draftProjectId) => {
          setShowGuidedWizard(false);
          if (draftProjectId) {
            onSelectProject(draftProjectId);
            void loadProjects();
          }
        }}
        onCreated={(created, openChapterOne) => {
          setShowGuidedWizard(false);
          onSelectProject(created.id);
          void loadProjects();
          if (openChapterOne && onJumpToWriter) {
            const ch1 = (created.chapters || []).find((c: { id: number; chapter_num: number }) => c.chapter_num === 1) || (created.chapters || [])[0];
            if (ch1) {
              onJumpToWriter(created.id, ch1.id);
            }
          }
        }}
        showToast={showToast}
      />

      {/* 5-Step Onboarding Wizard Modal */}
      {showWizard && (
        <ModalShell
          onClose={async () => {
            setShowWizard(false);
            if (wizProjId) {
              onSelectProject(wizProjId);
              if (wizGeneratingField) {
                setTab(wizGeneratingField);
              } else if (!generating) {
                await loadProjectDetail(wizProjId);
              }
            }
          }}
          maxWidthClass="max-w-3xl"
          heightClass="max-h-[88vh]"
          title={`新书 5 步工业化立项向导（第 ${wizStep} / 5 步）`}
          subtitle={generating ? '关闭后将继续保留进度并在后台流式生成' : '每步均支持手改或对话微调，关闭保留进度'}
          headerActions={
            !generating && (wizStep > 1 || wizProjId) ? (
              <button
                type="button"
                onClick={resetWizard}
                className="inline-flex items-center gap-1 rounded-lg border border-slate-800 bg-slate-950 px-2.5 py-1 text-xs text-slate-300 hover:text-slate-100 hover:border-slate-700 transition cursor-pointer"
                title="清空向导状态，重新开始第 1 步开新书"
              >
                <RotateCcw className="w-3.5 h-3.5" />
                重开新书
              </button>
            ) : undefined
          }
          bodyClassName="flex-1 flex flex-col gap-4 overflow-hidden p-5"
        >

            <div className="grid grid-cols-5 gap-1.5 shrink-0">
              {[
                { step: 1, label: '1. 卖点立项' },
                { step: 2, label: '2. 世界观' },
                { step: 3, label: '3. 人物卡' },
                { step: 4, label: '4. 天地总纲' },
                { step: 5, label: '5. 完成建库' },
              ].map((item) => {
                const active = wizStep === item.step;
                const disabled = generating || (item.step >= 2 && !wizProjId);
                return (
                  <button
                    key={item.step}
                    type="button"
                    disabled={disabled}
                    onClick={() => goToWizStep(item.step)}
                    className={`rounded-lg px-2 py-1.5 text-[11px] font-medium transition truncate ${
                      active
                        ? 'bg-slate-100 text-slate-950 font-semibold'
                        : disabled
                          ? 'bg-slate-950/60 text-slate-600 cursor-not-allowed'
                          : 'bg-slate-950 border border-slate-800 text-slate-300 hover:border-slate-700 hover:text-slate-100 cursor-pointer'
                    }`}
                  >
                    {item.label}
                  </button>
                );
              })}
            </div>

            {wizStep === 1 && (
              <div className="space-y-3">
                <input
                  type="text"
                  value={wizTitle}
                  onChange={(e) => setWizTitle(e.target.value)}
                  placeholder="书名（如：我的熟练度没有上限）"
                  className="w-full rounded-lg border border-slate-700 bg-slate-950 px-3 py-2 text-sm text-slate-100"
                />
                <select
                  value={wizGenre}
                  onChange={(e) => setWizGenre(e.target.value)}
                  className="w-full rounded-lg border border-slate-700 bg-slate-950 px-3 py-2 text-sm text-slate-100"
                >
                  {!['都市脑洞', '泛同人', '历史小众切口', '仙侠', '玄幻'].includes(wizGenre) && wizGenre && (
                    <option value={wizGenre}>{wizGenre}</option>
                  )}
                  <option value="都市脑洞">都市脑洞（2026万订率最高）</option>
                  <option value="泛同人">泛同人 / 公共版权二创（西游/红楼/民俗）</option>
                  <option value="历史小众切口">历史小众切口（2026崛起赛道）</option>
                  <option value="仙侠">仙侠 / 苟道</option>
                  <option value="玄幻">玄幻</option>
                </select>
                <textarea
                  rows={3}
                  value={wizLogline}
                  onChange={(e) => setWizLogline(e.target.value)}
                  placeholder="一句话核心梗与金手指..."
                  className="w-full rounded-lg border border-slate-700 bg-slate-950 p-3 text-sm text-slate-100"
                />
                <div className="flex flex-wrap gap-2">
                  <button
                    type="button"
                    onClick={async () => {
                      if (!wizTitle.trim()) return;
                      const created = await api.createProject({
                        title: wizTitle.trim(),
                        genre: wizGenre,
                        logline: wizLogline.trim(),
                        outline_style: '极简升级型',
                      });
                      setWizProjId(created.id);
                      await loadProjects();
                      onSelectProject(created.id);
                      setWizContent('');
                      setWizStep(2);
                      setWizLog(`已创建项目《${created.title}》，请点击下方生成世界观`);
                    }}
                    className="flex-1 rounded-lg bg-slate-100 hover:opacity-90 py-2 px-3 text-xs font-semibold text-slate-950 transition cursor-pointer"
                  >
                    创建项目并进入第 2 步：世界观设定集
                  </button>
                  {wizProjId && (
                    <button
                      type="button"
                      onClick={async () => {
                        if (wizTitle.trim()) {
                          await api.updateProject(wizProjId, {
                            title: wizTitle.trim(),
                            genre: wizGenre,
                            logline: wizLogline.trim(),
                          });
                          await loadProjects();
                          await loadProjectDetail(wizProjId);
                        }
                        await goToWizStep(2, false);
                      }}
                      className="inline-flex items-center gap-1 rounded-lg border border-slate-800 bg-slate-950 px-3 py-2 text-xs font-medium text-slate-200 hover:border-slate-700 hover:text-slate-100 transition cursor-pointer"
                    >
                      保存当前项目信息并进入第 2 步
                      <ChevronRight className="w-3.5 h-3.5" />
                    </button>
                  )}
                </div>
              </div>
            )}
            {wizStep >= 2 && wizStep <= 4 && wizProjId && (
              <div className="flex-1 flex flex-col gap-3 overflow-hidden">
                <div className="flex flex-wrap items-center justify-between gap-2 shrink-0">
                  <div className="text-xs font-semibold text-sky-300">
                    {wizStep === 2 && '第 2 步：世界观与四根柱子（可先生成，再手动修改或让 AI 修改）'}
                    {wizStep === 3 && '第 3 步：九项人物卡（将基于你修改后的第 2 步世界观生成）'}
                    {wizStep === 4 && '第 4 步：天地双线总纲（将基于你修改后的世界观+人物卡生成）'}
                  </div>
                  <button
                    onClick={async () => {
                      const assetMap = { 2: 'world_bible', 3: 'character_matrix', 4: 'total_outline' } as const;
                      const field = assetMap[wizStep as 2 | 3 | 4];
                      const targetProjId = wizProjId;
                      setGenerating(true);
                      setWizGeneratingField(field);
                      setWizContent('');
                      setWizLog('正在异步流式生成（关闭向导后仍会在页面实时流式显示）...');
                      onSelectProject(targetProjId);
                      setTab(field);
                      setProject((prev) => (prev && prev.id === targetProjId ? { ...prev, [field]: '' } : prev));
                      try {
                        let acc = '';
                        setLiveAssetSpeed(null);
                        await streamSSE(
                          `/api/projects/${targetProjId}/generate-asset`,
                          wizWebSearch ? { asset_type: field, extra_instruction: '', enable_web_search: true } : { asset_type: field, extra_instruction: '' },
                          (tok) => {
                            acc += tok;
                            setWizContent(acc);
                            setProject((prev) => (prev && prev.id === targetProjId ? { ...prev, [field]: acc } : prev));
                          },
                          async (full) => {
                            setWizContent(full);
                            setProject((prev) => (prev && prev.id === targetProjId ? { ...prev, [field]: full } : prev));
                            invalidateProjectCache(targetProjId);
                            await loadProjectDetail(targetProjId);
                          },
                          undefined,
                          (snap) => {
                            if (mountedRef.current) setLiveAssetSpeed(snap);
                          }
                        );
                        setWizLog('生成完成！你可以直接在下方修改，或用底部 AI 对话框定向调整，满意后再点「保存并进入下一步」。');
                      } catch (err) {
                        setWizLog(`失败：${(err as Error).message}`);
                      } finally {
                        setGenerating(false);
                        setWizGeneratingField(null);
                        setLiveAssetSpeed(null);
                      }
                    }}
                    disabled={generating}
                    className="inline-flex items-center gap-1.5 rounded-lg bg-slate-100 hover:opacity-90 px-3 py-1.5 text-xs font-semibold text-slate-950 disabled:opacity-50 transition cursor-pointer"
                  >
                    {generating ? <Loader2 className="w-3.5 h-3.5 animate-spin" /> : <Sparkles className="w-3.5 h-3.5" />}
                    {wizContent ? '重新生成本步' : '开始生成本步'}
                  </button>
                </div>
                <div className="flex items-center justify-end gap-2 shrink-0">
                  <label
                    title="手动勾选：默认关闭，勾选后持续保持开启，直到你手动取消"
                    className={`inline-flex items-center gap-1.5 rounded-lg border px-2.5 py-1 text-[11px] cursor-pointer select-none transition ${
                      wizWebSearch
                        ? 'border-amber-500/50 bg-amber-500/15 text-amber-300'
                        : 'border-slate-800 bg-slate-950 text-slate-400 hover:text-slate-200'
                    }`}
                  >
                    <input
                      type="checkbox"
                      checked={wizWebSearch}
                      onChange={(e) => setWizWebSearch(e.target.checked)}
                      className="accent-amber-400 w-3 h-3"
                    />
                    <Globe2 className="w-3 h-3 shrink-0" />
                    <span>联网检索{wizWebSearch ? '（已启用）' : ''}</span>
                  </label>
                </div>

                {(wizLog || (generating && liveAssetSpeed)) && (
                  <div className="flex flex-wrap items-center justify-between gap-2 rounded bg-slate-950 px-3 py-1.5 text-xs text-emerald-400 shrink-0">
                    <span>{wizLog}</span>
                    {generating && liveAssetSpeed && (
                      <span className="inline-flex items-center gap-1 font-mono text-[11px] text-emerald-300">
                        <Zap className="w-3 h-3 shrink-0" />
                        {formatLiveSpeedBadge(liveAssetSpeed)}
                      </span>
                    )}
                  </div>
                )}

                <textarea
                  value={wizContent}
                  onChange={(e) => setWizContent(e.target.value)}
                  placeholder="生成的内容将实时显示在这里，支持直接手动修改..."
                  className="flex-1 w-full rounded-xl border border-slate-800 bg-slate-950 p-3 text-xs text-slate-200 font-mono leading-relaxed focus:outline-none resize-none"
                />

                <div className="flex gap-2 shrink-0">
                  <input
                    type="text"
                    value={wizChatInput}
                    onChange={(e) => setWizChatInput(e.target.value)}
                    placeholder="和 AI 对话修改本步（例如：把反派改成主角师兄，金手指改成每日签到）..."
                    className="flex-1 rounded-lg border border-slate-700 bg-slate-950 px-3 py-1.5 text-xs text-slate-100"
                  />
                  <button
                    disabled={generating || !wizContent.trim() || !wizChatInput.trim()}
                    onClick={async () => {
                      const assetMap = { 2: 'world_bible', 3: 'character_matrix', 4: 'total_outline' } as const;
                      const field = assetMap[wizStep as 2 | 3 | 4];
                      const targetProjId = wizProjId;
                      setGenerating(true);
                      setWizGeneratingField(field);
                      setWizLog('AI 正在按你的对话意见修改本步（关闭向导后仍会在页面实时流式显示）...');
                      onSelectProject(targetProjId);
                      setTab(field);
                      try {
                        let acc = '';
                        setLiveAssetSpeed(null);
                        await streamSSE(
                          `/api/projects/${targetProjId}/revise-asset`,
                          wizWebSearch
                            ? { asset_type: field, current_content: wizContent, instruction: wizChatInput, enable_web_search: true }
                            : { asset_type: field, current_content: wizContent, instruction: wizChatInput },
                          (tok) => {
                            acc += tok;
                            setWizContent(acc);
                            setProject((prev) => (prev && prev.id === targetProjId ? { ...prev, [field]: acc } : prev));
                          },
                          async (full) => {
                            setWizContent(full);
                            setProject((prev) => (prev && prev.id === targetProjId ? { ...prev, [field]: full } : prev));
                            invalidateProjectCache(targetProjId);
                            await loadProjectDetail(targetProjId);
                          },
                          undefined,
                          (snap) => {
                            if (mountedRef.current) setLiveAssetSpeed(snap);
                          }
                        );
                        setWizChatInput('');
                        setWizLog('AI 修改完成并已自动保存！');
                      } catch (err) {
                        setWizLog(`修改失败：${(err as Error).message}`);
                      } finally {
                        setGenerating(false);
                        setWizGeneratingField(null);
                        setLiveAssetSpeed(null);
                      }
                    }}
                    className="rounded-lg border border-slate-800 bg-slate-950 px-3 py-1.5 text-xs font-medium text-slate-200 hover:border-slate-700 hover:text-slate-100 disabled:opacity-40 transition cursor-pointer"
                  >
                    AI 对话修改
                  </button>
                </div>

                <div className="flex items-center justify-between gap-2 shrink-0 pt-1">
                  <button
                    type="button"
                    onClick={() => goToWizStep(wizStep - 1)}
                    disabled={generating}
                    className="inline-flex items-center gap-1 rounded-lg border border-slate-800 bg-slate-950 px-3.5 py-2 text-xs font-medium text-slate-200 hover:border-slate-700 hover:text-slate-100 disabled:opacity-50 transition cursor-pointer"
                  >
                    <ChevronLeft className="w-3.5 h-3.5" />
                    上一步
                  </button>
                  <button
                    type="button"
                    onClick={() => goToWizStep(wizStep + 1)}
                    disabled={generating}
                    className="inline-flex items-center gap-1 rounded-lg bg-slate-100 px-4 py-2 text-xs font-semibold text-slate-950 hover:opacity-90 disabled:opacity-50 transition cursor-pointer"
                  >
                    保存当前修改并进入下一步
                    <ChevronRight className="w-3.5 h-3.5" />
                  </button>
                </div>
              </div>
            )}
            {wizStep === 5 && wizProjId && (
              <div className="space-y-4 text-center py-6">
                <div className="text-sm font-semibold text-emerald-400">立项与建库全部完成！</div>
                <div className="flex items-center justify-center gap-3">
                  <button
                    type="button"
                    onClick={() => goToWizStep(4, false)}
                    className="inline-flex items-center gap-1 rounded-lg border border-slate-800 bg-slate-950 px-4 py-2.5 text-xs font-medium text-slate-200 hover:border-slate-700 hover:text-slate-100 transition cursor-pointer"
                  >
                    <ChevronLeft className="w-3.5 h-3.5" />
                    上一步（返回第 4 步）
                  </button>
                  <button
                    type="button"
                    onClick={() => {
                      setShowWizard(false);
                      onJumpToWriter(wizProjId);
                    }}
                    className="rounded-lg bg-slate-100 hover:opacity-90 px-5 py-2.5 text-xs font-semibold text-slate-950 transition cursor-pointer"
                  >
                    直接进入写作台开始黄金三章
                  </button>
                </div>
              </div>
            )}
        </ModalShell>
      )}

      {/* Create Modal */}
      {showCreate && (
        <ModalShell
          onClose={() => setShowCreate(false)}
          maxWidthClass="max-w-lg"
          title="新建小说立项"
          bodyClassName="p-5"
        >
          <form onSubmit={handleCreateProject} className="space-y-4">
            <div>
              <label className="block text-xs text-slate-400 mb-1">书名</label>
              <input
                type="text"
                required
                value={newTitle}
                onChange={(e) => setNewTitle(e.target.value)}
                placeholder="例如：玄天熟练度"
                className="w-full rounded-lg border border-slate-700 bg-slate-950 px-3 py-2 text-sm text-slate-100"
              />
            </div>
            <div className="grid grid-cols-2 gap-3">
              <div>
                <label className="block text-xs text-slate-400 mb-1">题材</label>
                <select
                  value={newGenre}
                  onChange={(e) => setNewGenre(e.target.value)}
                  className="w-full rounded-lg border border-slate-700 bg-slate-950 px-3 py-2 text-sm text-slate-100"
                >
                  <option value="都市脑洞">都市脑洞（2026万订率最高）</option>
                  <option value="泛同人">泛同人 / 公共版权二创（西游/红楼/民俗）</option>
                  <option value="历史小众切口">历史小众切口（2026崛起赛道）</option>
                  <option value="仙侠">仙侠 / 苟道</option>
                  <option value="玄幻">玄幻（传统劝退，建议加脑洞切口）</option>
                  <option value="高武">高武（传统劝退，建议加脑洞切口）</option>
                </select>
              </div>
              <div>
                <label className="block text-xs text-slate-400 mb-1">龙空大纲流派</label>
                <select
                  value={newStyle}
                  onChange={(e) => setNewStyle(e.target.value)}
                  className="w-full rounded-lg border border-slate-700 bg-slate-950 px-3 py-2 text-sm text-slate-100"
                >
                  <option value="极简升级型">极简升级型（六栏表防卡文）</option>
                  <option value="高潮反推型">高潮反推型（强情绪爽文）</option>
                  <option value="同人四步法">同人四步法（截胡+蝴蝶效应）</option>
                  <option value="市场定位型">市场定位型（稳健滚雪球）</option>
                </select>
              </div>
              {(newGenre === '玄幻' || newGenre === '高武') && (
                <div className="col-span-2 rounded-lg border border-amber-500/40 bg-amber-500/10 p-2.5 text-[11px] text-amber-400">
                  2026 星河题材红绿灯提示：纯传统玄幻/高武当前正在劝退，建议融合「都市脑洞 / 民俗 / 独特小切口」，并确保金手指改变人与人之间的关系！
                </div>
              )}
            </div>
            <div>
              <label className="block text-xs text-slate-400 mb-1">核心梗 / 金手指 / 一句话立项简介</label>
              <textarea
                rows={3}
                value={newLogline}
                onChange={(e) => setNewLogline(e.target.value)}
                placeholder="例如：主角穿越成边陲武馆杂役，觉醒熟练度面板，凡是练到圆满的武学都能反哺肉身打破寿元上限..."
                className="w-full rounded-lg border border-slate-700 bg-slate-950 px-3 py-2 text-sm text-slate-100"
              />
            </div>
            <div className="flex justify-end gap-2 pt-2">
              <button
                type="button"
                onClick={() => setShowCreate(false)}
                className="rounded-lg border border-slate-800 bg-slate-950 px-4 py-2 text-xs text-slate-300 hover:border-slate-700 hover:text-slate-100 transition cursor-pointer"
              >
                取消
              </button>
              <button
                type="submit"
                className="rounded-lg bg-slate-100 px-4 py-2 text-xs font-semibold text-slate-950 hover:opacity-90 transition cursor-pointer"
              >
                确认立项
              </button>
            </div>
          </form>
        </ModalShell>
      )}

      {showImport && (
        <ModalShell
          onClose={() => !importing && setShowImport(false)}
          closeOnBackdrop={!importing}
          closeOnEsc={!importing}
          maxWidthClass="max-w-md"
          title={
            <>
              <Upload className="w-4 h-4 text-slate-300" />
              <span>导入半成品小说续写</span>
            </>
          }
          subtitle="自动识别章节切分入库，并可调用 T3 极速模型反推一句话核心梗、世界观、人物卡及近 3 章摘要。"
          bodyClassName="p-5"
        >
          <form
            onSubmit={async (e) => {
              e.preventDefault();
              if (!importFile) {
                setImportError('请先选择 .txt 或 .md 小说草稿文件');
                return;
              }
              setImporting(true);
              setImportError('');
              try {
                const fd = new FormData();
                fd.append('file', importFile);
                fd.append('title', importTitle);
                fd.append('genre', importGenre);
                fd.append('auto_reverse', String(importAutoReverse));
                const res = await trendsApi.smartImportProject(fd);
                await loadProjects();
                onSelectProject(res.project.id);
                setShowImport(false);
                setImportFile(null);
                setImportTitle('');
                setImportGenre('');
                showToast(
                  `已导入 ${res.chapters_imported} 章${res.ai_reverse_ok ? '，并反推世界观/人物卡/摘要' : ''}`
                );
              } catch (err) {
                setImportError(err instanceof Error ? err.message : '导入失败');
              } finally {
                setImporting(false);
              }
            }}
            className="space-y-4"
          >
            <div>
              <label className="block text-xs text-slate-400 mb-1">选择草稿文件 (.txt / .md)</label>
              <input
                type="file"
                accept=".txt,.md"
                onChange={(e) => setImportFile(e.target.files?.[0] || null)}
                className="w-full text-xs text-slate-300 file:mr-3 file:rounded-lg file:border file:border-slate-800 file:bg-slate-950 file:px-3 file:py-1.5 file:text-xs file:font-medium file:text-slate-100 hover:file:border-slate-700 cursor-pointer"
              />
            </div>
            <div className="grid grid-cols-2 gap-3">
              <div>
                <label className="block text-xs text-slate-400 mb-1">书名（留空取文件名）</label>
                <input
                  type="text"
                  value={importTitle}
                  onChange={(e) => setImportTitle(e.target.value)}
                  placeholder="可选"
                  className="w-full rounded-lg border border-slate-700 bg-slate-950 px-3 py-2 text-xs text-slate-100"
                />
              </div>
              <div>
                <label className="block text-xs text-slate-400 mb-1">题材流派</label>
                <input
                  type="text"
                  value={importGenre}
                  onChange={(e) => setImportGenre(e.target.value)}
                  placeholder="如：玄幻 / 都市脑洞"
                  className="w-full rounded-lg border border-slate-700 bg-slate-950 px-3 py-2 text-xs text-slate-100"
                />
              </div>
            </div>
            <label className="flex items-center gap-2 text-xs text-slate-300 cursor-pointer">
              <input
                type="checkbox"
                checked={importAutoReverse}
                onChange={(e) => setImportAutoReverse(e.target.checked)}
                className="accent-slate-100"
              />
              使用 T3 极速模型自动反推世界观、人物卡与近三章摘要
            </label>
            {importError && (
              <div className="rounded-lg border border-rose-500/40 bg-rose-500/10 px-3 py-2 text-xs text-rose-400">
                {importError}
              </div>
            )}
            <div className="flex justify-end gap-2 pt-2">
              <button
                type="button"
                disabled={importing}
                onClick={() => setShowImport(false)}
                className="rounded-lg border border-slate-800 bg-slate-950 px-4 py-2 text-xs text-slate-300 hover:border-slate-700 hover:text-slate-100 disabled:opacity-50 transition cursor-pointer"
              >
                取消
              </button>
              <button
                type="submit"
                disabled={importing}
                className="inline-flex items-center gap-1.5 rounded-lg bg-slate-100 px-4 py-2 text-xs font-semibold text-slate-950 hover:opacity-90 disabled:opacity-50 transition cursor-pointer"
              >
                {importing && <Loader2 className="w-3.5 h-3.5 animate-spin" />}
                {importing ? '导入与反推中...' : '开始导入'}
              </button>
            </div>
          </form>
        </ModalShell>
      )}

      {showGacha && (
        <GachaWorkshopModal
          onClose={() => setShowGacha(false)}
          onCreatedProject={async (projectId, title) => {
            await loadProjects();
            onSelectProject(projectId);
            setShowGacha(false);
            showToast(`已立项《${title}》`);
          }}
          onOpenWizard={(title, genre, combinedLogline) => {
            setWizTitle(title);
            setWizGenre(genre);
            setWizLogline(combinedLogline);
            setWizStep(1);
            setWizLog('');
            setShowGacha(false);
            setShowWizard(true);
          }}
        />
      )}

      {showArchChat && (
        <ModalShell
          onClose={() => {
            setShowArchChat(false);
            setArchConfirmOpen(false);
          }}
          closeOnBackdrop={true}
          closeOnEsc={true}
          maxWidthClass="max-w-3xl"
          heightClass="h-[85vh]"
          title={
            <>
              <MessageSquarePlus className="w-4 h-4 text-slate-300" />
              <span>AI 对话式立项工坊（五步共创）</span>
            </>
          }
          subtitle="草稿自动保存在本地，请求/立项期间可随时关闭弹窗到其他页面查看后台任务进度。"
          headerActions={
            <div className="flex flex-wrap items-center gap-2">
              <div className="relative">
                <input
                  type="text"
                  list="arch-genre-presets"
                  value={archGenre}
                  onChange={(e) => setArchGenre(e.target.value)}
                  placeholder="题材（可自填）"
                  className="w-28 rounded-lg border border-slate-800 bg-slate-950 px-2.5 py-1.5 text-xs text-slate-200 focus:outline-none focus:border-slate-600"
                />
                <datalist id="arch-genre-presets">
                  <option value="玄幻" />
                  <option value="都市脑洞" />
                  <option value="仙侠" />
                  <option value="悬疑民俗" />
                  <option value="历史架空" />
                  <option value="同人" />
                </datalist>
              </div>
              <select
                value={archMode}
                onChange={(e) => setArchMode(e.target.value as 'minimal' | 'full')}
                title="最小建库只创建立项卡与约束纪要，后续逐层确认生成；一键全套将同时生成世界观/人物卡/总纲/前3章"
                className="rounded-lg border border-slate-800 bg-slate-950 px-2 py-1.5 text-xs text-slate-200 focus:outline-none"
              >
                <option value="minimal">最小建库（推荐）</option>
                <option value="full">一键全套生成</option>
              </select>
              <label
                title="手动勾选：默认关闭，勾选后持续保持开启，直到你手动取消"
                className={`inline-flex items-center gap-1 rounded-lg border px-2 py-1.5 text-xs cursor-pointer select-none transition ${
                  archWebSearch
                    ? 'border-amber-500/50 bg-amber-500/15 text-amber-300'
                    : 'border-slate-800 bg-slate-950 text-slate-400 hover:text-slate-200'
                }`}
              >
                <input
                  type="checkbox"
                  checked={archWebSearch}
                  onChange={(e) => setArchWebSearch(e.target.checked)}
                  className="accent-amber-400 w-3 h-3"
                />
                <Globe2 className="w-3 h-3 shrink-0" />
                <span>联网</span>
              </label>
              <button
                type="button"
                disabled={archCommitting || archLoading || archMessages.length < 2}
                onClick={() => setArchConfirmOpen(true)}
                className="inline-flex items-center gap-1.5 rounded-lg bg-slate-100 hover:opacity-90 disabled:opacity-50 px-3.5 py-1.5 text-xs font-semibold text-slate-950 transition cursor-pointer"
              >
                {archCommitting ? <Loader2 className="w-3.5 h-3.5 animate-spin" /> : <BookPlus className="w-3.5 h-3.5" />}
                {archCommitting ? '后台立项中...' : '对话完成 · 立项'}
              </button>
            </div>
          }
          bodyClassName="flex-1 overflow-y-auto p-5 space-y-3"
          footer={
            <form
              onSubmit={async (e) => {
                e.preventDefault();
                const text = archInput.trim();
                if (!text || archLoading) return;
                const useSearch = archWebSearch;
                const nextMsgs: ChatTurn[] = [...archMessages, { role: 'user', content: text }];
                setArchMessages(nextMsgs);
                setArchInput('');
                setArchLoading(true);
                setArchError('');
                try {
                  const res = await trendsApi.architectChat(nextMsgs, archGenre, useSearch);
                  setArchMessages([...nextMsgs, { role: 'assistant', content: res.reply }]);
                } catch (err) {
                  setArchError(err instanceof Error ? err.message : '对话请求失败');
                } finally {
                  setArchLoading(false);
                }
              }}
              className="flex items-center gap-2"
            >
              <input
                type="text"
                value={archInput}
                onChange={(e) => setArchInput(e.target.value)}
                placeholder="输入你的脑洞、修改意见或追问..."
                className="flex-1 rounded-lg border border-slate-700 bg-slate-900 px-3.5 py-2 text-xs text-slate-100 focus:outline-none"
              />
              <button
                type="submit"
                disabled={archLoading || !archInput.trim()}
                className="inline-flex items-center gap-1.5 rounded-lg bg-slate-100 hover:opacity-90 disabled:opacity-50 px-4 py-2 text-xs font-semibold text-slate-950 transition cursor-pointer"
              >
                <Send className="w-3.5 h-3.5" />
                发送
              </button>
            </form>
          }
        >
          {archConfirmOpen && (
            <div className="rounded-xl border border-amber-500/40 bg-amber-500/10 p-4 space-y-2.5 text-xs">
              <div className="font-semibold text-amber-200">立项确认预览</div>
              <div className="text-slate-300 space-y-1">
                <div>题材：<span className="text-slate-100 font-medium">{archGenre.trim() || '玄幻'}</span></div>
                <div>
                  建库模式：
                  <span className="text-slate-100 font-medium">
                    {archMode === 'minimal'
                      ? '最小建库（仅生成立项卡 + 对话约束纪要 + 初始双 BIOS 快照，不提前生成世界观/人物/总纲/前3章）'
                      : '一键全套生成（同时生成世界观、人物卡、总纲、黄金三章细纲并提取实体）'}
                  </span>
                </div>
                <div>联网检索：<span className="text-slate-100 font-medium">{archWebSearch ? '已手动勾选启用' : '关闭'}</span></div>
              </div>
              <div className="flex items-center gap-2 pt-1">
                <button
                  type="button"
                  disabled={archCommitting}
                  onClick={async () => {
                    const useSearch = archWebSearch;
                    setArchCommitting(true);
                    setArchError('');
                    setArchConfirmOpen(false);
                    try {
                      const res = await trendsApi.architectCommit(archMessages, archGenre, {
                        mode: archMode,
                        enable_web_search: useSearch,
                      });
                      try {
                        window.localStorage.removeItem(ARCH_DRAFT_KEY);
                      } catch {}
                      setArchMessages([ARCH_DEFAULT_GREETING]);
                      await loadProjects();
                      onSelectProject(res.project.id);
                      setShowArchChat(false);
                      showToast(
                        archMode === 'minimal'
                          ? `已创建最小立项卡《${res.project.title}》，请按阶梯逐层确认！`
                          : `已从对话全套立项《${res.project.title}》！`
                      );
                    } catch (err) {
                      setArchError(err instanceof Error ? err.message : '立项失败');
                    } finally {
                      setArchCommitting(false);
                    }
                  }}
                  className="inline-flex items-center gap-1.5 rounded-lg bg-amber-400 px-3 py-1.5 text-xs font-semibold text-slate-950 hover:opacity-90 disabled:opacity-50 cursor-pointer"
                >
                  {archCommitting ? <Loader2 className="w-3.5 h-3.5 animate-spin" /> : <Check className="w-3.5 h-3.5" />}
                  确认立项
                </button>
                <button
                  type="button"
                  onClick={() => setArchConfirmOpen(false)}
                  className="rounded-lg border border-slate-700 bg-slate-900 px-3 py-1.5 text-xs text-slate-300 hover:text-slate-100 cursor-pointer"
                >
                  返回继续聊
                </button>
              </div>
            </div>
          )}
          {archMessages.map((m, idx) => (
            <div
              key={idx}
              className={`flex ${m.role === 'user' ? 'justify-end' : 'justify-start'}`}
            >
              <div
                className={`max-w-[85%] rounded-xl px-4 py-3 text-xs leading-relaxed whitespace-pre-wrap ${
                  m.role === 'user'
                    ? 'bg-slate-800 border border-slate-700 text-slate-100'
                    : 'bg-slate-950 border border-slate-800 text-slate-200'
                }`}
              >
                {m.content}
              </div>
            </div>
          ))}
          {archLoading && (
            <div className="flex justify-start">
              <div className="rounded-xl bg-slate-950 border border-slate-800 px-4 py-2.5 text-xs text-slate-400 flex items-center gap-2">
                <Loader2 className="w-3.5 h-3.5 animate-spin text-slate-300" />
                策划 AI 正在推演（可关闭弹窗稍后回来）...
              </div>
            </div>
          )}
          {archError && (
            <div className="rounded-lg border border-rose-500/40 bg-rose-500/10 px-3 py-2 text-xs text-rose-400">
              {archError}
            </div>
          )}
        </ModalShell>
      )}
      <SafetyGuardModal
        open={guardModalOpen}
        mode={guardModalMode}
        onClose={() => setGuardModalOpen(false)}
        impact={guardImpact}
        impactLoading={guardImpactLoading}
        onConfirmImpact={guardPendingSave ? () => void guardPendingSave() : undefined}
        postCheck={guardPostCheck}
        onForceProceed={guardPendingSave ? () => void guardPendingSave() : undefined}
        snapshots={guardSnapshots}
        snapshotsLoading={guardSnapshotsLoading}
        onCreateSnapshot={handleCreateDualBiosSnapshot}
        onRestoreSnapshot={handleRestoreDualBiosSnapshot}
      />
      {project && ['world_bible', 'character_matrix', 'total_outline', 'volume_outlines'].includes(tab) && (
        <HistoryDiffModal
          open={assetHistoryOpen}
          onClose={() => setAssetHistoryOpen(false)}
          title={`${ASSET_META[tab as keyof typeof ASSET_META].label} · 历史快照对比`}
          subtitle={project.title}
          currentText={String((project as unknown as Record<string, unknown>)[tab] || '')}
          items={assetSnapshots}
          saving={assetHistorySaving}
          restoring={assetHistoryRestoring}
          onSaveSnapshot={async () => {
            setAssetHistorySaving(true);
            try {
              await aiHistoryApi.saveSnapshot(project.id, {
                kind: `asset_snapshot:${tab}`,
                content: String((project as unknown as Record<string, unknown>)[tab] || ''),
                title: `${ASSET_META[tab as keyof typeof ASSET_META].label} 手动快照`,
                trigger: '手存',
              });
              await refreshAssetSnapshots(project.id, tab);
              showToast('已保存当前设定快照');
            } catch {
              showToast('保存设定快照失败');
            } finally {
              setAssetHistorySaving(false);
            }
          }}
          onRestore={async (item) => {
            setAssetHistoryRestoring(true);
            try {
              const res = await aiHistoryApi.restore(item.id);
              setProject((prev) => (prev ? { ...prev, [tab]: res.content || '' } : prev));
              setDirtyTabs((prev) => ({ ...prev, [tab]: false }));
              await refreshAssetSnapshots(project.id, tab);
              showToast('已恢复所选版本（原版本已自动备份）');
            } catch (err) {
              showToast(err instanceof Error && err.message ? err.message : '恢复设定快照失败');
            } finally {
              setAssetHistoryRestoring(false);
            }
          }}
          onDelete={async (item) => {
            try {
              await aiHistoryApi.remove(item.id);
              setAssetSnapshots((prev) => prev.filter((x) => x.id !== item.id));
              showToast('已删除该条快照');
            } catch {
              showToast('删除快照失败');
            }
          }}
        />
      )}
    </>
  );
}
