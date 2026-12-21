import { useEffect, useState } from 'react';
import { Loader2, MessageSquareText, RefreshCw, ThumbsDown, ThumbsUp } from 'lucide-react';
import { trendsApi } from '../api';
import type { BookReviewsResponse } from '../types';

interface Props {
  kind: 'item' | 'report';
  id: number;
}

export function BookReviewsPanel({ kind, id }: Props) {
  const [expanded, setExpanded] = useState(false);
  const [data, setData] = useState<BookReviewsResponse | null>(null);
  const [loading, setLoading] = useState(false);
  const [loadingMore, setLoadingMore] = useState(false);
  const [error, setError] = useState('');
  const [filter, setFilter] = useState<'all' | 'positive' | 'negative'>('all');
  const [sortMode, setSortMode] = useState<'hot' | 'latest'>('hot');

  useEffect(() => {
    setData(null);
    setExpanded(false);
    setError('');
    setFilter('all');
    setSortMode('hot');
  }, [kind, id]);

  const loadReviews = async (forceRefresh = false, offset = 0, sort: 'hot' | 'latest' = sortMode) => {
    if (offset > 0) {
      setLoadingMore(true);
    } else {
      setLoading(true);
    }
    setError('');
    try {
      const res =
        kind === 'report'
          ? await trendsApi.getReportReviews(id, forceRefresh, offset, sort)
          : await trendsApi.getItemReviews(id, forceRefresh, offset, sort);
      setData(res);
    } catch (err) {
      setError((err as Error).message || '拉取书评失败');
    } finally {
      setLoading(false);
      setLoadingMore(false);
    }
  };

  const handleToggle = () => {
    const next = !expanded;
    setExpanded(next);
    if (next && !data && !loading) {
      void loadReviews(false);
    }
  };

  const filteredList = (() => {
    if (!data) return [];
    if (filter === 'positive') return data.reviews.filter((r) => r.sentiment === 'positive');
    if (filter === 'negative') return data.reviews.filter((r) => r.sentiment === 'negative');
    return data.reviews;
  })();

  return (
    <div className="rounded-xl border border-slate-800 bg-slate-950/60 overflow-hidden">
      <div className="px-3.5 py-2.5 flex items-center justify-between gap-2">
        <button
          type="button"
          onClick={handleToggle}
          className="flex items-center gap-2 text-xs font-semibold text-slate-200 hover:text-slate-100 transition cursor-pointer"
        >
          <MessageSquareText className="w-3.5 h-3.5 text-slate-400" />
          <span>读者真实书评与差评速览</span>
          {data && data.total_count > 0 && (
            <span className="text-[10px] font-normal text-slate-400 tabular-nums">
              （{data.total_count} 条 · 好评 {data.positive_count} / 吐槽 {data.negative_count}）
            </span>
          )}
        </button>
        <div className="flex items-center gap-1.5">
          {expanded && (
            <button
              type="button"
              disabled={loading}
              onClick={() => void loadReviews(true)}
              title="重新在线拉取最新书评"
              className="inline-flex items-center gap-1 rounded border border-slate-800 bg-slate-900 px-2 py-0.5 text-[10px] text-slate-400 hover:text-slate-100 disabled:opacity-40 cursor-pointer"
            >
              {loading ? <Loader2 className="w-2.5 h-2.5 animate-spin" /> : <RefreshCw className="w-2.5 h-2.5" />}
              刷新
            </button>
          )}
          <button
            type="button"
            onClick={handleToggle}
            className="text-[11px] text-slate-400 hover:text-slate-100 cursor-pointer"
          >
            {expanded ? '收起' : '展开查看'}
          </button>
        </div>
      </div>

      {expanded && (
        <div className="border-t border-slate-800/80 px-3.5 py-3 space-y-2.5">
          {loading && !data ? (
            <div className="py-4 flex items-center justify-center gap-2 text-xs text-slate-400">
              <Loader2 className="w-4 h-4 animate-spin" />
              正在拉取原站读者书评...
            </div>
          ) : error ? (
            <div className="text-xs text-rose-400 flex items-center justify-between gap-2">
              <span>{error}</span>
              <button
                type="button"
                onClick={() => void loadReviews(true)}
                className="rounded border border-rose-500/40 px-2 py-0.5 text-[10px] text-rose-300 cursor-pointer"
              >
                重试
              </button>
            </div>
          ) : !data || data.total_count === 0 ? (
            <div className="text-xs text-slate-500 leading-relaxed">
              {data?.notice || '暂未拉取到公开书评数据，可点击右上角「刷新」重试或前往原网页查看。'}
            </div>
          ) : (
            <>
              <div className="flex flex-wrap items-center justify-between gap-2">
                <div className="inline-flex items-center gap-1 rounded-lg border border-slate-800 bg-slate-900 p-0.5 text-[11px]">
                  {(
                    [
                      ['all', `全部 (${data.total_count})`],
                      ['positive', `好评高光 (${data.positive_count})`],
                      ['negative', `差评毒点 (${data.negative_count})`],
                    ] as const
                  ).map(([k, lbl]) => (
                    <button
                      key={k}
                      type="button"
                      onClick={() => setFilter(k)}
                      className={`rounded-md px-2 py-0.5 transition cursor-pointer ${
                        filter === k
                          ? 'bg-slate-100 text-slate-950 font-semibold'
                          : 'text-slate-400 hover:text-slate-100'
                      }`}
                    >
                      {lbl}
                    </button>
                  ))}
                </div>
                <div className="flex items-center gap-2 flex-wrap">
                  <div className="inline-flex items-center gap-0.5 rounded-lg border border-slate-800 bg-slate-900 p-0.5 text-[10px]">
                    {(['hot', 'latest'] as const).map((sm) => (
                      <button
                        key={sm}
                        type="button"
                        disabled={loading || loadingMore}
                        onClick={() => {
                          if (sortMode === sm) return;
                          setSortMode(sm);
                          void loadReviews(true, 0, sm);
                        }}
                        className={`rounded px-1.5 py-0.5 transition cursor-pointer ${
                          sortMode === sm
                            ? 'bg-slate-700 text-slate-100 font-semibold'
                            : 'text-slate-400 hover:text-slate-100'
                        }`}
                      >
                        {sm === 'hot' ? '最热' : '最新'}
                      </button>
                    ))}
                  </div>
                  {data.avg_rating > 0 && (
                    <span className="text-[11px] text-amber-400 font-medium tabular-nums">
                      抽样均分：{data.avg_rating}
                    </span>
                  )}
                </div>
              </div>

              {filteredList.length === 0 ? (
                <div className="text-xs text-slate-500 py-2">当前筛选分类下暂无书评。</div>
              ) : (
                <div className="space-y-2 max-h-72 overflow-y-auto pr-1">
                  {filteredList.map((rv) => {
                    const isPos = rv.sentiment === 'positive';
                    const isNeg = rv.sentiment === 'negative';
                    return (
                      <div
                        key={rv.review_id}
                        className="rounded-lg border border-slate-800/80 bg-slate-900/70 px-3 py-2 space-y-1 text-xs"
                      >
                        <div className="flex items-center justify-between gap-2 text-[10px]">
                          <div className="flex items-center gap-1.5 min-w-0">
                            <span className="font-medium text-slate-300 truncate">{rv.author || '书友'}</span>
                            <span
                              className={`inline-flex items-center gap-0.5 rounded px-1.5 py-0.2 border ${
                                isNeg
                                  ? 'border-rose-500/35 bg-rose-500/10 text-rose-300'
                                  : isPos
                                    ? 'border-emerald-500/35 bg-emerald-500/10 text-emerald-300'
                                    : 'border-slate-700 bg-slate-950 text-slate-400'
                              }`}
                            >
                              {isNeg ? (
                                <ThumbsDown className="w-2.5 h-2.5" />
                              ) : isPos ? (
                                <ThumbsUp className="w-2.5 h-2.5" />
                              ) : null}
                              {isNeg ? '吐槽/毒点' : isPos ? '好评' : '中评'}
                            </span>
                            {rv.rating > 0 && (
                              <span className="text-amber-400 tabular-nums">{rv.rating}分</span>
                            )}
                          </div>
                          {rv.likes > 0 && (
                            <span className="text-slate-500 tabular-nums shrink-0">赞 {rv.likes}</span>
                          )}
                        </div>
                        <p className="text-slate-300 leading-relaxed break-words">{rv.content}</p>
                      </div>
                    );
                  })}

                  {data.has_more && (
                    <button
                      type="button"
                      disabled={loadingMore}
                      onClick={() => void loadReviews(false, data.next_offset || data.total_count, sortMode)}
                      className="w-full rounded-lg border border-slate-800 bg-slate-900/80 py-1.5 text-[11px] font-medium text-slate-300 hover:text-slate-100 hover:border-slate-700 disabled:opacity-50 flex items-center justify-center gap-1.5 transition cursor-pointer"
                    >
                      {loadingMore ? (
                        <>
                          <Loader2 className="w-3 h-3 animate-spin" />
                          正在加载更多书评...
                        </>
                      ) : (
                        `加载更多书评（已加载 ${data.total_count} 条${
                          data.total_remote && data.total_remote > data.total_count ? ` / 共 ${data.total_remote}+ 条` : ''
                        }）`
                      )}
                    </button>
                  )}
                </div>
              )}
            </>
          )}
        </div>
      )}
    </div>
  );
}
