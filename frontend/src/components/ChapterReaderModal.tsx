import { useEffect, useMemo, useRef, useState } from 'react';
import {
  AlertTriangle,
  BookOpen,
  Check,
  ChevronDown,
  ChevronLeft,
  ChevronRight,
  Copy,
  Download,
  ExternalLink,
  Loader2,
  MessageSquareText,
  PanelLeftClose,
  PanelLeftOpen,
  RefreshCw,
  ThumbsUp,
  X,
} from 'lucide-react';
import { tasksApi, trendsApi } from '../api';
import { downloadTextFromApi } from '../utils/download';
import { confidenceBadge } from '../utils/reportParser';
import { ModalShell } from './ui/ModalShell';
import type {
  BackgroundTask,
  BookTocResponse,
  ChapterCommentsResponse,
  ChapterParagraphCommentsItem,
  DeconstructChapter,
  TocChapterItem,
} from '../types';

export interface ChapterReaderTarget {
  kind: 'item' | 'report';
  id: number;
  title: string;
  author?: string;
  category?: string;
  statsText?: string;
  bookUrl?: string;
  defaultChapters?: number;
}

type PaperTheme = 'paper' | 'sepia' | 'ink';
type FetchScope = 3 | 10 | 20 | 30 | 'all';

interface Props {
  target: ChapterReaderTarget;
  onClose: () => void;
  onOpenBookDetail?: () => void;
}

function parseCleanMetaPills(statsText?: string): string[] {
  if (!statsText) return [];
  const raw = statsText
    .replace(/\s*\|\s*/g, ' · ')
    .replace(/在读[:：]\s*·\s*/g, '在读 ')
    .replace(/最近更新[:：]\s*·\s*/g, '更新 ')
    .trim();
  const parts = raw
    .split(/\s*·\s*/)
    .map((s) => s.trim())
    .filter(Boolean)
    .filter((s) => !/^最近更新[:：]?$/.test(s) && !/^在读[:：]?$/.test(s));

  const out: string[] = [];
  for (const p of parts) {
    if (/^(连载中|已完结|完本|完结)$/.test(p)) {
      out.push(p);
    } else if (/^在读/.test(p) || /^\d+(?:\.\d+)?万?字$/.test(p) || /^\d+(?:\.\d+)?万$/.test(p)) {
      out.push(/^\d+(?:\.\d+)?万$/.test(p) ? `在读 ${p}` : p);
    }
  }
  return Array.from(new Set(out)).slice(0, 3);
}

function resolveInitialScope(defaultChapters?: number): FetchScope {
  const n = Number(defaultChapters || 10);
  if (n <= 3) return 3;
  if (n <= 10) return 10;
  if (n <= 20) return 20;
  return 30;
}

