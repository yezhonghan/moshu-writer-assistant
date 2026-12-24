import { useEffect, useState } from 'react';
import { AlertTriangle, BookOpen, Download, ExternalLink, Layers, Loader2, MessageSquareText, Plus, Sparkles, ThumbsUp } from 'lucide-react';
import { trendsApi } from '../api';
import { downloadTextFromApi } from '../utils/download';
import { confidenceBadge } from '../utils/reportParser';
import { MarkdownViewer } from './MarkdownViewer';
import { ModalShell } from './ui/ModalShell';
import type { ChapterReaderTarget } from './ChapterReaderModal';
import type {
  BookDeconstructReportRecord,
  NovelProject,
  RankBookDeconstructReport,
  RankItem,
} from '../types';

interface Props {
  inspectedRecord: BookDeconstructReportRecord | null;
  inspectedItem: RankItem | null;
  inspectedReport: RankBookDeconstructReport;
  inspectedTitle: string;
  inspectedAuthor: string;
  inspectedCategory: string;
  projects: NovelProject[];
  onContinueReport: (reportId: number, addChapters: number, title: string) => void;
  onOpenReader?: (target: ChapterReaderTarget) => void;
  onOpenBookDetail?: () => void;
  onShowToast: (msg: string) => void;
  onError: (msg: string) => void;
  onClose: () => void;
}

