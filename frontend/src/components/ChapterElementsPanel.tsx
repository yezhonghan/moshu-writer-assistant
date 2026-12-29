import { AlertTriangle, Bookmark, Link2, RefreshCw, Sparkles, User, MapPin, Package, CalendarClock, X } from 'lucide-react';
import type { ChapterElementsResponse } from '../types';

interface ChapterElementsPanelProps {
  data: ChapterElementsResponse | null;
  loading: boolean;
  onRefresh: () => void;
  onJumpToTerm: (term: string) => void;
  onClose?: () => void;
}

const GROUP_META = [
  { key: 'characters' as const, label: '人物', icon: User, tone: 'text-sky-300 border-sky-500/30 bg-sky-500/10' },
  { key: 'locations' as const, label: '地点', icon: MapPin, tone: 'text-emerald-300 border-emerald-500/30 bg-emerald-500/10' },
  { key: 'items' as const, label: '物品', icon: Package, tone: 'text-amber-300 border-amber-500/30 bg-amber-500/10' },
  { key: 'events' as const, label: '事件', icon: CalendarClock, tone: 'text-violet-300 border-violet-500/30 bg-violet-500/10' },
];

export function ChapterElementsPanel({
  data,
  loading,
  onRefresh,
  onJumpToTerm,
  onClose,
}: ChapterElementsPanelProps) {
  return (
    <div className="flex flex-col h-full min-h-0 border-l border-slate-800 bg-slate-950/95 text-slate-200">
      <div className="flex items-center justify-between gap-2 px-3 py-2 border-b border-slate-800 shrink-0">
        <div className="flex items-center gap-1.5 text-xs font-semibold">
          <Bookmark className="w-3.5 h-3.5 text-amber-400" />
          <span>本章要素</span>
          <span className="text-[10px] font-normal px-1.5 py-0.5 rounded bg-emerald-500/15 text-emerald-300 border border-emerald-500/30">
            0 Token
          </span>
        </div>
        <div className="flex items-center gap-1">
          <button
            type="button"
            onClick={onRefresh}
            disabled={loading}
            data-tip="重新本地扫描本章人物、地点、物品、冲突与衔接条（不消耗 LLM Token）"
            className="p-1 rounded border border-slate-700 text-slate-400 hover:text-slate-100 hover:bg-slate-800 cursor-pointer disabled:opacity-50"
          >
            <RefreshCw className={`w-3.5 h-3.5 ${loading ? 'animate-spin' : ''}`} />
          </button>
          {onClose && (
            <button
              type="button"
              onClick={onClose}
              className="p-1 rounded border border-slate-700 text-slate-400 hover:text-slate-100 hover:bg-slate-800 cursor-pointer"
            >
              <X className="w-3.5 h-3.5" />
            </button>
          )}
        </div>
      </div>

      <div className="flex-1 overflow-y-auto p-3 space-y-3 text-xs">
        {loading && !data ? (
          <div className="text-slate-400 text-center py-8">正在本地解析本章要素...</div>
        ) : !data ? (
          <div className="text-slate-500 text-center py-8">请先选择章节</div>
        ) : (
          <>
            {/* 衔接条 */}
            {data.continuity && (
              <div className="rounded-lg border border-amber-500/35 bg-amber-500/8 p-2.5 space-y-1">
                <div className="flex items-center justify-between text-[11px] font-medium text-amber-300">
                  <span className="inline-flex items-center gap-1">
                    <Link2 className="w-3 h-3" />
                    衔接条 · {data.continuity.stage_range}
                  </span>
                  <span className="text-[10px] text-amber-200/80 truncate max-w-[120px]">
                    {data.continuity.stage_title}
                  </span>
                </div>
                {data.continuity.monetize_item && (
                  <div className="text-[11px] text-slate-200">
                    <span className="text-amber-300/90">下幕变现物品：</span>
                    <button
                      type="button"
                      onClick={() => onJumpToTerm(data.continuity!.monetize_item)}
                      className="underline decoration-dotted hover:text-amber-200 cursor-pointer"
                    >
                      {data.continuity.monetize_item}
                    </button>
                  </div>
                )}
                {data.continuity.hook_summary && (
                  <div className="text-[11px] text-slate-300 leading-5">
                    {data.continuity.hook_summary}
                  </div>
                )}
              </div>
            )}

            {/* 冲突预警 */}
            {data.conflicts.length > 0 && (
              <div className="rounded-lg border border-rose-500/35 bg-rose-500/8 p-2.5 space-y-1.5">
                <div className="flex items-center gap-1 text-[11px] font-medium text-rose-300">
                  <AlertTriangle className="w-3.5 h-3.5" />
                  <span>冲突预警 ({data.conflicts.length})</span>
                </div>
                {data.conflicts.map((c, idx) => (
                  <button
                    key={`${c.kind}-${c.term}-${idx}`}
                    type="button"
                    onClick={() => onJumpToTerm(c.term)}
                    className="w-full text-left p-1.5 rounded border border-rose-500/20 bg-slate-950/60 hover:border-rose-400/50 transition cursor-pointer"
                  >
                    <div className="text-[11px] text-rose-200 leading-4">{c.message}</div>
                    {c.snippet && (
                      <div className="text-[10px] text-slate-400 mt-0.5 truncate">{c.snippet}</div>
                    )}
                  </button>
                ))}
              </div>
            )}

            {/* 人物 / 地点 / 物品 / 事件 */}
            {GROUP_META.map(({ key, label, icon: Icon, tone }) => {
              const entries = data.groups[key] || [];
              return (
                <div key={key} className="space-y-1.5">
                  <div className="flex items-center justify-between text-[11px] text-slate-400">
                    <span className="inline-flex items-center gap-1 font-medium text-slate-300">
                      <Icon className="w-3 h-3" />
                      {label}
                    </span>
                    <span>{entries.length}</span>
                  </div>
                  {entries.length === 0 ? (
                    <div className="text-[10px] text-slate-500 pl-1">本章未匹配到已建档{label}</div>
                  ) : (
                    <div className="flex flex-wrap gap-1.5">
                      {entries.map((entry) => (
                        <button
                          key={`${key}-${entry.name}`}
                          type="button"
                          onClick={() => onJumpToTerm(entry.name)}
                          title={`细纲 ${entry.outline_count} 次 / 正文 ${entry.content_count} 次\n${entry.snippet}`}
                          className={`inline-flex items-center gap-1 px-2 py-0.5 rounded-full border text-[11px] hover:opacity-90 transition cursor-pointer ${tone}`}
                        >
                          <span>{entry.name}</span>
                          <span className="opacity-75 text-[10px]">×{entry.total_count}</span>
                        </button>
                      ))}
                    </div>
                  )}
                </div>
              );
            })}

            {/* 待建档候选 */}
            <div className="space-y-1.5 pt-1 border-t border-slate-800/80">
              <div className="flex items-center justify-between text-[11px] text-slate-400">
                <span className="inline-flex items-center gap-1 font-medium text-slate-300">
                  <Sparkles className="w-3 h-3 text-amber-400" />
                  待建档候选
                </span>
                <span>{data.candidates.length}</span>
              </div>
              {data.candidates.length === 0 ? (
                <div className="text-[10px] text-slate-500 pl-1">暂无高频未建档候选词</div>
              ) : (
                <div className="flex flex-wrap gap-1.5">
                  {data.candidates.map((cand) => (
                    <button
                      key={cand.term}
                      type="button"
                      onClick={() => onJumpToTerm(cand.term)}
                      title={cand.snippet}
                      className="inline-flex items-center gap-1 px-2 py-0.5 rounded-md border border-slate-700 bg-slate-900 text-slate-300 hover:border-amber-500/40 text-[11px] cursor-pointer"
                    >
                      <span>{cand.term}</span>
                      <span className="text-[10px] text-slate-400">×{cand.count}</span>
                    </button>
                  ))}
                </div>
              )}
            </div>
          </>
        )}
      </div>
    </div>
  );
}
