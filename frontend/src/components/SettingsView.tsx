import { useCallback, useEffect, useRef, useState } from 'react';
import {
  Brain,
  CheckCircle2,
  Cloud,
  Database,
  Download,
  Eye,
  EyeOff,
  Globe2,
  KeyRound,
  Loader2,
  Save,
  Server,
  ShieldCheck,
  Sparkles,
  Upload,
  Wifi,
  XCircle,
  Zap,
} from 'lucide-react';
import { api, trendsApi } from '../api';
import { LlmUsagePanel } from './LlmUsagePanel';
import { SystemLogsPanel } from './SystemLogsPanel';
import { toast as globalToast } from '../utils/toast';
import type { AppSettings, StorageConfig, ThinkingMode, WebSearchProvider } from '../types';

type TierKey = 'architect' | 'writer' | 'fast' | 'embedding';
type TierStatus = { ok: boolean; msg: string } | null;
type SettingsSection = 'all' | 'models' | 'usage' | 'storage' | 'logs';

const PROVIDER_PRESETS = [
  { label: 'DeepSeek-Flash (V4.1)', url: 'https://api.deepseek.com/v1', model: 'deepseek-flash' },
  { label: 'DeepSeek-V4-Pro', url: 'https://api.deepseek.com/v1', model: 'deepseek-v4-pro' },
  { label: 'DeepSeek-Chat (兼容别名)', url: 'https://api.deepseek.com/v1', model: 'deepseek-chat' },
  { label: '通义 Qwen-Plus', url: 'https://dashscope.aliyuncs.com/compatible-mode/v1', model: 'qwen-plus' },
  { label: '通义 Qwen-Flash', url: 'https://dashscope.aliyuncs.com/compatible-mode/v1', model: 'qwen-flash' },
  { label: 'Kimi Moonshot', url: 'https://api.moonshot.cn/v1', model: 'moonshot-v1-32k' },
  { label: '智谱 GLM-4', url: 'https://open.bigmodel.cn/api/paas/v4', model: 'glm-4-plus' },
  { label: '本地 llama.cpp (Qwen3.6-35B-A3B · 110 tok/s)', url: 'http://127.0.0.1:8080/v1', model: 'qwen3.5-35b-a3b' },
  { label: '本地 Ollama (Qwen2.5-14B)', url: 'http://127.0.0.1:11434/v1', model: 'qwen2.5:14b' },
];

const THINKING_MODE_OPTIONS: { value: ThinkingMode; label: string }[] = [
  { value: 'auto', label: '自动区分（DeepSeek V4/Flash: T1开 · T2/T3关）' },
  { value: 'enabled', label: '强制开启思考模式（深度推理）' },
  { value: 'disabled', label: '强制关闭思考模式（直出更快）' },
  { value: 'default', label: '跟随上游默认（不传思考开关参数）' },
];

const INITIAL_FORM: AppSettings = {
  llm_base_url: 'https://api.deepseek.com/v1',
  llm_api_key: '',
  llm_model: 'deepseek-chat',
  architect_llm_base_url: '',
  architect_llm_api_key: '',
  architect_llm_model: '',
  fast_llm_base_url: '',
  fast_llm_api_key: '',
  fast_llm_model: '',
  architect_thinking_mode: 'auto',
  writer_thinking_mode: 'auto',
  fast_thinking_mode: 'auto',
  embedding_mode: 'local_hybrid',
  embedding_base_url: 'https://api.openai.com/v1',
  embedding_api_key: '',
  embedding_model: 'text-embedding-3-small',
  compliance_enabled: 'true',
  reviews_in_ai_enabled: 'true',
  web_search_enabled: 'false',
  web_search_provider: 'auto',
  web_search_max_results: 5,
};

interface SettingsViewProps {
  initialSection?: SettingsSection;
}