export function ChapterReaderModal({ target, onClose, onOpenBookDetail }: Props) {
  const [fetchScope, setFetchScope] = useState<FetchScope>(() => resolveInitialScope(target.defaultChapters));
  const [tocData, setTocData] = useState<BookTocResponse | null>(null);
  const [tocLoading, setTocLoading] = useState(true);
  const [tocError, setTocError] = useState('');
  const [chapterMap, setChapterMap] = useState<Record<number, DeconstructChapter>>({});
  const [activeChapterNum, setActiveChapterNum] = useState<number>(1);
  const [chapterLoadingNum, setChapterLoadingNum] = useState<number | null>(null);
  const [batchLoading, setBatchLoading] = useState(false);
  const [sourceMode, setSourceMode] = useState('');
  const [error, setError] = useState('');
  const [copied, setCopied] = useState(false);
  const [downloadingFmt, setDownloadingFmt] = useState<'txt' | 'txt_reviews' | 'md' | null>(null);
  const [downloadNotice, setDownloadNotice] = useState('');
  const [relatedExpanded, setRelatedExpanded] = useState(false);

  // Selectable paragraph-comment scope modal & background rate-limited prefetch tracker for large Qidian exports
  const [reviewScopeModalOpen, setReviewScopeModalOpen] = useState(false);
  const [selectedCommentScope, setSelectedCommentScope] = useState<'cached_only' | 'first_10' | 'first_20' | 'all'>('first_20');
  const [prefetchTask, setPrefetchTask] = useState<BackgroundTask | null>(null);
  const [prefetchBusy, setPrefetchBusy] = useState(false);
  const prefetchAutoDownloadedRef = useRef<string>('');

  // Inline paragraph comments (Qidian 本章说) + right-side slide-over drawer state
  const [showParaComments, setShowParaComments] = useState<boolean>(true);
  const [commentsByChapter, setCommentsByChapter] = useState<Record<number, ChapterCommentsResponse>>({});
  const [commentsLoadingCh, setCommentsLoadingCh] = useState<number | null>(null);
  const [openParaIdx, setOpenParaIdx] = useState<number | null>(null);
  const [drawerSort, setDrawerSort] = useState<'hot' | 'latest'>('hot');
  const [drawerComments, setDrawerComments] = useState<import('../types').ParagraphCommentItem[]>([]);
  const [drawerPage, setDrawerPage] = useState<number>(1);
  const [drawerHasMore, setDrawerHasMore] = useState<boolean>(false);
  const [drawerLoading, setDrawerLoading] = useState<boolean>(false);
  const [drawerLoadingMore, setDrawerLoadingMore] = useState<boolean>(false);

  const [sidebarOpen, setSidebarOpen] = useState(true);
  const [fontSize, setFontSize] = useState<number>(() => {
    try {
      const v = Number(localStorage.getItem('moshu:reader_font_size'));
      return v >= 14 && v <= 22 ? v : 17;
    } catch {
      return 17;
    }
  });
  const [fontFamily, setFontFamily] = useState<'serif' | 'sans'>(() => {
    try {
      const saved = localStorage.getItem('moshu:reader_font_family');
      return saved === 'sans' ? 'sans' : 'serif';
    } catch {
      return 'serif';
    }
  });
  const [paperTheme, setPaperTheme] = useState<PaperTheme>(() => {
    try {
      const saved = localStorage.getItem('moshu:reader_paper');
      if (saved === 'paper' || saved === 'sepia' || saved === 'ink') return saved;
    } catch {}
    return document.documentElement.getAttribute('data-theme') === 'dark' ? 'ink' : 'paper';
  });

  const scrollRef = useRef<HTMLDivElement | null>(null);
  const mountedRef = useRef(true);
  const tocReqSeqRef = useRef(0);
  const chapterReqSeqRef = useRef(0);
  const batchReqSeqRef = useRef(0);
  const chapterMapRef = useRef<Record<number, DeconstructChapter>>({});
  chapterMapRef.current = chapterMap;
  const commentsByChapterRef = useRef<Record<number, ChapterCommentsResponse>>({});
  commentsByChapterRef.current = commentsByChapter;

  useEffect(() => {
    mountedRef.current = true;
    return () => {
      mountedRef.current = false;
    };
  }, []);

  useEffect(() => {
    try {
      localStorage.setItem('moshu:reader_font_size', String(fontSize));
      localStorage.setItem('moshu:reader_font_family', fontFamily);
      localStorage.setItem('moshu:reader_paper', paperTheme);
    } catch {}
  }, [fontSize, fontFamily, paperTheme]);

  const markTocItemCached = (ch: DeconstructChapter) => {
    setTocData((prev) => {
      if (!prev) return prev;
      let changed = false;
      const nextToc = prev.toc.map((item) => {
        if (item.chapter_num === ch.chapter_num) {
          if (!item.cached || item.char_count !== ch.char_count) {
            changed = true;
            return { ...item, cached: true, char_count: ch.char_count };
          }
        }
        return item;
      });
      if (!changed) return prev;
      return {
        ...prev,
        cached_chapters_count: nextToc.filter((x) => x.cached).length,
        toc: nextToc,
      };
    });
  };

  const loadSingleChapter = async (chapterNum: number, forceFetch = false) => {
    if (!forceFetch && chapterMapRef.current[chapterNum]) {
      setError('');
      return;
    }
    const seq = ++chapterReqSeqRef.current;
    setChapterLoadingNum(chapterNum);
    setError('');
    try {
      const res =
        target.kind === 'report'
          ? await trendsApi.getReportSingleChapter(target.id, chapterNum, forceFetch)
          : await trendsApi.getItemSingleChapter(target.id, chapterNum, forceFetch);
      if (!mountedRef.current || chapterReqSeqRef.current !== seq) return;
      setChapterMap((prev) => ({ ...prev, [res.chapter.chapter_num]: res.chapter }));
      if (res.source_mode) setSourceMode(res.source_mode);
      markTocItemCached(res.chapter);
    } catch (err) {
      if (!mountedRef.current || chapterReqSeqRef.current !== seq) return;
      setError((err as Error).message || `拉取第 ${chapterNum} 章失败`);
    } finally {
      if (mountedRef.current && chapterReqSeqRef.current === seq) {
        setChapterLoadingNum(null);
      }
    }
  };

  const loadTocAndInitial = async (forceRefresh = false) => {
    const seq = ++tocReqSeqRef.current;
    setTocLoading(true);
    setTocError('');
    setError('');
    try {
      const tocPromise =
        target.kind === 'report'
          ? trendsApi.getReportToc(target.id, forceRefresh)
          : trendsApi.getItemToc(target.id, forceRefresh);

      // Concurrently hydrate any already-persisted chapters from local DB (0ms, no network fetch)
      const cachedPromise = forceRefresh
        ? Promise.resolve(null)
        : (target.kind === 'report'
            ? trendsApi.getReportChapters(target.id, 500, false, false, false)
            : trendsApi.getItemChapters(target.id, 500, false, false, false)
          ).catch(() => null);

      const [tocRes, cachedRes] = await Promise.all([tocPromise, cachedPromise]);
      if (!mountedRef.current || tocReqSeqRef.current !== seq) return;

      const hydrated: Record<number, DeconstructChapter> = {};
      if (cachedRes?.chapters?.length) {
        const tocByNum = new Map(tocRes.toc.map((t) => [t.chapter_num, t]));
        for (const ch of cachedRes.chapters) {
          const tItem = tocByNum.get(ch.chapter_num);
          // Only hydrate if TOC agrees this slot is cached (skips legacy related-volume offset cache)
          if (!tItem || tItem.cached) {
            hydrated[ch.chapter_num] = ch;
          }
        }
        setChapterMap(hydrated);
      } else if (forceRefresh) {
        setChapterMap({});
      }

      setTocData(tocRes);
      setSourceMode(tocRes.source_mode || cachedRes?.source_mode || '');

      const storyList = tocRes.toc.filter((x) => !x.is_related);
      if (storyList.length === 0 && tocRes.toc.length > 0) {
        setRelatedExpanded(true);
      }
      const firstNum = storyList[0]?.chapter_num ?? tocRes.toc[0]?.chapter_num ?? 1;
      setActiveChapterNum(firstNum);
      setTocLoading(false);

      if (tocRes.toc.length > 0 && !hydrated[firstNum]) {
        void loadSingleChapter(firstNum, forceRefresh);
      }
    } catch (err) {
      if (!mountedRef.current || tocReqSeqRef.current !== seq) return;
      setTocError((err as Error).message || '加载目录失败');
      setTocLoading(false);
    }
  };

  const loadBatchChapters = async (scope: FetchScope, forceFetch: boolean) => {
    const seq = ++batchReqSeqRef.current;
    const isAll = scope === 'all';
    const cnt = isAll ? 0 : scope;
    setBatchLoading(true);
    setError('');
    try {
      if (forceFetch) {
        setChapterMap({});
        const freshToc =
          target.kind === 'report'
            ? await trendsApi.getReportToc(target.id, true)
            : await trendsApi.getItemToc(target.id, true);
        if (!mountedRef.current || batchReqSeqRef.current !== seq) return;
        setTocData(freshToc);
      }

      const res =
        target.kind === 'report'
          ? await trendsApi.getReportChapters(target.id, cnt, true, forceFetch, isAll)
          : await trendsApi.getItemChapters(target.id, cnt, true, forceFetch, isAll);
      if (!mountedRef.current || batchReqSeqRef.current !== seq) return;

      const nextMap: Record<number, DeconstructChapter> = forceFetch ? {} : { ...chapterMapRef.current };
      for (const ch of res.chapters) {
        nextMap[ch.chapter_num] = ch;
      }
      setChapterMap(nextMap);
      if (res.source_mode) setSourceMode(res.source_mode);

      setTocData((prev) => {
        if (!prev) return prev;
        const nextToc = prev.toc.map((item) => {
          const loaded = nextMap[item.chapter_num];
          if (loaded) {
            return { ...item, cached: true, char_count: loaded.char_count };
          }
          return forceFetch ? { ...item, cached: false, char_count: 0 } : item;
        });
        return {
          ...prev,
          source_mode: res.source_mode || prev.source_mode,
          cached_chapters_count: nextToc.filter((x) => x.cached).length,
          toc: nextToc,
        };
      });

      if (!nextMap[activeChapterNum] && res.chapters.length > 0) {
        setActiveChapterNum(res.chapters[0].chapter_num);
      }
      if (isAll) {
        setDownloadNotice(`已完成全部免费章节抓取（共 ${res.chapters.length} 章）`);
        window.setTimeout(() => {
          if (mountedRef.current) setDownloadNotice('');
        }, 4500);
      }
    } catch (err) {
      if (!mountedRef.current || batchReqSeqRef.current !== seq) return;
      setError((err as Error).message || '批量拉取章节失败');
    } finally {
      if (mountedRef.current && batchReqSeqRef.current === seq) {
        setBatchLoading(false);
      }
    }
  };

  useEffect(() => {
    setFetchScope(resolveInitialScope(target.defaultChapters));
    setTocData(null);
    setChapterMap({});
    setCommentsByChapter({});
    setOpenParaIdx(null);
    setDrawerComments([]);
    setRelatedExpanded(false);
    setActiveChapterNum(1);
    void loadTocAndInitial(false);
  }, [target.kind, target.id]);

  useEffect(() => {
    if (scrollRef.current) {
      scrollRef.current.scrollTo({ top: 0, behavior: 'smooth' });
    }
    setOpenParaIdx(null);
    setDrawerComments([]);
  }, [activeChapterNum]);

  const loadChapterComments = async (chNum: number, forceRefresh = false) => {
    if (!forceRefresh && commentsByChapterRef.current[chNum]) return;
    setCommentsLoadingCh(chNum);
    try {
      const res =
        target.kind === 'report'
          ? await trendsApi.getReportChapterComments(target.id, chNum, forceRefresh)
          : await trendsApi.getItemChapterComments(target.id, chNum, forceRefresh);
      if (!mountedRef.current) return;
      setCommentsByChapter((prev) => ({ ...prev, [chNum]: res }));
    } catch {
      // Non-blocking: paragraph comments are an enhancement and must never block reading
    } finally {
      if (mountedRef.current) {
        setCommentsLoadingCh((cur) => (cur === chNum ? null : cur));
      }
    }
  };

  useEffect(() => {
    if (!showParaComments || !chapterMap[activeChapterNum]) return;
    if (commentsByChapterRef.current[activeChapterNum]) return;
    void loadChapterComments(activeChapterNum, false);
  }, [showParaComments, activeChapterNum, Boolean(chapterMap[activeChapterNum]), target.kind, target.id]);

  const fetchParagraphCommentsPage = async (
    chNum: number,
    paraIdx: number,
    segmentId: number,
    page: number,
    sort: 'hot' | 'latest',
    append: boolean,
    forceRefresh = false
  ) => {
    if (append) {
      setDrawerLoadingMore(true);
    } else {
      setDrawerLoading(true);
    }
    try {
      const detailed =
        target.kind === 'report'
          ? await trendsApi.getReportParagraphComments(target.id, chNum, paraIdx, segmentId, page, sort, forceRefresh, 20)
          : await trendsApi.getItemParagraphComments(target.id, chNum, paraIdx, segmentId, page, sort, forceRefresh, 20);
      if (!mountedRef.current) return;
      const incoming = detailed.top_comments || [];
      setDrawerPage(page);
      setDrawerHasMore(Boolean(detailed.has_more));
      setDrawerComments((prev) => {
        if (!append) return incoming;
        const seen = new Set(prev.map((x) => x.id));
        return [...prev, ...incoming.filter((x) => !seen.has(x.id))];
      });
      if (sort === 'hot' && page === 1 && incoming.length > 0) {
        setCommentsByChapter((prev) => {
          const cur = prev[chNum];
          if (!cur) return prev;
          const nextParas = cur.paragraphs.map((p) =>
            p.para_index === paraIdx
              ? { ...p, comment_count: Math.max(p.comment_count, detailed.comment_count || 0), sentiment: detailed.sentiment || p.sentiment, top_comments: incoming }
              : p
          );
          return { ...prev, [chNum]: { ...cur, paragraphs: nextParas } };
        });
      }
    } catch {
      // ignore transient paragraph error
    } finally {
      if (mountedRef.current) {
        setDrawerLoading(false);
        setDrawerLoadingMore(false);
      }
    }
  };

  const handleOpenParaDrawer = (chNum: number, paraIdx: number, meta: ChapterParagraphCommentsItem) => {
    if (openParaIdx === paraIdx) {
      setOpenParaIdx(null);
      return;
    }
    setOpenParaIdx(paraIdx);
    setDrawerSort('hot');
    setDrawerPage(1);
    const preloaded = meta.top_comments || [];
    setDrawerComments(preloaded);
    setDrawerHasMore((meta.comment_count || 0) > preloaded.length);
    if (preloaded.length < Math.min(20, Math.max(1, meta.comment_count || 0))) {
      void fetchParagraphCommentsPage(chNum, paraIdx, meta.segment_id || 0, 1, 'hot', false, false);
    }
  };

  const currentChapterComments = commentsByChapter[activeChapterNum] || null;
  const paraCommentMap = useMemo(() => {
    const map = new Map<number, ChapterParagraphCommentsItem>();
    for (const p of currentChapterComments?.paragraphs || []) {
      map.set(p.para_index, p);
    }
    return map;
  }, [currentChapterComments]);
  const chapterEndComments = paraCommentMap.get(-1) || null;
  const commentedParaList = useMemo(() => {
    return (currentChapterComments?.paragraphs || [])
      .filter((p) => (p.comment_count || 0) > 0)
      .slice()
      .sort((a, b) => (b.comment_count || 0) - (a.comment_count || 0));
  }, [currentChapterComments]);

  const tocItems: TocChapterItem[] = useMemo(() => {
    if (tocData && tocData.toc.length > 0) return tocData.toc;
    return Object.values(chapterMap)
      .sort((a, b) => a.chapter_num - b.chapter_num)
      .map((ch) => ({
        chapter_num: ch.chapter_num,
        title: ch.title,
        volume: '',
        is_related: false,
        cached: true,
        char_count: ch.char_count,
      }));
  }, [tocData, chapterMap]);

  const storyToc = useMemo(() => tocItems.filter((x) => !x.is_related), [tocItems]);
  const relatedToc = useMemo(() => tocItems.filter((x) => x.is_related), [tocItems]);

  const storyVolumeGroups = useMemo(() => {
    const groups: { name: string; items: TocChapterItem[] }[] = [];
    for (const item of storyToc) {
      const vname = (item.volume || '').trim();
      const last = groups[groups.length - 1];
      if (last && last.name === vname) {
        last.items.push(item);
      } else {
        groups.push({ name: vname, items: [item] });
      }
    }
    return groups;
  }, [storyToc]);

  const hasDistinctStoryVolumes = useMemo(
    () => storyVolumeGroups.some((g) => g.name.length > 0),
    [storyVolumeGroups]
  );

  const navList = useMemo(() => {
    const activeIsRelated = relatedToc.some((x) => x.chapter_num === activeChapterNum);
    return relatedExpanded || activeIsRelated || storyToc.length === 0 ? [...storyToc, ...relatedToc] : storyToc;
  }, [storyToc, relatedToc, relatedExpanded, activeChapterNum]);

  const activeNavIdx = useMemo(
    () => navList.findIndex((x) => x.chapter_num === activeChapterNum),
    [navList, activeChapterNum]
  );
  const currentTocItem = useMemo(
    () => tocItems.find((x) => x.chapter_num === activeChapterNum) || null,
    [tocItems, activeChapterNum]
  );
  const current = chapterMap[activeChapterNum] || null;

  const cachedChaptersList = useMemo(
    () => Object.values(chapterMap).sort((a, b) => a.chapter_num - b.chapter_num),
    [chapterMap]
  );
  const totalCachedChars = useMemo(
    () => cachedChaptersList.reduce((acc, c) => acc + (c.char_count || 0), 0),
    [cachedChaptersList]
  );
  const totalFreeCount = tocData?.total_free_chapters || storyToc.length || tocItems.length;
  const cachedCount = useMemo(() => {
    if (tocItems.length === 0) return cachedChaptersList.length;
    return tocItems.filter((x) => Boolean(chapterMap[x.chapter_num] || x.cached)).length;
  }, [tocItems, chapterMap, cachedChaptersList.length]);

  const resolvedUrl = tocData?.book_url || target.bookUrl || '';
  const resolvedTitle = tocData?.title || target.title;
  const resolvedAuthor = tocData?.author || target.author || '未知作者';
  const resolvedCategory = tocData?.category || target.category || '';
  const resolvedStats = tocData?.stats_text || target.statsText || '';
  const metaPills = useMemo(() => parseCleanMetaPills(resolvedStats), [resolvedStats]);
  const badge = confidenceBadge(sourceMode || tocData?.source_mode);

  const paragraphs = useMemo(() => {
    if (!current?.content) return [];
    return current.content
      .split(/\n+/)
      .map((line) => line.trim())
      .filter(Boolean);
  }, [current?.content]);

  const handleSelectChapter = (chNum: number) => {
    setActiveChapterNum(chNum);
    if (!chapterMapRef.current[chNum]) {
      void loadSingleChapter(chNum, false);
    } else {
      setError('');
    }
  };

  const executeDirectDownload = async (fmt: 'txt' | 'md', includeReviews = false, skipPrefetch = false) => {
    if (downloadingFmt) return;
    const modeKey = fmt === 'txt' && includeReviews ? 'txt_reviews' : fmt;
    setDownloadingFmt(modeKey);
    setDownloadNotice('');
    setError('');
    try {
      const isAll = fetchScope === 'all';
      const countToExport = isAll ? 0 : fetchScope;
      const url =
        target.kind === 'report'
          ? trendsApi.getReportChaptersDownloadUrl(target.id, fmt, countToExport, isAll, includeReviews, skipPrefetch)
          : trendsApi.getItemChaptersDownloadUrl(target.id, fmt, countToExport, isAll, includeReviews, skipPrefetch);
      const safeTitle = resolvedTitle.replace(/[\\/:*?"<>|]+/g, '_').trim() || 'novel';
      const safeAuthor = resolvedAuthor.replace(/[\\/:*?"<>|]+/g, '_').trim() || '未知作者';
      const chapterNumExport = isAll ? (totalFreeCount || cachedCount || 1) : fetchScope;
      const reviewTag = includeReviews ? '-含书评' : '';
      const res = await downloadTextFromApi(url, `${safeTitle}-${safeAuthor}-${chapterNumExport}章${reviewTag}.${fmt}`);
      if (res.cancelled) return;
      if (res.ok) {
        setDownloadNotice(res.path ? `已保存至：${res.path}` : `已导出 ${res.filename}`);
        window.setTimeout(() => {
          if (mountedRef.current) setDownloadNotice('');
        }, 4500);
      }
    } catch (err) {
      setError(`下载失败：${(err as Error).message}`);
    } finally {
      if (mountedRef.current) setDownloadingFmt(null);
    }
  };

  const isQidianBook = useMemo(
    () => (tocData?.platform || '').toLowerCase() === 'qidian' || resolvedUrl.toLowerCase().includes('qidian.com'),
    [tocData?.platform, resolvedUrl]
  );

  const exportChapterEstimate = fetchScope === 'all' ? (totalFreeCount || cachedCount || 1) : fetchScope;

  const handleDownload = async (fmt: 'txt' | 'md', includeReviews = false) => {
    if (downloadingFmt || prefetchBusy) return;
    // For Qidian exports > 5 chapters with reviews, let user pick comment prefetch scope
    if (includeReviews && isQidianBook && exportChapterEstimate > 5) {
      setSelectedCommentScope(exportChapterEstimate <= 20 ? 'all' : 'first_20');
      setReviewScopeModalOpen(true);
      return;
    }
    await executeDirectDownload(fmt, includeReviews, false);
  };

  const handleConfirmReviewExportScope = async () => {
    setReviewScopeModalOpen(false);
    if (selectedCommentScope === 'cached_only') {
      await executeDirectDownload('txt', true, true);
      return;
    }
    setPrefetchBusy(true);
    setError('');
    setDownloadNotice('');
    try {
      const isAll = fetchScope === 'all';
      const countToExport = isAll ? 0 : fetchScope;
      const payload = {
        format: 'txt' as const,
        chapter_count: countToExport,
        all_free: isAll,
        comment_scope: selectedCommentScope,
        top_hot_paras: 3,
      };
      const started =
        target.kind === 'report'
          ? await trendsApi.startReportCommentsPrefetch(target.id, payload)
          : await trendsApi.startItemCommentsPrefetch(target.id, payload);
      if (!mountedRef.current) return;
      prefetchAutoDownloadedRef.current = '';
      setPrefetchTask({
        id: started.task_id,
        task_type: 'export_comments_prefetch',
        title: started.title,
        status: 'running',
        progress: 4,
        detail: '已提交后台限流补拉段评任务，请稍候...',
        result_json: '',
        error_msg: '',
        created_at: '',
        updated_at: '',
      });
    } catch (err) {
      setError(`启动段评补拉失败：${(err as Error).message}`);
    } finally {
      if (mountedRef.current) setPrefetchBusy(false);
    }
  };

  useEffect(() => {
    if (!prefetchTask || (prefetchTask.status !== 'running' && prefetchTask.status !== 'queued')) return;
    const tid = prefetchTask.id;
    let active = true;
    const poll = async () => {
      try {
        const list = await tasksApi.list('all', 40);
        if (!active || !mountedRef.current) return;
        const rawFound = list.find((t) => t.id === tid);
        if (!rawFound) return;
        let found = rawFound;
        if (rawFound.status === 'done' && !rawFound.result && (rawFound as { has_result?: boolean }).has_result) {
          try {
            found = await tasksApi.get(rawFound.id);
          } catch {}
        }
        setPrefetchTask(found);
        if (found.status === 'done' && prefetchAutoDownloadedRef.current !== tid) {
          prefetchAutoDownloadedRef.current = tid;
          const taskRes = found.result;
          const dlUrl = typeof taskRes?.download_url === 'string' ? taskRes.download_url : '';
          const fname = typeof taskRes?.filename === 'string' ? taskRes.filename : `${resolvedTitle}-含书评.txt`;
          if (dlUrl) {
            setDownloadNotice('段评补拉完成，正在触发文件下载...');
            void downloadTextFromApi(dlUrl, fname).then((res) => {
              if (!mountedRef.current) return;
              if (res.ok) {
                setDownloadNotice(res.path ? `已保存至：${res.path}` : `已导出 ${res.filename}`);
              }
            });
          }
        }
      } catch {
        // ignore transient poll error
      }
    };
    const timer = window.setInterval(() => {
      void poll();
    }, 1500);
    return () => {
      active = false;
      window.clearInterval(timer);
    };
  }, [prefetchTask?.id, prefetchTask?.status, resolvedTitle]);

  const paperStyles: Record<PaperTheme, { outer: string; card: string; title: string; body: string; sub: string; divider: string }> = {
    paper: {
      outer: 'bg-[#F5F5F2]',
      card: 'bg-[#FFFFFF] border-[#E8E8E4] shadow-[0_2px_20px_rgba(20,20,19,0.04)]',
      title: 'text-[#141413]',
      body: 'text-[#262624]',
      sub: 'text-[#737370]',
      divider: 'border-[#EAEAE6]',
    },
    sepia: {
      outer: 'bg-[#EFE9DC]',
      card: 'bg-[#F8F4EA] border-[#E4DBC8] shadow-[0_2px_20px_rgba(68,52,24,0.06)]',
      title: 'text-[#2B2216]',
      body: 'text-[#3A2F21]',
      sub: 'text-[#7E6E58]',
      divider: 'border-[#E6DEC9]',
    },
    ink: {
      outer: 'bg-[#0C0C0D]',
      card: 'bg-[#141416] border-[#25252A] shadow-[0_4px_28px_rgba(0,0,0,0.45)]',
      title: 'text-[#F4F4F5]',
      body: 'text-[#D4D4D8]',
      sub: 'text-[#8B8B94]',
      divider: 'border-[#25252A]',
    },
  };
  const ps = paperStyles[paperTheme];

  const displayChapterTitle = (ch: { chapter_num: number; title: string; is_related?: boolean }) =>
    ch.is_related || ch.title.startsWith('第') ? ch.title : `第${ch.chapter_num}章 ${ch.title}`;

  const renderTocRow = (item: TocChapterItem) => {
    const active = item.chapter_num === activeChapterNum;
    const loadedCh = chapterMap[item.chapter_num];
    const isRowLoading = chapterLoadingNum === item.chapter_num;
    const isCached = Boolean(loadedCh || item.cached);
    const charCnt = loadedCh?.char_count || item.char_count || 0;
    const ssrWords = item.word_count || 0;
    return (
      <button
        key={item.chapter_num}
        type="button"
        title={item.publish_time ? `发布时间：${item.publish_time}` : undefined}
        onClick={() => handleSelectChapter(item.chapter_num)}
        className={`w-full text-left rounded-lg px-2.5 py-2 text-xs transition cursor-pointer flex items-center justify-between gap-2 ${
          active
            ? 'bg-slate-100 text-slate-950 font-semibold shadow-xs'
            : 'text-slate-300 hover:bg-slate-950 hover:text-slate-100'
        }`}
      >
        <span className="truncate">{displayChapterTitle(item)}</span>
        <span
          className={`text-[10px] tabular-nums shrink-0 ${
            active ? 'text-slate-700' : isCached ? 'text-slate-500' : 'text-slate-600'
          }`}
        >
          {isRowLoading ? (
            <Loader2 className="w-3 h-3 animate-spin" />
          ) : isCached && charCnt > 0 ? (
            `${charCnt}字`
          ) : isCached ? (
            '已缓存'
          ) : ssrWords > 0 ? (
            `${ssrWords}字`
          ) : (
            '在线'
          )}
        </span>
      </button>
    );
  };

  const canGoPrev = activeNavIdx > 0;
  const canGoNext = activeNavIdx >= 0 && activeNavIdx < navList.length - 1;

  return (
    <ModalShell
      onClose={onClose}
      maxWidthClass="max-w-6xl"
      heightClass="h-[90vh]"
      zIndexClass="z-[55]"
      title={
        <div className="flex items-center gap-1.5 flex-wrap min-w-0">
          <BookOpen className="w-4 h-4 text-slate-400 shrink-0" />
          {onOpenBookDetail ? (
            <button
              type="button"
              onClick={onOpenBookDetail}
              title="点击查看书籍数据详情卡片"
              className="truncate text-left hover:underline underline-offset-4 text-slate-100 cursor-pointer"
            >
              《{resolvedTitle}》
            </button>
          ) : (
            <span className="truncate text-slate-100">《{resolvedTitle}》</span>
          )}
          {resolvedUrl && (
            <a
              href={resolvedUrl}
              target="_blank"
              rel="noreferrer"
              title="跳转原书网址"
              className="inline-flex items-center justify-center rounded p-1 text-slate-400 hover:text-slate-100 hover:bg-slate-800/70 transition shrink-0"
            >
              <ExternalLink className="w-3.5 h-3.5" />
            </a>
          )}
          {(sourceMode || tocData?.source_mode) && (
            <span className={`rounded-md border px-2 py-0.5 text-[10px] font-normal ${badge.cls}`}>
              {badge.label}
            </span>
          )}
        </div>
      }
      subtitle={
        <div className="flex items-center gap-1.5 flex-wrap pt-0.5">
          <span className="text-slate-300 font-medium">{resolvedAuthor}</span>
          {resolvedCategory && (
            <span className="rounded border border-slate-800 bg-slate-950 px-1.5 py-0.2 text-[10px] text-slate-300">
              {resolvedCategory}
            </span>
          )}
          {metaPills.map((pill) => (
            <span
              key={pill}
              className="rounded border border-slate-800 bg-slate-950 px-1.5 py-0.2 text-[10px] text-slate-400 tabular-nums"
            >
              {pill}
            </span>
          ))}
          {totalFreeCount > 0 && (
            <span className="text-[11px] text-slate-400 tabular-nums ml-1">
              免费正文 {totalFreeCount} 章 · 已缓存 {cachedCount} 章
              {totalCachedChars > 0 ? ` (${(totalCachedChars / 10000).toFixed(2)} 万字)` : ''}
            </span>
          )}
          {downloadNotice && (
            <span className="text-[11px] text-emerald-500 font-medium ml-1">{downloadNotice}</span>
          )}
        </div>
      }
      headerActions={
        <div className="flex flex-wrap items-center gap-1.5">
          <div className="inline-flex flex-wrap items-center gap-0.5 rounded-lg border border-slate-800 bg-slate-950 p-0.5 text-[11px]">
            {([3, 10, 20, 30] as const).map((n) => (
              <button
                key={n}
                type="button"
                disabled={batchLoading}
                onClick={() => {
                  setFetchScope(n);
                  void loadBatchChapters(n, false);
                }}
                className={`rounded-md px-2 py-0.5 tabular-nums transition cursor-pointer ${
                  fetchScope === n
                    ? 'bg-slate-100 text-slate-950 font-semibold'
                    : 'text-slate-400 hover:text-slate-100'
                }`}
              >
                前{n}章
              </button>
            ))}
            <button
              type="button"
              disabled={batchLoading}
              onClick={() => {
                setFetchScope('all');
                void loadBatchChapters('all', false);
              }}
              title="批量拉取并缓存本书全部公开免费正文卷章节"
              className={`rounded-md px-2 py-0.5 tabular-nums transition cursor-pointer ${
                fetchScope === 'all'
                  ? 'bg-slate-100 text-slate-950 font-semibold'
                  : 'text-slate-400 hover:text-slate-100'
              }`}
            >
              全部免费{totalFreeCount > 0 ? `(${totalFreeCount})` : ''}
            </button>
            <button
              type="button"
              disabled={batchLoading || tocLoading}
              onClick={() => void loadBatchChapters(fetchScope, true)}
              title="清空旧缓存并重新在线抓取目录与正文"
              className="inline-flex items-center gap-1 rounded-md px-2 py-0.5 text-slate-300 hover:text-slate-100 disabled:opacity-40 cursor-pointer"
            >
              {batchLoading ? <Loader2 className="w-3 h-3 animate-spin" /> : <RefreshCw className="w-3 h-3" />}
              重抓
            </button>
          </div>

          {(tocItems.length > 0 || cachedChaptersList.length > 0) && (
            <>
              <button
                type="button"
                disabled={downloadingFmt !== null}
                onClick={() => void handleDownload('txt', false)}
                className="inline-flex items-center gap-1 rounded-lg bg-slate-100 px-2.5 py-1 text-xs font-semibold text-slate-950 hover:opacity-90 disabled:opacity-50 transition cursor-pointer"
              >
                {downloadingFmt === 'txt' ? (
                  <Loader2 className="w-3.5 h-3.5 animate-spin" />
                ) : (
                  <Download className="w-3.5 h-3.5" />
                )}
                {fetchScope === 'all' ? '下载全部 TXT' : '下载 TXT'}
              </button>
              <button
                type="button"
                disabled={downloadingFmt !== null}
                onClick={() => void handleDownload('txt', true)}
                title="下载小说正文并附带全书热评/差评与高热段评（适合离线精读或 AI 深度分析）"
                className="inline-flex items-center gap-1 rounded-lg border border-slate-700 bg-slate-950 px-2.5 py-1 text-xs text-slate-100 hover:border-slate-500 disabled:opacity-50 transition cursor-pointer"
              >
                {downloadingFmt === 'txt_reviews' ? (
                  <Loader2 className="w-3.5 h-3.5 animate-spin" />
                ) : (
                  <MessageSquareText className="w-3.5 h-3.5" />
                )}
                TXT+书评
              </button>
              <button
                type="button"
                disabled={downloadingFmt !== null}
                onClick={() => void handleDownload('md', false)}
                className="inline-flex items-center gap-1 rounded-lg border border-slate-800 bg-slate-950 px-2.5 py-1 text-xs text-slate-200 hover:border-slate-700 disabled:opacity-50 transition cursor-pointer"
              >
                {downloadingFmt === 'md' ? (
                  <Loader2 className="w-3.5 h-3.5 animate-spin" />
                ) : (
                  <Download className="w-3.5 h-3.5" />
                )}
                MD
              </button>
            </>
          )}
        </div>
      }
      bodyClassName="flex-1 min-h-0 flex flex-col overflow-hidden p-0"
    >
      {prefetchTask && (
        <div className="shrink-0 border-b border-slate-800 bg-slate-900/95 px-4 py-2 flex flex-wrap items-center justify-between gap-2 text-xs">
          <div className="flex items-center gap-2 min-w-0 flex-1">
            {(prefetchTask.status === 'running' || prefetchTask.status === 'queued') ? (
              <Loader2 className="w-3.5 h-3.5 text-amber-400 animate-spin shrink-0" />
            ) : (
              <Check className="w-3.5 h-3.5 text-emerald-400 shrink-0" />
            )}
            <div className="min-w-0 flex-1 space-y-1">
              <div className="text-slate-200 truncate">
                {prefetchTask.detail || prefetchTask.title}
              </div>
              {(prefetchTask.status === 'running' || prefetchTask.status === 'queued') && (
                <div className="w-full max-w-md h-1.5 rounded-full bg-slate-800 overflow-hidden">
                  <div
                    className="h-full bg-amber-400 transition-all duration-300"
                    style={{ width: `${Math.max(4, Math.min(100, prefetchTask.progress || 0))}%` }}
                  />
                </div>
              )}
            </div>
          </div>
          <div className="flex items-center gap-1.5 shrink-0">
            {(prefetchTask.status === 'running' || prefetchTask.status === 'queued') ? (
              <button
                type="button"
                onClick={async () => {
                  await tasksApi.cancel(prefetchTask.id);
                  setPrefetchTask((prev) => (prev ? { ...prev, status: 'cancelled' } : null));
                  await executeDirectDownload('txt', true, true);
                }}
                className="rounded-lg border border-amber-500/40 bg-amber-500/10 px-2.5 py-1 text-[11px] text-amber-300 hover:bg-amber-500/20 cursor-pointer"
              >
                停止并导出已有段评
              </button>
            ) : (
              <>
                {typeof prefetchTask.result?.download_url === 'string' && Boolean(prefetchTask.result?.download_url) && (
                  <button
                    type="button"
                    onClick={() => {
                      const taskRes = prefetchTask.result;
                      const dlUrl = String(taskRes?.download_url || '');
                      const fname = String(taskRes?.filename || `${resolvedTitle}-含书评.txt`);
                      void downloadTextFromApi(dlUrl, fname);
                    }}
                    className="inline-flex items-center gap-1 rounded-lg bg-emerald-500 px-2.5 py-1 text-[11px] font-semibold text-slate-950 hover:opacity-90 cursor-pointer"
                  >
                    <Download className="w-3 h-3" />
                    立即下载文件
                  </button>
                )}
                <button
                  type="button"
                  onClick={() => setPrefetchTask(null)}
                  className="rounded p-1 text-slate-400 hover:text-slate-100 cursor-pointer"
                >
                  <X className="w-3.5 h-3.5" />
                </button>
              </>
            )}
          </div>
        </div>
      )}

      {reviewScopeModalOpen && (
        <div
          className="fixed inset-0 z-[70] bg-black/50 backdrop-blur-[1px] flex items-center justify-center p-4"
          onClick={() => setReviewScopeModalOpen(false)}
        >
          <div
            onClick={(e) => e.stopPropagation()}
            className="w-full max-w-md rounded-xl border border-slate-700 bg-slate-900 p-4 space-y-3 shadow-2xl text-xs"
          >
            <div className="flex items-center justify-between gap-2">
              <div className="font-semibold text-sm text-slate-100">选择「TXT+书评」段评拉取范围</div>
              <button
                type="button"
                onClick={() => setReviewScopeModalOpen(false)}
                className="text-slate-400 hover:text-slate-100 cursor-pointer"
              >
                <X className="w-4 h-4" />
              </button>
            </div>
            <p className="text-[11px] text-slate-400 leading-relaxed">
              本次共导出 <span className="text-slate-200 font-semibold">{exportChapterEstimate} 章</span>。起点段评需按章拉取，后台限流补拉会实时缓存到 SQLite（下次导出秒下，期间可继续其他操作）。
            </p>
            <div className="space-y-1.5">
              {(
                [
                  {
                    id: 'cached_only' as const,
                    title: '仅含书头书评 + 已缓存段评（立即下载）',
                    desc: '不等待在线补拉，预计 < 2 秒完成导出',
                  },
                  {
                    id: 'first_10' as const,
                    title: '补齐前 10 章热门段评后下载',
                    desc: '每章抓 Top 3 热点段评，首次预计 15–25 秒',
                  },
                  ...(exportChapterEstimate > 15
                    ? [
                        {
                          id: 'first_20' as const,
                          title: '补齐前 20 章热门段评后下载（推荐）',
                          desc: '覆盖开篇黄金节奏与核心口碑，首次预计 35–50 秒',
                        },
                      ]
                    : []),
                  {
                    id: 'all' as const,
                    title: `补齐全部 ${exportChapterEstimate} 章热门段评后下载`,
                    desc: `后台安全限流逐章抓取，首次预计约 ${Math.max(1, Math.ceil((exportChapterEstimate * 1.4) / 60))} 分钟，可随时停止并导出已有段评`,
                  },
                ]
              ).map((opt) => (
                <label
                  key={opt.id}
                  className={`flex items-start gap-2.5 rounded-lg border p-2.5 cursor-pointer transition ${
                    selectedCommentScope === opt.id
                      ? 'border-slate-300 bg-slate-800/80'
                      : 'border-slate-800 bg-slate-950/60 hover:border-slate-700'
                  }`}
                >
                  <input
                    type="radio"
                    name="comment_scope"
                    checked={selectedCommentScope === opt.id}
                    onChange={() => setSelectedCommentScope(opt.id)}
                    className="mt-0.5 accent-slate-100"
                  />
                  <div className="space-y-0.5">
                    <div className="font-medium text-slate-100">{opt.title}</div>
                    <div className="text-[11px] text-slate-400">{opt.desc}</div>
                  </div>
                </label>
              ))}
            </div>
            <div className="flex items-center justify-end gap-2 pt-1">
              <button
                type="button"
                onClick={() => setReviewScopeModalOpen(false)}
                className="rounded-lg border border-slate-700 px-3 py-1.5 text-slate-300 hover:text-slate-100 cursor-pointer"
              >
                取消
              </button>
              <button
                type="button"
                onClick={() => void handleConfirmReviewExportScope()}
                className="rounded-lg bg-slate-100 px-3.5 py-1.5 font-semibold text-slate-950 hover:opacity-90 cursor-pointer"
              >
                {selectedCommentScope === 'cached_only' ? '立即下载' : '开始后台补拉并导出'}
              </button>
            </div>
          </div>
        </div>
      )}

      <div className="flex-1 min-h-0 flex flex-col md:flex-row overflow-hidden">
        {sidebarOpen && (
          <aside className="w-full md:w-72 max-h-48 md:max-h-none border-b md:border-b-0 md:border-r border-slate-800 bg-slate-900/70 overflow-y-auto shrink-0 p-2.5 space-y-1.5">
            <div className="px-2 pb-1 flex items-center justify-between text-[11px] text-slate-500">
              <span>
                目录（正文 {storyToc.length} 章{relatedToc.length > 0 ? ` + 相关 ${relatedToc.length}` : ''}）
              </span>
              {(tocLoading || batchLoading) && <Loader2 className="w-3 h-3 animate-spin text-slate-400" />}
            </div>

            {tocData?.toc_pacing && (tocData.toc_pacing.free_total_words > 0 || tocData.toc_pacing.cadence_label) && (
              <div className="mx-1 mb-1.5 rounded-lg border border-slate-800 bg-slate-950/80 px-2.5 py-2 space-y-1 text-[10px] tabular-nums">
                <div className="flex items-center justify-between gap-1.5">
                  <span className="text-slate-400 font-medium">TOC 节奏画像</span>
                  {tocData.toc_pacing.cadence_label && (
                    <span className="rounded border border-[#fa6725]/35 bg-[#fa6725]/10 px-1.5 py-0.2 text-[#fa6725] font-semibold">
                      {tocData.toc_pacing.cadence_label}
                    </span>
                  )}
                </div>
                <div className="flex flex-wrap items-center gap-x-2 gap-y-0.5 text-slate-400">
                  {tocData.toc_pacing.free_total_words > 0 && (
                    <span>免费体量 {(tocData.toc_pacing.free_total_words / 10000).toFixed(1)}万字</span>
                  )}
                  {tocData.toc_pacing.avg_chapter_words > 0 && (
                    <span>章均 {tocData.toc_pacing.avg_chapter_words}字</span>
                  )}
                  {tocData.toc_pacing.golden3_avg_words > 0 && (
                    <span>前三章均 {tocData.toc_pacing.golden3_avg_words}字</span>
                  )}
                  {tocData.toc_pacing.avg_daily_chapters > 0 && (
                    <span>日均 {tocData.toc_pacing.avg_daily_chapters}章</span>
                  )}
                </div>
              </div>
            )}

            {tocLoading && tocItems.length === 0 ? (
              <div className="py-8 flex flex-col items-center justify-center gap-2 text-[11px] text-slate-400">
                <Loader2 className="w-4 h-4 animate-spin text-slate-300" />
                <span>正在加载免费章节目录...</span>
              </div>
            ) : tocError && tocItems.length === 0 ? (
              <div className="p-3 rounded-lg border border-rose-500/25 bg-rose-500/10 text-[11px] text-rose-400 space-y-2">
                <div>{tocError}</div>
                <button
                  type="button"
                  onClick={() => void loadTocAndInitial(true)}
                  className="rounded bg-slate-100 px-2 py-1 text-[11px] font-semibold text-slate-950 cursor-pointer"
                >
                  重试目录
                </button>
              </div>
            ) : tocItems.length === 0 ? (
              <div className="py-8 px-3 text-center text-[11px] text-slate-500">
                暂未解析出免费目录
              </div>
            ) : (
              <>
                {hasDistinctStoryVolumes
                  ? storyVolumeGroups.map((grp, gIdx) => (
                      <div key={`${grp.name}-${gIdx}`} className="space-y-0.5">
                        {grp.name && (
                          <div className="px-2 pt-1.5 pb-1 text-[10px] font-semibold text-slate-400 flex items-center justify-between">
                            <span className="truncate">{grp.name}</span>
                            <span className="tabular-nums text-slate-500 shrink-0">{grp.items.length}章</span>
                          </div>
                        )}
                        {grp.items.map(renderTocRow)}
                      </div>
                    ))
                  : storyToc.map(renderTocRow)}

                {relatedToc.length > 0 && (
                  <div className="pt-2 mt-2 border-t border-slate-800/80 space-y-1">
                    <button
                      type="button"
                      onClick={() => setRelatedExpanded((v) => !v)}
                      className="w-full flex items-center justify-between rounded-md px-2 py-1.5 text-[11px] text-slate-400 hover:text-slate-100 hover:bg-slate-950/60 transition cursor-pointer"
                    >
                      <span className="inline-flex items-center gap-1">
                        {relatedExpanded ? (
                          <ChevronDown className="w-3.5 h-3.5" />
                        ) : (
                          <ChevronRight className="w-3.5 h-3.5" />
                        )}
                        作品相关 / 感言公告
                      </span>
                      <span className="text-[10px] tabular-nums text-slate-500">{relatedToc.length} 章</span>
                    </button>
                    {relatedExpanded && <div className="space-y-0.5 pl-1">{relatedToc.map(renderTocRow)}</div>}
                  </div>
                )}
              </>
            )}
          </aside>
        )}

        <div className={`flex-1 min-w-0 flex flex-col overflow-hidden ${ps.outer} transition-colors duration-200`}>
          <div className="relative z-20 px-4 py-2 border-b border-slate-800 bg-slate-900/95 backdrop-blur-xs flex flex-wrap items-center justify-between gap-2 shrink-0 text-xs">
            <div className="flex items-center gap-2 min-w-0">
              <button
                type="button"
                onClick={() => setSidebarOpen((v) => !v)}
                title={sidebarOpen ? '收起章节目录' : '展开章节目录'}
                className="rounded-md border border-slate-800 bg-slate-950 p-1 text-slate-300 hover:text-slate-100 cursor-pointer shrink-0"
              >
                {sidebarOpen ? <PanelLeftClose className="w-3.5 h-3.5" /> : <PanelLeftOpen className="w-3.5 h-3.5" />}
              </button>
              <span className="font-semibold text-slate-100 truncate">
                {current
                  ? displayChapterTitle(current)
                  : currentTocItem
                    ? displayChapterTitle(currentTocItem)
                    : '章节正文'}
              </span>
              {current && (
                <span className="text-[11px] text-slate-500 tabular-nums shrink-0">{current.char_count} 字</span>
              )}
              {batchLoading && (
                <span className="inline-flex items-center gap-1 rounded border border-slate-800 bg-slate-950 px-2 py-0.5 text-[10px] text-slate-300 shrink-0">
                  <Loader2 className="w-2.5 h-2.5 animate-spin" />
                  {fetchScope === 'all' ? '正在批量抓取全部免费章节...' : `正在批量抓取前 ${fetchScope} 章...`}
                </span>
              )}
            </div>

            <div className="flex items-center gap-2 flex-wrap shrink-0">
              <div className="inline-flex items-center gap-1 rounded-md border border-slate-800 bg-slate-950 p-0.5 text-[10px]">
                {(
                  [
                    ['paper', '素纸'],
                    ['sepia', '宣纸'],
                    ['ink', '墨夜'],
                  ] as const
                ).map(([k, lbl]) => (
                  <button
                    key={k}
                    type="button"
                    onClick={() => setPaperTheme(k)}
                    className={`rounded px-2 py-0.5 transition cursor-pointer ${
                      paperTheme === k
                        ? 'bg-slate-100 text-slate-950 font-semibold'
                        : 'text-slate-400 hover:text-slate-100'
                    }`}
                  >
                    {lbl}
                  </button>
                ))}
              </div>

              <div className="inline-flex items-center gap-0.5 rounded-md border border-slate-800 bg-slate-950 p-0.5 text-[10px]">
                <button
                  type="button"
                  onClick={() => setFontFamily((f) => (f === 'serif' ? 'sans' : 'serif'))}
                  className="rounded px-1.5 py-0.5 text-slate-300 hover:text-slate-100 cursor-pointer"
                  title="切换书卷宋体 / 现代黑体"
                >
                  {fontFamily === 'serif' ? '宋体' : '黑体'}
                </button>
                <span className="text-slate-800">|</span>
                <button
                  type="button"
                  onClick={() => setFontSize((s) => Math.max(14, s - 1))}
                  className="rounded px-1.5 py-0.5 text-slate-300 hover:text-slate-100 cursor-pointer"
                  title="缩小字号"
                >
                  A-
                </button>
                <span className="px-1 text-slate-500 tabular-nums">{fontSize}</span>
                <button
                  type="button"
                  onClick={() => setFontSize((s) => Math.min(22, s + 1))}
                  className="rounded px-1.5 py-0.5 text-slate-300 hover:text-slate-100 cursor-pointer"
                  title="放大字号"
                >
                  A+
                </button>
              </div>

              {current && (
                <>
                  <button
                    type="button"
                    onClick={() => {
                      if (!showParaComments) {
                        setShowParaComments(true);
                        if (!commentsByChapter[activeChapterNum]) {
                          void loadChapterComments(activeChapterNum, false);
                        } else if (commentedParaList.length > 0) {
                          const top = commentedParaList[0];
                          handleOpenParaDrawer(activeChapterNum, top.para_index, top);
                        }
                        return;
                      }
                      if (openParaIdx === null && commentedParaList.length > 0) {
                        const top = commentedParaList[0];
                        handleOpenParaDrawer(activeChapterNum, top.para_index, top);
                        return;
                      }
                      setOpenParaIdx(null);
                      setShowParaComments(false);
                    }}
                    title="显示/打开起点段落「本章说」热评与章评（点击直达最热评论）"
                    className={`inline-flex items-center gap-1 rounded-md border px-2 py-1 text-[11px] transition cursor-pointer ${
                      showParaComments
                        ? 'border-sky-500/40 bg-sky-500/15 text-sky-300'
                        : 'border-slate-800 bg-slate-950 text-slate-400 hover:text-slate-100'
                    }`}
                  >
                    {commentsLoadingCh === activeChapterNum ? (
                      <Loader2 className="w-3 h-3 animate-spin" />
                    ) : (
                      <MessageSquareText className="w-3 h-3" />
                    )}
                    <span>
                      段评
                      {currentChapterComments && currentChapterComments.total_comments > 0
                        ? ` (${currentChapterComments.total_comments})`
                        : ''}
                    </span>
                  </button>
                  <button
                    type="button"
                    onClick={() => {
                      navigator.clipboard.writeText(current.content);
                      setCopied(true);
                      setTimeout(() => setCopied(false), 1800);
                    }}
                    className="inline-flex items-center gap-1 rounded-md border border-slate-800 bg-slate-950 px-2 py-1 text-[11px] text-slate-300 hover:text-slate-100 cursor-pointer"
                  >
                    {copied ? <Check className="w-3 h-3 text-emerald-500" /> : <Copy className="w-3 h-3" />}
                    {copied ? '已复制' : '复制'}
                  </button>
                </>
              )}

              <div className="inline-flex items-center gap-1">
                <button
                  type="button"
                  disabled={!canGoPrev}
                  onClick={() => {
                    if (canGoPrev) handleSelectChapter(navList[activeNavIdx - 1].chapter_num);
                  }}
                  className="rounded-md border border-slate-800 bg-slate-950 p-1 text-slate-300 hover:text-slate-100 disabled:opacity-35 cursor-pointer"
                  title="上一章"
                >
                  <ChevronLeft className="w-3.5 h-3.5" />
                </button>
                <button
                  type="button"
                  disabled={!canGoNext}
                  onClick={() => {
                    if (canGoNext) handleSelectChapter(navList[activeNavIdx + 1].chapter_num);
                  }}
                  className="rounded-md border border-slate-800 bg-slate-950 p-1 text-slate-300 hover:text-slate-100 disabled:opacity-35 cursor-pointer"
                  title="下一章"
                >
                  <ChevronRight className="w-3.5 h-3.5" />
                </button>
              </div>
            </div>
          </div>

          {error && (
            <div className="px-5 py-1.5 bg-rose-500/10 border-b border-rose-500/25 text-[11px] text-rose-400 flex items-center justify-between gap-2">
              <span>{error}</span>
              <button
                type="button"
                onClick={() => void loadSingleChapter(activeChapterNum, true)}
                className="rounded border border-rose-500/40 px-2 py-0.5 text-[10px] text-rose-300 hover:text-white cursor-pointer shrink-0"
              >
                重试本章
              </button>
            </div>
          )}

          {chapterLoadingNum === activeChapterNum && !current ? (
            <div className="flex-1 flex flex-col items-center justify-center gap-3 text-xs text-slate-400 p-6">
              <Loader2 className="w-6 h-6 animate-spin text-slate-300" />
              <div>
                正在按需抓取并清洗「{currentTocItem ? displayChapterTitle(currentTocItem) : `第 ${activeChapterNum} 章`}」...
              </div>
              <div className="text-[11px] text-slate-500">左侧目录已就绪，可随时切换其他章节</div>
            </div>
          ) : !current && tocItems.length === 0 && !tocLoading ? (
            <div className="flex-1 flex flex-col items-center justify-center gap-3 p-8 text-center text-xs text-slate-400 max-w-md mx-auto">
              <div className="text-sm font-semibold text-slate-100">未能拉取到该书的公开免费章节</div>
              <p className="leading-relaxed">
                可能原因：目标站点触发临时人机验证、章节需要登录/付费，或本地参考书库尚未导入全文。点击「重抓」可自动通过本地浏览器过验证，或前往原站查看。
              </p>
              <div className="flex items-center gap-2 pt-1">
                <button
                  type="button"
                  onClick={() => void loadBatchChapters(fetchScope, true)}
                  className="rounded-lg bg-slate-100 px-3 py-1.5 text-xs font-semibold text-slate-950 cursor-pointer"
                >
                  重新尝试在线抓取
                </button>
                {resolvedUrl && (
                  <a
                    href={resolvedUrl}
                    target="_blank"
                    rel="noreferrer"
                    className="inline-flex items-center gap-1 rounded-lg border border-slate-800 bg-slate-950 px-3 py-1.5 text-xs text-slate-200 hover:border-slate-700"
                  >
                    <ExternalLink className="w-3.5 h-3.5" />
                    前往原站查看
                  </a>
                )}
              </div>
            </div>
          ) : !current ? (
            <div className="flex-1 flex flex-col items-center justify-center gap-3 p-8 text-center text-xs text-slate-400">
              {tocLoading ? (
                <>
                  <Loader2 className="w-5 h-5 animate-spin text-slate-300" />
                  <div>正在加载目录与首章内容...</div>
                </>
              ) : (
                <>
                  <div>点击左侧目录中任意章节即可即时抓取阅读</div>
                  <button
                    type="button"
                    onClick={() => void loadSingleChapter(activeChapterNum, true)}
                    className="rounded-lg bg-slate-100 px-3 py-1.5 text-xs font-semibold text-slate-950 cursor-pointer"
                  >
                    立即抓取当前章
                  </button>
                </>
              )}
            </div>
          ) : (
            <div ref={scrollRef} className="flex-1 overflow-y-auto px-4 sm:px-8 py-6 sm:py-8">
              <div className={`max-w-[760px] mx-auto rounded-2xl border px-6 sm:px-12 py-8 sm:py-11 transition-colors duration-200 ${ps.card}`}>
                <header className={`pb-6 mb-7 border-b text-center space-y-2 ${ps.divider}`}>
                  <h2
                    className={`text-xl sm:text-2xl font-bold tracking-tight ${ps.title} ${
                      fontFamily === 'serif' ? 'nf-manuscript-serif' : 'nf-manuscript-sans'
                    }`}
                  >
                    {displayChapterTitle(current)}
                  </h2>
                  <div className={`text-xs flex items-center justify-center gap-3 tabular-nums ${ps.sub}`}>
                    <span>{resolvedTitle}</span>
                    <span>·</span>
                    <span>{resolvedAuthor}</span>
                    <span>·</span>
                    <span>{current.char_count} 字</span>
                  </div>
                </header>

                {showParaComments && currentChapterComments && !currentChapterComments.supported && currentChapterComments.notice && (
                  <div className={`mb-5 rounded-lg border px-3 py-2 text-[11px] flex items-center justify-between gap-2 ${ps.divider} ${ps.sub}`}>
                    <span className="inline-flex items-center gap-1.5">
                      <MessageSquareText className="w-3.5 h-3.5 shrink-0 opacity-75" />
                      {currentChapterComments.notice}
                    </span>
                    {onOpenBookDetail && (
                      <button
                        type="button"
                        onClick={onOpenBookDetail}
                        className="underline underline-offset-2 shrink-0 cursor-pointer hover:opacity-80"
                      >
                        查看全书书评
                      </button>
                    )}
                  </div>
                )}

                {showParaComments && currentChapterComments && currentChapterComments.supported && commentedParaList.length > 0 && (
                  <div className={`mb-5 rounded-lg border px-3 py-2 text-[11px] flex flex-wrap items-center gap-1.5 ${ps.divider} ${ps.sub}`}>
                    <span className="inline-flex items-center gap-1 font-medium shrink-0">
                      <MessageSquareText className="w-3.5 h-3.5 opacity-80" />
                      本章热评直达：
                    </span>
                    {commentedParaList.slice(0, 8).map((p) => {
                      const isChapterEnd = p.para_index < 0;
                      const lbl = isChapterEnd ? `章评 (${p.comment_count})` : `第${p.para_index + 1}段 (${p.comment_count})`;
                      const active = openParaIdx === p.para_index;
                      return (
                        <button
                          key={p.para_index}
                          type="button"
                          onClick={() => {
                            handleOpenParaDrawer(activeChapterNum, p.para_index, p);
                            if (!isChapterEnd) {
                              const el = document.getElementById(`reader-para-${p.para_index}`);
                              el?.scrollIntoView({ behavior: 'smooth', block: 'center' });
                            }
                          }}
                          className={`rounded-full border px-2 py-0.5 text-[10px] tabular-nums transition cursor-pointer ${
                            active
                              ? 'border-sky-500 bg-sky-500/15 text-sky-500 font-semibold'
                              : `${ps.divider} hover:border-sky-500/60 hover:text-sky-500`
                          }`}
                        >
                          {lbl}
                        </button>
                      );
                    })}
                  </div>
                )}

                <article
                  style={{ fontSize: `${fontSize}px`, lineHeight: 1.95 }}
                  className={`tracking-[0.015em] select-text ${ps.body} ${
                    fontFamily === 'serif' ? 'nf-manuscript-serif' : 'nf-manuscript-sans'
                  }`}
                >
                  {paragraphs.map((para, pIdx) => {
                    const pMeta = showParaComments ? paraCommentMap.get(pIdx) : undefined;
                    const isSelected = openParaIdx === pIdx;
                    const cnt = pMeta?.comment_count || 0;
                    const isHighHeat = cnt >= 50 || pMeta?.sentiment === 'plot_hole';
                    const isMedHeat = !isHighHeat && cnt >= 15;

                    return (
                      <p
                        key={pIdx}
                        id={`reader-para-${pIdx}`}
                        className={`mb-4 indent-[2em] break-words rounded-md transition-colors ${
                          isSelected
                            ? paperTheme === 'ink'
                              ? 'bg-slate-800/45 px-1.5 -mx-1.5'
                              : 'bg-amber-900/6 px-1.5 -mx-1.5'
                            : ''
                        }`}
                      >
                        {para}
                        {pMeta && cnt > 0 && (
                          <button
                            type="button"
                            onClick={() => handleOpenParaDrawer(activeChapterNum, pIdx, pMeta)}
                            title={
                              pMeta.sentiment === 'plot_hole'
                                ? `高热吐槽/争议段（${cnt}条评论），点击查看`
                                : isHighHeat
                                  ? `高热讨论段（${cnt}条评论），点击查看`
                                  : `点击查看该段 ${cnt} 条读者评论`
                            }
                            className={`ml-2 inline-flex items-center gap-0.5 align-middle rounded-full border bg-transparent px-1.5 py-[2px] text-[10px] leading-none font-sans not-italic indent-0 transition cursor-pointer ${
                              isSelected
                                ? isHighHeat
                                  ? 'border-rose-500 text-rose-400 ring-1 ring-rose-500/35 font-semibold'
                                  : 'border-sky-500 text-sky-400 ring-1 ring-sky-500/35 font-semibold'
                                : isHighHeat
                                  ? 'border-rose-500/80 text-rose-400 hover:bg-rose-500/8 font-medium'
                                  : isMedHeat
                                    ? 'border-amber-500/70 text-amber-400 hover:bg-amber-500/8'
                                    : paperTheme === 'ink'
                                      ? 'border-slate-600/70 text-slate-400 hover:border-slate-400 hover:text-slate-200'
                                      : 'border-stone-400/70 text-stone-500 hover:border-stone-600 hover:text-stone-700'
                            }`}
                          >
                            <MessageSquareText className="w-2.5 h-2.5" />
                            <span className="tabular-nums">{cnt}</span>
                          </button>
                        )}
                      </p>
                    );
                  })}
                </article>

                {showParaComments && chapterEndComments && chapterEndComments.comment_count > 0 && (
                  <div className={`mt-6 rounded-xl border px-4 py-3 flex items-center justify-between gap-3 text-xs ${ps.divider}`}>
                    <div className={`flex items-center gap-2 ${ps.sub}`}>
                      <MessageSquareText className="w-4 h-4 text-sky-500 shrink-0" />
                      <span>本章章末评论区共有 <strong className={ps.title}>{chapterEndComments.comment_count}</strong> 条读者讨论</span>
                    </div>
                    <button
                      type="button"
                      onClick={() => handleOpenParaDrawer(activeChapterNum, -1, chapterEndComments)}
                      className="rounded-lg border border-sky-500/40 bg-sky-500/10 px-3 py-1.5 text-xs font-medium text-sky-500 hover:bg-sky-500/20 transition cursor-pointer shrink-0"
                    >
                      查看章评
                    </button>
                  </div>
                )}

                <footer className={`mt-10 pt-6 border-t flex items-center justify-between gap-3 text-xs ${ps.divider}`}>
                  <button
                    type="button"
                    disabled={!canGoPrev}
                    onClick={() => {
                      if (canGoPrev) handleSelectChapter(navList[activeNavIdx - 1].chapter_num);
                    }}
                    className={`inline-flex items-center gap-1.5 rounded-lg border px-4 py-2 font-medium transition cursor-pointer disabled:opacity-35 ${ps.divider} ${ps.title} hover:opacity-80`}
                  >
                    <ChevronLeft className="w-3.5 h-3.5" />
                    上一章
                  </button>
                  <span className={`tabular-nums ${ps.sub}`}>
                    {activeNavIdx >= 0 ? `第 ${activeNavIdx + 1} / ${navList.length} 章` : `第 ${activeChapterNum} 章`}
                  </span>
                  <button
                    type="button"
                    disabled={!canGoNext}
                    onClick={() => {
                      if (canGoNext) handleSelectChapter(navList[activeNavIdx + 1].chapter_num);
                    }}
                    className={`inline-flex items-center gap-1.5 rounded-lg border px-4 py-2 font-medium transition cursor-pointer disabled:opacity-35 ${ps.divider} ${ps.title} hover:opacity-80`}
                  >
                    下一章
                    <ChevronRight className="w-3.5 h-3.5" />
                  </button>
                </footer>
              </div>
            </div>
          )}
        </div>

        {showParaComments && openParaIdx !== null && paraCommentMap.get(openParaIdx) && (() => {
          const activeMeta = paraCommentMap.get(openParaIdx)!;
          const activeParaText = paragraphs[openParaIdx] || '';
          const isHole = activeMeta.sentiment === 'plot_hole';
          const isHot = activeMeta.sentiment === 'highlight';
          const isControversy = activeMeta.sentiment === 'controversy';
          const drawerBg =
            paperTheme === 'ink'
              ? 'bg-[#171716] border-[#2C2C2A] text-[#E6E6E2]'
              : paperTheme === 'sepia'
                ? 'bg-[#F5EFE2] border-[#DFD5C0] text-[#2B2216]'
                : 'bg-[#FAFAF8] border-[#E6E6E2] text-[#1A1A18]';
          const drawerCard =
            paperTheme === 'ink'
              ? 'bg-[#1F1F1D] border-[#2F2F2C]'
              : paperTheme === 'sepia'
                ? 'bg-[#FBF7EE] border-[#E4DBC8]'
                : 'bg-white border-[#E8E8E4]';
          const drawerMuted =
            paperTheme === 'ink'
              ? 'text-[#9A9A94]'
              : paperTheme === 'sepia'
                ? 'text-[#7C6A51]'
                : 'text-[#6E6E6A]';

          return (
            <aside className={`w-full md:w-84 lg:w-96 max-h-72 md:max-h-none border-t md:border-t-0 md:border-l flex flex-col shrink-0 overflow-hidden transition-colors ${drawerBg}`}>
              <div className={`px-3.5 py-2.5 border-b flex items-center justify-between gap-2 shrink-0 ${ps.divider}`}>
                <div className="flex items-center gap-1.5 min-w-0">
                  <MessageSquareText className="w-3.5 h-3.5 shrink-0 opacity-80" />
                  <span className="text-xs font-semibold truncate">
                    {openParaIdx < 0 ? '本章章末书评' : `第 ${openParaIdx + 1} 段本章说`}
                  </span>
                  <span className={`text-[11px] tabular-nums shrink-0 ${drawerMuted}`}>
                    ({activeMeta.comment_count}条)
                  </span>
                  {isHole ? (
                    <span className="inline-flex items-center gap-0.5 rounded-full border border-rose-500/70 px-1.5 py-0.2 text-[10px] text-rose-400 shrink-0">
                      <AlertTriangle className="w-2.5 h-2.5" />
                      毒点
                    </span>
                  ) : isHot ? (
                    <span className="inline-flex items-center gap-0.5 rounded-full border border-emerald-500/60 px-1.5 py-0.2 text-[10px] text-emerald-400 shrink-0">
                      <ThumbsUp className="w-2.5 h-2.5" />
                      高光
                    </span>
                  ) : isControversy ? (
                    <span className="rounded-full border border-amber-500/70 px-1.5 py-0.2 text-[10px] text-amber-400 shrink-0">
                      争议
                    </span>
                  ) : null}
                </div>
                <button
                  type="button"
                  onClick={() => setOpenParaIdx(null)}
                  title="关闭段评面板"
                  className={`rounded p-1 hover:opacity-80 cursor-pointer ${drawerMuted}`}
                >
                  <X className="w-3.5 h-3.5" />
                </button>
              </div>

              {activeParaText && (
                <div className={`px-3.5 py-2 border-b text-[11px] leading-relaxed ${ps.divider} ${drawerMuted}`}>
                  <div className="line-clamp-3 border-l-2 border-current/25 pl-2">
                    {activeParaText}
                  </div>
                </div>
              )}

              <div className={`px-3.5 py-2 border-b flex items-center justify-between gap-2 text-[11px] shrink-0 ${ps.divider}`}>
                <div className="inline-flex items-center gap-1">
                  {(['hot', 'latest'] as const).map((sMode) => (
                    <button
                      key={sMode}
                      type="button"
                      disabled={drawerLoading}
                      onClick={() => {
                        if (drawerSort === sMode) return;
                        setDrawerSort(sMode);
                        setDrawerPage(1);
                        void fetchParagraphCommentsPage(
                          activeChapterNum,
                          openParaIdx,
                          activeMeta.segment_id || 0,
                          1,
                          sMode,
                          false,
                          false
                        );
                      }}
                      className={`rounded-md px-2 py-0.5 transition cursor-pointer ${
                        drawerSort === sMode
                          ? paperTheme === 'ink'
                            ? 'bg-slate-100 text-slate-950 font-semibold'
                            : 'bg-stone-900 text-white font-semibold'
                          : `${drawerMuted} hover:opacity-100`
                      }`}
                    >
                      {sMode === 'hot' ? '最热' : '最新'}
                    </button>
                  ))}
                </div>
                <span className={`text-[10px] tabular-nums ${drawerMuted}`}>
                  已载 {drawerComments.length} / {activeMeta.comment_count}
                </span>
              </div>

              <div className="flex-1 overflow-y-auto p-3 space-y-2">
                {drawerLoading && drawerComments.length === 0 ? (
                  <div className={`py-8 flex items-center justify-center gap-1.5 text-xs ${drawerMuted}`}>
                    <Loader2 className="w-4 h-4 animate-spin" />
                    正在拉取本章说评论...
                  </div>
                ) : drawerComments.length === 0 ? (
                  <div className={`py-8 text-center text-xs ${drawerMuted}`}>
                    暂未获取到公开段评内容
                  </div>
                ) : (
                  <>
                    {drawerComments.map((cm) => (
                      <div key={cm.id} className={`rounded-xl border px-3 py-2 space-y-1 ${drawerCard}`}>
                        <div className={`flex items-center justify-between gap-2 text-[10px] ${drawerMuted}`}>
                          <span className="font-semibold truncate">{cm.author || '起点书友'}</span>
                          {cm.likes > 0 && <span className="tabular-nums shrink-0">赞 {cm.likes}</span>}
                        </div>
                        <div className="text-[12px] leading-relaxed break-words">
                          {cm.content}
                        </div>
                      </div>
                    ))}

                    {drawerHasMore && (
                      <button
                        type="button"
                        disabled={drawerLoadingMore}
                        onClick={() =>
                          void fetchParagraphCommentsPage(
                            activeChapterNum,
                            openParaIdx,
                            activeMeta.segment_id || 0,
                            drawerPage + 1,
                            drawerSort,
                            true,
                            false
                          )
                        }
                        className={`w-full rounded-lg border py-2 text-xs font-medium flex items-center justify-center gap-1.5 transition cursor-pointer disabled:opacity-50 hover:opacity-80 ${drawerCard}`}
                      >
                        {drawerLoadingMore ? (
                          <>
                            <Loader2 className="w-3.5 h-3.5 animate-spin" />
                            正在加载更多...
                          </>
                        ) : (
                          `加载更多（已显示 ${drawerComments.length} / ${activeMeta.comment_count} 条）`
                        )}
                      </button>
                    )}
                  </>
                )}
              </div>
            </aside>
          );
        })()}
      </div>
    </ModalShell>
  );
}