export function DeconstructReportModal({
  inspectedRecord,
  inspectedItem,
  inspectedReport,
  inspectedTitle,
  inspectedAuthor,
  inspectedCategory,
  projects,
  onContinueReport,
  onOpenReader,
  onOpenBookDetail,
  onShowToast,
  onError,
  onClose,
}: Props) {
  const [modalAddChapters, setModalAddChapters] = useState('5');
  const [savedFormulaFlag, setSavedFormulaFlag] = useState(false);
  const [applyProjectId, setApplyProjectId] = useState<number>(projects[0]?.id ?? 0);
  const [applyingToProject, setApplyingToProject] = useState(false);
  const [downloadingMode, setDownloadingMode] = useState<'txt' | 'txt_reviews' | null>(null);
  const [syncingToRag, setSyncingToRag] = useState(false);

  useEffect(() => {
    if ((!applyProjectId || !projects.some((p) => p.id === applyProjectId)) && projects.length > 0) {
      setApplyProjectId(projects[0].id);
    }
  }, [projects, applyProjectId]);

  useEffect(() => {
    setSavedFormulaFlag(false);
  }, [inspectedRecord?.id, inspectedItem?.id]);

  const badge = confidenceBadge(inspectedRecord?.source_mode || inspectedReport.source_mode);
  const resolvedPlatform = inspectedRecord?.platform || inspectedReport.platform || '';
  const resolvedBookId = inspectedRecord?.book_id || inspectedItem?.book_id || '';
  const resolvedBookUrl =
    inspectedRecord?.book_url ||
    inspectedItem?.book_url ||
    inspectedReport.book_url ||
    (resolvedBookId && resolvedPlatform === 'fanqie'
      ? `https://fanqienovel.com/page/${resolvedBookId}`
      : resolvedBookId && resolvedPlatform === 'qidian'
        ? `https://www.qidian.com/book/${resolvedBookId}/`
        : '');
  const resolvedStats = (inspectedRecord?.stats_text || inspectedItem?.stats_text || inspectedReport.stats_text || '').trim();
  const parsedItemTags: string[] = (() => {
    if (inspectedRecord?.tags && inspectedRecord.tags.length > 0) return inspectedRecord.tags;
    if (inspectedReport.tags && inspectedReport.tags.length > 0) return inspectedReport.tags;
    if (inspectedItem?.detail_json) {
      try {
        const dj = JSON.parse(inspectedItem.detail_json);
        if (Array.isArray(dj?.tags)) return dj.tags.map(String).filter(Boolean);
      } catch {}
    }
    return inspectedCategory && inspectedCategory !== '未分类' ? [inspectedCategory] : [];
  })();
  const resolvedChCount = inspectedRecord?.chapters_analyzed || inspectedReport.requested_chapters || 10;
  const downloadTxtUrl = inspectedRecord
    ? trendsApi.getReportChaptersDownloadUrl(inspectedRecord.id, 'txt', resolvedChCount, false, false)
    : inspectedItem
      ? trendsApi.getItemChaptersDownloadUrl(inspectedItem.id, 'txt', resolvedChCount, false, false)
      : '';
  const downloadTxtWithReviewsUrl = inspectedRecord
    ? trendsApi.getReportChaptersDownloadUrl(inspectedRecord.id, 'txt', resolvedChCount, false, true)
    : inspectedItem
      ? trendsApi.getItemChaptersDownloadUrl(inspectedItem.id, 'txt', resolvedChCount, false, true)
      : '';

  return (
    <ModalShell
      onClose={onClose}
      maxWidthClass="max-w-4xl"
      heightClass="max-h-[88vh]"
      title={
        <>
          {onOpenBookDetail ? (
            <button
              type="button"
              onClick={onOpenBookDetail}
              title="点击查看书籍数据详情卡片"
              className="truncate text-left hover:underline underline-offset-4 cursor-pointer"
            >
              《{inspectedTitle}》
            </button>
          ) : (
            <span className="truncate">《{inspectedTitle}》</span>
          )}
          {resolvedBookUrl && (
            <a
              href={resolvedBookUrl}
              target="_blank"
              rel="noreferrer"
              title="跳转原书网址"
              className="inline-flex items-center justify-center rounded p-1 text-slate-400 hover:text-slate-100 hover:bg-slate-800/70 transition shrink-0"
            >
              <ExternalLink className="w-3.5 h-3.5" />
            </a>
          )}
          <span className="text-slate-400 font-normal shrink-0">
            · 前 {inspectedRecord?.chapters_analyzed || inspectedReport.requested_chapters} 章商业拆书报告
          </span>
          <span className={`rounded-md border px-2 py-0.5 text-[10px] font-normal ${badge.cls}`}>
            {badge.label}
          </span>
          {inspectedReport.exemplars_count && inspectedReport.exemplars_count > 0 && (
            <span className="rounded-md border border-emerald-500/30 bg-emerald-500/10 px-2 py-0.5 text-[10px] font-normal text-emerald-300">
              已抽取 {inspectedReport.exemplars_count} 条原文高光范本
            </span>
          )}
          {inspectedReport.reader_feedback_stats &&
            (inspectedReport.reader_feedback_stats.reviews_count > 0 ||
              inspectedReport.reader_feedback_stats.total_para_comments > 0) && (
              <span className="rounded-md border border-sky-500/30 bg-sky-500/10 px-2 py-0.5 text-[10px] font-normal text-sky-300 tabular-nums">
                已融合{' '}
                {inspectedReport.reader_feedback_stats.reviews_count > 0
                  ? `${inspectedReport.reader_feedback_stats.reviews_count} 条书评`
                  : ''}
                {inspectedReport.reader_feedback_stats.reviews_count > 0 &&
                inspectedReport.reader_feedback_stats.total_para_comments > 0
                  ? ' + '
                  : ''}
                {inspectedReport.reader_feedback_stats.total_para_comments > 0
                  ? `${inspectedReport.reader_feedback_stats.total_para_comments} 条段评`
                  : ''}
              </span>
            )}
        </>
      }
      subtitle={
        <div className="flex items-center gap-2 flex-wrap">
          <span>{inspectedAuthor}</span>
          <span>·</span>
          <span>{inspectedCategory || '未分类'}</span>
          {inspectedRecord ? ` · 更新于 ${inspectedRecord.updated_at}` : ''}
        </div>
      }
      headerActions={
        <div className="flex flex-wrap items-center gap-2">
          {onOpenReader && (inspectedRecord || inspectedItem) && (
            <button
              type="button"
              onClick={() =>
                onOpenReader({
                  kind: inspectedRecord ? 'report' : 'item',
                  id: inspectedRecord ? inspectedRecord.id : inspectedItem!.id,
                  title: inspectedTitle,
                  author: inspectedAuthor,
                  category: inspectedCategory,
                  statsText: resolvedStats,
                  bookUrl: resolvedBookUrl,
                  defaultChapters: resolvedChCount,
                })
              }
              title="直观阅读已拉取/解码的小说正文，核验拆书样本质量"
              className="inline-flex items-center gap-1 rounded-lg border border-slate-800 bg-slate-950 px-2.5 py-1 text-xs text-slate-200 hover:border-slate-700 cursor-pointer"
            >
              <BookOpen className="w-3.5 h-3.5" />
              阅读原文
            </button>
          )}
          {downloadTxtUrl && (
            <>
              <button
                type="button"
                disabled={downloadingMode !== null}
                onClick={async () => {
                  setDownloadingMode('txt');
                  try {
                    const safeTitle = inspectedTitle.replace(/[\\/:*?"<>|]+/g, '_').trim() || 'novel';
                    const safeAuthor = (inspectedRecord?.author || inspectedReport.author || '').replace(/[\\/:*?"<>|]+/g, '_').trim() || '未知作者';
                    const res = await downloadTextFromApi(downloadTxtUrl, `${safeTitle}-${safeAuthor}-${resolvedChCount}章.txt`);
                    if (res.ok) {
                      onShowToast(res.path ? `已保存原文至：${res.path}` : `已导出 ${res.filename}`);
                    }
                  } catch (err) {
                    onError(`下载原文失败：${(err as Error).message}`);
                  } finally {
                    setDownloadingMode(null);
                  }
                }}
                title="下载已拉取解码的纯净章节 TXT"
                className="inline-flex items-center gap-1 rounded-lg border border-slate-800 bg-slate-950 px-2.5 py-1 text-xs text-slate-200 hover:border-slate-700 disabled:opacity-50 cursor-pointer"
              >
                {downloadingMode === 'txt' ? <Loader2 className="w-3.5 h-3.5 animate-spin" /> : <Download className="w-3.5 h-3.5" />}
                下载原文
              </button>
              <button
                type="button"
                disabled={downloadingMode !== null}
                onClick={async () => {
                  setDownloadingMode('txt_reviews');
                  try {
                    const safeTitle = inspectedTitle.replace(/[\\/:*?"<>|]+/g, '_').trim() || 'novel';
                    const safeAuthor = (inspectedRecord?.author || inspectedReport.author || '').replace(/[\\/:*?"<>|]+/g, '_').trim() || '未知作者';
                    const res = await downloadTextFromApi(
                      downloadTxtWithReviewsUrl,
                      `${safeTitle}-${safeAuthor}-${resolvedChCount}章-含书评.txt`
                    );
                    if (res.ok) {
                      onShowToast(res.path ? `已保存原文与书评至：${res.path}` : `已导出 ${res.filename}`);
                    }
                  } catch (err) {
                    onError(`下载原文与书评失败：${(err as Error).message}`);
                  } finally {
                    setDownloadingMode(null);
                  }
                }}
                title="下载小说正文并附带全书热评/差评与高热段评（适合离线精读或 AI 深度分析）"
                className="inline-flex items-center gap-1 rounded-lg border border-slate-700 bg-slate-950 px-2.5 py-1 text-xs text-slate-200 hover:border-slate-500 disabled:opacity-50 cursor-pointer"
              >
                {downloadingMode === 'txt_reviews' ? <Loader2 className="w-3.5 h-3.5 animate-spin" /> : <MessageSquareText className="w-3.5 h-3.5" />}
                原文+书评
              </button>
              {inspectedRecord && (
                <button
                  type="button"
                  disabled={syncingToRag}
                  onClick={async () => {
                    setSyncingToRag(true);
                    try {
                      const res = await trendsApi.syncReportToRag(inspectedRecord.id);
                      onShowToast(`已同步 ${res.chapters_synced} 章正文进入「参考书库」，可在工作台参考篮检索`);
                    } catch (err) {
                      onError(`同步参考书库失败：${(err as Error).message}`);
                    } finally {
                      setSyncingToRag(false);
                    }
                  }}
                  title="将已抓到的正文章节切分并同步进「参考书库」供工作台检索"
                  className="inline-flex items-center gap-1 rounded-lg border border-slate-700 bg-slate-950 px-2.5 py-1 text-xs text-slate-200 hover:border-slate-500 disabled:opacity-50 cursor-pointer"
                >
                  {syncingToRag ? <Loader2 className="w-3.5 h-3.5 animate-spin" /> : <BookOpen className="w-3.5 h-3.5" />}
                  入参考书库
                </button>
              )}
            </>
          )}
          {inspectedRecord && inspectedRecord.status !== 'running' && (
            <div className="inline-flex items-center gap-1 rounded-lg border border-slate-800 bg-slate-950 p-0.5 text-xs">
              <span className="text-[11px] text-slate-500 pl-1.5">续拆</span>
              <input
                type="number"
                min={1}
                max={30}
                value={modalAddChapters}
                onChange={(e) => setModalAddChapters(e.target.value)}
                className="w-9 bg-slate-900 rounded px-1 py-0.5 text-center text-slate-100 font-mono text-[11px]"
              />
              <span className="text-[11px] text-slate-500">章</span>
              <button
                type="button"
                onClick={() => {
                  onContinueReport(inspectedRecord.id, Number(modalAddChapters) || 5, inspectedTitle);
                  onClose();
                }}
                className="inline-flex items-center gap-1 rounded-md bg-slate-100 px-2 py-1 text-[11px] font-semibold text-slate-950 hover:opacity-90 cursor-pointer"
              >
                <Plus className="w-3 h-3" />
                续拆追加
              </button>
            </div>
          )}

          {inspectedRecord && inspectedRecord.status !== 'running' && projects.length > 0 && (
            <div className="inline-flex items-center gap-1 rounded-lg border border-slate-800 bg-slate-950 p-0.5 text-xs">
              <select
                value={applyProjectId}
                onChange={(e) => setApplyProjectId(Number(e.target.value))}
                className="max-w-32 truncate bg-slate-900 rounded px-1.5 py-1 text-[11px] text-slate-200 focus:outline-none"
                title="选择要应用此拆书节奏与文风 DNA 的小说项目"
              >
                {projects.map((p) => (
                  <option key={p.id} value={p.id}>
                    《{p.title}》
                  </option>
                ))}
              </select>
              <button
                type="button"
                disabled={applyingToProject || !applyProjectId}
                onClick={async () => {
                  if (!applyProjectId) return;
                  setApplyingToProject(true);
                  try {
                    const res = await trendsApi.applyReportToProject(inspectedRecord.id, applyProjectId, 'both');
                    onShowToast(`已应用到所选小说：${res.detail}`);
                  } catch (err) {
                    onError((err as Error).message);
                  } finally {
                    setApplyingToProject(false);
                  }
                }}
                className="inline-flex items-center gap-1 rounded-md bg-slate-100 px-2 py-1 text-[11px] font-semibold text-slate-950 hover:opacity-90 disabled:opacity-50 cursor-pointer"
              >
                {applyingToProject ? <Loader2 className="w-3 h-3 animate-spin" /> : <Sparkles className="w-3 h-3" />}
                应用到小说
              </button>
            </div>
          )}

          <button
            type="button"
            onClick={async () => {
              const styleDnaBlock =
                inspectedReport.style_dna_rules && inspectedReport.style_dna_rules.length > 0
                  ? `可执行文风 DNA 硬规：\n- ${inspectedReport.style_dna_rules.join('\n- ')}\n\n`
                  : '';
              const steps =
                (inspectedReport.reusable_formulas || []).join('\n\n') ||
                inspectedReport.raw_markdown ||
                '';
              if (!steps && !styleDnaBlock) return;
              try {
                const payload = {
                  title: `${inspectedTitle}（前${inspectedRecord?.chapters_analyzed || inspectedReport.requested_chapters}章）拆书公式`,
                  category: '榜单拆书公式',
                  steps_md: `核心判断：${inspectedReport.summary_verdict || ''}\n\n${styleDnaBlock}${steps}`,
                };
                if (inspectedRecord) {
                  await trendsApi.saveFormulaFromReport(inspectedRecord.id, payload);
                } else if (inspectedItem) {
                  await trendsApi.saveFormulaFromItem(inspectedItem.id, payload);
                }
                setSavedFormulaFlag(true);
                onShowToast('已将拆书公式沉淀至「桥段公式库」');
              } catch (err) {
                onError((err as Error).message);
              }
            }}
            className="inline-flex items-center gap-1 rounded-lg border border-slate-800 bg-slate-950 px-2.5 py-1 text-xs text-slate-200 hover:border-slate-700 cursor-pointer"
          >
            <Layers className="w-3.5 h-3.5" />
            {savedFormulaFlag ? '已存公式库' : '沉淀为公式'}
          </button>
        </div>
      }
      bodyClassName="flex-1 overflow-y-auto p-5 space-y-4 text-xs"
    >
          {/* Book Metadata Strip: Category, Tags, Reading Stats & Direct Original Link */}
          <div className="rounded-xl border border-slate-800 bg-slate-950 px-4 py-3 flex flex-wrap items-center justify-between gap-2.5">
            <div className="flex flex-wrap items-center gap-1.5 min-w-0">
              <span className="text-[11px] text-slate-500">分类与标签：</span>
              <span className="rounded-md border border-slate-700 bg-slate-900 px-2 py-0.5 text-[11px] font-medium text-slate-100">
                {inspectedCategory || '未分类'}
              </span>
              {parsedItemTags
                .filter((t) => t && t !== inspectedCategory)
                .map((tag) => (
                  <span
                    key={tag}
                    className="rounded-md border border-slate-800 bg-slate-900/70 px-2 py-0.5 text-[11px] text-slate-300"
                  >
                    {tag}
                  </span>
                ))}
            </div>
            <div className="flex flex-wrap items-center gap-2 text-[11px]">
              {resolvedStats ? (
                <span className="rounded-md border border-slate-800 bg-slate-900 px-2.5 py-0.5 text-slate-200 tabular-nums">
                  {resolvedStats}
                </span>
              ) : (
                <span className="text-slate-500">在读数据：暂无</span>
              )}
              {resolvedBookUrl && (
                <a
                  href={resolvedBookUrl}
                  target="_blank"
                  rel="noreferrer"
                  className="inline-flex items-center gap-1 rounded-md border border-slate-800 bg-slate-900 px-2 py-0.5 text-slate-200 hover:border-slate-700 hover:text-slate-100 transition"
                >
                  <ExternalLink className="w-3 h-3" />
                  直达原书页
                </a>
              )}
            </div>
          </div>

          {inspectedReport.raw_markdown && (
            <div className="rounded-xl border border-slate-800 bg-slate-950 p-4">
              <MarkdownViewer content={inspectedReport.raw_markdown} />
            </div>
          )}

          {inspectedReport.metrics && inspectedReport.metrics.chapters_count > 0 && (
            <div className="grid grid-cols-2 sm:grid-cols-5 gap-2 tabular-nums">
              <div className="rounded-lg border border-slate-800 bg-slate-950 p-2.5">
                <div className="text-[10px] text-slate-500">实拆章节数</div>
                <div className="text-sm font-semibold text-slate-100 mt-0.5">{inspectedReport.metrics.chapters_count} 章</div>
              </div>
              <div className="rounded-lg border border-slate-800 bg-slate-950 p-2.5">
                <div className="text-[10px] text-slate-500">章均字数</div>
                <div className="text-sm font-semibold text-slate-100 mt-0.5">{inspectedReport.metrics.avg_chapter_chars} 字</div>
              </div>
              <div className="rounded-lg border border-slate-800 bg-slate-950 p-2.5">
                <div className="text-[10px] text-slate-500">对话占比</div>
                <div className="text-sm font-semibold text-slate-100 mt-0.5">{Math.round(inspectedReport.metrics.dialogue_ratio * 100)}%</div>
              </div>
              <div className="rounded-lg border border-slate-800 bg-slate-950 p-2.5">
                <div className="text-[10px] text-slate-500">平均句长</div>
                <div className="text-sm font-semibold text-slate-100 mt-0.5">{inspectedReport.metrics.avg_sentence_len} 字</div>
              </div>
              <div className="rounded-lg border border-slate-800 bg-slate-950 p-2.5 col-span-2 sm:col-span-1">
                <div className="text-[10px] text-slate-500">节奏流派</div>
                <div className="text-xs font-semibold text-slate-100 mt-1 truncate">{inspectedReport.metrics.pacing_profile}</div>
              </div>
            </div>
          )}

          {inspectedReport.summary_verdict && (
            <div className="rounded-xl border border-slate-800 bg-slate-950 p-3.5 space-y-1">
              <div className="text-[11px] font-semibold text-slate-400">核心商业定调</div>
              <div className="text-[13px] font-medium text-slate-100 leading-relaxed">
                {inspectedReport.summary_verdict}
              </div>
            </div>
          )}

          {inspectedReport.commercial_packaging && (
            <div className="rounded-xl border border-slate-800 bg-slate-950 p-4 space-y-2">
              <div className="text-xs font-semibold text-slate-100">商业包装与金手指闭环</div>
              <div className="grid grid-cols-1 md:grid-cols-2 gap-2.5 text-slate-300 leading-relaxed">
                <div><span className="text-slate-500">书名钩子：</span>{inspectedReport.commercial_packaging.title_formula}</div>
                <div><span className="text-slate-500">金手指评级：</span>{inspectedReport.commercial_packaging.goldfinger_grade}</div>
                <div><span className="text-slate-500">核心卖点：</span>{inspectedReport.commercial_packaging.logline}</div>
                <div><span className="text-slate-500">目标受众：</span>{inspectedReport.commercial_packaging.target_audience}</div>
              </div>
              <div className="pt-1 text-slate-300 leading-relaxed">
                <span className="text-slate-500">变现闭环：</span>{inspectedReport.commercial_packaging.goldfinger_loop}
              </div>
            </div>
          )}

          {inspectedReport.golden_three_chapters && (
            <div className="rounded-xl border border-slate-800 bg-slate-950 p-4 space-y-2">
              <div className="text-xs font-semibold text-slate-100">黄金三章逐章手术</div>
              <div className="space-y-1.5 text-slate-300 leading-relaxed">
                <div><span className="text-slate-500 font-medium">第一章：</span>{inspectedReport.golden_three_chapters.ch1}</div>
                <div><span className="text-slate-500 font-medium">第二章：</span>{inspectedReport.golden_three_chapters.ch2}</div>
                <div><span className="text-slate-500 font-medium">第三章：</span>{inspectedReport.golden_three_chapters.ch3}</div>
              </div>
            </div>
          )}

          {inspectedReport.chapter_beats && inspectedReport.chapter_beats.length > 0 && (
            <div className="rounded-xl border border-slate-800 bg-slate-950 p-4 space-y-2.5">
              <div className="text-xs font-semibold text-slate-100">
                逐章节拍与断章钩子拆解（共 {inspectedReport.chapter_beats.length} 节）
              </div>
              <div className="overflow-x-auto">
                <table className="w-full text-left border-collapse text-[11px]">
                  <thead>
                    <tr className="border-b border-slate-800 text-slate-500">
                      <th className="py-1.5 pr-2">章序</th>
                      <th className="py-1.5 px-2">定位</th>
                      <th className="py-1.5 px-2">核心冲突</th>
                      <th className="py-1.5 px-2">爽点/收益兑现</th>
                      <th className="py-1.5 pl-2">章末钩子</th>
                    </tr>
                  </thead>
                  <tbody className="divide-y divide-slate-800/70 text-slate-300">
                    {inspectedReport.chapter_beats.map((b, idx) => (
                      <tr key={idx}>
                        <td className="py-2 pr-2 font-mono tabular-nums text-slate-100 whitespace-nowrap">
                          第{b.chapter_num}章
                        </td>
                        <td className="py-2 px-2 text-slate-400 whitespace-nowrap">{b.role}</td>
                        <td className="py-2 px-2 leading-relaxed">
                          <div>{b.conflict}</div>
                          {b.setup_cost && (
                            <div className="mt-1 text-[10px] text-amber-400/90">
                              压抑代价：{b.setup_cost}
                            </div>
                          )}
                          {b.info_asymmetry && (
                            <div className="mt-0.5 text-[10px] text-sky-400/90">
                              信息差：{b.info_asymmetry}
                            </div>
                          )}
                        </td>
                        <td className="py-2 px-2 leading-relaxed">{b.payoff}</td>
                        <td className="py-2 pl-2 text-slate-200 leading-relaxed">{b.hook}</td>
                      </tr>
                    ))}
                  </tbody>
                </table>
              </div>
            </div>
          )}

          {inspectedReport.style_dna_rules && inspectedReport.style_dna_rules.length > 0 && (
            <div className="rounded-xl border border-slate-800 bg-slate-950 p-4 space-y-2">
              <div className="flex items-center justify-between gap-2">
                <span className="text-xs font-semibold text-slate-100">
                  可执行文风 DNA 硬规（绑定对标后自动注入写作台执行）
                </span>
                <span className="rounded border border-slate-800 bg-slate-900 px-1.5 py-0.5 text-[10px] text-slate-400">
                  Writing Engine 3.0 直连
                </span>
              </div>
              <ul className="list-disc pl-4 space-y-1 text-slate-200 leading-relaxed">
                {inspectedReport.style_dna_rules.map((rule, i) => (
                  <li key={i}>{rule}</li>
                ))}
              </ul>
            </div>
          )}

          {inspectedReport.scene_style_dna &&
            Object.entries(inspectedReport.scene_style_dna).some(([, v]) => String(v || '').trim().length > 0) && (
              <div className="rounded-xl border border-slate-800 bg-slate-950 p-4 space-y-2.5">
                <div className="flex items-center justify-between gap-2">
                  <span className="text-xs font-semibold text-slate-100">
                    7 场景分桶文风 DNA（导演逐拍按当前场景精准直通）
                  </span>
                  <span className="rounded border border-slate-800 bg-slate-900 px-1.5 py-0.5 text-[10px] text-amber-300">
                    Scene-Aware DNA
                  </span>
                </div>
                <div className="grid grid-cols-1 md:grid-cols-2 gap-2">
                  {(
                    [
                      ['global', '全局基调'],
                      ['battle', '战斗交锋'],
                      ['dialogue', '群像对话'],
                      ['thrill', '爆发反转'],
                      ['daily', '日常发育'],
                      ['suspense', '悬疑压迫'],
                      ['scene', '环境交互'],
                    ] as const
                  )
                    .filter(([k]) => String(inspectedReport.scene_style_dna?.[k] || '').trim().length > 0)
                    .map(([k, lbl]) => (
                      <div key={k} className="rounded-lg border border-slate-800/80 bg-slate-900/60 p-2.5 text-[11px] leading-relaxed">
                        <span className="inline-block rounded bg-slate-800 px-1.5 py-0.5 text-[10px] font-semibold text-amber-300 mr-1.5">
                          {lbl}
                        </span>
                        <span className="text-slate-300">{inspectedReport.scene_style_dna?.[k]}</span>
                      </div>
                    ))}
                </div>
              </div>
            )}

          <div className="grid grid-cols-1 md:grid-cols-2 gap-3">
            {inspectedReport.pacing_and_expectation && (
              <div className="rounded-xl border border-slate-800 bg-slate-950 p-4 space-y-1.5 text-slate-300 leading-relaxed">
                <div className="text-xs font-semibold text-slate-100 mb-1">节奏与期待感设计</div>
                <div><span className="text-slate-500">爽点周期：</span>{inspectedReport.pacing_and_expectation.climax_cycle}</div>
                <div><span className="text-slate-500">期待感阶梯：</span>{inspectedReport.pacing_and_expectation.expectation_ladder}</div>
                <div><span className="text-slate-500">反应链：</span>{inspectedReport.pacing_and_expectation.reaction_chain}</div>
              </div>
            )}

            {inspectedReport.reusable_formulas && inspectedReport.reusable_formulas.length > 0 && (
              <div className="rounded-xl border border-slate-800 bg-slate-950 p-4 space-y-1.5 text-slate-300 leading-relaxed">
                <div className="text-xs font-semibold text-slate-100 mb-1">可复用仿写公式与避坑</div>
                <ul className="list-disc pl-4 space-y-1">
                  {inspectedReport.reusable_formulas.map((f, i) => (
                    <li key={i}>{f}</li>
                  ))}
                </ul>
              </div>
            )}
          </div>

          {inspectedReport.reader_feedback_audit &&
            (inspectedReport.reader_feedback_audit.sentiment_summary ||
              (inspectedReport.reader_feedback_audit.validated_highlights &&
                inspectedReport.reader_feedback_audit.validated_highlights.length > 0) ||
              (inspectedReport.reader_feedback_audit.poison_points &&
                inspectedReport.reader_feedback_audit.poison_points.length > 0)) && (
              <div className="rounded-xl border border-slate-800 bg-slate-950 p-4 space-y-3">
                <div className="flex items-center justify-between gap-2 flex-wrap">
                  <div className="flex items-center gap-1.5 text-xs font-semibold text-slate-100">
                    <MessageSquareText className="w-3.5 h-3.5 text-sky-400" />
                    <span>读者实测口碑与毒点复盘</span>
                  </div>
                  {inspectedReport.reader_feedback_stats && (
                    <span className="text-[10px] text-slate-400 tabular-nums">
                      书评 {inspectedReport.reader_feedback_stats.reviews_count} 条（好评{' '}
                      {inspectedReport.reader_feedback_stats.positive_count} / 吐槽{' '}
                      {inspectedReport.reader_feedback_stats.negative_count}）
                      {inspectedReport.reader_feedback_stats.total_para_comments > 0
                        ? ` · 段评 ${inspectedReport.reader_feedback_stats.total_para_comments} 条`
                        : ''}
                    </span>
                  )}
                </div>

                {inspectedReport.reader_feedback_audit.sentiment_summary && (
                  <div className="rounded-lg border border-slate-800/80 bg-slate-900/60 px-3 py-2 text-slate-200 leading-relaxed">
                    {inspectedReport.reader_feedback_audit.sentiment_summary}
                  </div>
                )}

                <div className="grid grid-cols-1 md:grid-cols-2 gap-3">
                  {inspectedReport.reader_feedback_audit.validated_highlights &&
                    inspectedReport.reader_feedback_audit.validated_highlights.length > 0 && (
                      <div className="min-w-0 overflow-hidden rounded-lg border border-emerald-500/25 bg-emerald-500/5 p-3 space-y-2">
                        <div className="flex items-center gap-1.5 text-[11px] font-semibold text-emerald-300">
                          <ThumbsUp className="w-3 h-3 shrink-0" />
                          <span>读者实测高光（已自动加权范本库）</span>
                        </div>
                        <div className="space-y-2">
                          {inspectedReport.reader_feedback_audit.validated_highlights.map((hl, i) => (
                            <div
                              key={i}
                              className="min-w-0 rounded-md border border-emerald-500/20 bg-slate-950/70 px-2.5 py-2 space-y-1.5 text-slate-300 leading-relaxed"
                            >
                              <div className="text-[11px] font-semibold text-emerald-300 break-words leading-snug">
                                {hl.chapter_num ? `第 ${hl.chapter_num} 章` : '高光片段'} · {hl.excerpt_hint}
                              </div>
                              {hl.heat_signal && (
                                <div className="text-[10px] text-slate-400 break-words tabular-nums">
                                  热度证据：{hl.heat_signal}
                                </div>
                              )}
                              <div className="text-[11px] text-slate-300 break-words">{hl.why_it_works}</div>
                            </div>
                          ))}
                        </div>
                      </div>
                    )}

                  {inspectedReport.reader_feedback_audit.poison_points &&
                    inspectedReport.reader_feedback_audit.poison_points.length > 0 && (
                      <div className="min-w-0 overflow-hidden rounded-lg border border-rose-500/25 bg-rose-500/5 p-3 space-y-2">
                        <div className="flex items-center gap-1.5 text-[11px] font-semibold text-rose-300">
                          <AlertTriangle className="w-3 h-3 shrink-0" />
                          <span>读者吐槽毒点与避坑清单（绑定对标自动警戒）</span>
                        </div>
                        <div className="space-y-2">
                          {inspectedReport.reader_feedback_audit.poison_points.map((pp, i) => (
                            <div
                              key={i}
                              className="min-w-0 rounded-md border border-rose-500/20 bg-slate-950/70 px-2.5 py-2 space-y-1 text-slate-300 leading-relaxed"
                            >
                              <div className="text-[11px] font-semibold text-rose-300 break-words">
                                {pp.location ? `[${pp.location}] ` : ''}
                                {pp.issue}
                              </div>
                              {pp.reader_evidence && (
                                <div className="text-[10.5px] text-slate-400 italic break-words">
                                  读者原话：{pp.reader_evidence}
                                </div>
                              )}
                              {pp.avoidance_rule && (
                                <div className="text-[11px] text-amber-300 break-words">
                                  避坑硬规：{pp.avoidance_rule}
                                </div>
                              )}
                            </div>
                          ))}
                        </div>
                      </div>
                    )}
                </div>
              </div>
            )}
    </ModalShell>
  );
}
