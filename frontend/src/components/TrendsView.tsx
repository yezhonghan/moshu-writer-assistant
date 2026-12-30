import { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import {
  BookOpen,
  Check,
  ChevronDown,
  ChevronUp,
  Clock,
  Compass,
  Copy,
  Download,
  ExternalLink,
  Flame,
  Globe,
  Layers,
  Loader2,
  MessageSquareText,
  Pencil,
  Plus,
  RefreshCw,
  RotateCcw,
  Search,
  Sparkles,
  Square,
  Trash2,
  TrendingUp,
  X,
} from 'lucide-react';
import { api, trendsApi } from '../api';
import { downloadTextFromApi } from '../utils/download';
import { confidenceBadge, parseReportJson, sourceModeLabel } from '../utils/reportParser';
import { BookDetailModal } from './BookDetailModal';
import type { BookDetailTarget } from './BookDetailModal';
import { BookDroughtSquarePanel } from './BookDroughtSquarePanel';
import { BookReviewsPanel } from './BookReviewsPanel';
import { ChapterReaderModal } from './ChapterReaderModal';
import type { ChapterReaderTarget } from './ChapterReaderModal';
import { DeconstructReportModal } from './DeconstructReportModal';
import { MarkdownViewer } from './MarkdownViewer';
import { MarketIntelPanel } from './MarketIntelPanel';
import { ModalShell } from './ui/ModalShell';
import {
  buildFanqieAppBoard,
  buildSearchBoard,
  extractKeywordFromSearchUrl,
  FANQIE_APP_BOARDS,
  FANQIE_APP_CATEGORIES,
  FANQIE_GROUPS,
  formatDeconstructStatusChip,
  FQ_BASE_URL as _FQ,
  isFanqieAppRankUrl,
  isSearchBoardUrl,
  normalizeRankUrl,
  parseFanqieAppUrlParams,
  QD_BASE_URL as _QD,
  QIDIAN_BOARDS,
  resolveBookUrl,
} from './trendsBoardHelpers';
import type {
  BookDeconstructReportRecord,
  FanqieCategoryGroup,
  NovelProject,
  QidianBoardItem,
  RankBookDeconstructReport,
  RankBookDetail,
  RankItem,
  RankList,
  TrendBatchJob,
  TrendWindReportRecord,
} from '../types';

export function TrendsView() {
  const [viewMode, setViewMode] = useState<'boards' | 'reports' | 'wind' | 'intel'>('boards');
  const [fanqieGroups, setFanqieGroups] = useState<FanqieCategoryGroup[]>(FANQIE_GROUPS);
  const [qidianBoards, setQidianBoards] = useState<QidianBoardItem[]>(QIDIAN_BOARDS);
  const [catUpdatedAt, setCatUpdatedAt] = useState<string>('');
  const [syncingCats, setSyncingCats] = useState(false);

  const [platformTab, setPlatformTab] = useState<'fanqie' | 'qidian' | 'custom' | 'search' | 'drought' | 'fanqie_app'>('fanqie');
  const [fqAppAlgoType, setFqAppAlgoType] = useState<string>('101');
  const [fqAppCategoryId, setFqAppCategoryId] = useState<string>('0');
  const [fqAppGender, setFqAppGender] = useState<'1' | '0'>('1');
  const [searchPlatform, setSearchPlatform] = useState<'fanqie' | 'qidian'>('fanqie');
  const [searchKeyword, setSearchKeyword] = useState<string>('');
  const [searchFiltersExpanded, setSearchFiltersExpanded] = useState<boolean>(true);
  const [openFqGroup, setOpenFqGroup] = useState<string>('male_read');
  const [topN, setTopN] = useState<number>(20);
  const [lists, setLists] = useState<RankList[]>([]);
  const [listsHasMore, setListsHasMore] = useState(false);
  const [loadingMoreLists, setLoadingMoreLists] = useState(false);
  const [bookReportsHasMore, setBookReportsHasMore] = useState(false);
  const [loadingMoreBookReports, setLoadingMoreBookReports] = useState(false);
  const [windReportsHasMore, setWindReportsHasMore] = useState(false);
  const [loadingMoreWindReports, setLoadingMoreWindReports] = useState(false);
  const [activeList, setActiveList] = useState<RankList | null>(null);
  const activeListIdRef = useRef<number | null>(null);
  activeListIdRef.current = activeList?.id ?? null;
  const mountedRef = useRef(true);
  const batchPollTimerRef = useRef<number | null>(null);
  const toastTimerRef = useRef<number | null>(null);
  const detailFailedAtRef = useRef<Record<number, number>>({});
  const [sourceName, setSourceName] = useState('男频阅读榜·西方奇幻');
  const [url, setUrl] = useState(`${_FQ}/rank/1_2_1141`);
  const activeUrlRef = useRef<string>(`${_FQ}/rank/1_2_1141`);
  activeUrlRef.current = url;
  const lastBoardByPlatformRef = useRef<Record<'fanqie' | 'qidian', { name: string; url: string }>>({
    fanqie: { name: '男频阅读榜·西方奇幻', url: `${_FQ}/rank/1_2_1141` },
    qidian: { name: '起点·月票榜', url: `${_QD}/rank/yuepiao/` },
  });
  const [fetchingUrls, setFetchingUrls] = useState<Record<string, boolean>>({});
  const isCurrentFetching = Boolean(fetchingUrls[normalizeRankUrl(url)]);
  const [selectedIds, setSelectedIds] = useState<number[]>([]);
  const [continueItemPickerId, setContinueItemPickerId] = useState<number | null>(null);
  const [continueItemChapters, setContinueItemChapters] = useState<string>('5');
  const [historyOpen, setHistoryOpen] = useState<boolean>(false);
  const [windExpanded, setWindExpanded] = useState<boolean>(true);

  const [chapterCount, setChapterCount] = useState<number>(3);
  const [customChapterInput, setCustomChapterInput] = useState<string>('6');
  const [isCustomChapters, setIsCustomChapters] = useState<boolean>(false);
  const tryOnlineFetch = true;
  const autoTrendReport = true;

  const [batchJob, setBatchJob] = useState<TrendBatchJob | null>(null);
  const [singleBusyId, setSingleBusyId] = useState<number | null>(null);
  const [analyzing, setAnalyzing] = useState(false);
  const [report, setReport] = useState<string | null>(null);
  const [copiedReport, setCopiedReport] = useState(false);
  const [bookSearch, setBookSearch] = useState('');
  const [onlyDeconstructed, setOnlyDeconstructed] = useState(false);

  // Unified Book Reports & Progress Center state
  const [bookReports, setBookReports] = useState<BookDeconstructReportRecord[]>([]);
  const [reportPlatformFilter, setReportPlatformFilter] = useState<'all' | 'qidian' | 'fanqie' | 'custom'>('all');
  const [reportStatusFilter, setReportStatusFilter] = useState<'all' | 'running' | 'done' | 'error'>('all');
  const [reportQuery, setReportQuery] = useState('');
  const [continueAddMap, setContinueAddMap] = useState<Record<number, string>>({});
  const [selectedReportIds, setSelectedReportIds] = useState<number[]>([]);
  const [batchDeletingReports, setBatchDeletingReports] = useState(false);

  // Saved Trend Wind Reports state
  const [windReports, setWindReports] = useState<TrendWindReportRecord[]>([]);
  const [windPlatformFilter, setWindPlatformFilter] = useState<'all' | 'qidian' | 'fanqie' | 'custom'>('all');
  const [windQuery, setWindQuery] = useState('');
  const [selectedWindIds, setSelectedWindIds] = useState<number[]>([]);
  const [batchDeletingWinds, setBatchDeletingWinds] = useState(false);
  const [expandedWindIds, setExpandedWindIds] = useState<Record<number, boolean>>({});
  const [editingWindId, setEditingWindId] = useState<number | null>(null);
  const [editingWindTitle, setEditingWindTitle] = useState('');
  const [copiedWindId, setCopiedWindId] = useState<number | null>(null);
  const [inspectReportId, setInspectReportId] = useState<number | null>(null);
  const [inspectItemId, setInspectItemId] = useState<number | null>(null);
  const [readerTarget, setReaderTarget] = useState<ChapterReaderTarget | null>(null);
  const [reportDetailTarget, setReportDetailTarget] = useState<BookDetailTarget | null>(null);
  const [detailModalItem, setDetailModalItem] = useState<RankItem | null>(null);
  const [detailData, setDetailData] = useState<RankBookDetail | null>(null);
  const [detailLoading, setDetailLoading] = useState(false);
  const [showDetailSkeleton, setShowDetailSkeleton] = useState(false);
  const bookDetailCacheRef = useRef<Record<number, RankBookDetail>>({});
  const detailInFlightRef = useRef<Record<number, Promise<RankBookDetail>>>({});
  const hoverPrefetchTimerRef = useRef<number | null>(null);
  const detailReqSeqRef = useRef<number>(0);
  const [projects, setProjects] = useState<NovelProject[]>([]);
  const [error, setError] = useState('');
  const [toast, setToast] = useState('');

  const showToast = useCallback((msg: string) => {
    if (!mountedRef.current) return;
    setToast(msg);
    if (toastTimerRef.current !== null) {
      window.clearTimeout(toastTimerRef.current);
    }
    toastTimerRef.current = window.setTimeout(() => {
      toastTimerRef.current = null;
      if (mountedRef.current) setToast('');
    }, 4000);
  }, []);

  useEffect(() => {
    mountedRef.current = true;
    return () => {
      mountedRef.current = false;
      if (batchPollTimerRef.current !== null) {
        window.clearTimeout(batchPollTimerRef.current);
        batchPollTimerRef.current = null;
      }
      if (toastTimerRef.current !== null) {
        window.clearTimeout(toastTimerRef.current);
        toastTimerRef.current = null;
      }
      if (hoverPrefetchTimerRef.current !== null) {
        window.clearTimeout(hoverPrefetchTimerRef.current);
        hoverPrefetchTimerRef.current = null;
      }
    };
  }, []);

  const loadBookReports = async () => {
    try {
      const data = await trendsApi.listBookReports({ summary: true, limit: 50, offset: 0 });
      if (mountedRef.current) {
        setBookReports(data);
        setBookReportsHasMore(data.length >= 50);
      }
    } catch {
      // ignore transient error
    }
  };

  const loadMoreBookReports = async () => {
    if (loadingMoreBookReports) return;
    setLoadingMoreBookReports(true);
    try {
      const more = await trendsApi.listBookReports({ summary: true, limit: 50, offset: bookReports.length });
      if (mountedRef.current) {
        setBookReports((prev) => {
          const seen = new Set(prev.map((x) => x.id));
          return [...prev, ...more.filter((x) => !seen.has(x.id))];
        });
        setBookReportsHasMore(more.length >= 50);
      }
    } catch {
      // ignore transient error
    } finally {
      if (mountedRef.current) setLoadingMoreBookReports(false);
    }
  };

  const loadWindReports = async () => {
    try {
      const data = await trendsApi.listWindReports({ summary: true, limit: 50, offset: 0 });
      if (mountedRef.current) {
        setWindReports(data);
        setWindReportsHasMore(data.length >= 50);
      }
    } catch {
      // ignore transient error
    }
  };

  const loadMoreWindReports = async () => {
    if (loadingMoreWindReports) return;
    setLoadingMoreWindReports(true);
    try {
      const more = await trendsApi.listWindReports({ summary: true, limit: 50, offset: windReports.length });
      if (mountedRef.current) {
        setWindReports((prev) => {
          const seen = new Set(prev.map((x) => x.id));
          return [...prev, ...more.filter((x) => !seen.has(x.id))];
        });
        setWindReportsHasMore(more.length >= 50);
      }
    } catch {
      // ignore transient error
    } finally {
      if (mountedRef.current) setLoadingMoreWindReports(false);
    }
  };

  const loadMoreLists = async () => {
    if (loadingMoreLists) return;
    setLoadingMoreLists(true);
    try {
      const more = await trendsApi.listRanks(true, { limit: 20, offset: lists.length });
      if (mountedRef.current) {
        setLists((prev) => {
          const seen = new Set(prev.map((x) => x.id));
          return [...prev, ...more.filter((x) => !seen.has(x.id))];
        });
        setListsHasMore(more.length >= 20);
      }
    } catch {
      // ignore transient error
    } finally {
      if (mountedRef.current) setLoadingMoreLists(false);
    }
  };

  const rankListCacheRef = useRef<Record<number, RankList>>({});
  const rankListInFlightRef = useRef<Record<number, Promise<RankList>>>({});
  const listItemCount = (l: RankList) => l.item_count ?? l.items.length;

  const ensureRankListFull = useCallback(async (summary: RankList): Promise<RankList> => {
    if (summary.items.length > 0 || listItemCount(summary) === 0) {
      if (summary.items.length > 0) rankListCacheRef.current[summary.id] = summary;
      return summary;
    }
    const cached = rankListCacheRef.current[summary.id];
    if (cached && cached.items.length > 0) {
      if (mountedRef.current) {
        setLists((prev) => prev.map((x) => (x.id === cached.id ? cached : x)));
        if (activeListIdRef.current === cached.id) {
          setActiveList(cached);
          if (cached.trend_report) setReport(cached.trend_report);
        }
      }
      return cached;
    }
    let pending = rankListInFlightRef.current[summary.id];
    if (!pending) {
      pending = trendsApi.getRankList(summary.id);
      rankListInFlightRef.current[summary.id] = pending;
    }
    try {
      const full = await pending;
      rankListCacheRef.current[full.id] = full;
      if (mountedRef.current) {
        setLists((prev) => prev.map((x) => (x.id === full.id ? full : x)));
        if (activeListIdRef.current === full.id) {
          setActiveList(full);
          if (full.trend_report) setReport(full.trend_report);
        }
      }
      return full;
    } catch {
      return summary;
    } finally {
      delete rankListInFlightRef.current[summary.id];
    }
  }, []);

  const loadLists = async (preferredId?: number) => {
    const rawSummary = await trendsApi.listRanks(true, { limit: 20, offset: 0 });
    if (!mountedRef.current) return null;
    const data = rawSummary.map((x) => {
      const cached = rankListCacheRef.current[x.id];
      return cached && cached.items.length > 0 ? { ...x, ...cached, item_count: listItemCount(x) || cached.items.length } : x;
    });
    setLists(data);
    setListsHasMore(rawSummary.length >= 20);
    // Pre-seed each platform's remembered board from latest cached official rank history if available
    const latestFq = data.find(
      (x) => x.platform === 'fanqie' && listItemCount(x) > 0 && !isSearchBoardUrl(x.url) && !isFanqieAppRankUrl(x.url)
    );
    if (latestFq) {
      lastBoardByPlatformRef.current.fanqie = { name: latestFq.source_name, url: latestFq.url };
    }
    const latestQd = data.find((x) => x.platform === 'qidian' && listItemCount(x) > 0 && !isSearchBoardUrl(x.url));
    if (latestQd) {
      lastBoardByPlatformRef.current.qidian = { name: latestQd.source_name, url: latestQd.url };
    }
    const syncTabFromList = (target: RankList) => {
      if (isFanqieAppRankUrl(target.url)) {
        const p = parseFanqieAppUrlParams(target.url);
        setPlatformTab('fanqie_app');
        setFqAppAlgoType(p.algoType);
        setFqAppCategoryId(p.catId);
        setFqAppGender(p.gender);
      } else if (isSearchBoardUrl(target.url)) {
        setPlatformTab('search');
        setSearchPlatform(target.platform === 'qidian' ? 'qidian' : 'fanqie');
        const kw = extractKeywordFromSearchUrl(target.url);
        if (kw) setSearchKeyword(kw);
      } else if (target.platform === 'fanqie' || target.platform === 'qidian') {
        setPlatformTab(target.platform);
      }
    };
    if (preferredId) {
      const found = data.find((x) => x.id === preferredId) || data[0] || null;
      setActiveList(found);
      if (found) {
        setSourceName(found.source_name);
        setUrl(found.url);
        activeUrlRef.current = found.url;
        syncTabFromList(found);
        if (found.trend_report) setReport(found.trend_report);
        if (found.items.length === 0 && listItemCount(found) > 0) void ensureRankListFull(found);
      }
      return found;
    }
    const currentActiveId = activeListIdRef.current;
    if (currentActiveId === null && data.length > 0) {
      const first = data[0];
      setActiveList(first);
      setSourceName(first.source_name);
      setUrl(first.url);
      activeUrlRef.current = first.url;
      syncTabFromList(first);
      setSelectedIds([]);
      if (first.trend_report) setReport(first.trend_report);
      if (first.items.length === 0 && listItemCount(first) > 0) void ensureRankListFull(first);
      return first;
    }
    if (currentActiveId !== null) {
      const updated = data.find((x) => x.id === currentActiveId) || null;
      if (updated) {
        setActiveList(updated);
        if (updated.items.length === 0 && listItemCount(updated) > 0) void ensureRankListFull(updated);
      }
      return updated;
    }
    return null;
  };

  useEffect(() => {
    loadLists().catch(() => {});
    loadBookReports().catch(() => {});
    loadWindReports().catch(() => {});
    api
      .listProjects()
      .then((list) => {
        if (mountedRef.current) setProjects(list);
      })
      .catch(() => {});
    trendsApi
      .getCategories()
      .then((res) => {
        if (!mountedRef.current) return;
        if (res.fanqie_groups?.length) setFanqieGroups(res.fanqie_groups);
        if (res.qidian_boards?.length) setQidianBoards(res.qidian_boards);
        if (res.updated_at) setCatUpdatedAt(res.updated_at);
      })
      .catch(() => {});
  }, []);

  // Poll bookReports & windReports automatically while any task is running
  const runningReportsCount = bookReports.filter((r) => r.status === 'running' || r.status === 'queued').length;
  const runningWindCount = windReports.filter((w) => w.status === 'running').length;
  useEffect(() => {
    if (runningReportsCount === 0 && runningWindCount === 0) return;
    const timer = setInterval(() => {
      if (runningReportsCount > 0) loadBookReports().catch(() => {});
      if (runningWindCount > 0) loadWindReports().catch(() => {});
    }, 2000);
    return () => clearInterval(timer);
  }, [runningReportsCount, runningWindCount]);

  // Modal Esc handling is managed centrally by ModalShell's topmost-only close stack.

  const handleSyncCategories = async () => {
    setSyncingCats(true);
    setError('');
    try {
      const res = await trendsApi.syncCategories('all');
      if (res.fanqie_groups?.length) setFanqieGroups(res.fanqie_groups);
      if (res.qidian_boards?.length) setQidianBoards(res.qidian_boards);
      if (res.updated_at) setCatUpdatedAt(res.updated_at);
      const fqCnt = res.synced_counts?.fanqie ?? 0;
      const qdCnt = res.synced_counts?.qidian ?? 0;
      showToast(`分类同步完成（番茄发现 ${fqCnt} 项，起点新增 ${qdCnt} 项）`);
    } catch (err) {
      setError((err as Error).message);
    } finally {
      setSyncingCats(false);
    }
  };

  const effectiveChapters = isCustomChapters
    ? Math.max(1, Math.min(50, Number(customChapterInput) || 3))
    : chapterCount;

  const doScanUrl = async (
    targetName: string,
    targetUrl: string,
    targetPlatform: string,
    targetTopN = topN,
    forceRefresh = false
  ) => {
    const cleanUrl = targetUrl.trim();
    const normKey = normalizeRankUrl(cleanUrl);
    if (!cleanUrl) return;
    if (fetchingUrls[normKey]) return;
    setFetchingUrls((prev) => ({ ...prev, [normKey]: true }));
    setError('');
    try {
      const created = await trendsApi.fetchRank(
        targetName.trim() || '自定义榜单',
        cleanUrl,
        targetPlatform,
        targetTopN,
        forceRefresh
      );
      rankListCacheRef.current[created.id] = created;
      const allLists = await trendsApi.listRanks(true, { limit: 20, offset: 0 });
      const hydratedLists = allLists.map((x) => {
        if (x.id === created.id) {
          return { ...x, ...created, item_count: created.items.length };
        }
        const cached = rankListCacheRef.current[x.id];
        return cached && cached.items.length > 0 ? { ...x, ...cached, item_count: listItemCount(x) || cached.items.length } : x;
      });
      setLists(hydratedLists);
      if (normalizeRankUrl(activeUrlRef.current) === normKey) {
        const found = hydratedLists.find((x) => x.id === created.id) || created;
        setActiveList(found);
        setSelectedIds([]);
        setReport(found.trend_report || null);
      } else {
        showToast(`后台刷新完成：${created.source_name}`);
      }
    } catch (err) {
      if (normalizeRankUrl(activeUrlRef.current) === normKey) {
        setError((err as Error).message);
      } else {
        showToast(`${targetName} 刷新失败：${(err as Error).message}`);
      }
    } finally {
      setFetchingUrls((prev) => {
        const next = { ...prev };
        delete next[normKey];
        return next;
      });
    }
  };

  const openBoard = (
    targetName: string,
    targetUrl: string,
    targetPlatform: 'fanqie' | 'qidian',
    forceRefresh = false,
    targetTopN = topN
  ) => {
    setSourceName(targetName);
    setUrl(targetUrl);
    activeUrlRef.current = targetUrl;
    lastBoardByPlatformRef.current[targetPlatform] = { name: targetName, url: targetUrl };
    setPlatformTab(targetPlatform);
    setContinueItemPickerId(null);
    const normTarget = normalizeRankUrl(targetUrl);
    const cachedFull = lists.find((l) => normalizeRankUrl(l.url) === normTarget && listItemCount(l) >= targetTopN);
    const cachedAny = cachedFull || lists.find((l) => normalizeRankUrl(l.url) === normTarget && listItemCount(l) > 0);
    if (cachedAny) {
      setActiveList(cachedAny);
      setSelectedIds([]);
      setReport(cachedAny.trend_report || null);
      if (cachedAny.items.length === 0) void ensureRankListFull(cachedAny);
      if (!forceRefresh && listItemCount(cachedAny) >= targetTopN) return;
    } else if (!forceRefresh) {
      setActiveList(null);
      setSelectedIds([]);
      setReport(null);
    }
    void doScanUrl(targetName, targetUrl, targetPlatform, targetTopN, forceRefresh);
  };

  const resolveFetchPlatform = (): string => {
    if (platformTab === 'custom') return 'auto';
    if (platformTab === 'search') return searchPlatform;
    if (platformTab === 'drought' || platformTab === 'fanqie_app') return 'fanqie';
    return platformTab;
  };

  const openFanqieAppBoard = (
    algoType = fqAppAlgoType,
    catId = fqAppCategoryId,
    gender: '1' | '0' = fqAppGender,
    forceRefresh = false,
    targetTopN?: number
  ) => {
    const built = buildFanqieAppBoard(algoType, catId, gender);
    const reqTopN = built.boardDef.is_author_rank ? 50 : Math.max(targetTopN ?? topN, 30);
    setFqAppAlgoType(algoType);
    setFqAppCategoryId(catId);
    setFqAppGender(gender);
    setPlatformTab('fanqie_app');
    setSourceName(built.name);
    setUrl(built.url);
    activeUrlRef.current = built.url;
    setContinueItemPickerId(null);
    setError('');
    const normTarget = normalizeRankUrl(built.url);
    const cachedFull = lists.find((l) => normalizeRankUrl(l.url) === normTarget && listItemCount(l) >= Math.min(reqTopN, 20));
    const cachedAny = cachedFull || lists.find((l) => normalizeRankUrl(l.url) === normTarget && listItemCount(l) > 0);
    if (cachedAny) {
      setActiveList(cachedAny);
      setSelectedIds([]);
      setReport(cachedAny.trend_report || null);
      if (cachedAny.items.length === 0) void ensureRankListFull(cachedAny);
      if (!forceRefresh) return;
    } else if (!forceRefresh) {
      setActiveList(null);
      setSelectedIds([]);
      setReport(null);
    }
    void doScanUrl(built.name, built.url, 'fanqie', reqTopN, forceRefresh);
  };

  const handleChangeTopN = (nextN: number) => {
    setTopN(nextN);
    if (!url.trim()) return;
    const normTarget = normalizeRankUrl(url);
    const curLen = activeList?.items.length || 0;
    // Switching Top 20 -> Top 10: filteredItems slices to topN immediately (0ms, no re-fetch)
    if (activeList && normalizeRankUrl(activeList.url) === normTarget && curLen >= nextN) {
      const visibleSet = new Set(activeList.items.slice(0, nextN).map((x) => x.id));
      setSelectedIds((prev) => prev.filter((id) => visibleSet.has(id)));
      return;
    }
    // Switching Top 10 -> Top 20/30: check cached snapshot with >= nextN items first, otherwise auto-fetch
    const cachedFull = lists.find((l) => normalizeRankUrl(l.url) === normTarget && listItemCount(l) >= nextN);
    if (cachedFull) {
      setActiveList(cachedFull);
      setSelectedIds([]);
      setReport(cachedFull.trend_report || null);
      if (cachedFull.items.length === 0) void ensureRankListFull(cachedFull);
      return;
    }
    void doScanUrl(sourceName, url, resolveFetchPlatform(), nextN);
  };

  const switchPlatform = (targetPlatform: 'fanqie' | 'qidian') => {
    const target = lastBoardByPlatformRef.current[targetPlatform];
    if (targetPlatform === 'fanqie') {
      // Ensure the sidebar accordion group containing this URL is expanded
      const m = target.url.match(/\/rank\/([01])_([12])_(\d+)/);
      if (m) {
        const matchedGrp = fanqieGroups.find((g) => g.gender === m[1] && g.rtype === m[2]);
        if (matchedGrp) setOpenFqGroup(matchedGrp.key);
      }
    }
    openBoard(target.name, target.url, targetPlatform, false);
  };

  const openSearchTab = () => {
    if (platformTab === 'qidian' || platformTab === 'fanqie') {
      setSearchPlatform(platformTab);
    }
    setPlatformTab('search');
    setError('');
  };

  const runSearchBoard = (plat: 'fanqie' | 'qidian', kwRaw: string) => {
    const kw = kwRaw.trim();
    if (!kw) {
      setError('请输入要搜索的题材或关键词');
      return;
    }
    const { name, url: targetUrl } = buildSearchBoard(plat, kw);
    setSourceName(name);
    setUrl(targetUrl);
    activeUrlRef.current = targetUrl;
    setContinueItemPickerId(null);
    const normTarget = normalizeRankUrl(targetUrl);
    const cachedAny = lists.find((l) => normalizeRankUrl(l.url) === normTarget && listItemCount(l) > 0);
    if (cachedAny) {
      setActiveList(cachedAny);
      setSelectedIds([]);
      setReport(cachedAny.trend_report || null);
      if (cachedAny.items.length === 0) void ensureRankListFull(cachedAny);
    } else {
      setActiveList(null);
      setSelectedIds([]);
      setReport(null);
    }
    void doScanUrl(name, targetUrl, plat, topN);
  };

  const applySearchFilterUrl = (targetUrl: string, plat: 'fanqie' | 'qidian', kwHint?: string) => {
    const cleanUrl = targetUrl.trim();
    if (!cleanUrl) return;
    const kw = (kwHint || extractKeywordFromSearchUrl(cleanUrl) || searchKeyword).trim();
    const baseLabel = plat === 'qidian' ? `起点搜索·${kw || '结果'}` : `番茄搜索·${kw || '结果'}`;
    setSearchPlatform(plat);
    setPlatformTab('search');
    if (kw) setSearchKeyword(kw);
    setSourceName(baseLabel);
    setUrl(cleanUrl);
    activeUrlRef.current = cleanUrl;
    setContinueItemPickerId(null);
    const normTarget = normalizeRankUrl(cleanUrl);
    const cachedAny = lists.find((l) => normalizeRankUrl(l.url) === normTarget && listItemCount(l) > 0);
    if (cachedAny) {
      setActiveList(cachedAny);
      setSelectedIds([]);
      setReport(cachedAny.trend_report || null);
      if (cachedAny.items.length === 0) void ensureRankListFull(cachedAny);
      if (listItemCount(cachedAny) >= topN) return;
    }
    void doScanUrl(baseLabel, cleanUrl, plat, topN);
  };

  const handleSearchBoardSubmit = (e: React.FormEvent) => {
    e.preventDefault();
    runSearchBoard(searchPlatform, searchKeyword);
  };

  const handleFetch = (e: React.FormEvent) => {
    e.preventDefault();
    void doScanUrl(sourceName, url, resolveFetchPlatform(), topN);
  };

  const toggleItem = (id: number) => {
    setSelectedIds((prev) =>
      prev.includes(id) ? prev.filter((x) => x !== id) : [...prev, id]
    );
  };

  const parseStoredItemDetail = (item: RankItem): RankBookDetail | null => {
    if (!item.detail_json || !item.detail_json.trim()) return null;
    try {
      const parsed = JSON.parse(item.detail_json);
      if (!parsed || typeof parsed !== 'object' || !parsed.detail_enriched) return null;
      const syn = (item.synopsis || '').trim();
      const synIncomplete =
        !syn ||
        syn.length < 35 ||
        syn.endsWith('...') ||
        syn.endsWith('…') ||
        syn.endsWith('……') ||
        syn.startsWith('番茄小说提供') ||
        syn.includes('精彩小说尽在番茄小说网');
      if (synIncomplete) return null;
      return {
        item_id: item.id,
        rank_num: item.rank_num,
        title: item.title,
        author: item.author || parsed.author || '',
        author_level: String(parsed.author_level || ''),
        category: item.category || '',
        synopsis: item.synopsis || '',
        stats_text: item.stats_text || '',
        book_id: item.book_id || '',
        book_url: item.book_url || '',
        cover_url: item.cover_url || parsed.cover_url || '',
        platform:
          activeList?.platform ||
          (platformTab === 'qidian'
            ? 'qidian'
            : platformTab === 'fanqie' || platformTab === 'fanqie_app'
              ? 'fanqie'
              : platformTab === 'search'
                ? searchPlatform
                : 'custom'),
        source_name: activeList?.source_name || sourceName,
        tags: Array.isArray(parsed.tags) ? parsed.tags : [],
        word_count: String(parsed.word_count || ''),
        word_num: Number(parsed.word_num || 0) || 0,
        read_num: Number(parsed.read_num || 0) || 0,
        read_count_all: Number(parsed.read_count_all || 0) || 0,
        read_retention_pct: Number(parsed.read_retention_pct || 0) || 0,
        bookshelf_num: Number(parsed.bookshelf_num || 0) || 0,
        shelf_cnt_history: Number(parsed.shelf_cnt_history || 0) || 0,
        shelf_retention_pct: Number(parsed.shelf_retention_pct || 0) || 0,
        listen_count: Number(parsed.listen_count || 0) || 0,
        listen_ratio_pct: Number(parsed.listen_ratio_pct || 0) || 0,
        keep_publish_days: Number(parsed.keep_publish_days || 0) || 0,
        daily_avg_words: Number(parsed.daily_avg_words || 0) || 0,
        quality_rate: Number(parsed.quality_rate || 0) || 0,
        book_short_name: String(parsed.book_short_name || ''),
        ticket_num: Number(parsed.ticket_num || 0) || 0,
        recommend_num: Number(parsed.recommend_num || 0) || 0,
        week_recommend_num: Number(parsed.week_recommend_num || 0) || 0,
        is_vip: Boolean(parsed.is_vip),
        fans_num: Number(parsed.fans_num || 0) || 0,
        serial_count: Number(parsed.serial_count || 0) || 0,
        avg_chapter_words: Number(parsed.avg_chapter_words || 0) || 0,
        update_ts: Number(parsed.update_ts || 0) || 0,
        create_ts: Number(parsed.create_ts || 0) || 0,
        role: String(parsed.role || ''),
        score_num: Number(parsed.score_num || 0) || 0,
        status: String(parsed.status || ''),
        latest_chapter: String(parsed.latest_chapter || ''),
        detail_enriched: true,
      };
    } catch {
      return null;
    }
  };

  const setBoundedDetailCache = (itemId: number, detail: RankBookDetail) => {
    const cache = bookDetailCacheRef.current;
    const keys = Object.keys(cache);
    if (keys.length >= 160 && !(itemId in cache)) {
      delete cache[Number(keys[0])];
    }
    cache[itemId] = detail;
  };

  const fetchItemDetailDedup = (item: RankItem): Promise<RankBookDetail> => {
    const cached = bookDetailCacheRef.current[item.id];
    if (cached && cached.detail_enriched) return Promise.resolve(cached);
    const stored = parseStoredItemDetail(item);
    if (stored) {
      setBoundedDetailCache(item.id, stored);
      return Promise.resolve(stored);
    }
    const existing = detailInFlightRef.current[item.id];
    if (existing) return existing;

    const req = trendsApi
      .getItemDetail(item.id)
      .then((res) => {
        delete detailFailedAtRef.current[item.id];
        setBoundedDetailCache(item.id, res);
        if (!mountedRef.current) return res;
        const serializedDetail = JSON.stringify({
          tags: res.tags || [],
          word_count: res.word_count || '',
          status: res.status || '',
          latest_chapter: res.latest_chapter || '',
          author: res.author || '',
          cover_url: res.cover_url || '',
          detail_enriched: res.detail_enriched,
        });
        setActiveList((prev) =>
          prev
            ? {
                ...prev,
                items: prev.items.map((x) =>
                  x.id === item.id
                    ? {
                        ...x,
                        synopsis:
                          res.synopsis && res.synopsis.length > (x.synopsis || '').length
                            ? res.synopsis
                            : x.synopsis,
                        detail_json: serializedDetail,
                      }
                    : x
                ),
              }
            : prev
        );
        setLists((prev) =>
          prev.map((lst) => ({
            ...lst,
            items: lst.items.map((x) =>
              x.id === item.id
                ? {
                    ...x,
                    synopsis:
                      res.synopsis && res.synopsis.length > (x.synopsis || '').length
                        ? res.synopsis
                        : x.synopsis,
                    detail_json: serializedDetail,
                  }
                : x
            ),
          }))
        );
        return res;
      })
      .catch((err) => {
        detailFailedAtRef.current[item.id] = Date.now();
        throw err;
      })
      .finally(() => {
        delete detailInFlightRef.current[item.id];
      });

    detailInFlightRef.current[item.id] = req;
    return req;
  };

  const scheduleHoverPrefetch = (item: RankItem) => {
    if (bookDetailCacheRef.current[item.id]?.detail_enriched || parseStoredItemDetail(item)) return;
    const failedAt = detailFailedAtRef.current[item.id];
    if (failedAt && Date.now() - failedAt < 30_000) return;
    if (hoverPrefetchTimerRef.current !== null) {
      window.clearTimeout(hoverPrefetchTimerRef.current);
    }
    hoverPrefetchTimerRef.current = window.setTimeout(() => {
      hoverPrefetchTimerRef.current = null;
      if (!mountedRef.current) return;
      fetchItemDetailDedup(item).catch(() => {});
    }, 120);
  };

  const cancelHoverPrefetch = () => {
    if (hoverPrefetchTimerRef.current !== null) {
      window.clearTimeout(hoverPrefetchTimerRef.current);
      hoverPrefetchTimerRef.current = null;
    }
  };

  useEffect(() => {
    if (!detailLoading) {
      setShowDetailSkeleton(false);
      return;
    }
    const t = window.setTimeout(() => setShowDetailSkeleton(true), 150);
    return () => window.clearTimeout(t);
  }, [detailLoading]);

  const openBookDetail = (item: RankItem) => {
    cancelHoverPrefetch();
    delete detailFailedAtRef.current[item.id];
    setDetailModalItem(item);
    const instant = bookDetailCacheRef.current[item.id] || parseStoredItemDetail(item);
    if (instant) {
      setBoundedDetailCache(item.id, instant);
      setDetailData(instant);
      setDetailLoading(false);
      return;
    }
    const seq = ++detailReqSeqRef.current;
    setDetailData(null);
    setDetailLoading(true);
    fetchItemDetailDedup(item)
      .then((res) => {
        if (detailReqSeqRef.current !== seq) return;
        setDetailData(res);
      })
      .catch(() => {
        // Fallback smoothly to already-displayed local rank item fields
      })
      .finally(() => {
        if (detailReqSeqRef.current === seq) {
          setDetailLoading(false);
        }
      });
  };

  const handleDeconstructSingle = async (item: RankItem) => {
    setSingleBusyId(item.id);
    setError('');
    try {
      const res = await trendsApi.deconstructItem(item.id, effectiveChapters, tryOnlineFetch, true);
      await loadBookReports();
      if (res.action === 'reused_existing' || res.already_deconstructed) {
        await loadLists(activeList?.id);
        showToast(res.message || `《${item.title}》已有拆书记录（已拆前 ${res.chapter_count || effectiveChapters} 章），请点「续拆后续」追加后续章节`);
      } else if (res.action === 'continued') {
        showToast(res.message || `已衔接原记录，启动追加拆解第 ${res.start_chapter}–${res.end_chapter} 章`);
      } else if (res.already_running) {
        showToast(res.message || `《${item.title}》正在拆解中，已复用当前任务`);
      } else {
        showToast(`已加入拆书队列：《${item.title}》（前 ${effectiveChapters} 章），可在「拆书报告与进度」查看实时进度`);
      }
    } catch (err) {
      setError((err as Error).message);
    } finally {
      setSingleBusyId(null);
    }
  };

  const [retryingReportId, setRetryingReportId] = useState<number | null>(null);

  const handleRetryReport = async (reportId: number, title: string, chapterCount?: number) => {
    setRetryingReportId(reportId);
    setError('');
    try {
      const res = await trendsApi.retryReport(reportId, chapterCount, tryOnlineFetch);
      await loadBookReports();
      showToast(`已重新启动拆书：《${title}》（前 ${res.chapter_count} 章）`);
    } catch (err) {
      setError((err as Error).message);
    } finally {
      setRetryingReportId(null);
    }
  };

  const handleContinueReport = async (reportId: number, addChapters: number, title: string) => {
    const n = Math.max(1, Math.min(30, Number(addChapters) || 5));
    setError('');
    try {
      const res = await trendsApi.continueBookReport(reportId, n, tryOnlineFetch);
      await loadBookReports();
      showToast(`已启动续拆《${title}》第 ${res.start_chapter}–${res.end_chapter} 章`);
    } catch (err) {
      setError((err as Error).message);
    }
  };

  const pollBatchJob = (jobId: string, listId: number) => {
    if (batchPollTimerRef.current !== null) {
      window.clearTimeout(batchPollTimerRef.current);
      batchPollTimerRef.current = null;
    }
    const tick = async () => {
      if (!mountedRef.current) return;
      try {
        const job = await trendsApi.getTrendJob(jobId);
        if (!mountedRef.current) return;
        setBatchJob(job);
        loadBookReports().catch(() => {});
        if (job.stage === 'done' || job.stage === 'cancelled' || job.stage === 'error') {
          batchPollTimerRef.current = null;
          // Refresh lists without overriding user's currently viewed board if they navigated away
          await loadLists(activeListIdRef.current === listId ? listId : undefined);
          await loadBookReports();
          await loadWindReports();
          if (!mountedRef.current) return;
          if (job.trend_report && activeListIdRef.current === listId) {
            setReport(job.trend_report);
          }
          if (job.stage === 'error' && job.error) {
            setError(job.error);
          } else {
            showToast(job.detail);
          }
          return;
        }
        batchPollTimerRef.current = window.setTimeout(tick, 1100);
      } catch {
        if (mountedRef.current) {
          batchPollTimerRef.current = window.setTimeout(tick, 1600);
        }
      }
    };
    batchPollTimerRef.current = window.setTimeout(tick, 450);
  };

  const handleStartBatch = async (scope: 'top10' | 'top20' | 'selected') => {
    if (!activeList || activeList.items.length === 0) return;
    setError('');
    let ids: number[] = [];
    let limitTop: number | undefined;
    if (scope === 'selected') {
      ids = selectedIds;
      if (ids.length === 0) {
        setError('请先勾选至少 1 本书籍，或直接使用「整榜 Top 10 / Top 20 拆书」');
        return;
      }
    } else if (scope === 'top10') {
      ids = activeList.items.slice(0, 10).map((i) => i.id);
      limitTop = 10;
    } else {
      ids = activeList.items.slice(0, 20).map((i) => i.id);
      limitTop = 20;
    }

    try {
      const started = await trendsApi.batchDeconstructList(activeList.id, {
        item_ids: ids,
        top_n: limitTop,
        chapter_count: effectiveChapters,
        try_online_fetch: tryOnlineFetch,
        auto_trend_report: autoTrendReport,
      });
      setBatchJob({
        job_id: started.job_id,
        list_id: activeList.id,
        stage: 'running',
        progress: 2,
        completed: 0,
        failed: 0,
        total: started.total,
        chapter_count: started.chapter_count,
        detail: `已启动 ${started.total} 本书（前 ${started.chapter_count} 章）批量拆书...`,
      });
      pollBatchJob(started.job_id, activeList.id);
    } catch (err) {
      setError((err as Error).message);
    }
  };

  const handleAnalyze = async () => {
    if (!activeList) return;
    const ids = selectedIds.length > 0 ? selectedIds : activeList.items.map((i) => i.id);
    if (ids.length === 0) return;
    setAnalyzing(true);
    setError('');
    try {
      const res = await trendsApi.analyzeBooks(ids, activeList.id, true);
      await loadWindReports();
      if (res.wind_report_id) {
        setExpandedWindIds((prev) => ({ ...prev, [res.wind_report_id!]: true }));
      }
      if (res.report) {
        setReport(res.report);
      }
      showToast(`已加入队列生成「${res.title || activeList.source_name}」，可继续切换其他榜单并发生成`);
    } catch (err) {
      setError((err as Error).message);
    } finally {
      setAnalyzing(false);
    }
  };

  // O(1) lookup index for bookReports scoped by platform (+ self-imported local_rag fallback)
  const reportIndex = useMemo(() => {
    const normTitle = (t?: string) => (t || '').replace(/[《》【】\[\]\s：:·\-—_]+/g, '').trim().toLowerCase();
    const byPlatBookId = new Map<string, BookDeconstructReportRecord>();
    const byPlatTitle = new Map<string, BookDeconstructReportRecord>();
    const byLocalTitle = new Map<string, BookDeconstructReportRecord>();
    for (const r of bookReports) {
      const plat = (r.platform || 'custom').trim().toLowerCase();
      if (r.book_id && plat && !byPlatBookId.has(`${plat}:${r.book_id}`)) {
        byPlatBookId.set(`${plat}:${r.book_id}`, r);
      }
      const nt = normTitle(r.title);
      if (nt) {
        if (!byPlatTitle.has(`${plat}:${nt}`)) byPlatTitle.set(`${plat}:${nt}`, r);
        if (plat === 'local_rag' && !byLocalTitle.has(nt)) byLocalTitle.set(nt, r);
      }
    }
    return { normTitle, byPlatBookId, byPlatTitle, byLocalTitle };
  }, [bookReports]);

  const findBookReportForItem = useCallback(
    (it: RankItem): BookDeconstructReportRecord | undefined => {
      const fallbackPlat =
        platformTab === 'search'
          ? searchPlatform
          : platformTab === 'fanqie_app' || platformTab === 'drought'
            ? 'fanqie'
            : platformTab;
      const plat = (activeList?.platform || fallbackPlat || 'custom').trim().toLowerCase();
      if (it.book_id) {
        const byId = reportIndex.byPlatBookId.get(`${plat}:${it.book_id}`);
        if (byId) return byId;
      }
      const nt = reportIndex.normTitle(it.title);
      if (nt) {
        return reportIndex.byPlatTitle.get(`${plat}:${nt}`) || reportIndex.byLocalTitle.get(nt);
      }
      return undefined;
    },
    [reportIndex, activeList?.platform, platformTab, searchPlatform]
  );

  const inspectedRecord = useMemo<BookDeconstructReportRecord | null>(
    () => (inspectReportId !== null ? bookReports.find((r) => r.id === inspectReportId) || null : null),
    [inspectReportId, bookReports]
  );

  useEffect(() => {
    if (inspectReportId === null) return;
    const existing = bookReports.find((r) => r.id === inspectReportId);
    if (existing && (existing.report_json || existing.status !== 'completed')) return;
    let cancelled = false;
    trendsApi
      .getBookReport(inspectReportId)
      .then((full) => {
        if (cancelled || !mountedRef.current) return;
        setBookReports((prev) => prev.map((r) => (r.id === full.id ? full : r)));
      })
      .catch(() => {});
    return () => {
      cancelled = true;
    };
  }, [inspectReportId]);
  const inspectedItem = useMemo<RankItem | null>(
    () =>
      !inspectedRecord && inspectItemId !== null && activeList
        ? activeList.items.find((x) => x.id === inspectItemId) || null
        : null,
    [inspectedRecord, inspectItemId, activeList]
  );
  const inspectedReport = useMemo<RankBookDeconstructReport | null>(
    () =>
      inspectedRecord
        ? parseReportJson(inspectedRecord.report_json)
        : inspectedItem
          ? parseReportJson(inspectedItem.deconstruct_report)
          : null,
    [inspectedRecord, inspectedItem]
  );
  const inspectedTitle = inspectedRecord?.title || inspectedItem?.title || '';
  const inspectedAuthor = inspectedRecord?.author || inspectedItem?.author || '未知作者';
  const inspectedCategory = inspectedRecord?.category || inspectedItem?.category || '未分类';

  const isFanqieMode = platformTab === 'fanqie';
  const isFanqieAppMode = platformTab === 'fanqie_app';
  const isQidianMode = platformTab === 'qidian';
  const isSearchMode = platformTab === 'search';
  const isDroughtMode = platformTab === 'drought';
  const isFanqieFamily = isFanqieMode || isFanqieAppMode || isDroughtMode;
  const activeFqAppBoardDef = useMemo(
    () => FANQIE_APP_BOARDS.find((b) => b.algo_type === fqAppAlgoType) || FANQIE_APP_BOARDS[0],
    [fqAppAlgoType]
  );
  const isFanqieAppAuthorRank = isFanqieAppMode && Boolean(activeFqAppBoardDef.is_author_rank);
  const visibleTopItems = useMemo(() => {
    const cap = isFanqieAppAuthorRank ? 50 : topN;
    return (activeList?.items || []).slice(0, cap);
  }, [activeList, topN, isFanqieAppAuthorRank]);
  const deconstructedCount = useMemo(
    () =>
      visibleTopItems.filter((i) => {
        const rec = findBookReportForItem(i);
        return Boolean(
          (rec && rec.status === 'done' && rec.report_json) ||
            (i.deconstruct_report && i.deconstruct_report.trim())
        );
      }).length,
    [visibleTopItems, findBookReportForItem]
  );

  const filteredItems = useMemo(() => {
    const q = bookSearch.trim().toLowerCase();
    return visibleTopItems.filter((it) => {
      if (onlyDeconstructed) {
        const rec = findBookReportForItem(it);
        if (!(rec && rec.status === 'done' && rec.report_json) && !it.deconstruct_report) return false;
      }
      if (!q) return true;
      return (
        it.title.toLowerCase().includes(q) ||
        (it.author || '').toLowerCase().includes(q) ||
        (it.category || '').toLowerCase().includes(q) ||
        (it.synopsis || '').toLowerCase().includes(q)
      );
    });
  }, [visibleTopItems, onlyDeconstructed, bookSearch, findBookReportForItem]);

  const filteredReports = useMemo(() => {
    const q = reportQuery.trim().toLowerCase();
    return bookReports.filter((r) => {
      if (reportPlatformFilter !== 'all' && r.platform !== reportPlatformFilter) return false;
      if (reportStatusFilter !== 'all' && r.status !== reportStatusFilter) return false;
      if (!q) return true;
      return (
        r.title.toLowerCase().includes(q) ||
        (r.author || '').toLowerCase().includes(q) ||
        (r.category || '').toLowerCase().includes(q)
      );
    });
  }, [bookReports, reportPlatformFilter, reportStatusFilter, reportQuery]);

  const filteredWindReports = useMemo(() => {
    const q = windQuery.trim().toLowerCase();
    return windReports.filter((w) => {
      if (windPlatformFilter !== 'all' && w.platform !== windPlatformFilter) return false;
      if (!q) return true;
      return (
        w.title.toLowerCase().includes(q) ||
        (w.category_name || '').toLowerCase().includes(q) ||
        (w.report_md || '').toLowerCase().includes(q)
      );
    });
  }, [windReports, windPlatformFilter, windQuery]);

  const effectivePlatform: 'fanqie' | 'qidian' | 'custom' =
    isFanqieMode || isFanqieAppMode
      ? 'fanqie'
      : isQidianMode
        ? 'qidian'
        : activeList?.platform === 'qidian' || activeList?.platform === 'fanqie'
          ? activeList.platform
          : isSearchMode
            ? searchPlatform
            : 'custom';
  const useFanqieCardStyle = effectivePlatform === 'fanqie';
  const useQidianCardStyle = effectivePlatform === 'qidian';
  const searchPreviewUrl = searchKeyword.trim()
    ? (() => {
        const rawU = buildSearchBoard(searchPlatform, searchKeyword).url;
        try {
          return decodeURIComponent(rawU);
        } catch {
          return rawU;
        }
      })()
    : searchPlatform === 'qidian'
      ? `${_QD}/so/关键词.html`
      : `${_FQ}/search/关键词`;
  const activeSearchMeta = useMemo(() => {
    const meta = activeList?.search_meta;
    if (meta && (meta.groups?.length || meta.sorts?.length)) return meta;
    return null;
  }, [activeList?.search_meta]);
  const externalBoardHref = useMemo(() => {
    const raw = activeList?.url || url;
    if (raw.includes('fanqienovel.com/search/')) {
      return raw.split('?')[0];
    }
    if (raw.includes('qidian.com/so/') && /[?&](?:qd_sort|qd_f_)/.test(raw)) {
      try {
        const u = new URL(raw);
        for (const k of Array.from(u.searchParams.keys())) {
          if (k === 'qd_sort' || k.startsWith('qd_f_')) {
            u.searchParams.delete(k);
          }
        }
        return u.toString();
      } catch {
        return raw.split('?')[0];
      }
    }
    return raw;
  }, [activeList?.url, url]);

  return (
    <>
    <div className="h-full flex flex-col overflow-hidden bg-slate-950">
      {/* Top Bar: View Mode (Live Boards vs Reports/Progress) + Platform Switcher */}
      <div className="border-b border-slate-800 bg-slate-900 px-6 py-3 shrink-0">
        <div className="max-w-6xl mx-auto flex flex-wrap items-center justify-between gap-3">
          <div className="flex items-center gap-3 flex-wrap">
            {/* Primary Sub-Mode Switcher */}
            <div className="inline-flex rounded-lg border border-slate-800 bg-slate-950 p-0.5">
              <button
                type="button"
                onClick={() => setViewMode('boards')}
                className={`inline-flex items-center gap-1.5 rounded-md px-3 py-1.5 text-xs transition cursor-pointer ${
                  viewMode === 'boards'
                    ? 'bg-slate-100 text-slate-950 font-semibold shadow-xs'
                    : 'text-slate-400 hover:text-slate-100'
                }`}
              >
                <Flame className="w-3.5 h-3.5" />
                实时榜单
              </button>
              <button
                type="button"
                onClick={() => {
                  setViewMode('reports');
                  loadBookReports().catch(() => {});
                }}
                className={`inline-flex items-center gap-1.5 rounded-md px-3 py-1.5 text-xs transition cursor-pointer ${
                  viewMode === 'reports'
                    ? 'bg-slate-100 text-slate-950 font-semibold shadow-xs'
                    : 'text-slate-400 hover:text-slate-100'
                }`}
              >
                <BookOpen className="w-3.5 h-3.5" />
                <span>拆书报告与进度</span>
                {runningReportsCount > 0 ? (
                  <span className="inline-flex items-center gap-1 rounded-full bg-amber-500/20 text-amber-400 px-1.5 py-0.2 text-[10px] font-semibold tabular-nums">
                    <Loader2 className="w-2.5 h-2.5 animate-spin" />
                    {runningReportsCount}
                  </span>
                ) : (
                  <span className="rounded-full bg-slate-800 text-slate-400 px-1.5 py-0.2 text-[10px] tabular-nums">
                    {bookReports.length}
                  </span>
                )}
              </button>
              <button
                type="button"
                onClick={() => {
                  setViewMode('wind');
                  loadWindReports().catch(() => {});
                }}
                className={`inline-flex items-center gap-1.5 rounded-md px-3 py-1.5 text-xs transition cursor-pointer ${
                  viewMode === 'wind'
                    ? 'bg-slate-100 text-slate-950 font-semibold shadow-xs'
                    : 'text-slate-400 hover:text-slate-100'
                }`}
              >
                <TrendingUp className="w-3.5 h-3.5" />
                <span>榜单风向</span>
                {runningWindCount > 0 ? (
                  <span className="inline-flex items-center gap-1 rounded-full bg-amber-500/20 text-amber-400 px-1.5 py-0.2 text-[10px] font-semibold tabular-nums">
                    <Loader2 className="w-2.5 h-2.5 animate-spin" />
                    {runningWindCount}
                  </span>
                ) : (
                  <span className="rounded-full bg-slate-800 text-slate-400 px-1.5 py-0.2 text-[10px] tabular-nums">
                    {windReports.length}
                  </span>
                )}
              </button>
              <button
                type="button"
                onClick={() => setViewMode('intel')}
                className={`inline-flex items-center gap-1.5 rounded-md px-3 py-1.5 text-xs transition cursor-pointer ${
                  viewMode === 'intel'
                    ? 'bg-slate-100 text-slate-950 font-semibold shadow-xs'
                    : 'text-slate-400 hover:text-slate-100'
                }`}
              >
                <Compass className="w-3.5 h-3.5" />
                <span>数据洞察</span>
              </button>
            </div>

            {/* Platform Switcher (shown in Live Boards mode) */}
            {viewMode === 'boards' && (
              <div className="inline-flex rounded-lg border border-slate-800 bg-slate-950 p-0.5">
                <button
                  type="button"
                  onClick={() => {
                    if (!isFanqieFamily) {
                      switchPlatform('fanqie');
                    }
                  }}
                  className={`inline-flex items-center gap-1.5 rounded-md px-3 py-1.5 text-xs transition cursor-pointer ${
                    isFanqieFamily
                      ? 'bg-[#fa6725] text-white font-semibold shadow-xs'
                      : 'text-slate-400 hover:text-slate-100'
                  }`}
                >
                  番茄小说网
                </button>
                <button
                  type="button"
                  onClick={() => switchPlatform('qidian')}
                  className={`inline-flex items-center gap-1.5 rounded-md px-3 py-1.5 text-xs transition cursor-pointer ${
                    isQidianMode
                      ? 'bg-[#bf2c24] text-white font-semibold shadow-xs'
                      : 'text-slate-400 hover:text-slate-100'
                  }`}
                >
                  起点中文网
                </button>
                <button
                  type="button"
                  onClick={() => setPlatformTab('custom')}
                  className={`inline-flex items-center gap-1.5 rounded-md px-2.5 py-1.5 text-xs transition cursor-pointer ${
                    platformTab === 'custom'
                      ? 'bg-slate-800 text-slate-100 font-semibold shadow-xs'
                      : 'text-slate-400 hover:text-slate-100'
                  }`}
                >
                  自定义链接
                </button>
                <button
                  type="button"
                  onClick={openSearchTab}
                  className={`inline-flex items-center gap-1.5 rounded-md px-2.5 py-1.5 text-xs transition cursor-pointer ${
                    isSearchMode
                      ? 'bg-slate-800 text-slate-100 font-semibold shadow-xs'
                      : 'text-slate-400 hover:text-slate-100'
                  }`}
                >
                  <Search className="w-3.5 h-3.5" />
                  搜索榜单
                </button>
              </div>
            )}

            {error && <span className="text-xs text-rose-400">{error}</span>}
            {toast && <span className="text-xs text-emerald-400">{toast}</span>}
          </div>

          {viewMode === 'boards' && !isDroughtMode ? (
            <div className="flex items-center gap-2 flex-wrap">
              <div className="relative">
                <Search className="w-3.5 h-3.5 text-slate-500 absolute left-3 top-1/2 -translate-y-1/2 pointer-events-none" />
                <input
                  type="text"
                  value={bookSearch}
                  onChange={(e) => setBookSearch(e.target.value)}
                  placeholder="请输入书名或作者名"
                  className="w-44 rounded-full border border-slate-800 bg-slate-950 pl-8 pr-3 py-1.5 text-xs text-slate-100 placeholder:text-slate-500"
                />
              </div>

              <div className="inline-flex rounded-lg border border-slate-800 bg-slate-950 p-0.5">
                {(isFanqieAppMode ? [10, 20, 30] : [10, 20]).map((n) => (
                  <button
                    key={n}
                    type="button"
                    onClick={() => handleChangeTopN(n)}
                    className={`rounded-md px-2 py-1 text-[11px] tabular-nums transition cursor-pointer ${
                      topN === n ? 'bg-slate-100 text-slate-950 font-semibold' : 'text-slate-400 hover:text-slate-100'
                    }`}
                  >
                    Top {n}
                  </button>
                ))}
              </div>

              <button
                type="button"
                onClick={handleSyncCategories}
                disabled={syncingCats}
                title={catUpdatedAt ? `上次分类同步：${catUpdatedAt}（后端每 24 小时自动更新）` : '从起点/番茄官网同步最新子分类'}
                className="inline-flex items-center gap-1 rounded-lg border border-slate-800 bg-slate-950 px-2.5 py-1.5 text-xs text-slate-300 hover:text-slate-100 hover:border-slate-700 disabled:opacity-50 transition cursor-pointer"
              >
                {syncingCats ? <Loader2 className="w-3.5 h-3.5 animate-spin" /> : <TrendingUp className="w-3.5 h-3.5" />}
                同步分类
              </button>

              <button
                type="button"
                onClick={() => {
                  if (isFanqieAppMode) {
                    openFanqieAppBoard(fqAppAlgoType, fqAppCategoryId, fqAppGender, true);
                    return;
                  }
                  if (isSearchMode) {
                    const curKw = extractKeywordFromSearchUrl(url);
                    const sameSearch =
                      isSearchBoardUrl(url) &&
                      curKw.trim() === searchKeyword.trim() &&
                      ((searchPlatform === 'qidian' && url.includes('qidian.com')) ||
                        (searchPlatform === 'fanqie' && url.includes('fanqienovel.com')));
                    if (sameSearch) {
                      void doScanUrl(sourceName, url, searchPlatform, topN, true);
                      return;
                    }
                    if (searchKeyword.trim()) {
                      runSearchBoard(searchPlatform, searchKeyword);
                      return;
                    }
                  }
                  void doScanUrl(sourceName, url, resolveFetchPlatform(), topN, true);
                }}
                disabled={isCurrentFetching}
                className="inline-flex items-center gap-1.5 rounded-lg border border-slate-800 bg-slate-950 px-3 py-1.5 text-xs font-medium text-slate-200 hover:border-slate-700 disabled:opacity-50 transition cursor-pointer"
              >
                {isCurrentFetching ? <Loader2 className="w-3.5 h-3.5 animate-spin" /> : <RefreshCw className="w-3.5 h-3.5" />}
                {isCurrentFetching ? '刷新中...' : '刷新榜单'}
              </button>

              <button
                type="button"
                onClick={() => setHistoryOpen((v) => !v)}
                className={`inline-flex items-center gap-1.5 rounded-lg border px-2.5 py-1.5 text-xs transition cursor-pointer ${
                  historyOpen
                    ? 'border-slate-100 bg-slate-100 text-slate-950 font-semibold'
                    : 'border-slate-800 bg-slate-950 text-slate-300 hover:border-slate-700'
                }`}
              >
                <Clock className="w-3.5 h-3.5" />
                历史 ({lists.length})
              </button>
            </div>
          ) : viewMode === 'reports' || viewMode === 'wind' ? (
            <div className="flex items-center gap-2">
              <button
                type="button"
                onClick={() => (viewMode === 'wind' ? loadWindReports() : loadBookReports())}
                className="inline-flex items-center gap-1.5 rounded-lg border border-slate-800 bg-slate-950 px-3 py-1.5 text-xs text-slate-200 hover:border-slate-700 transition cursor-pointer"
              >
                <RefreshCw className="w-3.5 h-3.5" />
                刷新列表
              </button>
            </div>
          ) : null}
        </div>

        {/* Fanqie Sub-Category Bar: 网页端榜单 | 番茄APP榜单 | 番茄书荒广场 */}
        {viewMode === 'boards' && isFanqieFamily && (
          <div className="max-w-6xl mx-auto mt-2.5 pt-2.5 border-t border-slate-800/70 flex flex-wrap items-center gap-2">
            <span className="text-[11px] font-medium text-slate-500">番茄专区：</span>
            <div className="inline-flex items-center rounded-lg border border-slate-800 bg-slate-950 p-0.5 gap-0.5">
              <button
                type="button"
                onClick={() => switchPlatform('fanqie')}
                className={`inline-flex items-center gap-1.5 rounded-md px-2.5 py-1 text-xs transition cursor-pointer ${
                  isFanqieMode
                    ? 'bg-[#fa6725]/15 text-[#fa6725] font-semibold border border-[#fa6725]/35'
                    : 'text-slate-400 hover:text-slate-100 border border-transparent'
                }`}
              >
                <Globe className="w-3.5 h-3.5" />
                网页端榜单
              </button>
              <button
                type="button"
                onClick={() => openFanqieAppBoard(fqAppAlgoType, fqAppCategoryId, fqAppGender, false)}
                className={`inline-flex items-center gap-1.5 rounded-md px-2.5 py-1 text-xs transition cursor-pointer ${
                  isFanqieAppMode
                    ? 'bg-[#fa6725]/15 text-[#fa6725] font-semibold border border-[#fa6725]/35'
                    : 'text-slate-400 hover:text-slate-100 border border-transparent'
                }`}
              >
                <Layers className="w-3.5 h-3.5" />
                番茄APP榜单
              </button>
              <button
                type="button"
                onClick={() => {
                  setPlatformTab('drought');
                  setError('');
                }}
                className={`inline-flex items-center gap-1.5 rounded-md px-2.5 py-1 text-xs transition cursor-pointer ${
                  isDroughtMode
                    ? 'bg-[#fa6725]/15 text-[#fa6725] font-semibold border border-[#fa6725]/35'
                    : 'text-slate-400 hover:text-slate-100 border border-transparent'
                }`}
              >
                <Flame className="w-3.5 h-3.5" />
                番茄书荒广场
              </button>
            </div>
          </div>
        )}

        {/* Search Board Bar (Keyword -> Qidian /so/{kw}.html or Fanqie /search/{kw}) */}
        {viewMode === 'boards' && isSearchMode && (
          <form onSubmit={handleSearchBoardSubmit} className="max-w-6xl mx-auto mt-3 space-y-1.5">
            <div className="flex flex-wrap items-center gap-2">
              <div className="inline-flex rounded-lg border border-slate-800 bg-slate-950 p-0.5 shrink-0">
                <button
                  type="button"
                  onClick={() => setSearchPlatform('fanqie')}
                  className={`rounded-md px-2.5 py-1 text-xs transition cursor-pointer ${
                    searchPlatform === 'fanqie'
                      ? 'bg-[#fa6725] text-white font-semibold shadow-xs'
                      : 'text-slate-400 hover:text-slate-100'
                  }`}
                >
                  番茄小说网
                </button>
                <button
                  type="button"
                  onClick={() => setSearchPlatform('qidian')}
                  className={`rounded-md px-2.5 py-1 text-xs transition cursor-pointer ${
                    searchPlatform === 'qidian'
                      ? 'bg-[#bf2c24] text-white font-semibold shadow-xs'
                      : 'text-slate-400 hover:text-slate-100'
                  }`}
                >
                  起点中文网
                </button>
              </div>
              <div className="relative flex-1 min-w-64">
                <Search className="w-3.5 h-3.5 text-slate-500 absolute left-3 top-1/2 -translate-y-1/2 pointer-events-none" />
                <input
                  type="text"
                  autoFocus
                  value={searchKeyword}
                  onChange={(e) => setSearchKeyword(e.target.value)}
                  placeholder="输入题材或关键词（如：克苏鲁、苟道修仙、规则怪谈、高武、系统）..."
                  className="w-full rounded-lg border border-slate-800 bg-slate-950 pl-8 pr-8 py-1.5 text-xs text-slate-100 placeholder:text-slate-500"
                />
                {searchKeyword && (
                  <button
                    type="button"
                    onClick={() => setSearchKeyword('')}
                    className="absolute right-2.5 top-1/2 -translate-y-1/2 text-slate-500 hover:text-slate-200 cursor-pointer"
                    title="清空关键词"
                  >
                    <X className="w-3.5 h-3.5" />
                  </button>
                )}
              </div>
              <button
                type="submit"
                disabled={isCurrentFetching || !searchKeyword.trim()}
                className={`inline-flex items-center gap-1.5 rounded-lg px-4 py-1.5 text-xs font-semibold text-white hover:opacity-90 disabled:opacity-50 transition cursor-pointer ${
                  searchPlatform === 'qidian' ? 'bg-[#bf2c24]' : 'bg-[#fa6725]'
                }`}
              >
                {isCurrentFetching ? <Loader2 className="w-3.5 h-3.5 animate-spin" /> : <Search className="w-3.5 h-3.5" />}
                搜索榜单 Top {topN}
              </button>
            </div>
            <div className="flex items-center justify-between gap-2 text-[11px] text-slate-500 px-0.5">
              <span className="truncate font-mono">目标链接：{searchPreviewUrl}</span>
              <span className="shrink-0">抓取后可勾选多本批量拆书或点「生成榜单风向」提炼主流写法</span>
            </div>
          </form>
        )}

        {/* Custom URL Bar */}
        {viewMode === 'boards' && platformTab === 'custom' && (
          <form onSubmit={handleFetch} className="max-w-6xl mx-auto mt-3 flex flex-wrap items-center gap-2">
            <input
              type="text"
              value={sourceName}
              onChange={(e) => setSourceName(e.target.value)}
              placeholder="榜单名称"
              className="w-40 rounded-lg border border-slate-800 bg-slate-950 px-3 py-1.5 text-xs text-slate-100 placeholder:text-slate-500"
            />
            <div className="relative flex-1 min-w-64">
              <Globe className="w-3.5 h-3.5 text-slate-500 absolute left-3 top-1/2 -translate-y-1/2 pointer-events-none" />
              <input
                type="url"
                required
                value={url}
                onChange={(e) => setUrl(e.target.value)}
                placeholder="输入任意起点/番茄或公开小说榜单链接 https://..."
                className="w-full rounded-lg border border-slate-800 bg-slate-950 pl-8 pr-3 py-1.5 text-xs text-slate-100 placeholder:text-slate-500 font-mono"
              />
            </div>
            <button
              type="submit"
              disabled={isCurrentFetching}
              className="inline-flex items-center gap-1.5 rounded-lg bg-slate-100 px-4 py-1.5 text-xs font-semibold text-slate-950 hover:opacity-90 disabled:opacity-50 transition cursor-pointer"
            >
              {isCurrentFetching ? <Loader2 className="w-3.5 h-3.5 animate-spin" /> : <Globe className="w-3.5 h-3.5" />}
              打开榜单 Top {topN}
            </button>
          </form>
        )}
      </div>

      {/* ==================== VIEW 4: MARKET DATA INTELLIGENCE ==================== */}
      {viewMode === 'intel' ? (
        <div className="flex-1 min-h-0 overflow-y-auto px-4 md:px-6 py-5 pb-12">
          <MarketIntelPanel
            onToast={showToast}
            onJumpToSearch={(plat, kw) => {
              setViewMode('boards');
              setPlatformTab('search');
              setSearchPlatform(plat);
              setSearchKeyword(kw);
              runSearchBoard(plat, kw);
            }}
          />
        </div>
      ) : viewMode === 'wind' ? (
        <div className="flex-1 min-h-0 overflow-y-auto px-4 md:px-6 py-5">
          <div className="max-w-6xl mx-auto space-y-4 pb-10">
            <div className="rounded-xl border border-slate-800 bg-slate-900 p-4 flex flex-wrap items-center justify-between gap-3">
              <div className="flex flex-wrap items-center gap-2.5 text-xs">
                <div className="inline-flex rounded-lg border border-slate-800 bg-slate-950 p-0.5 text-xs">
                  {(
                    [
                      ['all', '全部平台'],
                      ['qidian', '起点'],
                      ['fanqie', '番茄'],
                      ['custom', '其他'],
                    ] as const
                  ).map(([k, lbl]) => (
                    <button
                      key={k}
                      type="button"
                      onClick={() => setWindPlatformFilter(k)}
                      className={`rounded-md px-2.5 py-1 text-xs transition cursor-pointer ${
                        windPlatformFilter === k
                          ? 'bg-slate-100 text-slate-950 font-semibold'
                          : 'text-slate-400 hover:text-slate-100'
                      }`}
                    >
                      {lbl}
                    </button>
                  ))}
                </div>

                {filteredWindReports.length > 0 && (
                  <>
                    <button
                      type="button"
                      onClick={() => {
                        const visibleIds = filteredWindReports.map((w) => w.id);
                        const allSelected =
                          visibleIds.length > 0 && visibleIds.every((id) => selectedWindIds.includes(id));
                        setSelectedWindIds(allSelected ? [] : visibleIds);
                      }}
                      className="inline-flex items-center gap-1.5 rounded-lg border border-slate-800 bg-slate-950 px-2.5 py-1.5 text-xs text-slate-300 hover:text-slate-100 hover:border-slate-700 transition cursor-pointer"
                    >
                      <span
                        className={`w-3.5 h-3.5 rounded flex items-center justify-center border transition ${
                          filteredWindReports.length > 0 &&
                          filteredWindReports.every((w) => selectedWindIds.includes(w.id))
                            ? 'bg-slate-100 border-slate-100 text-slate-950'
                            : 'border-slate-700 bg-slate-900'
                        }`}
                      >
                        {filteredWindReports.length > 0 &&
                          filteredWindReports.every((w) => selectedWindIds.includes(w.id)) && (
                            <Check className="w-2.5 h-2.5" />
                          )}
                      </span>
                      <span>
                        全选 ({selectedWindIds.filter((id) => filteredWindReports.some((w) => w.id === id)).length}/
                        {filteredWindReports.length})
                      </span>
                    </button>

                    {selectedWindIds.length > 0 && (
                      <button
                        type="button"
                        disabled={batchDeletingWinds}
                        onClick={async () => {
                          setBatchDeletingWinds(true);
                          try {
                            const res = await trendsApi.batchDeleteWindReports(selectedWindIds);
                            setSelectedWindIds([]);
                            await loadWindReports();
                            showToast(`已批量删除 ${res.deleted} 份榜单风向报告`);
                          } catch (err) {
                            setError(`批量删除失败：${(err as Error).message}`);
                          } finally {
                            setBatchDeletingWinds(false);
                          }
                        }}
                        className="inline-flex items-center gap-1 rounded-lg border border-rose-500/35 bg-rose-500/10 px-2.5 py-1.5 text-xs font-medium text-rose-400 hover:bg-rose-500/20 disabled:opacity-50 transition cursor-pointer"
                      >
                        {batchDeletingWinds ? (
                          <Loader2 className="w-3.5 h-3.5 animate-spin" />
                        ) : (
                          <Trash2 className="w-3.5 h-3.5" />
                        )}
                        批量删除 ({selectedWindIds.length})
                      </button>
                    )}
                  </>
                )}
              </div>

              <div className="relative">
                <Search className="w-3.5 h-3.5 text-slate-500 absolute left-3 top-1/2 -translate-y-1/2 pointer-events-none" />
                <input
                  type="text"
                  value={windQuery}
                  onChange={(e) => setWindQuery(e.target.value)}
                  placeholder="搜索风向名称、分类或关键词..."
                  className="w-64 rounded-lg border border-slate-800 bg-slate-950 pl-8 pr-3 py-1.5 text-xs text-slate-100 placeholder:text-slate-500"
                />
              </div>
            </div>

            {filteredWindReports.length === 0 ? (
              <div className="rounded-xl border border-dashed border-slate-800 bg-slate-900/40 py-16 text-center space-y-2">
                <div className="text-sm font-medium text-slate-200">暂无已保存的榜单风向报告</div>
                <div className="text-xs text-slate-500">
                  在「实时榜单」点击「生成榜单风向」，报告会自动以「平台-分类-日期」命名并持久化保存在这里。
                </div>
              </div>
            ) : (
              <div className="space-y-3">
                {filteredWindReports.map((w) => {
                  const isRunning = w.status === 'running';
                  const isErr = w.status === 'error';
                  const isOpen = Boolean(expandedWindIds[w.id]);
                  const toggleOpen = () => {
                    const willOpen = !isOpen;
                    setExpandedWindIds((prev) => ({ ...prev, [w.id]: willOpen }));
                    if (willOpen && !w.report_md && w.status === 'completed') {
                      trendsApi
                        .getWindReport(w.id)
                        .then((full) => {
                          if (!mountedRef.current) return;
                          setWindReports((prev) => prev.map((item) => (item.id === full.id ? full : item)));
                        })
                        .catch(() => {});
                    }
                  };
                  const isEditing = editingWindId === w.id;
                  const platName =
                    w.platform === 'qidian' ? '起点中文网' : w.platform === 'fanqie' ? '番茄小说' : '自定义';
                  const windChecked = selectedWindIds.includes(w.id);

                  return (
                    <div
                      key={w.id}
                      className={`rounded-xl border bg-slate-900 overflow-hidden transition ${
                        windChecked ? 'border-slate-500' : 'border-slate-800'
                      }`}
                    >
                      <div className="px-4 py-3.5 flex flex-wrap items-center justify-between gap-3">
                        <div className="min-w-0 flex-1 flex items-start gap-3">
                          <button
                            type="button"
                            onClick={() =>
                              setSelectedWindIds((prev) =>
                                prev.includes(w.id) ? prev.filter((x) => x !== w.id) : [...prev, w.id]
                              )
                            }
                            title={windChecked ? '取消勾选' : '勾选以批量删除'}
                            className={`mt-0.5 w-4 h-4 rounded flex items-center justify-center border shrink-0 transition cursor-pointer ${
                              windChecked
                                ? 'bg-slate-100 border-slate-100 text-slate-950'
                                : 'border-slate-700 bg-slate-950 hover:border-slate-500'
                            }`}
                          >
                            {windChecked && <Check className="w-3 h-3" />}
                          </button>
                          <div className="min-w-0 flex-1 space-y-1">
                          <div className="flex items-center gap-2 flex-wrap">
                            {isEditing ? (
                              <form
                                onSubmit={async (e) => {
                                  e.preventDefault();
                                  if (!editingWindTitle.trim()) return;
                                  try {
                                    await trendsApi.renameWindReport(w.id, editingWindTitle.trim());
                                    setEditingWindId(null);
                                    await loadWindReports();
                                  } catch (err) {
                                    setError((err as Error).message);
                                  }
                                }}
                                className="inline-flex items-center gap-1.5"
                              >
                                <input
                                  type="text"
                                  autoFocus
                                  value={editingWindTitle}
                                  onChange={(e) => setEditingWindTitle(e.target.value)}
                                  className="w-64 rounded border border-slate-700 bg-slate-950 px-2 py-0.5 text-xs text-slate-100"
                                />
                                <button
                                  type="submit"
                                  className="rounded bg-slate-100 px-2 py-0.5 text-[11px] font-semibold text-slate-950 cursor-pointer"
                                >
                                  保存
                                </button>
                                <button
                                  type="button"
                                  onClick={() => setEditingWindId(null)}
                                  className="text-[11px] text-slate-400 hover:text-slate-100 cursor-pointer"
                                >
                                  取消
                                </button>
                              </form>
                            ) : (
                              <>
                                <span
                                  onClick={() => !isRunning && toggleOpen()}
                                  className="text-sm font-bold text-slate-100 cursor-pointer hover:underline truncate"
                                >
                                  {w.title}
                                </span>
                                <button
                                  type="button"
                                  onClick={() => {
                                    setEditingWindId(w.id);
                                    setEditingWindTitle(w.title);
                                  }}
                                  className="text-slate-500 hover:text-slate-200 transition cursor-pointer"
                                  title="重命名"
                                >
                                  <Pencil className="w-3 h-3" />
                                </button>
                              </>
                            )}
                            <span
                              className={`rounded px-1.5 py-0.5 text-[10px] font-medium ${
                                w.platform === 'qidian'
                                  ? 'bg-[#bf2c24]/15 text-[#bf2c24]'
                                  : w.platform === 'fanqie'
                                    ? 'bg-[#fa6725]/15 text-[#fa6725]'
                                    : 'bg-slate-800 text-slate-300'
                              }`}
                            >
                              {platName}
                            </span>
                            {isRunning && (
                              <span className="inline-flex items-center gap-1 rounded border border-amber-500/30 bg-amber-500/10 px-2 py-0.5 text-[10px] text-amber-400">
                                <Loader2 className="w-2.5 h-2.5 animate-spin" />
                                生成中 {w.progress || 20}%
                              </span>
                            )}
                            {isErr && (
                              <span className="rounded border border-rose-500/30 bg-rose-500/10 px-2 py-0.5 text-[10px] text-rose-400">
                                生成失败
                              </span>
                            )}
                          </div>
                          <div className="text-[11px] text-slate-500 tabular-nums">
                            {isRunning
                              ? w.progress_detail || '正在汇总榜单数据生成风向报告...'
                              : `样本 ${w.book_count} 本（已深度拆书 ${w.deconstructed_count} 本） · 生成于 ${w.created_at}`}
                          </div>
                          {isRunning && (
                            <div className="h-1.5 w-full max-w-md rounded-full bg-slate-800 overflow-hidden mt-1">
                              <div
                                className="h-full bg-slate-100 transition-all duration-300"
                                style={{ width: `${Math.max(10, w.progress || 20)}%` }}
                              />
                            </div>
                          )}
                          {isErr && w.error_msg && (
                            <div className="text-xs text-rose-400 pt-0.5">{w.error_msg}</div>
                          )}
                          </div>
                        </div>

                        <div className="flex items-center gap-2 shrink-0">
                          {!isRunning && w.report_md && (
                            <>
                              <button
                                type="button"
                                onClick={() => {
                                  navigator.clipboard.writeText(w.report_md);
                                  setCopiedWindId(w.id);
                                  setTimeout(() => setCopiedWindId(null), 2000);
                                }}
                                className="inline-flex items-center gap-1 rounded-lg border border-slate-800 bg-slate-950 px-2.5 py-1 text-xs text-slate-300 hover:text-slate-100 cursor-pointer"
                              >
                                <Copy className="w-3 h-3" />
                                {copiedWindId === w.id ? '已复制' : '复制'}
                              </button>
                              <button
                                type="button"
                                onClick={toggleOpen}
                                className="inline-flex items-center gap-1 rounded-lg border border-slate-800 bg-slate-950 px-2.5 py-1 text-xs text-slate-200 hover:border-slate-700 cursor-pointer"
                              >
                                {isOpen ? (
                                  <>
                                    <ChevronUp className="w-3.5 h-3.5" /> 收起
                                  </>
                                ) : (
                                  <>
                                    <ChevronDown className="w-3.5 h-3.5" /> 展开报告
                                  </>
                                )}
                              </button>
                            </>
                          )}
                          <button
                            type="button"
                            onClick={async () => {
                              await trendsApi.deleteWindReport(w.id);
                              await loadWindReports();
                            }}
                            className="text-slate-500 hover:text-rose-400 transition cursor-pointer p-1"
                            title="删除风向报告"
                          >
                            <Trash2 className="w-3.5 h-3.5" />
                          </button>
                        </div>
                      </div>

                      {isOpen && w.report_md && (
                        <div className="px-5 py-4 border-t border-slate-800 bg-slate-950/50 max-h-[32rem] overflow-y-auto">
                          <MarkdownViewer content={w.report_md} />
                        </div>
                      )}
                    </div>
                  );
                })}
                {windReportsHasMore && (
                  <button
                    type="button"
                    disabled={loadingMoreWindReports}
                    onClick={loadMoreWindReports}
                    className="w-full rounded-xl border border-slate-800 bg-slate-900 py-2 text-xs text-slate-300 hover:bg-slate-800 hover:text-slate-100 disabled:opacity-50 transition cursor-pointer"
                  >
                    {loadingMoreWindReports ? '加载中...' : '加载更多风向报告'}
                  </button>
                )}
              </div>
            )}
          </div>
        </div>
      ) : viewMode === 'reports' ? (
        <div className="flex-1 min-h-0 overflow-y-auto px-4 md:px-6 py-5">
          <div className="max-w-6xl mx-auto space-y-4 pb-10">
            {/* Filter & Search Bar */}
            <div className="rounded-xl border border-slate-800 bg-slate-900 p-4 flex flex-wrap items-center justify-between gap-3">
              <div className="flex flex-wrap items-center gap-2 text-xs">
                <div className="inline-flex rounded-lg border border-slate-800 bg-slate-950 p-0.5">
                  {(
                    [
                      ['all', '全部平台'],
                      ['qidian', '起点'],
                      ['fanqie', '番茄'],
                      ['custom', '其他'],
                    ] as const
                  ).map(([k, lbl]) => (
                    <button
                      key={k}
                      type="button"
                      onClick={() => setReportPlatformFilter(k)}
                      className={`rounded-md px-2.5 py-1 text-xs transition cursor-pointer ${
                        reportPlatformFilter === k
                          ? 'bg-slate-100 text-slate-950 font-semibold'
                          : 'text-slate-400 hover:text-slate-100'
                      }`}
                    >
                      {lbl}
                    </button>
                  ))}
                </div>

                <div className="inline-flex rounded-lg border border-slate-800 bg-slate-950 p-0.5">
                  {(
                    [
                      ['all', '全部状态'],
                      ['running', '拆解中'],
                      ['done', '已完成'],
                      ['error', '失败'],
                    ] as const
                  ).map(([k, lbl]) => (
                    <button
                      key={k}
                      type="button"
                      onClick={() => setReportStatusFilter(k)}
                      className={`rounded-md px-2.5 py-1 text-xs transition cursor-pointer ${
                        reportStatusFilter === k
                          ? 'bg-slate-100 text-slate-950 font-semibold'
                          : 'text-slate-400 hover:text-slate-100'
                      }`}
                    >
                      {lbl}
                    </button>
                  ))}
                </div>

                {filteredReports.length > 0 && (
                  <>
                    <button
                      type="button"
                      onClick={() => {
                        const visibleIds = filteredReports.map((r) => r.id);
                        const allSelected =
                          visibleIds.length > 0 && visibleIds.every((id) => selectedReportIds.includes(id));
                        setSelectedReportIds(allSelected ? [] : visibleIds);
                      }}
                      className="inline-flex items-center gap-1.5 rounded-lg border border-slate-800 bg-slate-950 px-2.5 py-1.5 text-xs text-slate-300 hover:text-slate-100 hover:border-slate-700 transition cursor-pointer"
                    >
                      <span
                        className={`w-3.5 h-3.5 rounded flex items-center justify-center border transition ${
                          filteredReports.length > 0 &&
                          filteredReports.every((r) => selectedReportIds.includes(r.id))
                            ? 'bg-slate-100 border-slate-100 text-slate-950'
                            : 'border-slate-700 bg-slate-900'
                        }`}
                      >
                        {filteredReports.length > 0 &&
                          filteredReports.every((r) => selectedReportIds.includes(r.id)) && (
                            <Check className="w-2.5 h-2.5" />
                          )}
                      </span>
                      <span>
                        全选 ({selectedReportIds.filter((id) => filteredReports.some((r) => r.id === id)).length}/
                        {filteredReports.length})
                      </span>
                    </button>

                    {selectedReportIds.length > 0 && (
                      <button
                        type="button"
                        disabled={batchDeletingReports}
                        onClick={async () => {
                          setBatchDeletingReports(true);
                          try {
                            const res = await trendsApi.batchDeleteBookReports(selectedReportIds);
                            setSelectedReportIds([]);
                            await loadBookReports();
                            showToast(`已批量删除 ${res.deleted} 份拆书报告`);
                          } catch (err) {
                            setError(`批量删除失败：${(err as Error).message}`);
                          } finally {
                            setBatchDeletingReports(false);
                          }
                        }}
                        className="inline-flex items-center gap-1 rounded-lg border border-rose-500/35 bg-rose-500/10 px-2.5 py-1.5 text-xs font-medium text-rose-400 hover:bg-rose-500/20 disabled:opacity-50 transition cursor-pointer"
                      >
                        {batchDeletingReports ? (
                          <Loader2 className="w-3.5 h-3.5 animate-spin" />
                        ) : (
                          <Trash2 className="w-3.5 h-3.5" />
                        )}
                        批量删除 ({selectedReportIds.length})
                      </button>
                    )}
                  </>
                )}
              </div>

              <div className="relative">
                <Search className="w-3.5 h-3.5 text-slate-500 absolute left-3 top-1/2 -translate-y-1/2 pointer-events-none" />
                <input
                  type="text"
                  value={reportQuery}
                  onChange={(e) => setReportQuery(e.target.value)}
                  placeholder="搜索拆书书名、作者、分类..."
                  className="w-60 rounded-lg border border-slate-800 bg-slate-950 pl-8 pr-3 py-1.5 text-xs text-slate-100 placeholder:text-slate-500"
                />
              </div>
            </div>

            {filteredReports.length === 0 ? (
              <div className="rounded-xl border border-dashed border-slate-800 bg-slate-900/40 py-16 text-center space-y-2">
                <div className="text-sm font-medium text-slate-200">暂无符合条件的拆书报告或任务</div>
                <div className="text-xs text-slate-500">
                  在「实时榜单」中勾选小说并点击「AI 拆书」或「批量拆书」，所有进度与永久报告都会汇总在这里，支持随时续拆后续章节。
                </div>
              </div>
            ) : (
              <div className="space-y-3">
                {filteredReports.map((rec) => {
                  const parsed = parseReportJson(rec.report_json);
                  const isRunning = rec.status === 'running' || rec.status === 'queued';
                  const isError = rec.status === 'error';
                  const addVal = continueAddMap[rec.id] ?? '5';
                  const platName =
                    rec.platform === 'qidian' ? '起点中文网' : rec.platform === 'fanqie' ? '番茄小说' : '自定义';
                  const recUrl = resolveBookUrl(rec.platform, rec.book_id, rec.book_url);
                  const recTags = (rec.tags && rec.tags.length > 0 ? rec.tags : rec.category ? [rec.category] : []).slice(0, 6);
                  const recDownloadUrl = trendsApi.getReportChaptersDownloadUrl(
                    rec.id,
                    'txt',
                    Math.max(10, rec.chapters_analyzed || 10),
                    false,
                    false
                  );
                  const recDownloadWithReviewsUrl = trendsApi.getReportChaptersDownloadUrl(
                    rec.id,
                    'txt',
                    Math.max(10, rec.chapters_analyzed || 10),
                    false,
                    true
                  );
                  const repChecked = selectedReportIds.includes(rec.id);

                  return (
                    <div
                      key={rec.id}
                      className={`rounded-xl border bg-slate-900 p-4 flex items-start gap-3.5 transition ${
                        repChecked ? 'border-slate-500 bg-slate-900/95' : 'border-slate-800 hover:border-slate-700'
                      }`}
                    >
                      {/* Batch-delete Checkbox */}
                      <button
                        type="button"
                        onClick={() =>
                          setSelectedReportIds((prev) =>
                            prev.includes(rec.id) ? prev.filter((x) => x !== rec.id) : [...prev, rec.id]
                          )
                        }
                        title={repChecked ? '取消勾选' : '勾选以批量删除'}
                        className={`mt-1 w-4 h-4 rounded flex items-center justify-center border shrink-0 transition cursor-pointer ${
                          repChecked
                            ? 'bg-slate-100 border-slate-100 text-slate-950'
                            : 'border-slate-700 bg-slate-950 hover:border-slate-500'
                        }`}
                      >
                        {repChecked && <Check className="w-3 h-3" />}
                      </button>

                      {/* Cover */}
                      <div
                        onClick={() => setReportDetailTarget({ kind: 'report', record: rec })}
                        title="点击查看书籍数据详情卡片"
                        className="w-[68px] h-[92px] rounded-md border border-slate-800 bg-slate-950 overflow-hidden shrink-0 flex items-center justify-center cursor-pointer"
                      >
                        {rec.cover_url ? (
                          <img
                            src={rec.cover_url}
                            alt={rec.title}
                            referrerPolicy="no-referrer"
                            loading="lazy"
                            onError={(e) => {
                              (e.currentTarget as HTMLImageElement).style.display = 'none';
                            }}
                            className="w-full h-full object-cover"
                          />
                        ) : null}
                        <span className="text-[10px] text-slate-500 px-1 text-center line-clamp-3 select-none">
                          {rec.title}
                        </span>
                      </div>

                      {/* Info & Progress */}
                      <div className="flex-1 min-w-0 space-y-2">
                        <div className="flex items-start justify-between gap-3 flex-wrap">
                          <div className="flex items-center gap-2 flex-wrap min-w-0">
                            <button
                              type="button"
                              onClick={() => setReportDetailTarget({ kind: 'report', record: rec })}
                              title="点击查看书籍数据详情卡片"
                              className="text-left text-[15px] font-bold text-slate-100 truncate hover:underline underline-offset-4 cursor-pointer"
                            >
                              《{rec.title}》
                            </button>
                            {recUrl && (
                              <a
                                href={recUrl}
                                target="_blank"
                                rel="noreferrer"
                                title="前往原书网址"
                                className="inline-flex items-center justify-center rounded p-1 text-slate-400 hover:text-slate-100 hover:bg-slate-800/70 transition shrink-0"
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
                              {platName}
                            </span>
                            {!isRunning && !isError && (
                              <span
                                className={`rounded border px-1.5 py-0.5 text-[10px] ${
                                  confidenceBadge(rec.source_mode || parsed?.source_mode).cls
                                }`}
                              >
                                {confidenceBadge(rec.source_mode || parsed?.source_mode).label}
                              </span>
                            )}
                            {isRunning ? (
                              <span className="inline-flex items-center gap-1 rounded border border-amber-500/30 bg-amber-500/10 px-2 py-0.5 text-[10px] text-amber-400">
                                <Loader2 className="w-3 h-3 animate-spin" />
                                拆解中 {rec.progress}%
                              </span>
                            ) : isError ? (
                              <span className="rounded border border-rose-500/30 bg-rose-500/10 px-2 py-0.5 text-[10px] text-rose-400">
                                拆解失败
                              </span>
                            ) : (
                              <span
                                className={`rounded border px-2 py-0.5 text-[10px] tabular-nums ${
                                  confidenceBadge(rec.source_mode || parsed?.source_mode).cls
                                }`}
                              >
                                已拆前 {rec.chapters_analyzed} 章 · {sourceModeLabel(rec.source_mode)}
                              </span>
                            )}
                          </div>

                          <div className="flex items-center gap-2 shrink-0 text-[11px] text-slate-500 tabular-nums">
                            <span>更新于 {rec.updated_at}</span>
                            <button
                              type="button"
                              onClick={async () => {
                                await trendsApi.deleteBookReport(rec.id);
                                await loadBookReports();
                              }}
                              className="text-slate-500 hover:text-rose-400 transition cursor-pointer p-0.5"
                              title="删除报告"
                            >
                              <Trash2 className="w-3.5 h-3.5" />
                            </button>
                          </div>
                        </div>

                        <div className="text-xs text-slate-400 flex items-center gap-2 flex-wrap">
                          <span>
                            {rec.author &&
                            rec.author.replace(/[《》\s]+/g, '') !== rec.title.replace(/[《》\s]+/g, '')
                              ? rec.author
                              : '未知作者'}
                          </span>
                          {recTags.length > 0 && (
                            <div className="inline-flex items-center gap-1 flex-wrap">
                              {recTags.map((tag) => (
                                <span
                                  key={tag}
                                  className="rounded border border-slate-800 bg-slate-950 px-1.5 py-0.2 text-[10px] text-slate-300"
                                >
                                  {tag}
                                </span>
                              ))}
                            </div>
                          )}
                          {rec.stats_text && (
                            <>
                              <span>·</span>
                              <span className="text-slate-300 font-medium tabular-nums">{rec.stats_text}</span>
                            </>
                          )}
                          {recUrl && (
                            <>
                              <span>·</span>
                              <a
                                href={recUrl}
                                target="_blank"
                                rel="noreferrer"
                                className="inline-flex items-center gap-0.5 hover:text-slate-100"
                              >
                                原书页 <ExternalLink className="w-3 h-3" />
                              </a>
                            </>
                          )}
                        </div>

                        {isRunning && (
                          <div className="space-y-1.5 pt-0.5">
                            <div className="text-xs text-slate-300">{rec.progress_detail || '正在处理...'}</div>
                            <div className="h-1.5 w-full rounded-full bg-slate-800 overflow-hidden">
                              <div
                                className="h-full bg-slate-100 transition-all duration-300"
                                style={{ width: `${Math.max(5, rec.progress)}%` }}
                              />
                            </div>
                          </div>
                        )}

                        {isError && rec.error_msg && (
                          <div className="rounded-lg border border-rose-500/20 bg-rose-500/5 px-3 py-1.5 text-xs text-rose-400">
                            {rec.error_msg}
                          </div>
                        )}

                        {parsed?.summary_verdict && (
                          <div className="rounded-lg border border-slate-800 bg-slate-950 px-3 py-2 text-xs text-slate-300 leading-relaxed">
                            <span className="font-semibold text-slate-100">核心商业定调：</span>
                            {parsed.summary_verdict}
                          </div>
                        )}

                        {/* Actions: Inspect + Retry + Download + Continue Deconstructing Subsequent Chapters */}
                        <div className="pt-1 flex flex-wrap items-center justify-between gap-2">
                          <div className="flex flex-wrap items-center gap-2">
                            {!isRunning && (isError || !parsed) && (
                              <button
                                type="button"
                                disabled={retryingReportId === rec.id}
                                onClick={() =>
                                  parsed && (rec.chapters_analyzed || 0) > 0
                                    ? void handleContinueReport(rec.id, Number(addVal) || 5, rec.title)
                                    : void handleRetryReport(rec.id, rec.title, rec.chapters_analyzed || undefined)
                                }
                                title={
                                  parsed && (rec.chapters_analyzed || 0) > 0
                                    ? '保留已有拆书章节，从断点处继续追加后续章节'
                                    : '原地重试拆解尚未完成的本书'
                                }
                                className="inline-flex items-center gap-1 rounded-lg bg-amber-500/20 border border-amber-500/40 px-3 py-1.5 text-xs font-semibold text-amber-300 hover:bg-amber-500/30 disabled:opacity-50 transition cursor-pointer"
                              >
                                {retryingReportId === rec.id ? (
                                  <Loader2 className="w-3.5 h-3.5 animate-spin" />
                                ) : (
                                  <RotateCcw className="w-3.5 h-3.5" />
                                )}
                                {parsed && (rec.chapters_analyzed || 0) > 0 ? '继续追加后续' : '重试未完成拆书'}
                              </button>
                            )}

                            {parsed && (
                              <button
                                type="button"
                                onClick={() => {
                                  setInspectReportId(rec.id);
                                  setInspectItemId(null);
                                }}
                                className="inline-flex items-center gap-1 rounded-lg bg-slate-100 px-3 py-1.5 text-xs font-semibold text-slate-950 hover:opacity-90 transition cursor-pointer"
                              >
                                <BookOpen className="w-3.5 h-3.5" />
                                查看完整拆书报告
                              </button>
                            )}

                            <button
                              type="button"
                              onClick={() =>
                                setReaderTarget({
                                  kind: 'report',
                                  id: rec.id,
                                  title: rec.title,
                                  author: rec.author,
                                  category: rec.category,
                                  statsText: rec.stats_text,
                                  bookUrl: recUrl,
                                  defaultChapters: Math.max(3, rec.chapters_analyzed || 10),
                                })
                              }
                              title="阅读已拉取的小说章节正文，直观校验是否完整无乱码"
                              className="inline-flex items-center gap-1 rounded-lg border border-slate-800 bg-slate-950 px-2.5 py-1.5 text-xs text-slate-200 hover:border-slate-700 transition cursor-pointer"
                            >
                              <BookOpen className="w-3.5 h-3.5" />
                              阅读原文
                              {(rec.cached_chapters_count || 0) > 0 && (
                                <span className="text-[10px] text-slate-400 tabular-nums">({rec.cached_chapters_count}章)</span>
                              )}
                            </button>

                            <button
                              type="button"
                              onClick={async () => {
                                try {
                                  const safeTitle = rec.title.replace(/[\\/:*?"<>|]+/g, '_').trim() || 'novel';
                                  const safeAuthor = (rec.author || '').replace(/[\\/:*?"<>|]+/g, '_').trim() || '未知作者';
                                  const res = await downloadTextFromApi(
                                    recDownloadUrl,
                                    `${safeTitle}-${safeAuthor}-${Math.max(10, rec.chapters_analyzed || 10)}章.txt`
                                  );
                                  if (res.ok) {
                                    showToast(res.path ? `已保存至：${res.path}` : `已导出 ${res.filename}`);
                                  }
                                } catch (err) {
                                  setError(`下载失败：${(err as Error).message}`);
                                }
                              }}
                              title="一键下载纯净章节正文 TXT"
                              className="inline-flex items-center gap-1 rounded-lg border border-slate-800 bg-slate-950 px-2.5 py-1.5 text-xs text-slate-300 hover:text-slate-100 hover:border-slate-700 transition cursor-pointer"
                            >
                              <Download className="w-3.5 h-3.5" />
                              下载 TXT
                            </button>

                            <button
                              type="button"
                              onClick={async () => {
                                try {
                                  const safeTitle = rec.title.replace(/[\\/:*?"<>|]+/g, '_').trim() || 'novel';
                                  const safeAuthor = (rec.author || '').replace(/[\\/:*?"<>|]+/g, '_').trim() || '未知作者';
                                  const res = await downloadTextFromApi(
                                    recDownloadWithReviewsUrl,
                                    `${safeTitle}-${safeAuthor}-${Math.max(10, rec.chapters_analyzed || 10)}章-含书评.txt`
                                  );
                                  if (res.ok) {
                                    showToast(res.path ? `已保存至：${res.path}` : `已导出 ${res.filename}`);
                                  }
                                } catch (err) {
                                  setError(`下载失败：${(err as Error).message}`);
                                }
                              }}
                              title="下载小说正文并附带全书热评/差评与高热段评（适合离线精读或 AI 深度分析）"
                              className="inline-flex items-center gap-1 rounded-lg border border-slate-700 bg-slate-950 px-2.5 py-1.5 text-xs text-slate-200 hover:text-slate-100 hover:border-slate-500 transition cursor-pointer"
                            >
                              <MessageSquareText className="w-3.5 h-3.5" />
                              TXT+书评
                            </button>

                            {!isRunning && !isError && parsed && (
                              <div className="inline-flex items-center gap-1 rounded-lg border border-slate-800 bg-slate-950 p-1 text-xs">
                                <span className="text-[11px] text-slate-500 pl-1.5">续拆后续</span>
                                <input
                                  type="number"
                                  min={1}
                                  max={30}
                                  value={addVal}
                                  onChange={(e) =>
                                    setContinueAddMap((prev) => ({ ...prev, [rec.id]: e.target.value }))
                                  }
                                  className="w-10 bg-slate-900 rounded px-1 py-0.5 text-center text-slate-100 font-mono tabular-nums text-[11px]"
                                />
                                <span className="text-[11px] text-slate-500 pr-1">章</span>
                                <button
                                  type="button"
                                  onClick={() => handleContinueReport(rec.id, Number(addVal) || 5, rec.title)}
                                  className="inline-flex items-center gap-1 rounded-md bg-slate-800 px-2.5 py-1 text-[11px] font-medium text-slate-100 hover:bg-slate-700 transition cursor-pointer"
                                >
                                  <Plus className="w-3 h-3" />
                                  续拆并追加
                                </button>
                              </div>
                            )}
                          </div>
                        </div>
                      </div>
                    </div>
                  );
                })}
                {bookReportsHasMore && (
                  <button
                    type="button"
                    disabled={loadingMoreBookReports}
                    onClick={loadMoreBookReports}
                    className="w-full rounded-xl border border-slate-800 bg-slate-900 py-2 text-xs text-slate-300 hover:bg-slate-800 hover:text-slate-100 disabled:opacity-50 transition cursor-pointer"
                  >
                    {loadingMoreBookReports ? '加载中...' : '加载更多拆解报告'}
                  </button>
                )}
              </div>
            )}
          </div>
        </div>
      ) : (
      /* ==================== VIEW 1: LIVE OFFICIAL BOARDS ==================== */
      <div className="flex-1 min-h-0 flex overflow-hidden relative">
        <div className="flex-1 min-w-0 min-h-0 overflow-y-auto px-4 md:px-6 py-5">
          <div className="max-w-6xl mx-auto flex items-start gap-5 pb-10">
            {/* LEFT SIDEBAR: Exact Official Fanqie Accordion OR Exact Official Qidian Rank Menu */}
            {isFanqieMode && (
              <aside className="w-52 rounded-xl border border-slate-800 bg-slate-900 p-2.5 shrink-0 sticky top-0 max-h-[calc(100vh-10rem)] overflow-y-auto space-y-1">
                {fanqieGroups.map((grp) => {
                  const isOpen = openFqGroup === grp.key;
                  return (
                    <div key={grp.key} className="space-y-0.5">
                      <button
                        type="button"
                        onClick={() => setOpenFqGroup(isOpen ? '' : grp.key)}
                        className="w-full flex items-center justify-between rounded-lg px-3 py-2 text-[13px] font-semibold text-slate-100 hover:bg-slate-950 transition cursor-pointer"
                      >
                        <span>{grp.label}</span>
                        {isOpen ? (
                          <ChevronUp className="w-3.5 h-3.5 text-slate-400" />
                        ) : (
                          <ChevronDown className="w-3.5 h-3.5 text-slate-400" />
                        )}
                      </button>
                      {isOpen && (
                        <div className="space-y-0.5 pl-1 pb-1.5">
                          {grp.categories.map((cat) => {
                            const catUrl = `${_FQ}/rank/${grp.gender}_${grp.rtype}_${cat.id}`;
                            const catTitle = `${grp.label}·${cat.name}`;
                            const active = normalizeRankUrl(url) === normalizeRankUrl(catUrl);
                            const catRefreshing = Boolean(fetchingUrls[normalizeRankUrl(catUrl)]);
                            return (
                              <button
                                key={cat.id}
                                type="button"
                                onClick={() => openBoard(catTitle, catUrl, 'fanqie')}
                                className={`w-full flex items-center justify-between text-left rounded-lg px-3 py-1.5 text-[13px] transition cursor-pointer ${
                                  active
                                    ? 'bg-[#fa6725]/12 text-[#fa6725] font-medium'
                                    : 'text-slate-400 hover:text-slate-100 hover:bg-slate-950/60'
                                }`}
                              >
                                <span className="truncate">{cat.name}</span>
                                {catRefreshing && <Loader2 className="w-3 h-3 animate-spin shrink-0 text-[#fa6725]" />}
                              </button>
                            );
                          })}
                        </div>
                      )}
                    </div>
                  );
                })}
              </aside>
            )}

            {isFanqieAppMode && (
              <aside className="w-44 rounded-xl border border-slate-800 bg-slate-900 py-3 px-2 shrink-0 sticky top-0 max-h-[calc(100vh-10rem)] overflow-y-auto space-y-2.5">
                <div className="grid grid-cols-2 rounded-lg border border-slate-800 bg-slate-950 p-0.5 text-[11px]">
                  {(
                    [
                      ['1', '男频/主榜'],
                      ['0', '女频'],
                    ] as const
                  ).map(([gVal, gLbl]) => (
                    <button
                      key={gVal}
                      type="button"
                      onClick={() => openFanqieAppBoard(fqAppAlgoType, fqAppCategoryId, gVal, false)}
                      className={`rounded-md py-1 text-center transition cursor-pointer ${
                        fqAppGender === gVal
                          ? 'bg-[#fa6725] text-white font-semibold'
                          : 'text-slate-400 hover:text-slate-100'
                      }`}
                    >
                      {gLbl}
                    </button>
                  ))}
                </div>
                <div className="space-y-0.5">
                  {FANQIE_APP_BOARDS.map((b) => {
                    const built = buildFanqieAppBoard(b.algo_type, fqAppCategoryId, fqAppGender);
                    const active = fqAppAlgoType === b.algo_type;
                    const boardRefreshing = Boolean(fetchingUrls[normalizeRankUrl(built.url)]);
                    return (
                      <button
                        key={b.algo_type}
                        type="button"
                        onClick={() => openFanqieAppBoard(b.algo_type, fqAppCategoryId, fqAppGender, false)}
                        className={`w-full flex items-center justify-between text-left rounded-lg px-3 py-2 text-[13px] transition cursor-pointer ${
                          active
                            ? 'bg-[#fa6725]/15 text-[#fa6725] font-semibold border-l-2 border-[#fa6725]'
                            : 'text-slate-300 hover:text-slate-100 hover:bg-slate-950/60'
                        }`}
                      >
                        <span className="truncate">{b.name}</span>
                        {boardRefreshing && <Loader2 className="w-3 h-3 animate-spin shrink-0 text-[#fa6725]" />}
                      </button>
                    );
                  })}
                </div>
              </aside>
            )}

            {isQidianMode && (
              <aside className="w-48 rounded-xl border border-slate-800 bg-slate-900 py-3 px-2 shrink-0 sticky top-0 space-y-4">
                <div className="space-y-0.5">
                  <div className="px-3 pb-1.5 text-xs font-bold text-slate-100 border-b border-slate-800">
                    人气榜单
                  </div>
                  {qidianBoards.filter((b) => b.group === 'hot').map((b) => {
                    const active = normalizeRankUrl(url) === normalizeRankUrl(b.url);
                    const boardRefreshing = Boolean(fetchingUrls[normalizeRankUrl(b.url)]);
                    return (
                      <button
                        key={b.id}
                        type="button"
                        onClick={() => openBoard(`起点·${b.name}`, b.url, 'qidian')}
                        className={`w-full flex items-center justify-between text-left px-3 py-2 text-[13px] rounded-md transition cursor-pointer ${
                          active
                            ? 'bg-[#bf2c24]/10 text-[#bf2c24] font-semibold border-l-2 border-[#bf2c24]'
                            : 'text-slate-300 hover:text-[#bf2c24] hover:bg-slate-950/60'
                        }`}
                      >
                        <span className="truncate">{b.name}</span>
                        {boardRefreshing && <Loader2 className="w-3 h-3 animate-spin shrink-0 text-[#bf2c24]" />}
                      </button>
                    );
                  })}
                </div>

                <div className="space-y-0.5">
                  <div className="px-3 pb-1.5 text-xs font-bold text-slate-100 border-b border-slate-800">
                    新书榜单
                  </div>
                  {qidianBoards.filter((b) => b.group === 'new').map((b) => {
                    const active = normalizeRankUrl(url) === normalizeRankUrl(b.url);
                    const boardRefreshing = Boolean(fetchingUrls[normalizeRankUrl(b.url)]);
                    return (
                      <button
                        key={b.id}
                        type="button"
                        onClick={() => openBoard(`起点·${b.name}`, b.url, 'qidian')}
                        className={`w-full flex items-center justify-between text-left px-3 py-2 text-[13px] rounded-md transition cursor-pointer ${
                          active
                            ? 'bg-[#bf2c24]/10 text-[#bf2c24] font-semibold border-l-2 border-[#bf2c24]'
                            : 'text-slate-300 hover:text-[#bf2c24] hover:bg-slate-950/60'
                        }`}
                      >
                        <span className="truncate">{b.name}</span>
                        {boardRefreshing && <Loader2 className="w-3 h-3 animate-spin shrink-0 text-[#bf2c24]" />}
                      </button>
                    );
                  })}
                </div>
              </aside>
            )}

            {/* RIGHT MAIN CARD: Book Drought Square OR Official Fanqie / Qidian Rank List */}
            {isDroughtMode ? (
              <BookDroughtSquarePanel
                onToast={showToast}
                onJumpToSearch={(kw) => {
                  setPlatformTab('search');
                  setSearchPlatform('fanqie');
                  setSearchKeyword(kw);
                  runSearchBoard('fanqie', kw);
                }}
              />
            ) : (
            <div className="flex-1 min-w-0 rounded-xl border border-slate-800 bg-slate-900 p-6 space-y-4 shadow-xs">
              {/* Board Title Row */}
              {isFanqieAppMode && (
                <div className="flex items-center gap-1.5 overflow-x-auto pb-2.5 border-b border-slate-800/80">
                  {FANQIE_APP_CATEGORIES.map((cat) => {
                    const active = fqAppCategoryId === cat.id;
                    return (
                      <button
                        key={cat.id}
                        type="button"
                        onClick={() => openFanqieAppBoard(fqAppAlgoType, cat.id, fqAppGender, false)}
                        className={`shrink-0 rounded-full px-3 py-1 text-xs transition cursor-pointer ${
                          active
                            ? 'bg-[#fa6725] text-white font-semibold shadow-xs'
                            : 'bg-slate-950 text-slate-400 hover:text-slate-100 border border-slate-800'
                        }`}
                      >
                        {cat.name}
                      </button>
                    );
                  })}
                </div>
              )}

              <div className="flex flex-wrap items-start justify-between gap-3 pb-3 border-b border-slate-800">
                <div className="space-y-1">
                  <div className="flex items-center gap-2.5 flex-wrap">
                    <h2 className="text-lg font-bold text-slate-100">
                      {activeList ? activeList.source_name : sourceName}
                    </h2>
                    {isFanqieAppMode && (
                      <span className="text-xs text-slate-400">{activeFqAppBoardDef.desc}</span>
                    )}
                    {isCurrentFetching && (
                      <span className="inline-flex items-center gap-1 text-xs text-slate-400">
                        <Loader2 className="w-3.5 h-3.5 animate-spin" /> 后台获取最新榜单中（可随时切换其他榜单）...
                      </span>
                    )}
                  </div>
                  <div className="text-xs text-slate-500">
                    {activeList
                      ? `统计时间 ${activeList.created_at} · ${activeList.notice}`
                      : '点击左侧细分榜单即可实时加载，支持勾选多部小说一键批量拆书'}
                  </div>
                </div>

                <div className="flex items-center gap-2">
                  {activeList && activeList.items.length > 0 && (
                    <button
                      type="button"
                      onClick={handleAnalyze}
                      disabled={analyzing}
                      className="inline-flex items-center gap-1 rounded-lg border border-slate-800 bg-slate-950 px-2.5 py-1 text-xs text-slate-200 hover:border-slate-700 disabled:opacity-50 transition cursor-pointer"
                    >
                      {analyzing ? <Loader2 className="w-3 h-3 animate-spin" /> : <Sparkles className="w-3 h-3" />}
                      {report ? '刷新风向报告' : '生成榜单风向'}
                    </button>
                  )}
                  <a
                    href={externalBoardHref}
                    target="_blank"
                    rel="noreferrer"
                    className="inline-flex items-center gap-1 text-xs text-slate-400 hover:text-slate-100 transition"
                  >
                    <ExternalLink className="w-3.5 h-3.5" />
                    原网页
                  </a>
                </div>
              </div>

              {/* Search Filter & Sort Panel (Qidian & Fanqie original-site filters) */}
              {isSearchMode && activeSearchMeta && (
                <div className="rounded-xl border border-slate-800 bg-slate-950/60 overflow-hidden">
                  {/* Sort Tabs + Active Selected Chips + Collapse Toggle */}
                  <div className="px-3.5 py-2.5 flex flex-wrap items-center justify-between gap-2 border-b border-slate-800/80">
                    <div className="flex flex-wrap items-center gap-1.5">
                      {activeSearchMeta.sorts?.map((s) => {
                        const accentCls =
                          activeSearchMeta.platform === 'qidian'
                            ? 'bg-[#bf2c24] text-white border-[#bf2c24] font-semibold'
                            : 'bg-[#fa6725] text-white border-[#fa6725] font-semibold';
                        return (
                          <button
                            key={s.label}
                            type="button"
                            disabled={isCurrentFetching}
                            onClick={() =>
                              applySearchFilterUrl(
                                s.url,
                                activeSearchMeta.platform === 'qidian' ? 'qidian' : 'fanqie',
                                activeSearchMeta.keyword
                              )
                            }
                            className={`rounded-md border px-2.5 py-1 text-xs transition cursor-pointer disabled:opacity-50 ${
                              s.active
                                ? accentCls
                                : 'border-slate-800 bg-slate-900 text-slate-300 hover:text-slate-100 hover:border-slate-700'
                            }`}
                          >
                            {s.label}
                          </button>
                        );
                      })}

                      {activeSearchMeta.selected && activeSearchMeta.selected.length > 0 && (
                        <div className="flex flex-wrap items-center gap-1 pl-2 ml-1 border-l border-slate-800">
                          {activeSearchMeta.selected.map((sel) => (
                            <button
                              key={sel.label}
                              type="button"
                              disabled={isCurrentFetching}
                              onClick={() =>
                                applySearchFilterUrl(
                                  sel.remove_url,
                                  activeSearchMeta.platform === 'qidian' ? 'qidian' : 'fanqie',
                                  activeSearchMeta.keyword
                                )
                              }
                              title="点击移除该筛选"
                              className="inline-flex items-center gap-1 rounded-full border border-slate-700 bg-slate-900 px-2 py-0.5 text-[11px] text-slate-200 hover:border-rose-500/50 hover:text-rose-300 transition cursor-pointer"
                            >
                              <span>{sel.label}</span>
                              <X className="w-2.5 h-2.5" />
                            </button>
                          ))}
                          {activeSearchMeta.reset_url && (
                            <button
                              type="button"
                              disabled={isCurrentFetching}
                              onClick={() =>
                                applySearchFilterUrl(
                                  activeSearchMeta.reset_url!,
                                  activeSearchMeta.platform === 'qidian' ? 'qidian' : 'fanqie',
                                  activeSearchMeta.keyword
                                )
                              }
                              className="text-[11px] text-slate-400 hover:text-slate-100 px-1.5 cursor-pointer"
                            >
                              重置全部
                            </button>
                          )}
                        </div>
                      )}
                    </div>

                    <div className="flex items-center gap-2.5 text-[11px] shrink-0">
                      {activeSearchMeta.total_text && (
                        <span className="text-slate-500">{activeSearchMeta.total_text}</span>
                      )}
                      {activeSearchMeta.groups && activeSearchMeta.groups.length > 0 && (
                        <button
                          type="button"
                          onClick={() => setSearchFiltersExpanded((v) => !v)}
                          className="inline-flex items-center gap-1 rounded-md border border-slate-800 bg-slate-900 px-2 py-1 text-[11px] text-slate-300 hover:text-slate-100 hover:border-slate-700 transition cursor-pointer"
                        >
                          <span>筛选</span>
                          {searchFiltersExpanded ? (
                            <ChevronUp className="w-3 h-3" />
                          ) : (
                            <ChevronDown className="w-3 h-3" />
                          )}
                        </button>
                      )}
                    </div>
                  </div>

                  {/* Filter Rows Matrix */}
                  {searchFiltersExpanded && activeSearchMeta.groups && activeSearchMeta.groups.length > 0 && (
                    <div className="px-3.5 py-2.5 space-y-2 text-xs">
                      {activeSearchMeta.groups.map((grp) => (
                        <div key={grp.key} className="flex items-start gap-3">
                          <span className="w-16 shrink-0 pt-0.5 text-[11px] font-medium text-slate-500">
                            {grp.label}
                          </span>
                          <div className="flex-1 flex flex-wrap items-center gap-1.5">
                            {grp.options.map((opt) => {
                              const optActiveCls =
                                activeSearchMeta.platform === 'qidian'
                                  ? 'bg-[#bf2c24]/15 text-[#bf2c24] border-[#bf2c24]/40 font-semibold'
                                  : 'bg-[#fa6725]/15 text-[#fa6725] border-[#fa6725]/40 font-semibold';
                              return (
                                <button
                                  key={`${grp.key}_${opt.label}`}
                                  type="button"
                                  disabled={isCurrentFetching}
                                  onClick={() =>
                                    applySearchFilterUrl(
                                      opt.url,
                                      activeSearchMeta.platform === 'qidian' ? 'qidian' : 'fanqie',
                                      activeSearchMeta.keyword
                                    )
                                  }
                                  className={`rounded-md border px-2 py-0.5 text-[11px] transition cursor-pointer disabled:opacity-50 ${
                                    opt.active
                                      ? optActiveCls
                                      : 'border-transparent text-slate-300 hover:text-slate-100 hover:bg-slate-900'
                                  }`}
                                >
                                  {opt.label}
                                </button>
                              );
                            })}
                          </div>
                        </div>
                      ))}
                    </div>
                  )}
                </div>
              )}

              {/* Optional Collapsible Trend Report */}
              {report && (
                <div className="rounded-xl border border-slate-800 bg-slate-950/60 overflow-hidden">
                  <div className="px-4 py-2.5 flex items-center justify-between border-b border-slate-800">
                    <span className="text-xs font-semibold text-slate-100">榜单创作风向与开书决策报告</span>
                    <div className="flex items-center gap-2">
                      <button
                        type="button"
                        onClick={() => {
                          navigator.clipboard.writeText(report);
                          setCopiedReport(true);
                          setTimeout(() => setCopiedReport(false), 2000);
                        }}
                        className="inline-flex items-center gap-1 text-[11px] text-slate-400 hover:text-slate-100 cursor-pointer"
                      >
                        <Copy className="w-3 h-3" />
                        {copiedReport ? '已复制' : '复制'}
                      </button>
                      <button
                        type="button"
                        onClick={() => setWindExpanded((v) => !v)}
                        className="text-[11px] text-slate-400 hover:text-slate-100 cursor-pointer"
                      >
                        {windExpanded ? '收起' : '展开'}
                      </button>
                    </div>
                  </div>
                  {windExpanded && (
                    <div className="p-4 max-h-72 overflow-y-auto">
                      <MarkdownViewer content={report} />
                    </div>
                  )}
                </div>
              )}

              {/* Compact Multi-Select & Batch Deconstruct Toolbar */}
              {activeList && activeList.items.length > 0 && !isFanqieAppAuthorRank && (
                <div className="sticky top-0 z-10 rounded-lg border border-slate-800 bg-slate-950/95 backdrop-blur-md px-3.5 py-2 space-y-2">
                  <div className="flex flex-wrap items-center justify-between gap-2 text-xs">
                    <div className="flex flex-wrap items-center gap-2.5">
                      <button
                        type="button"
                        onClick={() => {
                          const visibleIds = filteredItems.map((i) => i.id);
                          const allSelected =
                            visibleIds.length > 0 && visibleIds.every((id) => selectedIds.includes(id));
                          setSelectedIds(allSelected ? [] : visibleIds);
                        }}
                        className="inline-flex items-center gap-1.5 text-slate-200 hover:text-slate-100 font-medium cursor-pointer"
                      >
                        <span
                          className={`w-4 h-4 rounded flex items-center justify-center border transition ${
                            filteredItems.length > 0 && filteredItems.every((i) => selectedIds.includes(i.id))
                              ? useFanqieCardStyle
                                ? 'bg-[#fa6725] border-[#fa6725] text-white'
                                : useQidianCardStyle
                                  ? 'bg-[#bf2c24] border-[#bf2c24] text-white'
                                  : 'bg-slate-100 border-slate-100 text-slate-950'
                              : 'border-slate-700 bg-slate-900'
                          }`}
                        >
                          {filteredItems.length > 0 && filteredItems.every((i) => selectedIds.includes(i.id)) && (
                            <Check className="w-3 h-3" />
                          )}
                        </span>
                        <span>全选 ({selectedIds.length}/{filteredItems.length})</span>
                      </button>

                      <span className="text-slate-700">|</span>

                      <div className="flex items-center gap-1">
                        <span className="text-[11px] text-slate-500">拆书章数：</span>
                        {[3, 10, 20].map((cnt) => {
                          const active = !isCustomChapters && chapterCount === cnt;
                          return (
                            <button
                              key={cnt}
                              type="button"
                              onClick={() => {
                                setIsCustomChapters(false);
                                setChapterCount(cnt);
                              }}
                              className={`rounded px-2 py-0.5 text-[11px] border tabular-nums transition cursor-pointer ${
                                active
                                  ? 'border-slate-100 bg-slate-100 text-slate-950 font-semibold'
                                  : 'border-slate-800 bg-slate-900 text-slate-400 hover:text-slate-100'
                              }`}
                            >
                              前 {cnt} 章
                            </button>
                          );
                        })}
                        <div
                          className={`inline-flex items-center gap-1 rounded border px-1.5 py-0.5 text-[11px] ${
                            isCustomChapters
                              ? 'border-slate-300 bg-slate-900 text-slate-100'
                              : 'border-slate-800 bg-slate-900/60 text-slate-400'
                          }`}
                        >
                          <input
                            type="number"
                            min={1}
                            max={50}
                            value={customChapterInput}
                            onFocus={() => setIsCustomChapters(true)}
                            onChange={(e) => {
                              setIsCustomChapters(true);
                              setCustomChapterInput(e.target.value);
                            }}
                            className="w-9 bg-transparent text-center text-slate-100 font-mono tabular-nums focus:outline-none"
                          />
                          <span>章</span>
                        </div>
                      </div>

                      <button
                        type="button"
                        onClick={() => setOnlyDeconstructed((v) => !v)}
                        className={`rounded border px-2 py-0.5 text-[11px] transition cursor-pointer ${
                          onlyDeconstructed
                            ? 'border-slate-200 bg-slate-800 text-slate-100 font-medium'
                            : 'border-slate-800 bg-slate-900 text-slate-400 hover:text-slate-100'
                        }`}
                      >
                        已拆 ({deconstructedCount})
                      </button>
                    </div>

                    <button
                      type="button"
                      onClick={() => handleStartBatch('selected')}
                      disabled={batchJob?.stage === 'running' || selectedIds.length === 0}
                      className={`inline-flex items-center gap-1.5 rounded-lg px-3.5 py-1.5 text-xs font-semibold transition cursor-pointer disabled:opacity-50 ${
                        useFanqieCardStyle
                          ? 'bg-[#fa6725] text-white hover:opacity-90'
                          : useQidianCardStyle
                            ? 'bg-[#bf2c24] text-white hover:opacity-90'
                            : 'bg-slate-100 text-slate-950 hover:opacity-90'
                      }`}
                    >
                      {batchJob?.stage === 'running' ? (
                        <Loader2 className="w-3.5 h-3.5 animate-spin" />
                      ) : (
                        <Sparkles className="w-3.5 h-3.5" />
                      )}
                      批量拆书（已选 {selectedIds.length} 本 · 前 {effectiveChapters} 章）
                    </button>
                  </div>

                  {batchJob && (
                    <div className="pt-2 border-t border-slate-800 space-y-1.5">
                      <div className="flex items-center justify-between gap-2 text-xs">
                        <span className="text-slate-200 truncate">{batchJob.detail}</span>
                        <div className="flex items-center gap-2 shrink-0 tabular-nums">
                          <span className="text-slate-400">
                            {batchJob.completed}/{batchJob.total} ({batchJob.progress}%)
                          </span>
                          {batchJob.stage === 'running' && (
                            <button
                              type="button"
                              onClick={() => trendsApi.cancelTrendJob(batchJob.job_id).catch(() => {})}
                              className="rounded border border-rose-500/30 bg-rose-500/10 px-2 py-0.5 text-[10px] text-rose-400 hover:bg-rose-500/20 cursor-pointer"
                            >
                              终止
                            </button>
                          )}
                        </div>
                      </div>
                      <div className="h-1.5 w-full rounded-full bg-slate-800 overflow-hidden">
                        <div
                          className={`h-full transition-all duration-300 ${
                            useFanqieCardStyle ? 'bg-[#fa6725]' : useQidianCardStyle ? 'bg-[#bf2c24]' : 'bg-slate-100'
                          }`}
                          style={{ width: `${batchJob.progress}%` }}
                        />
                      </div>
                    </div>
                  )}
                </div>
              )}

              {/* Book List Body */}
              {isCurrentFetching && (!activeList || activeList.items.length === 0) ? (
                <div className="py-16 flex flex-col items-center justify-center gap-3 text-xs text-slate-400">
                  <Loader2 className="w-6 h-6 animate-spin text-slate-300" />
                  <div>正在通过本地浏览器渲染实时榜单，请稍候（约 3–10 秒）...</div>
                </div>
              ) : !activeList || filteredItems.length === 0 ? (
                <div className="py-14 rounded-xl border border-dashed border-slate-800 flex flex-col items-center justify-center gap-3 text-center px-4">
                  <div className="text-sm font-medium text-slate-200">
                    {isFanqieMode
                      ? '请在左侧选择一个细分榜单（如「西方奇幻」「东方仙侠」「都市日常」）'
                      : isFanqieAppMode
                        ? '请在左侧选择番茄 APP 榜单或上方切换分类（直连官方接口，无需 Cookie）'
                        : isQidianMode
                          ? '请在左侧选择一个起点榜单（如「月票榜」「畅销榜」「签约作家新书榜」）'
                          : isSearchMode
                            ? '请在上方选择起点或番茄，输入题材/关键词后点击「搜索榜单」'
                            : '请输入榜单链接并点击「打开榜单」'}
                  </div>
                  <button
                    type="button"
                    disabled={isCurrentFetching || (isSearchMode && !searchKeyword.trim())}
                    onClick={() =>
                      isFanqieMode
                        ? openBoard('男频阅读榜·西方奇幻', `${_FQ}/rank/1_2_1141`, 'fanqie', true)
                        : isFanqieAppMode
                          ? openFanqieAppBoard(fqAppAlgoType, fqAppCategoryId, fqAppGender, true)
                          : isQidianMode
                            ? openBoard('起点·月票榜', `${_QD}/rank/yuepiao/`, 'qidian', true)
                            : isSearchMode
                              ? runSearchBoard(searchPlatform, searchKeyword)
                              : doScanUrl(sourceName, url, 'auto', topN)
                    }
                    className={`inline-flex items-center gap-1.5 rounded-lg px-4 py-2 text-xs font-semibold transition cursor-pointer disabled:opacity-50 ${
                      useFanqieCardStyle
                        ? 'bg-[#fa6725] text-white'
                        : useQidianCardStyle
                          ? 'bg-[#bf2c24] text-white'
                          : 'bg-slate-100 text-slate-950'
                    }`}
                  >
                    {isSearchMode ? <Search className="w-3.5 h-3.5" /> : <RefreshCw className="w-3.5 h-3.5" />}
                    {isSearchMode ? '立即搜索当前关键词' : '立即加载当前榜单'}
                  </button>
                </div>
              ) : useQidianCardStyle ? (
                /* ==================== QIDIAN OFFICIAL RANK LIST UI ==================== */
                <div className="divide-y divide-slate-800">
                  {filteredItems.map((it) => {
                    const checked = selectedIds.includes(it.id);
                    const matchedRec = findBookReportForItem(it);
                    const parsedRep = parseReportJson(matchedRec?.report_json || it.deconstruct_report);
                    const isRecRunning = matchedRec?.status === 'running' || matchedRec?.status === 'queued';
                    const isBusy = singleBusyId === it.id || isRecRunning;
                    const itemUrl = resolveBookUrl('qidian', it.book_id, it.book_url);
                    const statusChip = parsedRep
                      ? formatDeconstructStatusChip(
                          matchedRec?.source_mode || it.source_mode || parsedRep.source_mode,
                          matchedRec?.chapters_analyzed || it.chapters_analyzed || parsedRep.requested_chapters
                        )
                      : null;
                    const rankBadgeClass =
                      it.rank_num === 1
                        ? 'bg-[#bf2c24] text-white'
                        : it.rank_num === 2
                          ? 'bg-[#e67225] text-white'
                          : it.rank_num === 3
                            ? 'bg-[#e6bf25] text-white'
                            : 'bg-slate-800 text-slate-400';

                    return (
                      <div
                        key={it.id}
                        onClick={() => toggleItem(it.id)}
                        className={`py-4 px-2 cursor-pointer transition flex items-start gap-4 rounded-lg ${
                          checked ? 'bg-slate-950/70' : 'hover:bg-slate-950/40'
                        }`}
                      >
                        {/* Multi-select Checkbox */}
                        <div className="pt-1 shrink-0">
                          <div
                            className={`w-4 h-4 rounded flex items-center justify-center border transition ${
                              checked
                                ? 'bg-[#bf2c24] border-[#bf2c24] text-white'
                                : 'border-slate-700 bg-slate-950'
                            }`}
                          >
                            {checked ? <Check className="w-3 h-3" /> : <Square className="w-2.5 h-2.5 opacity-0" />}
                          </div>
                        </div>

                        {/* Cover with Qidian Top-Left Rank Ribbon */}
                        <div
                          onClick={(e) => {
                            e.stopPropagation();
                            openBookDetail(it);
                          }}
                          title="点击查看完整简介与书籍详情"
                          className="w-[82px] h-[110px] rounded border border-slate-800 bg-slate-950 overflow-hidden shrink-0 relative flex items-center justify-center shadow-xs cursor-pointer"
                        >
                          <span
                            className={`absolute top-0 left-0 z-10 px-1.5 py-0.5 text-[11px] font-bold tabular-nums leading-none ${rankBadgeClass}`}
                          >
                            {it.rank_num}
                          </span>
                          {it.cover_url ? (
                            <img
                              src={it.cover_url}
                              alt={it.title}
                              referrerPolicy="no-referrer"
                              loading="lazy"
                              onError={(e) => {
                                (e.currentTarget as HTMLImageElement).style.display = 'none';
                              }}
                              className="w-full h-full object-cover"
                            />
                          ) : null}
                          <span className="text-[10px] text-slate-500 px-1.5 text-center line-clamp-3 select-none">
                            {it.title}
                          </span>
                        </div>

                        {/* Middle Qidian Book Metadata */}
                        <div className="flex-1 min-w-0 space-y-1.5">
                          <div className="flex items-center gap-1.5 flex-wrap">
                            <button
                              type="button"
                              onMouseEnter={() => scheduleHoverPrefetch(it)}
                              onMouseLeave={cancelHoverPrefetch}
                              onClick={(e) => {
                                e.stopPropagation();
                                openBookDetail(it);
                              }}
                              title="点击查看完整简介与书籍详情"
                              className="text-left text-[16px] font-bold text-slate-100 hover:text-[#bf2c24] hover:underline underline-offset-4 transition truncate cursor-pointer"
                            >
                              {it.title}
                            </button>
                            {itemUrl && (
                              <a
                                href={itemUrl}
                                target="_blank"
                                rel="noreferrer"
                                onClick={(e) => e.stopPropagation()}
                                title="跳转起点原书网址"
                                className="inline-flex items-center justify-center rounded p-1 text-slate-400 hover:text-[#bf2c24] hover:bg-slate-800/60 transition shrink-0"
                              >
                                <ExternalLink className="w-3.5 h-3.5" />
                              </a>
                            )}
                            {isRecRunning ? (
                              <span className="inline-flex items-center gap-1 rounded border border-amber-500/30 bg-amber-500/10 px-1.5 py-0.5 text-[10px] text-amber-400">
                                <Loader2 className="w-2.5 h-2.5 animate-spin" />
                                拆解中 {matchedRec?.progress || 10}%
                              </span>
                            ) : statusChip ? (
                              <span className={`rounded border px-1.5 py-0.5 text-[10px] ${statusChip.cls}`}>
                                {statusChip.text}
                              </span>
                            ) : null}
                          </div>

                          <div className="flex items-center gap-2 text-xs text-slate-500 flex-wrap">
                            <span>{it.author || '未知作者'}</span>
                            {it.category && (
                              <>
                                <span>|</span>
                                <span>{it.category}</span>
                              </>
                            )}
                          </div>

                          {it.synopsis && (
                            <p className="text-[13px] text-slate-400 line-clamp-2 leading-relaxed">
                              {it.synopsis}
                            </p>
                          )}

                          {it.stats_text && (
                            <div className="text-xs text-slate-500 truncate">{it.stats_text}</div>
                          )}

                          {continueItemPickerId === it.id && (
                            <div
                              onClick={(e) => e.stopPropagation()}
                              className="rounded-lg border border-slate-800 bg-slate-950 px-3 py-2 flex flex-wrap items-center gap-2 text-xs"
                            >
                              <span className="text-slate-300 font-medium">
                                续拆第 {(matchedRec?.chapters_analyzed || it.chapters_analyzed || Number(parsedRep?.requested_chapters) || 3) + 1} 章起：
                              </span>
                              {[3, 5, 10].map((preset) => (
                                <button
                                  key={preset}
                                  type="button"
                                  onClick={() => setContinueItemChapters(String(preset))}
                                  className={`rounded px-2 py-0.5 text-[11px] border tabular-nums transition cursor-pointer ${
                                    Number(continueItemChapters) === preset
                                      ? 'border-[#bf2c24] bg-[#bf2c24] text-white font-semibold'
                                      : 'border-slate-800 bg-slate-900 text-slate-300 hover:border-slate-700'
                                  }`}
                                >
                                  +{preset} 章
                                </button>
                              ))}
                              <div className="inline-flex items-center gap-1 rounded border border-slate-800 bg-slate-900 px-1.5 py-0.5 text-[11px]">
                                <input
                                  type="number"
                                  min={1}
                                  max={30}
                                  value={continueItemChapters}
                                  onChange={(e) => setContinueItemChapters(e.target.value)}
                                  className="w-9 bg-transparent text-center text-slate-100 font-mono tabular-nums focus:outline-none"
                                />
                                <span className="text-slate-500">章</span>
                              </div>
                              <button
                                type="button"
                                onClick={async () => {
                                  const addN = Math.max(1, Math.min(30, Number(continueItemChapters) || 5));
                                  setContinueItemPickerId(null);
                                  if (matchedRec) {
                                    await handleContinueReport(matchedRec.id, addN, it.title);
                                  } else {
                                    const baseCh = it.chapters_analyzed || Number(parsedRep?.requested_chapters) || 3;
                                    setSingleBusyId(it.id);
                                    try {
                                      await trendsApi.deconstructItem(it.id, baseCh + addN, tryOnlineFetch, true);
                                      await loadBookReports();
                                      showToast(`已启动拆解《${it.title}》（前 ${baseCh + addN} 章）`);
                                    } catch (err) {
                                      setError((err as Error).message);
                                    } finally {
                                      setSingleBusyId(null);
                                    }
                                  }
                                }}
                                className="rounded bg-[#bf2c24] px-2.5 py-1 text-[11px] font-semibold text-white hover:opacity-90 cursor-pointer"
                              >
                                确认续拆
                              </button>
                              <button
                                type="button"
                                onClick={() => setContinueItemPickerId(null)}
                                className="text-[11px] text-slate-400 hover:text-slate-100 px-1 cursor-pointer"
                              >
                                取消
                              </button>
                            </div>
                          )}
                        </div>

                        {/* Right Qidian Action Column */}
                        <div
                          className="w-32 shrink-0 flex flex-col items-stretch gap-2 pt-1"
                          onClick={(e) => e.stopPropagation()}
                        >
                          <button
                            type="button"
                            disabled={isBusy}
                            onClick={() => {
                              if (parsedRep || (matchedRec?.chapters_analyzed || it.chapters_analyzed || 0) > 0) {
                                setContinueItemPickerId((prev) => (prev === it.id ? null : it.id));
                              } else {
                                void handleDeconstructSingle(it);
                              }
                            }}
                            className="inline-flex items-center justify-center gap-1 rounded bg-[#bf2c24] px-3 py-1.5 text-xs font-semibold text-white hover:opacity-90 disabled:opacity-50 transition cursor-pointer"
                          >
                            {isBusy ? <Loader2 className="w-3 h-3 animate-spin" /> : <Sparkles className="w-3 h-3" />}
                            {isRecRunning ? '拆解中...' : parsedRep ? '续拆后续' : 'AI 拆书'}
                          </button>

                          {parsedRep ? (
                            <button
                              type="button"
                              onClick={() => {
                                if (matchedRec) {
                                  setInspectReportId(matchedRec.id);
                                  setInspectItemId(null);
                                } else {
                                  setInspectItemId(it.id);
                                  setInspectReportId(null);
                                }
                              }}
                              className="rounded border border-[#bf2c24]/40 bg-slate-950 px-2.5 py-1 text-xs text-[#bf2c24] hover:bg-[#bf2c24]/10 transition cursor-pointer"
                            >
                              查看拆书报告
                            </button>
                          ) : null}

                          <button
                            type="button"
                            onClick={() =>
                              setReaderTarget({
                                kind: matchedRec ? 'report' : 'item',
                                id: matchedRec ? matchedRec.id : it.id,
                                title: it.title,
                                author: it.author,
                                category: it.category,
                                statsText: it.stats_text,
                                bookUrl: itemUrl,
                                defaultChapters: Math.max(3, matchedRec?.chapters_analyzed || effectiveChapters),
                              })
                            }
                            className="inline-flex items-center justify-center gap-1 rounded border border-slate-800 bg-slate-950 px-2.5 py-1 text-xs text-slate-200 hover:border-slate-700 transition cursor-pointer"
                          >
                            <BookOpen className="w-3 h-3" />
                            阅读/下载
                          </button>

                          <div className="flex items-center justify-center gap-2 text-[11px]">
                            <button
                              type="button"
                              onClick={() => openBookDetail(it)}
                              className="text-slate-400 hover:text-slate-100 transition cursor-pointer"
                            >
                              简介详情
                            </button>
                            <span className="text-slate-700">·</span>
                            <button
                              type="button"
                              onClick={() => {
                                trendsApi
                                  .addCompetitorWatch({
                                    platform: activeList?.platform || 'qidian',
                                    title: it.title,
                                    book_id: it.book_id || '',
                                    book_url: itemUrl || '',
                                    author: it.author || '',
                                    category: it.category || '',
                                    cover_url: it.cover_url || '',
                                    board_name: activeList?.source_name || '',
                                    rank_num: it.rank_num,
                                    stats_text: it.stats_text || '',
                                  })
                                  .then(() => showToast(`已将《${it.title}》加入竞品黑马监控池`))
                                  .catch((err) => setError((err as Error).message));
                              }}
                              className="text-slate-400 hover:text-[#bf2c24] transition cursor-pointer"
                            >
                              追更监控
                            </button>
                            {itemUrl && (
                              <>
                                <span className="text-slate-700">·</span>
                                <a
                                  href={itemUrl}
                                  target="_blank"
                                  rel="noreferrer"
                                  className="text-slate-400 hover:text-[#bf2c24] transition"
                                >
                                  原书页
                                </a>
                              </>
                            )}
                          </div>
                        </div>
                      </div>
                    );
                  })}
                </div>
              ) : (
                /* ==================== FANQIE OFFICIAL ORIGINAL RANK UI (Image 2 style) ==================== */
                <div className="space-y-3">
                  {filteredItems.map((it) => {
                    const checked = selectedIds.includes(it.id);
                    const isTop3 = it.rank_num <= 3;
                    const matchedRec = findBookReportForItem(it);
                    const parsedRep = parseReportJson(matchedRec?.report_json || it.deconstruct_report);
                    const isRecRunning = matchedRec?.status === 'running' || matchedRec?.status === 'queued';
                    const isBusy = singleBusyId === it.id || isRecRunning;
                    const rankStr = String(it.rank_num).padStart(2, '0');
                    const itemUrl = resolveBookUrl(
                      activeList?.platform || (useFanqieCardStyle ? 'fanqie' : 'custom'),
                      it.book_id,
                      it.book_url
                    );
                    const statusChip = parsedRep
                      ? formatDeconstructStatusChip(
                          matchedRec?.source_mode || it.source_mode || parsedRep.source_mode,
                          matchedRec?.chapters_analyzed || it.chapters_analyzed || parsedRep.requested_chapters
                        )
                      : null;

                    const isAuthorEntry = isFanqieAppAuthorRank || (!it.book_id && !it.book_url);
                    return (
                      <div
                        key={it.id}
                        onClick={() => {
                          if (!isAuthorEntry) toggleItem(it.id);
                        }}
                        className={`rounded-xl border p-4 transition flex items-start gap-4 ${
                          isAuthorEntry ? '' : 'cursor-pointer'
                        } ${
                          checked
                            ? 'border-[#fa6725]/60 bg-[#fa6725]/5 shadow-xs'
                            : 'border-slate-800/70 bg-slate-950/60 hover:bg-slate-950 hover:border-slate-700'
                        }`}
                      >
                        {/* Multi-select Checkbox */}
                        {!isAuthorEntry && (
                          <div className="pt-9 shrink-0">
                            <div
                              className={`w-4 h-4 rounded flex items-center justify-center border transition ${
                                checked
                                  ? 'bg-[#fa6725] border-[#fa6725] text-white'
                                  : 'border-slate-700 bg-slate-900'
                              }`}
                            >
                              {checked ? <Check className="w-3 h-3" /> : <Square className="w-2.5 h-2.5 opacity-0" />}
                            </div>
                          </div>
                        )}

                        {/* Fanqie Large Golden Rank Number */}
                        <div className="w-10 pt-7 flex flex-col items-center shrink-0 select-none">
                          <span
                            className={`text-xl font-bold tabular-nums leading-none ${
                              isTop3 ? 'text-[#d4a359]' : 'text-slate-400'
                            }`}
                          >
                            {rankStr}
                          </span>
                          <span className="text-[11px] text-slate-500 mt-1">-</span>
                        </div>

                        {/* Fanqie Large Vertical Book Cover */}
                        <div
                          onClick={(e) => {
                            e.stopPropagation();
                            openBookDetail(it);
                          }}
                          title="点击查看完整简介与书籍详情"
                          className="w-[88px] h-[116px] rounded-md border border-slate-800 bg-slate-900 overflow-hidden shrink-0 flex items-center justify-center shadow-xs cursor-pointer"
                        >
                          {it.cover_url ? (
                            <img
                              src={it.cover_url}
                              alt={it.title}
                              referrerPolicy="no-referrer"
                              loading="lazy"
                              onError={(e) => {
                                (e.currentTarget as HTMLImageElement).style.display = 'none';
                              }}
                              className="w-full h-full object-cover"
                            />
                          ) : null}
                          <span className="text-[10px] text-slate-500 px-1.5 text-center line-clamp-3 select-none">
                            {it.title}
                          </span>
                        </div>

                        {/* Fanqie Right Info Area */}
                        <div className="flex-1 min-w-0 flex flex-col justify-between min-h-[116px] gap-1.5">
                          <div className="space-y-1">
                            <div className="flex items-start justify-between gap-3">
                              <div className="flex items-center gap-1.5 flex-wrap min-w-0">
                                <button
                                  type="button"
                                  onMouseEnter={() => scheduleHoverPrefetch(it)}
                                  onMouseLeave={cancelHoverPrefetch}
                                  onClick={(e) => {
                                    e.stopPropagation();
                                    openBookDetail(it);
                                  }}
                                  title="点击查看完整简介与书籍详情"
                                  className="text-left text-[16px] font-semibold text-slate-100 hover:text-[#fa6725] hover:underline underline-offset-4 transition truncate cursor-pointer"
                                >
                                  {it.title}
                                </button>
                                {itemUrl && (
                                  <a
                                    href={itemUrl}
                                    target="_blank"
                                    rel="noreferrer"
                                    onClick={(e) => e.stopPropagation()}
                                    title="跳转原书网址"
                                    className="inline-flex items-center justify-center rounded p-1 text-slate-400 hover:text-[#fa6725] hover:bg-slate-800/60 transition shrink-0"
                                  >
                                    <ExternalLink className="w-3.5 h-3.5" />
                                  </a>
                                )}
                                {isRecRunning ? (
                                  <span className="inline-flex items-center gap-1 rounded border border-amber-500/30 bg-amber-500/10 px-1.5 py-0.5 text-[10px] text-amber-400">
                                    <Loader2 className="w-2.5 h-2.5 animate-spin" />
                                    拆解中 {matchedRec?.progress || 10}%
                                  </span>
                                ) : statusChip ? (
                                  <span className={`rounded border px-1.5 py-0.5 text-[10px] ${statusChip.cls}`}>
                                    {statusChip.text}
                                  </span>
                                ) : null}
                              </div>

                              {/* Inline Action Buttons */}
                              <div
                                className="flex items-center gap-1.5 shrink-0 flex-wrap justify-end"
                                onClick={(e) => e.stopPropagation()}
                              >
                                {isAuthorEntry ? (
                                  <button
                                    type="button"
                                    onClick={() => {
                                      setPlatformTab('search');
                                      setSearchPlatform('fanqie');
                                      setSearchKeyword(it.title);
                                      runSearchBoard('fanqie', it.title);
                                    }}
                                    className="inline-flex items-center gap-1 rounded-lg bg-[#fa6725] px-3 py-1 text-xs font-semibold text-white hover:opacity-90 transition cursor-pointer"
                                  >
                                    <Search className="w-3 h-3" />
                                    搜该作者作品
                                  </button>
                                ) : (
                                  <>
                                    <button
                                      type="button"
                                      disabled={isBusy}
                                      onClick={() => {
                                        if (parsedRep || (matchedRec?.chapters_analyzed || it.chapters_analyzed || 0) > 0) {
                                          setContinueItemPickerId((prev) => (prev === it.id ? null : it.id));
                                        } else {
                                          void handleDeconstructSingle(it);
                                        }
                                      }}
                                      className="inline-flex items-center gap-1 rounded-lg bg-[#fa6725] px-3 py-1 text-xs font-semibold text-white hover:opacity-90 disabled:opacity-50 transition cursor-pointer"
                                    >
                                      {isBusy ? <Loader2 className="w-3 h-3 animate-spin" /> : <Sparkles className="w-3 h-3" />}
                                      {isRecRunning ? '拆解中...' : parsedRep ? '续拆后续' : 'AI 拆书'}
                                    </button>
                                    <button
                                      type="button"
                                      onClick={() =>
                                        setReaderTarget({
                                          kind: matchedRec ? 'report' : 'item',
                                          id: matchedRec ? matchedRec.id : it.id,
                                          title: it.title,
                                          author: it.author,
                                          category: it.category,
                                          statsText: it.stats_text,
                                          bookUrl: itemUrl,
                                          defaultChapters: Math.max(3, matchedRec?.chapters_analyzed || effectiveChapters),
                                        })
                                      }
                                      title="直观阅读或下载拉取到的小说原文，检查是否存在缺字/乱码"
                                      className="inline-flex items-center gap-1 rounded-lg border border-slate-800 bg-slate-900 px-2.5 py-1 text-xs text-slate-200 hover:border-slate-700 transition cursor-pointer"
                                    >
                                      <BookOpen className="w-3 h-3" />
                                      阅读/下载
                                    </button>
                                    {parsedRep && (
                                      <button
                                        type="button"
                                        onClick={() => {
                                          if (matchedRec) {
                                            setInspectReportId(matchedRec.id);
                                            setInspectItemId(null);
                                          } else {
                                            setInspectItemId(it.id);
                                            setInspectReportId(null);
                                          }
                                        }}
                                        className="rounded-lg border border-slate-800 bg-slate-900 px-2.5 py-1 text-xs text-slate-200 hover:border-slate-700 transition cursor-pointer"
                                      >
                                        查看拆书报告
                                      </button>
                                    )}
                                  </>
                                )}
                              </div>
                            </div>

                            <div className="text-xs text-slate-400">
                              {isAuthorEntry
                                ? it.category || '番茄热门作者'
                                : it.author &&
                                    it.author.replace(/[《》\s]+/g, '') !== it.title.replace(/[《》\s]+/g, '')
                                  ? it.author
                                  : '未知作者'}
                            </div>

                            {it.synopsis && (
                              <p className="text-[13px] text-slate-400 line-clamp-2 leading-relaxed">
                                {it.synopsis}
                              </p>
                            )}

                            {continueItemPickerId === it.id && (
                              <div
                                onClick={(e) => e.stopPropagation()}
                                className="rounded-lg border border-slate-800 bg-slate-900 px-3 py-2 flex flex-wrap items-center gap-2 text-xs mt-1"
                              >
                                <span className="text-slate-300 font-medium">
                                  续拆第 {(matchedRec?.chapters_analyzed || it.chapters_analyzed || Number(parsedRep?.requested_chapters) || 3) + 1} 章起：
                                </span>
                                {[3, 5, 10].map((preset) => (
                                  <button
                                    key={preset}
                                    type="button"
                                    onClick={() => setContinueItemChapters(String(preset))}
                                    className={`rounded px-2 py-0.5 text-[11px] border tabular-nums transition cursor-pointer ${
                                      Number(continueItemChapters) === preset
                                        ? 'border-[#fa6725] bg-[#fa6725] text-white font-semibold'
                                        : 'border-slate-800 bg-slate-950 text-slate-300 hover:border-slate-700'
                                    }`}
                                  >
                                    +{preset} 章
                                  </button>
                                ))}
                                <div className="inline-flex items-center gap-1 rounded border border-slate-800 bg-slate-950 px-1.5 py-0.5 text-[11px]">
                                  <input
                                    type="number"
                                    min={1}
                                    max={30}
                                    value={continueItemChapters}
                                    onChange={(e) => setContinueItemChapters(e.target.value)}
                                    className="w-9 bg-transparent text-center text-slate-100 font-mono tabular-nums focus:outline-none"
                                  />
                                  <span className="text-slate-500">章</span>
                                </div>
                                <button
                                  type="button"
                                  onClick={async () => {
                                    const addN = Math.max(1, Math.min(30, Number(continueItemChapters) || 5));
                                    setContinueItemPickerId(null);
                                    if (matchedRec) {
                                      await handleContinueReport(matchedRec.id, addN, it.title);
                                    } else {
                                      const baseCh = it.chapters_analyzed || Number(parsedRep?.requested_chapters) || 3;
                                      setSingleBusyId(it.id);
                                      try {
                                        await trendsApi.deconstructItem(it.id, baseCh + addN, tryOnlineFetch, true);
                                        await loadBookReports();
                                        showToast(`已启动拆解《${it.title}》（前 ${baseCh + addN} 章）`);
                                      } catch (err) {
                                        setError((err as Error).message);
                                      } finally {
                                        setSingleBusyId(null);
                                      }
                                    }
                                  }}
                                  className="rounded bg-[#fa6725] px-2.5 py-1 text-[11px] font-semibold text-white hover:opacity-90 cursor-pointer"
                                >
                                  确认续拆
                                </button>
                                <button
                                  type="button"
                                  onClick={() => setContinueItemPickerId(null)}
                                  className="text-[11px] text-slate-400 hover:text-slate-100 px-1 cursor-pointer"
                                >
                                  取消
                                </button>
                              </div>
                            )}
                          </div>

                          <div className="flex items-center justify-between gap-2 text-xs text-slate-500 pt-1">
                            <span className="truncate">
                              {it.stats_text || (it.category ? `分类：${it.category}` : '连载中')}
                            </span>
                            <div className="flex items-center gap-2.5 shrink-0" onClick={(e) => e.stopPropagation()}>
                              <button
                                type="button"
                                onClick={() => openBookDetail(it)}
                                className="text-slate-400 hover:text-slate-100 transition cursor-pointer"
                              >
                                简介详情
                              </button>
                              <button
                                type="button"
                                onClick={() => {
                                  trendsApi
                                    .addCompetitorWatch({
                                      platform: activeList?.platform || 'fanqie',
                                      title: it.title,
                                      book_id: it.book_id || '',
                                      book_url: itemUrl || '',
                                      author: it.author || '',
                                      category: it.category || '',
                                      cover_url: it.cover_url || '',
                                      board_name: activeList?.source_name || '',
                                      rank_num: it.rank_num,
                                      stats_text: it.stats_text || '',
                                    })
                                    .then(() => showToast(`已将《${it.title}》加入竞品黑马监控池`))
                                    .catch((err) => setError((err as Error).message));
                                }}
                                className="text-slate-400 hover:text-[#fa6725] transition cursor-pointer"
                              >
                                追更监控
                              </button>
                              {itemUrl && (
                                <a
                                  href={itemUrl}
                                  target="_blank"
                                  rel="noreferrer"
                                  className="inline-flex items-center gap-1 text-slate-400 hover:text-[#fa6725] transition"
                                >
                                  原书页 <ExternalLink className="w-3 h-3" />
                                </a>
                              )}
                            </div>
                          </div>
                        </div>
                      </div>
                    );
                  })}
                </div>
              )}
            </div>
            )}
          </div>
        </div>

        {/* Slide-over History Drawer */}
        {historyOpen && (
          <div className="w-72 border-l border-slate-800 bg-slate-900 p-3.5 flex flex-col gap-2.5 shrink-0 overflow-hidden shadow-xl">
            <div className="flex items-center justify-between text-xs font-semibold text-slate-100 shrink-0">
              <span>历史扫榜快照 ({lists.length})</span>
              <button
                type="button"
                onClick={() => setHistoryOpen(false)}
                className="text-slate-400 hover:text-slate-100 p-0.5 cursor-pointer"
              >
                <X className="w-4 h-4" />
              </button>
            </div>
            <div className="flex-1 overflow-y-auto space-y-1.5 pr-0.5">
              {lists.length === 0 ? (
                <div className="rounded-xl border border-dashed border-slate-800 p-6 text-center text-xs text-slate-500">
                  暂无历史记录
                </div>
              ) : (
                lists.map((l) => {
                  const active = activeList?.id === l.id;
                  return (
                    <div
                      key={l.id}
                      onClick={() => {
                        setActiveList(l);
                        setSelectedIds([]);
                        setReport(l.trend_report || null);
                        if (l.items.length === 0 && listItemCount(l) > 0) void ensureRankListFull(l);
                        setSourceName(l.source_name);
                        setUrl(l.url);
                        activeUrlRef.current = l.url;
                        if (isFanqieAppRankUrl(l.url)) {
                          const p = parseFanqieAppUrlParams(l.url);
                          setPlatformTab('fanqie_app');
                          setFqAppAlgoType(p.algoType);
                          setFqAppCategoryId(p.catId);
                          setFqAppGender(p.gender);
                        } else if (isSearchBoardUrl(l.url)) {
                          setPlatformTab('search');
                          setSearchPlatform(l.platform === 'qidian' ? 'qidian' : 'fanqie');
                          const kw = extractKeywordFromSearchUrl(l.url);
                          if (kw) setSearchKeyword(kw);
                        } else if (l.platform === 'fanqie' || l.platform === 'qidian') {
                          setPlatformTab(l.platform);
                          lastBoardByPlatformRef.current[l.platform] = { name: l.source_name, url: l.url };
                        }
                      }}
                      className={`group rounded-xl border p-2.5 cursor-pointer transition space-y-1 ${
                        active
                          ? 'border-slate-500 bg-slate-950'
                          : 'border-slate-800/80 bg-slate-950/40 hover:bg-slate-950 hover:border-slate-700'
                      }`}
                    >
                      <div className="flex items-center justify-between gap-2">
                        <span className="text-xs font-medium text-slate-100 truncate">{l.source_name}</span>
                        <button
                          type="button"
                          onClick={async (e) => {
                            e.stopPropagation();
                            await trendsApi.deleteRank(l.id);
                            if (activeList?.id === l.id) setActiveList(null);
                            await loadLists();
                          }}
                          className="opacity-0 group-hover:opacity-100 text-slate-500 hover:text-rose-400 transition cursor-pointer shrink-0"
                          title="删除记录"
                        >
                          <Trash2 className="w-3.5 h-3.5" />
                        </button>
                      </div>
                      <div className="text-[10px] text-slate-500 tabular-nums">
                        {listItemCount(l)} 本书 · {l.created_at}
                      </div>
                    </div>
                  );
                })
              )}
              {listsHasMore && (
                <button
                  type="button"
                  disabled={loadingMoreLists}
                  onClick={loadMoreLists}
                  className="w-full rounded-xl border border-slate-800 bg-slate-950/60 py-1.5 text-[11px] text-slate-300 hover:bg-slate-900 hover:text-slate-100 disabled:opacity-50 transition cursor-pointer"
                >
                  {loadingMoreLists ? '加载中...' : '加载更多历史榜单'}
                </button>
              )}
            </div>
          </div>
        )}
      </div>
      )}
    </div>

    {detailModalItem && (() => {
      const it = detailModalItem;
      const d = detailData && detailData.item_id === it.id ? detailData : null;
      const matchedRec = findBookReportForItem(it);
      const parsedRep = parseReportJson(matchedRec?.report_json || it.deconstruct_report);
      const isRecRunning = matchedRec?.status === 'running' || matchedRec?.status === 'queued';
      const isBusy = singleBusyId === it.id || isRecRunning;
      const plat = d?.platform || activeList?.platform || effectivePlatform;
      const accentBg = plat === 'qidian' ? 'bg-[#bf2c24]' : plat === 'fanqie' ? 'bg-[#fa6725]' : 'bg-slate-100 text-slate-950';
      const platLabel = plat === 'qidian' ? '起点中文网' : plat === 'fanqie' ? '番茄小说网' : '自定义榜单';
      const fullSynopsis = (d?.synopsis || it.synopsis || '').trim();
      const rawDisplayAuthor = (d?.author || it.author || '').trim();
      const displayAuthor =
        rawDisplayAuthor &&
        rawDisplayAuthor.replace(/[《》\s]+/g, '') !== it.title.replace(/[《》\s]+/g, '')
          ? rawDisplayAuthor
          : '未知作者';
      const displayAuthorLevel = (d?.author_level || '').trim();
      const displayCategory = d?.category || it.category || '';
      const displayCover = d?.cover_url || it.cover_url || '';
      const displayStats = (d?.stats_text || it.stats_text || '').trim();
      const displayLatest = (d?.latest_chapter || '').trim();
      const displayTags = d?.tags && d.tags.length > 0 ? d.tags : [];
      const detailUrl = resolveBookUrl(plat, it.book_id, d?.book_url || it.book_url);
      const detailStatusChip = parsedRep
        ? formatDeconstructStatusChip(
            matchedRec?.source_mode || it.source_mode || parsedRep.source_mode,
            matchedRec?.chapters_analyzed || it.chapters_analyzed || parsedRep.requested_chapters
          )
        : null;
      const detailDownloadUrl = matchedRec
        ? trendsApi.getReportChaptersDownloadUrl(matchedRec.id, 'txt', Math.max(10, matchedRec.chapters_analyzed || effectiveChapters), false, false)
        : trendsApi.getItemChaptersDownloadUrl(it.id, 'txt', Math.max(10, effectiveChapters), false, false);
      const detailDownloadWithReviewsUrl = matchedRec
        ? trendsApi.getReportChaptersDownloadUrl(matchedRec.id, 'txt', Math.max(10, matchedRec.chapters_analyzed || effectiveChapters), false, true)
        : trendsApi.getItemChaptersDownloadUrl(it.id, 'txt', Math.max(10, effectiveChapters), false, true);

      return (
        <ModalShell
          open={true}
          onClose={() => {
            detailReqSeqRef.current += 1;
            setDetailModalItem(null);
            setDetailData(null);
            setDetailLoading(false);
          }}
          maxWidthClass="max-w-2xl"
          zIndexClass="z-[60]"
          title={
            <div className="flex items-center gap-2 flex-wrap">
              <span className={`inline-flex items-center rounded px-1.5 py-0.5 text-[11px] font-bold tabular-nums text-white ${accentBg}`}>
                #{it.rank_num}
              </span>
              <span className="text-base font-bold text-slate-100">{it.title}</span>
              {detailUrl && (
                <a
                  href={detailUrl}
                  target="_blank"
                  rel="noreferrer"
                  title="跳转原书网址"
                  className="inline-flex items-center justify-center rounded p-1 text-slate-400 hover:text-slate-100 hover:bg-slate-800/70 transition"
                >
                  <ExternalLink className="w-3.5 h-3.5" />
                </a>
              )}
              <span className="rounded border border-slate-800 bg-slate-950 px-1.5 py-0.5 text-[10px] font-normal text-slate-400">
                {platLabel}
              </span>
              {isRecRunning ? (
                <span className="inline-flex items-center gap-1 rounded border border-amber-500/30 bg-amber-500/10 px-1.5 py-0.5 text-[10px] font-normal text-amber-400">
                  <Loader2 className="w-2.5 h-2.5 animate-spin" />
                  拆解中 {matchedRec?.progress || 10}%
                </span>
              ) : detailStatusChip ? (
                <span className={`rounded border px-1.5 py-0.5 text-[10px] font-normal ${detailStatusChip.cls}`}>
                  {detailStatusChip.text}
                </span>
              ) : null}
            </div>
          }
          subtitle={
            <span>
              {d?.source_name || activeList?.source_name || sourceName}
              {it.book_id ? ` · ID ${it.book_id}` : ''}
            </span>
          }
          footer={
            <div className="flex flex-wrap items-center justify-between gap-2">
              <div className="flex items-center gap-2 flex-wrap">
                <button
                  type="button"
                  disabled={isBusy}
                  onClick={async () => {
                    const hasExisting = Boolean(parsedRep || (matchedRec?.chapters_analyzed || it.chapters_analyzed || 0) > 0);
                    if (hasExisting) {
                      const addN = Math.max(1, Math.min(30, Number(continueItemChapters) || 5));
                      if (matchedRec) {
                        await handleContinueReport(matchedRec.id, addN, it.title);
                      } else {
                        const baseCh = it.chapters_analyzed || Number(parsedRep?.requested_chapters) || 3;
                        setSingleBusyId(it.id);
                        try {
                          await trendsApi.deconstructItem(it.id, baseCh + addN, tryOnlineFetch, true);
                          await loadBookReports();
                          showToast(`已启动追加续拆《${it.title}》第 ${baseCh + 1}–${baseCh + addN} 章`);
                        } catch (err) {
                          setError((err as Error).message);
                        } finally {
                          setSingleBusyId(null);
                        }
                      }
                    } else {
                      void handleDeconstructSingle(it);
                    }
                  }}
                  className={`inline-flex items-center gap-1.5 rounded-lg px-3.5 py-1.5 text-xs font-semibold text-white hover:opacity-90 disabled:opacity-50 transition cursor-pointer ${accentBg}`}
                >
                  {isBusy ? <Loader2 className="w-3.5 h-3.5 animate-spin" /> : <Sparkles className="w-3.5 h-3.5" />}
                  {isRecRunning
                    ? '拆解中...'
                    : parsedRep || (matchedRec?.chapters_analyzed || it.chapters_analyzed || 0) > 0
                      ? `续拆后续（第 ${(matchedRec?.chapters_analyzed || it.chapters_analyzed || Number(parsedRep?.requested_chapters) || 3) + 1} 章起 +${Math.max(1, Math.min(30, Number(continueItemChapters) || 5))} 章）`
                      : `AI 拆书（前 ${effectiveChapters} 章）`}
                </button>
                {parsedRep && (
                  <button
                    type="button"
                    onClick={() => {
                      setDetailModalItem(null);
                      setReaderTarget(null);
                      if (matchedRec) {
                        setInspectReportId(matchedRec.id);
                        setInspectItemId(null);
                      } else {
                        setInspectItemId(it.id);
                        setInspectReportId(null);
                      }
                    }}
                    className="inline-flex items-center gap-1.5 rounded-lg border border-slate-700 bg-slate-900 px-3 py-1.5 text-xs font-medium text-slate-200 hover:border-slate-500 transition cursor-pointer"
                  >
                    <BookOpen className="w-3.5 h-3.5" />
                    查看拆书报告
                  </button>
                )}
                <button
                  type="button"
                  onClick={() => {
                    setDetailModalItem(null);
                    setReaderTarget({
                      kind: matchedRec ? 'report' : 'item',
                      id: matchedRec ? matchedRec.id : it.id,
                      title: it.title,
                      author: displayAuthor,
                      category: displayCategory,
                      statsText: displayStats,
                      bookUrl: detailUrl,
                      defaultChapters: Math.max(3, matchedRec?.chapters_analyzed || effectiveChapters),
                    });
                  }}
                  className="inline-flex items-center gap-1.5 rounded-lg border border-slate-700 bg-slate-900 px-3 py-1.5 text-xs font-medium text-slate-200 hover:border-slate-500 transition cursor-pointer"
                >
                  <BookOpen className="w-3.5 h-3.5" />
                  阅读原文
                </button>
                <button
                  type="button"
                  onClick={async () => {
                    try {
                      const safeTitle = it.title.replace(/[\\/:*?"<>|]+/g, '_').trim() || 'novel';
                      const safeAuthor = (it.author || '').replace(/[\\/:*?"<>|]+/g, '_').trim() || '未知作者';
                      const res = await downloadTextFromApi(
                        detailDownloadUrl,
                        `${safeTitle}-${safeAuthor}-${Math.max(10, matchedRec?.chapters_analyzed || effectiveChapters)}章.txt`
                      );
                      if (res.ok) {
                        showToast(res.path ? `已保存至：${res.path}` : `已导出 ${res.filename}`);
                      }
                    } catch (err) {
                      setError(`下载失败：${(err as Error).message}`);
                    }
                  }}
                  className="inline-flex items-center gap-1.5 rounded-lg border border-slate-800 bg-slate-900 px-3 py-1.5 text-xs text-slate-300 hover:text-slate-100 hover:border-slate-700 transition cursor-pointer"
                >
                  <Download className="w-3.5 h-3.5" />
                  下载 TXT
                </button>
                <button
                  type="button"
                  onClick={async () => {
                    try {
                      const safeTitle = it.title.replace(/[\\/:*?"<>|]+/g, '_').trim() || 'novel';
                      const safeAuthor = (it.author || '').replace(/[\\/:*?"<>|]+/g, '_').trim() || '未知作者';
                      const res = await downloadTextFromApi(
                        detailDownloadWithReviewsUrl,
                        `${safeTitle}-${safeAuthor}-${Math.max(10, matchedRec?.chapters_analyzed || effectiveChapters)}章-含书评.txt`
                      );
                      if (res.ok) {
                        showToast(res.path ? `已保存至：${res.path}` : `已导出 ${res.filename}`);
                      }
                    } catch (err) {
                      setError(`下载失败：${(err as Error).message}`);
                    }
                  }}
                  title="下载小说正文并附带全书热评/差评与高热段评（适合离线精读或 AI 深度分析）"
                  className="inline-flex items-center gap-1.5 rounded-lg border border-slate-700 bg-slate-900 px-3 py-1.5 text-xs text-slate-200 hover:text-slate-100 hover:border-slate-500 transition cursor-pointer"
                >
                  <MessageSquareText className="w-3.5 h-3.5" />
                  TXT+书评
                </button>
                {detailUrl && (
                  <a
                    href={detailUrl}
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
                onClick={() => {
                  detailReqSeqRef.current += 1;
                  setDetailModalItem(null);
                  setDetailData(null);
                  setDetailLoading(false);
                }}
                className="rounded-lg border border-slate-800 bg-slate-900 px-3 py-1.5 text-xs text-slate-400 hover:text-slate-100 hover:border-slate-700 transition cursor-pointer"
              >
                关闭
              </button>
            </div>
          }
        >
          <div className="space-y-4">
            <div className="flex flex-col sm:flex-row items-start gap-4">
              {/* Cover */}
              <div className="w-28 h-36 rounded-lg border border-slate-800 bg-slate-950 overflow-hidden shrink-0 flex items-center justify-center shadow-xs">
                {displayCover ? (
                  <img
                    src={displayCover}
                    alt={it.title}
                    referrerPolicy="no-referrer"
                    onError={(e) => {
                      (e.currentTarget as HTMLImageElement).style.display = 'none';
                    }}
                    className="w-full h-full object-cover"
                  />
                ) : (
                  <span className="text-xs text-slate-500 px-2 text-center">{it.title}</span>
                )}
              </div>

              {/* Meta Details */}
              <div className="flex-1 min-w-0 space-y-2.5">
                <div className="grid grid-cols-1 sm:grid-cols-2 gap-2 text-xs">
                  <div className="rounded-lg border border-slate-800/80 bg-slate-950/60 px-3 py-2">
                    <div className="text-[10px] text-slate-500">作者</div>
                    <div className="text-slate-100 font-medium mt-0.5 break-words flex items-center gap-1.5 flex-wrap">
                      <span>{displayAuthor}</span>
                      {displayAuthorLevel && (
                        <span className="rounded border border-amber-500/35 bg-amber-500/10 px-1.5 py-0.2 text-[10px] font-semibold text-amber-400">
                          {displayAuthorLevel}
                        </span>
                      )}
                    </div>
                  </div>
                  <div className="rounded-lg border border-slate-800/80 bg-slate-950/60 px-3 py-2">
                    <div className="text-[10px] text-slate-500">分类 / 状态</div>
                    <div className="text-slate-100 font-medium mt-0.5 break-words">
                      {[displayCategory || '未分类', d?.status, d?.word_count].filter(Boolean).join(' · ')}
                    </div>
                  </div>
                </div>

                {(() => {
                  const fmtCompact = (n: number, unit = '') =>
                    n >= 100000000
                      ? `${(n / 100000000).toFixed(2)}亿${unit}`
                      : n >= 10000
                        ? `${(n / 10000).toFixed(1)}万${unit}`
                        : `${n}${unit}`;
                  const chips: Array<{ label: string; cls: string }> = [];
                  if (d?.read_num && d.read_num > 0) {
                    const rr = d.read_retention_pct && d.read_retention_pct > 0 ? ` · 留存${d.read_retention_pct}%` : '';
                    chips.push({ label: `在读 ${fmtCompact(d.read_num)}${rr}`, cls: 'border-[#fa6725]/35 bg-[#fa6725]/10 text-[#fa6725]' });
                  }
                  if (d?.bookshelf_num && d.bookshelf_num > 0) {
                    const sr = d.shelf_retention_pct && d.shelf_retention_pct > 0 ? ` · 留存${d.shelf_retention_pct}%` : '';
                    chips.push({ label: `书架 ${fmtCompact(d.bookshelf_num)}${sr}`, cls: 'border-slate-700 bg-slate-900 text-slate-300' });
                  }
                  if (d?.listen_count && d.listen_count > 0) {
                    const lr = d.listen_ratio_pct && d.listen_ratio_pct > 0 ? ` (${d.listen_ratio_pct}%)` : '';
                    chips.push({ label: `听书 ${fmtCompact(d.listen_count)}${lr}`, cls: 'border-indigo-500/35 bg-indigo-500/10 text-indigo-300' });
                  }
                  if (d?.ticket_num && d.ticket_num > 0) {
                    chips.push({ label: `月票 ${fmtCompact(d.ticket_num)}`, cls: 'border-[#bf2c24]/35 bg-[#bf2c24]/10 text-[#bf2c24]' });
                  }
                  if (d?.recommend_num && d.recommend_num > 0) {
                    const wr = d.week_recommend_num && d.week_recommend_num > 0 ? ` · 周推${fmtCompact(d.week_recommend_num)}` : '';
                    chips.push({ label: `推荐 ${fmtCompact(d.recommend_num)}${wr}`, cls: 'border-slate-700 bg-slate-900 text-slate-300' });
                  } else if (d?.week_recommend_num && d.week_recommend_num > 0) {
                    chips.push({ label: `周推 ${fmtCompact(d.week_recommend_num)}`, cls: 'border-slate-700 bg-slate-900 text-slate-300' });
                  }
                  if (d?.is_vip) {
                    chips.push({ label: 'VIP上架', cls: 'border-amber-500/35 bg-amber-500/10 text-amber-400' });
                  }
                  if (d?.fans_num && d.fans_num > 0) {
                    chips.push({ label: `粉丝/收藏 ${fmtCompact(d.fans_num)}`, cls: 'border-slate-700 bg-slate-900 text-slate-300' });
                  }
                  if (d?.score_num && d.score_num > 0) {
                    chips.push({
                      label: `${d.score_num.toFixed(1)} 分`,
                      cls: d.score_num >= 9.0 ? 'border-emerald-500/35 bg-emerald-500/10 text-emerald-400' : 'border-slate-700 bg-slate-900 text-slate-300',
                    });
                  }
                  if (d?.quality_rate && d.quality_rate > 0) {
                    chips.push({ label: `官方质量分 ${d.quality_rate}`, cls: 'border-emerald-500/30 bg-emerald-500/10 text-emerald-300' });
                  }
                  if (d?.keep_publish_days && d.keep_publish_days >= 3) {
                    const dw = d.daily_avg_words && d.daily_avg_words > 0 ? ` · 日均${d.daily_avg_words}字` : '';
                    chips.push({ label: `连更 ${d.keep_publish_days} 天${dw}`, cls: 'border-slate-700 bg-slate-900 text-slate-300' });
                  } else if (d?.daily_avg_words && d.daily_avg_words > 0) {
                    chips.push({ label: `日均 ${d.daily_avg_words} 字`, cls: 'border-slate-700 bg-slate-900 text-slate-300' });
                  }
                  if (d?.book_short_name) {
                    chips.push({ label: `曾用短名：${d.book_short_name}`, cls: 'border-slate-700 bg-slate-900 text-slate-400' });
                  }
                  if (d?.serial_count && d.serial_count > 0) {
                    const acw = d.avg_chapter_words && d.avg_chapter_words > 0 ? ` · 章均${d.avg_chapter_words}字` : '';
                    chips.push({ label: `共 ${d.serial_count} 章${acw}`, cls: 'border-slate-700 bg-slate-900 text-slate-300' });
                  } else if (d?.avg_chapter_words && d.avg_chapter_words > 0) {
                    chips.push({ label: `章均 ${d.avg_chapter_words} 字`, cls: 'border-slate-700 bg-slate-900 text-slate-300' });
                  }
                  if (d?.role) {
                    chips.push({ label: `主角：${d.role}`, cls: 'border-sky-500/30 bg-sky-500/10 text-sky-400' });
                  }
                  if (d?.update_ts && d.update_ts >= 1000000000 && d.status !== '已完结') {
                    const daysAgo = Math.max(0, Math.floor((Date.now() / 1000 - d.update_ts) / 86400));
                    if (daysAgo <= 3) {
                      chips.push({ label: '日更活跃', cls: 'border-emerald-500/35 bg-emerald-500/10 text-emerald-400' });
                    } else if (daysAgo >= 30) {
                      chips.push({ label: `停更 ${daysAgo} 天`, cls: 'border-amber-500/35 bg-amber-500/10 text-amber-400' });
                    }
                  }
                  if (!chips.length) return null;
                  return (
                    <div className="flex flex-wrap items-center gap-1.5 text-[11px] tabular-nums">
                      {chips.map((c) => (
                        <span key={c.label} className={`rounded-md border px-2 py-0.5 font-medium ${c.cls}`}>
                          {c.label}
                        </span>
                      ))}
                    </div>
                  );
                })()}

                {detailLoading && !d ? (
                  showDetailSkeleton ? (
                    <div className="flex items-center gap-1.5 h-6">
                      <span className="h-5 w-14 rounded-md bg-slate-800/80 animate-pulse" />
                      <span className="h-5 w-16 rounded-md bg-slate-800/80 animate-pulse" />
                      <span className="h-5 w-12 rounded-md bg-slate-800/80 animate-pulse" />
                    </div>
                  ) : (
                    <div className="h-6" />
                  )
                ) : displayTags.length > 0 ? (
                  <div className="flex items-center gap-1.5 flex-wrap min-h-6">
                    {displayTags.map((tag) => (
                      <span
                        key={tag}
                        className="rounded-md border border-slate-800 bg-slate-950 px-2 py-0.5 text-[11px] text-slate-300"
                      >
                        {tag}
                      </span>
                    ))}
                  </div>
                ) : null}

                {(displayStats || displayLatest) && (
                  <div className="rounded-lg border border-slate-800/80 bg-slate-950/60 px-3 py-2 text-xs space-y-1">
                    <div className="text-[10px] text-slate-500">最新更新 / 榜单动态</div>
                    {displayStats && <div className="text-slate-300 leading-relaxed break-words">{displayStats}</div>}
                    {displayLatest && (!displayStats || !displayStats.includes(displayLatest)) && (
                      <div className="text-slate-300 leading-relaxed break-words">最新章节：{displayLatest}</div>
                    )}
                  </div>
                )}
              </div>
            </div>

            {/* Full Untruncated Synopsis (Zero-Flicker Stable Container) */}
            <div className="rounded-xl border border-slate-800 bg-slate-950/70 p-4 space-y-2 min-h-[140px]">
              <div className="flex items-center justify-between gap-2">
                <span className="text-xs font-semibold text-slate-200">完整简介</span>
                {detailLoading && showDetailSkeleton ? (
                  <span className="inline-flex items-center gap-1 text-[11px] text-slate-400">
                    <Loader2 className="w-3 h-3 animate-spin" />
                    正在加载完整简介...
                  </span>
                ) : d?.detail_enriched ? (
                  <span className="text-[10px] text-emerald-400">已同步原站完整信息</span>
                ) : null}
              </div>
              {detailLoading && !d ? (
                showDetailSkeleton ? (
                  <div className="space-y-2.5 pt-1">
                    <div className="h-3.5 w-full rounded bg-slate-800/75 animate-pulse" />
                    <div className="h-3.5 w-11/12 rounded bg-slate-800/75 animate-pulse" />
                    <div className="h-3.5 w-4/5 rounded bg-slate-800/75 animate-pulse" />
                  </div>
                ) : null
              ) : fullSynopsis ? (
                <div className="text-[13px] text-slate-300 leading-7 whitespace-pre-line break-words">
                  {fullSynopsis}
                </div>
              ) : (
                <div className="text-xs text-slate-500">暂无简介信息，可点击下方「打开原网页」查看。</div>
              )}
            </div>

            <BookReviewsPanel kind="item" id={it.id} />
          </div>
        </ModalShell>
      );
    })()}

    {(inspectedRecord || inspectedItem) && inspectedReport && (
      <DeconstructReportModal
        inspectedRecord={inspectedRecord}
        inspectedItem={inspectedItem}
        inspectedReport={inspectedReport}
        inspectedTitle={inspectedTitle}
        inspectedAuthor={inspectedAuthor}
        inspectedCategory={inspectedCategory}
        projects={projects}
        onContinueReport={(reportId, addCh, title) => {
          handleContinueReport(reportId, addCh, title);
          setViewMode('reports');
        }}
        onOpenReader={(target) => setReaderTarget(target)}
        onOpenBookDetail={() => {
          if (inspectedRecord) {
            setReportDetailTarget({ kind: 'report', record: inspectedRecord });
          } else if (inspectedItem) {
            openBookDetail(inspectedItem);
          }
        }}
        onShowToast={showToast}
        onError={setError}
        onClose={() => {
          setInspectItemId(null);
          setInspectReportId(null);
        }}
      />
    )}

    {readerTarget && (
      <ChapterReaderModal
        target={readerTarget}
        onClose={() => setReaderTarget(null)}
        onOpenBookDetail={() => {
          if (readerTarget.kind === 'report') {
            const matchedRec = bookReports.find((r) => r.id === readerTarget.id);
            if (matchedRec) {
              setReportDetailTarget({ kind: 'report', record: matchedRec });
              return;
            }
          } else {
            const foundItem =
              activeList?.items.find((x) => x.id === readerTarget.id) ||
              lists.flatMap((l) => l.items).find((x) => x.id === readerTarget.id);
            if (foundItem) {
              openBookDetail(foundItem);
              return;
            }
          }
          const byTitleRec = bookReports.find((r) => r.title === readerTarget.title);
          if (byTitleRec) {
            setReportDetailTarget({ kind: 'report', record: byTitleRec });
            return;
          }
          const byTitleItem =
            activeList?.items.find((x) => x.title === readerTarget.title) ||
            lists.flatMap((l) => l.items).find((x) => x.title === readerTarget.title);
          if (byTitleItem) {
            openBookDetail(byTitleItem);
          }
        }}
      />
    )}

    {reportDetailTarget && (
      <BookDetailModal
        target={reportDetailTarget}
        onClose={() => setReportDetailTarget(null)}
        onOpenReport={(rec) => {
          setReaderTarget(null);
          setInspectReportId(rec.id);
          setInspectItemId(null);
        }}
        onOpenReader={(rec) => {
          const recUrl = resolveBookUrl(rec.platform, rec.book_id, rec.book_url);
          setReaderTarget({
            kind: 'report',
            id: rec.id,
            title: rec.title,
            author: rec.author,
            category: rec.category,
            statsText: rec.stats_text,
            bookUrl: recUrl,
            defaultChapters: Math.max(3, rec.chapters_analyzed || 10),
          });
        }}
        onRetryReport={(rec) => {
          void handleRetryReport(rec.id, rec.title, rec.chapters_analyzed || undefined);
        }}
        onToast={showToast}
        onError={setError}
      />
    )}
    </>
  );
}
