import { useEffect, useState } from 'react';
import { BookPlus, Check, Compass, Copy, Database, ExternalLink, Flame, History, Loader2, Search, Sparkles, Trash2 } from 'lucide-react';
import { api, trendsApi } from '../api';
import { toast as globalToast } from '../utils/toast';
import { BookDetailModal } from './BookDetailModal';
import type { BookDetailTarget } from './BookDetailModal';
import { ChapterReaderModal } from './ChapterReaderModal';
import type { ChapterReaderTarget } from './ChapterReaderModal';
import { RagLibraryView } from './RagLibraryView';
import { TrendsView } from './TrendsView';
import type { BookDeconstructReportRecord, FusionHistoryRecord, FusionProposal, RagBook } from '../types';

const FUSION_ANGLE_PRESETS = [
  '保留首本的苟道升级节奏，融合次本的民俗诡异压迫感',
  '快节奏三行推进 + 信息差反杀，主角性格冷静腹黑',
  '日常种田发育流 + 幕后黑手流，强调配角震惊反应链',
];

interface Props {
  initialSubTab?: 'rag' | 'trends' | 'fusion';
  onProjectCreated?: (projectId: number) => void;
}

export function DiscoveryHubView({ initialSubTab = 'rag', onProjectCreated }: Props) {
  const [subTab, setSubTab] = useState<'rag' | 'trends' | 'fusion'>(initialSubTab);

  // Multi-book fusion state (supports both RAG reference books & ranked deconstruct reports)
  const [books, setBooks] = useState<RagBook[]>([]);
  const [deconstructReports, setDeconstructReports] = useState<BookDeconstructReportRecord[]>([]);
  const [selectedKeys, setSelectedKeys] = useState<string[]>([]);
  const [sourceFilter, setSourceFilter] = useState<'all' | 'rag' | 'report'>('all');
  const [extraFocus, setExtraFocus] = useState('');
  const [fusing, setFusing] = useState(false);
  const [proposals, setProposals] = useState<FusionProposal[]>([]);
  const [selectedProposalIdxs, setSelectedProposalIdxs] = useState<number[]>([]);
  const [fusionRefineInstruction, setFusionRefineInstruction] = useState('');
  const [refiningProposals, setRefiningProposals] = useState(false);
  const [sourceBooks, setSourceBooks] = useState<string[]>([]);
  const [fusionHistory, setFusionHistory] = useState<FusionHistoryRecord[]>([]);
  const [showFusionHistory, setShowFusionHistory] = useState(false);
  const [activeHistoryId, setActiveHistoryId] = useState<number | null>(null);
  const [creatingIdx, setCreatingIdx] = useState<number | null>(null);
  const [copiedIdx, setCopiedIdx] = useState<number | null>(null);
  const [bookSearch, setBookSearch] = useState('');
  const [error, setError] = useState('');
  const [detailTarget, setDetailTarget] = useState<BookDetailTarget | null>(null);
  const [readerTarget, setReaderTarget] = useState<ChapterReaderTarget | null>(null);

  useEffect(() => {
    setSubTab(initialSubTab);
  }, [initialSubTab]);

  useEffect(() => {
    if (subTab === 'fusion') {
      api.listBooks().then(setBooks).catch(() => {});
      trendsApi
        .listBookReports({ status: 'done' })
        .then(setDeconstructReports)
        .catch(() => {});
      trendsApi
        .listFusionHistory()
        .then(setFusionHistory)
        .catch(() => {});
    }
  }, [subTab]);

  const toggleFusionItem = (key: string) => {
    setSelectedKeys((prev) =>
      prev.includes(key)
        ? prev.filter((x) => x !== key)
        : prev.length >= 5
          ? prev
          : [...prev, key]
    );
  };

  const handleFuse = async () => {
    if (selectedKeys.length < 2) {
      setError('请至少勾选 2 本参考书或榜单拆书作品');
      return;
    }
    const bookIds = selectedKeys
      .filter((k) => k.startsWith('rag:'))
      .map((k) => Number(k.slice(4)));
    const reportIds = selectedKeys
      .filter((k) => k.startsWith('rep:'))
      .map((k) => Number(k.slice(4)));
    setFusing(true);
    setError('');
    try {
      const res = await trendsApi.fuseBooks(bookIds, extraFocus, reportIds);
      setProposals(res.proposals);
      setSelectedProposalIdxs(res.proposals.map((_, i) => i));
      setSourceBooks(res.source_books);
      setActiveHistoryId(res.history_id ?? null);
      trendsApi.listFusionHistory().then(setFusionHistory).catch(() => {});
      globalToast.success(`已生成 ${res.proposals.length} 套融合方案并记入历史`);
    } catch (err) {
      setError(err instanceof Error ? err.message : '融合选题失败');
    } finally {
      setFusing(false);
    }
  };

  const handleRefineProposals = async () => {
    if (!proposals.length || !fusionRefineInstruction.trim()) return;
    setRefiningProposals(true);
    setError('');
    try {
      const res = await trendsApi.refineFusionProposals({
        proposals,
        selected_indices: selectedProposalIdxs,
        instruction: fusionRefineInstruction.trim(),
        source_books: sourceBooks,
        extra_focus: extraFocus,
      });
      setProposals(res.proposals || []);
      setActiveHistoryId(res.history_id ?? null);
      setFusionRefineInstruction('');
      trendsApi.listFusionHistory().then(setFusionHistory).catch(() => {});
      globalToast.success('融合方案二次调整完成');
    } catch (err) {
      setError(err instanceof Error ? err.message : '方案二次调整失败');
    } finally {
      setRefiningProposals(false);
    }
  };

  const handleLoadFusionHistory = (rec: FusionHistoryRecord) => {
    setProposals(rec.proposals || []);
    setSelectedProposalIdxs((rec.proposals || []).map((_, i) => i));
    setSourceBooks(rec.source_books || []);
    setExtraFocus(rec.extra_focus || '');
    setActiveHistoryId(rec.id);
    setError('');
  };

  const handleDeleteFusionHistory = async (id: number) => {
    try {
      await trendsApi.deleteFusionHistory(id);
      setFusionHistory((prev) => prev.filter((item) => item.id !== id));
      if (activeHistoryId === id) {
        setActiveHistoryId(null);
      }
    } catch (err) {
      setError(err instanceof Error ? err.message : '删除融合记录失败');
    }
  };

  const handleCreateFromProposal = async (p: FusionProposal, idx: number) => {
    setCreatingIdx(idx);
    setError('');
    try {
      const riskPart = p.risk_audit ? `\n【风险排雷】${p.risk_audit}` : "";
      const scorePart = p.viability_score ? `\n【商业潜力】${p.viability_score} 分` : "";
      const combinedLogline = `${p.logline}\n\n【金手指】${p.goldfinger}\n【核心冲突】${p.conflict}\n【融合拆解】${p.fusion_notes}${scorePart}${riskPart}`;
      const created = await api.createProject({
        title: p.title,
        genre: p.genre,
        logline: combinedLogline,
        outline_style: 'chronicle',
      });
      globalToast.success(`已立项《${p.title}》`);
      onProjectCreated?.(created.id);
    } catch (err) {
      setError(err instanceof Error ? err.message : '立项失败');
    } finally {
      setCreatingIdx(null);
    }
  };

  return (
    <div className="h-[calc(100vh-3.5rem)] flex flex-col">
      <div className="h-12 border-b border-slate-800 bg-slate-900 px-5 flex items-center justify-between shrink-0">
        <div className="flex items-center gap-5 h-full">
          <button
            onClick={() => setSubTab('rag')}
            className={`inline-flex items-center gap-1.5 h-full border-b-2 text-xs transition cursor-pointer ${
              subTab === 'rag'
                ? 'border-slate-100 text-slate-100 font-semibold'
                : 'border-transparent text-slate-400 hover:text-slate-100'
            }`}
          >
            <Database className="w-3.5 h-3.5" />
            参考书库与公式
          </button>
          <button
            onClick={() => setSubTab('trends')}
            className={`inline-flex items-center gap-1.5 h-full border-b-2 text-xs transition cursor-pointer ${
              subTab === 'trends'
                ? 'border-slate-100 text-slate-100 font-semibold'
                : 'border-transparent text-slate-400 hover:text-slate-100'
            }`}
          >
            <Flame className="w-3.5 h-3.5" />
            榜单风向拆书
          </button>
          <button
            onClick={() => setSubTab('fusion')}
            className={`inline-flex items-center gap-1.5 h-full border-b-2 text-xs transition cursor-pointer ${
              subTab === 'fusion'
                ? 'border-slate-100 text-slate-100 font-semibold'
                : 'border-transparent text-slate-400 hover:text-slate-100'
            }`}
          >
            <Compass className="w-3.5 h-3.5" />
            多本融合选题
          </button>
        </div>
        <span className="hidden md:inline text-[11px] text-slate-500">
          拆解标杆作品 · 追踪榜单趋势 · 杂交生成差异化新书选题
        </span>
      </div>

      <div className="flex-1 overflow-hidden bg-slate-950">
        {subTab === 'rag' && <RagLibraryView />}
        {subTab === 'trends' && <TrendsView />}
        {subTab === 'fusion' && (
          <div className="h-full overflow-y-auto p-6">
            <div className="max-w-6xl mx-auto space-y-6 pb-10">
              <div className="rounded-xl border border-slate-800 bg-slate-900 p-5 space-y-4">
                <div className="flex flex-wrap items-start justify-between gap-4">
                  <div>
                    <div className="flex items-center gap-2.5 flex-wrap">
                      <h2 className="text-[15px] font-semibold tracking-tight text-slate-100">
                        多本融合选题工坊
                      </h2>
                      <span className="rounded-md border border-slate-800 bg-slate-950 px-2 py-0.5 text-[11px] text-slate-400">
                        七分八股 · 三分创新
                      </span>
                    </div>
                    <p className="text-xs text-slate-500 mt-1">
                      按顺序勾选 2–5 本参考书或榜单拆书作品，由 T1 旗舰架构模型杂交其世界观、金手指与核心爽点，生成 3 套差异化立项方案。
                    </p>
                  </div>

                  <div className="flex items-center gap-2 shrink-0">
                    <button
                      type="button"
                      onClick={() => setShowFusionHistory((v) => !v)}
                      className={`inline-flex items-center gap-1.5 rounded-lg border px-3 py-2 text-xs transition cursor-pointer ${
                        showFusionHistory
                          ? 'border-slate-500 bg-slate-800 text-slate-100 font-medium'
                          : 'border-slate-800 bg-slate-950 text-slate-300 hover:text-slate-100 hover:border-slate-700'
                      }`}
                    >
                      <History className="w-3.5 h-3.5" />
                      融合历史 ({fusionHistory.length})
                    </button>
                    {selectedKeys.length > 0 && (
                      <button
                        type="button"
                        onClick={() => setSelectedKeys([])}
                        className="rounded-lg border border-slate-800 bg-slate-950 px-3 py-2 text-xs text-slate-400 hover:text-slate-100 hover:border-slate-700 transition cursor-pointer"
                      >
                        清空选择
                      </button>
                    )}
                    <button
                      type="button"
                      onClick={handleFuse}
                      disabled={fusing || selectedKeys.length < 2}
                      className="inline-flex items-center gap-1.5 rounded-lg bg-slate-100 hover:opacity-90 disabled:opacity-50 px-4 py-2 text-xs font-semibold text-slate-950 transition cursor-pointer"
                    >
                      {fusing ? <Loader2 className="w-3.5 h-3.5 animate-spin" /> : <Sparkles className="w-3.5 h-3.5" />}
                      {fusing ? '正在杂交选题...' : `融合生成 3 套方案 (${selectedKeys.length}/5)`}
                    </button>
                  </div>
                </div>

                <div className="flex flex-wrap items-center justify-between gap-2">
                  <div className="inline-flex rounded-lg border border-slate-800 bg-slate-950 p-0.5 text-xs">
                    {(
                      [
                        ['all', `全部样本 (${books.length + deconstructReports.length})`],
                        ['report', `榜单拆书 (${deconstructReports.length})`],
                        ['rag', `参考书库 (${books.length})`],
                      ] as const
                    ).map(([sk, slbl]) => (
                      <button
                        key={sk}
                        type="button"
                        onClick={() => setSourceFilter(sk)}
                        className={`rounded-md px-2.5 py-1 text-xs transition cursor-pointer ${
                          sourceFilter === sk
                            ? 'bg-slate-100 text-slate-950 font-semibold'
                            : 'text-slate-400 hover:text-slate-100'
                        }`}
                      >
                        {slbl}
                      </button>
                    ))}
                  </div>

                  {books.length + deconstructReports.length >= 4 && (
                    <div className="relative w-60">
                      <Search className="w-3.5 h-3.5 text-slate-500 absolute left-3 top-1/2 -translate-y-1/2 pointer-events-none" />
                      <input
                        type="text"
                        value={bookSearch}
                        onChange={(e) => setBookSearch(e.target.value)}
                        placeholder="筛选书名、作者或分类..."
                        className="w-full rounded-lg border border-slate-800 bg-slate-950 pl-8 pr-3 py-1.5 text-xs text-slate-100 placeholder:text-slate-500"
                      />
                    </div>
                  )}
                </div>

                {books.length + deconstructReports.length === 0 ? (
                  <div className="rounded-xl border border-dashed border-slate-800 p-8 text-center text-xs text-slate-500">
                    暂无可选样本。请先在「榜单风向拆书」拆解 2 本以上小说，或在「参考书库与公式」导入参考书。
                  </div>
                ) : (
                  <div className="grid grid-cols-1 sm:grid-cols-2 lg:grid-cols-3 gap-2.5">
                    {sourceFilter !== 'rag' &&
                      deconstructReports
                        .filter((r) => {
                          const q = bookSearch.trim().toLowerCase();
                          if (!q) return true;
                          return (
                            r.title.toLowerCase().includes(q) ||
                            (r.author || '').toLowerCase().includes(q) ||
                            (r.category || '').toLowerCase().includes(q)
                          );
                        })
                        .map((r) => {
                          const fKey = `rep:${r.id}`;
                          const orderIdx = selectedKeys.indexOf(fKey);
                          const checked = orderIdx !== -1;
                          const platBadge =
                            r.platform === 'qidian'
                              ? '起点拆书'
                              : r.platform === 'fanqie'
                                ? '番茄拆书'
                                : '榜单拆书';
                          const repUrl =
                            r.book_url ||
                            (r.book_id && r.platform === 'fanqie'
                              ? `https://fanqienovel.com/page/${r.book_id}`
                              : r.book_id && r.platform === 'qidian'
                                ? `https://www.qidian.com/book/${r.book_id}/`
                                : '');
                          return (
                            <div
                              key={fKey}
                              role="button"
                              tabIndex={0}
                              onClick={() => toggleFusionItem(fKey)}
                              onKeyDown={(e) => {
                                if (e.key === 'Enter' || e.key === ' ') {
                                  e.preventDefault();
                                  toggleFusionItem(fKey);
                                }
                              }}
                              className={`text-left rounded-xl border p-3 transition flex items-start gap-3 cursor-pointer ${
                                checked
                                  ? 'border-slate-500 bg-slate-950 shadow-xs text-slate-100'
                                  : 'border-slate-800/80 bg-slate-950/40 text-slate-300 hover:bg-slate-950 hover:border-slate-700'
                              }`}
                            >
                              <div
                                className={`w-5 h-5 rounded-md flex items-center justify-center text-[11px] font-semibold shrink-0 mt-0.5 border transition ${
                                  checked
                                    ? 'bg-slate-100 border-slate-100 text-slate-950'
                                    : 'border-slate-700 bg-slate-900 text-transparent'
                                }`}
                              >
                                {checked ? orderIdx + 1 : <Check className="w-3 h-3" />}
                              </div>
                              <div
                                onClick={(e) => {
                                  e.stopPropagation();
                                  setDetailTarget({ kind: 'report', record: r });
                                }}
                                title="点击查看书籍数据详情卡片"
                                className="w-11 h-15 rounded border border-slate-800 bg-slate-900 overflow-hidden shrink-0 flex items-center justify-center cursor-pointer"
                              >
                                {r.cover_url ? (
                                  <img
                                    src={r.cover_url}
                                    alt={r.title}
                                    referrerPolicy="no-referrer"
                                    loading="lazy"
                                    onError={(e) => {
                                      (e.currentTarget as HTMLImageElement).style.display = 'none';
                                    }}
                                    className="w-full h-full object-cover"
                                  />
                                ) : null}
                                <span className="text-[9px] text-slate-500 px-1 text-center line-clamp-3 select-none">
                                  {r.title}
                                </span>
                              </div>
                              <div className="min-w-0 flex-1 space-y-1">
                                <div className="flex items-center gap-1.5">
                                  <button
                                    type="button"
                                    onClick={(e) => {
                                      e.stopPropagation();
                                      setDetailTarget({ kind: 'report', record: r });
                                    }}
                                    title="点击查看书籍数据详情卡片"
                                    className="text-left text-[13px] font-semibold truncate hover:underline underline-offset-2 cursor-pointer"
                                  >
                                    {r.title}
                                  </button>
                                  {repUrl && (
                                    <a
                                      href={repUrl}
                                      target="_blank"
                                      rel="noreferrer"
                                      onClick={(e) => e.stopPropagation()}
                                      title="跳转原书网址"
                                      className="inline-flex items-center justify-center rounded p-0.5 text-slate-400 hover:text-slate-100 transition shrink-0"
                                    >
                                      <ExternalLink className="w-3 h-3" />
                                    </a>
                                  )}
                                  <span
                                    className={`rounded px-1.5 py-0.2 text-[10px] shrink-0 ${
                                      r.platform === 'qidian'
                                        ? 'bg-[#bf2c24]/15 text-[#bf2c24]'
                                        : r.platform === 'fanqie'
                                          ? 'bg-[#fa6725]/15 text-[#fa6725]'
                                          : 'bg-slate-800 text-slate-300'
                                    }`}
                                  >
                                    {platBadge}
                                  </span>
                                </div>
                                <div className="text-[11px] text-slate-400 truncate">
                                  作者：{r.author || '未知作者'}
                                </div>
                                <div className="text-[10px] text-slate-500 tabular-nums truncate">
                                  已拆前 {r.chapters_analyzed} 章{r.category ? ` · ${r.category}` : ''}
                                  {r.stats_text ? ` · ${r.stats_text}` : ''}
                                </div>
                              </div>
                            </div>
                          );
                        })}

                    {sourceFilter !== 'report' &&
                      books
                        .filter((b) => {
                          const q = bookSearch.trim().toLowerCase();
                          if (!q) return true;
                          return (
                            b.title.toLowerCase().includes(q) ||
                            (b.author || '').toLowerCase().includes(q)
                          );
                        })
                        .map((b) => {
                          const fKey = `rag:${b.id}`;
                          const orderIdx = selectedKeys.indexOf(fKey);
                          const checked = orderIdx !== -1;
                          return (
                            <div
                              key={fKey}
                              role="button"
                              tabIndex={0}
                              onClick={() => toggleFusionItem(fKey)}
                              onKeyDown={(e) => {
                                if (e.key === 'Enter' || e.key === ' ') {
                                  e.preventDefault();
                                  toggleFusionItem(fKey);
                                }
                              }}
                              className={`text-left rounded-xl border p-3 transition flex items-start gap-3 cursor-pointer ${
                                checked
                                  ? 'border-slate-500 bg-slate-950 shadow-xs text-slate-100'
                                  : 'border-slate-800/80 bg-slate-950/40 text-slate-300 hover:bg-slate-950 hover:border-slate-700'
                              }`}
                            >
                              <div
                                className={`w-5 h-5 rounded-md flex items-center justify-center text-[11px] font-semibold shrink-0 mt-0.5 border transition ${
                                  checked
                                    ? 'bg-slate-100 border-slate-100 text-slate-950'
                                    : 'border-slate-700 bg-slate-900 text-transparent'
                                }`}
                              >
                                {checked ? orderIdx + 1 : <Check className="w-3 h-3" />}
                              </div>
                              <div
                                onClick={(e) => {
                                  e.stopPropagation();
                                  setDetailTarget({ kind: 'rag', book: b });
                                }}
                                title="点击查看参考书详情卡片"
                                className="w-11 h-15 rounded border border-slate-800 bg-slate-900 overflow-hidden shrink-0 flex items-center justify-center cursor-pointer"
                              >
                                <span className="text-[9px] font-medium text-slate-500 px-1 text-center line-clamp-3 select-none">
                                  {b.title}
                                </span>
                              </div>
                              <div className="min-w-0 flex-1 space-y-1">
                                <div className="flex items-center gap-1.5">
                                  <button
                                    type="button"
                                    onClick={(e) => {
                                      e.stopPropagation();
                                      setDetailTarget({ kind: 'rag', book: b });
                                    }}
                                    title="点击查看参考书详情卡片"
                                    className="text-left text-[13px] font-semibold truncate hover:underline underline-offset-2 cursor-pointer"
                                  >
                                    {b.title}
                                  </button>
                                  <span className="rounded bg-slate-800 text-slate-300 px-1.5 py-0.2 text-[10px] shrink-0">
                                    参考书库
                                  </span>
                                </div>
                                <div className="text-[11px] text-slate-400 truncate">
                                  作者：{b.author || '未知作者'}
                                </div>
                                <div className="text-[10px] text-slate-500 tabular-nums">
                                  {b.total_chunks} 切片
                                </div>
                              </div>
                            </div>
                          );
                        })}
                  </div>
                )}

                <div className="space-y-2 pt-1">
                  <div className="flex flex-wrap items-center gap-1.5">
                    <span className="text-[11px] text-slate-500 mr-0.5">杂交灵感方向：</span>
                    {FUSION_ANGLE_PRESETS.map((preset) => (
                      <button
                        key={preset}
                        type="button"
                        onClick={() => setExtraFocus(preset)}
                        className="rounded-md border border-slate-800 bg-slate-950 px-2 py-0.5 text-[11px] text-slate-400 hover:text-slate-100 hover:border-slate-700 transition cursor-pointer"
                      >
                        {preset}
                      </button>
                    ))}
                  </div>
                  <input
                    type="text"
                    value={extraFocus}
                    onChange={(e) => setExtraFocus(e.target.value)}
                    placeholder="可选融合偏好（例如：保留第 1 本的苟道升级节奏，结合第 2 本的民俗诡异感，主角性格腹黑）..."
                    className="w-full rounded-lg border border-slate-800 bg-slate-950 px-3.5 py-2 text-xs text-slate-100 placeholder:text-slate-500"
                  />
                </div>

                {error && (
                  <div className="rounded-xl border border-rose-500/30 bg-rose-500/10 px-3.5 py-2.5 text-xs text-rose-400">
                    {error}
                  </div>
                )}
              </div>

              {showFusionHistory && (
                <div className="rounded-xl border border-slate-800 bg-slate-900 p-4 space-y-3">
                  <div className="flex items-center justify-between gap-2">
                    <div className="flex items-center gap-2">
                      <History className="w-3.5 h-3.5 text-slate-400" />
                      <span className="text-xs font-semibold text-slate-100">
                        多本融合历史记录（最近 {fusionHistory.length} 条）
                      </span>
                    </div>
                    <button
                      type="button"
                      onClick={() => setShowFusionHistory(false)}
                      className="text-[11px] text-slate-400 hover:text-slate-100 cursor-pointer"
                    >
                      收起
                    </button>
                  </div>

                  {fusionHistory.length === 0 ? (
                    <div className="rounded-lg border border-dashed border-slate-800 p-5 text-center text-xs text-slate-500">
                      暂无融合记录。点击右上角「融合生成 3 套方案」后将自动保存至此，支持随时回溯与二次调整。
                    </div>
                  ) : (
                    <div className="grid grid-cols-1 md:grid-cols-2 gap-2.5 max-h-72 overflow-y-auto pr-1">
                      {fusionHistory.map((rec) => {
                        const isActive = activeHistoryId === rec.id;
                        return (
                          <div
                            key={rec.id}
                            onClick={() => handleLoadFusionHistory(rec)}
                            className={`rounded-lg border p-3 transition cursor-pointer flex items-start justify-between gap-2 ${
                              isActive
                                ? 'border-slate-500 bg-slate-950 shadow-xs'
                                : 'border-slate-800 bg-slate-950/50 hover:border-slate-700 hover:bg-slate-950'
                            }`}
                          >
                            <div className="min-w-0 flex-1 space-y-1.5">
                              <div className="flex items-center gap-1.5 flex-wrap">
                                <span className="rounded bg-slate-800 px-1.5 py-0.5 text-[10px] font-medium text-slate-200">
                                  {rec.note || `融合方案 (${rec.proposals.length} 套)`}
                                </span>
                                <span className="text-[10px] text-slate-500 tabular-nums">
                                  {rec.created_at.replace('T', ' ')}
                                </span>
                              </div>
                              <div className="text-xs font-medium text-slate-200 truncate">
                                {(rec.source_books || []).length > 0
                                  ? rec.source_books.map((s) => `《${s}》`).join(' + ')
                                  : '多本融合方案'}
                              </div>
                              {rec.extra_focus && (
                                <div className="text-[11px] text-slate-400 truncate">
                                  偏好：{rec.extra_focus}
                                </div>
                              )}
                              <div className="text-[11px] text-slate-500 truncate">
                                {(rec.proposals || []).map((p) => `《${p.title}》`).join(' / ')}
                              </div>
                            </div>
                            <button
                              type="button"
                              title="删除该条记录"
                              onClick={(e) => {
                                e.stopPropagation();
                                handleDeleteFusionHistory(rec.id);
                              }}
                              className="p-1 rounded text-slate-500 hover:text-rose-400 hover:bg-slate-900 transition shrink-0 cursor-pointer"
                            >
                              <Trash2 className="w-3.5 h-3.5" />
                            </button>
                          </div>
                        );
                      })}
                    </div>
                  )}
                </div>
              )}

              {proposals.length > 0 && (
                <div className="space-y-3">
                  <div className="flex flex-wrap items-center justify-between gap-2 text-xs text-slate-500 px-0.5">
                    <span>
                      已基于 <strong className="text-slate-200 font-medium">{sourceBooks.map((s) => `《${s}》`).join(' + ')}</strong> 生成 {proposals.length} 套差异化融合方案：
                    </span>
                    <button
                      type="button"
                      onClick={() =>
                        setSelectedProposalIdxs(
                          selectedProposalIdxs.length === proposals.length
                            ? []
                            : proposals.map((_, i) => i)
                        )
                      }
                      className="text-[11px] text-slate-300 hover:text-slate-100 underline cursor-pointer"
                    >
                      {selectedProposalIdxs.length === proposals.length ? '取消全选方案' : `全选方案 (${selectedProposalIdxs.length}/${proposals.length})`}
                    </button>
                  </div>

                  <div className="rounded-xl border border-slate-800 bg-slate-900 p-3.5 flex flex-wrap items-center gap-2">
                    <input
                      type="text"
                      value={fusionRefineInstruction}
                      onChange={(e) => setFusionRefineInstruction(e.target.value)}
                      placeholder="输入调整要求（如：强化主角金手指反制逻辑、调整切入视角或开篇冲突）..."
                      className="flex-1 min-w-60 rounded-lg border border-slate-800 bg-slate-950 px-3 py-1.5 text-xs text-slate-100 placeholder:text-slate-500"
                    />
                    <button
                      type="button"
                      disabled={refiningProposals || fusing || !fusionRefineInstruction.trim()}
                      onClick={handleRefineProposals}
                      className="inline-flex items-center gap-1.5 rounded-lg bg-slate-100 px-3.5 py-1.5 text-xs font-semibold text-slate-950 hover:opacity-90 disabled:opacity-50 transition cursor-pointer"
                    >
                      {refiningProposals ? <Loader2 className="w-3.5 h-3.5 animate-spin" /> : <Sparkles className="w-3.5 h-3.5" />}
                      {refiningProposals
                        ? '调整中...'
                        : selectedProposalIdxs.length === 0 || selectedProposalIdxs.length === proposals.length
                          ? '调整全部方案'
                          : `调整选中 (${selectedProposalIdxs.length}) 套`}
                    </button>
                  </div>

                  <div className="grid grid-cols-1 lg:grid-cols-3 gap-4">
                    {proposals.map((p, idx) => {
                      const pChecked = selectedProposalIdxs.includes(idx);
                      return (
                      <div
                        key={idx}
                        className={`rounded-xl border p-5 flex flex-col justify-between space-y-4 transition ${
                          pChecked ? 'border-slate-500 bg-slate-900 shadow-xs' : 'border-slate-800 bg-slate-900'
                        }`}
                      >
                        <div className="space-y-3">
                          <div className="flex items-center justify-between gap-2">
                            <div className="flex items-center gap-1.5">
                              <button
                                type="button"
                                onClick={() =>
                                  setSelectedProposalIdxs((prev) =>
                                    prev.includes(idx) ? prev.filter((x) => x !== idx) : [...prev, idx]
                                  )
                                }
                                title="勾选用于二次调整"
                                className={`w-4 h-4 rounded flex items-center justify-center border transition cursor-pointer ${
                                  pChecked
                                    ? 'bg-slate-100 border-slate-100 text-slate-950'
                                    : 'border-slate-700 bg-slate-950 text-transparent'
                                }`}
                              >
                                <Check className="w-3 h-3" />
                              </button>
                              <span className="rounded-md bg-slate-100 text-slate-950 px-2 py-0.5 text-[11px] font-semibold">
                                方案 0{idx + 1}
                              </span>
                              <span className="rounded-md border border-slate-800 bg-slate-950 px-2 py-0.5 text-[11px] text-slate-400">
                                {p.genre}
                              </span>
                              {typeof p.viability_score === "number" && p.viability_score > 0 && (
                                <span className="rounded-md border border-emerald-500/35 bg-emerald-500/10 px-2 py-0.5 text-[11px] font-semibold text-emerald-400 tabular-nums">
                                  {p.viability_score} 分
                                </span>
                              )}
                            </div>
                            <button
                              type="button"
                              onClick={() => {
                                const summary = `《${p.title}》（${p.genre}）${p.viability_score ? ` · 商业潜力 ${p.viability_score} 分` : ""}\n核心梗：${p.logline}\n金手指：${p.goldfinger}\n核心冲突：${p.conflict}\n融合拆解：${p.fusion_notes}${p.risk_audit ? `\n风险排雷：${p.risk_audit}` : ""}`;
                                navigator.clipboard.writeText(summary);
                                setCopiedIdx(idx);
                                setTimeout(() => setCopiedIdx(null), 2000);
                              }}
                              className="inline-flex items-center gap-1 text-[11px] text-slate-400 hover:text-slate-100 cursor-pointer"
                              title="复制该方案"
                            >
                              <Copy className="w-3 h-3" />
                              {copiedIdx === idx ? '已复制' : '复制'}
                            </button>
                          </div>

                          <h3 className="text-[15px] font-semibold tracking-tight text-slate-100">《{p.title}》</h3>

                          <p className="rounded-lg border border-slate-800 bg-slate-950 p-3 text-xs text-slate-200 leading-relaxed">
                            {p.logline}
                          </p>

                          <div className="space-y-2 pt-1 text-xs text-slate-300 leading-relaxed">
                            <div>
                              <span className="text-slate-500 font-medium">金手指：</span>
                              {p.goldfinger}
                            </div>
                            <div>
                              <span className="text-slate-500 font-medium">核心冲突：</span>
                              {p.conflict}
                            </div>
                            <div>
                              <span className="text-slate-500 font-medium">融合拆解：</span>
                              {p.fusion_notes}
                            </div>
                            {p.risk_audit && (
                              <div className="rounded-lg border border-amber-500/25 bg-amber-500/5 px-2.5 py-2 text-[11px] text-slate-300 leading-relaxed">
                                <span className="text-amber-400 font-medium">风险排雷：</span>
                                {p.risk_audit}
                              </div>
                            )}
                          </div>
                        </div>

                        <button
                          type="button"
                          onClick={() => handleCreateFromProposal(p, idx)}
                          disabled={creatingIdx !== null}
                          className="w-full inline-flex items-center justify-center gap-1.5 rounded-lg bg-slate-100 hover:opacity-90 disabled:opacity-50 py-2 text-xs font-semibold text-slate-950 transition cursor-pointer"
                        >
                          {creatingIdx === idx ? (
                            <Loader2 className="w-3.5 h-3.5 animate-spin" />
                          ) : (
                            <BookPlus className="w-3.5 h-3.5" />
                          )}
                          一键创建立项
                        </button>
                      </div>
                      );
                    })}
                  </div>
                </div>
              )}
            </div>
          </div>
        )}
      </div>
      {detailTarget && (
        <BookDetailModal
          target={detailTarget}
          onClose={() => setDetailTarget(null)}
          onOpenReader={(rec) => {
            const bookUrl =
              (rec.book_url || '').trim() ||
              (rec.book_id && rec.platform === 'qidian'
                ? `https://www.qidian.com/book/${rec.book_id}/`
                : rec.book_id && rec.platform === 'fanqie'
                  ? `https://fanqienovel.com/page/${rec.book_id}`
                  : '');
            setReaderTarget({
              kind: 'report',
              id: rec.id,
              title: rec.title,
              author: rec.author,
              category: rec.category,
              statsText: rec.stats_text,
              bookUrl,
              defaultChapters: Math.max(3, rec.chapters_analyzed || 10),
            });
          }}
          onToast={(msg) => globalToast.success(msg)}
          onError={(msg) => setError(msg)}
        />
      )}
      {readerTarget && (
        <ChapterReaderModal
          target={readerTarget}
          onClose={() => setReaderTarget(null)}
          onOpenBookDetail={() => {
            const matchedRec =
              deconstructReports.find((r) => r.id === readerTarget.id) ||
              deconstructReports.find((r) => r.title === readerTarget.title);
            if (matchedRec) {
              setDetailTarget({ kind: 'report', record: matchedRec });
            }
          }}
        />
      )}
    </div>
  );
}
