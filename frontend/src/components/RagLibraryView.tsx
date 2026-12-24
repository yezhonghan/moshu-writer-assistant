import { useEffect, useMemo, useRef, useState } from 'react';
import {
  BookOpen,
  BrainCircuit,
  CloudDownload,
  CloudUpload,
  Download,
  FileText,
  Layers,
  Loader2,
  PenLine,
  Search,
  SlidersHorizontal,
  Sparkles,
  Tag,
  Trash2,
  Upload,
} from 'lucide-react';
import { api } from '../api';
import { MarkdownViewer } from './MarkdownViewer';
import { ResizableTwoColumns } from './ResizableColumns';
import { ModalShell } from './ui/ModalShell';
import { toast as globalToast } from '../utils/toast';
import type { BookDeconstructionReport, RagBook, RagChunk, RagJobStatus, TropeFormula } from '../types';

const DIMENSION_LABELS: Record<string, string> = {
  characters: '人物',
  scene: '场景',
  action: '打斗',
  emotion: '情绪',
  expression: '微表情',
  plot: '情节',
  items: '物品',
  dialogue_style: '台词',
  sensory: '感官',
  technique: '技法',
};

export function RagLibraryView() {
  const [books, setBooks] = useState<RagBook[]>([]);
  const [tags, setTags] = useState<string[]>([]);
  const [selectedBook, setSelectedBook] = useState<RagBook | null>(null);
  const [chunks, setChunks] = useState<RagChunk[]>([]);
  const [searchQuery, setSearchQuery] = useState('');
  const [selectedTags, setSelectedTags] = useState<string[]>([]);
  const [searchDimension, setSearchDimension] = useState<string>('all');
  const [styleFilter, setStyleFilter] = useState<'all' | 'fast_pacing' | 'high_dialogue' | 'high_action'>('all');
  const [expandQuery, setExpandQuery] = useState(true);
  const [useAiExpand, setUseAiExpand] = useState(false);
  const [mmrDedup, setMmrDedup] = useState(true);
  const [searchResults, setSearchResults] = useState<RagChunk[] | null>(null);

  // Upload state
  const [file, setFile] = useState<File | null>(null);
  const [title, setTitle] = useState('');
  const [author, setAuthor] = useState('');
  const [autoTag, setAutoTag] = useState(false);
  const [overwrite, setOverwrite] = useState(false);
  const [uploading, setUploading] = useState(false);
  const [jobStatus, setJobStatus] = useState<RagJobStatus | null>(null);
  const [analyzingBookId, setAnalyzingBookId] = useState<number | null>(null);
  const [error, setError] = useState('');
  const [rightMode, setRightMode] = useState<'chunks' | 'report' | 'formulas'>('chunks');
  const [macroLoading, setMacroLoading] = useState(false);
  const [promotingBenchmark, setPromotingBenchmark] = useState(false);
  const [bookReport, setBookReport] = useState<BookDeconstructionReport | null>(null);
  const [formulas, setFormulas] = useState<TropeFormula[]>([]);
  const [extractingId, setExtractingId] = useState<number | null>(null);
  const [practiceChunk, setPracticeChunk] = useState<RagChunk | null>(null);
  const [practiceText, setPracticeText] = useState('');
  const [bookFilter, setBookFilter] = useState('');
  const [filtersOpen, setFiltersOpen] = useState(false);
  const [searching, setSearching] = useState(false);
  const [ragSyncBusy, setRagSyncBusy] = useState(false);
  const [chunkOffset, setChunkOffset] = useState(0);
  const [hasMoreChunks, setHasMoreChunks] = useState(false);
  const [loadingMoreChunks, setLoadingMoreChunks] = useState(false);

  const mountedRef = useRef(true);
  const uploadPollTimerRef = useRef<number | null>(null);
  const analyzePollTimerRef = useRef<number | null>(null);
  const selectedBookIdRef = useRef<number | null>(null);
  selectedBookIdRef.current = selectedBook?.id ?? null;
  const bookReqSeqRef = useRef(0);
  const searchReqSeqRef = useRef(0);
  const uploadInputRef = useRef<HTMLInputElement | null>(null);

  useEffect(() => {
    mountedRef.current = true;
    return () => {
      mountedRef.current = false;
      if (uploadPollTimerRef.current !== null) {
        window.clearTimeout(uploadPollTimerRef.current);
        uploadPollTimerRef.current = null;
      }
      if (analyzePollTimerRef.current !== null) {
        window.clearTimeout(analyzePollTimerRef.current);
        analyzePollTimerRef.current = null;
      }
    };
  }, []);

  const filteredBooks = useMemo(() => {
    const q = bookFilter.trim().toLowerCase();
    if (!q) return books;
    return books.filter(
      (b) => b.title.toLowerCase().includes(q) || (b.author || '').toLowerCase().includes(q)
    );
  }, [books, bookFilter]);

  const practiceStats = useMemo(() => {
    const clean = practiceText.replace(/\s+/g, '');
    const chars = clean.length;
    const quotes = (practiceText.match(/[“「]([^”」]*)[”」]/g) || []).reduce((acc, m) => acc + m.length, 0);
    const dialogueRatio = chars > 0 ? Math.round((quotes / chars) * 100) : 0;
    const sents = practiceText.split(/[。！？…\n]+/).map((s) => s.trim()).filter((s) => s.length > 1);
    const avgSent = sents.length > 0 ? (sents.reduce((a, s) => a + s.length, 0) / sents.length).toFixed(1) : '0.0';
    return { chars, dialogueRatio, avgSent };
  }, [practiceText]);

  const showToast = (msg: string) => {
    globalToast.success(msg);
  };

  const loadData = async () => {
    const [b, t, f] = await Promise.all([api.listBooks(), api.listTags(), api.listFormulas()]);
    if (!mountedRef.current) return;
    setBooks(b);
    setTags(t.tags);
    setFormulas(f);
  };

  useEffect(() => {
    loadData().catch(() => {});
  }, []);

  const handleUpload = async (e: React.FormEvent) => {
    e.preventDefault();
    if (!file) return;
    if (uploadPollTimerRef.current !== null) {
      window.clearTimeout(uploadPollTimerRef.current);
      uploadPollTimerRef.current = null;
    }
    setUploading(true);
    setError('');
    setJobStatus(null);
    try {
      const fd = new FormData();
      fd.append('file', file);
      fd.append('title', title);
      fd.append('author', author);
      fd.append('auto_tag', String(autoTag));
      fd.append('overwrite', String(overwrite));
      fd.append('async_job', 'true');
      const res = await api.importNovelAsync(fd);

      if (res.job_id) {
        let consecutiveErrs = 0;
        const poll = async () => {
          if (!mountedRef.current) return;
          try {
            const st = await api.getImportJob(res.job_id!);
            if (!mountedRef.current) return;
            consecutiveErrs = 0;
            setJobStatus(st);
            if (st.stage === 'done' && st.book) {
              uploadPollTimerRef.current = null;
              setUploading(false);
              setFile(null);
              if (uploadInputRef.current) uploadInputRef.current.value = '';
              setTitle('');
              setAuthor('');
              await loadData();
              if (!mountedRef.current) return;
              setSelectedBook(st.book);
              const seq = ++bookReqSeqRef.current;
              const list = await api.listBookChunks(st.book.id, 60, 0);
              if (!mountedRef.current || bookReqSeqRef.current !== seq) return;
              setChunks(list);
              setChunkOffset(list.length);
              setHasMoreChunks(list.length >= 60 && list.length < st.book.total_chunks);
              setSearchResults(null);
              showToast(`《${st.book.title}》入库完成：${st.book.total_chunks} 切片 (${st.book.elapsed_ms} ms)`);
            } else if (st.stage === 'error') {
              uploadPollTimerRef.current = null;
              setUploading(false);
              setError(st.error || '导入失败');
            } else {
              uploadPollTimerRef.current = window.setTimeout(poll, 350);
            }
          } catch (pollErr) {
            consecutiveErrs += 1;
            if (!mountedRef.current) return;
            if (consecutiveErrs >= 3) {
              uploadPollTimerRef.current = null;
              setUploading(false);
              setError(`查询入库进度失败：${(pollErr as Error).message}`);
            } else {
              uploadPollTimerRef.current = window.setTimeout(poll, 900);
            }
          }
        };
        await poll();
      }
    } catch (err) {
      if (mountedRef.current) {
        setError((err as Error).message);
        setUploading(false);
      }
    }
  };

  const handleDeepAnalyze = async (bookId: number) => {
    setAnalyzingBookId(bookId);
    try {
      const res = await api.deepAnalyzeBook(bookId, 40);
      await loadData();
      if (!mountedRef.current) return;
      if (selectedBookIdRef.current === bookId) {
        const seq = ++bookReqSeqRef.current;
        const limit = Math.max(60, chunkOffset || 60);
        const list = await api.listBookChunks(bookId, limit, 0);
        if (mountedRef.current && bookReqSeqRef.current === seq) {
          setChunks(list);
          setChunkOffset(list.length);
        }
      }
      showToast(res.message || `已完成 ${res.analyzed} 个切片的 AI 深度拆书分析！`);
    } catch (err) {
      if (mountedRef.current) showToast(`拆书失败：${(err as Error).message}`);
    } finally {
      if (mountedRef.current) setAnalyzingBookId(null);
    }
  };

  const handleDeepAnalyzeAll = async (bookId: number) => {
    if (analyzePollTimerRef.current !== null) {
      window.clearTimeout(analyzePollTimerRef.current);
      analyzePollTimerRef.current = null;
    }
    setAnalyzingBookId(bookId);
    setJobStatus({
      job_id: '',
      stage: 'analyzing',
      progress: 0,
      detail: '正在启动全本拆解任务...',
    });
    try {
      const res = await api.deepAnalyzeBookAll(bookId);
      if (!mountedRef.current) return;
      setJobStatus((prev) => (prev ? { ...prev, job_id: res.job_id } : prev));
      let consecutiveErrs = 0;
      const poll = async () => {
        if (!mountedRef.current) return;
        try {
          const job = await api.getImportJob(res.job_id);
          if (!mountedRef.current) return;
          consecutiveErrs = 0;
          setJobStatus(job);
          if (job.stage === 'done' || job.stage === 'cancelled') {
            analyzePollTimerRef.current = null;
            await loadData();
            if (!mountedRef.current) return;
            if (selectedBookIdRef.current === bookId) {
              const seq = ++bookReqSeqRef.current;
              const list = await api.listBookChunks(bookId, 60, 0);
              if (mountedRef.current && bookReqSeqRef.current === seq) {
                setChunks(list);
                setChunkOffset(list.length);
              }
            }
            setAnalyzingBookId(null);
            showToast(job.detail || '拆书任务已结束');
            return;
          }
          if (job.stage === 'error') {
            analyzePollTimerRef.current = null;
            setAnalyzingBookId(null);
            setError(job.error || job.detail);
            return;
          }
          api.listBooks().then((b) => {
            if (mountedRef.current) setBooks(b);
          }).catch(() => {});
          analyzePollTimerRef.current = window.setTimeout(poll, 1200);
        } catch (pollErr) {
          consecutiveErrs += 1;
          if (!mountedRef.current) return;
          if (consecutiveErrs >= 3) {
            analyzePollTimerRef.current = null;
            setAnalyzingBookId(null);
            setError(`查询全本拆书进度失败：${(pollErr as Error).message}`);
          } else {
            analyzePollTimerRef.current = window.setTimeout(poll, 1800);
          }
        }
      };
      analyzePollTimerRef.current = window.setTimeout(poll, 600);
    } catch (err) {
      if (mountedRef.current) {
        setAnalyzingBookId(null);
        showToast(`启动全本拆书失败：${(err as Error).message}`);
      }
    }
  };

  const handleSelectBook = async (book: RagBook) => {
    setSelectedBook(book);
    setSearchResults(null);
    setChunkOffset(0);
    setHasMoreChunks(false);
    if (book.book_report) {
      try {
        setBookReport(JSON.parse(book.book_report) as BookDeconstructionReport);
      } catch {
        setBookReport(null);
      }
    } else {
      setBookReport(null);
    }
    const seq = ++bookReqSeqRef.current;
    try {
      const list = await api.listBookChunks(book.id, 60, 0);
      if (!mountedRef.current || bookReqSeqRef.current !== seq) return;
      setChunks(list);
      setChunkOffset(list.length);
      setHasMoreChunks(list.length >= 60 && list.length < book.total_chunks);
    } catch (err) {
      if (mountedRef.current && bookReqSeqRef.current === seq) {
        globalToast.error(`加载切片失败：${(err as Error).message}`);
      }
    }
  };

  const handleLoadMoreChunks = async () => {
    if (!selectedBook || loadingMoreChunks || !hasMoreChunks) return;
    const targetBookId = selectedBook.id;
    const seq = bookReqSeqRef.current;
    setLoadingMoreChunks(true);
    try {
      const more = await api.listBookChunks(targetBookId, 60, chunkOffset);
      if (!mountedRef.current || selectedBookIdRef.current !== targetBookId || bookReqSeqRef.current !== seq) return;
      setChunks((prev) => {
        const seen = new Set(prev.map((x) => x.id));
        const deduped = more.filter((x) => !seen.has(x.id));
        return [...prev, ...deduped];
      });
      const nextOffset = chunkOffset + more.length;
      setChunkOffset(nextOffset);
      setHasMoreChunks(more.length >= 60 && nextOffset < selectedBook.total_chunks);
    } catch (err) {
      if (mountedRef.current) globalToast.error(`加载更多切片失败：${(err as Error).message}`);
    } finally {
      if (mountedRef.current) setLoadingMoreChunks(false);
    }
  };

  const handleDeleteBook = async (book: RagBook) => {
    if (!window.confirm(`确定删除参考书《${book.title}》及其全部 ${book.total_chunks} 个切片吗？`)) return;
    try {
      await api.deleteBook(book.id);
      if (!mountedRef.current) return;
      if (selectedBookIdRef.current === book.id) {
        setSelectedBook(null);
        setChunks([]);
        setBookReport(null);
        setChunkOffset(0);
        setHasMoreChunks(false);
      }
      await loadData();
      showToast(`已删除《${book.title}》`);
    } catch (err) {
      if (mountedRef.current) globalToast.error(`删除失败：${(err as Error).message}`);
    }
  };

  const handleSearch = async () => {
    if (!searchQuery.trim()) return;
    const seq = ++searchReqSeqRef.current;
    setSearching(true);
    setError('');
    try {
      const res = await api.searchRag({
        query: searchQuery,
        book_ids: selectedBook ? [selectedBook.id] : undefined,
        tags: selectedTags.length ? selectedTags : undefined,
        style_filter: styleFilter,
        dimension: searchDimension !== 'all' ? searchDimension : undefined,
        expand_query: expandQuery,
        use_ai_expand: useAiExpand,
        mmr_dedup: mmrDedup,
        top_k: 12,
      });
      if (!mountedRef.current || searchReqSeqRef.current !== seq) return;
      setSearchResults(res.results);
    } catch (err) {
      if (mountedRef.current && searchReqSeqRef.current === seq) {
        globalToast.error(`RRF 检索失败：${(err as Error).message}`);
      }
    } finally {
      if (mountedRef.current && searchReqSeqRef.current === seq) {
        setSearching(false);
      }
    }
  };

  const toggleTag = (tag: string) => {
    setSelectedTags((prev) =>
      prev.includes(tag) ? prev.filter((t) => t !== tag) : [...prev, tag]
    );
  };

  const displayedChunks = searchResults ?? chunks;
  const activeFilterCount =
    selectedTags.length +
    (searchDimension !== 'all' ? 1 : 0) +
    (styleFilter !== 'all' ? 1 : 0) +
    (useAiExpand ? 1 : 0);

  return (
    <>
    <ResizableTwoColumns
      storageKey="moshu_rag_left_w"
      defaultLeftWidth={350}
      minLeft={260}
      maxLeft={540}
      left={
      <div className="h-full border-r border-slate-800 bg-slate-900/60 p-3.5 overflow-y-auto space-y-4">
        {/* Import Card */}
        <form onSubmit={handleUpload} className="rounded-xl border border-slate-800 bg-slate-900 p-3.5 space-y-2.5">
          <div className="flex items-center gap-2 text-xs font-semibold text-slate-100">
            <Upload className="w-3.5 h-3.5 text-slate-400" />
            <span>导入参考小说 (TXT / MD / EPUB)</span>
          </div>

          <input
            ref={uploadInputRef}
            type="file"
            accept=".txt,.md,.epub"
            onChange={(e) => {
              const f = e.target.files?.[0] || null;
              setFile(f);
              if (f && !title) setTitle(f.name.replace(/\.(txt|md|epub)$/i, ''));
            }}
            className="block w-full text-xs text-slate-300 file:mr-2.5 file:rounded-lg file:border file:border-slate-800 file:bg-slate-950 file:px-2.5 file:py-1 file:text-xs file:font-medium file:text-slate-100 hover:file:border-slate-700 cursor-pointer"
          />

          <div className="grid grid-cols-2 gap-1.5">
            <input
              type="text"
              placeholder="书名（默认文件名）"
              value={title}
              onChange={(e) => setTitle(e.target.value)}
              className="rounded-lg border border-slate-800 bg-slate-950 px-2.5 py-1.5 text-xs text-slate-100 placeholder:text-slate-500"
            />
            <input
              type="text"
              placeholder="作者（可选）"
              value={author}
              onChange={(e) => setAuthor(e.target.value)}
              className="rounded-lg border border-slate-800 bg-slate-950 px-2.5 py-1.5 text-xs text-slate-100 placeholder:text-slate-500"
            />
          </div>

          <div className="space-y-1.5 text-[11px] text-slate-400">
            <label className="flex items-center gap-2 cursor-pointer hover:text-slate-200">
              <input
                type="checkbox"
                checked={autoTag}
                onChange={(e) => setAutoTag(e.target.checked)}
                className="accent-slate-100"
              />
              <span>导入后自动并发执行 AI 深度拆书（生成梗概）</span>
            </label>
            <label className="flex items-center gap-2 cursor-pointer hover:text-slate-200">
              <input
                type="checkbox"
                checked={overwrite}
                onChange={(e) => setOverwrite(e.target.checked)}
                className="accent-slate-100"
              />
              <span>同名书籍/新章节更新时覆盖重切（自动保留已拆切片进度）</span>
            </label>
          </div>

          {jobStatus && (uploading || analyzingBookId !== null) && (
            <div className="space-y-1.5 rounded-lg bg-slate-950 p-2.5 border border-slate-800">
              <div className="flex items-center justify-between gap-2 text-[11px] text-slate-300">
                <span className="truncate">{jobStatus.detail}</span>
                <span className="shrink-0 font-semibold tabular-nums">{jobStatus.progress}%</span>
              </div>
              <div className="h-1.5 w-full rounded-full bg-slate-800 overflow-hidden">
                <div
                  className="h-full bg-slate-100 transition-all duration-300"
                  style={{ width: `${jobStatus.progress}%` }}
                />
              </div>
              {analyzingBookId !== null && jobStatus.job_id && (
                <div className="flex justify-end pt-0.5">
                  <button
                    type="button"
                    onClick={async () => {
                      try {
                        await api.cancelRagJob(jobStatus.job_id);
                      } catch {}
                    }}
                    className="rounded-md border border-rose-500/30 bg-rose-500/10 px-2 py-0.5 text-[10px] font-medium text-rose-400 hover:bg-rose-500/20 cursor-pointer"
                  >
                    终止拆书任务
                  </button>
                </div>
              )}
            </div>
          )}

          {error && <div className="text-xs text-rose-400">{error}</div>}

          <button
            type="submit"
            disabled={!file || uploading}
            className="w-full inline-flex items-center justify-center gap-1.5 rounded-lg bg-slate-100 px-3 py-2 text-xs font-semibold text-slate-950 hover:opacity-90 disabled:opacity-50 transition cursor-pointer"
          >
            {uploading ? <Loader2 className="w-3.5 h-3.5 animate-spin" /> : <Upload className="w-3.5 h-3.5" />}
            {uploading ? '切片与索引构建中...' : '开始异步切片入库'}
          </button>
        </form>

        {/* Books List Header */}
        <div className="space-y-2">
          <div className="flex flex-wrap items-center justify-between gap-1.5 px-0.5">
            <div className="flex items-center gap-1.5 text-[11px] font-semibold tracking-wide text-slate-400">
              <span>参考书目</span>
              <span className="rounded-full border border-slate-800 bg-slate-950 px-1.5 py-0.2 text-[10px] text-slate-400">
                {books.length}
              </span>
            </div>
            <div className="flex items-center gap-1">
              <label
                className={`inline-flex items-center gap-1 rounded-md border border-slate-800 bg-slate-950 px-2 py-0.5 text-[10px] text-slate-300 hover:border-slate-700 cursor-pointer ${ragSyncBusy ? 'opacity-50 pointer-events-none' : ''}`}
                title="导入导出的切片 .json"
              >
                <Upload className="w-3 h-3 opacity-80" />
                导入
                <input
                  type="file"
                  accept=".json"
                  className="hidden"
                  disabled={ragSyncBusy}
                  onChange={async (e) => {
                    const f = e.target.files?.[0];
                    e.target.value = '';
                    if (!f) return;
                    setRagSyncBusy(true);
                    try {
                      const res = await api.importRagChunksFile(f);
                      await loadData();
                      showToast(`已导入 ${res.imported.length} 本参考书切片`);
                    } catch (err) {
                      globalToast.error(`导入切片失败：${(err as Error).message}`);
                    } finally {
                      if (mountedRef.current) setRagSyncBusy(false);
                    }
                  }}
                />
              </label>
              <button
                type="button"
                disabled={ragSyncBusy}
                onClick={async () => {
                  setRagSyncBusy(true);
                  try {
                    const res = await api.syncPushRagLibrary();
                    showToast(`已上传全库 ${res.books_count} 本书切片至对象存储`);
                  } catch (err) {
                    globalToast.error(`上传失败：${(err as Error).message}`);
                  } finally {
                    if (mountedRef.current) setRagSyncBusy(false);
                  }
                }}
                className="inline-flex items-center gap-1 rounded-md border border-slate-800 bg-slate-950 px-2 py-0.5 text-[10px] text-slate-300 hover:border-slate-700 disabled:opacity-50 cursor-pointer"
                title="将全部书目切片上传到对象存储"
              >
                {ragSyncBusy ? <Loader2 className="w-3 h-3 animate-spin" /> : <CloudUpload className="w-3 h-3 opacity-80" />}
                上传
              </button>
              <button
                type="button"
                disabled={ragSyncBusy}
                onClick={async () => {
                  setRagSyncBusy(true);
                  try {
                    const res = await api.syncPullRagLibrary();
                    await loadData();
                    showToast(`已从对象存储拉取 ${res.books_count} 本参考书切片`);
                  } catch (err) {
                    globalToast.error(`拉取失败：${(err as Error).message}`);
                  } finally {
                    if (mountedRef.current) setRagSyncBusy(false);
                  }
                }}
                className="inline-flex items-center gap-1 rounded-md border border-slate-800 bg-slate-950 px-2 py-0.5 text-[10px] text-slate-300 hover:border-slate-700 disabled:opacity-50 cursor-pointer"
                title="从对象存储拉取全部书目切片到本地"
              >
                {ragSyncBusy ? <Loader2 className="w-3 h-3 animate-spin" /> : <CloudDownload className="w-3 h-3 opacity-80" />}
                拉取
              </button>
              {selectedBook && (
                <button
                  type="button"
                  onClick={() => setSelectedBook(null)}
                  className="text-[11px] text-slate-300 hover:text-slate-100 underline ml-1 cursor-pointer"
                >
                  查全库
                </button>
              )}
            </div>
          </div>

          {books.length >= 4 && (
            <div className="relative">
              <Search className="w-3.5 h-3.5 text-slate-500 absolute left-2.5 top-1/2 -translate-y-1/2 pointer-events-none" />
              <input
                type="text"
                value={bookFilter}
                onChange={(e) => setBookFilter(e.target.value)}
                placeholder="筛选参考书名..."
                className="w-full rounded-lg border border-slate-800 bg-slate-950 pl-8 pr-2.5 py-1.5 text-xs text-slate-100 placeholder:text-slate-500"
              />
            </div>
          )}

          {books.length === 0 ? (
            <div className="rounded-xl border border-dashed border-slate-800 p-6 text-center text-xs text-slate-500 leading-relaxed">
              暂未导入小说。支持卷/章识别、场景边界感知切片与文风指标量化分析。
            </div>
          ) : (
            filteredBooks.map((b) => {
                const active = selectedBook?.id === b.id;
                const analyzedPct =
                  b.total_chunks > 0 ? Math.min(100, Math.round(((b.deep_analyzed_chunks || 0) / b.total_chunks) * 100)) : 0;
                return (
                  <div
                    key={b.id}
                    onClick={() => handleSelectBook(b)}
                    className={`group rounded-xl border p-3 cursor-pointer transition space-y-2.5 ${
                      active
                        ? 'border-slate-500 bg-slate-900 shadow-xs'
                        : 'border-slate-800/80 bg-slate-900/50 hover:bg-slate-900 hover:border-slate-700'
                    }`}
                  >
                    <div className="flex items-center justify-between gap-2">
                      <div className="flex items-center gap-2 min-w-0">
                        <BookOpen className="w-3.5 h-3.5 text-slate-400 shrink-0" />
                        <span className={`truncate text-[13px] ${active ? 'font-semibold text-slate-100' : 'font-medium text-slate-200'}`}>
                          {b.title}
                        </span>
                      </div>
                      <button
                        type="button"
                        onClick={(e) => {
                          e.stopPropagation();
                          void handleDeleteBook(b);
                        }}
                        className="opacity-0 group-hover:opacity-100 p-0.5 text-slate-500 hover:text-rose-400 transition cursor-pointer"
                        title="删除书目"
                      >
                        <Trash2 className="w-3.5 h-3.5" />
                      </button>
                    </div>

                    <div className="space-y-1">
                      <div className="flex items-center justify-between text-[11px] text-slate-500 tabular-nums">
                        <span>
                          {b.total_chunks} 切片 · {((b.total_chars || 0) / 10000).toFixed(1)} 万字
                        </span>
                        <span className="text-slate-400">
                          已拆 {b.deep_analyzed_chunks || 0} ({analyzedPct}%)
                        </span>
                      </div>
                      <div className="h-1 w-full rounded-full bg-slate-800 overflow-hidden">
                        <div className="h-full bg-slate-300 rounded-full" style={{ width: `${analyzedPct}%` }} />
                      </div>
                    </div>

                    <div className="grid grid-cols-4 gap-1 pt-0.5">
                      <button
                        type="button"
                        onClick={(e) => {
                          e.stopPropagation();
                          handleDeepAnalyze(b.id);
                        }}
                        disabled={analyzingBookId === b.id}
                        data-tip={"拆解下一批 40 个切片\n用 AI 逐片提炼剧情摘要、技法维度与场景标签，拆完后写作台检索精准度大幅提升。"}
                        className="inline-flex items-center justify-center gap-1 rounded-md border border-slate-800 bg-slate-950 py-1 text-[10px] text-slate-300 hover:border-slate-700 hover:text-slate-100 disabled:opacity-50 cursor-pointer"
                      >
                        {analyzingBookId === b.id ? (
                          <Loader2 className="w-3 h-3 animate-spin" />
                        ) : (
                          <BrainCircuit className="w-3 h-3 opacity-75" />
                        )}
                        拆40片
                      </button>
                      <button
                        type="button"
                        onClick={(e) => {
                          e.stopPropagation();
                          handleDeepAnalyzeAll(b.id);
                        }}
                        disabled={analyzingBookId === b.id}
                        data-tip={"全本并发拆解\n提交后台任务并发拆解整本书所有未分析切片，可在右上角「任务中心」查看进度或随时取消。"}
                        className="inline-flex items-center justify-center gap-1 rounded-md border border-slate-800 bg-slate-950 py-1 text-[10px] text-slate-200 font-medium hover:border-slate-700 disabled:opacity-50 cursor-pointer"
                      >
                        <Sparkles className="w-3 h-3 opacity-80" />
                        全本拆
                      </button>
                      <button
                        type="button"
                        onClick={async (e) => {
                          e.stopPropagation();
                          try {
                            showToast(`正在导出《${b.title}》切片...`);
                            const resp = await fetch(`/api/rag/books/${b.id}/export-chunks`);
                            if (!resp.ok) throw new Error(resp.statusText);
                            const blob = await resp.blob();
                            const url = URL.createObjectURL(blob);
                            const a = document.createElement('a');
                            a.href = url;
                            a.download = `${b.title}_rag_chunks.json`;
                            a.click();
                            URL.revokeObjectURL(url);
                            showToast(`已导出《${b.title}》切片文件`);
                          } catch (err) {
                            showToast(`导出失败：${(err as Error).message}`);
                          }
                        }}
                        title="导出切片 JSON"
                        className="inline-flex items-center justify-center gap-1 rounded-md border border-slate-800 bg-slate-950 py-1 text-[10px] text-slate-400 hover:text-slate-100 hover:border-slate-700 cursor-pointer"
                      >
                        <Download className="w-3 h-3" />
                        导出
                      </button>
                      <button
                        type="button"
                        disabled={ragSyncBusy}
                        onClick={async (e) => {
                          e.stopPropagation();
                          setRagSyncBusy(true);
                          try {
                            const res = await api.uploadRagBookObjectStorage(b.id);
                            showToast(`已上传《${b.title}》(${res.chunks}片) 到对象存储`);
                          } catch (err) {
                            globalToast.error(`上传失败：${(err as Error).message}`);
                          } finally {
                            if (mountedRef.current) setRagSyncBusy(false);
                          }
                        }}
                        title="备份切片至对象存储"
                        className="inline-flex items-center justify-center gap-1 rounded-md border border-slate-800 bg-slate-950 py-1 text-[10px] text-slate-400 hover:text-slate-100 hover:border-slate-700 disabled:opacity-50 cursor-pointer"
                      >
                        <CloudUpload className="w-3 h-3" />
                        云备份
                      </button>
                    </div>
                  </div>
                );
              })
          )}
        </div>
      </div>
      }
      right={
      <div className="h-full flex flex-col overflow-hidden bg-slate-950">
        {/* Underline Sub-Navigation */}
        <div className="border-b border-slate-800 bg-slate-900/60 px-5 flex items-center justify-between gap-4 shrink-0">
          <div className="flex items-center gap-5">
            <button
              type="button"
              onClick={() => setRightMode('chunks')}
              className={`inline-flex items-center gap-1.5 py-2.5 border-b-2 text-xs transition cursor-pointer ${
                rightMode === 'chunks'
                  ? 'border-slate-100 text-slate-100 font-semibold'
                  : 'border-transparent text-slate-400 hover:text-slate-100'
              }`}
            >
              <Search className="w-3.5 h-3.5 opacity-80" />
              切片检索与预览
            </button>
            <button
              type="button"
              onClick={() => setRightMode('report')}
              className={`inline-flex items-center gap-1.5 py-2.5 border-b-2 text-xs transition cursor-pointer ${
                rightMode === 'report'
                  ? 'border-slate-100 text-slate-100 font-semibold'
                  : 'border-transparent text-slate-400 hover:text-slate-100'
              }`}
            >
              <FileText className="w-3.5 h-3.5 opacity-80" />
              全书拆书报告
            </button>
            <button
              type="button"
              onClick={() => setRightMode('formulas')}
              className={`inline-flex items-center gap-1.5 py-2.5 border-b-2 text-xs transition cursor-pointer ${
                rightMode === 'formulas'
                  ? 'border-slate-100 text-slate-100 font-semibold'
                  : 'border-transparent text-slate-400 hover:text-slate-100'
              }`}
            >
              <Layers className="w-3.5 h-3.5 opacity-80" />
              <span>桥段公式库</span>
              <span className="rounded-full border border-slate-800 bg-slate-950 px-1.5 py-0.2 text-[10px] text-slate-400">
                {formulas.length}
              </span>
            </button>
          </div>
        </div>

        {rightMode === 'report' ? (
          <div className="flex-1 overflow-y-auto p-5 space-y-4">
            {!selectedBook ? (
              <div className="rounded-xl border border-dashed border-slate-800 p-10 text-center text-xs text-slate-500">
                请先在左侧选择一本参考书，再生成全书深度拆书报告（故事主线 / 设定集 / 人物卡 / 人物关系 / 黄金三章 / 节奏技法）。
              </div>
            ) : (
              <>
                <div className="rounded-xl border border-slate-800 bg-slate-900 p-4 flex flex-wrap items-center justify-between gap-3">
                  <div>
                    <div className="text-sm font-semibold text-slate-100">《{selectedBook.title}》全书深度拆书报告</div>
                    <div className="text-xs text-slate-500 mt-0.5">
                      故事核心、世界观刻度、人物矩阵、关系冲突、黄金三章与可复用文风技法
                    </div>
                  </div>
                  <div className="flex items-center gap-2">
                    <button
                      type="button"
                      disabled={promotingBenchmark}
                      onClick={async () => {
                        const targetBookId = selectedBook.id;
                        setPromotingBenchmark(true);
                        try {
                          const res = await api.promoteRagBookToBenchmark(targetBookId);
                          showToast(
                            res.reused_existing
                              ? `已关联已有拆书记录（已拆至第 ${res.existing_chapters || 1} 章，不重复重拆），可直接在拆书中心继续追加后续章节`
                              : `已同步为对标拆书模板（含 ${res.exemplars_count} 段高光切片），可在榜单拆书库中直接应用到项目`
                          );
                        } catch (err) {
                          if (mountedRef.current) globalToast.error(`同步失败：${(err as Error).message}`);
                        } finally {
                          if (mountedRef.current) setPromotingBenchmark(false);
                        }
                      }}
                      title="将本地参考书的量化节奏与精拆报告同步为可绑定的对标模板"
                      className="inline-flex items-center gap-1.5 rounded-lg border border-slate-700 bg-slate-950 hover:border-slate-500 disabled:opacity-50 px-3 py-2 text-xs font-medium text-slate-200 transition cursor-pointer"
                    >
                      {promotingBenchmark ? <Loader2 className="w-3.5 h-3.5 animate-spin" /> : <BookOpen className="w-3.5 h-3.5" />}
                      转为对标模板
                    </button>
                    <button
                      type="button"
                      disabled={macroLoading}
                      onClick={async () => {
                        const targetBookId = selectedBook.id;
                        setMacroLoading(true);
                        try {
                          const res = await api.macroAnalyzeBook(targetBookId);
                          if (mountedRef.current && selectedBookIdRef.current === targetBookId) {
                            setBookReport(res.report);
                          }
                          await loadData();
                          showToast('全书深度拆书报告已生成并保存');
                        } catch (err) {
                          if (mountedRef.current) globalToast.error(`生成失败：${(err as Error).message}`);
                        } finally {
                          if (mountedRef.current) setMacroLoading(false);
                        }
                      }}
                      className="inline-flex items-center gap-1.5 rounded-lg bg-slate-100 hover:opacity-90 disabled:opacity-50 px-3.5 py-2 text-xs font-semibold text-slate-950 transition cursor-pointer"
                    >
                      {macroLoading ? <Loader2 className="w-3.5 h-3.5 animate-spin" /> : <Sparkles className="w-3.5 h-3.5" />}
                      {macroLoading ? 'T1 架构师拆解中...' : bookReport ? '重新生成报告' : '生成全书拆书报告'}
                    </button>
                  </div>
                </div>

                {!bookReport ? (
                  <div className="rounded-xl border border-dashed border-slate-800 p-10 text-center text-xs text-slate-500">
                    尚未生成全书拆书报告，点击右上角「生成全书拆书报告」即可一键拆解。
                  </div>
                ) : (
                  <div className="space-y-4 pb-6">
                    <div className="rounded-xl border border-slate-800 bg-slate-900 p-4 space-y-2">
                      <div className="text-xs font-semibold text-slate-100">01 · 故事主线与核心卖点</div>
                      <p className="text-xs text-slate-300 leading-7 whitespace-pre-wrap">{bookReport.story_overview}</p>
                    </div>

                    {bookReport.deconstruction_dimensions && (
                      <div className="grid grid-cols-1 md:grid-cols-2 gap-3">
                        {[
                          { label: '题材定位与切口', val: bookReport.deconstruction_dimensions.genre_positioning },
                          { label: '开篇视角与钩子', val: bookReport.deconstruction_dimensions.pov_and_hook },
                          { label: '核心爽点机制', val: bookReport.deconstruction_dimensions.thrill_mechanism },
                          { label: '节奏曲线与断章规律', val: bookReport.deconstruction_dimensions.pacing_rhythm },
                        ].map((item) => (
                          <div key={item.label} className="rounded-xl border border-slate-800 bg-slate-900 p-3.5">
                            <div className="text-[11px] font-semibold text-slate-400">{item.label}</div>
                            <div className="text-xs text-slate-200 mt-1.5 leading-relaxed">{item.val}</div>
                          </div>
                        ))}
                      </div>
                    )}

                    <div className="rounded-xl border border-slate-800 bg-slate-900 p-4 space-y-2">
                      <div className="text-xs font-semibold text-slate-100">02 · 反推世界观设定集与金手指</div>
                      <MarkdownViewer content={bookReport.world_bible || ''} />
                    </div>

                    {bookReport.character_cards && bookReport.character_cards.length > 0 && (
                      <div className="space-y-2">
                        <div className="text-xs font-semibold text-slate-100 px-0.5">03 · 核心人物卡矩阵</div>
                        <div className="grid grid-cols-1 md:grid-cols-2 gap-3">
                          {bookReport.character_cards.map((ch, idx) => (
                            <div key={idx} className="rounded-xl border border-slate-800 bg-slate-900 p-3.5 space-y-1.5 text-xs">
                              <div className="flex items-center justify-between">
                                <span className="font-semibold text-slate-100">{ch.name}</span>
                                <span className="rounded-md border border-slate-800 bg-slate-950 px-2 py-0.5 text-[10px] text-slate-400">{ch.role}</span>
                              </div>
                              <div className="text-[11px] text-slate-300">性格：{ch.personality}</div>
                              <div className="text-[11px] text-slate-300">欲望与缺陷：{ch.desire_and_flaw}</div>
                              <div className="text-[11px] text-slate-300">能力/底牌：{ch.ability}</div>
                              <div className="text-[11px] text-slate-500">弧光：{ch.arc}</div>
                            </div>
                          ))}
                        </div>
                      </div>
                    )}

                    <div className="rounded-xl border border-slate-800 bg-slate-900 p-4 space-y-2">
                      <div className="text-xs font-semibold text-slate-100">04 · 人物关系网与阵营冲突</div>
                      <MarkdownViewer content={bookReport.character_relations || ''} />
                    </div>

                    <div className="rounded-xl border border-slate-800 bg-slate-900 p-4 space-y-2">
                      <div className="text-xs font-semibold text-slate-100">05 · 黄金三章与开篇结构拆解</div>
                      <MarkdownViewer content={bookReport.golden_three_chapters || ''} />
                    </div>

                    <div className="rounded-xl border border-slate-800 bg-slate-900 p-4 space-y-2">
                      <div className="text-xs font-semibold text-slate-100">06 · 情节推进与节奏结构</div>
                      <MarkdownViewer content={bookReport.plot_and_pacing || ''} />
                    </div>

                    <div className="rounded-xl border border-slate-800 bg-slate-900 p-4 space-y-2">
                      <div className="text-xs font-semibold text-slate-100">07 · 文风指纹与可复用技法</div>
                      <MarkdownViewer content={bookReport.style_and_techniques || ''} />
                    </div>
                  </div>
                )}
              </>
            )}
          </div>
        ) : rightMode === 'formulas' ? (
          <div className="flex-1 overflow-y-auto p-5 space-y-3">
            {formulas.length === 0 ? (
              <div className="rounded-xl border border-dashed border-slate-800 p-10 text-center text-xs text-slate-500 leading-relaxed">
                暂无桥段公式。在切片预览中点击任意片段右上角的「抽象为公式」，即可剥离原著人名地名，沉淀为可复用的通用爽点骨架。
              </div>
            ) : (
              formulas.map((fm) => (
                <div key={fm.id} className="group rounded-xl border border-slate-800 bg-slate-900 p-4 space-y-2.5">
                  <div className="flex items-center justify-between gap-2">
                    <div className="flex items-center gap-2 min-w-0">
                      <span className="rounded-md border border-slate-800 bg-slate-950 px-2 py-0.5 text-[10px] font-medium text-slate-300 shrink-0">
                        {fm.category}
                      </span>
                      <span className="text-sm font-semibold text-slate-100 truncate">{fm.title}</span>
                      <span className="text-[11px] text-slate-500 truncate">来源：《{fm.source_book}》</span>
                    </div>
                    <button
                      type="button"
                      onClick={async () => {
                        await api.deleteFormula(fm.id);
                        await loadData();
                      }}
                      className="opacity-0 group-hover:opacity-100 text-slate-500 hover:text-rose-400 transition cursor-pointer shrink-0"
                    >
                      <Trash2 className="w-3.5 h-3.5" />
                    </button>
                  </div>
                  <div className="bg-slate-950 p-3.5 rounded-lg border border-slate-800">
                    <MarkdownViewer content={fm.steps_md || ''} />
                  </div>
                </div>
              ))
            )}
          </div>
        ) : (
        <div className="flex-1 flex flex-col overflow-hidden p-5 gap-3.5">
          {/* Compact Search & Collapsible Multi-Dimensional Filter Bar */}
          <div className="rounded-xl border border-slate-800 bg-slate-900 p-3 space-y-2.5 shrink-0">
            <div className="flex flex-wrap gap-2">
              <div className="relative flex-1 min-w-48">
                <Search className="w-3.5 h-3.5 text-slate-500 absolute left-3 top-1/2 -translate-y-1/2 pointer-events-none" />
                <input
                  type="text"
                  value={searchQuery}
                  onChange={(e) => setSearchQuery(e.target.value)}
                  onKeyDown={(e) => e.key === 'Enter' && handleSearch()}
                  placeholder="输入场景、动作、台词或桥段（如：拍卖会打脸、秘境反杀）..."
                  className="w-full rounded-lg border border-slate-800 bg-slate-950 pl-9 pr-3 py-1.5 text-xs text-slate-100 placeholder:text-slate-500"
                />
              </div>
              <select
                value={styleFilter}
                onChange={(e) => setStyleFilter(e.target.value as typeof styleFilter)}
                className="rounded-lg border border-slate-800 bg-slate-950 px-2.5 py-1.5 text-xs text-slate-200"
              >
                <option value="all">全部节奏</option>
                <option value="fast_pacing">短句快节奏</option>
                <option value="high_dialogue">高对话占比</option>
                <option value="high_action">强动作密度</option>
              </select>
              <button
                type="button"
                onClick={() => setFiltersOpen((v) => !v)}
                className={`inline-flex items-center gap-1.5 rounded-lg border px-2.5 py-1.5 text-xs transition cursor-pointer ${
                  filtersOpen || activeFilterCount > 0
                    ? 'border-slate-700 bg-slate-800 text-slate-100 font-medium'
                    : 'border-slate-800 bg-slate-950 text-slate-400 hover:text-slate-100'
                }`}
              >
                <SlidersHorizontal className="w-3.5 h-3.5" />
                <span>多维筛选</span>
                {activeFilterCount > 0 && (
                  <span className="rounded-full bg-slate-100 text-slate-950 px-1.5 py-0.2 text-[10px] font-semibold">
                    {activeFilterCount}
                  </span>
                )}
              </button>
              <button
                type="button"
                disabled={searching || !searchQuery.trim()}
                onClick={handleSearch}
                className="inline-flex items-center gap-1.5 rounded-lg bg-slate-100 px-3.5 py-1.5 text-xs font-semibold text-slate-950 hover:opacity-90 disabled:opacity-50 transition cursor-pointer"
              >
                {searching && <Loader2 className="w-3.5 h-3.5 animate-spin" />}
                {searching ? '检索中...' : 'RRF 检索'}
              </button>
            </div>

            {filtersOpen && (
              <div className="pt-2.5 border-t border-slate-800 space-y-2.5">
                {tags.length > 0 && (
                  <div className="flex flex-wrap items-center gap-1.5">
                    <span className="inline-flex items-center gap-1 text-[11px] text-slate-500 mr-0.5">
                      <Tag className="w-3 h-3" /> 桥段:
                    </span>
                    {tags.map((t) => (
                      <button
                        key={t}
                        type="button"
                        onClick={() => toggleTag(t)}
                        className={`rounded-md px-2 py-0.5 text-[11px] border transition cursor-pointer ${
                          selectedTags.includes(t)
                            ? 'border-slate-100 bg-slate-100 text-slate-950 font-semibold'
                            : 'border-slate-800 bg-slate-950 text-slate-400 hover:text-slate-100'
                        }`}
                      >
                        {t}
                      </button>
                    ))}
                  </div>
                )}

                <div className="flex flex-wrap items-center gap-1.5">
                  <span className="text-[11px] text-slate-500 mr-0.5">维度:</span>
                  {[
                    ['all', '全部维度'],
                    ['characters', '人物/人设'],
                    ['scene', '场景/环境'],
                    ['action', '打斗/动作'],
                    ['emotion', '情绪/氛围'],
                    ['expression', '微表情/神态'],
                    ['plot', '情节/爽点'],
                    ['items', '物品/宝物'],
                    ['dialogue_style', '台词/金句'],
                    ['sensory', '感官细节'],
                    ['technique', '写作技法'],
                  ].map(([k, label]) => (
                    <button
                      key={k}
                      type="button"
                      onClick={() => setSearchDimension(k)}
                      className={`rounded-md px-2 py-0.5 text-[11px] border transition cursor-pointer ${
                        searchDimension === k
                          ? 'border-slate-100 bg-slate-100 text-slate-950 font-semibold'
                          : 'border-slate-800 bg-slate-950 text-slate-400 hover:text-slate-100'
                      }`}
                    >
                      {label}
                    </button>
                  ))}
                </div>

                <div className="flex flex-wrap items-center justify-between gap-2 pt-1 text-[11px] text-slate-400">
                  <div className="flex flex-wrap items-center gap-4">
                    <label className="flex items-center gap-1.5 cursor-pointer hover:text-slate-200">
                      <input
                        type="checkbox"
                        checked={expandQuery}
                        onChange={(e) => setExpandQuery(e.target.checked)}
                        className="accent-slate-100"
                      />
                      <span>同义词扩写</span>
                    </label>
                    <label className="flex items-center gap-1.5 cursor-pointer hover:text-slate-200">
                      <input
                        type="checkbox"
                        checked={useAiExpand}
                        onChange={(e) => setUseAiExpand(e.target.checked)}
                        className="accent-slate-100"
                      />
                      <span>AI 意图扩写</span>
                    </label>
                    <label className="flex items-center gap-1.5 cursor-pointer hover:text-slate-200">
                      <input
                        type="checkbox"
                        checked={mmrDedup}
                        onChange={(e) => setMmrDedup(e.target.checked)}
                        className="accent-slate-100"
                      />
                      <span>MMR 相邻去重</span>
                    </label>
                  </div>
                  {activeFilterCount > 0 && (
                    <button
                      type="button"
                      onClick={() => {
                        setSelectedTags([]);
                        setSearchDimension('all');
                        setStyleFilter('all');
                        setUseAiExpand(false);
                      }}
                      className="text-slate-400 hover:text-slate-100 underline cursor-pointer"
                    >
                      重置筛选
                    </button>
                  )}
                </div>
              </div>
            )}
          </div>

          <div className="flex-1 overflow-y-auto space-y-3 pr-1">
            {searchResults !== null && (
              <div className="flex items-center justify-between text-xs text-slate-400 px-0.5">
                <span>RRF 多路融合检索到 <strong className="text-slate-100">{searchResults.length}</strong> 个高相关片段</span>
                <button
                  type="button"
                  onClick={() => setSearchResults(null)}
                  className="text-slate-300 hover:text-slate-100 underline cursor-pointer"
                >
                  返回章节切片预览
                </button>
              </div>
            )}

            {displayedChunks.map((c) => (
              <div key={c.id} className="rounded-xl border border-slate-800 bg-slate-900 p-4 space-y-2.5">
                <div className="flex flex-wrap items-center justify-between gap-2">
                  <div className="flex items-center gap-2 text-xs font-semibold text-slate-100">
                    <span>
                      {c.book_title ? `《${c.book_title}》` : ''}
                      {c.volume_title ? `${c.volume_title} · ` : ''}
                      {c.chapter_title} #{c.chunk_index + 1}
                    </span>
                    {c.narrative_role && (
                      <span className="rounded-md border border-slate-800 bg-slate-950 px-1.5 py-0.5 text-[10px] font-normal text-slate-400">
                        {c.narrative_role}
                      </span>
                    )}
                  </div>
                  <div className="flex flex-wrap items-center gap-1.5">
                    {c.tags.map((tag) => (
                      <span key={tag} className="rounded-md border border-slate-800 bg-slate-950 px-2 py-0.5 text-[10px] text-slate-400">
                        {tag}
                      </span>
                    ))}
                    <span className="text-[11px] text-slate-500 tabular-nums">
                      {c.char_count}字 · 对话{Math.round((c.dialogue_ratio || 0) * 100)}% · 均句{c.avg_sentence_len || '-'}字
                    </span>
                    {c.score !== undefined && (
                      <span className="rounded-md bg-slate-100 text-slate-950 px-2 py-0.5 text-[10px] font-semibold tabular-nums">
                        匹配 {(c.score * 100).toFixed(0)}%
                      </span>
                    )}
                    <button
                      type="button"
                      onClick={async () => {
                        setExtractingId(c.id);
                        try {
                          await api.extractFormula([c.id]);
                          await loadData();
                          showToast('已抽象为通用桥段公式，可在「桥段公式库」查看');
                        } catch (err) {
                          showToast(`提取失败：${(err as Error).message}`);
                        } finally {
                          setExtractingId(null);
                        }
                      }}
                      disabled={extractingId === c.id}
                      className="inline-flex items-center gap-1 rounded-md border border-slate-800 bg-slate-950 px-2 py-0.5 text-[11px] text-slate-200 hover:border-slate-700 disabled:opacity-50 cursor-pointer"
                    >
                      {extractingId === c.id ? <Loader2 className="w-3 h-3 animate-spin" /> : <Layers className="w-3 h-3 opacity-80" />}
                      抽象为公式
                    </button>
                    <button
                      type="button"
                      onClick={() => {
                        setPracticeChunk(c);
                        setPracticeText('');
                      }}
                      className="inline-flex items-center gap-1 rounded-md border border-slate-800 bg-slate-950 px-2 py-0.5 text-[11px] text-slate-200 hover:border-slate-700 cursor-pointer"
                      title="对照标杆片段纯手写练语感"
                    >
                      <PenLine className="w-3 h-3 opacity-80" />
                      临摹特训
                    </button>
                  </div>
                </div>

                {c.summary && (
                  <div className="rounded-lg bg-slate-950 border border-slate-800 px-3 py-2 text-xs text-slate-300 leading-relaxed">
                    <span className="font-semibold text-slate-100">桥段梗概：</span>
                    {c.summary}
                  </div>
                )}

                {((c.structural_patterns && c.structural_patterns.length > 0) ||
                  (c.match_reasons && c.match_reasons.length > 0) ||
                  (c.dimensions && Object.keys(c.dimensions).length > 0)) && (
                  <div className="flex flex-wrap gap-1.5">
                    {c.structural_patterns?.map((sp, idx) => (
                      <span
                        key={`sp-${idx}`}
                        className="text-[10px] text-slate-200 bg-slate-950 border border-slate-700 rounded-md px-2 py-0.5 font-medium"
                      >
                        # {sp}
                      </span>
                    ))}
                    {c.match_reasons?.map((reason, idx) => (
                      <span key={`mr-${idx}`} className="text-[10px] text-slate-300 bg-slate-950 border border-slate-800 rounded-md px-2 py-0.5">
                        ✓ {reason}
                      </span>
                    ))}
                    {c.dimensions &&
                      Object.entries(c.dimensions).map(([dk, dv]) => (
                        <span
                          key={dk}
                          className="text-[10px] text-slate-400 bg-slate-950 border border-slate-800 rounded-md px-2 py-0.5"
                        >
                          {DIMENSION_LABELS[dk] || dk}：{dv}
                        </span>
                      ))}
                  </div>
                )}

                <p className="text-[13px] text-slate-300 whitespace-pre-wrap leading-7">{c.content}</p>
              </div>
            ))}

            {!searchResults && selectedBook && hasMoreChunks && (
              <div className="pt-1 pb-4 flex justify-center">
                <button
                  type="button"
                  disabled={loadingMoreChunks}
                  onClick={handleLoadMoreChunks}
                  className="inline-flex items-center gap-1.5 rounded-lg border border-slate-800 bg-slate-900 px-4 py-2 text-xs text-slate-200 hover:border-slate-700 hover:text-slate-100 disabled:opacity-50 transition cursor-pointer tabular-nums"
                >
                  {loadingMoreChunks ? <Loader2 className="w-3.5 h-3.5 animate-spin" /> : null}
                  {loadingMoreChunks
                    ? '正在加载后续切片...'
                    : `加载更多切片（已显示 ${chunks.length} / ${selectedBook.total_chunks}）`}
                </button>
              </div>
            )}
          </div>
        </div>
        )}
      </div>
      }
    />

          {/* Hand-Copy Practice Modal */}
      {practiceChunk && (
        <ModalShell
          onClose={() => setPracticeChunk(null)}
          maxWidthClass="max-w-5xl"
          heightClass="h-[82vh]"
          title={
            <>
              <span>标杆片段临摹特训</span>
              <span className="text-xs font-normal text-slate-500 truncate">
                《{practiceChunk.book_title}》{practiceChunk.chapter_title}
              </span>
            </>
          }
          bodyClassName="flex-1 grid grid-cols-1 md:grid-cols-2 overflow-hidden"
        >
          <div className="border-r border-slate-800 p-5 overflow-y-auto space-y-3 bg-slate-950/60">
            <div className="flex flex-wrap gap-2 text-[11px] tabular-nums">
              <span className="rounded-md border border-slate-800 bg-slate-900 text-slate-300 px-2.5 py-0.5">
                标杆字数：{practiceChunk.char_count} 字
              </span>
              <span className="rounded-md border border-slate-800 bg-slate-900 text-slate-300 px-2.5 py-0.5">
                对话占比：{Math.round((practiceChunk.dialogue_ratio || 0) * 100)}%
              </span>
              <span className="rounded-md border border-slate-800 bg-slate-900 text-slate-300 px-2.5 py-0.5">
                均句长：{practiceChunk.avg_sentence_len || '-'} 字
              </span>
            </div>
            <p className="text-[15px] text-slate-200 whitespace-pre-wrap leading-8 nf-manuscript-serif">
              {practiceChunk.content}
            </p>
          </div>
          <div className="p-5 flex flex-col gap-3 bg-slate-900">
            <div className="flex flex-wrap gap-2 text-[11px] tabular-nums">
              <span className="rounded-md border border-slate-800 bg-slate-950 text-slate-200 px-2.5 py-0.5 font-medium">
                手写字数：{practiceStats.chars} 字
              </span>
              <span className="rounded-md border border-slate-800 bg-slate-950 text-slate-300 px-2.5 py-0.5">
                对话占比：{practiceStats.dialogueRatio}%
              </span>
              <span className="rounded-md border border-slate-800 bg-slate-950 text-slate-300 px-2.5 py-0.5">
                均句长：{practiceStats.avgSent} 字
              </span>
            </div>
            <textarea
              value={practiceText}
              onChange={(e) => setPracticeText(e.target.value)}
              placeholder="对照左侧标杆片段的节奏、断句与动作密度，在此手写临摹或改写..."
              className="flex-1 w-full rounded-xl border border-slate-800 bg-slate-950 p-4 text-[15px] text-slate-100 leading-8 nf-manuscript-serif resize-none"
            />
          </div>
        </ModalShell>
      )}
    </>
  );
}