export function SettingsView({ initialSection = 'all' }: SettingsViewProps) {
  const [form, setForm] = useState<AppSettings>(INITIAL_FORM);
  const [saving, setSaving] = useState(false);
  const [testingTier, setTestingTier] = useState<TierKey | 'all' | null>(null);
  const [tierStatus, setTierStatus] = useState<Record<TierKey, TierStatus>>({
    architect: null,
    writer: null,
    fast: null,
    embedding: null,
  });
  const [status, setStatus] = useState<{ type: 'ok' | 'err'; msg: string } | null>(null);

  const [storageCfg, setStorageCfg] = useState<StorageConfig>({
    pg_dsn: '',
    obj_provider: 's3',
    obj_endpoint: '',
    obj_bucket: '',
    obj_region: 'auto',
    obj_access_key: '',
    obj_secret_key: '',
    auto_cloud_sync: 'true',
  });
  const [storageStatus, setStorageStatus] = useState<{ type: 'ok' | 'err'; msg: string } | null>(null);
  const [pgGuideOpen, setPgGuideOpen] = useState(false);
  const [pgSqlText, setPgSqlText] = useState('');
  const [storageBusy, setStorageBusy] = useState(false);
  const [activeSection, setActiveSection] = useState<SettingsSection>(initialSection);

  useEffect(() => {
    setActiveSection(initialSection);
  }, [initialSection]);
  const [revealed, setRevealed] = useState<Record<string, boolean>>({});
  const [modelDirty, setModelDirty] = useState(false);
  const [storageDirty, setStorageDirty] = useState(false);
  const [usageReloadKey, setUsageReloadKey] = useState(0);
  const [localModels, setLocalModels] = useState<{ name: string; size_gb: number; parameter_size: string }[]>([]);
  const [probingLocal, setProbingLocal] = useState(false);

  const mountedRef = useRef(true);
  const userEditedModelRef = useRef(false);
  const userEditedStorageRef = useRef(false);

  const patchForm = useCallback((patch: Partial<AppSettings>) => {
    userEditedModelRef.current = true;
    setModelDirty(true);
    setForm((prev) => ({ ...prev, ...patch }));
  }, []);

  const patchStorage = useCallback((patch: Partial<StorageConfig>) => {
    userEditedStorageRef.current = true;
    setStorageDirty(true);
    setStorageCfg((prev) => ({ ...prev, ...patch }));
  }, []);

  const setStorageOk = (msg: string) => {
    setStorageStatus({ type: 'ok', msg });
    globalToast.success(msg);
  };

  const setStorageErr = (msg: string) => {
    setStorageStatus({ type: 'err', msg });
    globalToast.error(msg);
  };

  const toggleReveal = (key: string) =>
    setRevealed((prev) => ({ ...prev, [key]: !prev[key] }));

  useEffect(() => {
    mountedRef.current = true;
    api
      .getSettings()
      .then((data) => {
        if (mountedRef.current && !userEditedModelRef.current) {
          setForm((prev) => ({ ...prev, ...data }));
        }
      })
      .catch(() => {});
    trendsApi
      .getStorageConfig()
      .then((data) => {
        if (mountedRef.current && !userEditedStorageRef.current) {
          setStorageCfg(data);
        }
      })
      .catch(() => {});
    return () => {
      mountedRef.current = false;
    };
  }, []);

  const handleSave = useCallback(async () => {
    setSaving(true);
    setStatus(null);
    try {
      const saveStorageToo = storageDirty || activeSection === 'storage';
      const saveModelToo = modelDirty || activeSection !== 'storage';
      if (saveModelToo) {
        const updated = await api.updateSettings(form);
        if (mountedRef.current) {
          setForm((prev) => ({ ...prev, ...updated }));
          setModelDirty(false);
        }
      }
      if (saveStorageToo) {
        await trendsApi.updateStorageConfig(storageCfg);
        if (mountedRef.current) setStorageDirty(false);
      }
      const msg =
        saveModelToo && saveStorageToo
          ? '模型路由与云端存储配置已全部保存！'
          : saveStorageToo
            ? '云端存储配置已保存！'
            : '三档模型路由配置已保存！';
      if (mountedRef.current) setStatus({ type: 'ok', msg });
      globalToast.success(msg);
    } catch (e) {
      if (mountedRef.current) setStatus({ type: 'err', msg: (e as Error).message });
      globalToast.error((e as Error).message);
    } finally {
      if (mountedRef.current) setSaving(false);
    }
  }, [form, storageCfg, modelDirty, storageDirty, activeSection]);

  const handleSaveRef = useRef(handleSave);
  handleSaveRef.current = handleSave;

  useEffect(() => {
    const onKeyDown = (e: KeyboardEvent) => {
      if ((e.ctrlKey || e.metaKey) && e.key.toLowerCase() === 's') {
        e.preventDefault();
        void handleSaveRef.current();
      }
    };
    window.addEventListener('keydown', onKeyDown);
    return () => window.removeEventListener('keydown', onKeyDown);
  }, []);

  const handleTestTier = async (tier: TierKey) => {
    setTestingTier(tier);
    setStatus(null);
    try {
      const updated = await api.updateSettings(form);
      if (mountedRef.current) {
        setForm((prev) => ({ ...prev, ...updated }));
        setModelDirty(false);
      }
      const res = await api.testSettings(tier);
      if (!mountedRef.current) return;
      setTierStatus((prev) => ({
        ...prev,
        [tier]: { ok: true, msg: `${res.model ? `[${res.model}] ` : ''}${res.reply || '连接成功'}` },
      }));
    } catch (e) {
      if (!mountedRef.current) return;
      setTierStatus((prev) => ({
        ...prev,
        [tier]: { ok: false, msg: (e as Error).message },
      }));
    } finally {
      if (mountedRef.current) setTestingTier(null);
    }
  };

  const handleTestAll = async () => {
    setTestingTier('all');
    setStatus(null);
    try {
      const updated = await api.updateSettings(form);
      if (mountedRef.current) {
        setForm((prev) => ({ ...prev, ...updated }));
        setModelDirty(false);
      }
      const res = await api.testSettings('all');
      if (!mountedRef.current) return;
      if (res.results) {
        const next: Record<TierKey, TierStatus> = {
          architect: null,
          writer: null,
          fast: null,
          embedding: null,
        };
        (['architect', 'writer', 'fast', 'embedding'] as TierKey[]).forEach((k) => {
          const item = res.results?.[k];
          if (item) {
            next[k] = { ok: item.ok, msg: `${item.model ? `[${item.model}] ` : ''}${item.reply}` };
          }
        });
        setTierStatus(next);
      }
      setStatus({
        type: res.ok ? 'ok' : 'err',
        msg: res.ok ? '全部挡位连通性校验通过！' : '部分挡位校验失败，请查看各卡片提示。',
      });
      if (res.ok) globalToast.success('全部挡位连通性校验通过');
      else globalToast.error('部分挡位校验失败，请查看各卡片提示');
    } catch (e) {
      if (mountedRef.current) setStatus({ type: 'err', msg: `校验失败：${(e as Error).message}` });
    } finally {
      if (mountedRef.current) setTestingTier(null);
    }
  };

  const renderTierBadge = (tier: TierKey) => {
    const st = tierStatus[tier];
    if (!st) return null;
    return (
      <div
        className={`flex items-center gap-1.5 text-xs rounded-lg px-3 py-2 border ${
          st.ok
            ? 'bg-emerald-500/10 text-emerald-400 border-emerald-500/30'
            : 'bg-rose-500/10 text-rose-400 border-rose-500/30'
        }`}
      >
        {st.ok ? <CheckCircle2 className="w-3.5 h-3.5 shrink-0" /> : <XCircle className="w-3.5 h-3.5 shrink-0" />}
        <span className="truncate">{st.msg}</span>
      </div>
    );
  };

  const showModels = activeSection === 'all' || activeSection === 'models';
  const showUsage = activeSection === 'all' || activeSection === 'usage';
  const showStorage = activeSection === 'all' || activeSection === 'storage';
  const showLogs = activeSection === 'all' || activeSection === 'logs';

  return (
    <div className="h-[calc(100vh-3.5rem)] flex flex-col overflow-hidden bg-slate-950">
      {/* Top Sticky Settings Header */}
      <div className="relative z-20 border-b border-slate-800 bg-slate-900/80 backdrop-blur-xs px-6 py-3 shrink-0">
        <div className="mx-auto max-w-4xl flex flex-wrap items-center justify-between gap-3">
          <div>
            <h2 className="text-[15px] font-semibold tracking-tight text-slate-100">
              模型路由与系统配置
            </h2>
            <p className="text-xs text-slate-500 mt-0.5">
              按任务复杂度分层路由（T1/T3 留空自动复用 T2 主力配置）
            </p>
          </div>

          <div className="flex flex-wrap items-center gap-2">
            <div className="inline-flex items-center rounded-lg border border-slate-800 bg-slate-950 p-0.5 gap-0.5">
              {(
                [
                  ['all', '全部'],
                  ['models', '模型路由'],
                  ['usage', 'AI 调用与成本'],
                  ['storage', '云端同步'],
                  ['logs', '系统日志'],
                ] as const
              ).map(([sec, label]) => (
                <button
                  key={sec}
                  type="button"
                  onClick={() => setActiveSection(sec)}
                  className={`rounded-md px-2.5 py-1 text-xs transition cursor-pointer ${
                    activeSection === sec
                      ? 'bg-slate-900 text-slate-100 font-medium border border-slate-800 shadow-xs'
                      : 'text-slate-400 hover:text-slate-100 border border-transparent'
                  }`}
                >
                  {label}
                </button>
              ))}
            </div>

            <button
              type="button"
              onClick={handleTestAll}
              disabled={testingTier !== null}
              className="inline-flex items-center gap-1.5 rounded-lg border border-slate-800 bg-slate-950 px-3 py-1.5 text-xs font-medium text-slate-200 hover:border-slate-700 disabled:opacity-50 transition cursor-pointer"
            >
              {testingTier === 'all' ? <Loader2 className="w-3.5 h-3.5 animate-spin" /> : <Wifi className="w-3.5 h-3.5 opacity-80" />}
              校验全挡位
            </button>

            <button
              type="button"
              onClick={handleSave}
              disabled={saving}
              title="快捷键 Ctrl+S / Cmd+S（自动保存当前修改的模型与存储配置）"
              className={`inline-flex items-center gap-1.5 rounded-lg px-3.5 py-1.5 text-xs font-semibold hover:opacity-90 disabled:opacity-50 transition cursor-pointer ${
                modelDirty || storageDirty
                  ? 'bg-amber-400 text-slate-950'
                  : 'bg-slate-100 text-slate-950'
              }`}
            >
              {saving ? <Loader2 className="w-3.5 h-3.5 animate-spin" /> : <Save className="w-3.5 h-3.5" />}
              {modelDirty || storageDirty ? '保存配置*' : '保存配置'}
            </button>
          </div>
        </div>
      </div>

      {/* Main Scrollable Container */}
      <div className="flex-1 overflow-y-auto px-6 py-6">
        <div className="mx-auto max-w-4xl space-y-5 pb-12">
          {status && (
            <div
              className={`flex items-center gap-2 rounded-xl border px-4 py-3 text-xs ${
                status.type === 'ok'
                  ? 'border-emerald-500/30 bg-emerald-500/10 text-emerald-400'
                  : 'border-rose-500/30 bg-rose-500/10 text-rose-400'
              }`}
            >
              {status.type === 'ok' ? (
                <CheckCircle2 className="w-4 h-4 shrink-0" />
              ) : (
                <XCircle className="w-4 h-4 shrink-0" />
              )}
              <span>{status.msg}</span>
            </div>
          )}

          {showModels && (
            <>
              {/* T2: Writer Model */}
              <div className="rounded-xl border border-slate-800 bg-slate-900 p-5 space-y-4">
                <div className="flex flex-wrap items-center justify-between gap-2">
                  <div className="flex items-center gap-2">
                    <span className="rounded-md bg-slate-100 text-slate-950 px-2 py-0.5 text-[11px] font-semibold">
                      T2 主力
                    </span>
                    <Server className="w-4 h-4 text-slate-400" />
                    <span className="text-sm font-semibold text-slate-100">主力网文创作档（必填）</span>
                  </div>
                  <div className="flex items-center gap-2">
                    <span className="text-[11px] text-slate-500 hidden sm:inline">
                      正文扩写 · 节拍插入 · 行内精修 · 去 AI 味
                    </span>
                    <button
                      type="button"
                      onClick={() => handleTestTier('writer')}
                      disabled={testingTier !== null}
                      className="inline-flex items-center gap-1 rounded-lg border border-slate-800 bg-slate-950 px-2.5 py-1 text-xs text-slate-200 hover:border-slate-700 disabled:opacity-50 transition cursor-pointer"
                    >
                      {testingTier === 'writer' ? <Loader2 className="w-3 h-3 animate-spin" /> : <Wifi className="w-3 h-3 opacity-80" />}
                      校验 T2
                    </button>
                  </div>
                </div>

                {/* Quick Presets */}
                <div className="flex flex-wrap items-center gap-1.5">
                  <span className="text-[11px] text-slate-500 mr-1">快捷填充：</span>
                  {PROVIDER_PRESETS.map((p) => (
                    <button
                      key={p.label}
                      type="button"
                      onClick={() =>
                        patchForm({
                          llm_base_url: p.url,
                          llm_model: p.model,
                        })
                      }
                      className="rounded-md border border-slate-800 bg-slate-950 px-2 py-0.5 text-[11px] text-slate-400 hover:text-slate-100 hover:border-slate-700 transition cursor-pointer"
                    >
                      {p.label}
                    </button>
                  ))}
                </div>

                <div className="grid grid-cols-1 md:grid-cols-2 gap-3.5">
                  <div>
                    <label className="block text-xs text-slate-400 mb-1.5">Base URL</label>
                    <input
                      type="text"
                      value={form.llm_base_url || ''}
                      onChange={(e) => patchForm({ llm_base_url: e.target.value })}
                      placeholder="https://api.deepseek.com/v1"
                      className="w-full rounded-lg border border-slate-800 bg-slate-950 px-3 py-2 text-xs text-slate-100 placeholder:text-slate-500 font-mono"
                    />
                  </div>
                  <div>
                    <div className="flex items-center justify-between mb-1.5">
                      <label className="text-xs text-slate-400">模型名称 (Model)</label>
                      <button
                        type="button"
                        disabled={probingLocal}
                        onClick={async () => {
                          setProbingLocal(true);
                          try {
                            const urlToProbe = (form.llm_base_url || '').includes('127.0.0.1') || (form.llm_base_url || '').includes('localhost')
                              ? (form.llm_base_url || 'http://127.0.0.1:11434/v1')
                              : 'http://127.0.0.1:11434/v1';
                            const res = await api.getLocalModels(urlToProbe);
                            setLocalModels(res.models || []);
                            if ((res.models || []).length > 0) {
                              patchForm({ llm_base_url: res.base_url, llm_model: res.models[0].name });
                              globalToast.success(`识别到 ${res.models.length} 个本地模型，点击下方标签即可切换`);
                            } else {
                              globalToast.error('未检测到本地模型，请确认 Ollama 服务已运行');
                            }
                          } catch (err) {
                            globalToast.error(`探测本地模型失败：${(err as Error).message}`);
                          } finally {
                            setProbingLocal(false);
                          }
                        }}
                        className="inline-flex items-center gap-1 rounded border border-slate-800 bg-slate-950 px-2 py-0.5 text-[10.5px] text-sky-300 hover:border-sky-500/40 disabled:opacity-50 cursor-pointer"
                      >
                        {probingLocal ? <Loader2 className="w-2.5 h-2.5 animate-spin" /> : <Server className="w-2.5 h-2.5" />}
                        探测本机模型
                      </button>
                    </div>
                    <input
                      type="text"
                      value={form.llm_model || ''}
                      onChange={(e) => patchForm({ llm_model: e.target.value })}
                      placeholder="deepseek-chat"
                      className="w-full rounded-lg border border-slate-800 bg-slate-950 px-3 py-2 text-xs text-slate-100 placeholder:text-slate-500 font-mono"
                    />
                    {localModels.length > 0 && (
                      <div className="flex flex-wrap gap-1.5 mt-1.5">
                        {localModels.map((lm) => (
                          <button
                            key={lm.name}
                            type="button"
                            onClick={() => patchForm({ llm_base_url: (form.llm_base_url || '').trim() || 'http://127.0.0.1:11434/v1', llm_model: lm.name })}
                            className={`rounded border px-2 py-0.5 text-[10.5px] font-mono transition cursor-pointer ${
                              form.llm_model === lm.name
                                ? 'border-sky-500/60 bg-sky-500/15 text-sky-200'
                                : 'border-slate-800 bg-slate-950 text-slate-400 hover:text-slate-200'
                            }`}
                          >
                            {lm.name}{lm.size_gb > 0 ? ` (${lm.size_gb}G)` : ''}
                          </button>
                        ))}
                      </div>
                    )}
                  </div>
                </div>

                <div className="grid grid-cols-1 md:grid-cols-2 gap-3.5">
                  <div>
                    <label className="block text-xs text-slate-400 mb-1.5">API Key（本地 Ollama 可留空）</label>
                    <div className="relative">
                      <KeyRound className="w-3.5 h-3.5 text-slate-500 absolute left-3 top-1/2 -translate-y-1/2 pointer-events-none" />
                      <input
                        type={revealed.writer ? 'text' : 'password'}
                        value={form.llm_api_key || ''}
                        onChange={(e) => patchForm({ llm_api_key: e.target.value })}
                        placeholder="sk-...（本地推理可留空）"
                        className="w-full rounded-lg border border-slate-800 bg-slate-950 pl-9 pr-9 py-2 text-xs text-slate-100 placeholder:text-slate-500 font-mono"
                      />
                      <button
                        type="button"
                        onClick={() => toggleReveal('writer')}
                        className="absolute right-2.5 top-1/2 -translate-y-1/2 text-slate-500 hover:text-slate-200 cursor-pointer"
                      >
                        {revealed.writer ? <EyeOff className="w-3.5 h-3.5" /> : <Eye className="w-3.5 h-3.5" />}
                      </button>
                    </div>
                  </div>
                  <div>
                    <label className="block text-xs text-slate-400 mb-1.5">思考模式控制（适配 DeepSeek-Flash / Qwen）</label>
                    <select
                      value={form.writer_thinking_mode || 'auto'}
                      onChange={(e) => patchForm({ writer_thinking_mode: e.target.value as ThinkingMode })}
                      className="w-full rounded-lg border border-slate-800 bg-slate-950 px-3 py-2 text-xs text-slate-100"
                    >
                      {THINKING_MODE_OPTIONS.map((opt) => (
                        <option key={opt.value} value={opt.value}>
                          {opt.label}
                        </option>
                      ))}
                    </select>
                  </div>
                </div>
                {renderTierBadge('writer')}
              </div>

              {/* T1: Architect Model */}
              <div className="rounded-xl border border-slate-800 bg-slate-900 p-5 space-y-3.5">
                <div className="flex flex-wrap items-center justify-between gap-2">
                  <div className="flex items-center gap-2">
                    <span className="rounded-md border border-slate-700 bg-slate-950 text-slate-200 px-2 py-0.5 text-[11px] font-semibold">
                      T1 架构
                    </span>
                    <Brain className="w-4 h-4 text-slate-400" />
                    <span className="text-sm font-semibold text-slate-100">旗舰推演与架构档（可选）</span>
                  </div>
                  <div className="flex items-center gap-2">
                    <span className="text-[11px] text-slate-500 hidden sm:inline">
                      世界观排雷 · 总纲章纲 · 黄金三章 · 逻辑官
                    </span>
                    <button
                      type="button"
                      onClick={() => handleTestTier('architect')}
                      disabled={testingTier !== null}
                      className="inline-flex items-center gap-1 rounded-lg border border-slate-800 bg-slate-950 px-2.5 py-1 text-xs text-slate-200 hover:border-slate-700 disabled:opacity-50 transition cursor-pointer"
                    >
                      {testingTier === 'architect' ? <Loader2 className="w-3 h-3 animate-spin" /> : <Wifi className="w-3 h-3 opacity-80" />}
                      校验 T1
                    </button>
                  </div>
                </div>
                <div className="grid grid-cols-1 md:grid-cols-3 gap-3">
                  <div>
                    <label className="block text-xs text-slate-400 mb-1.5">Architect Base URL</label>
                    <input
                      type="text"
                      value={form.architect_llm_base_url || ''}
                      onChange={(e) => patchForm({ architect_llm_base_url: e.target.value })}
                      placeholder="留空复用 T2 URL"
                      className="w-full rounded-lg border border-slate-800 bg-slate-950 px-3 py-2 text-xs text-slate-100 placeholder:text-slate-500 font-mono"
                    />
                  </div>
                  <div>
                    <label className="block text-xs text-slate-400 mb-1.5">Architect Model</label>
                    <input
                      type="text"
                      value={form.architect_llm_model || ''}
                      onChange={(e) => patchForm({ architect_llm_model: e.target.value })}
                      placeholder="如 deepseek-reasoner / qwen-max"
                      className="w-full rounded-lg border border-slate-800 bg-slate-950 px-3 py-2 text-xs text-slate-100 placeholder:text-slate-500 font-mono"
                    />
                  </div>
                  <div>
                    <label className="block text-xs text-slate-400 mb-1.5">Architect API Key</label>
                    <div className="relative">
                      <input
                        type={revealed.architect ? 'text' : 'password'}
                        value={form.architect_llm_api_key || ''}
                        onChange={(e) => patchForm({ architect_llm_api_key: e.target.value })}
                        placeholder="留空复用 T2 Key"
                        className="w-full rounded-lg border border-slate-800 bg-slate-950 pl-3 pr-8 py-2 text-xs text-slate-100 placeholder:text-slate-500 font-mono"
                      />
                      <button
                        type="button"
                        onClick={() => toggleReveal('architect')}
                        className="absolute right-2.5 top-1/2 -translate-y-1/2 text-slate-500 hover:text-slate-200 cursor-pointer"
                      >
                        {revealed.architect ? <EyeOff className="w-3.5 h-3.5" /> : <Eye className="w-3.5 h-3.5" />}
                      </button>
                    </div>
                  </div>
                </div>
                <div className="flex flex-wrap items-center justify-between gap-2 pt-0.5">
                  <span className="text-[11px] text-slate-500">
                    全挡位同配 <code className="font-mono text-slate-300">deepseek-flash</code> 时，自动模式将为 T1 开启深度思考
                  </span>
                  <select
                    value={form.architect_thinking_mode || 'auto'}
                    onChange={(e) => patchForm({ architect_thinking_mode: e.target.value as ThinkingMode })}
                    className="rounded-lg border border-slate-800 bg-slate-950 px-2.5 py-1.5 text-xs text-slate-200"
                  >
                    {THINKING_MODE_OPTIONS.map((opt) => (
                      <option key={opt.value} value={opt.value}>
                        T1 思考：{opt.label}
                      </option>
                    ))}
                  </select>
                </div>
                {renderTierBadge('architect')}
              </div>

              {/* T3: Fast Batch Model */}
              <div className="rounded-xl border border-slate-800 bg-slate-900 p-5 space-y-3.5">
                <div className="flex flex-wrap items-center justify-between gap-2">
                  <div className="flex items-center gap-2">
                    <span className="rounded-md border border-slate-700 bg-slate-950 text-slate-200 px-2 py-0.5 text-[11px] font-semibold">
                      T3 极速
                    </span>
                    <Zap className="w-4 h-4 text-slate-400" />
                    <span className="text-sm font-semibold text-slate-100">极速批处理档（可选）</span>
                  </div>
                  <div className="flex items-center gap-2">
                    <span className="text-[11px] text-slate-500 hidden sm:inline">
                      RAG 拆书 · 记忆摘要 · 实体抽取 · 读者模拟
                    </span>
                    <button
                      type="button"
                      onClick={() => handleTestTier('fast')}
                      disabled={testingTier !== null}
                      className="inline-flex items-center gap-1 rounded-lg border border-slate-800 bg-slate-950 px-2.5 py-1 text-xs text-slate-200 hover:border-slate-700 disabled:opacity-50 transition cursor-pointer"
                    >
                      {testingTier === 'fast' ? <Loader2 className="w-3 h-3 animate-spin" /> : <Wifi className="w-3 h-3 opacity-80" />}
                      校验 T3
                    </button>
                  </div>
                </div>
                <div className="grid grid-cols-1 md:grid-cols-3 gap-3">
                  <div>
                    <label className="block text-xs text-slate-400 mb-1.5">Fast Base URL</label>
                    <input
                      type="text"
                      value={form.fast_llm_base_url || ''}
                      onChange={(e) => patchForm({ fast_llm_base_url: e.target.value })}
                      placeholder="留空复用 T2 URL"
                      className="w-full rounded-lg border border-slate-800 bg-slate-950 px-3 py-2 text-xs text-slate-100 placeholder:text-slate-500 font-mono"
                    />
                  </div>
                  <div>
                    <label className="block text-xs text-slate-400 mb-1.5">Fast Model</label>
                    <input
                      type="text"
                      value={form.fast_llm_model || ''}
                      onChange={(e) => patchForm({ fast_llm_model: e.target.value })}
                      placeholder="如 qwen-turbo / glm-4-flash"
                      className="w-full rounded-lg border border-slate-800 bg-slate-950 px-3 py-2 text-xs text-slate-100 placeholder:text-slate-500 font-mono"
                    />
                  </div>
                  <div>
                    <label className="block text-xs text-slate-400 mb-1.5">Fast API Key</label>
                    <div className="relative">
                      <input
                        type={revealed.fast ? 'text' : 'password'}
                        value={form.fast_llm_api_key || ''}
                        onChange={(e) => patchForm({ fast_llm_api_key: e.target.value })}
                        placeholder="留空复用 T2 Key"
                        className="w-full rounded-lg border border-slate-800 bg-slate-950 pl-3 pr-8 py-2 text-xs text-slate-100 placeholder:text-slate-500 font-mono"
                      />
                      <button
                        type="button"
                        onClick={() => toggleReveal('fast')}
                        className="absolute right-2.5 top-1/2 -translate-y-1/2 text-slate-500 hover:text-slate-200 cursor-pointer"
                      >
                        {revealed.fast ? <EyeOff className="w-3.5 h-3.5" /> : <Eye className="w-3.5 h-3.5" />}
                      </button>
                    </div>
                  </div>
                </div>
                <div className="flex flex-wrap items-center justify-between gap-2 pt-0.5">
                  <span className="text-[11px] text-slate-500">
                    全挡位同配 <code className="font-mono text-slate-300">deepseek-flash</code> 时，自动模式将为 T3 关闭思考加速批处理
                  </span>
                  <select
                    value={form.fast_thinking_mode || 'auto'}
                    onChange={(e) => patchForm({ fast_thinking_mode: e.target.value as ThinkingMode })}
                    className="rounded-lg border border-slate-800 bg-slate-950 px-2.5 py-1.5 text-xs text-slate-200"
                  >
                    {THINKING_MODE_OPTIONS.map((opt) => (
                      <option key={opt.value} value={opt.value}>
                        T3 思考：{opt.label}
                      </option>
                    ))}
                  </select>
                </div>
                {renderTierBadge('fast')}
              </div>

              {/* E1: Embedding */}
              <div className="rounded-xl border border-slate-800 bg-slate-900 p-5 space-y-4">
                <div className="flex flex-wrap items-center justify-between gap-2">
                  <div className="flex items-center gap-2">
                    <span className="rounded-md border border-slate-700 bg-slate-950 text-slate-200 px-2 py-0.5 text-[11px] font-semibold">
                      E1 向量
                    </span>
                    <span className="text-sm font-semibold text-slate-100">RAG 检索向量模式</span>
                  </div>
                  <div className="flex items-center gap-2">
                    <span className="text-[11px] text-slate-500 hidden sm:inline">
                      推荐：本地混合（零成本）或 BAAI/bge-m3
                    </span>
                    <button
                      type="button"
                      onClick={() => handleTestTier('embedding')}
                      disabled={testingTier !== null}
                      className="inline-flex items-center gap-1 rounded-lg border border-slate-800 bg-slate-950 px-2.5 py-1 text-xs text-slate-200 hover:border-slate-700 disabled:opacity-50 transition cursor-pointer"
                    >
                      {testingTier === 'embedding' ? <Loader2 className="w-3 h-3 animate-spin" /> : <Wifi className="w-3 h-3 opacity-80" />}
                      校验 E1
                    </button>
                  </div>
                </div>

                <div className="grid grid-cols-1 md:grid-cols-2 gap-3">
                  <button
                    type="button"
                    onClick={() => patchForm({ embedding_mode: 'local_hybrid' })}
                    className={`text-left rounded-xl border p-3.5 transition cursor-pointer ${
                      form.embedding_mode === 'local_hybrid'
                        ? 'border-slate-400 bg-slate-950 shadow-xs'
                        : 'border-slate-800 bg-slate-950/50 hover:border-slate-700'
                    }`}
                  >
                    <div className="flex items-center justify-between">
                      <span className="text-xs font-semibold text-slate-100">
                        本地中文分词 + 多列 FTS5 混合检索
                      </span>
                      <span className="rounded bg-slate-900 border border-slate-800 px-1.5 py-0.5 text-[10px] text-slate-400">
                        默认零成本
                      </span>
                    </div>
                    <div className="text-[11px] text-slate-500 mt-1.5 leading-relaxed">
                      无需调用 Embedding API，千章小说毫秒级倒排检索。
                    </div>
                  </button>

                  <button
                    type="button"
                    onClick={() => patchForm({ embedding_mode: 'api' })}
                    className={`text-left rounded-xl border p-3.5 transition cursor-pointer ${
                      form.embedding_mode === 'api'
                        ? 'border-slate-400 bg-slate-950 shadow-xs'
                        : 'border-slate-800 bg-slate-950/50 hover:border-slate-700'
                    }`}
                  >
                    <div className="flex items-center justify-between">
                      <span className="text-xs font-semibold text-slate-100">
                        API 向量模型 + FTS5 RRF 混合检索
                      </span>
                      <span className="rounded bg-slate-900 border border-slate-800 px-1.5 py-0.5 text-[10px] text-slate-400">
                        强语义泛化
                      </span>
                    </div>
                    <div className="text-[11px] text-slate-500 mt-1.5 leading-relaxed">
                      结合稠密语义向量与关键词倒排，推荐 BAAI/bge-m3。
                    </div>
                  </button>
                </div>

                {form.embedding_mode === 'api' && (
                  <div className="grid grid-cols-1 md:grid-cols-3 gap-3 pt-1">
                    <div>
                      <label className="block text-xs text-slate-400 mb-1.5">Embedding Base URL</label>
                      <input
                        type="text"
                        value={form.embedding_base_url || ''}
                        onChange={(e) => patchForm({ embedding_base_url: e.target.value })}
                        placeholder="https://api.siliconflow.cn/v1"
                        className="w-full rounded-lg border border-slate-800 bg-slate-950 px-3 py-2 text-xs text-slate-100 placeholder:text-slate-500 font-mono"
                      />
                    </div>
                    <div>
                      <label className="block text-xs text-slate-400 mb-1.5">Embedding Model</label>
                      <input
                        type="text"
                        value={form.embedding_model || ''}
                        onChange={(e) => patchForm({ embedding_model: e.target.value })}
                        placeholder="BAAI/bge-m3"
                        className="w-full rounded-lg border border-slate-800 bg-slate-950 px-3 py-2 text-xs text-slate-100 placeholder:text-slate-500 font-mono"
                      />
                    </div>
                    <div>
                      <label className="block text-xs text-slate-400 mb-1.5">Embedding API Key（留空复用 T2）</label>
                      <div className="relative">
                        <input
                          type={revealed.embedding ? 'text' : 'password'}
                          value={form.embedding_api_key || ''}
                          onChange={(e) => patchForm({ embedding_api_key: e.target.value })}
                          className="w-full rounded-lg border border-slate-800 bg-slate-950 pl-3 pr-8 py-2 text-xs text-slate-100 font-mono"
                        />
                        <button
                          type="button"
                          onClick={() => toggleReveal('embedding')}
                          className="absolute right-2.5 top-1/2 -translate-y-1/2 text-slate-500 hover:text-slate-200 cursor-pointer"
                        >
                          {revealed.embedding ? <EyeOff className="w-3.5 h-3.5" /> : <Eye className="w-3.5 h-3.5" />}
                        </button>
                      </div>
                    </div>
                  </div>
                )}
                {renderTierBadge('embedding')}
              </div>

              {/* Global Compliance Toggle */}
              <div className="rounded-xl border border-slate-800 bg-slate-900 px-5 py-3.5 flex flex-wrap items-center justify-between gap-3">
                <div className="flex items-center gap-2.5">
                  <ShieldCheck className="w-4 h-4 text-emerald-400 shrink-0" />
                  <div>
                    <div className="text-xs font-semibold text-slate-100">平台违禁词与红线风控默认开关</div>
                    <div className="text-[11px] text-slate-500">
                      写作台执行去 AI 味体检与闭环审计时，默认附带 2026 起点/番茄红线扫描
                    </div>
                  </div>
                </div>
                <label className="inline-flex items-center gap-2 text-xs text-slate-200 cursor-pointer select-none">
                  <input
                    type="checkbox"
                    checked={(form.compliance_enabled ?? 'true') !== 'false'}
                    onChange={(e) => patchForm({ compliance_enabled: e.target.checked ? 'true' : 'false' })}
                    className="accent-emerald-400 w-3.5 h-3.5"
                  />
                  <span>{(form.compliance_enabled ?? 'true') !== 'false' ? '已开启' : '已关闭'}</span>
                </label>
              </div>

              {/* Reader Reviews AI Participation Toggle */}
              <div className="rounded-xl border border-slate-800 bg-slate-900 px-5 py-3.5 flex flex-wrap items-center justify-between gap-3">
                <div className="flex items-center gap-2.5">
                  <Sparkles className="w-4 h-4 text-sky-400 shrink-0" />
                  <div>
                    <div className="text-xs font-semibold text-slate-100">读者评论参与拆书分析与小说生成</div>
                    <div className="text-[11px] text-slate-500">
                      开启后，AI 拆书会融合书评/段评定位高光与毒点，写作台对标参考也会按段评热度加权并注入避坑规则；关闭后仅跳过 AI 注入，不影响书评展示与 TXT+书评 导出
                    </div>
                  </div>
                </div>
                <label className="inline-flex items-center gap-2 text-xs text-slate-200 cursor-pointer select-none">
                  <input
                    type="checkbox"
                    checked={(form.reviews_in_ai_enabled ?? 'true') !== 'false'}
                    onChange={(e) => patchForm({ reviews_in_ai_enabled: e.target.checked ? 'true' : 'false' })}
                    className="accent-sky-400 w-3.5 h-3.5"
                  />
                  <span>{(form.reviews_in_ai_enabled ?? 'true') !== 'false' ? '已开启' : '已关闭'}</span>
                </label>
              </div>

              {/* Web Search Config (Manual opt-in enforced in 01 设定) */}
              <div className="rounded-xl border border-slate-800 bg-slate-900 px-5 py-4 space-y-3">
                <div className="flex flex-wrap items-center justify-between gap-3">
                  <div className="flex items-center gap-2.5">
                    <Globe2 className="w-4 h-4 text-amber-400 shrink-0" />
                    <div>
                      <div className="text-xs font-semibold text-slate-100">联网搜索（默认关闭 · 01 设定需手动勾选）</div>
                      <div className="text-[11px] text-slate-500">
                        默认关闭，不触发任何联网调用；在「01 设定」中生成、微调或续写时，仅当你手动勾选「联网检索」才会发起搜索（勾选后持续保持，直到你手动取消），避免误耗费联网费用。
                      </div>
                    </div>
                  </div>
                  <label className="inline-flex items-center gap-2 text-xs text-slate-200 cursor-pointer select-none">
                    <input
                      type="checkbox"
                      checked={form.web_search_enabled === 'true'}
                      onChange={(e) => patchForm({ web_search_enabled: e.target.checked ? 'true' : 'false' })}
                      className="accent-amber-400 w-3.5 h-3.5"
                    />
                    <span>{form.web_search_enabled === 'true' ? '全局允许' : '默认关闭'}</span>
                  </label>
                </div>
                <div className="grid grid-cols-1 md:grid-cols-2 gap-3 pt-1">
                  <label className="space-y-1 text-[11px] text-slate-400">
                    <span>搜索提供商模式</span>
                    <select
                      value={form.web_search_provider || 'auto'}
                      onChange={(e) => patchForm({ web_search_provider: e.target.value as WebSearchProvider })}
                      className="w-full rounded-lg border border-slate-700 bg-slate-950 px-2.5 py-1.5 text-xs text-slate-100 focus:outline-none focus:border-amber-400"
                    >
                      <option value="auto">自动识别（按当前 Endpoint）</option>
                      <option value="dashscope">阿里百炼 / Qwen 原生（enable_search）</option>
                      <option value="deepseek">DeepSeek Search API（/v1/tools/search）</option>
                      <option value="off">彻底关闭（忽略单次勾选）</option>
                    </select>
                  </label>
                  <label className="space-y-1 text-[11px] text-slate-400">
                    <span>最大检索结果数（1–20）</span>
                    <input
                      type="number"
                      min={1}
                      max={20}
                      value={form.web_search_max_results ?? 5}
                      onChange={(e) => {
                        const raw = Number(e.target.value);
                        const clamped = Number.isFinite(raw) ? Math.max(1, Math.min(20, Math.round(raw))) : 5;
                        patchForm({ web_search_max_results: clamped });
                      }}
                      className="w-full rounded-lg border border-slate-700 bg-slate-950 px-2.5 py-1.5 text-xs text-slate-100 focus:outline-none focus:border-amber-400"
                    />
                  </label>
                </div>
                <div className="rounded-lg border border-slate-800 bg-slate-950 px-3 py-2 text-[11px] text-slate-400 leading-relaxed">
                  计费说明：DeepSeek Search API 按次计费（复用当前 API Key，结果注入动态 user 上下文不破坏前缀缓存）；Qwen / 阿里百炼兼容模式走原生 <code className="text-slate-200">enable_search</code> 参数（不支持时自动降级）；其他暂不支持的提供商将平滑跳过联网并记录日志。
                </div>
              </div>
            </>
          )}

          {showUsage && <LlmUsagePanel key={usageReloadKey} />}

          {showStorage && (
            <>
              {/* Config Export / Import */}
              <div className="rounded-xl border border-slate-800 bg-slate-900 p-5 space-y-3">
                <div className="flex flex-wrap items-center justify-between gap-3">
                  <div>
                    <div className="text-sm font-semibold text-slate-100">配置文件导入与导出（跨设备迁移）</div>
                    <div className="text-xs text-slate-500 mt-0.5">
                      将模型路由（T1/T2/T3/E1 与思考模式）、模型单价规则、远程数据库与对象存储配置导出为 JSON，或在 Web / 桌面 / 安卓端间一键导入。
                    </div>
                  </div>
                  <div className="flex flex-wrap items-center gap-2">
                    <button
                      type="button"
                      onClick={async () => {
                        try {
                          const res = await trendsApi.exportAllSettings(false);
                          const blob = new Blob([JSON.stringify(res, null, 2)], { type: 'application/json' });
                          const url = URL.createObjectURL(blob);
                          const a = document.createElement('a');
                          a.href = url;
                          a.download = 'moshu_writer_config.json';
                          a.click();
                          URL.revokeObjectURL(url);
                          setStorageOk('已导出完整配置文件 moshu_writer_config.json');
                        } catch (err) {
                          setStorageErr(`导出配置失败: ${(err as Error).message}`);
                        }
                      }}
                      className="inline-flex items-center gap-1.5 rounded-lg border border-slate-800 bg-slate-950 px-3 py-1.5 text-xs text-slate-200 hover:border-slate-700 transition cursor-pointer"
                    >
                      <Download className="w-3.5 h-3.5" />
                      导出配置 (.json)
                    </button>
                    <button
                      type="button"
                      onClick={async () => {
                        try {
                          const res = await trendsApi.exportAllSettings(true);
                          const blob = new Blob([JSON.stringify(res, null, 2)], { type: 'application/json' });
                          const url = URL.createObjectURL(blob);
                          const a = document.createElement('a');
                          a.href = url;
                          a.download = 'moshu_writer_config_redacted.json';
                          a.click();
                          URL.revokeObjectURL(url);
                          setStorageOk('已导出脱敏配置（API Key / 密码已自动打码）');
                        } catch (err) {
                          setStorageErr(`导出脱敏配置失败: ${(err as Error).message}`);
                        }
                      }}
                      title="仅导出模型路由结构，所有 API Key 与密钥均自动脱敏打码"
                      className="inline-flex items-center gap-1.5 rounded-lg border border-emerald-500/35 bg-emerald-500/10 px-3 py-1.5 text-xs text-emerald-300 hover:bg-emerald-500/20 transition cursor-pointer"
                    >
                      <ShieldCheck className="w-3.5 h-3.5" />
                      脱敏导出
                    </button>
                    <label className="inline-flex items-center gap-1.5 rounded-lg bg-slate-100 px-3 py-1.5 text-xs font-semibold text-slate-950 hover:opacity-90 transition cursor-pointer">
                      <Upload className="w-3.5 h-3.5" />
                      导入配置 (.json)
                      <input
                        type="file"
                        accept=".json"
                        className="hidden"
                        onChange={async (e) => {
                          const file = e.target.files?.[0];
                          e.target.value = '';
                          if (!file) return;
                          try {
                            const text = await file.text();
                            const parsed = JSON.parse(text);
                            const map = parsed.settings && typeof parsed.settings === 'object' ? parsed.settings : parsed;
                            await trendsApi.importAllSettings(map);
                            const [newS, newSt] = await Promise.all([api.getSettings(), trendsApi.getStorageConfig()]);
                            if (!mountedRef.current) return;
                            setForm((prev) => ({ ...prev, ...newS }));
                            setStorageCfg(newSt);
                            setModelDirty(false);
                            setStorageDirty(false);
                            setUsageReloadKey((k) => k + 1);
                            setStorageOk('配置导入成功（含模型路由与单价规则），已立即生效');
                          } catch (err) {
                            setStorageErr(`导入失败: ${(err as Error).message}`);
                          }
                        }}
                      />
                    </label>
                  </div>
                </div>

                <div className="border-t border-slate-800 pt-3 flex flex-wrap items-center justify-between gap-3">
                  <div>
                    <div className="text-xs font-semibold text-slate-200">全量业务数据本地备份与恢复（不含配置 · Schema v4 冲突安全）</div>
                    <div className="text-[11px] text-slate-500 mt-0.5">
                      一键导出/导入全部业务数据（作品、章节与时间地点、冲突保留快照、时序图谱、流水账本、个人文风标本、角色声纹、卷记忆、公式、榜单、拆书与参考书库）。
                    </div>
                  </div>
                  <div className="flex flex-wrap items-center gap-2">
                    <button
                      type="button"
                      disabled={storageBusy}
                      onClick={async () => {
                        setStorageBusy(true);
                        try {
                          const blob = await trendsApi.exportFullDataBackup();
                          const url = URL.createObjectURL(blob);
                          const a = document.createElement('a');
                          a.href = url;
                          a.download = `moshu_full_backup_${new Date().toISOString().slice(0, 10)}.json.gz`;
                          a.click();
                          URL.revokeObjectURL(url);
                          setStorageOk('已导出全量业务数据压缩备份 (.json.gz，不含配置)');
                        } catch (err) {
                          setStorageErr(`导出失败: ${(err as Error).message}`);
                        } finally {
                          if (mountedRef.current) setStorageBusy(false);
                        }
                      }}
                      className="inline-flex items-center gap-1.5 rounded-lg border border-slate-800 bg-slate-950 px-3 py-1.5 text-xs text-slate-200 hover:border-slate-700 disabled:opacity-50 transition cursor-pointer"
                    >
                      <Download className="w-3.5 h-3.5" />
                      导出全量数据 (.json.gz)
                    </button>
                    <label className={`inline-flex items-center gap-1.5 rounded-lg border border-slate-800 bg-slate-950 px-3 py-1.5 text-xs text-slate-200 hover:border-slate-700 transition cursor-pointer ${storageBusy ? 'opacity-50 pointer-events-none' : ''}`}>
                      <Upload className="w-3.5 h-3.5" />
                      导入全量数据恢复
                      <input
                        type="file"
                        accept=".gz,.json"
                        className="hidden"
                        disabled={storageBusy}
                        onChange={async (e) => {
                          const file = e.target.files?.[0];
                          e.target.value = '';
                          if (!file) return;
                          if (!window.confirm(`确定导入「${file.name}」并合并恢复到本地数据库吗？（同名作品的设定、章节与图谱将以备份内容为准更新）`)) {
                            return;
                          }
                          setStorageBusy(true);
                          try {
                            const r = await trendsApi.importFullDataBackup(file);
                            const v3Extra = [
                              r.entity_snapshots_count ? `${r.entity_snapshots_count} 条时序快照` : '',
                              r.exemplars_count ? `${r.exemplars_count} 段高光范本` : '',
                              r.volume_memories_count ? `${r.volume_memories_count} 条卷记忆` : '',
                              r.conflicts_preserved_count ? `保留 ${r.conflicts_preserved_count} 份冲突快照` : '',
                            ]
                              .filter(Boolean)
                              .join('、');
                            setStorageOk(
                              `已恢复全量数据：${r.projects_count} 部作品、${r.chapters_count} 章节、${r.reports_count ?? 0} 份拆书报告、${r.rank_lists_count ?? 0} 条榜单、${r.formulas_count ?? 0} 条公式、${r.rag_books_count ?? 0} 本参考书${v3Extra ? `（含 ${v3Extra}）` : ''}`
                            );
                          } catch (err) {
                            setStorageErr(`导入失败: ${(err as Error).message}`);
                          } finally {
                            if (mountedRef.current) setStorageBusy(false);
                          }
                        }}
                      />
                    </label>
                  </div>
                </div>
              </div>

              {/* Remote PostgreSQL + Object Storage */}
              <div className="rounded-xl border border-slate-800 bg-slate-900 p-5 space-y-4">
                <div className="flex flex-wrap items-center justify-between gap-2">
                  <div className="flex items-center gap-2 text-sm font-semibold text-slate-100">
                    <Database className="w-4 h-4 text-slate-400" />
                    远程 PostgreSQL 与对象存储 (S3 / R2 / OSS / Supabase)
                  </div>
                  <button
                    type="button"
                    onClick={async () => {
                      const next = !pgGuideOpen;
                      setPgGuideOpen(next);
                      if (next && !pgSqlText) {
                        trendsApi.getPgSql().then((r) => setPgSqlText(r.sql)).catch(() => {});
                      }
                    }}
                    className="text-xs text-slate-400 hover:text-slate-100 underline cursor-pointer"
                  >
                    {pgGuideOpen ? '收起接入教程' : '查看 PG 接入与建表说明'}
                  </button>
                </div>

                {pgGuideOpen && (
                  <div className="rounded-xl border border-slate-800 bg-slate-950 p-4 space-y-2 text-xs text-slate-300 leading-relaxed">
                    <div className="font-semibold text-slate-100">推荐 PostgreSQL 平台与快速接入：</div>
                    <ul className="list-disc pl-5 space-y-1 text-slate-400">
                      <li><strong className="text-slate-200">Supabase（首推，免费 500MB + 自带对象存储）</strong>：新建项目 → Settings → Database → 复制 Connection string (URI)。</li>
                      <li><strong className="text-slate-200">Neon（无服务器 PG，免运维休眠唤醒）</strong>：neon.tech 新建项目即可获得 `postgresql://...` 连接串。</li>
                      <li><strong className="text-slate-200">国内低延迟 / 自建 Docker</strong>：`docker run -d -p 5432:5432 -e POSTGRES_PASSWORD=12345 pgvector/pgvector:pg16`。</li>
                      <li><strong className="text-slate-200">自动建表</strong>：填入下方连接串后点击「保存并自动建表」，后端会自动执行 `CREATE TABLE IF NOT EXISTS` 创建全部表结构。</li>
                    </ul>
                    {pgSqlText && (
                      <details className="pt-1">
                        <summary className="cursor-pointer text-slate-200">展开查看 init_pg.sql</summary>
                        <pre className="mt-2 rounded-lg border border-slate-800 bg-slate-900 p-2.5 text-[11px] overflow-x-auto max-h-48">{pgSqlText}</pre>
                      </details>
                    )}
                  </div>
                )}

                <div>
                  <label className="block text-xs text-slate-400 mb-1.5">PostgreSQL 连接串 (PG DSN)</label>
                  <div className="relative">
                    <input
                      type={revealed.pg_dsn ? 'text' : 'password'}
                      value={storageCfg.pg_dsn}
                      onChange={(e) => patchStorage({ pg_dsn: e.target.value })}
                      placeholder="postgresql://postgres:密码@db.xxx.supabase.co:5432/postgres"
                      className="w-full rounded-lg border border-slate-800 bg-slate-950 pl-3 pr-8 py-2 text-xs text-slate-100 font-mono"
                    />
                    <button
                      type="button"
                      onClick={() => toggleReveal('pg_dsn')}
                      className="absolute right-2.5 top-1/2 -translate-y-1/2 text-slate-500 hover:text-slate-200 cursor-pointer"
                    >
                      {revealed.pg_dsn ? <EyeOff className="w-3.5 h-3.5" /> : <Eye className="w-3.5 h-3.5" />}
                    </button>
                  </div>
                </div>

                <div className="flex flex-wrap items-center gap-2">
                  <button
                    type="button"
                    disabled={storageBusy}
                    onClick={async () => {
                      setStorageBusy(true);
                      try {
                        await trendsApi.updateStorageConfig(storageCfg);
                        if (mountedRef.current) setStorageDirty(false);
                        const r = await trendsApi.initPg(storageCfg.pg_dsn);
                        setStorageOk(r.detail);
                      } catch (e) {
                        setStorageErr((e as Error).message);
                      } finally {
                        if (mountedRef.current) setStorageBusy(false);
                      }
                    }}
                    className="rounded-lg bg-slate-100 px-3 py-1.5 text-xs font-semibold text-slate-950 hover:opacity-90 disabled:opacity-50 transition cursor-pointer"
                  >
                    保存并自动建表 (PG)
                  </button>
                  <button
                    type="button"
                    disabled={storageBusy}
                    onClick={async () => {
                      setStorageBusy(true);
                      try {
                        await trendsApi.updateStorageConfig(storageCfg);
                        if (mountedRef.current) setStorageDirty(false);
                        const r = await trendsApi.pushPg(storageCfg.pg_dsn);
                        setStorageOk(`已同步 ${r.synced_projects} 部作品、${r.synced_chapters} 章节到远程 PG`);
                      } catch (e) {
                        setStorageErr((e as Error).message);
                      } finally {
                        if (mountedRef.current) setStorageBusy(false);
                      }
                    }}
                    className="rounded-lg border border-slate-800 bg-slate-950 px-3 py-1.5 text-xs text-slate-200 hover:border-slate-700 disabled:opacity-50 transition cursor-pointer"
                  >
                    全量同步到远程 PG
                  </button>
                </div>

                <div className="border-t border-slate-800 pt-4 space-y-3">
                  <div className="flex items-center gap-2 text-xs font-semibold text-slate-200">
                    <Cloud className="w-4 h-4 text-slate-400" />
                    对象存储全量云同步（Schema v3：核心包含时序快照/高光范本 + 参考书库 gzip 分包）
                  </div>
                  <div className="grid grid-cols-1 md:grid-cols-3 gap-3">
                    <div>
                      <label className="block text-xs text-slate-400 mb-1.5">存储类型</label>
                      <select
                        value={storageCfg.obj_provider}
                        onChange={(e) => patchStorage({ obj_provider: e.target.value as 's3' | 'supabase_storage' })}
                        className="w-full rounded-lg border border-slate-800 bg-slate-950 px-3 py-2 text-xs text-slate-100"
                      >
                        <option value="s3">S3 兼容（阿里云OSS / 腾讯云COS / R2 / MinIO）</option>
                        <option value="supabase_storage">Supabase Storage</option>
                      </select>
                    </div>
                    <div>
                      <label className="block text-xs text-slate-400 mb-1.5">Endpoint URL</label>
                      <input
                        type="text"
                        value={storageCfg.obj_endpoint}
                        onChange={(e) => patchStorage({ obj_endpoint: e.target.value })}
                        placeholder="https://oss-cn-hangzhou.aliyuncs.com"
                        className="w-full rounded-lg border border-slate-800 bg-slate-950 px-3 py-2 text-xs text-slate-100 font-mono"
                      />
                    </div>
                    <div>
                      <label className="block text-xs text-slate-400 mb-1.5">Bucket 名称</label>
                      <input
                        type="text"
                        value={storageCfg.obj_bucket}
                        onChange={(e) => patchStorage({ obj_bucket: e.target.value })}
                        placeholder="moshu-novels"
                        className="w-full rounded-lg border border-slate-800 bg-slate-950 px-3 py-2 text-xs text-slate-100 font-mono"
                      />
                    </div>
                    <div>
                      <label className="block text-xs text-slate-400 mb-1.5">Region (S3 必填，R2 填 auto)</label>
                      <input
                        type="text"
                        value={storageCfg.obj_region}
                        onChange={(e) => patchStorage({ obj_region: e.target.value })}
                        className="w-full rounded-lg border border-slate-800 bg-slate-950 px-3 py-2 text-xs text-slate-100 font-mono"
                      />
                    </div>
                    <div>
                      <label className="block text-xs text-slate-400 mb-1.5">Access Key / Supabase Key</label>
                      <div className="relative">
                        <input
                          type={revealed.obj_ak ? 'text' : 'password'}
                          value={storageCfg.obj_access_key}
                          onChange={(e) => patchStorage({ obj_access_key: e.target.value })}
                          className="w-full rounded-lg border border-slate-800 bg-slate-950 pl-3 pr-8 py-2 text-xs text-slate-100 font-mono"
                        />
                        <button
                          type="button"
                          onClick={() => toggleReveal('obj_ak')}
                          className="absolute right-2.5 top-1/2 -translate-y-1/2 text-slate-500 hover:text-slate-200 cursor-pointer"
                        >
                          {revealed.obj_ak ? <EyeOff className="w-3.5 h-3.5" /> : <Eye className="w-3.5 h-3.5" />}
                        </button>
                      </div>
                    </div>
                    <div>
                      <label className="block text-xs text-slate-400 mb-1.5">Secret Key（Supabase 可留空）</label>
                      <div className="relative">
                        <input
                          type={revealed.obj_sk ? 'text' : 'password'}
                          value={storageCfg.obj_secret_key}
                          onChange={(e) => patchStorage({ obj_secret_key: e.target.value })}
                          className="w-full rounded-lg border border-slate-800 bg-slate-950 pl-3 pr-8 py-2 text-xs text-slate-100 font-mono"
                        />
                        <button
                          type="button"
                          onClick={() => toggleReveal('obj_sk')}
                          className="absolute right-2.5 top-1/2 -translate-y-1/2 text-slate-500 hover:text-slate-200 cursor-pointer"
                        >
                          {revealed.obj_sk ? <EyeOff className="w-3.5 h-3.5" /> : <Eye className="w-3.5 h-3.5" />}
                        </button>
                      </div>
                    </div>
                  </div>
                  <div className="flex flex-wrap items-center justify-between gap-2 rounded-lg border border-slate-800/80 bg-slate-950/60 px-3 py-2">
                    <div>
                      <div className="text-xs font-medium text-slate-200">
                        启动后后台静默拉取 · 关闭前后台静默推送（支持删除同步）
                      </div>
                      <div className="text-[11px] text-slate-500">
                        已配置对象存储凭证时，不阻塞应用秒开，在后台静默拉取云端最新数据合并；关闭后在后台静默推送全库并同步删除墓碑；无网络时自动降级本地离线。
                      </div>
                    </div>
                    <label className="inline-flex items-center gap-2 text-xs text-slate-200 cursor-pointer shrink-0">
                      <input
                        type="checkbox"
                        checked={(storageCfg.auto_cloud_sync ?? 'true') !== 'false'}
                        onChange={(e) =>
                          patchStorage({ auto_cloud_sync: e.target.checked ? 'true' : 'false' })
                        }
                        className="rounded border-slate-700 bg-slate-900 accent-amber-400"
                      />
                      <span>{(storageCfg.auto_cloud_sync ?? 'true') !== 'false' ? '已开启' : '已关闭'}</span>
                    </label>
                  </div>
                  <div className="flex flex-wrap items-center gap-2">
                    <button
                      type="button"
                      disabled={storageBusy}
                      onClick={async () => {
                        setStorageBusy(true);
                        try {
                          await trendsApi.updateStorageConfig(storageCfg);
                          if (mountedRef.current) setStorageDirty(false);
                          setStorageOk('对象存储配置已保存');
                        } catch (e) {
                          setStorageErr(`保存失败：${(e as Error).message}`);
                        } finally {
                          if (mountedRef.current) setStorageBusy(false);
                        }
                      }}
                      className={`rounded-lg px-3 py-1.5 text-xs font-semibold hover:opacity-90 disabled:opacity-50 transition cursor-pointer ${
                        storageDirty ? 'bg-amber-400 text-slate-950' : 'bg-slate-100 text-slate-950'
                      }`}
                    >
                      {storageDirty ? '保存存储配置*' : '保存存储配置'}
                    </button>
                    <button
                      type="button"
                      disabled={storageBusy}
                      onClick={async () => {
                        setStorageBusy(true);
                        try {
                          await trendsApi.updateStorageConfig(storageCfg);
                          if (mountedRef.current) setStorageDirty(false);
                          const r = await trendsApi.testObjectStorage();
                          setStorageOk(`对象存储测试上传成功：${r.url}`);
                        } catch (e) {
                          setStorageErr((e as Error).message);
                        } finally {
                          if (mountedRef.current) setStorageBusy(false);
                        }
                      }}
                      className="rounded-lg border border-slate-800 bg-slate-950 px-3 py-1.5 text-xs text-slate-200 hover:border-slate-700 disabled:opacity-50 transition cursor-pointer"
                    >
                      测试对象存储上传
                    </button>
                    <button
                      type="button"
                      disabled={storageBusy}
                      onClick={async () => {
                        setStorageBusy(true);
                        try {
                          await trendsApi.updateStorageConfig(storageCfg);
                          if (mountedRef.current) setStorageDirty(false);
                          const r = await trendsApi.syncPushObjectStorage();
                          const coreKb = Math.round((r.core_size || 0) / 1024);
                          const ragKb = Math.round((r.rag_size || 0) / 1024);
                          setStorageOk(
                            `已上传全量数据到对象存储（${r.projects_count} 部作品、${r.chapters_count} 章节、${r.reports_count ?? 0} 份拆书报告、${r.rank_lists_count ?? 0} 条榜单、${r.formulas_count ?? 0} 条公式、${r.rag_books_count ?? 0} 本参考书；核心包 ${coreKb}KB + 书库包 ${ragKb}KB）`
                          );
                        } catch (e) {
                          setStorageErr((e as Error).message);
                        } finally {
                          if (mountedRef.current) setStorageBusy(false);
                        }
                      }}
                      className="rounded-lg border border-slate-800 bg-slate-950 px-3 py-1.5 text-xs text-slate-200 hover:border-slate-700 disabled:opacity-50 transition cursor-pointer"
                    >
                      上传全量数据到云端
                    </button>
                    <button
                      type="button"
                      disabled={storageBusy}
                      onClick={async () => {
                        if (!window.confirm('确定从云端对象存储拉取并合并到本地数据库吗？（同名作品的设定、章节与图谱将以云端版本为准更新）')) {
                          return;
                        }
                        setStorageBusy(true);
                        try {
                          await trendsApi.updateStorageConfig(storageCfg);
                          if (mountedRef.current) setStorageDirty(false);
                          const r = await trendsApi.syncPullObjectStorage();
                          const v3Extra = [
                            r.entity_snapshots_count ? `${r.entity_snapshots_count} 条时序快照` : '',
                            r.exemplars_count ? `${r.exemplars_count} 段高光范本` : '',
                            r.volume_memories_count ? `${r.volume_memories_count} 条卷记忆` : '',
                            r.conflicts_preserved_count ? `保留 ${r.conflicts_preserved_count} 份双端冲突快照` : '',
                          ]
                            .filter(Boolean)
                            .join('、');
                          setStorageOk(
                            `已从对象存储拉取并合并：${r.projects_count} 部作品、${r.chapters_count} 章节、${r.reports_count ?? 0} 份拆书报告、${r.rank_lists_count ?? 0} 条榜单、${r.formulas_count ?? 0} 条公式、${r.rag_books_count ?? 0} 本参考书${v3Extra ? `（含 ${v3Extra}）` : ''}`
                          );
                        } catch (e) {
                          setStorageErr((e as Error).message);
                        } finally {
                          if (mountedRef.current) setStorageBusy(false);
                        }
                      }}
                      className="rounded-lg border border-slate-800 bg-slate-950 px-3 py-1.5 text-xs text-slate-200 hover:border-slate-700 disabled:opacity-50 transition cursor-pointer"
                    >
                      从云端拉取全量合并
                    </button>
                  </div>
                </div>

                {storageStatus && (
                  <div
                    className={`flex items-center gap-2 rounded-lg border px-3 py-2 text-xs break-all ${
                      storageStatus.type === 'ok'
                        ? 'border-emerald-500/30 bg-emerald-500/10 text-emerald-300'
                        : 'border-rose-500/30 bg-rose-500/10 text-rose-300'
                    }`}
                  >
                    {storageStatus.type === 'ok' ? (
                      <CheckCircle2 className="w-3.5 h-3.5 shrink-0" />
                    ) : (
                      <XCircle className="w-3.5 h-3.5 shrink-0" />
                    )}
                    <span>{storageStatus.msg}</span>
                  </div>
                )}
              </div>
            </>
          )}

          {showLogs && <SystemLogsPanel />}
        </div>
      </div>
    </div>
  );
}
