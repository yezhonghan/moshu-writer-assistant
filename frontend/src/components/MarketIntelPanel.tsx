import { useCallback, useEffect, useState } from 'react';
import {
  AlertTriangle,
  ArrowLeftRight,
  ArrowUpRight,
  Bell,
  Check,
  Compass,
  Copy,
  ExternalLink,
  Eye,
  Flame,
  Gauge,
  Layers,
  Loader2,
  Newspaper,
  Pause,
  Play,
  Plus,
  RefreshCw,
  Search,
  ShieldAlert,
  Sparkles,
  Trash2,
  TrendingUp,
  Wand2,
} from 'lucide-react';
import { aiHistoryApi, api, trendsApi } from '../api';
import { MarkdownViewer } from './MarkdownViewer';
import { AiHistoryBar } from './ui/AiHistoryBar';
import { ModalShell } from './ui/ModalShell';
import type {
  AiGenerationHistoryItem,
  BenchmarkScoreResult,
  CompetitorWatchItem,
  DailyMarketBriefing,
  DroughtFusionResult,
  DroughtTopicPitchResult,
  FusionProposal,
  MarketIntelBlueOcean,
  MarketIntelOverview,
  NovelProject,
} from '../types';

interface MarketIntelPanelProps {
  onJumpToSearch: (platform: 'fanqie' | 'qidian', keyword: string) => void;
  onToast: (msg: string) => void;
}

function formatCompact(n: number, suffix = ''): string {
  if (!n || n <= 0) return `0${suffix}`;
  if (n >= 100000000) return `${(n / 100000000).toFixed(2)}亿${suffix}`;
  if (n >= 10000) return `${(n / 10000).toFixed(1)}万${suffix}`;
  return `${n}${suffix}`;
}

function WatchRankSparkline({ history }: { history: CompetitorWatchItem['history'] }) {
  const pts = (history || []).filter((h) => h.rank > 0).slice(-12);
  if (pts.length < 2) return null;
  const ranks = pts.map((p) => p.rank);
  const minR = Math.min(...ranks);
  const maxR = Math.max(...ranks);
  const span = Math.max(1, maxR - minR);
  const w = 136;
  const h = 30;
  const padX = 5;
  const padY = 4;
  // Lower rank number (#1) sits at TOP of chart so upward trend = rank climbing
  const coords = pts.map((p, idx) => {
    const x = padX + (idx / Math.max(1, pts.length - 1)) * (w - padX * 2);
    const y = padY + ((p.rank - minR) / span) * (h - padY * 2);
    return { x, y, rank: p.rank };
  });
  const poly = coords.map((c) => `${c.x.toFixed(1)},${c.y.toFixed(1)}`).join(' ');
  const delta = pts[0].rank - pts[pts.length - 1].rank;
  const stroke = delta > 0 ? '#10b981' : delta < 0 ? '#f43f5e' : '#fa6725';
  const last = coords[coords.length - 1];
  return (
    <div
      className="inline-flex items-center gap-1.5 rounded-lg border border-slate-800/80 bg-slate-900/90 px-2 py-1"
      title={`排名走势（越靠上排名越高）：#${pts[0].rank} → #${pts[pts.length - 1].rank}`}
    >
      <svg width={w} height={h} viewBox={`0 0 ${w} ${h}`} className="overflow-visible">
        <polyline fill="none" stroke={stroke} strokeWidth="1.8" strokeLinejoin="round" points={poly} />
        <circle cx={last.x} cy={last.y} r="2.6" fill={stroke} />
      </svg>
      <span className="text-[10px] font-semibold tabular-nums" style={{ color: stroke }}>
        {delta > 0 ? `↑+${delta}` : delta < 0 ? `↓${delta}` : '持平'}
      </span>
    </div>
  );
}

type IntelSubTab =
  | 'briefing'
  | 'blue_ocean'
  | 'arbitrage'
  | 'watchlist'
  | 'poison'
  | 'scorer'
  | 'consensus'
  | 'movers'
  | 'tropes';

