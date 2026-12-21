import { useState } from 'react';
import { BookOpen, Download, ExternalLink, Loader2, MessageSquareText, RotateCcw } from 'lucide-react';
import { trendsApi } from '../api';
import { downloadTextFromApi } from '../utils/download';
import { confidenceBadge, parseReportJson, sourceModeLabel } from '../utils/reportParser';
import { BookReviewsPanel } from './BookReviewsPanel';
import { ModalShell } from './ui/ModalShell';
import type { BookDeconstructReportRecord, RagBook } from '../types';

export type BookDetailTarget =
  | { kind: 'report'; record: BookDeconstructReportRecord }
  | { kind: 'rag'; book: RagBook };

interface Props {
  target: BookDetailTarget;
  onClose: () => void;
  onOpenReport?: (record: BookDeconstructReportRecord) => void;
  onOpenReader?: (record: BookDeconstructReportRecord) => void;
  onRetryReport?: (record: BookDeconstructReportRecord) => void;
  onToast?: (msg: string) => void;
  onError?: (msg: string) => void;
}

function resolveUrl(platform: string, bookId: string, rawUrl: string): string {
  const u = (rawUrl || '').trim();
  if (u) return u;
  const bid = (bookId || '').trim();
  if (!bid) return '';
  if (platform === 'qidian') return `https://www.qidian.com/book/${bid}/`;
  if (platform === 'fanqie') return `https://fanqienovel.com/page/${bid}`;
  return '';
}

