import { useCallback, useEffect, useState } from 'react';
import {
  AlertTriangle,
  Bug,
  ChevronDown,
  ChevronUp,
  Copy,
  FileCode2,
  FileJson,
  FileText,
  Loader2,
  RefreshCw,
  Search,
  Trash2,
} from 'lucide-react';
import { api } from '../api';
import { toast as globalToast } from '../utils/toast';
import type { SystemLogEntry, SystemLogsResponse } from '../types';

const LEVEL_OPTIONS = [
  { value: 'all', label: '全部级别' },
  { value: 'ERROR', label: 'ERROR 错误' },
  { value: 'PARSE', label: 'PARSE 解析异常' },
  { value: 'SLOW', label: 'SLOW 慢请求 (>1s)' },
  { value: 'WARNING', label: 'WARNING 警告' },
  { value: 'CRITICAL', label: 'CRITICAL 严重' },
];

const CATEGORY_OPTIONS = [
  { value: 'all', label: '全部分类' },
  { value: 'parse_error', label: '解析异常' },
  { value: 'slow_request', label: '慢请求 (>1s)' },
  { value: 'crawler', label: '爬虫 / 榜单' },
  { value: 'api_error', label: '后端 API' },
  { value: 'llm', label: '大模型调用' },
  { value: 'frontend', label: '前端运行时' },
  { value: 'sync', label: '云端同步' },
  { value: 'background', label: '后台任务' },
  { value: 'system', label: '系统综合' },
];

const CATEGORY_LABEL_MAP: Record<string, string> = Object.fromEntries(
  CATEGORY_OPTIONS.filter((x) => x.value !== 'all').map((x) => [x.value, x.label])
);

function formatBytes(n: number): string {
  if (!n || n <= 0) return '0 B';
  if (n >= 1024 * 1024) return `${(n / (1024 * 1024)).toFixed(2)} MB`;
  if (n >= 1024) return `${(n / 1024).toFixed(1)} KB`;
  return `${n} B`;
}

function levelBadgeClass(level: string): string {
  const lv = (level || '').toUpperCase();
  if (lv === 'ERROR' || lv === 'CRITICAL') {
    return 'border-rose-500/40 bg-rose-500/15 text-rose-400';
  }
  if (lv === 'PARSE') {
    return 'border-amber-500/40 bg-amber-500/15 text-amber-400';
  }
  if (lv === 'SLOW') {
    return 'border-sky-500/40 bg-sky-500/15 text-sky-400';
  }
  if (lv === 'WARNING') {
    return 'border-yellow-500/35 bg-yellow-500/10 text-yellow-400';
  }
  return 'border-slate-700 bg-slate-900 text-slate-400';
}