export function MarketIntelPanel({ onJumpToSearch, onToast }: MarketIntelPanelProps) {
  const [platform, setPlatform] = useState<'all' | 'fanqie' | 'qidian'>('all');
  const [subTab, setSubTab] = useState<IntelSubTab>('briefing');
  const [data, setData] = useState<MarketIntelOverview | null>(null);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState('');

  // Auto-scan scheduler state
  const [runningScan, setRunningScan] = useState(false);
  const [togglingScan, setTogglingScan] = useState(false);

  // Briefings state
  const [briefings, setBriefings] = useState<DailyMarketBriefing[]>([]);
  const [selectedBriefDate, setSelectedBriefDate] = useState<string>('');
  const [briefBusy, setBriefBusy] = useState<'fast' | 'llm' | null>(null);

  // Watchlist state
  const [watchlist, setWatchlist] = useState<CompetitorWatchItem[]>([]);
  const [watchRefreshing, setWatchRefreshing] = useState(false);
  const [addWatchTitle, setAddWatchTitle] = useState('');
  const [addWatchPlatform, setAddWatchPlatform] = useState<'fanqie' | 'qidian'>('fanqie');
  const [addWatchAuthor, setAddWatchAuthor] = useState('');
  const [addWatchBusy, setAddWatchBusy] = useState(false);
  const [deconWatchBusyId, setDeconWatchBusyId] = useState<number | null>(null);

  // Poison rules injection state
  const [projects, setProjects] = useState<NovelProject[]>([]);
  const [selectedProjectId, setSelectedProjectId] = useState<number>(0);
  const [selectedRuleIds, setSelectedRuleIds] = useState<string[]>([]);
  const [injectingRules, setInjectingRules] = useState(false);

  // Benchmark scorer state
  const [scorePlatform, setScorePlatform] = useState<'fanqie' | 'qidian'>('fanqie');
  const [scoreGenre, setScoreGenre] = useState('');
  const [scoreTitle, setScoreTitle] = useState('');
  const [scoreSynopsis, setScoreSynopsis] = useState('');
  const [scoreOpening, setScoreOpening] = useState('');
  const [scoringMode, setScoringMode] = useState<'fast' | 'llm' | null>(null);
  const [scoreResult, setScoreResult] = useState<BenchmarkScoreResult | null>(null);
  const [scoreHistory, setScoreHistory] = useState<AiGenerationHistoryItem[]>([]);
  const [activeScoreHistId, setActiveScoreHistId] = useState<number | null>(null);

  // Pitch & Targeted Fusion modals
  const [pitchBusyId, setPitchBusyId] = useState<string | null>(null);
  const [pitchModal, setPitchModal] = useState<DroughtTopicPitchResult | null>(null);
  const [fusionBusyId, setFusionBusyId] = useState<string | null>(null);
  const [fusionModal, setFusionModal] = useState<DroughtFusionResult | null>(null);
  const [creatingProj, setCreatingProj] = useState(false);

  const loadOverview = useCallback(
    async (silent = false) => {
      if (!silent) setLoading(true);
      setError('');
      try {
        const res = await trendsApi.getMarketIntelOverview(platform, 25);
        setData(res);
        setSelectedRuleIds((prev) =>
          prev.length > 0 ? prev : (res.poison_rules || []).slice(0, 5).map((r) => r.id)
        );
      } catch (err) {
        setError((err as Error).message);
      } finally {
        if (!silent) setLoading(false);
      }
    },
    [platform]
  );

  const loadBriefings = useCallback(async () => {
    try {
      const res = await trendsApi.listDailyBriefings(14);
      setBriefings(res.briefings || []);
      if (res.briefings?.length && !selectedBriefDate) {
        setSelectedBriefDate(res.briefings[0].brief_date);
      }
    } catch {
      // non-fatal
    }
  }, [selectedBriefDate]);

  const loadWatchlist = useCallback(async () => {
    try {
      const res = await trendsApi.listCompetitorWatchlist();
      setWatchlist(res.items || []);
    } catch {
      // non-fatal
    }
  }, []);

  const loadProjects = useCallback(async () => {
    try {
      const list = await api.listProjects();
      setProjects(list || []);
      if (list?.length) {
        setSelectedProjectId((prev) => prev || list[0].id);
      }
    } catch {
      // non-fatal
    }
  }, []);

  useEffect(() => {
    void loadOverview(false);
  }, [loadOverview]);

  useEffect(() => {
    void loadBriefings();
    void loadWatchlist();
    void loadProjects();
  }, [loadBriefings, loadWatchlist, loadProjects]);

  const handleToggleAutoScan = async () => {
    if (!data?.auto_scan) return;
    setTogglingScan(true);
    setError('');
    try {
      const nextEnabled = !data.auto_scan.enabled;
      await trendsApi.updateAutoScanConfig({ enabled: nextEnabled });
      await loadOverview(true);
      onToast(nextEnabled ? `已开启核心榜单定时巡检（每 ${data.auto_scan.interval_hours} 小时）` : '已暂停核心榜单定时巡检');
    } catch (err) {
      setError((err as Error).message);
    } finally {
      setTogglingScan(false);
    }
  };

  const handleIntervalChange = async (hours: number) => {
    setError('');
    try {
      await trendsApi.updateAutoScanConfig({ interval_hours: hours });
      await loadOverview(true);
      onToast(`核心榜单定时巡检周期已调整为每 ${hours} 小时`);
    } catch (err) {
      setError((err as Error).message);
    }
  };

  const handleRunScanNow = async () => {
    setRunningScan(true);
    setError('');
    try {
      const res = await trendsApi.runCoreAutoScanNow(true);
      onToast(res.detail || '核心榜单巡检已完成');
      await Promise.all([loadOverview(true), loadWatchlist(), loadBriefings()]);
    } catch (err) {
      setError((err as Error).message);
    } finally {
      setRunningScan(false);
    }
  };

  const handleGenerateBriefing = async (useLlm: boolean) => {
    setBriefBusy(useLlm ? 'llm' : 'fast');
    setError('');
    try {
      const res = await trendsApi.generateDailyBriefing(useLlm, true);
      setBriefings((prev) => [res, ...prev.filter((b) => b.brief_date !== res.brief_date)]);
      setSelectedBriefDate(res.brief_date);
      onToast(useLlm ? '已生成 AI 主编深度研判版今日晨报' : '已刷新今日零 Token 数据晨报');
    } catch (err) {
      setError((err as Error).message);
    } finally {
      setBriefBusy(null);
    }
  };

  const handleAddWatch = async (payload: {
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
  }) => {
    setAddWatchBusy(true);
    setError('');
    try {
      const item = await trendsApi.addCompetitorWatch(payload);
      await loadWatchlist();
      await loadOverview(true);
      onToast(`已将《${item.title}》加入竞品黑马监控池`);
    } catch (err) {
      setError((err as Error).message);
    } finally {
      setAddWatchBusy(false);
    }
  };

  const handleRefreshWatchlist = async () => {
    setWatchRefreshing(true);
    setError('');
    try {
      const res = await trendsApi.refreshCompetitorWatchlist();
      setWatchlist(res.items || []);
      onToast(`竞品池刷新完成：更新 ${res.updated} 本，发现 ${res.alerts_count} 条异动预警`);
    } catch (err) {
      setError((err as Error).message);
    } finally {
      setWatchRefreshing(false);
    }
  };

  const handleDeconstructWatch = async (w: CompetitorWatchItem) => {
    setDeconWatchBusyId(w.id);
    setError('');
    try {
      const res = await trendsApi.deconstructCompetitorWatch(w.id, 10, 10);
      if (res.action === 'continued') {
        onToast(res.message || `已衔接原拆书记录，启动续拆《${w.title}》第 ${res.start_chapter}–${res.end_chapter} 章`);
      } else if (res.already_running) {
        onToast(res.message || `《${w.title}》正在拆解中，可在「拆书报告与进度」查看`);
      } else {
        onToast(`已将竞品《${w.title}》加入 AI 拆书队列（前 10 章），可在「拆书报告与进度」查看进度`);
      }
    } catch (err) {
      setError((err as Error).message);
    } finally {
      setDeconWatchBusyId(null);
    }
  };

  const handleInjectPoisonRules = async () => {
    if (!selectedProjectId) {
      setError('请先选择目标新书项目（若尚无项目，可先在左侧工作台或蓝海立项中创建一个项目）');
      return;
    }
    if (selectedRuleIds.length === 0) {
      setError('请至少勾选 1 条读者毒点避坑红线');
      return;
    }
    setInjectingRules(true);
    setError('');
    try {
      const res = await trendsApi.injectPoisonRulesToProject(selectedProjectId, selectedRuleIds);
      onToast(res.detail);
    } catch (err) {
      setError((err as Error).message);
    } finally {
      setInjectingRules(false);
    }
  };

  const loadScorerHistory = useCallback(async (selectLatest = false) => {
    try {
      const res = await aiHistoryApi.list({ kind: 'draft_benchmark', limit: 20 });
      const items = res.items || [];
      setScoreHistory(items);
      if (items.length > 0) {
        if (selectLatest) {
          setActiveScoreHistId(items[0].id);
        } else {
          setActiveScoreHistId((prev) => prev ?? items[0].id);
          setScoreResult((prev) => {
            if (prev) return prev;
            try {
              return JSON.parse(items[0].content) as BenchmarkScoreResult;
            } catch {
              return prev;
            }
          });
        }
      }
    } catch {}
  }, []);

  useEffect(() => {
    void loadScorerHistory(false);
  }, [loadScorerHistory]);

  const handleRunScorer = async (useLlm: boolean) => {
    if (!scoreTitle.trim() && !scoreSynopsis.trim() && !scoreOpening.trim()) {
      setError('请至少填写拟定书名、简介或开篇草稿中的一项');
      return;
    }
    setScoringMode(useLlm ? 'llm' : 'fast');
    setError('');
    try {
      const res = await trendsApi.benchmarkScoreDraft({
        title: scoreTitle.trim(),
        synopsis: scoreSynopsis.trim(),
        opening_text: scoreOpening.trim(),
        platform: scorePlatform,
        genre: scoreGenre.trim(),
        use_llm: useLlm,
      });
      setScoreResult(res);
      void loadScorerHistory(true);
      onToast(useLlm ? `AI 主编对标诊断完成：综合得分 ${res.total_score}/100` : `零 Token 榜单对标完成：综合得分 ${res.total_score}/100`);
    } catch (err) {
      setError((err as Error).message);
    } finally {
      setScoringMode(null);
    }
  };

  const handleGeneratePitch = async (opp: MarketIntelBlueOcean) => {
    setPitchBusyId(opp.topic_id);
    setError('');
    try {
      const res = await trendsApi.generateDroughtTopicPitch(opp.topic_id);
      setPitchModal(res);
    } catch (err) {
      setError((err as Error).message);
    } finally {
      setPitchBusyId(null);
    }
  };

  const handleRunTargetedFusion = async (opp: MarketIntelBlueOcean) => {
    setFusionBusyId(opp.topic_id);
    setError('');
    try {
      const res = await trendsApi.runDroughtTargetedFusion(opp.topic_id);
      setFusionModal(res);
      onToast(`已融合 ${res.source_books.length} 本在榜爆款，生成 ${res.proposals.length} 套定向融书方案`);
    } catch (err) {
      setError((err as Error).message);
    } finally {
      setFusionBusyId(null);
    }
  };

  const handleCreateProjectFromProposal = async (p: FusionProposal, sourceNote = '') => {
    setCreatingProj(true);
    try {
      const logline = `${p.logline}\n【核心金手指】${p.goldfinger}\n【开局冲突】${p.conflict}\n【融书与避坑策略】${p.fusion_notes}${sourceNote ? `\n${sourceNote}` : ''}`;
      const created = await api.createProject({
        title: p.title.slice(0, 36),
        genre: p.genre || '都市脑洞',
        platform_style: 'fanqie_fast',
        target_words: 1500000,
        logline: logline.slice(0, 950),
      });
      onToast(`已创建新书项目「${created.title}」，可前往写作工作台完善设定与大纲`);
      setFusionModal(null);
    } catch (err) {
      setError((err as Error).message);
    } finally {
      setCreatingProj(false);
    }
  };

  const handleSendToWizard = (prefill: { title: string; genre: string; logline: string }) => {
    window.dispatchEvent(new CustomEvent('moshu:open-wizard-prefill', { detail: prefill }));
    onToast('已带入核心卖点与竞品上下文，正在打开 5 步立项向导...');
  };

  const handleCreateProjectFromPitch = async (titleHint: string, logline: string, genre = '都市脑洞') => {
    setCreatingProj(true);
    try {
      const created = await api.createProject({
        title: titleHint.slice(0, 36),
        genre,
        platform_style: 'fanqie_fast',
        target_words: 1500000,
        logline: logline.slice(0, 800),
      });
      onToast(`已创建新书项目「${created.title}」，可前往写作工作台继续完善大纲与设定`);
      setPitchModal(null);
    } catch (err) {
      setError((err as Error).message);
    } finally {
      setCreatingProj(false);
    }
  };

  const summary = data?.summary;
  const autoScan = data?.auto_scan;
  const activeBriefing =
    briefings.find((b) => b.brief_date === selectedBriefDate) || briefings[0] || null;
  const watchAlertCount = watchlist.filter((w) => w.alert_level !== 'normal').length;

  return (
    <div className="max-w-6xl mx-auto space-y-4">
      {/* Header & KPI Strip */}
      <div className="rounded-xl border border-slate-800 bg-slate-900 p-5 space-y-4 shadow-xs">
        <div className="flex flex-wrap items-center justify-between gap-3">
          <div className="space-y-1">
            <div className="flex items-center gap-2">
              <Compass className="w-4 h-4 text-[#fa6725]" />
              <h2 className="text-base font-bold text-slate-100">市场数据深度洞察 · 供需缺口与跨榜雷达</h2>
            </div>
            <p className="text-xs text-slate-400">
              基于本地已扫全部榜单快照与书荒广场实时交叉聚合（毫秒级计算，零 Token 消耗），直接定位蓝海题材与多榜共识爆款。
            </p>
          </div>
          <div className="flex items-center gap-2">
            <div className="inline-flex rounded-lg border border-slate-800 bg-slate-950 p-0.5 text-xs">
              {(
                [
                  ['all', '全平台'],
                  ['fanqie', '番茄'],
                  ['qidian', '起点'],
                ] as const
              ).map(([pKey, pLbl]) => (
                <button
                  key={pKey}
                  type="button"
                  onClick={() => setPlatform(pKey)}
                  className={`rounded-md px-2.5 py-1 transition cursor-pointer ${
                    platform === pKey
                      ? 'bg-slate-100 text-slate-950 font-semibold'
                      : 'text-slate-400 hover:text-slate-100'
                  }`}
                >
                  {pLbl}
                </button>
              ))}
            </div>
            <button
              type="button"
              onClick={() => void loadOverview(false)}
              disabled={loading}
              className="inline-flex items-center gap-1.5 rounded-lg border border-slate-800 bg-slate-950 px-3 py-1.5 text-xs text-slate-200 hover:border-slate-700 disabled:opacity-50 transition cursor-pointer"
            >
              {loading ? <Loader2 className="w-3.5 h-3.5 animate-spin" /> : <RefreshCw className="w-3.5 h-3.5" />}
              重新计算
            </button>
          </div>
        </div>

        {/* Core Rank Auto-Scan Scheduler Strip */}
        <div className="rounded-xl border border-slate-800/80 bg-slate-950/70 px-4 py-3 flex flex-wrap items-center justify-between gap-3">
          <div className="space-y-0.5 min-w-0">
            <div className="flex items-center gap-2 flex-wrap">
              <span
                className={`inline-flex items-center gap-1.5 rounded-full border px-2 py-0.5 text-[11px] font-medium ${
                  autoScan?.enabled
                    ? 'border-emerald-500/35 bg-emerald-500/10 text-emerald-400'
                    : 'border-slate-700 bg-slate-900 text-slate-400'
                }`}
              >
                <span
                  className={`w-1.5 h-1.5 rounded-full ${
                    autoScan?.running_now
                      ? 'bg-[#fa6725] animate-ping'
                      : autoScan?.enabled
                        ? 'bg-emerald-400 animate-pulse'
                        : 'bg-slate-500'
                  }`}
                />
                {autoScan?.running_now
                  ? '核心榜单巡检中...'
                  : autoScan?.enabled
                    ? `核心 11 榜定时巡检已开启 · 每 ${autoScan.interval_hours} 小时`
                    : '核心榜单定时巡检已暂停'}
              </span>
              <span className="text-[11px] text-slate-500">
                自动巡检：番茄 APP 7 榜（推荐/黑马/热搜/巅峰/口碑/完本/新书）+ 起点 4 榜（月票/畅销/签约新书/阅读指数）
              </span>
            </div>
            {(autoScan?.last_summary || autoScan?.last_scan_at) && (
              <div className="text-[11px] text-slate-400">
                最近巡检：{autoScan.last_scan_at || '暂无'} {autoScan.last_summary ? `· ${autoScan.last_summary}` : ''}
              </div>
            )}
          </div>
          <div className="flex flex-wrap items-center gap-2 shrink-0">
            <select
              value={autoScan?.interval_hours ?? 6}
              onChange={(e) => void handleIntervalChange(Number(e.target.value))}
              className="rounded-lg border border-slate-800 bg-slate-900 px-2 py-1 text-xs text-slate-200 cursor-pointer"
              title="定时巡检周期"
            >
              <option value={2}>每 2 小时</option>
              <option value={4}>每 4 小时</option>
              <option value={6}>每 6 小时</option>
              <option value={12}>每 12 小时</option>
              <option value={24}>每 24 小时</option>
            </select>
            <button
              type="button"
              onClick={() => void handleToggleAutoScan()}
              disabled={togglingScan || !autoScan}
              className="inline-flex items-center gap-1 rounded-lg border border-slate-800 bg-slate-900 px-2.5 py-1 text-xs text-slate-200 hover:border-slate-700 disabled:opacity-50 transition cursor-pointer"
            >
              {autoScan?.enabled ? <Pause className="w-3 h-3" /> : <Play className="w-3 h-3" />}
              {autoScan?.enabled ? '暂停巡检' : '开启巡检'}
            </button>
            <button
              type="button"
              onClick={() => void handleRunScanNow()}
              disabled={runningScan || autoScan?.running_now}
              className="inline-flex items-center gap-1.5 rounded-lg bg-[#fa6725] px-3 py-1 text-xs font-semibold text-white hover:opacity-90 disabled:opacity-50 transition cursor-pointer"
            >
              {runningScan || autoScan?.running_now ? (
                <Loader2 className="w-3.5 h-3.5 animate-spin" />
              ) : (
                <RefreshCw className="w-3.5 h-3.5" />
              )}
              {runningScan || autoScan?.running_now ? '巡检 11 榜中...' : '立即巡检核心榜'}
            </button>
          </div>
        </div>

        {/* KPI Cards */}
        <div className="grid grid-cols-2 sm:grid-cols-4 lg:grid-cols-7 gap-2.5">
          {[
            { label: '已追踪榜单', value: summary?.tracked_boards ?? 0, unit: '个' },
            { label: '在榜去重书', value: summary?.unique_books ?? 0, unit: '本' },
            { label: '多榜共识书', value: summary?.consensus_count ?? 0, unit: '本', accent: 'text-[#fa6725]' },
            { label: '冲榜黑马', value: summary?.movers_count ?? 0, unit: '条', accent: 'text-emerald-400' },
            { label: '蓝海缺口', value: summary?.blue_ocean_count ?? 0, unit: '个', accent: 'text-sky-400' },
            { label: '跨平台套利', value: summary?.arbitrage_count ?? 0, unit: '个', accent: 'text-violet-400' },
            { label: '竞品监控池', value: watchlist.length || summary?.watchlist_count || 0, unit: '本', accent: 'text-amber-400' },
          ].map((kpi) => (
            <div key={kpi.label} className="rounded-lg border border-slate-800/80 bg-slate-950/70 px-3 py-2">
              <div className="text-[11px] text-slate-400 truncate">{kpi.label}</div>
              <div className={`text-base font-bold tabular-nums mt-0.5 ${kpi.accent || 'text-slate-100'}`}>
                {kpi.value}
                <span className="text-[11px] font-normal text-slate-500 ml-1">{kpi.unit}</span>
              </div>
            </div>
          ))}
        </div>

        {/* Numeric Market Depth Strip */}
        {(summary?.unique_books ?? 0) > 0 && (
          <div className="flex flex-wrap items-center gap-2 text-[11px] text-slate-400 tabular-nums">
            <span className="rounded-md border border-emerald-500/25 bg-emerald-500/10 px-2 py-0.5 text-emerald-400 font-medium">
              新书占比（≤30万字）：{summary?.new_book_ratio_pct ?? 0}%（{summary?.new_book_count ?? 0}本）
            </span>
            <span className="rounded-md border border-slate-800 bg-slate-950/70 px-2 py-0.5 text-slate-300">
              字数中位数：{summary?.median_word_num ? formatCompact(summary.median_word_num, '字') : '—'}
            </span>
            <span className="rounded-md border border-slate-800 bg-slate-950/70 px-2 py-0.5 text-slate-300">
              在读中位数：{summary?.median_read_num ? formatCompact(summary.median_read_num, '人') : '—'}
            </span>
            {(summary?.median_ticket_num ?? 0) > 0 && (
              <span className="rounded-md border border-[#bf2c24]/30 bg-[#bf2c24]/10 px-2 py-0.5 text-[#bf2c24]">
                月票中位：{formatCompact(summary?.median_ticket_num || 0)}
              </span>
            )}
            {(summary?.avg_chapter_words_median ?? 0) > 0 && (
              <span className="rounded-md border border-slate-800 bg-slate-950/70 px-2 py-0.5 text-slate-300">
                章均字数：{summary?.avg_chapter_words_median}字
              </span>
            )}
            <span className="rounded-md border border-slate-800 bg-slate-950/70 px-2 py-0.5 text-slate-300">
              ≥9.0 高分率：{summary?.high_score_ratio_pct ?? 0}%
            </span>
            {(summary?.stalled_book_count ?? 0) > 0 && (
              <span className="rounded-md border border-amber-500/30 bg-amber-500/10 px-2 py-0.5 text-amber-400">
                停更老书坑位：{summary?.stalled_book_count} 本
              </span>
            )}
            {(summary?.combo_count ?? 0) > 0 && (
              <span className="rounded-md border border-[#fa6725]/30 bg-[#fa6725]/10 px-2 py-0.5 text-[#fa6725]">
                高频标签共现：{summary?.combo_count} 组
              </span>
            )}
          </div>
        )}

        {/* Sub-view Switcher */}
        <div className="flex flex-wrap items-center gap-1.5 pt-2 border-t border-slate-800">
          {(
            [
              ['briefing', '编辑晨报', briefings.length, Newspaper],
              ['blue_ocean', '蓝海 × 定向融书', data?.blue_ocean_opportunities.length ?? 0, Sparkles],
              ['arbitrage', '跨平台套利', data?.arbitrage_opportunities?.length ?? 0, ArrowLeftRight],
              ['watchlist', '竞品监控池', watchlist.length, Eye],
              ['poison', '毒点避坑注入', data?.poison_rules?.length ?? 0, ShieldAlert],
              ['scorer', '书名/开篇打分器', null, Gauge],
              ['consensus', '多榜霸榜书', data?.consensus_books.length ?? 0, Layers],
              ['movers', '冲榜黑马', data?.rising_movers.length ?? 0, TrendingUp],
              ['tropes', '标签共现与赛道健康度', data?.trope_combos?.length || data?.hot_tropes.length || 0, Flame],
            ] as const
          ).map(([k, lbl, cnt, Icon]) => (
            <button
              key={k}
              type="button"
              onClick={() => setSubTab(k)}
              className={`inline-flex items-center gap-1.5 rounded-lg border px-2.5 py-1.5 text-xs transition cursor-pointer ${
                subTab === k
                  ? 'border-[#fa6725] bg-[#fa6725] text-white font-semibold'
                  : 'border-slate-800 bg-slate-950 text-slate-300 hover:border-slate-700 hover:text-slate-100'
              }`}
            >
              <Icon className="w-3.5 h-3.5" />
              <span>{lbl}</span>
              {cnt !== null && (
                <span
                  className={`rounded-full px-1.5 py-0.2 text-[10px] tabular-nums ${
                    subTab === k
                      ? 'bg-white/20 text-white'
                      : k === 'watchlist' && watchAlertCount > 0
                        ? 'bg-rose-500/20 text-rose-400 font-semibold'
                        : 'bg-slate-800 text-slate-400'
                  }`}
                >
                  {cnt}
                </span>
              )}
            </button>
          ))}
        </div>
      </div>

      {error && (
        <div className="rounded-lg border border-rose-500/30 bg-rose-500/10 px-4 py-2.5 text-xs text-rose-400">
          {error}
        </div>
      )}

      {loading && !data ? (
        <div className="rounded-xl border border-slate-800 bg-slate-900 py-16 flex flex-col items-center justify-center gap-2 text-xs text-slate-400">
          <Loader2 className="w-5 h-5 animate-spin" />
          <span>正在聚合跨榜与书荒供需数据...</span>
        </div>
      ) : subTab === 'briefing' ? (
        /* ==================== 1. DAILY EDITORIAL MORNING BRIEFING ==================== */
        <div className="rounded-xl border border-slate-800 bg-slate-900 p-5 space-y-4">
          <div className="flex flex-wrap items-center justify-between gap-3 pb-3 border-b border-slate-800">
            <div className="flex items-center gap-2 flex-wrap">
              <Newspaper className="w-4 h-4 text-[#fa6725]" />
              <span className="text-sm font-semibold text-slate-100">每日网文编辑晨报</span>
              {briefings.length > 0 && (
                <select
                  value={activeBriefing?.brief_date || ''}
                  onChange={(e) => setSelectedBriefDate(e.target.value)}
                  className="rounded-lg border border-slate-800 bg-slate-950 px-2.5 py-1 text-xs text-slate-200"
                >
                  {briefings.map((b) => (
                    <option key={b.brief_date} value={b.brief_date}>
                      {b.brief_date}（{b.mode === 'llm_enhanced' ? 'AI 研判版' : '零 Token 数据版'}）
                    </option>
                  ))}
                </select>
              )}
            </div>
            <div className="flex flex-wrap items-center gap-2">
              {activeBriefing && (
                <button
                  type="button"
                  onClick={() => {
                    navigator.clipboard.writeText(activeBriefing.report_md);
                    onToast('已复制今日编辑晨报 Markdown');
                  }}
                  className="inline-flex items-center gap-1 rounded-lg border border-slate-800 bg-slate-950 px-2.5 py-1.5 text-xs text-slate-300 hover:text-slate-100 cursor-pointer"
                >
                  <Copy className="w-3.5 h-3.5" />
                  复制全文
                </button>
              )}
              <button
                type="button"
                disabled={briefBusy !== null}
                onClick={() => void handleGenerateBriefing(false)}
                className="inline-flex items-center gap-1.5 rounded-lg border border-slate-800 bg-slate-950 px-3 py-1.5 text-xs text-slate-200 hover:border-slate-700 disabled:opacity-50 cursor-pointer"
              >
                {briefBusy === 'fast' ? <Loader2 className="w-3.5 h-3.5 animate-spin" /> : <RefreshCw className="w-3.5 h-3.5" />}
                刷新数据晨报
              </button>
              <button
                type="button"
                disabled={briefBusy !== null}
                onClick={() => void handleGenerateBriefing(true)}
                className="inline-flex items-center gap-1.5 rounded-lg bg-[#fa6725] px-3 py-1.5 text-xs font-semibold text-white hover:opacity-90 disabled:opacity-50 cursor-pointer"
              >
                {briefBusy === 'llm' ? <Loader2 className="w-3.5 h-3.5 animate-spin" /> : <Sparkles className="w-3.5 h-3.5" />}
                AI 主编深度研判
              </button>
            </div>
          </div>
          {activeBriefing ? (
            <div className="rounded-xl border border-slate-800/80 bg-slate-950/60 p-5">
              <MarkdownViewer content={activeBriefing.report_md} />
            </div>
          ) : (
            <div className="py-12 text-center text-xs text-slate-500">
              点击上方「刷新数据晨报」或「立即巡检核心榜」即可自动生成今日网文主编晨报。
            </div>
          )}
        </div>
      ) : subTab === 'blue_ocean' ? (
        /* ==================== 2. BLUE OCEAN + TARGETED DROUGHT FUSION ==================== */
        <div className="rounded-xl border border-slate-800 bg-slate-900 p-5 space-y-3">
          {!data?.blue_ocean_opportunities.length ? (
            <div className="py-12 text-center text-xs text-slate-500">
              暂无书荒广场与榜单交叉样本。先在「番茄书荒广场」采集话题并点击上方「立即巡检核心榜」，此处会自动计算供需蓝海缺口。
            </div>
          ) : (
            data.blue_ocean_opportunities.map((opp, i) => (
              <div
                key={opp.topic_id}
                className="rounded-xl border border-slate-800/80 bg-slate-950/60 p-4 flex flex-wrap items-start justify-between gap-4 hover:border-slate-700 transition"
              >
                <div className="flex-1 min-w-0 space-y-2">
                  <div className="flex items-center gap-2 flex-wrap">
                    <span className="text-xs font-bold tabular-nums text-slate-500">
                      {String(i + 1).padStart(2, '0')}
                    </span>
                    <span className="text-[15px] font-semibold text-slate-100">{opp.title}</span>
                    <span
                      className={`rounded-full border px-2 py-0.5 text-[10px] font-semibold ${
                        opp.signal === 'blue_ocean'
                          ? 'border-sky-500/40 bg-sky-500/15 text-sky-400'
                          : opp.signal === 'rising_niche'
                            ? 'border-emerald-500/35 bg-emerald-500/10 text-emerald-400'
                            : 'border-amber-500/35 bg-amber-500/10 text-amber-400'
                      }`}
                    >
                      {opp.signal_label} · 机会指数 {opp.gap_score}
                    </span>
                    {opp.topic_gender && (
                      <span
                        className={`rounded border px-1.5 py-0.5 text-[10px] font-medium ${
                          opp.topic_gender === '男频'
                            ? 'border-sky-500/35 bg-sky-500/10 text-sky-400'
                            : opp.topic_gender === '女频'
                              ? 'border-pink-500/35 bg-pink-500/10 text-pink-400'
                              : 'border-slate-700 bg-slate-900 text-slate-400'
                        }`}
                      >
                        {opp.topic_gender}
                      </span>
                    )}
                    {opp.trend_label && opp.trend_stage && opp.trend_stage !== 'steady' && (
                      <span
                        className={`rounded-full border px-2 py-0.5 text-[10px] font-medium tabular-nums ${
                          opp.trend_stage === 'exploding'
                            ? 'border-rose-500/40 bg-rose-500/15 text-rose-400'
                            : opp.trend_stage === 'rising'
                              ? 'border-emerald-500/35 bg-emerald-500/10 text-emerald-400'
                              : 'border-slate-700 bg-slate-900 text-slate-400'
                        }`}
                      >
                        {opp.trend_label}
                        {opp.saved_per_hour && opp.saved_per_hour > 0
                          ? ` +${formatCompact(Math.round(opp.saved_per_hour))}/时`
                          : opp.pv_week_wow_ratio && opp.pv_week_wow_ratio > 0
                            ? ` 周环比${opp.pv_week_wow_ratio}x`
                            : ''}
                      </span>
                    )}
                    {opp.salvation_count_7d && opp.salvation_count_7d > 0 ? (
                      <span className="rounded-full border border-emerald-500/30 bg-emerald-500/10 px-2 py-0.5 text-[10px] text-emerald-400 tabular-nums">
                        7日+{formatCompact(opp.salvation_count_7d, '人')}
                      </span>
                    ) : null}
                    {opp.retain_1day_pct && opp.retain_1day_pct > 0 ? (
                      <span className="rounded-full border border-amber-500/30 bg-amber-500/10 px-2 py-0.5 text-[10px] text-amber-400 tabular-nums">
                        次日留存 {opp.retain_1day_pct}%
                      </span>
                    ) : null}
                    {opp.with_book_ratio_pct && opp.with_book_ratio_pct > 0 && opp.with_book_ratio_pct < 60 ? (
                      <span className="rounded-full border border-rose-500/35 bg-rose-500/10 px-2 py-0.5 text-[10px] text-rose-400 tabular-nums">
                        低带书率 {opp.with_book_ratio_pct}%
                      </span>
                    ) : null}
                    {opp.save_per_post && opp.save_per_post >= 200 ? (
                      <span className="rounded-full border border-sky-500/30 bg-sky-500/10 px-2 py-0.5 text-[10px] text-sky-400 tabular-nums">
                        单帖拯救 {formatCompact(Math.round(opp.save_per_post), '人')}
                      </span>
                    ) : null}
                  </div>
                  {opp.description && (
                    <p className="text-xs text-slate-400 line-clamp-2 leading-relaxed">{opp.description}</p>
                  )}
                  <div className="flex flex-wrap items-center gap-2 text-[11px] text-slate-400 tabular-nums">
                    <span className="rounded bg-slate-900 border border-slate-800 px-2 py-0.5 text-slate-200">
                      读者需求：{opp.saved_count_text || formatCompact(opp.saved_count, '人')} · {opp.post_count_text || formatCompact(opp.post_count, '篇')}
                    </span>
                    <span className="rounded bg-slate-900 border border-slate-800 px-2 py-0.5 text-slate-300">
                      当前在榜供给：{opp.supply_count} 本
                      {opp.supply_count > 0 && opp.supply_new_book_ratio_pct !== undefined
                        ? ` · 新书占比 ${opp.supply_new_book_ratio_pct}%`
                        : ''}
                      {opp.supply_median_word_num ? ` · 中位 ${formatCompact(opp.supply_median_word_num, '字')}` : ''}
                    </span>
                    {opp.supply_veteran_dominated && (
                      <span className="rounded border border-emerald-500/35 bg-emerald-500/10 px-2 py-0.5 text-emerald-400 font-medium">
                        老书盘踞 · 适合新书切入
                      </span>
                    )}
                    {opp.keywords.map((kw) => (
                      <button
                        key={kw}
                        type="button"
                        onClick={() => onJumpToSearch('fanqie', kw)}
                        className="rounded-full border border-slate-800 bg-slate-900/70 px-2 py-0.5 text-slate-300 hover:border-[#fa6725]/50 hover:text-[#fa6725] transition cursor-pointer"
                      >
                        #{kw}
                      </button>
                    ))}
                  </div>
                  {opp.matched_books.length > 0 && (
                    <div className="flex flex-wrap items-center gap-1.5 text-[11px] text-slate-500">
                      <span>在榜相近对标：</span>
                      {opp.matched_books.map((mb, bi) => (
                        <a
                          key={`${mb.title}_${bi}`}
                          href={mb.book_url || '#'}
                          target="_blank"
                          rel="noreferrer"
                          className="rounded border border-slate-800 bg-slate-900 px-1.5 py-0.5 text-slate-300 hover:text-[#fa6725] transition"
                        >
                          《{mb.title}》({mb.board_name} #{mb.rank_num})
                        </a>
                      ))}
                    </div>
                  )}
                  {(opp.drought_sample_books || []).length > 0 && (
                    <div className="flex flex-wrap items-center gap-1.5 text-[11px] text-slate-500">
                      <span>读者原帖点名同款：</span>
                      {(opp.drought_sample_books || []).map((sb, si) => (
                        <button
                          key={`${sb}_${si}`}
                          type="button"
                          onClick={() => onJumpToSearch('fanqie', sb)}
                          className="rounded border border-sky-500/30 bg-sky-500/10 px-1.5 py-0.5 text-sky-400 hover:bg-sky-500/20 transition cursor-pointer"
                        >
                          《{sb}》
                        </button>
                      ))}
                    </div>
                  )}
                </div>

                <div className="flex flex-wrap items-center gap-2 shrink-0">
                  <button
                    type="button"
                    disabled={fusionBusyId === opp.topic_id}
                    onClick={() => void handleRunTargetedFusion(opp)}
                    title="自动匹配 2-3 本同题材在榜爆款/已拆书报告，定向融合生成 3 套解决该书荒痛点的开书方案"
                    className="inline-flex items-center gap-1.5 rounded-lg bg-[#fa6725] px-3 py-1.5 text-xs font-semibold text-white hover:opacity-90 disabled:opacity-50 transition cursor-pointer"
                  >
                    {fusionBusyId === opp.topic_id ? (
                      <Loader2 className="w-3.5 h-3.5 animate-spin" />
                    ) : (
                      <Wand2 className="w-3.5 h-3.5" />
                    )}
                    定向融书 (3套)
                  </button>
                  <button
                    type="button"
                    disabled={pitchBusyId === opp.topic_id}
                    onClick={() => void handleGeneratePitch(opp)}
                    className="inline-flex items-center gap-1.5 rounded-lg border border-[#fa6725]/40 bg-[#fa6725]/10 px-2.5 py-1.5 text-xs font-medium text-[#fa6725] hover:bg-[#fa6725]/20 disabled:opacity-50 transition cursor-pointer"
                  >
                    {pitchBusyId === opp.topic_id ? (
                      <Loader2 className="w-3.5 h-3.5 animate-spin" />
                    ) : (
                      <Sparkles className="w-3.5 h-3.5" />
                    )}
                    AI 立项包
                  </button>
                  <button
                    type="button"
                    onClick={() => {
                      const refBooks = opp.matched_books
                        .slice(0, 3)
                        .map((mb) => `《${mb.title}》(${mb.board_name}#${mb.rank_num})`)
                        .join('、');
                      const readerCited = (opp.drought_sample_books || [])
                        .slice(0, 3)
                        .map((sb) => `《${sb}》`)
                        .join('、');
                      const kwStr = opp.keywords.slice(0, 4).join(' + ');
                      const genreGuess = opp.keywords[0] || '都市脑洞';
                      handleSendToWizard({
                        title: `${opp.keywords.slice(0, 2).join('') || opp.title.slice(0, 8)}：新书企划`,
                        genre: genreGuess,
                        logline: `【书荒蓝海切口】${opp.title}\n【核心标签】${kwStr || genreGuess}（拯救书荒 ${opp.saved_count_text || formatCompact(opp.saved_count, '人')} · 当前在榜供给 ${opp.supply_count} 本）\n${opp.description ? `【读者诉求】${opp.description.slice(0, 180)}\n` : ''}${readerCited ? `【读者原帖点名同款】${readerCited}\n` : ''}${refBooks ? `【在榜参考对标】${refBooks}` : '【蓝海信号】当前暂无直接同质在榜书，适合快节奏抢占首创切口'}`,
                      });
                    }}
                    title="带着该蓝海话题需求与对标竞品，一键跳转并预填 5 步立项向导"
                    className="inline-flex items-center gap-1 rounded-lg border border-sky-500/40 bg-sky-500/10 px-2.5 py-1.5 text-xs font-medium text-sky-400 hover:bg-sky-500/20 transition cursor-pointer"
                  >
                    <Plus className="w-3 h-3" />
                    带入5步立项
                  </button>
                  <button
                    type="button"
                    onClick={() => onJumpToSearch('fanqie', opp.keywords[0] || opp.title.slice(0, 6))}
                    className="inline-flex items-center gap-1 rounded-lg border border-slate-800 bg-slate-900 px-2.5 py-1.5 text-xs text-slate-200 hover:border-slate-700 transition cursor-pointer"
                  >
                    <Search className="w-3 h-3" />
                    搜同类书
                  </button>
                </div>
              </div>
            ))
          )}
        </div>
      ) : subTab === 'arbitrage' ? (
        /* ==================== 3. CROSS-PLATFORM ARBITRAGE RADAR ==================== */
        <div className="rounded-xl border border-slate-800 bg-slate-900 p-5 space-y-3">
          {!(data?.arbitrage_opportunities || []).length ? (
            <div className="py-12 text-center text-xs text-slate-500">
              需要同时拥有「起点」与「番茄」的榜单快照才能计算跨平台套利差。点击上方「立即巡检核心榜」即可一键扫齐双平台核心榜。
            </div>
          ) : (
            (data?.arbitrage_opportunities || []).map((arb, idx) => (
              <div
                key={`${arb.trope}_${arb.direction}`}
                className="rounded-xl border border-slate-800/80 bg-slate-950/60 p-4 flex flex-wrap items-start justify-between gap-4 hover:border-slate-700 transition"
              >
                <div className="flex-1 min-w-0 space-y-2">
                  <div className="flex items-center gap-2 flex-wrap">
                    <span className="text-xs font-bold tabular-nums text-slate-500">
                      {String(idx + 1).padStart(2, '0')}
                    </span>
                    <span className="text-base font-bold text-slate-100">#{arb.trope}</span>
                    <span
                      className={`rounded-full border px-2.5 py-0.5 text-[11px] font-semibold ${
                        arb.direction === 'qidian_to_fanqie'
                          ? 'border-[#fa6725]/40 bg-[#fa6725]/15 text-[#fa6725]'
                          : 'border-violet-500/40 bg-violet-500/15 text-violet-400'
                      }`}
                    >
                      {arb.direction_label} · 套利指数 {arb.arbitrage_score}
                    </span>
                  </div>
                  <p className="text-xs text-slate-300 leading-relaxed">{arb.pitch_hint}</p>
                  <div className="flex flex-wrap items-center gap-2 text-[11px] tabular-nums">
                    <span className="rounded border border-slate-800 bg-slate-900 px-2 py-0.5 text-slate-200">
                      起点在榜：{arb.qidian_count} 本
                    </span>
                    <span className="rounded border border-slate-800 bg-slate-900 px-2 py-0.5 text-slate-200">
                      番茄在榜：{arb.fanqie_count} 本
                    </span>
                    {arb.drought_topics > 0 && (
                      <span className="rounded border border-sky-500/35 bg-sky-500/10 px-2 py-0.5 text-sky-400">
                        书荒求书：{arb.drought_topics} 话题（{formatCompact(arb.drought_saved, '人')}）
                      </span>
                    )}
                  </div>
                  {arb.source_books.length > 0 && (
                    <div className="flex flex-wrap items-center gap-1.5 text-[11px] text-slate-500">
                      <span>源平台验证爆款：</span>
                      {arb.source_books.map((sb, si) => (
                        <a
                          key={`${sb.title}_${si}`}
                          href={sb.book_url || '#'}
                          target="_blank"
                          rel="noreferrer"
                          className="rounded border border-slate-800 bg-slate-900 px-1.5 py-0.5 text-slate-300 hover:text-[#fa6725]"
                        >
                          《{sb.title}》({sb.board_name} #{sb.rank_num})
                        </a>
                      ))}
                    </div>
                  )}
                </div>
                <div className="flex flex-wrap items-center gap-2 shrink-0">
                  <button
                    type="button"
                    onClick={() => {
                      const srcBooks = arb.source_books
                        .slice(0, 3)
                        .map((sb) => `《${sb.title}》(${sb.board_name}#${sb.rank_num})`)
                        .join('、');
                      const targetPlatLabel = arb.target_platform === 'fanqie' ? '番茄快节奏' : '起点精品长篇';
                      handleSendToWizard({
                        title: `${arb.trope}：${arb.target_platform === 'fanqie' ? '开局' : '纪元'}企划`,
                        genre: arb.trope,
                        logline: `【跨平台套利方向】${arb.direction_label}（#${arb.trope} · 适配${targetPlatLabel}）\n【供需差分析】${arb.pitch_hint}\n${srcBooks ? `【源平台验证爆款】${srcBooks}` : ''}`,
                      });
                    }}
                    title="带着该跨平台套利机会与源站验证爆款，一键跳转并预填 5 步立项向导"
                    className="inline-flex items-center gap-1 rounded-lg bg-[#fa6725] px-2.5 py-1.5 text-xs font-semibold text-white hover:opacity-90 transition cursor-pointer"
                  >
                    <Plus className="w-3 h-3" />
                    带入5步立项
                  </button>
                  <button
                    type="button"
                    onClick={() => onJumpToSearch(arb.source_platform, arb.trope)}
                    className="inline-flex items-center gap-1 rounded-lg border border-slate-800 bg-slate-900 px-2.5 py-1.5 text-xs text-slate-200 hover:border-slate-700 cursor-pointer"
                  >
                    <Search className="w-3 h-3" />
                    看{arb.source_platform === 'qidian' ? '起点' : '番茄'}爆款
                  </button>
                  <button
                    type="button"
                    onClick={() => onJumpToSearch(arb.target_platform, arb.trope)}
                    className="inline-flex items-center gap-1 rounded-lg border border-[#fa6725]/40 bg-[#fa6725]/10 px-2.5 py-1.5 text-xs text-[#fa6725] hover:bg-[#fa6725]/20 cursor-pointer"
                  >
                    <Search className="w-3 h-3" />
                    查{arb.target_platform === 'fanqie' ? '番茄' : '起点'}竞争度
                  </button>
                </div>
              </div>
            ))
          )}
        </div>
      ) : subTab === 'watchlist' ? (
        /* ==================== 4. COMPETITOR DARK-HORSE WATCHLIST ==================== */
        <div className="rounded-xl border border-slate-800 bg-slate-900 p-5 space-y-4">
          <div className="flex flex-wrap items-center justify-between gap-3 pb-3 border-b border-slate-800">
            <div className="text-xs text-slate-400">
              将冲榜黑马或对标竞品加入监控池后，系统每次定时巡检或手动刷新都会追踪排名变化、最新章与在读数，跃升 ≥3 名或杀入 Top 5 自动预警。
            </div>
            <button
              type="button"
              disabled={watchRefreshing || watchlist.length === 0}
              onClick={() => void handleRefreshWatchlist()}
              className="inline-flex items-center gap-1.5 rounded-lg bg-[#fa6725] px-3 py-1.5 text-xs font-semibold text-white hover:opacity-90 disabled:opacity-50 cursor-pointer shrink-0"
            >
              {watchRefreshing ? <Loader2 className="w-3.5 h-3.5 animate-spin" /> : <RefreshCw className="w-3.5 h-3.5" />}
              刷新监控排名与最新章
            </button>
          </div>

          {/* Manual quick add bar */}
          <form
            onSubmit={(e) => {
              e.preventDefault();
              if (!addWatchTitle.trim()) return;
              void handleAddWatch({
                platform: addWatchPlatform,
                title: addWatchTitle.trim(),
                author: addWatchAuthor.trim(),
              }).then(() => {
                setAddWatchTitle('');
                setAddWatchAuthor('');
              });
            }}
            className="flex flex-wrap items-center gap-2 rounded-xl border border-slate-800 bg-slate-950/60 p-3 text-xs"
          >
            <select
              value={addWatchPlatform}
              onChange={(e) => setAddWatchPlatform(e.target.value as 'fanqie' | 'qidian')}
              className="rounded-lg border border-slate-800 bg-slate-900 px-2.5 py-1.5 text-slate-200"
            >
              <option value="fanqie">番茄</option>
              <option value="qidian">起点</option>
            </select>
            <input
              type="text"
              value={addWatchTitle}
              onChange={(e) => setAddWatchTitle(e.target.value)}
              placeholder="手动输入要监控的竞品书名..."
              className="flex-1 min-w-44 rounded-lg border border-slate-800 bg-slate-900 px-3 py-1.5 text-slate-100 placeholder:text-slate-500"
            />
            <input
              type="text"
              value={addWatchAuthor}
              onChange={(e) => setAddWatchAuthor(e.target.value)}
              placeholder="作者（可选）"
              className="w-36 rounded-lg border border-slate-800 bg-slate-900 px-3 py-1.5 text-slate-100 placeholder:text-slate-500"
            />
            <button
              type="submit"
              disabled={addWatchBusy || !addWatchTitle.trim()}
              className="inline-flex items-center gap-1 rounded-lg bg-slate-100 px-3 py-1.5 font-semibold text-slate-950 hover:opacity-90 disabled:opacity-50 cursor-pointer"
            >
              <Plus className="w-3.5 h-3.5" />
              加入监控
            </button>
          </form>

          {watchlist.length === 0 ? (
            <div className="py-12 text-center text-xs text-slate-500">
              监控池暂无竞品。你可以在实时榜单卡片点击「追更监控」，或在「多榜霸榜书 / 冲榜黑马」中一键加入。
            </div>
          ) : (
            <div className="space-y-2.5">
              {watchlist.map((w) => (
                <div
                  key={w.id}
                  className={`rounded-xl border p-4 flex flex-wrap items-start justify-between gap-4 transition ${
                    w.alert_level === 'surge'
                      ? 'border-rose-500/45 bg-rose-500/5'
                      : w.alert_level === 'new_milestone'
                        ? 'border-amber-500/40 bg-amber-500/5'
                        : 'border-slate-800/80 bg-slate-950/60'
                  }`}
                >
                  <div className="flex items-start gap-3 flex-1 min-w-0">
                    {w.cover_url ? (
                      <img
                        src={w.cover_url}
                        alt={w.title}
                        className="w-11 h-15 rounded object-cover border border-slate-800 shrink-0"
                      />
                    ) : null}
                    <div className="flex-1 min-w-0 space-y-1.5">
                      <div className="flex items-center gap-2 flex-wrap">
                        <span className="text-[15px] font-semibold text-slate-100">{w.title}</span>
                        <span className="rounded border border-slate-800 bg-slate-900 px-1.5 py-0.5 text-[10px] text-slate-400">
                          {w.platform === 'qidian' ? '起点' : '番茄'}
                        </span>
                        {w.latest_rank > 0 && (
                          <span className="rounded border border-[#fa6725]/35 bg-[#fa6725]/10 px-2 py-0.5 text-[11px] font-semibold text-[#fa6725] tabular-nums">
                            当前 #{w.latest_rank}（最佳 #{w.best_rank || w.latest_rank}）
                          </span>
                        )}
                        {w.alert_message && (
                          <span className="inline-flex items-center gap-1 rounded-full border border-rose-500/40 bg-rose-500/15 px-2 py-0.5 text-[11px] font-medium text-rose-400">
                            <Bell className="w-3 h-3" />
                            {w.alert_message}
                          </span>
                        )}
                      </div>
                      <div className="text-xs text-slate-400 flex flex-wrap items-center gap-x-2 gap-y-0.5">
                        <span>{w.author || '未知作者'}</span>
                        {w.board_name && <span>· {w.board_name}</span>}
                        {w.latest_stats && <span>· {w.latest_stats}</span>}
                        {w.latest_chapter && <span className="text-sky-400">· 最新：{w.latest_chapter}</span>}
                      </div>
                      {w.history && w.history.length > 0 && (
                        <div className="flex flex-wrap items-center gap-2 pt-0.5">
                          <WatchRankSparkline history={w.history} />
                          <div className="flex flex-wrap items-center gap-1.5 text-[10px] text-slate-500 tabular-nums">
                            <span>轨迹：</span>
                            {w.history.slice(-6).map((h, hi) => (
                              <span key={`${h.recorded_at}_${hi}`} className="rounded bg-slate-900 border border-slate-800 px-1.5 py-0.5">
                                {h.recorded_at.slice(5, 16)} {h.rank > 0 ? `#${h.rank}` : '跟踪中'}
                              </span>
                            ))}
                          </div>
                        </div>
                      )}
                    </div>
                  </div>
                  <div className="flex flex-wrap items-center gap-1.5 shrink-0">
                    <button
                      type="button"
                      disabled={deconWatchBusyId === w.id}
                      onClick={() => void handleDeconstructWatch(w)}
                      title="若已拆过则自动续拆后续 10 章，否则一键 AI 拆前 10 章"
                      className="inline-flex items-center gap-1 rounded-lg bg-[#fa6725] px-2.5 py-1 text-xs font-semibold text-white hover:opacity-90 disabled:opacity-50 transition cursor-pointer"
                    >
                      {deconWatchBusyId === w.id ? (
                        <Loader2 className="w-3 h-3 animate-spin" />
                      ) : (
                        <Sparkles className="w-3 h-3" />
                      )}
                      AI 拆10章/续拆
                    </button>
                    {w.book_url && (
                      <a
                        href={w.book_url}
                        target="_blank"
                        rel="noreferrer"
                        className="inline-flex items-center gap-1 rounded-lg border border-slate-800 bg-slate-900 px-2.5 py-1 text-xs text-slate-300 hover:text-[#fa6725]"
                      >
                        <ExternalLink className="w-3 h-3" />
                        原书页
                      </a>
                    )}
                    <button
                      type="button"
                      onClick={async () => {
                        await trendsApi.removeCompetitorWatch(w.id);
                        await loadWatchlist();
                        await loadOverview(true);
                      }}
                      className="p-1.5 text-slate-500 hover:text-rose-400 cursor-pointer"
                      title="移出监控池"
                    >
                      <Trash2 className="w-3.5 h-3.5" />
                    </button>
                  </div>
                </div>
              ))}
            </div>
          )}
        </div>
      ) : subTab === 'poison' ? (
        /* ==================== 5. DROUGHT POISON RULES -> WRITING & REVIEW INJECTION ==================== */
        <div className="rounded-xl border border-slate-800 bg-slate-900 p-5 space-y-4">
          <div className="flex flex-wrap items-center justify-between gap-3 pb-3 border-b border-slate-800">
            <div className="space-y-0.5">
              <div className="text-sm font-semibold text-slate-100">书荒高频毒点避坑红线 → 一键注入项目设定集与审稿规则</div>
              <div className="text-xs text-slate-400">
                注入后会写入项目设定集（`world_bible`）并注册为常驻红线规则，正文生成与多智能体审稿会自动强制拦截所选雷点。
              </div>
            </div>
            <div className="flex flex-wrap items-center gap-2">
              <select
                value={selectedProjectId || ''}
                onChange={(e) => setSelectedProjectId(Number(e.target.value))}
                className="rounded-lg border border-slate-800 bg-slate-950 px-3 py-1.5 text-xs text-slate-200 min-w-44"
              >
                {projects.length === 0 ? (
                  <option value="">暂无新书项目</option>
                ) : (
                  projects.map((p) => (
                    <option key={p.id} value={p.id}>
                      目标项目：《{p.title}》
                    </option>
                  ))
                )}
              </select>
              <button
                type="button"
                disabled={injectingRules || !selectedProjectId || selectedRuleIds.length === 0}
                onClick={() => void handleInjectPoisonRules()}
                className="inline-flex items-center gap-1.5 rounded-lg bg-[#fa6725] px-3.5 py-1.5 text-xs font-semibold text-white hover:opacity-90 disabled:opacity-50 cursor-pointer"
              >
                {injectingRules ? <Loader2 className="w-3.5 h-3.5 animate-spin" /> : <ShieldAlert className="w-3.5 h-3.5" />}
                注入选中红线 ({selectedRuleIds.length} 条)
              </button>
            </div>
          </div>

          <div className="grid grid-cols-1 md:grid-cols-2 gap-3">
            {(data?.poison_rules || []).map((r) => {
              const checked = selectedRuleIds.includes(r.id);
              return (
                <label
                  key={r.id}
                  className={`rounded-xl border p-3.5 space-y-2 cursor-pointer transition ${
                    checked
                      ? 'border-[#fa6725]/55 bg-[#fa6725]/5'
                      : 'border-slate-800/80 bg-slate-950/60 hover:border-slate-700'
                  }`}
                >
                  <div className="flex items-start justify-between gap-2">
                    <div className="flex items-center gap-2">
                      <input
                        type="checkbox"
                        checked={checked}
                        onChange={() =>
                          setSelectedRuleIds((prev) =>
                            prev.includes(r.id) ? prev.filter((id) => id !== r.id) : [...prev, r.id]
                          )
                        }
                        className="accent-[#fa6725] w-3.5 h-3.5 rounded cursor-pointer"
                      />
                      <span className="text-xs font-semibold text-slate-100">{r.label}</span>
                    </div>
                    <span className="rounded-full border border-slate-800 bg-slate-900 px-2 py-0.5 text-[10px] text-slate-400 tabular-nums shrink-0">
                      命中 {r.matched_count} 条书荒{r.saved_sum > 0 ? ` · ${formatCompact(r.saved_sum, '人')}` : ''}
                    </span>
                  </div>
                  <p className="text-xs text-slate-300 leading-relaxed pl-5">{r.rule}</p>
                  {r.sample_topics.length > 0 && (
                    <div className="text-[11px] text-slate-500 pl-5 truncate">
                      关联求书：{r.sample_topics.map((t) => `「${t.title.slice(0, 18)}」`).join(' ')}
                    </div>
                  )}
                </label>
              );
            })}
          </div>
        </div>
      ) : subTab === 'scorer' ? (
        /* ==================== 6. TITLE / SYNOPSIS / GOLDEN-3 BENCHMARK SCORER ==================== */
        <div className="rounded-xl border border-slate-800 bg-slate-900 p-5 space-y-4">
          <div className="grid grid-cols-1 lg:grid-cols-2 gap-5">
            {/* Input Form */}
            <div className="space-y-3">
              <div className="flex items-center justify-between gap-2">
                <span className="text-sm font-semibold text-slate-100">待开书素材输入</span>
                <div className="inline-flex rounded-lg border border-slate-800 bg-slate-950 p-0.5 text-xs">
                  {(['fanqie', 'qidian'] as const).map((p) => (
                    <button
                      key={p}
                      type="button"
                      onClick={() => setScorePlatform(p)}
                      className={`rounded-md px-2.5 py-1 cursor-pointer ${
                        scorePlatform === p ? 'bg-[#fa6725] text-white font-semibold' : 'text-slate-400 hover:text-slate-100'
                      }`}
                    >
                      对标{p === 'fanqie' ? '番茄' : '起点'}
                    </button>
                  ))}
                </div>
              </div>
              <div className="grid grid-cols-3 gap-2">
                <input
                  type="text"
                  value={scoreTitle}
                  onChange={(e) => setScoreTitle(e.target.value)}
                  placeholder="拟定书名（例：末世囤货：开局觉醒百倍空间）"
                  className="col-span-2 rounded-lg border border-slate-800 bg-slate-950 px-3 py-2 text-xs text-slate-100 placeholder:text-slate-500"
                />
                <input
                  type="text"
                  value={scoreGenre}
                  onChange={(e) => setScoreGenre(e.target.value)}
                  placeholder="题材标签（可选）"
                  className="rounded-lg border border-slate-800 bg-slate-950 px-3 py-2 text-xs text-slate-100 placeholder:text-slate-500"
                />
              </div>
              <textarea
                rows={4}
                value={scoreSynopsis}
                onChange={(e) => setScoreSynopsis(e.target.value)}
                placeholder="粘贴拟定简介（用于测算卖点密度、书荒需求命中度与毒点预警）..."
                className="w-full rounded-lg border border-slate-800 bg-slate-950 px-3 py-2 text-xs text-slate-100 placeholder:text-slate-500 resize-y"
              />
              <textarea
                rows={5}
                value={scoreOpening}
                onChange={(e) => setScoreOpening(e.target.value)}
                placeholder="可选：粘贴前 1–3 章开篇草稿（自动测算手机端短段占比、对话占比与前 500 字冲突密度）..."
                className="w-full rounded-lg border border-slate-800 bg-slate-950 px-3 py-2 text-xs text-slate-100 placeholder:text-slate-500 resize-y"
              />
              <div className="flex flex-wrap items-center gap-2">
                <button
                  type="button"
                  disabled={scoringMode !== null}
                  onClick={() => void handleRunScorer(false)}
                  className="inline-flex items-center gap-1.5 rounded-lg border border-slate-700 bg-slate-950 px-3.5 py-2 text-xs font-medium text-slate-100 hover:border-slate-600 disabled:opacity-50 cursor-pointer"
                >
                  {scoringMode === 'fast' ? <Loader2 className="w-3.5 h-3.5 animate-spin" /> : <Gauge className="w-3.5 h-3.5 text-[#fa6725]" />}
                  零 Token 极速对标打分
                </button>
                <button
                  type="button"
                  disabled={scoringMode !== null}
                  onClick={() => void handleRunScorer(true)}
                  className="inline-flex items-center gap-1.5 rounded-lg bg-[#fa6725] px-3.5 py-2 text-xs font-semibold text-white hover:opacity-90 disabled:opacity-50 cursor-pointer"
                >
                  {scoringMode === 'llm' ? <Loader2 className="w-3.5 h-3.5 animate-spin" /> : <Sparkles className="w-3.5 h-3.5" />}
                  AI 主编深度诊断 + 改写书名简介
                </button>
              </div>
            </div>

            {/* Score Result */}
            <div className="rounded-xl border border-slate-800/80 bg-slate-950/60 p-4 space-y-3">
              {scoreHistory.length > 0 && (
                <div className="pb-2 border-b border-slate-800/80">
                  <AiHistoryBar
                    compact
                    label="对标历史"
                    items={scoreHistory}
                    activeId={activeScoreHistId}
                    onSelect={(item) => {
                      try {
                        setActiveScoreHistId(item.id);
                        setScoreResult(JSON.parse(item.content) as BenchmarkScoreResult);
                      } catch {}
                    }}
                    onDelete={async (item) => {
                      try {
                        await aiHistoryApi.remove(item.id);
                        const next = scoreHistory.filter((x) => x.id !== item.id);
                        setScoreHistory(next);
                        if (activeScoreHistId === item.id) {
                          if (next.length > 0) {
                            setActiveScoreHistId(next[0].id);
                            setScoreResult(JSON.parse(next[0].content) as BenchmarkScoreResult);
                          } else {
                            setActiveScoreHistId(null);
                            setScoreResult(null);
                          }
                        }
                      } catch {}
                    }}
                  />
                </div>
              )}
              {!scoreResult ? (
                <div className="h-full min-h-60 flex flex-col items-center justify-center text-center text-xs text-slate-500 px-6 gap-2">
                  <Gauge className="w-7 h-7 text-slate-600" />
                  <div>输入拟定书名、简介或黄金三章草稿，系统将即时对标本地已扫全部在榜头部作品与书荒痛点给出四维商业评分与防撞车检测。</div>
                </div>
              ) : (
                <>
                  <div className="flex items-center justify-between gap-3 pb-3 border-b border-slate-800">
                    <div>
                      <div className="text-xs text-slate-400">
                        综合商业对标分（对标样本 {scoreResult.benchmark_sample_size} 本在榜书）
                      </div>
                      <div className="text-3xl font-extrabold text-[#fa6725] tabular-nums mt-0.5">
                        {scoreResult.total_score}
                        <span className="text-xs font-normal text-slate-500 ml-1">/ 100</span>
                      </div>
                    </div>
                    <div className="grid grid-cols-2 gap-x-4 gap-y-1 text-xs tabular-nums">
                      <span className="text-slate-400">书名吸睛：<strong className="text-slate-100">{scoreResult.dimensions.title_hook}</strong></span>
                      <span className="text-slate-400">卖点契合：<strong className="text-slate-100">{scoreResult.dimensions.market_demand}</strong></span>
                      <span className="text-slate-400">防撞车度：<strong className="text-slate-100">{scoreResult.dimensions.differentiation}</strong></span>
                      <span className="text-slate-400">钩子节奏：<strong className="text-slate-100">{scoreResult.dimensions.pacing_and_hook}</strong></span>
                    </div>
                  </div>

                  {scoreResult.hit_tropes.length > 0 && (
                    <div className="flex flex-wrap items-center gap-1.5 text-[11px]">
                      <span className="text-slate-500">命中热词：</span>
                      {scoreResult.hit_tropes.map((tr) => (
                        <span
                          key={tr}
                          className={`rounded-full px-2 py-0.5 border ${
                            scoreResult.drought_matched_tropes.includes(tr)
                              ? 'border-sky-500/40 bg-sky-500/15 text-sky-400'
                              : 'border-slate-800 bg-slate-900 text-slate-300'
                          }`}
                        >
                          #{tr}{scoreResult.drought_matched_tropes.includes(tr) ? ' (书荒高热)' : ''}
                        </span>
                      ))}
                    </div>
                  )}

                  {scoreResult.triggered_poisons.length > 0 && (
                    <div className="rounded-lg border border-rose-500/35 bg-rose-500/10 p-3 space-y-1.5">
                      <div className="inline-flex items-center gap-1.5 text-xs font-semibold text-rose-400">
                        <AlertTriangle className="w-3.5 h-3.5" />
                        检测到 {scoreResult.triggered_poisons.length} 处读者毒点风险
                      </div>
                      {scoreResult.triggered_poisons.map((p, pi) => (
                        <div key={pi} className="text-[11px] text-rose-300">
                          • <strong>{p.rule}</strong>（触发词：{p.hits}）— {p.advice}
                        </div>
                      ))}
                    </div>
                  )}

                  <div className="space-y-1">
                    <div className="text-xs font-semibold text-slate-200">可执行优化建议</div>
                    {scoreResult.suggestions.map((s, si) => (
                      <div key={si} className="text-xs text-slate-300 flex items-start gap-1.5">
                        <Check className="w-3.5 h-3.5 text-emerald-400 shrink-0 mt-0.5" />
                        <span>{s}</span>
                      </div>
                    ))}
                  </div>

                  {scoreResult.similar_books.length > 0 && (
                    <div className="space-y-1 pt-1">
                      <div className="text-xs font-semibold text-slate-200">在榜相近竞品（防撞车参考）</div>
                      <div className="flex flex-wrap gap-1.5">
                        {scoreResult.similar_books.map((sb, bi) => (
                          <a
                            key={`${sb.title}_${bi}`}
                            href={sb.book_url || '#'}
                            target="_blank"
                            rel="noreferrer"
                            className="rounded border border-slate-800 bg-slate-900 px-2 py-1 text-[11px] text-slate-300 hover:text-[#fa6725]"
                          >
                            《{sb.title}》({sb.board_name} #{sb.rank_num} · 重合 {sb.similarity_pct}%)
                          </a>
                        ))}
                      </div>
                    </div>
                  )}

                  {scoreResult.ai_review_md && (
                    <div className="rounded-lg border border-[#fa6725]/35 bg-slate-900 p-3.5 mt-2">
                      <MarkdownViewer content={scoreResult.ai_review_md} />
                    </div>
                  )}
                </>
              )}
            </div>
          </div>
        </div>
      ) : subTab === 'consensus' ? (
        <div className="rounded-xl border border-slate-800 bg-slate-900 p-5 space-y-3">
          {!data?.consensus_books.length ? (
            <div className="py-12 text-center text-xs text-slate-500">
              尚未检测到跨榜重复上榜书。多扫描 2 个以上榜单（如番茄APP推荐榜 + 黑马榜 + 热搜榜，或起点月票榜 + 畅销榜）后将自动聚合出多榜霸榜书。
            </div>
          ) : (
            data.consensus_books.map((b, idx) => (
              <div
                key={`${b.platform}_${b.book_id || b.title}`}
                className="rounded-xl border border-slate-800/80 bg-slate-950/60 p-4 flex items-start gap-4 hover:border-slate-700 transition"
              >
                <div className="w-7 pt-1 text-center text-sm font-bold tabular-nums text-[#fa6725] shrink-0">
                  {String(idx + 1).padStart(2, '0')}
                </div>
                {b.cover_url ? (
                  <img
                    src={b.cover_url}
                    alt={b.title}
                    className="w-12 h-16 rounded object-cover border border-slate-800 shrink-0"
                  />
                ) : null}
                <div className="flex-1 min-w-0 space-y-1.5">
                  <div className="flex items-center gap-2 flex-wrap">
                    <span className="text-[15px] font-semibold text-slate-100">{b.title}</span>
                    {b.book_url && (
                      <a
                        href={b.book_url}
                        target="_blank"
                        rel="noreferrer"
                        className="text-slate-400 hover:text-[#fa6725]"
                        title="跳转原书页"
                      >
                        <ExternalLink className="w-3.5 h-3.5" />
                      </a>
                    )}
                    <span className="rounded-full border border-[#fa6725]/40 bg-[#fa6725]/15 px-2 py-0.5 text-[10px] font-semibold text-[#fa6725]">
                      横跨 {b.board_count} 榜 · 最高 #{b.best_rank}
                    </span>
                    {b.is_new_book && (
                      <span className="rounded border border-emerald-500/35 bg-emerald-500/10 px-1.5 py-0.5 text-[10px] text-emerald-400">
                        ≤30万字新书
                      </span>
                    )}
                    {b.author_level && (
                      <span className="rounded border border-amber-500/35 bg-amber-500/10 px-1.5 py-0.5 text-[10px] text-amber-400">
                        {b.author_level}
                      </span>
                    )}
                    {b.is_stalled && (
                      <span className="rounded border border-rose-500/35 bg-rose-500/10 px-1.5 py-0.5 text-[10px] text-rose-400">
                        已停更≥30天
                      </span>
                    )}
                    {b.chapters_analyzed > 0 && (
                      <span className="rounded border border-emerald-500/35 bg-emerald-500/10 px-1.5 py-0.5 text-[10px] text-emerald-400">
                        已拆 {b.chapters_analyzed} 章
                      </span>
                    )}
                  </div>
                  <div className="text-xs text-slate-400 tabular-nums">
                    {b.author || '未知作者'} {b.category ? `· ${b.category}` : ''}{' '}
                    {b.word_num ? `· ${formatCompact(b.word_num, '字')}` : ''}
                    {b.avg_chapter_words ? `（章均${b.avg_chapter_words}字）` : ''}
                    {b.read_num ? ` · 在读 ${formatCompact(b.read_num)}` : ''}
                    {b.ticket_num ? ` · 月票 ${formatCompact(b.ticket_num)}` : ''}
                    {b.score_num ? ` · ${b.score_num}分` : ''}
                    {!b.word_num && !b.read_num && b.stats_text ? ` · ${b.stats_text}` : ''}
                  </div>
                  <div className="flex flex-wrap items-center gap-1.5 pt-0.5">
                    {b.boards.map((bd) => (
                      <span
                        key={`${bd.name}_${bd.rank}`}
                        className="inline-flex items-center gap-1 rounded border border-slate-800 bg-slate-900 px-2 py-0.5 text-[11px] text-slate-300"
                      >
                        <Layers className="w-3 h-3 text-slate-500" />
                        {bd.name} <strong className="text-[#fa6725] tabular-nums">#{bd.rank}</strong>
                      </span>
                    ))}
                  </div>
                </div>
                <button
                  type="button"
                  onClick={() =>
                    void handleAddWatch({
                      platform: b.platform,
                      title: b.title,
                      book_id: b.book_id,
                      book_url: b.book_url,
                      author: b.author,
                      category: b.category,
                      cover_url: b.cover_url,
                      board_name: b.boards[0]?.name || '',
                      rank_num: b.best_rank,
                      stats_text: b.stats_text,
                    })
                  }
                  className="inline-flex items-center gap-1 rounded-lg border border-slate-800 bg-slate-900 px-2.5 py-1.5 text-xs text-slate-200 hover:border-[#fa6725]/60 hover:text-[#fa6725] transition cursor-pointer shrink-0"
                >
                  <Eye className="w-3.5 h-3.5" />
                  追更监控
                </button>
              </div>
            ))
          )}
        </div>
      ) : subTab === 'movers' ? (
        <div className="rounded-xl border border-slate-800 bg-slate-900 p-5 space-y-3">
          {!data?.rising_movers.length ? (
            <div className="py-12 text-center text-xs text-slate-500">
              同一榜单累计 ≥2 次不同时间扫榜快照后，系统会自动对比两次排名，揪出飙升黑马与新上榜潜力书。
            </div>
          ) : (
            data.rising_movers.map((m, i) => (
              <div
                key={`${m.board_name}_${m.book_id || m.title}_${i}`}
                className="rounded-xl border border-slate-800/80 bg-slate-950/60 p-3.5 flex flex-wrap items-center justify-between gap-3"
              >
                <div className="flex items-center gap-3 min-w-0">
                  <span
                    className={`rounded-lg px-2 py-1 text-xs font-bold tabular-nums shrink-0 ${
                      m.move_type === 'riser'
                        ? 'bg-emerald-500/15 text-emerald-400 border border-emerald-500/35'
                        : 'bg-sky-500/15 text-sky-400 border border-sky-500/35'
                    }`}
                  >
                    {m.move_type === 'riser' ? `↑ +${m.rank_delta}` : 'NEW'}
                  </span>
                  <div className="min-w-0">
                    <div className="flex items-center gap-2 flex-wrap">
                      <span className="text-sm font-semibold text-slate-100 truncate">{m.title}</span>
                      {m.book_url && (
                        <a href={m.book_url} target="_blank" rel="noreferrer" className="text-slate-400 hover:text-[#fa6725]">
                          <ExternalLink className="w-3 h-3" />
                        </a>
                      )}
                      {m.is_new_book && (
                        <span className="rounded border border-emerald-500/35 bg-emerald-500/10 px-1.5 py-0.2 text-[10px] text-emerald-400">
                          新书
                        </span>
                      )}
                      {m.score_num ? (
                        <span className="rounded border border-slate-700 bg-slate-900 px-1.5 py-0.2 text-[10px] text-slate-300 tabular-nums">
                          {m.score_num}分
                        </span>
                      ) : null}
                    </div>
                    <div className="text-[11px] text-slate-400 tabular-nums">
                      {m.board_name} · 当前第 <strong className="text-slate-200">#{m.current_rank}</strong>
                      {m.previous_rank ? `（上次 #${m.previous_rank}）` : '（首次上榜）'} · {m.author || '未知作者'}
                      {m.word_num ? ` · ${formatCompact(m.word_num, '字')}` : ''}
                      {m.read_num ? ` · 在读 ${formatCompact(m.read_num)}` : ''}
                      {m.ticket_num ? ` · 月票 ${formatCompact(m.ticket_num)}` : ''}
                    </div>
                  </div>
                </div>
                <div className="flex items-center gap-2 shrink-0">
                  <span className="text-[11px] text-slate-500 tabular-nums">
                    对比 {m.prev_fetched_at.slice(5, 16)} → {m.cur_fetched_at.slice(5, 16)}
                  </span>
                  <button
                    type="button"
                    onClick={() =>
                      void handleAddWatch({
                        platform: m.platform,
                        title: m.title,
                        book_id: m.book_id,
                        book_url: m.book_url,
                        author: m.author,
                        category: m.category,
                        cover_url: m.cover_url,
                        board_name: m.board_name,
                        rank_num: m.current_rank,
                        stats_text: m.stats_text,
                      })
                    }
                    className="inline-flex items-center gap-1 rounded-lg border border-slate-800 bg-slate-900 px-2 py-1 text-[11px] text-slate-200 hover:border-[#fa6725]/60 hover:text-[#fa6725] transition cursor-pointer"
                  >
                    <Eye className="w-3 h-3" />
                    监控
                  </button>
                </div>
              </div>
            ))
          )}
        </div>
      ) : (
        <div className="space-y-4">
          {/* 1. Tag / Trope Co-occurrence Matrix */}
          <div className="rounded-xl border border-slate-800 bg-slate-900 p-5 space-y-3">
            <div className="flex flex-wrap items-center justify-between gap-2">
              <div className="flex items-center gap-2 text-sm font-semibold text-slate-100">
                <Sparkles className="w-4 h-4 text-[#fa6725]" />
                高频标签 / 卖点二元共现矩阵（点击直搜组合切口）
              </div>
              <span className="text-[11px] text-slate-500">
                自动融合榜单多标签 + 标题卖点 + 简介高频词，识别可复用的双卖点黄金配方
              </span>
            </div>
            {!(data?.trope_combos || []).length ? (
              <div className="py-6 text-center text-xs text-slate-500">
                暂无足够多榜样本生成标签共现矩阵，点击上方「立即巡检核心榜」后自动计算。
              </div>
            ) : (
              <div className="grid grid-cols-1 sm:grid-cols-2 lg:grid-cols-3 gap-2.5">
                {(data?.trope_combos || []).map((cb) => (
                  <button
                    key={cb.label}
                    type="button"
                    onClick={() => onJumpToSearch(platform === 'qidian' ? 'qidian' : 'fanqie', cb.pair.join(' '))}
                    title={`代表书：${cb.sample_books.join('、')}`}
                    className="text-left rounded-lg border border-slate-800/80 bg-slate-950/70 p-3 space-y-1.5 hover:border-[#fa6725]/60 transition cursor-pointer"
                  >
                    <div className="flex items-center justify-between gap-2">
                      <span className="text-xs font-bold text-slate-100 truncate">{cb.label}</span>
                      <span className="rounded-full bg-[#fa6725]/15 border border-[#fa6725]/35 px-1.5 py-0.2 text-[10px] font-semibold text-[#fa6725] tabular-nums shrink-0">
                        {cb.count}本 ({cb.share_pct}%)
                      </span>
                    </div>
                    <div className="flex flex-wrap items-center gap-1.5 text-[10px] text-slate-400 tabular-nums">
                      <span
                        className={
                          cb.new_book_ratio_pct >= 35
                            ? 'text-emerald-400 font-medium'
                            : 'text-slate-400'
                        }
                      >
                        新书 {cb.new_book_ratio_pct}%
                      </span>
                      {cb.avg_read_num > 0 && <span>· 均在读 {formatCompact(cb.avg_read_num)}</span>}
                      {cb.avg_score > 0 && <span>· 均分 {cb.avg_score}</span>}
                      {cb.median_word_num > 0 && <span>· 中位 {formatCompact(cb.median_word_num, '字')}</span>}
                    </div>
                    {cb.sample_books.length > 0 && (
                      <div className="text-[10px] text-slate-500 truncate">
                        例：{cb.sample_books.slice(0, 2).map((s) => `《${s}》`).join(' ')}
                      </div>
                    )}
                  </button>
                ))}
              </div>
            )}
          </div>

          <div className="grid grid-cols-1 md:grid-cols-2 gap-4">
            {/* 2. Category Health & Rookie Friendliness */}
            <div className="rounded-xl border border-slate-800 bg-slate-900 p-5 space-y-3">
              <div className="flex items-center justify-between gap-2">
                <div className="flex items-center gap-2 text-sm font-semibold text-slate-100">
                  <TrendingUp className="w-4 h-4 text-sky-400" />
                  赛道健康度 & 新书突围度
                </div>
                <span className="text-[10px] text-slate-500">≤30万字占比 · 中位字数 · 在读 · ≥9.0分</span>
              </div>
              <div className="space-y-2.5">
                {(data?.category_health || data?.hot_categories || []).map((c) => {
                  const badgeCls =
                    c.entry_signal === 'rookie_friendly'
                      ? 'border-emerald-500/35 bg-emerald-500/10 text-emerald-400'
                      : c.entry_signal === 'veteran_heavy'
                        ? 'border-amber-500/35 bg-amber-500/10 text-amber-400'
                        : 'border-slate-700 bg-slate-950 text-slate-400';
                  return (
                    <button
                      key={c.category}
                      type="button"
                      onClick={() => onJumpToSearch(platform === 'qidian' ? 'qidian' : 'fanqie', c.category)}
                      title={`点击搜索「${c.category}」赛道在榜作品`}
                      className="w-full text-left rounded-lg border border-transparent hover:border-slate-800 hover:bg-slate-950/70 px-2 py-1.5 -mx-2 space-y-1 transition cursor-pointer group"
                    >
                      <div className="flex items-center justify-between gap-2 text-xs">
                        <div className="flex items-center gap-1.5 min-w-0">
                          <span className="text-slate-200 font-medium truncate group-hover:text-[#fa6725] transition">
                            {c.category}
                          </span>
                          {c.entry_label && (
                            <span className={`rounded border px-1.5 py-0.2 text-[10px] shrink-0 ${badgeCls}`}>
                              {c.entry_label}
                            </span>
                          )}
                        </div>
                        <span className="inline-flex items-center gap-1 text-slate-400 tabular-nums shrink-0">
                          {c.count} 本 · {c.share_pct}%
                          <ArrowUpRight className="w-3 h-3 text-slate-500 group-hover:text-[#fa6725] transition" />
                        </span>
                      </div>
                      <div className="h-1.5 rounded-full bg-slate-950 overflow-hidden">
                        <div
                          className="h-full rounded-full bg-[#fa6725]"
                          style={{ width: `${Math.min(100, Math.max(6, c.share_pct * 2.5))}%` }}
                        />
                      </div>
                      <div className="flex flex-wrap items-center gap-2 text-[10px] text-slate-500 tabular-nums">
                        <span>新书占比 {c.new_book_ratio_pct ?? 0}%</span>
                        {c.median_word_num ? <span>· 中位 {formatCompact(c.median_word_num, '字')}</span> : null}
                        {c.avg_chapter_words ? <span>· 章均 {c.avg_chapter_words}字</span> : null}
                        {c.median_read_num ? <span>· 在读 {formatCompact(c.median_read_num)}</span> : null}
                        {c.median_ticket_num ? <span>· 月票 {formatCompact(c.median_ticket_num)}</span> : null}
                        {c.high_score_ratio_pct ? <span>· ≥9分 {c.high_score_ratio_pct}%</span> : null}
                        {c.completed_ratio_pct ? <span>· 完结 {c.completed_ratio_pct}%</span> : null}
                        {c.stalled_ratio_pct ? <span className="text-amber-400">· 停更 {c.stalled_ratio_pct}%</span> : null}
                      </div>
                    </button>
                  );
                })}
              </div>
            </div>

            {/* 3. Single Trope Word Cloud */}
            <div className="rounded-xl border border-slate-800 bg-slate-900 p-5 space-y-3">
              <div className="flex items-center gap-2 text-sm font-semibold text-slate-100">
                <Flame className="w-4 h-4 text-[#fa6725]" />
                在榜高频卖点 / 题材钩子 Top 24
              </div>
              <div className="flex flex-wrap gap-2">
                {(data?.hot_tropes || []).map((tr) => (
                  <button
                    key={tr.trope}
                    type="button"
                    onClick={() => onJumpToSearch(platform === 'qidian' ? 'qidian' : 'fanqie', tr.trope)}
                    title={`代表书：${tr.sample_books.join('、')}`}
                    className="inline-flex items-center gap-1.5 rounded-lg border border-slate-800 bg-slate-950 px-2.5 py-1.5 text-xs text-slate-200 hover:border-[#fa6725]/60 hover:text-[#fa6725] transition cursor-pointer"
                  >
                    <span className="font-medium">{tr.trope}</span>
                    <span className="text-[10px] text-slate-500 tabular-nums">
                      {tr.count}本 ({tr.share_pct}%)
                    </span>
                    <ArrowUpRight className="w-3 h-3 text-slate-500" />
                  </button>
                ))}
              </div>
            </div>
          </div>
        </div>
      )}

      {/* Targeted Drought + Top-Books Fusion Modal */}
      {fusionModal && (
        <ModalShell
          open={Boolean(fusionModal)}
          onClose={() => setFusionModal(null)}
          title={`书荒定向融书方案 · ${fusionModal.topic_title}`}
          subtitle={`融合爆款样本：${fusionModal.source_books.join(' + ') || '蓝海首创'} · 生成时间 ${fusionModal.generated_at}`}
          maxWidthClass="max-w-4xl"
        >
          <div className="space-y-3">
            {fusionModal.proposals.map((p, idx) => (
              <div key={`${p.title}_${idx}`} className="rounded-xl border border-slate-800 bg-slate-950/70 p-4 space-y-2">
                <div className="flex flex-wrap items-center justify-between gap-2">
                  <div className="flex items-center gap-2 flex-wrap">
                    <span className="rounded bg-[#fa6725]/15 border border-[#fa6725]/35 px-2 py-0.5 text-[11px] font-bold text-[#fa6725]">
                      方案 {idx + 1}
                    </span>
                    <span className="text-base font-bold text-slate-100">《{p.title}》</span>
                    {p.genre && (
                      <span className="rounded border border-slate-800 bg-slate-900 px-2 py-0.5 text-[11px] text-slate-300">
                        {p.genre}
                      </span>
                    )}
                    {p.viability_score ? (
                      <span className="rounded border border-emerald-500/35 bg-emerald-500/10 px-2 py-0.5 text-[11px] text-emerald-400 font-semibold tabular-nums">
                        商业潜力 {p.viability_score} 分
                      </span>
                    ) : null}
                  </div>
                  <button
                    type="button"
                    disabled={creatingProj}
                    onClick={() =>
                      void handleCreateProjectFromProposal(
                        p,
                        `【书荒定向融书来源】${fusionModal.topic_title}（融合：${fusionModal.source_books.join(' / ')}）`
                      )
                    }
                    className="inline-flex items-center gap-1 rounded-lg bg-[#fa6725] px-3 py-1.5 text-xs font-semibold text-white hover:opacity-90 disabled:opacity-50 cursor-pointer"
                  >
                    {creatingProj ? <Loader2 className="w-3.5 h-3.5 animate-spin" /> : <Plus className="w-3.5 h-3.5" />}
                    一键建书
                  </button>
                </div>
                <div className="text-xs text-slate-200 leading-relaxed">
                  <strong className="text-slate-400">核心卖点：</strong>
                  {p.logline}
                </div>
                <div className="text-xs text-slate-300 leading-relaxed">
                  <strong className="text-slate-400">金手指设计：</strong>
                  {p.goldfinger}
                </div>
                <div className="text-xs text-slate-300 leading-relaxed">
                  <strong className="text-slate-400">开局冲突与黄金三章：</strong>
                  {p.conflict}
                </div>
                <div className="text-xs text-slate-400 leading-relaxed">
                  <strong className="text-slate-500">融书与避坑拆解：</strong>
                  {p.fusion_notes}
                </div>
              </div>
            ))}
          </div>
        </ModalShell>
      )}

      {/* Pitch Modal */}
      {pitchModal && (
        <ModalShell
          open={Boolean(pitchModal)}
          onClose={() => setPitchModal(null)}
          title={`开书立项方案 · ${pitchModal.topic_title}`}
          subtitle={`生成时间 ${pitchModal.generated_at}`}
          maxWidthClass="max-w-3xl"
          headerActions={
            <button
              type="button"
              disabled={creatingProj}
              onClick={() =>
                void handleCreateProjectFromPitch(
                  pitchModal.topic_title,
                  `【来源：书荒广场需求转化】${pitchModal.topic_title}\n\n${pitchModal.pitch_md.slice(0, 650)}`
                )
              }
              className="inline-flex items-center gap-1.5 rounded-lg bg-[#fa6725] px-3 py-1.5 text-xs font-semibold text-white hover:opacity-90 disabled:opacity-50 transition cursor-pointer"
            >
              {creatingProj ? <Loader2 className="w-3.5 h-3.5 animate-spin" /> : <Plus className="w-3.5 h-3.5" />}
              一键创建新书项目
            </button>
          }
        >
          <MarkdownViewer content={pitchModal.pitch_md} />
        </ModalShell>
      )}
    </div>
  );
}
