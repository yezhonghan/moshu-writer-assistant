import { useCallback, useEffect, useState } from 'react';
import {
  Clock,
  CloudDownload,
  CloudUpload,
  Copy,
  ExternalLink,
  Flame,
  Loader2,
  MessageSquareText,
  Pause,
  Play,
  Plus,
  RefreshCw,
  Search,
  Settings,
  Sparkles,
  Trash2,
  TrendingUp,
  Users,
} from 'lucide-react';
import { aiHistoryApi, api, trendsApi } from '../api';
import { MarkdownViewer } from './MarkdownViewer';
import { AiHistoryBar } from './ui/AiHistoryBar';
import { ModalShell } from './ui/ModalShell';
import type {
  AiGenerationHistoryItem,
  DroughtSquareResponse,
  DroughtTopic,
  DroughtTopicHistoryPoint,
  DroughtTopicPitchResult,
} from '../types';

interface BookDroughtSquarePanelProps {
  onJumpToSearch: (keyword: string) => void;
  onToast: (msg: string) => void;
}

const SORT_OPTIONS = [
  { key: 'heat', label: '综合热度' },
  { key: 'salvation_7d', label: '7日拯救' },
  { key: 'velocity', label: '24h增速' },
  { key: 'retain', label: '高次日留存' },
  { key: 'hunger', label: '单帖高饥渴' },
  { key: 'saved', label: '拯救书荒最多' },
  { key: 'posts', label: '帖子数最多' },
  { key: 'delta', label: '热度飙升' },
  { key: 'seen', label: '刷出频次' },
  { key: 'recent', label: '最新刷出' },
] as const;

const GENDER_OPTIONS = [
  { key: 'all', label: '全部频道' },
  { key: 'male', label: '男频' },
  { key: 'female', label: '女频' },
] as const;

function formatCompact(n: number, suffix = ''): string {
  if (!n || n <= 0) return `0${suffix}`;
  if (n >= 100000000) return `${(n / 100000000).toFixed(2)}亿${suffix}`;
  if (n >= 10000) return `${(n / 10000).toFixed(1)}万${suffix}`;
  return `${n}${suffix}`;
}