export function BookDetailModal({
  target,
  onClose,
  onOpenReport,
  onOpenReader,
  onRetryReport,
  onToast,
  onError,
}: Props) {
  const [downloadingMode, setDownloadingMode] = useState<'txt' | 'txt_reviews' | null>(null);

  if (target.kind === 'rag') {
    const b = target.book;
    return (
      <ModalShell
        open={true}
        onClose={onClose}
        maxWidthClass="max-w-xl"
        zIndexClass="z-[60]"
        title={
          <div className="flex items-center gap-2 flex-wrap">
            <span className="text-base font-bold text-slate-100">《{b.title}》</span>
            <span className="rounded border border-slate-800 bg-slate-950 px-1.5 py-0.5 text-[10px] font-normal text-slate-400">
              本地参考书库 (RAG)
            </span>
          </div>
        }
        subtitle={
          <span>
            作者：{b.author || '未知作者'} · 导入于 {b.created_at}
          </span>
        }
        footer={
          <div className="flex justify-end">
            <button
              type="button"
              onClick={onClose}
              className="rounded-lg border border-slate-800 bg-slate-900 px-3 py-1.5 text-xs text-slate-300 hover:text-slate-100 cursor-pointer"
            >
              关闭
            </button>
          </div>
        }
      >
        <div className="space-y-3 text-xs text-slate-300">
          <div className="grid grid-cols-3 gap-2.5">
            <div className="rounded-lg border border-slate-800 bg-slate-950 px-3 py-2">
              <div className="text-[10px] text-slate-500">切片总数</div>
              <div className="text-sm font-bold text-slate-100 tabular-nums mt-0.5">{b.total_chunks} 块</div>
            </div>
            <div className="rounded-lg border border-slate-800 bg-slate-950 px-3 py-2">
              <div className="text-[10px] text-slate-500">总字数</div>
              <div className="text-sm font-bold text-slate-100 tabular-nums mt-0.5">
                {b.total_chars ? `${(b.total_chars / 10000).toFixed(1)} 万字` : '—'}
              </div>
            </div>
            <div className="rounded-lg border border-slate-800 bg-slate-950 px-3 py-2">
              <div className="text-[10px] text-slate-500">已深拆切片</div>
              <div className="text-sm font-bold text-slate-100 tabular-nums mt-0.5">
                {b.deep_analyzed_chunks || 0} 块
              </div>
            </div>
          </div>
          <div className="rounded-lg border border-slate-800 bg-slate-950/60 px-3 py-2.5 text-[11px] text-slate-400">
            源文件：<span className="text-slate-200 font-mono">{b.file_name}</span>
          </div>
        </div>
      </ModalShell>
    );
  }

  const rec = target.record;
  const parsed = parseReportJson(rec.report_json);
  const bookUrl = resolveUrl(rec.platform, rec.book_id, rec.book_url);
  const platLabel =
    rec.platform === 'qidian' ? '起点中文网' : rec.platform === 'fanqie' ? '番茄小说网' : '自定义榜单';
  const tags = (rec.tags && rec.tags.length > 0 ? rec.tags : rec.category ? [rec.category] : []).slice(0, 8);
  const badge = confidenceBadge(rec.source_mode || parsed?.source_mode);
  const downloadUrl = trendsApi.getReportChaptersDownloadUrl(
    rec.id,
    'txt',
    Math.max(10, rec.chapters_analyzed || 10),
    false,
    false
  );
  const downloadWithReviewsUrl = trendsApi.getReportChaptersDownloadUrl(
    rec.id,
    'txt',
    Math.max(10, rec.chapters_analyzed || 10),
    false,
    true
  );

  return (
    <ModalShell
      open={true}
      onClose={onClose}
      maxWidthClass="max-w-2xl"
      zIndexClass="z-[60]"
      title={
        <div className="flex items-center gap-2 flex-wrap">
          <span className="text-base font-bold text-slate-100">《{rec.title}》</span>
          {bookUrl && (
            <a
              href={bookUrl}
              target="_blank"
              rel="noreferrer"
              title="跳转原书网址"
              className="inline-flex items-center justify-center rounded p-1 text-slate-400 hover:text-slate-100 hover:bg-slate-800/70 transition"
            >
              <ExternalLink className="w-3.5 h-3.5" />
            </a>
          )}
          <span
            className={`rounded px-1.5 py-0.5 text-[10px] font-medium ${
              rec.platform === 'qidian'
                ? 'bg-[#bf2c24]/15 text-[#bf2c24]'
                : rec.platform === 'fanqie'
                  ? 'bg-[#fa6725]/15 text-[#fa6725]'
                  : 'bg-slate-800 text-slate-300'
            }`}
          >
            {platLabel}
          </span>
          <span className={`rounded border px-1.5 py-0.5 text-[10px] font-normal ${badge.cls}`}>
            {badge.label}
          </span>
        </div>
      }
      subtitle={
        <span>
          {rec.author && rec.author.replace(/[《》\s]+/g, '') !== rec.title.replace(/[《》\s]+/g, '')
            ? rec.author
            : '未知作者'}
          {rec.category ? ` · ${rec.category}` : ''}
          {rec.book_id ? ` · ID ${rec.book_id}` : ''}
          {rec.updated_at ? ` · 更新于 ${rec.updated_at}` : ''}
        </span>
      }
      footer={
        <div className="flex flex-wrap items-center justify-between gap-2">
          <div className="flex items-center gap-2 flex-wrap">
            {onRetryReport && rec.status !== 'running' && rec.status !== 'queued' && (rec.status === 'error' || !parsed) && (
              <button
                type="button"
                onClick={() => {
                  onClose();
                  onRetryReport(rec);
                }}
                className="inline-flex items-center gap-1.5 rounded-lg bg-amber-500/20 border border-amber-500/40 px-3 py-1.5 text-xs font-semibold text-amber-300 hover:bg-amber-500/30 transition cursor-pointer"
              >
                <RotateCcw className="w-3.5 h-3.5" />
                重新拆书
              </button>
            )}
            {onOpenReport && parsed && (
              <button
                type="button"
                onClick={() => {
                  onClose();
                  onOpenReport(rec);
                }}
                className="inline-flex items-center gap-1.5 rounded-lg bg-slate-100 px-3 py-1.5 text-xs font-semibold text-slate-950 hover:opacity-90 transition cursor-pointer"
              >
                <BookOpen className="w-3.5 h-3.5" />
                查看完整拆书报告
              </button>
            )}
            {onOpenReader && (
              <button
                type="button"
                onClick={() => {
                  onClose();
                  onOpenReader(rec);
                }}
                className="inline-flex items-center gap-1.5 rounded-lg border border-slate-700 bg-slate-900 px-3 py-1.5 text-xs font-medium text-slate-200 hover:border-slate-500 transition cursor-pointer"
              >
                <BookOpen className="w-3.5 h-3.5" />
                阅读原文
                {(rec.cached_chapters_count || 0) > 0 && (
                  <span className="text-[10px] text-slate-400 tabular-nums">({rec.cached_chapters_count}章)</span>
                )}
              </button>
            )}
            <button
              type="button"
              disabled={downloadingMode !== null}
              onClick={async () => {
                setDownloadingMode('txt');
                try {
                  const safeTitle = rec.title.replace(/[\\/:*?"<>|]+/g, '_').trim() || 'novel';
                  const safeAuthor = (rec.author || '').replace(/[\\/:*?"<>|]+/g, '_').trim() || '未知作者';
                  const res = await downloadTextFromApi(
                    downloadUrl,
                    `${safeTitle}-${safeAuthor}-${Math.max(10, rec.chapters_analyzed || 10)}章.txt`
                  );
                  if (res.ok && onToast) {
                    onToast(res.path ? `已保存至：${res.path}` : `已导出 ${res.filename}`);
                  }
                } catch (err) {
                  onError?.(`下载失败：${(err as Error).message}`);
                } finally {
                  setDownloadingMode(null);
                }
              }}
              className="inline-flex items-center gap-1.5 rounded-lg border border-slate-800 bg-slate-900 px-3 py-1.5 text-xs text-slate-300 hover:text-slate-100 hover:border-slate-700 disabled:opacity-50 transition cursor-pointer"
            >
              {downloadingMode === 'txt' ? <Loader2 className="w-3.5 h-3.5 animate-spin" /> : <Download className="w-3.5 h-3.5" />}
              下载 TXT
            </button>
            <button
              type="button"
              disabled={downloadingMode !== null}
              onClick={async () => {
                setDownloadingMode('txt_reviews');
                try {
                  const safeTitle = rec.title.replace(/[\\/:*?"<>|]+/g, '_').trim() || 'novel';
                  const safeAuthor = (rec.author || '').replace(/[\\/:*?"<>|]+/g, '_').trim() || '未知作者';
                  const res = await downloadTextFromApi(
                    downloadWithReviewsUrl,
                    `${safeTitle}-${safeAuthor}-${Math.max(10, rec.chapters_analyzed || 10)}章-含书评.txt`
                  );
                  if (res.ok && onToast) {
                    onToast(res.path ? `已保存至：${res.path}` : `已导出 ${res.filename}`);
                  }
                } catch (err) {
                  onError?.(`下载失败：${(err as Error).message}`);
                } finally {
                  setDownloadingMode(null);
                }
              }}
              title="下载小说正文并附带全书热评/差评与高热段评（适合离线精读或 AI 深度分析）"
              className="inline-flex items-center gap-1.5 rounded-lg border border-slate-700 bg-slate-900 px-3 py-1.5 text-xs text-slate-200 hover:text-slate-100 hover:border-slate-500 disabled:opacity-50 transition cursor-pointer"
            >
              {downloadingMode === 'txt_reviews' ? <Loader2 className="w-3.5 h-3.5 animate-spin" /> : <MessageSquareText className="w-3.5 h-3.5" />}
              TXT+书评
            </button>
            {bookUrl && (
              <a
                href={bookUrl}
                target="_blank"
                rel="noreferrer"
                className="inline-flex items-center gap-1.5 rounded-lg border border-slate-800 bg-slate-900 px-3 py-1.5 text-xs text-slate-300 hover:text-slate-100 hover:border-slate-700 transition"
              >
                <ExternalLink className="w-3.5 h-3.5" />
                打开原网页
              </a>
            )}
          </div>
          <button
            type="button"
            onClick={onClose}
            className="rounded-lg border border-slate-800 bg-slate-900 px-3 py-1.5 text-xs text-slate-400 hover:text-slate-100 hover:border-slate-700 transition cursor-pointer"
          >
            关闭
          </button>
        </div>
      }
    >
      <div className="space-y-4">
        <div className="flex flex-col sm:flex-row items-start gap-4">
          <div className="w-24 h-32 rounded-lg border border-slate-800 bg-slate-950 overflow-hidden shrink-0 flex items-center justify-center shadow-xs">
            {rec.cover_url ? (
              <img
                src={rec.cover_url}
                alt={rec.title}
                referrerPolicy="no-referrer"
                onError={(e) => {
                  (e.currentTarget as HTMLImageElement).style.display = 'none';
                }}
                className="w-full h-full object-cover"
              />
            ) : (
              <span className="text-xs text-slate-500 px-2 text-center">{rec.title}</span>
            )}
          </div>
          <div className="flex-1 min-w-0 space-y-2">
            <div className="flex flex-wrap items-center gap-1.5 text-xs">
              <span className="font-semibold text-slate-100">{rec.author || '未知作者'}</span>
              {tags.map((tg) => (
                <span
                  key={tg}
                  className="rounded border border-slate-800 bg-slate-950 px-2 py-0.5 text-[11px] text-slate-300"
                >
                  {tg}
                </span>
              ))}
            </div>
            <div className="text-xs text-slate-400">
              拆解进度：已拆前 <span className="font-semibold text-slate-200">{rec.chapters_analyzed}</span> 章 ·{' '}
              {sourceModeLabel(rec.source_mode)}
            </div>
            {rec.stats_text && (
              <div className="rounded-lg border border-slate-800 bg-slate-950/70 px-3 py-2 text-xs text-slate-300 leading-relaxed">
                {rec.stats_text}
              </div>
            )}
          </div>
        </div>

        {rec.synopsis && (
          <div className="space-y-1.5">
            <div className="text-xs font-semibold text-slate-200">作品简介</div>
            <div className="rounded-lg border border-slate-800 bg-slate-950/60 px-3.5 py-3 text-xs text-slate-300 leading-relaxed whitespace-pre-wrap max-h-48 overflow-y-auto">
              {rec.synopsis}
            </div>
          </div>
        )}

        {parsed?.summary_verdict && (
          <div className="space-y-1.5">
            <div className="text-xs font-semibold text-slate-200">核心商业定调</div>
            <div className="rounded-lg border border-slate-800 bg-slate-950/60 px-3.5 py-2.5 text-xs text-slate-300 leading-relaxed">
              {parsed.summary_verdict}
            </div>
          </div>
        )}

        <BookReviewsPanel kind="report" id={rec.id} />
      </div>
    </ModalShell>
  );
}
