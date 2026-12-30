import { useEffect, useState } from 'react';
import { createPortal } from 'react-dom';
import { Activity, CheckCircle2, Download, Loader2, RotateCcw, Square, Trash2, X, XCircle } from 'lucide-react';
import { tasksApi } from '../api';
import { downloadTextFromApi } from '../utils/download';
import type { BackgroundTask } from '../types';

export function TaskCenterButton() {
  const [open, setOpen] = useState(false);
  const [tasks, setTasks] = useState<BackgroundTask[]>([]);
  const [loading, setLoading] = useState(false);
  const [retryingId, setRetryingId] = useState<string | null>(null);
  const [retryErr, setRetryErr] = useState('');

  const loadTasks = async () => {
    try {
      const list = await tasksApi.list('all', 30, open);
      setTasks(list);
    } catch {
      // ignore transient polling errors
    }
  };

  useEffect(() => {
    loadTasks();
    const timer = setInterval(loadTasks, open ? 2500 : 8000);
    return () => clearInterval(timer);
  }, [open]);

  useEffect(() => {
    if (!open) return;
    const onKeyDown = (e: KeyboardEvent) => {
      if (e.key === 'Escape') setOpen(false);
    };
    window.addEventListener('keydown', onKeyDown);
    return () => window.removeEventListener('keydown', onKeyDown);
  }, [open]);

  const runningCount = tasks.filter((t) => t.status === 'running' || t.status === 'queued').length;

  return (
    <div className="relative">
      <button
        type="button"
        onClick={() => {
          const next = !open;
          setOpen(next);
          if (next) {
            setLoading(true);
            loadTasks().finally(() => setLoading(false));
          }
        }}
        title="后台任务中心（拆书 / 风向 / 书库入库）"
        className={`inline-flex items-center gap-1.5 rounded-lg border px-2.5 py-1.5 text-xs transition cursor-pointer ${
          runningCount > 0
            ? 'border-amber-500/40 bg-amber-500/10 text-amber-300'
            : 'border-slate-800 bg-slate-950 text-slate-400 hover:text-slate-100 hover:border-slate-700'
        }`}
      >
        {runningCount > 0 ? (
          <Loader2 className="w-3.5 h-3.5 animate-spin" />
        ) : (
          <Activity className="w-3.5 h-3.5" />
        )}
        <span className="hidden md:inline">任务</span>
        {runningCount > 0 && (
          <span className="rounded-full bg-amber-500/20 px-1.5 py-0.2 text-[10px] font-mono font-semibold">
            {runningCount}
          </span>
        )}
      </button>

      {open &&
        createPortal(
          <div className="fixed inset-0 z-[60] bg-black/25 backdrop-blur-[1px]" onClick={() => setOpen(false)}>
            <div
              onClick={(e) => e.stopPropagation()}
              className="fixed right-5 top-16 w-[400px] max-w-[calc(100vw-2rem)] max-h-[75vh] rounded-xl border border-slate-800 bg-slate-900 shadow-2xl flex flex-col overflow-hidden"
            >
            <div className="px-4 py-3 border-b border-slate-800 flex items-center justify-between">
              <div className="flex items-center gap-2">
                <Activity className="w-4 h-4 text-slate-300" />
                <span className="text-xs font-semibold text-slate-100">
                  后台任务中心 ({tasks.length})
                </span>
              </div>
              <div className="flex items-center gap-2">
                {tasks.some((t) => t.status !== 'running' && t.status !== 'queued') && (
                  <button
                    type="button"
                    onClick={async () => {
                      await tasksApi.clearFinished();
                      await loadTasks();
                    }}
                    className="text-[11px] text-slate-400 hover:text-slate-100 cursor-pointer"
                  >
                    清理已完成
                  </button>
                )}
                <button
                  type="button"
                  onClick={() => setOpen(false)}
                  className="text-slate-400 hover:text-slate-100 cursor-pointer"
                >
                  <X className="w-4 h-4" />
                </button>
              </div>
            </div>

            <div className="flex-1 overflow-y-auto p-3 space-y-2">
              {retryErr && (
                <div className="rounded-lg border border-rose-500/30 bg-rose-500/10 px-2.5 py-1.5 text-[11px] text-rose-300 flex items-center justify-between gap-2">
                  <span>{retryErr}</span>
                  <button
                    type="button"
                    onClick={() => setRetryErr('')}
                    className="text-rose-400 hover:text-rose-200 cursor-pointer shrink-0"
                  >
                    <X className="w-3 h-3" />
                  </button>
                </div>
              )}
              {loading && tasks.length === 0 ? (
                <div className="py-10 text-center text-xs text-slate-500">加载中...</div>
              ) : tasks.length === 0 ? (
                <div className="py-10 text-center text-xs text-slate-500">
                  暂无后台任务记录
                </div>
              ) : (
                tasks.map((t) => {
                  const isRunning = t.status === 'running' || t.status === 'queued';
                  const isDone = t.status === 'done';
                  const isErr = t.status === 'error' || t.status === 'cancelled';
                  const canRetry =
                    isErr &&
                    (t.task_type === 'book_deconstruct' ||
                      t.task_type === 'book_continue_deconstruct' ||
                      t.task_type === 'trend_wind_report' ||
                      t.id.startsWith('deconstruct_') ||
                      t.id.startsWith('continue_') ||
                      t.id.startsWith('wind_'));
                  return (
                    <div
                      key={t.id}
                      className="rounded-lg border border-slate-800 bg-slate-950/80 p-3 space-y-1.5 text-xs"
                    >
                      <div className="flex items-center justify-between gap-2">
                        <div className="flex items-center gap-1.5 min-w-0">
                          {isRunning ? (
                            <Loader2 className="w-3.5 h-3.5 text-amber-400 animate-spin shrink-0" />
                          ) : isDone ? (
                            <CheckCircle2 className="w-3.5 h-3.5 text-emerald-400 shrink-0" />
                          ) : (
                            <XCircle className="w-3.5 h-3.5 text-rose-400 shrink-0" />
                          )}
                          <span className="font-medium text-slate-100 truncate">{t.title}</span>
                        </div>
                        <div className="flex items-center gap-1.5 shrink-0">
                          {isRunning ? (
                            <button
                              type="button"
                              onClick={async () => {
                                await tasksApi.cancel(t.id);
                                await loadTasks();
                              }}
                              title="取消任务"
                              className="inline-flex items-center gap-0.5 rounded border border-rose-500/30 bg-rose-500/10 px-1.5 py-0.5 text-[10px] text-rose-400 hover:bg-rose-500/20 cursor-pointer"
                            >
                              <Square className="w-2.5 h-2.5 fill-current" />
                              停止
                            </button>
                          ) : (
                            <>
                              {canRetry && (
                                <button
                                  type="button"
                                  disabled={retryingId === t.id}
                                  onClick={async () => {
                                    setRetryingId(t.id);
                                    setRetryErr('');
                                    try {
                                      await tasksApi.retry(t.id);
                                      await loadTasks();
                                    } catch (err) {
                                      setRetryErr((err as Error).message || '重试失败');
                                    } finally {
                                      setRetryingId(null);
                                    }
                                  }}
                                  title="原地重新执行该任务（无需删除重来）"
                                  className="inline-flex items-center gap-0.5 rounded border border-amber-500/40 bg-amber-500/10 px-1.5 py-0.5 text-[10px] text-amber-300 hover:bg-amber-500/20 disabled:opacity-50 cursor-pointer"
                                >
                                  {retryingId === t.id ? (
                                    <Loader2 className="w-2.5 h-2.5 animate-spin" />
                                  ) : (
                                    <RotateCcw className="w-2.5 h-2.5" />
                                  )}
                                  重试
                                </button>
                              )}
                              {t.task_type === 'export_comments_prefetch' &&
                                typeof t.result?.download_url === 'string' &&
                                Boolean(t.result?.download_url) && (
                                  <button
                                    type="button"
                                    onClick={() => {
                                      const taskRes = t.result;
                                      const dlUrl = String(taskRes?.download_url || '');
                                      const fname = String(taskRes?.filename || 'novel-reviews.txt');
                                      void downloadTextFromApi(dlUrl, fname);
                                    }}
                                    title="立即下载已补齐段评的文件"
                                    className="inline-flex items-center gap-0.5 rounded border border-emerald-500/40 bg-emerald-500/10 px-1.5 py-0.5 text-[10px] text-emerald-300 hover:bg-emerald-500/20 cursor-pointer"
                                  >
                                    <Download className="w-2.5 h-2.5" />
                                    下载文件
                                  </button>
                                )}
                              <button
                                type="button"
                                onClick={async () => {
                                  await tasksApi.remove(t.id);
                                  await loadTasks();
                                }}
                                title="删除记录"
                                className="text-slate-500 hover:text-rose-400 cursor-pointer"
                              >
                                <Trash2 className="w-3 h-3" />
                              </button>
                            </>
                          )}
                        </div>
                      </div>

                      {isRunning && (
                        <div className="w-full h-1.5 rounded-full bg-slate-800 overflow-hidden">
                          <div
                            className="h-full bg-slate-100 transition-all duration-300"
                            style={{ width: `${Math.max(4, Math.min(100, t.progress || 0))}%` }}
                          />
                        </div>
                      )}

                      <div className="text-[11px] text-slate-400 leading-relaxed">
                        {t.detail || (isErr ? t.error_msg : '')}
                      </div>
                      <div className="flex items-center justify-between text-[10px] text-slate-500 tabular-nums">
                        <span>{t.task_type}</span>
                        <span>{t.updated_at}</span>
                      </div>
                    </div>
                  );
                })
              )}
            </div>
          </div>
        </div>,
          document.body
        )}
    </div>
  );
}