function extractSearchHint(title: string): string {
  const cleaned = (title || '')
    .replace(/[《》【】\[\]「」『』#！？!?，。,.、：:；;（）()]/g, ' ')
    .replace(/^(?:求推|求推荐|求书|书荒|有没有|求几本|求好看的|推荐几本|求一些|来点|谁有|求)\s*/g, '')
    .replace(/(?:的小说|小说|文|推荐|推书|书荒|救救孩子)$/g, '')
    .trim();
  if (!cleaned) return (title || '').slice(0, 8);
  const firstToken = cleaned.split(/\s+/)[0] || cleaned;
  return firstToken.slice(0, 12);
}

function MiniSparkline({ points, metric = 'saved' }: { points: DroughtTopicHistoryPoint[]; metric?: 'saved' | 'heat' }) {
  if (!points || points.length < 2) return null;
  const vals = points.map((p) => (metric === 'heat' ? p.heat_score : p.saved_count || p.heat_score || p.post_count));
  const min = Math.min(...vals);
  const max = Math.max(...vals);
  const span = max - min || 1;
  const w = 96;
  const h = 26;
  const coords = vals
    .map((v, i) => {
      const x = (i / (vals.length - 1)) * (w - 4) + 2;
      const y = h - 3 - ((v - min) / span) * (h - 6);
      return `${x.toFixed(1)},${y.toFixed(1)}`;
    })
    .join(' ');
  const rising = vals[vals.length - 1] > vals[0];
  return (
    <svg width={w} height={h} viewBox={`0 0 ${w} ${h}`} className="shrink-0 overflow-visible">
      <polyline
        fill="none"
        stroke={rising ? '#10b981' : '#fa6725'}
        strokeWidth="1.75"
        strokeLinecap="round"
        strokeLinejoin="round"
        points={coords}
      />
    </svg>
  );
}

function ExpandedTrendChart({ history }: { history: DroughtTopicHistoryPoint[] }) {
  if (!history || history.length < 2) {
    return (
      <div className="text-[11px] text-slate-500 py-2">
        当前已记录 {history?.length || 0} 个历史采样点，待定时任务累计 ≥2 个采样点后将自动绘制趋势曲线。
      </div>
    );
  }
  const w = 520;
  const h = 110;
  const padL = 8;
  const padR = 8;
  const padT = 10;
  const padB = 14;
  const plotW = w - padL - padR;
  const plotH = h - padT - padB;

  const savedVals = history.map((p) => p.saved_count);
  const postVals = history.map((p) => p.post_count);
  const heatVals = history.map((p) => Math.round(p.heat_score || 0));
  const makePath = (vals: number[]) => {
    const min = Math.min(...vals);
    const max = Math.max(...vals);
    const span = max - min || 1;
    return vals
      .map((v, idx) => {
        const x = padL + (idx / Math.max(1, vals.length - 1)) * plotW;
        const y = padT + plotH - ((v - min) / span) * plotH;
        return `${x.toFixed(1)},${y.toFixed(1)}`;
      })
      .join(' ');
  };

  return (
    <div className="space-y-1.5">
      <div className="flex flex-wrap items-center gap-4 text-[11px] text-slate-400">
        <span className="inline-flex items-center gap-1.5">
          <span className="w-2.5 h-0.5 bg-[#fa6725] inline-block rounded" />
          拯救书荒人数（{formatCompact(savedVals[0])} → {formatCompact(savedVals[savedVals.length - 1])}）
        </span>
        <span className="inline-flex items-center gap-1.5">
          <span className="w-2.5 h-0.5 bg-sky-400 inline-block rounded" />
          帖子数（{formatCompact(postVals[0])} → {formatCompact(postVals[postVals.length - 1])}）
        </span>
        <span className="inline-flex items-center gap-1.5">
          <span className="w-2.5 h-0.5 bg-amber-400 inline-block rounded" />
          历史热度分（{formatCompact(heatVals[0])} → {formatCompact(heatVals[heatVals.length - 1])}）
        </span>
      </div>
      <div className="rounded-lg border border-slate-800 bg-slate-950 p-2 overflow-x-auto">
        <svg viewBox={`0 0 ${w} ${h}`} className="w-full max-w-[560px] h-28">
          <line x1={padL} y1={padT + plotH} x2={w - padR} y2={padT + plotH} stroke="#1e293b" strokeWidth="1" />
          <line x1={padL} y1={padT + plotH / 2} x2={w - padR} y2={padT + plotH / 2} stroke="#1e293b" strokeDasharray="3 3" strokeWidth="1" />
          <polyline fill="none" stroke="#f59e0b" strokeWidth="1.5" strokeDasharray="4 2" strokeLinejoin="round" points={makePath(heatVals)} />
          <polyline fill="none" stroke="#38bdf8" strokeWidth="1.8" strokeLinejoin="round" points={makePath(postVals)} />
          <polyline fill="none" stroke="#fa6725" strokeWidth="2.1" strokeLinejoin="round" points={makePath(savedVals)} />
        </svg>
      </div>
    </div>
  );
}

function cleanDisplayDesc(raw?: string): string {
  const s = (raw || '').trim();
  if (!s) return '';
  if (s.startsWith('{') || s.includes('topic_content') || s.includes('<div') || s.includes('<p>')) {
    const m = s.match(/\\?["']data\\?["']\s*:\s*\\?["']([\s\S]*?)\\?["']\s*(?:,|})/);
    const htmlPart = m ? m[1] : s;
    const stripped = htmlPart
      .replace(/\\n/g, ' ')
      .replace(/<[^>]+>/g, ' ')
      .replace(/&nbsp;/gi, ' ')
      .replace(/\s+/g, ' ')
      .trim();
    if (stripped && !stripped.startsWith('{') && !stripped.includes("'topic_title'")) {
      return stripped;
    }
    return '';
  }
  return s;
}

function cleanCountLabel(rawText: string | undefined, count: number | undefined, kind: 'saved' | 'posts' | 'heat'): string {
  const safeCount = count ?? 0;
  if (safeCount > 0) {
    if (kind === 'saved') return formatCompact(safeCount, '人');
    if (kind === 'posts') return formatCompact(safeCount, '篇');
    return formatCompact(safeCount);
  }
  return (rawText || '').replace(/^拯救\s*/g, '').replace(/个帖子$/g, '篇').trim() || '0';
}

export function BookDroughtSquarePanel({ onJumpToSearch, onToast }: BookDroughtSquarePanelProps) {
  const [data, setData] = useState<DroughtSquareResponse | null>(null);
  const [loading, setLoading] = useState(true);
  const [fetchingNow, setFetchingNow] = useState(false);
  const [syncingCloud, setSyncingCloud] = useState<'push' | 'pull' | null>(null);
  const [togglingAuto, setTogglingAuto] = useState(false);
  const [analyzing, setAnalyzing] = useState(false);
  const [analysisReport, setAnalysisReport] = useState<string>('');
  const [analysisHistory, setAnalysisHistory] = useState<AiGenerationHistoryItem[]>([]);
  const [activeAnalysisHistId, setActiveAnalysisHistId] = useState<number | null>(null);
  const [analysisOpen, setAnalysisOpen] = useState(true);
  const [copiedAnalysis, setCopiedAnalysis] = useState(false);
  const [error, setError] = useState('');

  const [sortBy, setSortBy] = useState<string>('heat');
  const [genderFilter, setGenderFilter] = useState<string>('all');
  const [query, setQuery] = useState<string>('');
  const [configOpen, setConfigOpen] = useState(false);
  const [editSourceUrl, setEditSourceUrl] = useState('');
  const [editInterval, setEditInterval] = useState('60');
  const [savingConfig, setSavingConfig] = useState(false);

  const [detailTopic, setDetailTopic] = useState<DroughtTopic | null>(null);
  const [historyMap, setHistoryMap] = useState<Record<string, DroughtTopicHistoryPoint[]>>({});
  const [loadingHistoryId, setLoadingHistoryId] = useState<string | null>(null);
  const [pitchMap, setPitchMap] = useState<Record<string, DroughtTopicPitchResult>>({});
  const [pitchBusyId, setPitchBusyId] = useState<string | null>(null);
  const [creatingProj, setCreatingProj] = useState(false);

  const loadTopics = useCallback(
    async (silent = false) => {
      if (!silent) setLoading(true);
      try {
        const res = await trendsApi.listDroughtTopics(sortBy, query, 150, genderFilter);
        setData(res);
        setError('');
        setEditSourceUrl((prev) => prev || res.status.source_url);
        setEditInterval((prev) => (prev === '60' && res.status.interval_sec ? String(res.status.interval_sec) : prev));
      } catch (err) {
        if (!silent) setError((err as Error).message);
      } finally {
        if (!silent) setLoading(false);
      }
    },
    [sortBy, query, genderFilter]
  );

  const loadDroughtAiHistories = useCallback(async (selectLatestInsight = false) => {
    try {
      const [insRes, pitchRes] = await Promise.all([
        aiHistoryApi.list({ kind: 'drought_insight', limit: 15 }).catch(() => ({ items: [] })),
        aiHistoryApi.list({ kind: 'market_pitch', limit: 30 }).catch(() => ({ items: [] })),
      ]);
      const insItems = insRes.items || [];
      setAnalysisHistory(insItems);
      if (insItems.length > 0) {
        if (selectLatestInsight) {
          setActiveAnalysisHistId(insItems[0].id);
        } else {
          setActiveAnalysisHistId((prev) => prev ?? insItems[0].id);
          setAnalysisReport((prev) => {
            if (prev) return prev;
            try {
              const p = JSON.parse(insItems[0].content);
              return String(p?.report || insItems[0].content || '');
            } catch {
              return insItems[0].content || '';
            }
          });
        }
      }
      const pitchItems = pitchRes.items || [];
      if (pitchItems.length > 0) {
        setPitchMap((prev) => {
          const next = { ...prev };
          for (const it of pitchItems) {
            try {
              const parsed = JSON.parse(it.content) as DroughtTopicPitchResult;
              if (parsed?.topic_id && !next[parsed.topic_id]) {
                next[parsed.topic_id] = parsed;
              }
            } catch {}
          }
          return next;
        });
      }
    } catch {}
  }, []);

  useEffect(() => {
    void loadTopics(false);
    void loadDroughtAiHistories(false);
  }, [loadTopics, loadDroughtAiHistories]);

  // Auto-refresh view every 25s so live 1-minute background polling results appear automatically
  useEffect(() => {
    const timer = window.setInterval(() => {
      void loadTopics(true);
    }, 25000);
    return () => window.clearInterval(timer);
  }, [loadTopics]);

  const handleFetchNow = async () => {
    setFetchingNow(true);
    setError('');
    try {
      const res = await trendsApi.fetchDroughtNow(undefined, false);
      await loadTopics(true);
      if (res.ok) {
        onToast(`书荒广场采集完成：本次获取 ${res.fetched_count} 条（新增 ${res.new_count}，更新 ${res.updated_count}，已保存本地）`);
      } else {
        setError(res.error || '采集失败，请检查网络或接口地址');
      }
    } catch (err) {
      setError((err as Error).message);
    } finally {
      setFetchingNow(false);
    }
  };

  const handleToggleAuto = async () => {
    if (!data) return;
    setTogglingAuto(true);
    setError('');
    try {
      const nextEnabled = !data.status.enabled;
      await trendsApi.updateDroughtConfig({ enabled: nextEnabled });
      await loadTopics(true);
      onToast(nextEnabled ? `已开启后台每 ${data.status.interval_sec} 秒自动采集` : '已暂停书荒广场定时采集');
    } catch (err) {
      setError((err as Error).message);
    } finally {
      setTogglingAuto(false);
    }
  };

  const handleSaveConfig = async (e: React.FormEvent) => {
    e.preventDefault();
    setSavingConfig(true);
    setError('');
    try {
      const sec = Math.max(30, Math.min(3600, Number(editInterval) || 60));
      await trendsApi.updateDroughtConfig({
        source_url: editSourceUrl.trim(),
        interval_sec: sec,
      });
      await loadTopics(true);
      setConfigOpen(false);
      onToast(`书荒广场采集配置已保存（间隔 ${sec} 秒）`);
    } catch (err) {
      setError((err as Error).message);
    } finally {
      setSavingConfig(false);
    }
  };

  const handleSyncCloud = async (direction: 'push' | 'pull') => {
    setSyncingCloud(direction);
    setError('');
    try {
      const res = await trendsApi.syncDroughtCloud(direction);
      await loadTopics(true);
      onToast(res.detail || (direction === 'push' ? '已推送至云端对象存储' : '已从云端拉取合并'));
    } catch (err) {
      setError((err as Error).message);
    } finally {
      setSyncingCloud(null);
    }
  };

  const handleAnalyze = async () => {
    setAnalyzing(true);
    setError('');
    try {
      const res = await trendsApi.analyzeDroughtSquare(30);
      setAnalysisReport(res.report);
      setAnalysisOpen(true);
      void loadDroughtAiHistories(true);
      onToast(`已基于 Top ${res.topics_analyzed} 热门书荒话题生成需求分析报告`);
    } catch (err) {
      setError((err as Error).message);
    } finally {
      setAnalyzing(false);
    }
  };

  const openTopicDetail = async (topic: DroughtTopic) => {
    setDetailTopic(topic);
    if (historyMap[topic.topic_id]?.length) return;
    setLoadingHistoryId(topic.topic_id);
    try {
      const res = await trendsApi.getDroughtTopicHistory(topic.topic_id, 200);
      setHistoryMap((prev) => ({ ...prev, [topic.topic_id]: res.history || [] }));
    } catch {
      setHistoryMap((prev) => ({ ...prev, [topic.topic_id]: topic.recent_history || [] }));
    } finally {
      setLoadingHistoryId(null);
    }
  };

  const handleGenerateTopicPitch = async (topic: DroughtTopic) => {
    setPitchBusyId(topic.topic_id);
    setError('');
    try {
      const res = await trendsApi.generateDroughtTopicPitch(topic.topic_id);
      setPitchMap((prev) => ({ ...prev, [topic.topic_id]: res }));
      onToast(`已为「${topic.title.slice(0, 18)}」生成开书立项方案`);
    } catch (err) {
      setError((err as Error).message);
    } finally {
      setPitchBusyId(null);
    }
  };

  const handleCreateProjectFromTopic = async (topic: DroughtTopic) => {
    setCreatingProj(true);
    setError('');
    try {
      const pitch = pitchMap[topic.topic_id];
      const cleanDesc = cleanDisplayDesc(topic.description);
      const logline = pitch
        ? `【书荒需求转化】${topic.title}\n\n${pitch.pitch_md.slice(0, 700)}`
        : `【书荒广场高热需求】${topic.title}\n读者诉求：${cleanDesc || '瞄准书荒痛点定制高留存开篇'}\n市场热度：拯救 ${cleanCountLabel(topic.saved_count_text, topic.saved_count, 'saved')} / 帖子 ${cleanCountLabel(topic.post_count_text, topic.post_count, 'posts')}`;
      const created = await api.createProject({
        title: topic.title.slice(0, 34),
        genre: '脑洞爽文',
        platform_style: 'fanqie_fast',
        target_words: 1500000,
        logline: logline.slice(0, 900),
      });
      onToast(`已创建新书项目「${created.title}」，可前往写作工作台完善设定与大纲`);
    } catch (err) {
      setError((err as Error).message);
    } finally {
      setCreatingProj(false);
    }
  };

  const status = data?.status;
  const summary = data?.summary;
  const topics = data?.topics || [];

  return (
    <div className="flex-1 min-w-0 rounded-xl border border-slate-800 bg-slate-900 p-6 space-y-4 shadow-xs">
      {/* Header & Scheduler Controls */}
      <div className="flex flex-wrap items-start justify-between gap-3 pb-3 border-b border-slate-800">
        <div className="space-y-1">
          <div className="flex items-center gap-2.5 flex-wrap">
            <h2 className="text-lg font-bold text-slate-100">番茄书荒广场 · 读者求书风向监控</h2>
            <span
              className={`inline-flex items-center gap-1.5 rounded-full border px-2.5 py-0.5 text-[11px] font-medium ${
                status?.enabled
                  ? 'border-emerald-500/35 bg-emerald-500/10 text-emerald-400'
                  : 'border-slate-700 bg-slate-950 text-slate-400'
              }`}
            >
              <span
                className={`w-1.5 h-1.5 rounded-full ${
                  status?.enabled ? 'bg-emerald-400 animate-pulse' : 'bg-slate-500'
                }`}
              />
              {status?.enabled ? `定时采集中 · 每 ${status.interval_sec || 60} 秒` : '定时采集已暂停'}
            </span>
          </div>
          <div className="text-xs text-slate-500 flex flex-wrap items-center gap-x-3 gap-y-1">
            <span>
              独立话题 <strong className="text-slate-200 tabular-nums">{summary?.total_topics ?? 0}</strong> 个
            </span>
            <span>·</span>
            <span>
              历史趋势点 <strong className="text-slate-200 tabular-nums">{summary?.total_history_points ?? 0}</strong> 条
            </span>
            <span>·</span>
            <span>
              累计轮询 <strong className="text-slate-200 tabular-nums">{status?.total_polls ?? 0}</strong> 次
            </span>
            {status?.last_fetch_at && (
              <>
                <span>·</span>
                <span>
                  最近采集 {status.last_fetch_at}（本次 {status.last_fetch_count} 条，新增 {status.last_new_count}）
                </span>
              </>
            )}
          </div>
          <div className="text-[11px] text-slate-500 flex flex-wrap items-center gap-x-2 gap-y-0.5">
            <span>
              云端同步策略：启动自动拉取合并 · 每小时自动双向合并推送 · 退出自动合并推送（未配置云端时仅本地保存）
            </span>
            {status?.last_cloud_sync_status && (
              <>
                <span>·</span>
                <span className="text-slate-400">
                  {status.last_cloud_sync_status}
                  {status.last_cloud_sync_at ? `（${status.last_cloud_sync_at}）` : ''}
                </span>
              </>
            )}
          </div>
        </div>

        <div className="flex flex-wrap items-center gap-2">
          <button
            type="button"
            onClick={handleToggleAuto}
            disabled={togglingAuto || !status}
            className="inline-flex items-center gap-1 rounded-lg border border-slate-800 bg-slate-950 px-2.5 py-1.5 text-xs text-slate-200 hover:border-slate-700 disabled:opacity-50 transition cursor-pointer"
          >
            {status?.enabled ? <Pause className="w-3.5 h-3.5" /> : <Play className="w-3.5 h-3.5" />}
            {status?.enabled ? '暂停定时' : '开启定时'}
          </button>

          <button
            type="button"
            onClick={handleFetchNow}
            disabled={fetchingNow}
            className="inline-flex items-center gap-1.5 rounded-lg bg-[#fa6725] px-3 py-1.5 text-xs font-semibold text-white hover:opacity-90 disabled:opacity-50 transition cursor-pointer"
          >
            {fetchingNow ? <Loader2 className="w-3.5 h-3.5 animate-spin" /> : <RefreshCw className="w-3.5 h-3.5" />}
            {fetchingNow ? '采集中...' : '立即采集'}
          </button>

          <button
            type="button"
            onClick={() => void handleSyncCloud('push')}
            disabled={syncingCloud !== null}
            title="立即将所有去重话题及历史趋势备份到对象存储"
            className="inline-flex items-center gap-1 rounded-lg border border-slate-800 bg-slate-950 px-2.5 py-1.5 text-xs text-slate-300 hover:text-slate-100 hover:border-slate-700 disabled:opacity-50 transition cursor-pointer"
          >
            {syncingCloud === 'push' ? <Loader2 className="w-3.5 h-3.5 animate-spin" /> : <CloudUpload className="w-3.5 h-3.5" />}
            推送云端
          </button>

          <button
            type="button"
            onClick={() => void handleSyncCloud('pull')}
            disabled={syncingCloud !== null}
            title="从云端对象存储拉取并合并书荒广场历史数据"
            className="inline-flex items-center gap-1 rounded-lg border border-slate-800 bg-slate-950 px-2.5 py-1.5 text-xs text-slate-300 hover:text-slate-100 hover:border-slate-700 disabled:opacity-50 transition cursor-pointer"
          >
            {syncingCloud === 'pull' ? <Loader2 className="w-3.5 h-3.5 animate-spin" /> : <CloudDownload className="w-3.5 h-3.5" />}
            拉取云端
          </button>

          <button
            type="button"
            onClick={handleAnalyze}
            disabled={analyzing || topics.length === 0}
            className="inline-flex items-center gap-1 rounded-lg border border-slate-800 bg-slate-950 px-2.5 py-1.5 text-xs text-slate-200 hover:border-slate-700 disabled:opacity-50 transition cursor-pointer"
          >
            {analyzing ? <Loader2 className="w-3.5 h-3.5 animate-spin" /> : <Sparkles className="w-3.5 h-3.5" />}
            {analyzing ? '分析中...' : 'AI 分析书荒需求'}
          </button>

          <button
            type="button"
            onClick={() => {
              if (status) {
                setEditSourceUrl(status.source_url);
                setEditInterval(String(status.interval_sec || 60));
              }
              setConfigOpen((v) => !v);
            }}
            className="inline-flex items-center gap-1 rounded-lg border border-slate-800 bg-slate-950 px-2 py-1.5 text-xs text-slate-400 hover:text-slate-100 hover:border-slate-700 transition cursor-pointer"
            title="查看或修改采集接口地址与间隔"
          >
            <Settings className="w-3.5 h-3.5" />
          </button>
        </div>
      </div>

      {/* Collapsible Config Form */}
      {configOpen && (
        <form
          onSubmit={handleSaveConfig}
          className="rounded-xl border border-slate-800 bg-slate-950/70 p-3.5 flex flex-wrap items-center gap-2.5 text-xs"
        >
          <span className="text-slate-400 shrink-0">接口地址：</span>
          <input
            type="url"
            value={editSourceUrl}
            onChange={(e) => setEditSourceUrl(e.target.value)}
            className="flex-1 min-w-72 rounded-lg border border-slate-800 bg-slate-900 px-3 py-1.5 text-xs text-slate-100 font-mono"
          />
          <div className="inline-flex items-center gap-1.5 shrink-0">
            <span className="text-slate-400">间隔</span>
            <input
              type="number"
              min={30}
              max={3600}
              value={editInterval}
              onChange={(e) => setEditInterval(e.target.value)}
              className="w-16 rounded-lg border border-slate-800 bg-slate-900 px-2 py-1.5 text-center text-slate-100 font-mono tabular-nums"
            />
            <span className="text-slate-400">秒</span>
          </div>
          <button
            type="submit"
            disabled={savingConfig}
            className="rounded-lg bg-slate-100 px-3 py-1.5 text-xs font-semibold text-slate-950 hover:opacity-90 disabled:opacity-50 cursor-pointer"
          >
            {savingConfig ? '保存中...' : '保存配置'}
          </button>
        </form>
      )}

      {(error || (!status?.last_fetch_ok && status?.last_error)) && (
        <div className="rounded-lg border border-rose-500/30 bg-rose-500/10 px-3.5 py-2 text-xs text-rose-400">
          {error || `最近一次后台采集异常：${status?.last_error}`}
        </div>
      )}

      {status?.last_raw_preview && topics.length === 0 && (
        <div className="rounded-lg border border-amber-500/30 bg-amber-500/10 px-3.5 py-2.5 text-xs text-amber-300 space-y-1">
          <div className="font-medium">接口已返回 200，但未识别出话题字段（以下为原始返回片段，便于排查字段映射）：</div>
          <pre className="text-[11px] font-mono text-amber-200/90 whitespace-pre-wrap break-all max-h-28 overflow-y-auto">
            {status.last_raw_preview}
          </pre>
        </div>
      )}

      {/* Optional AI Analysis Report */}
      {analysisReport && (
        <div className="rounded-xl border border-slate-800 bg-slate-950/60 overflow-hidden">
          <div className="px-4 py-2.5 flex flex-wrap items-center justify-between gap-2 border-b border-slate-800">
            <span className="text-xs font-semibold text-slate-100">番茄书荒广场 · 读者高热需求与开书选题报告</span>
            <div className="flex flex-wrap items-center gap-2">
              {analysisHistory.length > 0 && (
                <AiHistoryBar
                  compact
                  label="历史"
                  items={analysisHistory}
                  activeId={activeAnalysisHistId}
                  onSelect={(item) => {
                    setActiveAnalysisHistId(item.id);
                    try {
                      const p = JSON.parse(item.content);
                      setAnalysisReport(String(p?.report || item.content || ''));
                    } catch {
                      setAnalysisReport(item.content || '');
                    }
                    setAnalysisOpen(true);
                  }}
                  onDelete={async (item) => {
                    try {
                      await aiHistoryApi.remove(item.id);
                      const next = analysisHistory.filter((x) => x.id !== item.id);
                      setAnalysisHistory(next);
                      if (activeAnalysisHistId === item.id) {
                        if (next.length > 0) {
                          setActiveAnalysisHistId(next[0].id);
                          try {
                            const p = JSON.parse(next[0].content);
                            setAnalysisReport(String(p?.report || next[0].content || ''));
                          } catch {
                            setAnalysisReport(next[0].content || '');
                          }
                        } else {
                          setActiveAnalysisHistId(null);
                          setAnalysisReport('');
                        }
                      }
                    } catch {}
                  }}
                />
              )}
              <button
                type="button"
                onClick={() => {
                  navigator.clipboard.writeText(analysisReport);
                  setCopiedAnalysis(true);
                  setTimeout(() => setCopiedAnalysis(false), 2000);
                }}
                className="inline-flex items-center gap-1 text-[11px] text-slate-400 hover:text-slate-100 cursor-pointer"
              >
                <Copy className="w-3 h-3" />
                {copiedAnalysis ? '已复制' : '复制'}
              </button>
              <button
                type="button"
                onClick={() => setAnalysisOpen((v) => !v)}
                className="text-[11px] text-slate-400 hover:text-slate-100 cursor-pointer"
              >
                {analysisOpen ? '收起' : '展开'}
              </button>
            </div>
          </div>
          {analysisOpen && (
            <div className="p-4 max-h-80 overflow-y-auto">
              <MarkdownViewer content={analysisReport} />
            </div>
          )}
        </div>
      )}

      {/* Cross-Topic Reader-Cited Benchmark Books Strip */}
      {(summary?.top_cited_books || []).length > 0 && (
        <div className="rounded-xl border border-slate-800/80 bg-slate-950/60 px-3.5 py-2.5 flex flex-wrap items-center gap-1.5 text-[11px]">
          <span className="text-slate-400 font-medium shrink-0">跨话题读者高频点名同款书：</span>
          {(summary?.top_cited_books || []).slice(0, 12).map((cb) => (
            <button
              key={cb.title}
              type="button"
              onClick={() => onJumpToSearch(cb.title)}
              title={`被 ${cb.topic_count} 个书荒话题点名（累计关联拯救 ${formatCompact(cb.total_saved, '人')}），点击直搜`}
              className="inline-flex items-center gap-1 rounded-md border border-sky-500/30 bg-sky-500/10 px-2 py-0.5 text-sky-400 hover:bg-sky-500/20 transition cursor-pointer"
            >
              <span>《{cb.title}》</span>
              {cb.topic_count > 1 && <span className="text-[10px] opacity-80">×{cb.topic_count}</span>}
            </button>
          ))}
        </div>
      )}

      {/* Sort, Gender & Search Toolbar */}
      <div className="flex flex-wrap items-center justify-between gap-2.5">
        <div className="flex flex-wrap items-center gap-1.5">
          <div className="inline-flex items-center rounded-md border border-slate-800 bg-slate-950 p-0.5 mr-1">
            {GENDER_OPTIONS.map((g) => (
              <button
                key={g.key}
                type="button"
                onClick={() => setGenderFilter(g.key)}
                className={`rounded px-2 py-0.5 text-[11px] transition cursor-pointer ${
                  genderFilter === g.key
                    ? 'bg-sky-500/20 text-sky-300 font-semibold'
                    : 'text-slate-400 hover:text-slate-200'
                }`}
              >
                {g.label}
                {g.key === 'male' && (summary?.male_count ?? 0) > 0 ? `(${summary?.male_count})` : ''}
                {g.key === 'female' && (summary?.female_count ?? 0) > 0 ? `(${summary?.female_count})` : ''}
              </button>
            ))}
          </div>
          {SORT_OPTIONS.map((opt) => (
            <button
              key={opt.key}
              type="button"
              onClick={() => setSortBy(opt.key)}
              className={`rounded-md border px-2.5 py-1 text-xs transition cursor-pointer ${
                sortBy === opt.key
                  ? 'border-[#fa6725] bg-[#fa6725] text-white font-semibold'
                  : 'border-slate-800 bg-slate-950 text-slate-300 hover:text-slate-100 hover:border-slate-700'
              }`}
            >
              {opt.label}
            </button>
          ))}
        </div>

        <div className="relative">
          <Search className="w-3.5 h-3.5 text-slate-500 absolute left-3 top-1/2 -translate-y-1/2 pointer-events-none" />
          <input
            type="text"
            value={query}
            onChange={(e) => setQuery(e.target.value)}
            placeholder="过滤话题标题或描述..."
            className="w-56 rounded-full border border-slate-800 bg-slate-950 pl-8 pr-3 py-1.5 text-xs text-slate-100 placeholder:text-slate-500"
          />
        </div>
      </div>

      {/* Topic List */}
      {loading && topics.length === 0 ? (
        <div className="py-16 flex flex-col items-center justify-center gap-2 text-xs text-slate-400">
          <Loader2 className="w-5 h-5 animate-spin" />
          <span>正在加载书荒广场汇总话题...</span>
        </div>
      ) : topics.length === 0 ? (
        <div className="py-14 rounded-xl border border-dashed border-slate-800 flex flex-col items-center justify-center gap-3 text-center px-4">
          <div className="text-sm font-medium text-slate-200">暂无已采集的书荒广场话题</div>
          <div className="text-xs text-slate-500 max-w-md">
            后台定时任务每分钟自动拉取一次并按话题去重汇总、留存历史趋势与云端备份；也可以立即点击下方按钮采集首批样本。
          </div>
          <button
            type="button"
            onClick={handleFetchNow}
            disabled={fetchingNow}
            className="inline-flex items-center gap-1.5 rounded-lg bg-[#fa6725] px-4 py-2 text-xs font-semibold text-white hover:opacity-90 disabled:opacity-50 transition cursor-pointer"
          >
            {fetchingNow ? <Loader2 className="w-3.5 h-3.5 animate-spin" /> : <RefreshCw className="w-3.5 h-3.5" />}
            立即采集一批书荒话题
          </button>
        </div>
      ) : (
        <div className="space-y-2.5">
          {topics.map((t, idx) => {
            const rankNum = idx + 1;
            const isTop3 = rankNum <= 3;
            const cleanDesc = cleanDisplayDesc(t.description);
            const coverUrl =
              typeof t.extra_metrics?.topic_cover === 'string' ? t.extra_metrics.topic_cover : '';
            const savedLabel = cleanCountLabel(t.saved_count_text, t.saved_count, 'saved');
            const postLabel = cleanCountLabel(t.post_count_text, t.post_count, 'posts');
            const heatLabel = cleanCountLabel(t.heat_text, Math.round(t.heat_score), 'heat');
            const sampleBooks = Array.isArray(t.extra_metrics?.sample_books)
              ? (t.extra_metrics.sample_books as string[])
              : [];

            return (
              <div
                key={t.topic_id}
                className="rounded-xl border border-slate-800/75 bg-slate-950/60 hover:bg-slate-950 hover:border-slate-700 transition px-4 py-3.5 flex items-start gap-4"
              >
                {/* Rank Index */}
                <div className="w-8 pt-1 text-center shrink-0 select-none">
                  <span
                    className={`text-lg font-bold tabular-nums leading-none ${
                      isTop3 ? 'text-[#fa6725]' : 'text-slate-500'
                    }`}
                  >
                    {String(rankNum).padStart(2, '0')}
                  </span>
                </div>

                {/* Optional Topic Cover Thumbnail (consistent with Fanqie rank cards) */}
                {coverUrl ? (
                  <button
                    type="button"
                    onClick={() => void openTopicDetail(t)}
                    className="w-12 h-16 rounded-lg overflow-hidden border border-slate-800 bg-slate-900 shrink-0 cursor-pointer hover:opacity-90 transition"
                    title="点击查看话题详情与趋势"
                  >
                    <img
                      src={coverUrl}
                      alt={t.title}
                      className="w-full h-full object-cover"
                      loading="lazy"
                      onError={(e) => {
                        (e.currentTarget.parentElement as HTMLElement).style.display = 'none';
                      }}
                    />
                  </button>
                ) : null}

                {/* Main Content */}
                <div className="flex-1 min-w-0 space-y-1.5">
                  <div className="flex items-start justify-between gap-3">
                    <div className="flex items-center gap-1.5 min-w-0 flex-wrap">
                      <button
                        type="button"
                        onClick={() => void openTopicDetail(t)}
                        title="点击查看完整话题详情、历史趋势与 AI 立项"
                        className="text-left text-[15px] font-semibold text-slate-100 hover:text-[#fa6725] hover:underline underline-offset-4 transition cursor-pointer"
                      >
                        {t.title}
                      </button>
                      {t.topic_url && (
                        <a
                          href={t.topic_url}
                          target="_blank"
                          rel="noreferrer"
                          title="跳转到番茄原话题网页"
                          className="inline-flex items-center justify-center rounded p-1 text-slate-400 hover:text-[#fa6725] hover:bg-slate-800/60 transition shrink-0"
                        >
                          <ExternalLink className="w-3.5 h-3.5" />
                        </a>
                      )}
                      {t.topic_gender && (
                        <span
                          className={`rounded border px-1.5 py-0.5 text-[10px] font-medium shrink-0 ${
                            t.topic_gender === '男频'
                              ? 'border-sky-500/35 bg-sky-500/10 text-sky-400'
                              : t.topic_gender === '女频'
                                ? 'border-pink-500/35 bg-pink-500/10 text-pink-400'
                                : 'border-slate-700 bg-slate-900 text-slate-400'
                          }`}
                        >
                          {t.topic_gender}
                        </span>
                      )}
                      {t.trend_label && t.trend_stage && t.trend_stage !== 'steady' && (
                        <span
                          className={`rounded-full border px-2 py-0.5 text-[10px] font-semibold shrink-0 ${
                            t.trend_stage === 'exploding'
                              ? 'border-rose-500/45 bg-rose-500/15 text-rose-400'
                              : t.trend_stage === 'rising'
                                ? 'border-emerald-500/40 bg-emerald-500/10 text-emerald-400'
                                : 'border-slate-700 bg-slate-900 text-slate-400'
                          }`}
                        >
                          {t.trend_label}
                          {t.saved_per_hour && t.saved_per_hour > 0
                            ? ` +${formatCompact(Math.round(t.saved_per_hour))}/时`
                            : t.pv_week_wow_ratio && t.pv_week_wow_ratio > 0
                              ? ` 周环比${t.pv_week_wow_ratio}x`
                              : ''}
                        </span>
                      )}
                      {t.seen_count >= 3 && (
                        <span className="rounded-full border border-[#fa6725]/35 bg-[#fa6725]/10 px-2 py-0.5 text-[10px] text-[#fa6725] font-medium shrink-0">
                          高频 · 刷出 {t.seen_count} 次
                        </span>
                      )}
                    </div>

                    {/* Right Action Strip */}
                    <div className="flex items-center gap-1.5 shrink-0">
                      <button
                        type="button"
                        onClick={() => void openTopicDetail(t)}
                        className="inline-flex items-center gap-1 rounded-lg border border-slate-800 bg-slate-900 px-2.5 py-1 text-xs text-slate-200 hover:border-slate-700 transition cursor-pointer"
                      >
                        <TrendingUp className="w-3 h-3 text-[#fa6725]" />
                        详情与趋势 ({Math.max(t.seen_count, t.recent_history.length)})
                      </button>
                      <button
                        type="button"
                        onClick={() => onJumpToSearch(extractSearchHint(t.title))}
                        title="用该话题关键词去番茄搜索榜单查头部爆款"
                        className="inline-flex items-center gap-1 rounded-lg border border-[#fa6725]/40 bg-[#fa6725]/10 px-2.5 py-1 text-xs text-[#fa6725] hover:bg-[#fa6725]/20 transition cursor-pointer"
                      >
                        <Search className="w-3 h-3" />
                        搜同类书
                      </button>
                      <button
                        type="button"
                        onClick={async () => {
                          await trendsApi.deleteDroughtTopic(t.topic_id);
                          if (detailTopic?.topic_id === t.topic_id) setDetailTopic(null);
                          await loadTopics(true);
                        }}
                        title="删除该话题记录"
                        className="p-1.5 text-slate-500 hover:text-rose-400 transition cursor-pointer"
                      >
                        <Trash2 className="w-3.5 h-3.5" />
                      </button>
                    </div>
                  </div>

                  {cleanDesc ? (
                    <p className="text-[13px] text-slate-400 leading-relaxed line-clamp-2">{cleanDesc}</p>
                  ) : null}

                  {/* Clean Metrics + Sparkline Footer */}
                  <div className="flex flex-wrap items-center justify-between gap-2 pt-0.5">
                    <div className="flex flex-wrap items-center gap-x-3 gap-y-1 text-[11px] tabular-nums">
                      <span className="inline-flex items-center gap-1 text-slate-200 font-medium">
                        <Users className="w-3.5 h-3.5 text-[#fa6725]" />
                        拯救书荒 {savedLabel}
                        {t.saved_delta > 0 && (
                          <span className="text-emerald-400 font-semibold">+{formatCompact(t.saved_delta)}</span>
                        )}
                      </span>
                      <span className="text-slate-700">·</span>
                      <span className="inline-flex items-center gap-1 text-slate-300">
                        <MessageSquareText className="w-3.5 h-3.5 text-sky-400" />
                        {postLabel}讨论
                        {t.post_delta > 0 && (
                          <span className="text-emerald-400 font-semibold">+{formatCompact(t.post_delta)}</span>
                        )}
                      </span>
                      <span className="text-slate-700">·</span>
                      <span className="inline-flex items-center gap-1 text-slate-400">
                        <Flame className="w-3.5 h-3.5 text-amber-400" />
                        热度 {heatLabel}
                      </span>
                      {t.salvation_count_7d && t.salvation_count_7d > 0 ? (
                        <>
                          <span className="text-slate-700">·</span>
                          <span className="text-emerald-400 font-medium" title="番茄官方统计近 7 天新增拯救书荒人数">
                            7日+{formatCompact(t.salvation_count_7d, '人')}
                          </span>
                        </>
                      ) : null}
                      {t.retain_1day_pct && t.retain_1day_pct > 0 ? (
                        <>
                          <span className="text-slate-700">·</span>
                          <span className="text-amber-400" title="官方话题书单次日留存率">
                            次日留存 {t.retain_1day_pct}%
                          </span>
                        </>
                      ) : null}
                      {t.with_book_ratio_pct && t.with_book_ratio_pct > 0 ? (
                        <>
                          <span className="text-slate-700">·</span>
                          <span
                            className={t.with_book_ratio_pct < 60 ? 'text-rose-400 font-medium' : 'text-slate-400'}
                            title="回复帖子中带书推荐的比例；越低代表读者求书却推不出好书（蓝海稀缺）"
                          >
                            带书率 {t.with_book_ratio_pct}%
                          </span>
                        </>
                      ) : null}
                      {t.save_per_post && t.save_per_post > 0 ? (
                        <>
                          <span className="text-slate-700">·</span>
                          <span className="text-sky-400" title="拯救书荒人数 ÷ 讨论帖数，越高代表痛点越稀缺精准">
                            单帖拯救 {formatCompact(Math.round(t.save_per_post), '人')}
                          </span>
                        </>
                      ) : null}
                      {t.plateau_hours && t.plateau_hours >= 12 ? (
                        <>
                          <span className="text-slate-700">·</span>
                          <span className="text-slate-500">横盘 {t.plateau_hours}h</span>
                        </>
                      ) : null}
                      <span className="text-slate-700">·</span>
                      <span className="inline-flex items-center gap-1 text-slate-500">
                        <Clock className="w-3 h-3" />
                        更新 {t.last_seen_at.slice(5, 16)} · 刷出 {t.seen_count} 次
                      </span>
                    </div>
                    <MiniSparkline points={t.recent_history} />
                  </div>

                  {(t.server_topic_tags || []).length > 0 && (
                    <div className="flex flex-wrap items-center gap-1.5 pt-0.5 text-[10px]">
                      {(t.server_topic_tags || []).slice(0, 6).map((tg) => (
                        <button
                          key={tg}
                          type="button"
                          onClick={() => onJumpToSearch(tg)}
                          className="rounded-full border border-slate-800 bg-slate-900/80 px-2 py-0.5 text-slate-300 hover:border-[#fa6725]/60 hover:text-[#fa6725] transition cursor-pointer"
                        >
                          #{tg}
                        </button>
                      ))}
                    </div>
                  )}

                  {sampleBooks.length > 0 && (
                    <div className="flex flex-wrap items-center gap-1.5 pt-0.5 text-[11px] text-slate-500">
                      <span>话题热推书：</span>
                      {sampleBooks.slice(0, 4).map((b) => (
                        <button
                          key={b}
                          type="button"
                          onClick={() => onJumpToSearch(b)}
                          title={`点击在番茄搜索《${b}》`}
                          className="rounded bg-slate-900 border border-slate-800 px-1.5 py-0.5 text-slate-300 hover:border-[#fa6725]/60 hover:text-[#fa6725] transition cursor-pointer"
                        >
                          《{b}》
                        </button>
                      ))}
                    </div>
                  )}
                </div>
              </div>
            );
          })}
        </div>
      )}

      {/* Topic Detail Card Modal (triggered by clicking topic title / detail button) */}
      {detailTopic && (() => {
        const dt = topics.find((x) => x.topic_id === detailTopic.topic_id) || detailTopic;
        const cleanDesc = cleanDisplayDesc(dt.description);
        const coverUrl =
          typeof dt.extra_metrics?.topic_cover === 'string' ? dt.extra_metrics.topic_cover : '';
        const hist = historyMap[dt.topic_id] || dt.recent_history || [];
        const pitch = pitchMap[dt.topic_id];
        return (
          <ModalShell
            open={Boolean(detailTopic)}
            onClose={() => setDetailTopic(null)}
            title={dt.title}
            subtitle={`话题 ID: ${dt.topic_id} · 首见 ${dt.first_seen_at} · 最近更新 ${dt.last_seen_at}`}
            maxWidthClass="max-w-3xl"
            headerActions={
              <>
                <button
                  type="button"
                  disabled={pitchBusyId === dt.topic_id}
                  onClick={() => void handleGenerateTopicPitch(dt)}
                  className="inline-flex items-center gap-1.5 rounded-lg bg-[#fa6725] px-3 py-1.5 text-xs font-semibold text-white hover:opacity-90 disabled:opacity-50 transition cursor-pointer"
                >
                  {pitchBusyId === dt.topic_id ? (
                    <Loader2 className="w-3.5 h-3.5 animate-spin" />
                  ) : (
                    <Sparkles className="w-3.5 h-3.5" />
                  )}
                  {pitch ? '重新生成立项方案' : 'AI 生成开书立项方案'}
                </button>
                <button
                  type="button"
                  onClick={() => {
                    const sbooks = Array.isArray(dt.extra_metrics?.sample_books)
                      ? (dt.extra_metrics.sample_books as string[]).slice(0, 3).map((b) => `《${b}》`).join('、')
                      : '';
                    const hint = extractSearchHint(dt.title);
                    window.dispatchEvent(
                      new CustomEvent('moshu:open-wizard-prefill', {
                        detail: {
                          title: `${hint.slice(0, 10)}：新书企划`,
                          genre: hint.slice(0, 10) || '都市脑洞',
                          logline: `【书荒广场高热需求】${dt.title}\n【数据热度】拯救 ${cleanCountLabel(dt.saved_count_text, dt.saved_count, 'saved')} · ${cleanCountLabel(dt.post_count_text, dt.post_count, 'posts')}${dt.trend_label ? ` · ${dt.trend_label}` : ''}\n${cleanDesc ? `【读者原话诉求】${cleanDesc.slice(0, 220)}\n` : ''}${sbooks ? `【读者点名参考同款】${sbooks}` : ''}`,
                        },
                      })
                    );
                    setDetailTopic(null);
                    onToast('已带入书荒需求与参考同款，正在打开 5 步立项向导...');
                  }}
                  className="inline-flex items-center gap-1 rounded-lg border border-sky-500/40 bg-sky-500/10 px-2.5 py-1.5 text-xs font-medium text-sky-400 hover:bg-sky-500/20 transition cursor-pointer"
                >
                  <Plus className="w-3.5 h-3.5" />
                  带入5步立项
                </button>
                <button
                  type="button"
                  disabled={creatingProj}
                  onClick={() => void handleCreateProjectFromTopic(dt)}
                  className="inline-flex items-center gap-1 rounded-lg border border-emerald-500/40 bg-emerald-500/10 px-2.5 py-1.5 text-xs font-medium text-emerald-400 hover:bg-emerald-500/20 disabled:opacity-50 transition cursor-pointer"
                >
                  {creatingProj ? <Loader2 className="w-3.5 h-3.5 animate-spin" /> : <Plus className="w-3.5 h-3.5" />}
                  一键立项建书
                </button>
                <button
                  type="button"
                  onClick={() => {
                    setDetailTopic(null);
                    onJumpToSearch(extractSearchHint(dt.title));
                  }}
                  className="inline-flex items-center gap-1 rounded-lg border border-slate-800 bg-slate-950 px-2.5 py-1.5 text-xs text-slate-200 hover:border-slate-700 transition cursor-pointer"
                >
                  <Search className="w-3.5 h-3.5" />
                  搜同类爆款书
                </button>
                {dt.topic_url && (
                  <a
                    href={dt.topic_url}
                    target="_blank"
                    rel="noreferrer"
                    className="inline-flex items-center gap-1 rounded-lg border border-slate-800 bg-slate-950 px-2.5 py-1.5 text-xs text-slate-300 hover:text-[#fa6725] hover:border-slate-700 transition"
                  >
                    <ExternalLink className="w-3.5 h-3.5" />
                    打开原网页
                  </a>
                )}
              </>
            }
          >
            <div className="space-y-4">
              {/* Top Overview with optional Cover */}
              <div className="flex items-start gap-4">
                {coverUrl ? (
                  <img
                    src={coverUrl}
                    alt={dt.title}
                    className="w-20 h-28 rounded-lg object-cover border border-slate-800 shrink-0"
                    onError={(e) => {
                      e.currentTarget.style.display = 'none';
                    }}
                  />
                ) : null}
                <div className="flex-1 min-w-0 space-y-3">
                  <div className="grid grid-cols-2 sm:grid-cols-4 gap-2">
                    <div className="rounded-lg border border-slate-800 bg-slate-950 p-2.5">
                      <div className="text-[10px] text-slate-500">拯救书荒人数</div>
                      <div className="text-sm font-bold text-[#fa6725] tabular-nums mt-0.5">
                        {cleanCountLabel(dt.saved_count_text, dt.saved_count, 'saved')}
                      </div>
                      {dt.saved_delta > 0 && (
                        <div className="text-[10px] text-emerald-400">+{formatCompact(dt.saved_delta)}</div>
                      )}
                    </div>
                    <div className="rounded-lg border border-slate-800 bg-slate-950 p-2.5">
                      <div className="text-[10px] text-slate-500">讨论帖子数</div>
                      <div className="text-sm font-bold text-sky-400 tabular-nums mt-0.5">
                        {cleanCountLabel(dt.post_count_text, dt.post_count, 'posts')}
                      </div>
                      {dt.post_delta > 0 && (
                        <div className="text-[10px] text-emerald-400">+{formatCompact(dt.post_delta)}</div>
                      )}
                    </div>
                    <div className="rounded-lg border border-slate-800 bg-slate-950 p-2.5">
                      <div className="text-[10px] text-slate-500">综合热度分</div>
                      <div className="text-sm font-bold text-amber-400 tabular-nums mt-0.5">
                        {cleanCountLabel(dt.heat_text, Math.round(dt.heat_score), 'heat')}
                      </div>
                    </div>
                    <div className="rounded-lg border border-slate-800 bg-slate-950 p-2.5">
                      <div className="text-[10px] text-slate-500">刷出频次</div>
                      <div className="text-sm font-bold text-slate-100 tabular-nums mt-0.5">{dt.seen_count} 次</div>
                    </div>
                  </div>
                  <div className="rounded-lg border border-slate-800 bg-slate-950/70 p-3 text-xs text-slate-300 leading-relaxed whitespace-pre-wrap">
                    {cleanDesc || '（原话题未填写补充描述，可直接结合标题需求与下方趋势分析策划切口）'}
                  </div>
                  {(dt.salvation_count_7d || dt.show_pv_7d || dt.retain_1day_pct || dt.with_book_ratio_pct) ? (
                    <div className="flex flex-wrap items-center gap-1.5 text-[11px] tabular-nums">
                      {dt.topic_gender && (
                        <span className="rounded-md border border-sky-500/35 bg-sky-500/10 px-2 py-0.5 text-sky-300 font-medium">
                          {dt.topic_gender}
                        </span>
                      )}
                      {dt.salvation_count_7d ? (
                        <span className="rounded-md border border-emerald-500/35 bg-emerald-500/10 px-2 py-0.5 text-emerald-400 font-medium">
                          近7日拯救 +{formatCompact(dt.salvation_count_7d, '人')}
                        </span>
                      ) : null}
                      {dt.show_pv_7d ? (
                        <span className="rounded-md border border-slate-700 bg-slate-900 px-2 py-0.5 text-slate-300">
                          官方曝光 1d/2d/7d/14d：{formatCompact(dt.show_pv_1d || 0)} / {formatCompact(dt.show_pv_2d || 0)} / {formatCompact(dt.show_pv_7d)} / {formatCompact(dt.show_pv_14d || 0)}
                          {dt.pv_week_wow_ratio ? `（周环比 ${dt.pv_week_wow_ratio}x）` : ''}
                        </span>
                      ) : null}
                      {dt.retain_1day_pct ? (
                        <span className="rounded-md border border-amber-500/35 bg-amber-500/10 px-2 py-0.5 text-amber-400">
                          次日留存 {dt.retain_1day_pct}%
                        </span>
                      ) : null}
                      {dt.with_book_ratio_pct ? (
                        <span className="rounded-md border border-slate-700 bg-slate-900 px-2 py-0.5 text-slate-300">
                          带书回复率 {dt.with_book_ratio_pct}%
                        </span>
                      ) : null}
                    </div>
                  ) : null}
                </div>
              </div>

              {/* AI Pitch Result if generated */}
              {pitch && (
                <div className="rounded-xl border border-[#fa6725]/35 bg-slate-950/80 p-4 space-y-2">
                  <div className="flex items-center justify-between text-xs font-semibold text-[#fa6725]">
                    <span>AI 定制开书立项方案（{pitch.generated_at}）</span>
                    <button
                      type="button"
                      onClick={() => {
                        navigator.clipboard.writeText(pitch.pitch_md);
                        onToast('已复制开书立项方案');
                      }}
                      className="inline-flex items-center gap-1 text-slate-400 hover:text-slate-100 cursor-pointer"
                    >
                      <Copy className="w-3 h-3" /> 复制全文
                    </button>
                  </div>
                  <MarkdownViewer content={pitch.pitch_md} />
                </div>
              )}

              {/* Historical Trend Chart & Table */}
              <div className="rounded-xl border border-slate-800 bg-slate-950/60 p-4 space-y-3">
                <div className="text-xs font-semibold text-slate-200">历史热度趋势追踪</div>
                {loadingHistoryId === dt.topic_id ? (
                  <div className="flex items-center gap-2 text-xs text-slate-400 py-2">
                    <Loader2 className="w-3.5 h-3.5 animate-spin" />
                    加载历史趋势数据...
                  </div>
                ) : (
                  <>
                    <ExpandedTrendChart history={hist} />
                    {hist.length > 0 && (
                      <div className="max-h-48 overflow-y-auto rounded-lg border border-slate-800">
                        <table className="w-full text-left text-[11px] tabular-nums">
                          <thead className="bg-slate-900 text-slate-400 sticky top-0">
                            <tr>
                              <th className="px-3 py-1.5 font-medium">采集时间</th>
                              <th className="px-3 py-1.5 font-medium">拯救书荒人数</th>
                              <th className="px-3 py-1.5 font-medium">帖子数</th>
                              <th className="px-3 py-1.5 font-medium">热度分</th>
                              <th className="px-3 py-1.5 font-medium">累计刷出</th>
                            </tr>
                          </thead>
                          <tbody className="divide-y divide-slate-800/80 text-slate-300">
                            {[...hist].reverse().slice(0, 30).map((pt, i) => (
                              <tr key={`${pt.recorded_at}_${i}`} className="hover:bg-slate-900/60">
                                <td className="px-3 py-1 text-slate-400">{pt.recorded_at}</td>
                                <td className="px-3 py-1">{cleanCountLabel(pt.saved_count_text, pt.saved_count, 'saved')}</td>
                                <td className="px-3 py-1">{cleanCountLabel(pt.post_count_text, pt.post_count, 'posts')}</td>
                                <td className="px-3 py-1">{cleanCountLabel(pt.heat_text, Math.round(pt.heat_score), 'heat')}</td>
                                <td className="px-3 py-1">{pt.seen_count ?? '-'}</td>
                              </tr>
                            ))}
                          </tbody>
                        </table>
                      </div>
                    )}
                  </>
                )}
              </div>
            </div>
          </ModalShell>
        );
      })()}
    </div>
  );
}
