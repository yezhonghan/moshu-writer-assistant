import { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import {
  Activity,
  BarChart3,
  ChevronDown,
  ChevronUp,
  Clock,
  Coins,
  Download,
  Filter,
  Layers,
  List,
  Plus,
  RefreshCw,
  RotateCcw,
  Save,
  Search,
  Sliders,
  Trash2,
} from 'lucide-react';
import { api } from '../api';
import { toast as globalToast } from '../utils/toast';
import type {
  LlmMetricsQueryParams,
  LlmMetricsSummary,
  LlmPricingContextTier,
  LlmPricingRule,
  LlmUsageLogEntry,
} from '../types';

export type ModelPricingRule = LlmPricingRule;

const PRICING_STORAGE_KEY = 'moshu:llm_model_pricing_v2';
const DEFAULT_USD_TO_CNY = 7.2;

const DEEPSEEK_V4_FLASH_PEAK_SCHEDULE = {
  enabled: true,
  mode: 'deepseek_cn_workday' as const,
  offPeakStart: '00:30',
  offPeakEnd: '08:30',
  offPeakRates: {
    inputPer1M: 1.0,
    cachedPer1M: 0.02,
    cacheCreationPer1M: 0.0,
    outputPer1M: 4.0,
  },
};

const DEFAULT_PRICING_RULES: LlmPricingRule[] = [
  {
    pattern: 'deepseek-flash',
    label: 'DeepSeek-V4.1-Flash（分时5折）',
    currency: 'CNY',
    inputPer1M: 2.0,
    cachedPer1M: 0.04,
    cacheCreationPer1M: 0.0,
    outputPer1M: 8.0,
    peakSchedule: DEEPSEEK_V4_FLASH_PEAK_SCHEDULE,
  },
  {
    pattern: 'deepseek-v4-flash',
    label: 'DeepSeek-V4-Flash（旧别名·分时5折）',
    currency: 'CNY',
    inputPer1M: 2.0,
    cachedPer1M: 0.04,
    cacheCreationPer1M: 0.0,
    outputPer1M: 8.0,
    peakSchedule: DEEPSEEK_V4_FLASH_PEAK_SCHEDULE,
  },
  {
    pattern: 'deepseek-v4-pro',
    label: 'DeepSeek-V4-Pro（分时5折）',
    currency: 'CNY',
    inputPer1M: 9.0,
    cachedPer1M: 0.3,
    cacheCreationPer1M: 0.0,
    outputPer1M: 27.0,
    peakSchedule: {
      enabled: true,
      mode: 'deepseek_cn_workday',
      offPeakStart: '00:30',
      offPeakEnd: '08:30',
      offPeakRates: {
        inputPer1M: 4.5,
        cachedPer1M: 0.15,
        cacheCreationPer1M: 0.0,
        outputPer1M: 13.5,
      },
    },
  },
  {
    pattern: 'deepseek-reasoner',
    label: 'DeepSeek Reasoner（兼容V4-Flash·分时5折）',
    currency: 'CNY',
    inputPer1M: 2.0,
    cachedPer1M: 0.04,
    cacheCreationPer1M: 0.0,
    outputPer1M: 8.0,
    peakSchedule: DEEPSEEK_V4_FLASH_PEAK_SCHEDULE,
  },
  {
    pattern: 'deepseek-chat',
    label: 'DeepSeek Chat（兼容V4-Flash·分时5折）',
    currency: 'CNY',
    inputPer1M: 2.0,
    cachedPer1M: 0.04,
    cacheCreationPer1M: 0.0,
    outputPer1M: 8.0,
    peakSchedule: DEEPSEEK_V4_FLASH_PEAK_SCHEDULE,
  },
  {
    pattern: 'qwen-flash',
    label: '通义 Qwen-Flash（输入长度阶梯）',
    currency: 'CNY',
    inputPer1M: 0.15,
    cachedPer1M: 0.03,
    cacheCreationPer1M: 0.188,
    outputPer1M: 1.5,
    contextTiers: [
      { label: '≤128K', maxPromptTokens: 128000, inputPer1M: 0.15, cachedPer1M: 0.03, cacheCreationPer1M: 0.188, outputPer1M: 1.5 },
      { label: '128K–256K', maxPromptTokens: 256000, inputPer1M: 0.3, cachedPer1M: 0.06, cacheCreationPer1M: 0.375, outputPer1M: 3.0 },
      { label: '256K–1M', maxPromptTokens: 1000000, inputPer1M: 0.6, cachedPer1M: 0.12, cacheCreationPer1M: 0.75, outputPer1M: 6.0 },
    ],
  },
  {
    pattern: 'qwen-plus',
    label: '通义 Qwen-Plus（输入长度阶梯）',
    currency: 'CNY',
    inputPer1M: 0.8,
    cachedPer1M: 0.16,
    cacheCreationPer1M: 1.0,
    outputPer1M: 2.0,
    contextTiers: [
      { label: '≤128K', maxPromptTokens: 128000, inputPer1M: 0.8, cachedPer1M: 0.16, cacheCreationPer1M: 1.0, outputPer1M: 2.0 },
      { label: '128K–256K', maxPromptTokens: 256000, inputPer1M: 2.4, cachedPer1M: 0.48, cacheCreationPer1M: 3.0, outputPer1M: 6.0 },
      { label: '256K–1M', maxPromptTokens: 1000000, inputPer1M: 4.8, cachedPer1M: 0.96, cacheCreationPer1M: 6.0, outputPer1M: 12.0 },
    ],
  },
  { pattern: 'qwen-max', label: '通义 Qwen-Max', currency: 'CNY', inputPer1M: 2.4, cachedPer1M: 0.48, cacheCreationPer1M: 3.0, outputPer1M: 9.6 },
  { pattern: 'qwen-turbo', label: '通义 Qwen-Turbo', currency: 'CNY', inputPer1M: 0.3, cachedPer1M: 0.06, cacheCreationPer1M: 0.375, outputPer1M: 0.6 },
  { pattern: 'qwen3', label: '通义 Qwen3', currency: 'CNY', inputPer1M: 0.8, cachedPer1M: 0.16, cacheCreationPer1M: 1.0, outputPer1M: 2.4 },
  { pattern: 'glm-4-flash', label: '智谱 GLM-4-Flash', currency: 'CNY', inputPer1M: 0.1, cachedPer1M: 0.05, cacheCreationPer1M: 0.0, outputPer1M: 0.1 },
  { pattern: 'glm-4', label: '智谱 GLM-4 / Plus', currency: 'CNY', inputPer1M: 5.0, cachedPer1M: 1.0, cacheCreationPer1M: 0.0, outputPer1M: 5.0 },
  { pattern: 'moonshot', label: 'Kimi Moonshot', currency: 'CNY', inputPer1M: 12.0, cachedPer1M: 3.0, cacheCreationPer1M: 0.0, outputPer1M: 12.0 },
  { pattern: 'kimi', label: 'Kimi K2', currency: 'CNY', inputPer1M: 4.0, cachedPer1M: 1.0, cacheCreationPer1M: 0.0, outputPer1M: 16.0 },
  { pattern: 'doubao', label: '豆包 Doubao', currency: 'CNY', inputPer1M: 0.8, cachedPer1M: 0.16, cacheCreationPer1M: 0.0, outputPer1M: 2.0 },
  { pattern: 'gpt-4o-mini', label: 'GPT-4o Mini', currency: 'CNY', inputPer1M: 1.1, cachedPer1M: 0.55, cacheCreationPer1M: 0.0, outputPer1M: 4.4 },
  { pattern: 'gpt-4o', label: 'GPT-4o', currency: 'CNY', inputPer1M: 18.0, cachedPer1M: 9.0, cacheCreationPer1M: 0.0, outputPer1M: 72.0 },
  { pattern: 'claude-3-7', label: 'Claude 3.7 Sonnet', currency: 'CNY', inputPer1M: 21.6, cachedPer1M: 2.16, cacheCreationPer1M: 27.0, outputPer1M: 108.0 },
  { pattern: 'claude-3-5', label: 'Claude 3.5 Sonnet', currency: 'CNY', inputPer1M: 21.6, cachedPer1M: 2.16, cacheCreationPer1M: 27.0, outputPer1M: 108.0 },
  { pattern: 'gemini-2.5-pro', label: 'Gemini 2.5 Pro', currency: 'CNY', inputPer1M: 9.0, cachedPer1M: 2.25, cacheCreationPer1M: 0.0, outputPer1M: 72.0 },
  { pattern: 'gemini-2.5-flash', label: 'Gemini 2.5 Flash', currency: 'CNY', inputPer1M: 1.1, cachedPer1M: 0.28, cacheCreationPer1M: 0.0, outputPer1M: 4.4 },
  { pattern: 'bge-m3', label: 'Embedding (BGE-M3)', currency: 'CNY', inputPer1M: 0.07, cachedPer1M: 0.07, cacheCreationPer1M: 0.0, outputPer1M: 0.0 },
  { pattern: 'text-embedding', label: 'OpenAI Embedding', currency: 'CNY', inputPer1M: 0.15, cachedPer1M: 0.15, cacheCreationPer1M: 0.0, outputPer1M: 0.0 },
];

function loadLocalPricingRules(): LlmPricingRule[] {
  try {
    const raw = localStorage.getItem(PRICING_STORAGE_KEY);
    if (raw) {
      const parsed = JSON.parse(raw);
      if (Array.isArray(parsed) && parsed.length > 0) {
        return parsed.filter((x) => x && typeof x.pattern === 'string') as LlmPricingRule[];
      }
    }
  } catch {}
  return DEFAULT_PRICING_RULES;
}

function inspectRawUsageCacheState(rawUsageJson?: string): 'explicit_zero' | 'has_cache' | 'missing_field' | 'no_raw' {
  if (!rawUsageJson || !rawUsageJson.trim()) return 'no_raw';
  try {
    const obj = JSON.parse(rawUsageJson);
    if (!obj || typeof obj !== 'object') return 'no_raw';
    const pDet = obj.prompt_tokens_details || obj.input_tokens_details;
    const hasField =
      'prompt_cache_hit_tokens' in obj ||
      'cache_read_input_tokens' in obj ||
      'cached_tokens' in obj ||
      (pDet && typeof pDet === 'object' && ('cached_tokens' in pDet || 'cache_read_input_tokens' in pDet));
    if (!hasField) return 'missing_field';
    const val = Number(
      (pDet && (pDet.cached_tokens ?? pDet.cache_read_input_tokens)) ??
        obj.prompt_cache_hit_tokens ??
        obj.cache_read_input_tokens ??
        obj.cached_tokens ??
        0
    );
    return val > 0 ? 'has_cache' : 'explicit_zero';
  } catch {
    return 'no_raw';
  }
}

function matchPricing(model: string, rules: ModelPricingRule[]): ModelPricingRule | null {
  const low = (model || '').trim().toLowerCase();
  if (!low) return null;
  // Exact match first, then longest substring match
  const exact = rules.find((r) => r.pattern.trim().toLowerCase() === low);
  if (exact) return exact;
  let best: ModelPricingRule | null = null;
  for (const r of rules) {
    const p = r.pattern.trim().toLowerCase();
    if (!p) continue;
    if (low.includes(p)) {
      if (!best || p.length > best.pattern.length) best = r;
    }
  }
  return best;
}

function calcCostRmb(
  model: string,
  promptTokens: number,
  cachedTokens: number,
  completionTokens: number,
  rules: LlmPricingRule[],
  cacheCreationTokens = 0,
  reasoningTokens = 0
): { cost: number; saved: number; matched: boolean } {
  const rule = matchPricing(model, rules);
  if (!rule) return { cost: 0, saved: 0, matched: false };
  const fx = (rule.currency || 'CNY').toUpperCase() === 'USD' ? DEFAULT_USD_TO_CNY : 1.0;
  const safeCached = Math.min(Math.max(0, cachedTokens), Math.max(0, promptTokens));
  const uncached = Math.max(0, promptTokens - safeCached);
  const safeReas = Math.min(Math.max(0, reasoningTokens), Math.max(0, completionTokens));
  const visOut = Math.max(0, completionTokens - safeReas);
  const inP = Math.max(0, rule.inputPer1M || 0) * fx;
  const caP = Math.max(0, rule.cachedPer1M || 0) * fx;
  const ccP = Math.max(0, rule.cacheCreationPer1M || 0) * fx;
  const outP = Math.max(0, rule.outputPer1M || 0) * fx;
  const reasP = rule.reasoningPer1M != null ? Math.max(0, rule.reasoningPer1M) * fx : outP;
  const cost =
    (uncached * inP +
      safeCached * caP +
      Math.max(0, cacheCreationTokens) * ccP +
      visOut * outP +
      safeReas * reasP) /
    1_000_000;
  const saved = (safeCached * Math.max(0, inP - caP)) / 1_000_000;
  return { cost, saved, matched: true };
}

function fmtTokens(n: number | undefined): string {
  const v = Number(n || 0);
  if (v >= 1_000_000) return `${(v / 1_000_000).toFixed(2)}M`;
  if (v >= 10_000) return `${(v / 1_000).toFixed(1)}K`;
  return v.toLocaleString();
}

function fmtRmb(v: number): string {
  if (v <= 0) return '¥0.00';
  if (v < 0.01) return `¥${v.toFixed(4)}`;
  return `¥${v.toFixed(2)}`;
}

type ViewTab = 'models' | 'scenes' | 'daily' | 'logs' | 'pricing';

export function LlmUsagePanel() {
  const [data, setData] = useState<LlmMetricsSummary | null>(null);
  const [loading, setLoading] = useState(false);
  const [lastUpdatedAt, setLastUpdatedAt] = useState<string>('');
  const [activeTab, setActiveTab] = useState<ViewTab>('models');

  // Filters
  const [days, setDays] = useState<number>(30); // 1 | 7 | 30 | 0 (all)
  const [modelFilter, setModelFilter] = useState<string>('all');
  const [categoryFilter, setCategoryFilter] = useState<string>('all');
  const [sceneFilter, setSceneFilter] = useState<string>('all');
  const [tierFilter, setTierFilter] = useState<string>('all');
  const [statusFilter, setStatusFilter] = useState<string>('all');
  const [searchInput, setSearchInput] = useState<string>('');
  const [searchQuery, setSearchQuery] = useState<string>('');
  const [offset, setOffset] = useState<number>(0);
  const [expandedLogIds, setExpandedLogIds] = useState<Record<number, boolean>>({});
  const pageSize = 50;

  // Custom pricing state (synced with backend DB `/api/settings/llm-pricing`)
  const [pricingRules, setPricingRules] = useState<LlmPricingRule[]>(() => loadLocalPricingRules());
  const [pricingDirty, setPricingDirty] = useState(false);
  const [savingPricing, setSavingPricing] = useState(false);
  const [expandedRulePatterns, setExpandedRulePatterns] = useState<Record<string, boolean>>({});
  const [newPattern, setNewPattern] = useState('');
  const [newLabel, setNewLabel] = useState('');
  const [newCurrency, setNewCurrency] = useState<'CNY' | 'USD'>('CNY');
  const [newInPrice, setNewInPrice] = useState('2.0');
  const [newCachePrice, setNewCachePrice] = useState('0.04');
  const [newOutPrice, setNewOutPrice] = useState('8.0');

  const mountedRef = useRef(true);

  const queryParams = useMemo<LlmMetricsQueryParams>(
    () => ({
      limit: pageSize,
      offset,
      days: days > 0 ? days : undefined,
      model: modelFilter !== 'all' ? modelFilter : undefined,
      category: categoryFilter !== 'all' ? categoryFilter : undefined,
      scene: sceneFilter !== 'all' ? sceneFilter : undefined,
      tier: tierFilter !== 'all' ? tierFilter : undefined,
      status: statusFilter !== 'all' ? statusFilter : undefined,
      q: searchQuery || undefined,
    }),
    [offset, days, modelFilter, categoryFilter, sceneFilter, tierFilter, statusFilter, searchQuery]
  );

  const loadData = useCallback(async (manual = false) => {
    setLoading(true);
    try {
      const res = await api.getLlmMetrics(queryParams);
      if (mountedRef.current) {
        setData(res);
        const now = new Date();
        setLastUpdatedAt(`${String(now.getHours()).padStart(2, '0')}:${String(now.getMinutes()).padStart(2, '0')}:${String(now.getSeconds()).padStart(2, '0')}`);
        if (manual) globalToast.success('已刷新 AI 调用与成本数据');
      }
    } catch (err) {
      if (mountedRef.current) {
        globalToast.error(`加载 AI 调用记录失败：${(err as Error).message}`);
      }
    } finally {
      if (mountedRef.current) setLoading(false);
    }
  }, [queryParams]);

  useEffect(() => {
    mountedRef.current = true;
    void loadData();
    return () => {
      mountedRef.current = false;
    };
  }, [loadData]);

  useEffect(() => {
    api
      .getLlmPricingRules()
      .then((res) => {
        if (mountedRef.current && Array.isArray(res.rules) && res.rules.length > 0) {
          setPricingRules(res.rules);
          setPricingDirty(false);
          try {
            localStorage.setItem(PRICING_STORAGE_KEY, JSON.stringify(res.rules));
          } catch {}
        }
      })
      .catch(() => {});
  }, []);

  const updateLocalPricing = (next: LlmPricingRule[]) => {
    setPricingRules(next);
    setPricingDirty(true);
    try {
      localStorage.setItem(PRICING_STORAGE_KEY, JSON.stringify(next));
    } catch {}
  };

  const persistPricing = async (rulesToSave: LlmPricingRule[], toastMsg?: string) => {
    setSavingPricing(true);
    try {
      const res = await api.saveLlmPricingRules(rulesToSave);
      if (mountedRef.current) {
        const finalRules = res.rules && res.rules.length > 0 ? res.rules : rulesToSave;
        setPricingRules(finalRules);
        setPricingDirty(false);
        try {
          localStorage.setItem(PRICING_STORAGE_KEY, JSON.stringify(finalRules));
        } catch {}
      }
      await loadData();
      globalToast.success(toastMsg || '模型单价规则已保存，并已按新规则重算全部成本');
    } catch (err) {
      globalToast.error(`保存单价失败：${(err as Error).message}`);
    } finally {
      if (mountedRef.current) setSavingPricing(false);
    }
  };

  // Prefer backend's exact per-call evaluated cost (supports peak/off-peak & context tiers)
  const costSummary = useMemo(() => {
    if (data && typeof data.estimated_cost_rmb === 'number') {
      return {
        totalCost: data.estimated_cost_rmb,
        totalSaved: data.cache_saved_rmb ?? 0,
        offPeakSaved: data.off_peak_saved_rmb ?? 0,
        unmatchedModels: data.unmatched_models ?? [],
      };
    }
    const models = data?.by_model || [];
    let totalCost = 0;
    let totalSaved = 0;
    const unmatchedModels: string[] = [];
    for (const m of models) {
      const r = calcCostRmb(
        m.model,
        m.prompt_tokens,
        m.cached_tokens,
        m.completion_tokens,
        pricingRules,
        m.cache_creation_tokens,
        m.reasoning_tokens
      );
      if (r.matched) {
        totalCost += r.cost;
        totalSaved += r.saved;
      } else if (m.model && m.model !== '(unknown)') {
        unmatchedModels.push(m.model);
      }
    }
    return { totalCost, totalSaved, offPeakSaved: 0, unmatchedModels };
  }, [data, pricingRules]);

  const handleResetFilters = () => {
    setDays(30);
    setModelFilter('all');
    setCategoryFilter('all');
    setSceneFilter('all');
    setTierFilter('all');
    setStatusFilter('all');
    setSearchInput('');
    setSearchQuery('');
    setOffset(0);
  };

  const handleExport = (fmt: 'csv' | 'json') => {
    const url = api.getLlmMetricsExportUrl(fmt, queryParams);
    const a = document.createElement('a');
    a.href = url;
    a.download = `moshu_ai_usage.${fmt}`;
    a.click();
    globalToast.success(`正在导出 ${fmt.toUpperCase()} 调用记录...`);
  };

  const handleClear = async (keepDays?: number) => {
    const tip = keepDays
      ? `确定清理 ${keepDays} 天前的历史 AI 调用记录吗？`
      : '确定清空本地全部 AI 调用记录吗？此操作不可恢复。';
    if (!window.confirm(tip)) return;
    try {
      const res = await api.clearLlmMetrics(keepDays);
      globalToast.success(`已清理 ${res.deleted} 条调用记录`);
      setOffset(0);
      await loadData();
    } catch (err) {
      globalToast.error(`清理失败：${(err as Error).message}`);
    }
  };

  const items: LlmUsageLogEntry[] = data?.items || data?.recent || [];
  const totalFiltered = data?.total_filtered ?? data?.total_calls ?? 0;
  const totalPages = Math.max(1, Math.ceil(totalFiltered / pageSize));
  const curPage = Math.floor(offset / pageSize) + 1;

  const byModel = data?.by_model || [];
  const byScene = data?.by_scene || [];
  const byCategory = data?.by_category || [];
  const byDay = data?.by_day || [];
  const maxDayTokens = Math.max(1, ...byDay.map((d) => d.total_tokens || 0));

  return (
    <div className="rounded-xl border border-slate-800 bg-slate-900 p-5 space-y-4">
      {/* Header */}
      <div className="flex flex-wrap items-center justify-between gap-3">
        <div className="flex items-center gap-2">
          <Coins className="w-4 h-4 text-amber-400" />
          <div>
            <div className="text-sm font-semibold text-slate-100">AI 调用记录与成本分析</div>
            <div className="text-[11px] text-slate-500">
              本地持久化记录全站所有 AI 调用（场景 / 模型 / 输入 / 输出 / 缓存命中 / 推理思考 Token），支持导出核算成本
            </div>
          </div>
        </div>
        <div className="flex flex-wrap items-center gap-1.5">
          <button
            type="button"
            disabled={loading}
            onClick={() => void loadData(true)}
            title={lastUpdatedAt ? `上次刷新：${lastUpdatedAt}` : '点击刷新最新调用与成本数据'}
            className="inline-flex items-center gap-1 rounded-lg border border-slate-800 bg-slate-950 px-2.5 py-1 text-[11px] text-slate-300 hover:text-slate-100 hover:border-slate-700 disabled:opacity-55 cursor-pointer"
          >
            <RefreshCw className={`w-3 h-3 ${loading ? 'animate-spin' : ''}`} />
            {loading ? '刷新中...' : '刷新'}
          </button>
          <button
            type="button"
            onClick={() => handleExport('csv')}
            className="inline-flex items-center gap-1 rounded-lg border border-slate-800 bg-slate-950 px-2.5 py-1 text-[11px] text-slate-300 hover:text-slate-100 hover:border-slate-700 cursor-pointer"
          >
            <Download className="w-3 h-3" />
            导出 CSV
          </button>
          <button
            type="button"
            onClick={() => handleExport('json')}
            className="inline-flex items-center gap-1 rounded-lg border border-slate-800 bg-slate-950 px-2.5 py-1 text-[11px] text-slate-300 hover:text-slate-100 hover:border-slate-700 cursor-pointer"
          >
            <Download className="w-3 h-3" />
            JSON
          </button>
          <button
            type="button"
            onClick={() => void handleClear(30)}
            className="inline-flex items-center gap-1 rounded-lg border border-slate-800 bg-slate-950 px-2.5 py-1 text-[11px] text-slate-400 hover:text-amber-400 hover:border-amber-500/40 cursor-pointer"
          >
            清30天前
          </button>
          <button
            type="button"
            onClick={() => void handleClear()}
            className="inline-flex items-center gap-1 rounded-lg border border-slate-800 bg-slate-950 px-2.5 py-1 text-[11px] text-slate-400 hover:text-rose-400 hover:border-rose-500/40 cursor-pointer"
          >
            <Trash2 className="w-3 h-3" />
            清空
          </button>
        </div>
      </div>

      {/* Time range & Filters */}
      <div className="rounded-lg border border-slate-800/90 bg-slate-950/70 p-3 space-y-2.5">
        <div className="flex flex-wrap items-center justify-between gap-2">
          <div className="inline-flex items-center rounded-lg border border-slate-800 bg-slate-900 p-0.5 gap-0.5">
            {(
              [
                [1, '今日'],
                [7, '近 7 天'],
                [30, '近 30 天'],
                [0, '全部记录'],
              ] as const
            ).map(([dVal, lbl]) => (
              <button
                key={dVal}
                type="button"
                onClick={() => {
                  setDays(dVal);
                  setOffset(0);
                }}
                className={`rounded-md px-2.5 py-1 text-[11px] transition cursor-pointer ${
                  days === dVal
                    ? 'bg-slate-100 text-slate-950 font-semibold'
                    : 'text-slate-400 hover:text-slate-100'
                }`}
              >
                {lbl}
              </button>
            ))}
          </div>

          <div className="flex items-center gap-1.5">
            <div className="relative">
              <Search className="w-3 h-3 text-slate-500 absolute left-2.5 top-1/2 -translate-y-1/2 pointer-events-none" />
              <input
                type="text"
                value={searchInput}
                onChange={(e) => setSearchInput(e.target.value)}
                onKeyDown={(e) => {
                  if (e.key === 'Enter') {
                    setSearchQuery(searchInput.trim());
                    setOffset(0);
                  }
                }}
                placeholder="搜模型 / 场景 / 书名备注..."
                className="rounded-lg border border-slate-800 bg-slate-900 pl-7 pr-2.5 py-1 text-[11px] text-slate-200 placeholder:text-slate-500 w-48"
              />
            </div>
            <button
              type="button"
              onClick={() => {
                setSearchQuery(searchInput.trim());
                setOffset(0);
              }}
              className="rounded-lg border border-slate-800 bg-slate-900 px-2.5 py-1 text-[11px] text-slate-300 hover:text-slate-100 cursor-pointer"
            >
              查询
            </button>
            <button
              type="button"
              onClick={handleResetFilters}
              title="重置筛选"
              className="rounded-lg border border-slate-800 bg-slate-900 px-2 py-1 text-[11px] text-slate-400 hover:text-slate-100 cursor-pointer"
            >
              <RotateCcw className="w-3 h-3" />
            </button>
          </div>
        </div>

        <div className="grid grid-cols-2 md:grid-cols-5 gap-2">
          <select
            value={modelFilter}
            onChange={(e) => {
              setModelFilter(e.target.value);
              setOffset(0);
            }}
            className="rounded-lg border border-slate-800 bg-slate-900 px-2.5 py-1.5 text-[11px] text-slate-200"
          >
            <option value="all">全部模型</option>
            {(data?.filter_options?.models || []).map((m) => (
              <option key={m} value={m}>
                {m}
              </option>
            ))}
          </select>

          <select
            value={categoryFilter}
            onChange={(e) => {
              setCategoryFilter(e.target.value);
              setSceneFilter('all');
              setOffset(0);
            }}
            className="rounded-lg border border-slate-800 bg-slate-900 px-2.5 py-1.5 text-[11px] text-slate-200"
          >
            <option value="all">全部业务大类</option>
            {(data?.filter_options?.categories || []).map((c) => (
              <option key={c} value={c}>
                {c}
              </option>
            ))}
          </select>

          <select
            value={sceneFilter}
            onChange={(e) => {
              setSceneFilter(e.target.value);
              setOffset(0);
            }}
            className="rounded-lg border border-slate-800 bg-slate-900 px-2.5 py-1.5 text-[11px] text-slate-200"
          >
            <option value="all">全部调用场景</option>
            {(data?.filter_options?.scenes || [])
              .filter((s) => categoryFilter === 'all' || s.category === categoryFilter)
              .map((s) => (
                <option key={s.scene} value={s.scene}>
                  {s.label} ({s.scene})
                </option>
              ))}
          </select>

          <select
            value={tierFilter}
            onChange={(e) => {
              setTierFilter(e.target.value);
              setOffset(0);
            }}
            className="rounded-lg border border-slate-800 bg-slate-900 px-2.5 py-1.5 text-[11px] text-slate-200"
          >
            <option value="all">全部模型档位</option>
            <option value="architect">T1 架构 (architect)</option>
            <option value="writer">T2 主力 (writer)</option>
            <option value="fast">T3 极速 (fast)</option>
            <option value="embedding">E1 向量 (embedding)</option>
          </select>

          <select
            value={statusFilter}
            onChange={(e) => {
              setStatusFilter(e.target.value);
              setOffset(0);
            }}
            className="rounded-lg border border-slate-800 bg-slate-900 px-2.5 py-1.5 text-[11px] text-slate-200"
          >
            <option value="all">全部状态</option>
            <option value="ok">仅成功</option>
            <option value="error">仅失败</option>
          </select>
        </div>
      </div>

      {/* KPI Summary Cards */}
      {data && (
        <div className="grid grid-cols-2 md:grid-cols-4 gap-2.5">
          <div className="rounded-lg border border-slate-800 bg-slate-950 p-3">
            <div className="text-[11px] text-slate-500">总调用 / 成功率 / 均耗</div>
            <div className="mt-1 text-sm font-semibold text-slate-100 tabular-nums">
              {data.total_calls.toLocaleString()} 次 · {Math.round(data.success_rate * 100)}%
            </div>
            <div className="mt-0.5 text-[10px] text-slate-500 tabular-nums">
              平均 {(data.avg_latency_ms / 1000).toFixed(2)}s
              {(data.failed_calls ?? 0) > 0 ? (
                <span className="ml-1.5 text-rose-400">失败 {data.failed_calls}</span>
              ) : null}
            </div>
          </div>

          <div className="rounded-lg border border-slate-800 bg-slate-950 p-3">
            <div className="text-[11px] text-slate-500">累计总 Token（输入 / 输出）</div>
            <div className="mt-1 text-sm font-semibold text-slate-100 tabular-nums">
              {fmtTokens(data.total_tokens ?? data.total_prompt_tokens + data.total_completion_tokens)}
            </div>
            <div className="mt-0.5 text-[10px] text-slate-400 tabular-nums">
              入 {fmtTokens(data.total_prompt_tokens)} · 出 {fmtTokens(data.total_completion_tokens)}
              {(data.total_reasoning_tokens ?? 0) > 0
                ? ` · 思考 ${fmtTokens(data.total_reasoning_tokens)}`
                : ''}
            </div>
          </div>

          <div className="rounded-lg border border-slate-800 bg-slate-950 p-3">
            <div className="text-[11px] text-slate-500">Prompt 缓存命中率</div>
            <div className="mt-1 text-sm font-semibold text-emerald-400 tabular-nums">
              {(data.cache_hit_ratio * 100).toFixed(1)}%
            </div>
            <div className="mt-0.5 text-[10px] text-slate-400 tabular-nums">
              命中 {fmtTokens(data.total_cached_tokens)} · 未命中 {fmtTokens(data.total_uncached_prompt_tokens ?? Math.max(0, data.total_prompt_tokens - data.total_cached_tokens))}
              {(data.total_cache_creation_tokens ?? 0) > 0
                ? ` · 写 ${fmtTokens(data.total_cache_creation_tokens)}`
                : ''}
            </div>
          </div>

          <div className="rounded-lg border border-slate-800 bg-slate-950 p-3">
            <div className="text-[11px] text-slate-500">估算总成本（含分时/长度阶梯）</div>
            <div className="mt-1 text-sm font-semibold text-amber-400 tabular-nums">
              {fmtRmb(costSummary.totalCost)}
            </div>
            <div className="mt-0.5 text-[10px] text-slate-400 tabular-nums flex flex-wrap items-center gap-x-1.5">
              {costSummary.totalSaved > 0 && (
                <span className="text-emerald-400">缓存省 {fmtRmb(costSummary.totalSaved)}</span>
              )}
              {costSummary.offPeakSaved > 0 && (
                <span className="text-sky-400">空闲省 {fmtRmb(costSummary.offPeakSaved)}</span>
              )}
              {costSummary.totalSaved <= 0 && costSummary.offPeakSaved <= 0 && (
                <span>可在「单价配置」自定义</span>
              )}
              {costSummary.unmatchedModels.length > 0 && (
                <span className="text-amber-300" title={`未配置单价模型：${costSummary.unmatchedModels.join(', ')}`}>
                  (含{costSummary.unmatchedModels.length}未定价)
                </span>
              )}
            </div>
          </div>
        </div>
      )}

      {/* Category quick chips */}
      {byCategory.length > 0 && (
        <div className="flex flex-wrap items-center gap-1.5 text-[11px]">
          <Filter className="w-3 h-3 text-slate-500" />
          <span className="text-slate-500">业务大类分布：</span>
          {byCategory.map((c) => {
            const active = categoryFilter === c.category;
            return (
              <button
                key={c.category}
                type="button"
                onClick={() => {
                  setCategoryFilter(active ? 'all' : c.category);
                  setSceneFilter('all');
                  setOffset(0);
                }}
                className={`rounded-md border px-2 py-0.5 tabular-nums transition cursor-pointer ${
                  active
                    ? 'border-amber-400/60 bg-amber-400/15 text-amber-300'
                    : 'border-slate-800 bg-slate-950 text-slate-300 hover:border-slate-700'
                }`}
              >
                {c.category} · {c.calls}次 ({fmtTokens(c.total_tokens)})
              </button>
            );
          })}
        </div>
      )}

      {/* View Switcher Tabs */}
      <div className="flex flex-wrap items-center justify-between gap-2 border-b border-slate-800 pb-2">
        <div className="inline-flex items-center gap-1 rounded-lg border border-slate-800 bg-slate-950 p-0.5">
          {(
            [
              ['models', '按模型汇总', Layers],
              ['scenes', '按场景汇总', Activity],
              ['daily', '按日趋势', BarChart3],
              ['logs', `调用流水 (${totalFiltered})`, List],
              ['pricing', '单价配置', Sliders],
            ] as const
          ).map(([id, label, Icon]) => (
            <button
              key={id}
              type="button"
              onClick={() => setActiveTab(id)}
              className={`inline-flex items-center gap-1.5 rounded-md px-2.5 py-1 text-[11px] transition cursor-pointer ${
                activeTab === id
                  ? 'bg-slate-800 text-slate-100 font-medium'
                  : 'text-slate-400 hover:text-slate-100'
              }`}
            >
              <Icon className="w-3 h-3" />
              {label}
            </button>
          ))}
        </div>

        {data?.log_file_path && (
          <span className="text-[10px] text-slate-500 font-mono truncate max-w-xs" title={data.log_file_path}>
            本地双写：{data.log_file_path.split(/[\\/]/).slice(-3).join('/')}
          </span>
        )}
      </div>

      {/* Tab 1: By Model */}
      {activeTab === 'models' && (
        byModel.length > 0 ? (
          <div className="overflow-x-auto rounded-lg border border-slate-800">
            <table className="w-full text-left text-[11px]">
              <thead className="bg-slate-950 text-slate-400 border-b border-slate-800">
                <tr>
                  <th className="px-3 py-2 font-medium">模型 / 档位</th>
                  <th className="px-2.5 py-2 font-medium text-right">调用 / 成功率</th>
                  <th className="px-2.5 py-2 font-medium text-right">输入(未命中)</th>
                  <th className="px-2.5 py-2 font-medium text-right">命中缓存</th>
                  <th className="px-2.5 py-2 font-medium text-right">输出(含思考)</th>
                  <th className="px-2.5 py-2 font-medium text-right">缓存率</th>
                  <th className="px-2.5 py-2 font-medium text-right">均耗</th>
                  <th className="px-3 py-2 font-medium text-right">估算成本</th>
                </tr>
              </thead>
              <tbody className="divide-y divide-slate-800/70 bg-slate-950/40 tabular-nums">
                {byModel.map((m) => {
                  const hasServerCost = typeof m.pricing_matched === 'boolean';
                  const fallback = hasServerCost
                    ? null
                    : calcCostRmb(
                        m.model,
                        m.prompt_tokens,
                        m.cached_tokens,
                        m.completion_tokens,
                        pricingRules,
                        m.cache_creation_tokens,
                        m.reasoning_tokens
                      );
                  const matched = hasServerCost ? !!m.pricing_matched : !!fallback?.matched;
                  const costVal = hasServerCost ? (m.estimated_cost_rmb ?? 0) : (fallback?.cost ?? 0);
                  const offPeakSaved = m.off_peak_saved_rmb ?? 0;
                  return (
                    <tr
                      key={m.model}
                      onClick={() => {
                        setModelFilter(m.model);
                        setOffset(0);
                        setActiveTab('logs');
                      }}
                      className="hover:bg-slate-800/40 cursor-pointer transition"
                      title="点击查看该模型的调用流水"
                    >
                      <td className="px-3 py-2">
                        <div className="font-mono font-medium text-slate-200">{m.model}</div>
                        <div className="text-[10px] text-slate-500 uppercase">{m.tiers.join(' · ')}</div>
                      </td>
                      <td className="px-2.5 py-2 text-right text-slate-300">
                        {m.calls} 次
                        <span className={`ml-1 text-[10px] ${m.success_rate < 0.95 ? 'text-amber-400' : 'text-emerald-400'}`}>
                          {Math.round(m.success_rate * 100)}%
                        </span>
                      </td>
                      <td className="px-2.5 py-2 text-right text-slate-300">
                        {m.prompt_tokens.toLocaleString()}
                        <div className="text-[10px] text-slate-500">未命中 {m.uncached_prompt_tokens.toLocaleString()}</div>
                      </td>
                      <td className="px-2.5 py-2 text-right text-emerald-400">
                        {m.cached_tokens.toLocaleString()}
                        {m.cache_creation_tokens > 0 && (
                          <div className="text-[10px] text-sky-400">写 {m.cache_creation_tokens.toLocaleString()}</div>
                        )}
                      </td>
                      <td className="px-2.5 py-2 text-right text-slate-300">
                        {m.completion_tokens.toLocaleString()}
                        {m.reasoning_tokens > 0 && (
                          <div className="text-[10px] text-violet-400">思考 {m.reasoning_tokens.toLocaleString()}</div>
                        )}
                      </td>
                      <td className="px-2.5 py-2 text-right text-emerald-400">
                        {(m.cache_hit_ratio * 100).toFixed(1)}%
                      </td>
                      <td className="px-2.5 py-2 text-right text-slate-400">
                        <div>{(m.avg_latency_ms / 1000).toFixed(2)}s</div>
                        {m.completion_tokens > 0 && m.avg_latency_ms > 0 && m.calls > 0 && (
                          <div className="text-[10px] text-sky-400">
                            {(m.completion_tokens / Math.max(0.05, (m.avg_latency_ms * m.calls) / 1000)).toFixed(1)} tok/s
                          </div>
                        )}
                      </td>
                      <td className="px-3 py-2 text-right font-medium text-amber-400">
                        {matched ? (
                          <div>
                            <div>{fmtRmb(costVal)}</div>
                            {offPeakSaved > 0 && (
                              <div className="text-[9.5px] font-normal text-sky-400">空闲省 {fmtRmb(offPeakSaved)}</div>
                            )}
                          </div>
                        ) : (
                          <span className="text-slate-500 font-normal">未定价</span>
                        )}
                      </td>
                    </tr>
                  );
                })}
              </tbody>
            </table>
          </div>
        ) : (
          <EmptyState />
        )
      )}

      {/* Tab 2: By Scene */}
      {activeTab === 'scenes' && (
        byScene.length > 0 ? (
          <div className="overflow-x-auto rounded-lg border border-slate-800">
            <table className="w-full text-left text-[11px]">
              <thead className="bg-slate-950 text-slate-400 border-b border-slate-800">
                <tr>
                  <th className="px-3 py-2 font-medium">调用场景</th>
                  <th className="px-2.5 py-2 font-medium">大类 / 模型</th>
                  <th className="px-2.5 py-2 font-medium text-right">次数</th>
                  <th className="px-2.5 py-2 font-medium text-right">输入 Token</th>
                  <th className="px-2.5 py-2 font-medium text-right">命中缓存</th>
                  <th className="px-2.5 py-2 font-medium text-right">输出 Token</th>
                  <th className="px-2.5 py-2 font-medium text-right">总 Token</th>
                  <th className="px-2.5 py-2 font-medium text-right">均耗</th>
                  <th className="px-3 py-2 font-medium text-right">估算成本</th>
                </tr>
              </thead>
              <tbody className="divide-y divide-slate-800/70 bg-slate-950/40 tabular-nums">
                {byScene.map((s) => (
                  <tr
                    key={s.scene}
                    onClick={() => {
                      setSceneFilter(s.scene);
                      setOffset(0);
                      setActiveTab('logs');
                    }}
                    className="hover:bg-slate-800/40 cursor-pointer transition"
                    title="点击查看该场景的调用流水"
                  >
                    <td className="px-3 py-2">
                      <div className="font-medium text-slate-200">{s.scene_label}</div>
                      <div className="text-[10px] font-mono text-slate-500">{s.scene}</div>
                    </td>
                    <td className="px-2.5 py-2">
                      <span className="inline-block rounded bg-slate-900 border border-slate-800 px-1.5 py-0.5 text-[10px] text-slate-300">
                        {s.scene_category}
                      </span>
                      <div className="text-[10px] font-mono text-slate-500 mt-0.5 truncate max-w-40">
                        {s.models.join(', ')}
                      </div>
                    </td>
                    <td className="px-2.5 py-2 text-right text-slate-300">
                      {s.calls}
                      {s.ok_calls < s.calls && (
                        <span className="ml-1 text-[10px] text-rose-400">({s.calls - s.ok_calls}错)</span>
                      )}
                    </td>
                    <td className="px-2.5 py-2 text-right text-slate-300">{s.prompt_tokens.toLocaleString()}</td>
                    <td className="px-2.5 py-2 text-right text-emerald-400">
                      {s.cached_tokens.toLocaleString()}
                      <span className="ml-1 text-[10px] text-slate-500">({Math.round(s.cache_hit_ratio * 100)}%)</span>
                    </td>
                    <td className="px-2.5 py-2 text-right text-slate-300">{s.completion_tokens.toLocaleString()}</td>
                    <td className="px-2.5 py-2 text-right font-medium text-slate-100">{s.total_tokens.toLocaleString()}</td>
                    <td className="px-2.5 py-2 text-right text-slate-400">
                      <div>{(s.avg_latency_ms / 1000).toFixed(2)}s</div>
                      {s.completion_tokens > 0 && s.avg_latency_ms > 0 && s.calls > 0 && (
                        <div className="text-[10px] text-sky-400">
                          {(s.completion_tokens / Math.max(0.05, (s.avg_latency_ms * s.calls) / 1000)).toFixed(1)} tok/s
                        </div>
                      )}
                    </td>
                    <td className="px-3 py-2 text-right font-medium text-amber-400">
                      {typeof s.estimated_cost_rmb === 'number' && s.estimated_cost_rmb > 0
                        ? fmtRmb(s.estimated_cost_rmb)
                        : <span className="text-slate-500 font-normal">—</span>}
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        ) : (
          <EmptyState />
        )
      )}

      {/* Tab 3: Daily Trend */}
      {activeTab === 'daily' && (
        byDay.length > 0 ? (
          <div className="space-y-3">
            <div className="rounded-lg border border-slate-800 bg-slate-950/60 p-3">
              <div className="text-[11px] text-slate-400 mb-2">每日 Token 消耗走势（绿色：命中缓存 · 琥珀：输出 · 灰蓝：未命中输入）</div>
              <div className="flex items-end gap-1.5 h-32 pt-2 overflow-x-auto">
                {byDay.map((d) => {
                  const totalH = Math.max(6, Math.round((d.total_tokens / maxDayTokens) * 100));
                  const cachePct = d.total_tokens > 0 ? (d.cached_tokens / d.total_tokens) * 100 : 0;
                  const outPct = d.total_tokens > 0 ? (d.completion_tokens / d.total_tokens) * 100 : 0;
                  return (
                    <div
                      key={d.day}
                      className="flex flex-col items-center flex-1 min-w-7 group"
                      title={`${d.day}：${d.calls}次调用 | 总 ${d.total_tokens.toLocaleString()} tok（输入 ${d.prompt_tokens.toLocaleString()} / 缓存 ${d.cached_tokens.toLocaleString()} / 输出 ${d.completion_tokens.toLocaleString()}）`}
                    >
                      <div
                        className="w-full max-w-8 rounded-t overflow-hidden flex flex-col-reverse bg-slate-700/70"
                        style={{ height: `${totalH}%` }}
                      >
                        <div className="bg-emerald-500/80" style={{ height: `${cachePct}%` }} />
                        <div className="bg-amber-400/80" style={{ height: `${outPct}%` }} />
                      </div>
                      <span className="mt-1 text-[9px] text-slate-500 font-mono">{d.day.slice(5)}</span>
                    </div>
                  );
                })}
              </div>
            </div>

            <div className="overflow-x-auto rounded-lg border border-slate-800">
              <table className="w-full text-left text-[11px]">
                <thead className="bg-slate-950 text-slate-400 border-b border-slate-800">
                  <tr>
                    <th className="px-3 py-2 font-medium">日期</th>
                    <th className="px-2.5 py-2 font-medium text-right">调用次数</th>
                    <th className="px-2.5 py-2 font-medium text-right">输入 Token</th>
                    <th className="px-2.5 py-2 font-medium text-right">命中缓存</th>
                    <th className="px-2.5 py-2 font-medium text-right">缓存命中率</th>
                    <th className="px-2.5 py-2 font-medium text-right">输出 Token</th>
                    <th className="px-2.5 py-2 font-medium text-right">总 Token</th>
                    <th className="px-3 py-2 font-medium text-right">估算成本</th>
                  </tr>
                </thead>
                <tbody className="divide-y divide-slate-800/70 bg-slate-950/40 tabular-nums">
                  {[...byDay].reverse().map((d) => (
                    <tr key={d.day} className="hover:bg-slate-800/30">
                      <td className="px-3 py-1.5 font-mono text-slate-200">{d.day}</td>
                      <td className="px-2.5 py-1.5 text-right text-slate-300">{d.calls}</td>
                      <td className="px-2.5 py-1.5 text-right text-slate-300">{d.prompt_tokens.toLocaleString()}</td>
                      <td className="px-2.5 py-1.5 text-right text-emerald-400">{d.cached_tokens.toLocaleString()}</td>
                      <td className="px-2.5 py-1.5 text-right text-emerald-400">{(d.cache_hit_ratio * 100).toFixed(1)}%</td>
                      <td className="px-2.5 py-1.5 text-right text-slate-300">{d.completion_tokens.toLocaleString()}</td>
                      <td className="px-2.5 py-1.5 text-right font-medium text-slate-100">{d.total_tokens.toLocaleString()}</td>
                      <td className="px-3 py-1.5 text-right font-medium text-amber-400">
                        {typeof d.estimated_cost_rmb === 'number' && d.estimated_cost_rmb > 0
                          ? fmtRmb(d.estimated_cost_rmb)
                          : <span className="text-slate-500 font-normal">—</span>}
                      </td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </div>
          </div>
        ) : (
          <EmptyState />
        )
      )}

      {/* Tab 4: Detailed Call Logs */}
      {activeTab === 'logs' && (
        items.length > 0 ? (
          <div className="space-y-2.5">
            <div className="rounded-lg border border-slate-800 divide-y divide-slate-800/70 bg-slate-950/50 text-[11px] max-h-[32rem] overflow-y-auto">
              {items.map((r) => {
                const hasServerEst = typeof r.pricing_matched === 'boolean';
                const fallbackEst = hasServerEst
                  ? null
                  : calcCostRmb(
                      r.model,
                      r.prompt_tokens,
                      r.cached_tokens,
                      r.completion_tokens,
                      pricingRules,
                      r.cache_creation_tokens ?? 0,
                      r.reasoning_tokens ?? 0
                    );
                const estMatched = hasServerEst ? !!r.pricing_matched : !!fallbackEst?.matched;
                const estCost = hasServerEst ? (r.estimated_cost_rmb ?? 0) : (fallbackEst?.cost ?? 0);
                const estCacheSaved = hasServerEst ? (r.cache_saved_rmb ?? 0) : (fallbackEst?.saved ?? 0);
                const estOffPeakSaved = r.off_peak_saved_rmb ?? 0;
                const pricingBadge = r.pricing_badge || '';
                const uncachedIn = Math.max(0, (r.prompt_tokens || 0) - (r.cached_tokens || 0));
                const reasoningOut = Math.max(0, r.reasoning_tokens || 0);
                const visibleOut = Math.max(0, (r.completion_tokens || 0) - reasoningOut);
                const totalTok = (r.total_tokens && r.total_tokens > 0)
                  ? r.total_tokens
                  : (r.prompt_tokens || 0) + (r.completion_tokens || 0);
                const hitPct = r.prompt_tokens > 0 ? ((r.cached_tokens || 0) / r.prompt_tokens) * 100 : 0;
                const cacheState = inspectRawUsageCacheState(r.raw_usage_json);
                const isExpanded = !!expandedLogIds[r.id];
                return (
                  <div key={r.id} className={`px-3 py-2.5 space-y-1.5 ${!r.ok ? 'bg-rose-500/5' : ''}`}>
                    <div className="flex flex-wrap items-center justify-between gap-2">
                      <div className="flex flex-wrap items-center gap-1.5 min-w-0">
                        <span className={`w-1.5 h-1.5 rounded-full shrink-0 ${r.ok ? 'bg-emerald-400' : 'bg-rose-400'}`} />
                        <span className="rounded bg-slate-900 border border-slate-800 px-1.5 py-0.5 text-[10px] text-slate-300">
                          {r.scene_category || '其他'}
                        </span>
                        <span className="font-medium text-slate-100">{r.scene_label || r.scene || '未标注场景'}</span>
                        {r.scene_detail && (
                          <span className="text-[10px] text-slate-400 truncate max-w-60" title={r.scene_detail}>
                            · {r.scene_detail}
                          </span>
                        )}
                      </div>
                      <div className="flex items-center gap-2 text-slate-500 tabular-nums shrink-0 text-[10px]">
                        <span>{(r.latency_ms / 1000).toFixed(2)}s</span>
                        {r.completion_tokens > 0 && r.latency_ms > 0 && (
                          <span className="text-sky-400">
                            {(r.completion_tokens / Math.max(0.05, r.latency_ms / 1000)).toFixed(1)} tok/s
                          </span>
                        )}
                        <span>{r.created_at.replace('T', ' ')}</span>
                        <button
                          type="button"
                          onClick={() =>
                            setExpandedLogIds((prev) => ({ ...prev, [r.id]: !prev[r.id] }))
                          }
                          className="rounded border border-slate-800 bg-slate-900 px-1.5 py-0.5 text-[10px] text-slate-400 hover:text-slate-200 cursor-pointer"
                        >
                          {isExpanded ? '收起明细' : '原始usage'}
                        </button>
                      </div>
                    </div>

                    <div className="flex flex-wrap items-center justify-between gap-2 pl-3 tabular-nums">
                      <div className="flex flex-wrap items-center gap-1.5 text-[10px]">
                        <span className="font-mono uppercase text-slate-400">{r.tier}</span>
                        <span className="font-mono text-sky-300">{r.model}</span>
                        <span className="rounded bg-slate-900 border border-slate-800 px-1 text-slate-500">
                          {r.call_type}
                        </span>
                        {r.usage_estimated ? (
                          <span
                            className="rounded bg-amber-500/10 border border-amber-500/30 px-1 text-amber-300"
                            title="上游接口未返回 usage 字段，已按字数保守估算"
                          >
                            估算
                          </span>
                        ) : null}
                      </div>

                      <div className="flex flex-wrap items-center gap-x-2.5 gap-y-1 text-[10px]">
                        <span className="text-slate-200 font-medium">总计 {totalTok.toLocaleString()}</span>
                        <span className="text-slate-300" title={`总输入 ${r.prompt_tokens.toLocaleString()} = 未命中 ${uncachedIn.toLocaleString()} + 缓存命中 ${r.cached_tokens.toLocaleString()}`}>
                          入 {r.prompt_tokens.toLocaleString()}
                          <span className="text-slate-500"> (未命中 {uncachedIn.toLocaleString()})</span>
                        </span>
                        <span
                          className={r.cached_tokens > 0 ? 'text-emerald-400 font-medium' : 'text-slate-500'}
                          title={
                            cacheState === 'missing_field'
                              ? '上游 API 原始 usage 未包含缓存字段'
                              : cacheState === 'explicit_zero'
                                ? '上游 API 明确返回 cached_tokens=0（本次未命中前缀缓存）'
                                : '命中 Prompt 缓存的输入 Token 数'
                          }
                        >
                          缓存命中 {r.cached_tokens.toLocaleString()}
                          {r.cached_tokens > 0
                            ? ` (${hitPct.toFixed(0)}%)`
                            : cacheState === 'missing_field'
                              ? ' (接口未返回)'
                              : ''}
                        </span>
                        {(r.cache_creation_tokens ?? 0) > 0 && (
                          <span className="text-sky-400">缓存写 {(r.cache_creation_tokens ?? 0).toLocaleString()}</span>
                        )}
                        <span className="text-slate-300">
                          出 {r.completion_tokens.toLocaleString()}
                          {reasoningOut > 0 && (
                            <span className="text-violet-400">
                              {' '}(正文 {visibleOut.toLocaleString()} + 思考 {reasoningOut.toLocaleString()})
                            </span>
                          )}
                        </span>
                        {pricingBadge && (
                          <span className="rounded bg-sky-500/10 border border-sky-500/30 px-1 text-sky-300">
                            {pricingBadge}
                          </span>
                        )}
                        {estMatched ? (
                          <span className="text-amber-400 font-medium">
                            {fmtRmb(estCost)}
                            {estCacheSaved > 0 ? (
                              <span className="ml-1 text-emerald-400 font-normal">缓存省{fmtRmb(estCacheSaved)}</span>
                            ) : null}
                            {estOffPeakSaved > 0 ? (
                              <span className="ml-1 text-sky-400 font-normal">空闲省{fmtRmb(estOffPeakSaved)}</span>
                            ) : null}
                          </span>
                        ) : (
                          <span className="text-slate-500">未定价</span>
                        )}
                      </div>
                    </div>

                    {isExpanded && (
                      <div className="ml-3 rounded border border-slate-800/80 bg-slate-900/70 px-2.5 py-1.5 text-[10px] space-y-1 text-slate-400">
                        <div className="flex flex-wrap gap-x-4 gap-y-0.5">
                          <span>场景码：<code className="font-mono text-slate-300">{r.scene || 'unknown'}</code></span>
                          <span>总输入：{r.prompt_tokens.toLocaleString()}（未命中 {uncachedIn.toLocaleString()} / 缓存命中 {r.cached_tokens.toLocaleString()} / 缓存写入 {(r.cache_creation_tokens ?? 0).toLocaleString()}）</span>
                          <span>总输出：{r.completion_tokens.toLocaleString()}（正文 {visibleOut.toLocaleString()} / 推理思考 {reasoningOut.toLocaleString()}）</span>
                        </div>
                        <div className="font-mono break-all text-slate-400">
                          <span className="text-slate-500">API 原始 usage：</span>
                          {r.raw_usage_json ? (
                            <span className="text-slate-300">{r.raw_usage_json}</span>
                          ) : (
                            <span className="text-slate-500">（历史记录未保存原始 usage；新发起的调用将自动记录完整 API 返回字段）</span>
                          )}
                        </div>
                      </div>
                    )}

                    {!r.ok && r.error_msg && (
                      <div className="text-[10px] text-rose-300 break-all pl-3">错误：{r.error_msg}</div>
                    )}
                  </div>
                );
              })}
            </div>

            {totalPages > 1 && (
              <div className="flex items-center justify-between text-[11px] text-slate-400">
                <span>
                  共 {totalFiltered} 条记录 · 第 {curPage} / {totalPages} 页
                </span>
                <div className="flex items-center gap-1.5">
                  <button
                    type="button"
                    disabled={offset <= 0}
                    onClick={() => setOffset(Math.max(0, offset - pageSize))}
                    className="rounded border border-slate-800 bg-slate-950 px-2.5 py-1 hover:border-slate-700 disabled:opacity-40 cursor-pointer"
                  >
                    上一页
                  </button>
                  <button
                    type="button"
                    disabled={offset + pageSize >= totalFiltered}
                    onClick={() => setOffset(offset + pageSize)}
                    className="rounded border border-slate-800 bg-slate-950 px-2.5 py-1 hover:border-slate-700 disabled:opacity-40 cursor-pointer"
                  >
                    下一页
                  </button>
                </div>
              </div>
            )}
          </div>
        ) : (
          <EmptyState />
        )
      )}

      {/* Tab 5: Custom Multi-Rule Model Pricing */}
      {activeTab === 'pricing' && (
        <div className="space-y-3">
          <div className="flex flex-wrap items-center justify-between gap-2 text-[11px] text-slate-400">
            <span>
              已持久化至后端数据库，支持<strong className="text-slate-200">高峰/空闲分时计价</strong>（如 DeepSeek 5 折）、
              <strong className="text-slate-200">输入长度阶梯</strong>（如通义千问 ≤128K / 256K / 1M）、
              <strong className="text-slate-200">显式缓存写入</strong>、独立思考单价及 CNY/USD 币种（USD 按 7.2 折算）。
            </span>
            <div className="flex items-center gap-1.5">
              <button
                type="button"
                disabled={savingPricing}
                onClick={() => void persistPricing(pricingRules)}
                className={`inline-flex items-center gap-1 rounded-lg px-2.5 py-1 text-[11px] font-semibold transition cursor-pointer disabled:opacity-50 ${
                  pricingDirty
                    ? 'bg-amber-400 text-slate-950'
                    : 'border border-slate-800 bg-slate-950 text-slate-200 hover:border-slate-700'
                }`}
              >
                <Save className="w-3 h-3" />
                {savingPricing ? '保存中...' : pricingDirty ? '保存并重算*' : '保存单价'}
              </button>
              <button
                type="button"
                disabled={savingPricing}
                onClick={async () => {
                  setSavingPricing(true);
                  try {
                    const res = await api.resetLlmPricingRules();
                    if (mountedRef.current) {
                      const restored = res.rules && res.rules.length > 0 ? res.rules : DEFAULT_PRICING_RULES;
                      setPricingRules(restored);
                      setPricingDirty(false);
                      try {
                        localStorage.setItem(PRICING_STORAGE_KEY, JSON.stringify(restored));
                      } catch {}
                    }
                    await loadData();
                    globalToast.success('已恢复官方默认多元化单价规则（含分时与长度阶梯）');
                  } catch (err) {
                    globalToast.error(`恢复失败：${(err as Error).message}`);
                  } finally {
                    if (mountedRef.current) setSavingPricing(false);
                  }
                }}
                className="inline-flex items-center gap-1 rounded-lg border border-slate-800 bg-slate-950 px-2.5 py-1 text-slate-300 hover:text-slate-100 cursor-pointer"
              >
                <RotateCcw className="w-3 h-3" />
                恢复默认
              </button>
            </div>
          </div>

          <div className="grid grid-cols-2 md:grid-cols-7 gap-2 rounded-lg border border-slate-800 bg-slate-950/60 p-2.5 text-[11px]">
            <input
              type="text"
              value={newPattern}
              onChange={(e) => setNewPattern(e.target.value)}
              placeholder="模型关键词 (如 deepseek-flash)"
              className="rounded border border-slate-800 bg-slate-900 px-2 py-1 text-slate-100 font-mono md:col-span-2"
            />
            <input
              type="text"
              value={newLabel}
              onChange={(e) => setNewLabel(e.target.value)}
              placeholder="备注名 (可选)"
              className="rounded border border-slate-800 bg-slate-900 px-2 py-1 text-slate-100"
            />
            <select
              value={newCurrency}
              onChange={(e) => setNewCurrency(e.target.value as 'CNY' | 'USD')}
              className="rounded border border-slate-800 bg-slate-900 px-2 py-1 text-slate-200"
            >
              <option value="CNY">CNY ¥/1M</option>
              <option value="USD">USD $/1M</option>
            </select>
            <input
              type="number"
              step="0.01"
              value={newInPrice}
              onChange={(e) => setNewInPrice(e.target.value)}
              placeholder="输入/1M"
              title="未命中缓存输入单价"
              className="rounded border border-slate-800 bg-slate-900 px-2 py-1 text-slate-100 font-mono"
            />
            <input
              type="number"
              step="0.01"
              value={newCachePrice}
              onChange={(e) => setNewCachePrice(e.target.value)}
              placeholder="缓存/1M"
              title="命中缓存输入单价"
              className="rounded border border-slate-800 bg-slate-900 px-2 py-1 text-slate-100 font-mono"
            />
            <div className="flex gap-1">
              <input
                type="number"
                step="0.01"
                value={newOutPrice}
                onChange={(e) => setNewOutPrice(e.target.value)}
                placeholder="输出/1M"
                title="输出单价"
                className="w-full rounded border border-slate-800 bg-slate-900 px-2 py-1 text-slate-100 font-mono"
              />
              <button
                type="button"
                onClick={() => {
                  const pat = newPattern.trim();
                  if (!pat) return;
                  const rule: LlmPricingRule = {
                    pattern: pat,
                    label: newLabel.trim() || pat,
                    currency: newCurrency,
                    inputPer1M: Math.max(0, Number(newInPrice) || 0),
                    cachedPer1M: Math.max(0, Number(newCachePrice) || 0),
                    cacheCreationPer1M: 0,
                    outputPer1M: Math.max(0, Number(newOutPrice) || 0),
                  };
                  const next = [rule, ...pricingRules.filter((r) => r.pattern.toLowerCase() !== pat.toLowerCase())];
                  setNewPattern('');
                  setNewLabel('');
                  void persistPricing(next, `已添加 ${pat} 单价规则`);
                }}
                className="inline-flex items-center justify-center rounded bg-slate-100 text-slate-950 px-2.5 py-1 font-semibold hover:opacity-90 shrink-0 cursor-pointer"
              >
                <Plus className="w-3.5 h-3.5" />
              </button>
            </div>
          </div>

          <div className="rounded-lg border border-slate-800 divide-y divide-slate-800/70 bg-slate-950/40 max-h-[30rem] overflow-y-auto text-[11px]">
            {pricingRules.map((rule, idx) => {
              const expanded = !!expandedRulePatterns[rule.pattern];
              const hasPeak = !!rule.peakSchedule?.enabled;
              const tiers = rule.contextTiers || [];
              const unitSym = (rule.currency || 'CNY') === 'USD' ? '$' : '¥';

              const patchRule = (patch: Partial<LlmPricingRule>) => {
                const next = [...pricingRules];
                next[idx] = { ...rule, ...patch };
                updateLocalPricing(next);
              };

              return (
                <div key={`${rule.pattern}-${idx}`} className="px-3 py-2.5 space-y-2">
                  <div className="flex flex-wrap items-center justify-between gap-2">
                    <div className="flex flex-wrap items-center gap-1.5 min-w-0">
                      <span className="font-mono font-semibold text-slate-200">{rule.pattern}</span>
                      <span className="text-slate-400 truncate max-w-52">{rule.label}</span>
                      <span className="rounded bg-slate-900 border border-slate-800 px-1 py-0.5 text-[9.5px] font-mono text-slate-400">
                        {rule.currency || 'CNY'}
                      </span>
                      {hasPeak && (
                        <span className="inline-flex items-center gap-0.5 rounded bg-sky-500/10 border border-sky-500/30 px-1.5 py-0.5 text-[9.5px] text-sky-300">
                          <Clock className="w-2.5 h-2.5" />
                          分时计价
                        </span>
                      )}
                      {tiers.length > 0 && (
                        <span className="rounded bg-violet-500/10 border border-violet-500/30 px-1.5 py-0.5 text-[9.5px] text-violet-300">
                          {tiers.length}档长度阶梯
                        </span>
                      )}
                    </div>

                    <div className="flex flex-wrap items-center gap-1.5 tabular-nums">
                      <label className="inline-flex items-center gap-1 text-[10px] text-slate-400">
                        <span>入{unitSym}</span>
                        <input
                          type="number"
                          step="0.01"
                          value={rule.inputPer1M}
                          onChange={(e) => patchRule({ inputPer1M: Math.max(0, Number(e.target.value) || 0) })}
                          className="w-16 text-right rounded border border-slate-800 bg-slate-900 px-1.5 py-0.5 font-mono text-slate-200"
                        />
                      </label>
                      <label className="inline-flex items-center gap-1 text-[10px] text-slate-400">
                        <span>缓{unitSym}</span>
                        <input
                          type="number"
                          step="0.01"
                          value={rule.cachedPer1M}
                          onChange={(e) => patchRule({ cachedPer1M: Math.max(0, Number(e.target.value) || 0) })}
                          className="w-16 text-right rounded border border-slate-800 bg-slate-900 px-1.5 py-0.5 font-mono text-emerald-400"
                        />
                      </label>
                      <label className="inline-flex items-center gap-1 text-[10px] text-slate-400">
                        <span>出{unitSym}</span>
                        <input
                          type="number"
                          step="0.01"
                          value={rule.outputPer1M}
                          onChange={(e) => patchRule({ outputPer1M: Math.max(0, Number(e.target.value) || 0) })}
                          className="w-16 text-right rounded border border-slate-800 bg-slate-900 px-1.5 py-0.5 font-mono text-amber-400"
                        />
                      </label>
                      <button
                        type="button"
                        onClick={() =>
                          setExpandedRulePatterns((prev) => ({
                            ...prev,
                            [rule.pattern]: !prev[rule.pattern],
                          }))
                        }
                        className="inline-flex items-center gap-0.5 rounded border border-slate-800 bg-slate-900 px-1.5 py-0.5 text-[10px] text-slate-300 hover:text-slate-100 cursor-pointer"
                      >
                        高级规则
                        {expanded ? <ChevronUp className="w-3 h-3" /> : <ChevronDown className="w-3 h-3" />}
                      </button>
                      <button
                        type="button"
                        onClick={() => void persistPricing(pricingRules.filter((_, i) => i !== idx), `已删除 ${rule.pattern}`)}
                        className="text-slate-500 hover:text-rose-400 cursor-pointer p-0.5"
                        title="删除规则"
                      >
                        <Trash2 className="w-3.5 h-3.5" />
                      </button>
                    </div>
                  </div>

                  {expanded && (
                    <div className="rounded-lg border border-slate-800/80 bg-slate-900/70 p-3 space-y-3 text-[10.5px]">
                      {/* Row A: Currency, Cache Creation, Independent Reasoning Price */}
                      <div className="grid grid-cols-1 md:grid-cols-3 gap-2">
                        <label className="flex items-center justify-between gap-2 text-slate-400">
                          <span>计价币种</span>
                          <select
                            value={rule.currency || 'CNY'}
                            onChange={(e) => patchRule({ currency: e.target.value as 'CNY' | 'USD' })}
                            className="rounded border border-slate-800 bg-slate-950 px-2 py-1 text-slate-200"
                          >
                            <option value="CNY">CNY (¥)</option>
                            <option value="USD">USD ($×7.2)</option>
                          </select>
                        </label>
                        <label className="flex items-center justify-between gap-2 text-slate-400">
                          <span>显式缓存写入 ({unitSym}/1M)</span>
                          <input
                            type="number"
                            step="0.001"
                            value={rule.cacheCreationPer1M ?? 0}
                            onChange={(e) => patchRule({ cacheCreationPer1M: Math.max(0, Number(e.target.value) || 0) })}
                            className="w-24 text-right rounded border border-slate-800 bg-slate-950 px-1.5 py-0.5 font-mono text-sky-300"
                          />
                        </label>
                        <label className="flex items-center justify-between gap-2 text-slate-400">
                          <span>思考独立单价 (留空同输出)</span>
                          <input
                            type="number"
                            step="0.01"
                            value={rule.reasoningPer1M ?? ''}
                            placeholder="同输出"
                            onChange={(e) =>
                              patchRule({
                                reasoningPer1M: e.target.value === '' ? null : Math.max(0, Number(e.target.value) || 0),
                              })
                            }
                            className="w-24 text-right rounded border border-slate-800 bg-slate-950 px-1.5 py-0.5 font-mono text-violet-300"
                          />
                        </label>
                      </div>

                      {/* Row B: Peak / Off-Peak Schedule */}
                      <div className="border-t border-slate-800/80 pt-2.5 space-y-2">
                        <div className="flex flex-wrap items-center justify-between gap-2">
                          <label className="inline-flex items-center gap-1.5 text-slate-200 font-medium cursor-pointer">
                            <input
                              type="checkbox"
                              checked={hasPeak}
                              onChange={(e) => {
                                if (e.target.checked) {
                                  patchRule({
                                    peakSchedule: rule.peakSchedule
                                      ? { ...rule.peakSchedule, enabled: true }
                                      : {
                                          enabled: true,
                                          mode: 'deepseek_cn_workday',
                                          offPeakStart: '00:30',
                                          offPeakEnd: '08:30',
                                          offPeakRates: {
                                            inputPer1M: Number((rule.inputPer1M * 0.5).toFixed(4)),
                                            cachedPer1M: Number((rule.cachedPer1M * 0.5).toFixed(4)),
                                            cacheCreationPer1M: Number(((rule.cacheCreationPer1M ?? 0) * 0.5).toFixed(4)),
                                            outputPer1M: Number((rule.outputPer1M * 0.5).toFixed(4)),
                                          },
                                        },
                                  });
                                } else if (rule.peakSchedule) {
                                  patchRule({ peakSchedule: { ...rule.peakSchedule, enabled: false } });
                                }
                              }}
                              className="accent-sky-400"
                            />
                            <span>启用高峰 / 空闲时段分时计价</span>
                          </label>
                          {hasPeak && rule.peakSchedule && (
                            <div className="flex flex-wrap items-center gap-1.5">
                              <select
                                value={rule.peakSchedule.mode}
                                onChange={(e) =>
                                  patchRule({
                                    peakSchedule: {
                                      ...rule.peakSchedule!,
                                      mode: e.target.value as 'deepseek_cn_workday' | 'custom_offpeak_window',
                                    },
                                  })
                                }
                                className="rounded border border-slate-800 bg-slate-950 px-2 py-0.5 text-slate-200"
                              >
                                <option value="deepseek_cn_workday">DeepSeek 官方（工作日 09-12/14-18 高峰，其余及周末空闲）</option>
                                <option value="custom_offpeak_window">自定义每日空闲时间窗</option>
                              </select>
                              {rule.peakSchedule.mode === 'custom_offpeak_window' && (
                                <>
                                  <input
                                    type="text"
                                    value={rule.peakSchedule.offPeakStart || '00:30'}
                                    onChange={(e) =>
                                      patchRule({
                                        peakSchedule: { ...rule.peakSchedule!, offPeakStart: e.target.value },
                                      })
                                    }
                                    className="w-16 rounded border border-slate-800 bg-slate-950 px-1.5 py-0.5 font-mono text-center text-slate-200"
                                    placeholder="00:30"
                                  />
                                  <span className="text-slate-500">~</span>
                                  <input
                                    type="text"
                                    value={rule.peakSchedule.offPeakEnd || '08:30'}
                                    onChange={(e) =>
                                      patchRule({
                                        peakSchedule: { ...rule.peakSchedule!, offPeakEnd: e.target.value },
                                      })
                                    }
                                    className="w-16 rounded border border-slate-800 bg-slate-950 px-1.5 py-0.5 font-mono text-center text-slate-200"
                                    placeholder="08:30"
                                  />
                                </>
                              )}
                            </div>
                          )}
                        </div>
                        {hasPeak && rule.peakSchedule && (
                          <div className="grid grid-cols-2 md:grid-cols-4 gap-2 pl-5">
                            <label className="flex items-center justify-between gap-1 text-slate-400">
                              <span>空闲输入</span>
                              <input
                                type="number"
                                step="0.01"
                                value={rule.peakSchedule.offPeakRates.inputPer1M}
                                onChange={(e) =>
                                  patchRule({
                                    peakSchedule: {
                                      ...rule.peakSchedule!,
                                      offPeakRates: {
                                        ...rule.peakSchedule!.offPeakRates,
                                        inputPer1M: Math.max(0, Number(e.target.value) || 0),
                                      },
                                    },
                                  })
                                }
                                className="w-16 text-right rounded border border-slate-800 bg-slate-950 px-1.5 py-0.5 font-mono text-sky-300"
                              />
                            </label>
                            <label className="flex items-center justify-between gap-1 text-slate-400">
                              <span>空闲缓存</span>
                              <input
                                type="number"
                                step="0.01"
                                value={rule.peakSchedule.offPeakRates.cachedPer1M}
                                onChange={(e) =>
                                  patchRule({
                                    peakSchedule: {
                                      ...rule.peakSchedule!,
                                      offPeakRates: {
                                        ...rule.peakSchedule!.offPeakRates,
                                        cachedPer1M: Math.max(0, Number(e.target.value) || 0),
                                      },
                                    },
                                  })
                                }
                                className="w-16 text-right rounded border border-slate-800 bg-slate-950 px-1.5 py-0.5 font-mono text-emerald-400"
                              />
                            </label>
                            <label className="flex items-center justify-between gap-1 text-slate-400">
                              <span>空闲缓存写</span>
                              <input
                                type="number"
                                step="0.01"
                                value={rule.peakSchedule.offPeakRates.cacheCreationPer1M ?? 0}
                                onChange={(e) =>
                                  patchRule({
                                    peakSchedule: {
                                      ...rule.peakSchedule!,
                                      offPeakRates: {
                                        ...rule.peakSchedule!.offPeakRates,
                                        cacheCreationPer1M: Math.max(0, Number(e.target.value) || 0),
                                      },
                                    },
                                  })
                                }
                                className="w-16 text-right rounded border border-slate-800 bg-slate-950 px-1.5 py-0.5 font-mono text-sky-300"
                              />
                            </label>
                            <label className="flex items-center justify-between gap-1 text-slate-400">
                              <span>空闲输出</span>
                              <input
                                type="number"
                                step="0.01"
                                value={rule.peakSchedule.offPeakRates.outputPer1M}
                                onChange={(e) =>
                                  patchRule({
                                    peakSchedule: {
                                      ...rule.peakSchedule!,
                                      offPeakRates: {
                                        ...rule.peakSchedule!.offPeakRates,
                                        outputPer1M: Math.max(0, Number(e.target.value) || 0),
                                      },
                                    },
                                  })
                                }
                                className="w-16 text-right rounded border border-slate-800 bg-slate-950 px-1.5 py-0.5 font-mono text-amber-400"
                              />
                            </label>
                          </div>
                        )}
                      </div>

                      {/* Row C: Input Context-Length Tiers */}
                      <div className="border-t border-slate-800/80 pt-2.5 space-y-2">
                        <div className="flex items-center justify-between">
                          <span className="text-slate-200 font-medium">
                            输入长度阶梯计价（按单次输入 Token 上限自动匹配档位，如千问 ≤128K / 256K / 1M）
                          </span>
                          <button
                            type="button"
                            onClick={() => {
                              const nextTier: LlmPricingContextTier = {
                                label: tiers.length === 0 ? '≤128K' : tiers.length === 1 ? '128K–256K' : '256K–1M',
                                maxPromptTokens: tiers.length === 0 ? 128000 : tiers.length === 1 ? 256000 : 1000000,
                                inputPer1M: rule.inputPer1M,
                                cachedPer1M: rule.cachedPer1M,
                                cacheCreationPer1M: rule.cacheCreationPer1M ?? 0,
                                outputPer1M: rule.outputPer1M,
                              };
                              patchRule({ contextTiers: [...tiers, nextTier] });
                            }}
                            className="inline-flex items-center gap-1 rounded border border-slate-700 bg-slate-950 px-2 py-0.5 text-[10px] text-slate-200 hover:border-slate-600 cursor-pointer"
                          >
                            <Plus className="w-3 h-3" />
                            新增长度档
                          </button>
                        </div>
                        {tiers.length > 0 && (
                          <div className="space-y-1.5">
                            {tiers.map((tier, tIdx) => {
                              const patchTier = (tp: Partial<LlmPricingContextTier>) => {
                                const nextTiers = [...tiers];
                                nextTiers[tIdx] = { ...tier, ...tp };
                                patchRule({ contextTiers: nextTiers });
                              };
                              return (
                                <div key={tIdx} className="grid grid-cols-2 md:grid-cols-7 gap-1.5 items-center">
                                  <input
                                    type="text"
                                    value={tier.label}
                                    onChange={(e) => patchTier({ label: e.target.value })}
                                    placeholder="档位名"
                                    className="rounded border border-slate-800 bg-slate-950 px-1.5 py-0.5 text-slate-200"
                                  />
                                  <input
                                    type="number"
                                    step="1000"
                                    value={tier.maxPromptTokens}
                                    onChange={(e) => patchTier({ maxPromptTokens: Math.max(0, Number(e.target.value) || 0) })}
                                    title="该档最大输入 Token 数（0 表示无上限）"
                                    placeholder="上限tok"
                                    className="rounded border border-slate-800 bg-slate-950 px-1.5 py-0.5 font-mono text-right text-slate-200"
                                  />
                                  <input
                                    type="number"
                                    step="0.01"
                                    value={tier.inputPer1M}
                                    onChange={(e) => patchTier({ inputPer1M: Math.max(0, Number(e.target.value) || 0) })}
                                    title="输入单价"
                                    className="rounded border border-slate-800 bg-slate-950 px-1.5 py-0.5 font-mono text-right text-slate-200"
                                  />
                                  <input
                                    type="number"
                                    step="0.01"
                                    value={tier.cachedPer1M}
                                    onChange={(e) => patchTier({ cachedPer1M: Math.max(0, Number(e.target.value) || 0) })}
                                    title="缓存命中单价"
                                    className="rounded border border-slate-800 bg-slate-950 px-1.5 py-0.5 font-mono text-right text-emerald-400"
                                  />
                                  <input
                                    type="number"
                                    step="0.001"
                                    value={tier.cacheCreationPer1M ?? 0}
                                    onChange={(e) => patchTier({ cacheCreationPer1M: Math.max(0, Number(e.target.value) || 0) })}
                                    title="显式缓存写入单价"
                                    className="rounded border border-slate-800 bg-slate-950 px-1.5 py-0.5 font-mono text-right text-sky-300"
                                  />
                                  <input
                                    type="number"
                                    step="0.01"
                                    value={tier.outputPer1M}
                                    onChange={(e) => patchTier({ outputPer1M: Math.max(0, Number(e.target.value) || 0) })}
                                    title="输出单价"
                                    className="rounded border border-slate-800 bg-slate-950 px-1.5 py-0.5 font-mono text-right text-amber-400"
                                  />
                                  <div className="text-right">
                                    <button
                                      type="button"
                                      onClick={() => patchRule({ contextTiers: tiers.filter((_, j) => j !== tIdx) })}
                                      className="text-slate-500 hover:text-rose-400 cursor-pointer"
                                      title="删除此档"
                                    >
                                      <Trash2 className="w-3.5 h-3.5 inline" />
                                    </button>
                                  </div>
                                </div>
                              );
                            })}
                          </div>
                        )}
                      </div>
                    </div>
                  )}
                </div>
              );
            })}
          </div>
        </div>
      )}
    </div>
  );
}

function EmptyState() {
  return (
    <div className="rounded-lg border border-dashed border-slate-800 bg-slate-950/50 p-6 text-xs text-slate-500 text-center">
      当前筛选条件下暂无 AI 调用记录。执行任意写作、拆书、审稿或校验操作后，将自动记录调用场景、模型与输入/输出/缓存 Token 明细。
    </div>
  );
}