export function SystemLogsPanel() {
  const [level, setLevel] = useState('all');
  const [category, setCategory] = useState('all');
  const [sortBy, setSortBy] = useState<'recent' | 'slowest'>('recent');
  const [query, setQuery] = useState('');
  const [data, setData] = useState<SystemLogsResponse | null>(null);
  const [loading, setLoading] = useState(true);
  const [exportingFmt, setExportingFmt] = useState<'md' | 'json' | 'log' | null>(null);
  const [clearing, setClearing] = useState(false);
  const [expandedIds, setExpandedIds] = useState<Record<number, boolean>>({});

  const loadLogs = useCallback(
    async (silent = false) => {
      if (!silent) setLoading(true);
      try {
        const res = await api.listSystemLogs({ level, category, q: query, sort_by: sortBy, limit: 150 });
        setData(res);
        if (res.latest_id && res.latest_id > 0) {
          try {
            localStorage.setItem('moshu:logs_seen_id', String(res.latest_id));
          } catch {}
          window.dispatchEvent(new CustomEvent('moshu:logs-read', { detail: { latestId: res.latest_id } }));
        }
      } catch (err) {
        globalToast.error(`加载系统日志失败：${(err as Error).message}`);
      } finally {
        if (!silent) setLoading(false);
      }
    },
    [level, category, query, sortBy]
  );

  useEffect(() => {
    const timer = window.setTimeout(() => {
      void loadLogs(false);
    }, 180);
    return () => window.clearTimeout(timer);
  }, [loadLogs]);

  const toggleExpand = (id: number) => {
    setExpandedIds((prev) => ({ ...prev, [id]: !prev[id] }));
  };

  const handleExport = async (fmt: 'md' | 'json' | 'log') => {
    setExportingFmt(fmt);
    try {
      const url = api.getSystemLogsExportUrl(fmt, { level, category, q: query, limit: 500 });
      const res = await fetch(url);
      if (!res.ok) {
        const err = await res.json().catch(() => ({ detail: res.statusText }));
        throw new Error(err.detail || res.statusText);
      }
      const blob = await res.blob();
      const cd = res.headers.get('Content-Disposition') || '';
      const m = cd.match(/filename="?([^"]+)"?/i);
      const ext = fmt === 'md' ? 'md' : fmt === 'json' ? 'json' : 'log';
      const filename = m?.[1] || `moshu_system_logs.${ext}`;
      const dlUrl = URL.createObjectURL(blob);
      const a = document.createElement('a');
      a.href = dlUrl;
      a.download = filename;
      document.body.appendChild(a);
      a.click();
      a.remove();
      URL.revokeObjectURL(dlUrl);
      globalToast.success(`已导出诊断日志：${filename}`);
    } catch (err) {
      globalToast.error(`导出日志失败：${(err as Error).message}`);
    } finally {
      setExportingFmt(null);
    }
  };

  const handleCopyEntry = (entry: SystemLogEntry) => {
    const text = [
      `[${entry.created_at}] [${entry.level}] [${entry.category}] (${entry.source}) #${entry.id}`,
      `摘要：${entry.message}`,
      Object.keys(entry.context || {}).length > 0
        ? `上下文：${JSON.stringify(entry.context, null, 2)}`
        : '',
      entry.detail ? `详情/堆栈：\n${entry.detail}` : '',
    ]
      .filter(Boolean)
      .join('\n');
    navigator.clipboard.writeText(text);
    globalToast.success(`已复制日志 #${entry.id} 到剪贴板`);
  };

  const handleCopyRecentSummary = () => {
    const recent = items.slice(0, 10);
    if (!recent.length) {
      globalToast.error('当前没有可复制的日志记录');
      return;
    }
    const lines = [
      `=== 最近 ${recent.length} 条系统诊断日志摘要（筛选：级别=${level} 分类=${category} 排序=${sortBy}）===`,
      ...recent.map(
        (it) =>
          `#${it.id} [${it.created_at}] [${it.level}] [${it.category}] (${it.source})${
            it.elapsed_ms ? ` [${it.elapsed_ms.toFixed(0)}ms]` : ''
          } ${it.message}`
      ),
    ];
    navigator.clipboard.writeText(lines.join('\n'));
    globalToast.success(`已复制最近 ${recent.length} 条日志摘要到剪贴板`);
  };

  const handleClearLogs = async () => {
    if (!window.confirm('确定清空全部已记录的系统错误与解析异常日志吗？')) return;
    setClearing(true);
    try {
      const res = await api.clearSystemLogs();
      globalToast.success(`已清空 ${res.deleted} 条系统日志`);
      await loadLogs(true);
    } catch (err) {
      globalToast.error(`清空日志失败：${(err as Error).message}`);
    } finally {
      setClearing(false);
    }
  };

  const items = data?.items || [];
  const errCount = (data?.level_counts?.ERROR || 0) + (data?.level_counts?.CRITICAL || 0);
  const parseCount = (data?.level_counts?.PARSE || 0) + (data?.category_counts?.parse_error || 0);
  const slowCount = data?.level_counts?.SLOW || data?.category_counts?.slow_request || 0;
  const warnCount = data?.level_counts?.WARNING || 0;

  return (
    <div className="rounded-xl border border-slate-800 bg-slate-900 p-5 space-y-4">
      {/* Header */}
      <div className="flex flex-wrap items-start justify-between gap-3">
        <div className="space-y-1">
          <div className="flex items-center gap-2">
            <Bug className="w-4 h-4 text-amber-400" />
            <span className="text-sm font-semibold text-slate-100">系统错误与解析异常日志</span>
            <span className="rounded-full border border-slate-700 bg-slate-950 px-2 py-0.5 text-[10px] text-slate-400 tabular-nums">
              共 {data?.all_total ?? 0} 条 · 磁盘 {formatBytes(data?.log_file_size ?? 0)}
            </span>
          </div>
          <p className="text-xs text-slate-400">
            自动捕获后端异常、API 报错、榜单/书荒/JSON 解析失败与前端崩溃；自动脱敏 API Key / Cookie / 密码，可直接导出用于问题排查与修复。
          </p>
        </div>

        {/* Export & Actions */}
        <div className="flex flex-wrap items-center gap-1.5">
          <button
            type="button"
            disabled={exportingFmt !== null}
            onClick={() => void handleExport('md')}
            title="导出 Markdown 诊断分析报告（含运行环境、统计摘要与完整堆栈，推荐发给 AI 排查）"
            className="inline-flex items-center gap-1.5 rounded-lg bg-slate-100 px-3 py-1.5 text-xs font-semibold text-slate-950 hover:opacity-90 disabled:opacity-50 transition cursor-pointer"
          >
            {exportingFmt === 'md' ? <Loader2 className="w-3.5 h-3.5 animate-spin" /> : <FileText className="w-3.5 h-3.5" />}
            导出诊断报告 (.md)
          </button>
          <button
            type="button"
            disabled={exportingFmt !== null}
            onClick={() => void handleExport('json')}
            className="inline-flex items-center gap-1 rounded-lg border border-slate-800 bg-slate-950 px-2.5 py-1.5 text-xs text-slate-200 hover:border-slate-700 disabled:opacity-50 transition cursor-pointer"
          >
            {exportingFmt === 'json' ? <Loader2 className="w-3 h-3 animate-spin" /> : <FileJson className="w-3 h-3" />}
            .json
          </button>
          <button
            type="button"
            disabled={exportingFmt !== null}
            onClick={() => void handleExport('log')}
            className="inline-flex items-center gap-1 rounded-lg border border-slate-800 bg-slate-950 px-2.5 py-1.5 text-xs text-slate-200 hover:border-slate-700 disabled:opacity-50 transition cursor-pointer"
          >
            {exportingFmt === 'log' ? <Loader2 className="w-3 h-3 animate-spin" /> : <FileCode2 className="w-3 h-3" />}
            .log
          </button>
          <button
            type="button"
            disabled={items.length === 0}
            onClick={handleCopyRecentSummary}
            title="一键复制当前列表前 10 条日志摘要，方便直接粘贴分析"
            className="inline-flex items-center gap-1 rounded-lg border border-slate-800 bg-slate-950 px-2.5 py-1.5 text-xs text-slate-200 hover:border-slate-700 disabled:opacity-40 transition cursor-pointer"
          >
            <Copy className="w-3 h-3" />
            复制近10条
          </button>
          <button
            type="button"
            disabled={loading}
            onClick={() => void loadLogs(false)}
            className="inline-flex items-center gap-1 rounded-lg border border-slate-800 bg-slate-950 px-2.5 py-1.5 text-xs text-slate-300 hover:border-slate-700 disabled:opacity-50 transition cursor-pointer"
          >
            <RefreshCw className={`w-3.5 h-3.5 ${loading ? 'animate-spin' : ''}`} />
            刷新
          </button>
          <button
            type="button"
            disabled={clearing || (data?.all_total ?? 0) === 0}
            onClick={() => void handleClearLogs()}
            className="inline-flex items-center gap-1 rounded-lg border border-rose-500/30 bg-rose-500/10 px-2.5 py-1.5 text-xs text-rose-400 hover:bg-rose-500/20 disabled:opacity-40 transition cursor-pointer"
          >
            <Trash2 className="w-3.5 h-3.5" />
            清空
          </button>
        </div>
      </div>

      {/* Quick KPI Strip */}
      <div className="grid grid-cols-2 sm:grid-cols-5 gap-2.5">
        <div className="rounded-lg border border-slate-800/80 bg-slate-950/70 px-3 py-2">
          <div className="text-[11px] text-slate-400">累计记录</div>
          <div className="text-base font-bold text-slate-100 tabular-nums mt-0.5">{data?.all_total ?? 0}</div>
        </div>
        <div className="rounded-lg border border-slate-800/80 bg-slate-950/70 px-3 py-2">
          <div className="text-[11px] text-slate-400">错误 / 崩溃</div>
          <div className="text-base font-bold text-rose-400 tabular-nums mt-0.5">{errCount}</div>
        </div>
        <div className="rounded-lg border border-slate-800/80 bg-slate-950/70 px-3 py-2">
          <div className="text-[11px] text-slate-400">解析异常</div>
          <div className="text-base font-bold text-amber-400 tabular-nums mt-0.5">{parseCount}</div>
        </div>
        <div className="rounded-lg border border-slate-800/80 bg-slate-950/70 px-3 py-2">
          <div className="text-[11px] text-slate-400">慢请求 (&gt;1s)</div>
          <div className="text-base font-bold text-sky-400 tabular-nums mt-0.5">{slowCount}</div>
        </div>
        <div className="rounded-lg border border-slate-800/80 bg-slate-950/70 px-3 py-2">
          <div className="text-[11px] text-slate-400">警告</div>
          <div className="text-base font-bold text-yellow-400 tabular-nums mt-0.5">{warnCount}</div>
        </div>
      </div>

      {/* Filters */}
      <div className="flex flex-wrap items-center gap-2">
        <select
          value={level}
          onChange={(e) => setLevel(e.target.value)}
          className="rounded-lg border border-slate-800 bg-slate-950 px-2.5 py-1.5 text-xs text-slate-200"
        >
          {LEVEL_OPTIONS.map((opt) => (
            <option key={opt.value} value={opt.value}>
              {opt.label}
            </option>
          ))}
        </select>
        <select
          value={category}
          onChange={(e) => setCategory(e.target.value)}
          className="rounded-lg border border-slate-800 bg-slate-950 px-2.5 py-1.5 text-xs text-slate-200"
        >
          {CATEGORY_OPTIONS.map((opt) => (
            <option key={opt.value} value={opt.value}>
              {opt.label}
            </option>
          ))}
        </select>
        <select
          value={sortBy}
          onChange={(e) => setSortBy(e.target.value as 'recent' | 'slowest')}
          className="rounded-lg border border-slate-800 bg-slate-950 px-2.5 py-1.5 text-xs text-slate-200"
          title="日志排序方式"
        >
          <option value="recent">按时间最新</option>
          <option value="slowest">按耗时最慢</option>
        </select>
        <div className="relative flex-1 min-w-48">
          <Search className="w-3.5 h-3.5 text-slate-500 absolute left-2.5 top-1/2 -translate-y-1/2 pointer-events-none" />
          <input
            type="text"
            value={query}
            onChange={(e) => setQuery(e.target.value)}
            placeholder="搜索报错关键词、模块名或堆栈内容..."
            className="w-full rounded-lg border border-slate-800 bg-slate-950 pl-8 pr-3 py-1.5 text-xs text-slate-100 placeholder:text-slate-500"
          />
        </div>
      </div>

      {data?.log_file_path && (
        <div className="flex items-center justify-between gap-2 text-[11px] text-slate-500 font-mono truncate">
          <span className="truncate">本地日志文件：{data.log_file_path}</span>
          <span className="shrink-0 font-sans">当前筛选匹配 {data.total} 条</span>
        </div>
      )}

      {/* Log List */}
      {loading && !data ? (
        <div className="py-12 flex items-center justify-center gap-2 text-xs text-slate-400">
          <Loader2 className="w-4 h-4 animate-spin" />
          <span>加载系统日志中...</span>
        </div>
      ) : items.length === 0 ? (
        <div className="rounded-xl border border-slate-800/80 bg-slate-950/60 py-12 text-center text-xs text-slate-500 space-y-1">
          <AlertTriangle className="w-5 h-5 mx-auto text-slate-600" />
          <div>当前筛选条件下暂无报错或解析异常记录，系统运行平稳。</div>
        </div>
      ) : (
        <div className="space-y-2 max-h-[540px] overflow-y-auto pr-1">
          {items.map((it) => {
            const isOpen = Boolean(expandedIds[it.id]);
            const hasExtra = Boolean(it.detail) || Object.keys(it.context || {}).length > 0;
            return (
              <div
                key={it.id}
                className="rounded-lg border border-slate-800/80 bg-slate-950/70 overflow-hidden"
              >
                <div className="px-3.5 py-2.5 flex items-start justify-between gap-3">
                  <div className="flex-1 min-w-0 space-y-1">
                    <div className="flex flex-wrap items-center gap-1.5 text-[11px]">
                      <span className="text-slate-500 font-mono tabular-nums">#{it.id}</span>
                      <span className={`rounded border px-1.5 py-0.2 font-semibold ${levelBadgeClass(it.level)}`}>
                        {it.level}
                      </span>
                      <span className="rounded border border-slate-800 bg-slate-900 px-1.5 py-0.2 text-slate-300">
                        {CATEGORY_LABEL_MAP[it.category] || it.category}
                      </span>
                      {typeof it.elapsed_ms === 'number' && it.elapsed_ms > 0 && (
                        <span className="rounded border border-sky-500/35 bg-sky-500/10 px-1.5 py-0.2 text-sky-400 font-semibold tabular-nums">
                          {it.elapsed_ms >= 1000
                            ? `${(it.elapsed_ms / 1000).toFixed(2)}s`
                            : `${it.elapsed_ms.toFixed(0)}ms`}
                        </span>
                      )}
                      <span className="text-slate-400 font-mono truncate max-w-64">{it.source}</span>
                      <span className="text-slate-500 tabular-nums ml-auto">{it.created_at}</span>
                    </div>
                    <div className="text-xs text-slate-200 leading-relaxed break-all">{it.message}</div>
                  </div>
                  <div className="flex items-center gap-1 shrink-0">
                    <button
                      type="button"
                      onClick={() => handleCopyEntry(it)}
                      title="复制该条日志"
                      className="rounded border border-slate-800 bg-slate-900 p-1 text-slate-400 hover:text-slate-100 cursor-pointer"
                    >
                      <Copy className="w-3.5 h-3.5" />
                    </button>
                    {hasExtra && (
                      <button
                        type="button"
                        onClick={() => toggleExpand(it.id)}
                        title={isOpen ? '收起详情' : '展开堆栈与上下文'}
                        className="inline-flex items-center gap-0.5 rounded border border-slate-800 bg-slate-900 px-2 py-1 text-[11px] text-slate-300 hover:text-slate-100 cursor-pointer"
                      >
                        详情
                        {isOpen ? <ChevronUp className="w-3 h-3" /> : <ChevronDown className="w-3 h-3" />}
                      </button>
                    )}
                  </div>
                </div>

                {isOpen && hasExtra && (
                  <div className="px-3.5 py-3 border-t border-slate-800 bg-slate-900/70 space-y-2.5 text-[11px]">
                    {Object.keys(it.context || {}).length > 0 && (
                      <div className="space-y-1">
                        <div className="text-slate-400 font-medium">上下文参数</div>
                        <pre className="rounded border border-slate-800 bg-slate-950 p-2.5 text-slate-300 font-mono overflow-x-auto whitespace-pre-wrap break-all">
                          {JSON.stringify(it.context, null, 2)}
                        </pre>
                      </div>
                    )}
                    {it.detail && (
                      <div className="space-y-1">
                        <div className="text-slate-400 font-medium">堆栈 / 原始响应片段</div>
                        <pre className="rounded border border-slate-800 bg-slate-950 p-2.5 text-slate-300 font-mono overflow-x-auto max-h-72 whitespace-pre-wrap break-all">
                          {it.detail}
                        </pre>
                      </div>
                    )}
                  </div>
                )}
              </div>
            );
          })}
        </div>
      )}
    </div>
  );
}
