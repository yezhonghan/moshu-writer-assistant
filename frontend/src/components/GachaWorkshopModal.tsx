import { useEffect, useState } from 'react';
import { BookPlus, Check, Clock, Dices, Loader2, Trash2, Wand2 } from 'lucide-react';
import { api } from '../api';
import { ModalShell } from './ui/ModalShell';
import type { GachaHistoryRecord, GachaProposal } from '../types';

export interface GachaBgState {
  loading: boolean;
  refining: boolean;
  results: GachaProposal[];
  selectedIdxs: number[];
  history: GachaHistoryRecord[];
  error: string;
  lastCompletedToast: string;
}

const gachaBgState: GachaBgState = {
  loading: false,
  refining: false,
  results: [],
  selectedIdxs: [],
  history: [],
  error: '',
  lastCompletedToast: '',
};

const gachaBgListeners = new Set<() => void>();
function emitGachaBgChange() {
  gachaBgListeners.forEach((fn) => fn());
}

export function subscribeGachaBg(listener: () => void): () => void {
  gachaBgListeners.add(listener);
  return () => {
    gachaBgListeners.delete(listener);
  };
}

export function getGachaBgSnapshot(): GachaBgState {
  return gachaBgState;
}

export function consumeGachaBgToast(): string {
  const msg = gachaBgState.lastCompletedToast;
  if (msg) {
    gachaBgState.lastCompletedToast = '';
  }
  return msg;
}

export function clearGachaBgError() {
  gachaBgState.error = '';
  emitGachaBgChange();
}

export async function refreshGachaBgHistory(force = false) {
  try {
    const list = await api.listGachaHistory(force, 20, 0);
    gachaBgState.history = list;
    emitGachaBgChange();
  } catch {
    // ignore transient error
  }
}

export async function startBackgroundGacha(params: {
  tags: string[];
  idea: string;
  genre: string;
  count: number;
}) {
  if (gachaBgState.loading || gachaBgState.refining) return;
  gachaBgState.loading = true;
  gachaBgState.error = '';
  emitGachaBgChange();
  try {
    const res = await api.gachaProposals(params);
    gachaBgState.results = res.proposals || [];
    gachaBgState.selectedIdxs = (res.proposals || []).map((_, i) => i);
    await refreshGachaBgHistory();
    gachaBgState.lastCompletedToast = `灵感抽卡完成（生成 ${gachaBgState.results.length} 套方案，已自动存入抽卡历史）`;
  } catch (err) {
    gachaBgState.error = err instanceof Error ? err.message : '抽卡失败';
  } finally {
    gachaBgState.loading = false;
    emitGachaBgChange();
  }
}

export async function startBackgroundGachaRefine(params: {
  proposals: GachaProposal[];
  selected_indices: number[];
  instruction: string;
  genre: string;
  tags: string[];
  idea: string;
}) {
  if (gachaBgState.loading || gachaBgState.refining) return;
  gachaBgState.refining = true;
  gachaBgState.error = '';
  emitGachaBgChange();
  try {
    const res = await api.refineGachaProposals(params);
    gachaBgState.results = res.proposals || [];
    await refreshGachaBgHistory();
    gachaBgState.lastCompletedToast = '已完成二次调整并记入抽卡历史';
  } catch (err) {
    gachaBgState.error = err instanceof Error ? err.message : '二次调整失败';
  } finally {
    gachaBgState.refining = false;
    emitGachaBgChange();
  }
}

const PRESET_GACHA_TAGS = [
  '熟练度面板',
  '词条合成',
  '模拟器',
  '无限回档',
  '幕后黑手',
  '剧透/日记',
  '苟道稳健',
  '极致爽感',
  '反套路',
  '迪化误解',
  '群像智斗',
  '民俗诡异',
  '赛博修仙',
  '宗门经营',
  '家族崛起',
  '无女主',
];

interface Props {
  onClose: () => void;
  onCreatedProject: (projectId: number, title: string) => Promise<void>;
  onOpenWizard: (title: string, genre: string, combinedLogline: string) => void;
}

export function GachaWorkshopModal({ onClose, onCreatedProject, onOpenWizard }: Props) {
  const [gachaGenre, setGachaGenre] = useState('');
  const [gachaTags, setGachaTags] = useState<string[]>(['熟练度面板', '苟道稳健']);
  const [gachaCustomTag, setGachaCustomTag] = useState('');
  const [gachaIdea, setGachaIdea] = useState('');
  const [gachaCount, setGachaCount] = useState<number>(3);
  const [gachaLoading, setGachaLoading] = useState(gachaBgState.loading);
  const [gachaResults, setGachaResults] = useState<GachaProposal[]>(gachaBgState.results);
  const [gachaHistory, setGachaHistory] = useState<GachaHistoryRecord[]>(gachaBgState.history);
  const [showGachaHistory, setShowGachaHistory] = useState(false);
  const [gachaHistoryHasMore, setGachaHistoryHasMore] = useState(false);
  const [loadingMoreHistory, setLoadingMoreHistory] = useState(false);
  const [gachaSelectedIdxs, setGachaSelectedIdxs] = useState<number[]>(gachaBgState.selectedIdxs);
  const [gachaRefineInput, setGachaRefineInput] = useState('');
  const [gachaRefining, setGachaRefining] = useState(gachaBgState.refining);
  const [gachaError, setGachaError] = useState(gachaBgState.error);
  const [gachaCreatingIdx, setGachaCreatingIdx] = useState<number | null>(null);

  useEffect(() => {
    const sync = () => {
      setGachaLoading(gachaBgState.loading);
      setGachaRefining(gachaBgState.refining);
      setGachaResults(gachaBgState.results);
      setGachaSelectedIdxs(gachaBgState.selectedIdxs);
      setGachaHistory(gachaBgState.history); setGachaHistoryHasMore(gachaBgState.history.length >= 20);
      setGachaError(gachaBgState.error);
    };
    const unsubscribe = subscribeGachaBg(sync);
    refreshGachaBgHistory();
    return unsubscribe;
  }, []);

  return (
    <ModalShell
      onClose={onClose}
      maxWidthClass="max-w-5xl"
      heightClass="max-h-[90vh]"
      title={
        <>
          <Dices className="w-4 h-4 text-slate-300" />
          <span>立项灵感抽卡工坊</span>
          {(gachaLoading || gachaRefining) && (
            <span className="inline-flex items-center gap-1 rounded-full border border-amber-500/30 bg-amber-500/10 px-2.5 py-0.5 text-[11px] font-normal text-amber-400">
              <Loader2 className="w-3 h-3 animate-spin" />
              后台推演中，可随时关闭弹窗
            </span>
          )}
        </>
      }
      subtitle="自由组合标签与脑洞，支持后台异步抽卡、历史记录回溯与按要求二次定向微调（全量或任选部分方案）"
      headerActions={
        <button
          type="button"
          onClick={() => {
            const next = !showGachaHistory;
            setShowGachaHistory(next);
            if (next) {
              refreshGachaBgHistory();
            }
          }}
          className={`inline-flex items-center gap-1.5 rounded-lg border px-3 py-1 text-xs transition cursor-pointer ${
            showGachaHistory
              ? 'border-slate-100 bg-slate-100 text-slate-950 font-semibold'
              : 'border-slate-700 bg-slate-950 text-slate-200 hover:bg-slate-800'
          }`}
        >
          <Clock className="w-3.5 h-3.5" />
          抽卡历史 {gachaHistory.length > 0 ? `(${gachaHistory.length})` : ''}
        </button>
      }
      bodyClassName="flex-1 overflow-y-auto p-6 space-y-5"
    >
          {showGachaHistory && (
            <div className="rounded-xl border border-slate-800 bg-slate-950/70 p-4 space-y-2.5">
              <div className="flex items-center justify-between text-xs font-semibold text-slate-100">
                <span>历史抽卡与微调记录（点击即可恢复方案）</span>
                <button
                  type="button"
                  onClick={() => api.listGachaHistory(true, 20, 0).then((rows) => { setGachaHistory(rows); setGachaHistoryHasMore(rows.length >= 20); }).catch(() => {})}
                  className="text-[11px] text-slate-400 hover:text-slate-100 cursor-pointer"
                >
                  刷新
                </button>
              </div>
              {gachaHistory.length === 0 ? (
                <div className="text-xs text-slate-500 py-3 text-center">暂无抽卡历史记录</div>
              ) : (
                <div className="max-h-48 overflow-y-auto space-y-1.5 pr-1">
                  {gachaHistory.map((h) => (
                    <div
                      key={h.id}
                      onClick={() => {
                        gachaBgState.results = h.proposals || [];
                        gachaBgState.selectedIdxs = (h.proposals || []).map((_, i) => i);
                        setGachaResults(h.proposals || []);
                        setGachaSelectedIdxs((h.proposals || []).map((_, i) => i));
                        if (h.genre) setGachaGenre(h.genre);
                        if (h.tags?.length) setGachaTags(h.tags);
                        if (h.idea) setGachaIdea(h.idea);
                        setShowGachaHistory(false);
                      }}
                      className="group rounded-lg border border-slate-800 bg-slate-900 px-3 py-2 flex items-center justify-between gap-2 cursor-pointer hover:border-slate-600 transition"
                    >
                      <div className="min-w-0 flex-1">
                        <div className="text-xs font-medium text-slate-100 truncate">
                          {h.note || `抽卡记录 #${h.id}`} ·{' '}
                          {(h.proposals || []).map((x) => `《${x.title}》`).join(' / ')}
                        </div>
                        <div className="text-[10px] text-slate-500 mt-0.5 tabular-nums truncate">
                          {h.created_at} · {h.genre || '不限流派'} · {(h.tags || []).join(' / ') || '自由发挥'}
                        </div>
                      </div>
                      <button
                        type="button"
                        onClick={async (e) => {
                          e.stopPropagation();
                          await api.deleteGachaHistory(h.id);
                          gachaBgState.history = gachaBgState.history.filter((x) => x.id !== h.id);
                          setGachaHistory((prev) => prev.filter((x) => x.id !== h.id));
                        }}
                        className="opacity-0 group-hover:opacity-100 text-slate-500 hover:text-rose-400 p-1 cursor-pointer"
                        title="删除记录"
                      >
                        <Trash2 className="w-3.5 h-3.5" />
                      </button>
                    </div>
                  ))}
                  {gachaHistoryHasMore && (
                    <button
                      type="button"
                      disabled={loadingMoreHistory}
                      onClick={async () => {
                        setLoadingMoreHistory(true);
                        try {
                          const more = await api.listGachaHistory(true, 20, gachaHistory.length);
                          setGachaHistory((prev) => {
                            const seen = new Set(prev.map((x) => x.id));
                            return [...prev, ...more.filter((x) => !seen.has(x.id))];
                          });
                          setGachaHistoryHasMore(more.length >= 20);
                        } catch {
                          // ignore transient error
                        } finally {
                          setLoadingMoreHistory(false);
                        }
                      }}
                      className="w-full rounded-lg border border-slate-800 bg-slate-900/70 py-1.5 text-[11px] text-slate-300 hover:bg-slate-800 hover:text-slate-100 disabled:opacity-50 transition cursor-pointer"
                    >
                      {loadingMoreHistory ? '加载中...' : '加载更多'}
                    </button>
                  )}
                </div>
              )}
            </div>
          )}

          <div className="rounded-xl border border-slate-800 bg-slate-950/60 p-4 space-y-4">
            <div className="grid grid-cols-1 md:grid-cols-4 gap-3">
              <div>
                <label className="block text-xs text-slate-400 mb-1">目标流派</label>
                <select
                  value={gachaGenre}
                  onChange={(e) => setGachaGenre(e.target.value)}
                  className="w-full rounded-lg border border-slate-700 bg-slate-900 px-3 py-2 text-xs text-slate-200"
                >
                  <option value="">不限（AI 匹配最吸金流派）</option>
                  <option value="都市脑洞">都市脑洞</option>
                  <option value="玄幻高武">玄幻高武</option>
                  <option value="仙侠修真">仙侠修真</option>
                  <option value="历史架空">历史架空</option>
                  <option value="科幻末世">科幻末世</option>
                  <option value="悬疑民俗">悬疑民俗</option>
                  <option value="同人衍生">同人衍生</option>
                </select>
              </div>
              <div className="md:col-span-2">
                <label className="block text-xs text-slate-400 mb-1">添加自定义标签（回车加入）</label>
                <div className="flex gap-2">
                  <input
                    type="text"
                    value={gachaCustomTag}
                    onChange={(e) => setGachaCustomTag(e.target.value)}
                    onKeyDown={(e) => {
                      if (e.key === 'Enter') {
                        e.preventDefault();
                        const t = gachaCustomTag.trim();
                        if (t && !gachaTags.includes(t)) setGachaTags((prev) => [...prev, t]);
                        setGachaCustomTag('');
                      }
                    }}
                    placeholder="如：规则怪谈、种田基建、老六主角..."
                    className="flex-1 rounded-lg border border-slate-700 bg-slate-900 px-3 py-2 text-xs text-slate-200"
                  />
                  <button
                    type="button"
                    onClick={() => {
                      const t = gachaCustomTag.trim();
                      if (t && !gachaTags.includes(t)) setGachaTags((prev) => [...prev, t]);
                      setGachaCustomTag('');
                    }}
                    className="rounded-lg border border-slate-700 bg-slate-800 px-3 py-2 text-xs text-slate-200 hover:bg-slate-700"
                  >
                    加入
                  </button>
                </div>
              </div>
              <div>
                <label className="block text-xs text-slate-400 mb-1">抽卡数量</label>
                <select
                  value={gachaCount}
                  onChange={(e) => setGachaCount(Number(e.target.value))}
                  className="w-full rounded-lg border border-slate-700 bg-slate-900 px-3 py-2 text-xs text-slate-200"
                >
                  <option value={3}>3 张方案卡</option>
                  <option value={4}>4 张方案卡</option>
                </select>
              </div>
            </div>

            <div className="space-y-2">
              <div className="text-xs text-slate-400">热门要素标签池（点击多选）：</div>
              <div className="flex flex-wrap gap-1.5">
                {PRESET_GACHA_TAGS.map((tag) => {
                  const active = gachaTags.includes(tag);
                  return (
                    <button
                      key={tag}
                      type="button"
                      onClick={() =>
                        setGachaTags((prev) => (active ? prev.filter((t) => t !== tag) : [...prev, tag]))
                      }
                      className={`rounded-full px-2.5 py-1 text-[11px] border transition cursor-pointer ${
                        active
                          ? 'border-slate-100 bg-slate-100 text-slate-950 font-semibold shadow-xs'
                          : 'border-slate-700 bg-slate-900 text-slate-400 hover:text-slate-100 hover:border-slate-600'
                      }`}
                    >
                      {tag}
                    </button>
                  );
                })}
                {gachaTags
                  .filter((t) => !PRESET_GACHA_TAGS.includes(t))
                  .map((custom) => (
                    <button
                      key={custom}
                      type="button"
                      onClick={() => setGachaTags((prev) => prev.filter((t) => t !== custom))}
                      className="rounded-full px-2.5 py-1 text-[11px] border border-slate-100 bg-slate-100 text-slate-950 font-semibold cursor-pointer"
                    >
                      {custom} ×
                    </button>
                  ))}
              </div>
            </div>

            <div>
              <label className="block text-xs text-slate-400 mb-1">你的碎片想法 / 想写的名场面（可选）</label>
              <textarea
                rows={2}
                value={gachaIdea}
                onChange={(e) => setGachaIdea(e.target.value)}
                placeholder="例如：主角是个在诡异世界当铺打工的普通人，能典当别人的寿命或记忆；希望前期偏压抑悬疑，后期格局宏大..."
                className="w-full rounded-lg border border-slate-700 bg-slate-900 px-3.5 py-2 text-xs text-slate-100 focus:outline-none"
              />
            </div>

            <div className="flex items-center justify-between gap-3">
              <span className="text-[11px] text-slate-500">
                已选 {gachaTags.length} 个标签 · 每次抽卡都会生成不同切入点
              </span>
              <button
                type="button"
                disabled={gachaLoading || gachaRefining}
                onClick={() => {
                  startBackgroundGacha({
                    tags: gachaTags,
                    idea: gachaIdea,
                    genre: gachaGenre,
                    count: gachaCount,
                  });
                }}
                className="inline-flex items-center gap-1.5 rounded-lg bg-slate-100 hover:opacity-90 disabled:opacity-50 px-5 py-2 text-xs font-semibold text-slate-950 transition cursor-pointer"
              >
                {gachaLoading ? <Loader2 className="w-3.5 h-3.5 animate-spin" /> : <Dices className="w-3.5 h-3.5" />}
                {gachaLoading ? '正在抽卡推演...' : gachaResults.length > 0 ? '换一批再抽' : '开始抽卡'}
              </button>
            </div>

            {gachaError && (
              <div className="rounded-lg border border-rose-500/40 bg-rose-500/10 px-3 py-2 text-xs text-rose-400">
                {gachaError}
              </div>
            )}
          </div>

          {gachaResults.length > 0 && (
            <div className="rounded-xl border border-slate-800 bg-slate-950/70 p-3.5 space-y-2.5">
              <div className="flex flex-wrap items-center justify-between gap-2 text-xs">
                <div className="flex items-center gap-2">
                  <span className="font-semibold text-slate-100">基于当前抽卡按要求二次调整</span>
                  <span className="text-[11px] text-slate-400">
                    （已勾选 {gachaSelectedIdxs.length}/{gachaResults.length} 张，未勾选的保持不变）
                  </span>
                </div>
                <button
                  type="button"
                  onClick={() =>
                    setGachaSelectedIdxs(
                      gachaSelectedIdxs.length === gachaResults.length
                        ? []
                        : gachaResults.map((_, i) => i)
                    )
                  }
                  className="text-[11px] text-slate-300 hover:text-slate-100 underline cursor-pointer"
                >
                  {gachaSelectedIdxs.length === gachaResults.length ? '取消全选' : '全选所有卡'}
                </button>
              </div>
              <div className="flex flex-wrap items-center gap-2">
                <input
                  type="text"
                  value={gachaRefineInput}
                  onChange={(e) => setGachaRefineInput(e.target.value)}
                  placeholder="输入调整要求（如：把金手指改成更具交易博弈感、主角人设更冷静腹黑、节奏加快）..."
                  className="flex-1 min-w-60 rounded-lg border border-slate-700 bg-slate-900 px-3 py-1.5 text-xs text-slate-100 placeholder:text-slate-500"
                />
                <button
                  type="button"
                  disabled={gachaRefining || gachaLoading || !gachaRefineInput.trim()}
                  onClick={() => {
                    const inst = gachaRefineInput.trim();
                    setGachaRefineInput('');
                    startBackgroundGachaRefine({
                      proposals: gachaResults,
                      selected_indices: gachaSelectedIdxs,
                      instruction: inst,
                      genre: gachaGenre,
                      tags: gachaTags,
                      idea: gachaIdea,
                    });
                  }}
                  className="inline-flex items-center gap-1.5 rounded-lg bg-slate-100 px-4 py-1.5 text-xs font-semibold text-slate-950 hover:opacity-90 disabled:opacity-50 transition cursor-pointer"
                >
                  {gachaRefining ? <Loader2 className="w-3.5 h-3.5 animate-spin" /> : <Wand2 className="w-3.5 h-3.5" />}
                  {gachaRefining
                    ? '调整中...'
                    : gachaSelectedIdxs.length === 0 || gachaSelectedIdxs.length === gachaResults.length
                      ? '调整全部方案'
                      : `调整选中 (${gachaSelectedIdxs.length}) 张`}
                </button>
              </div>
            </div>
          )}

          {gachaResults.length > 0 && (
            <div className={`grid grid-cols-1 ${gachaResults.length >= 4 ? 'lg:grid-cols-2' : 'lg:grid-cols-3'} gap-4`}>
              {gachaResults.map((p, idx) => {
                const cardChecked = gachaSelectedIdxs.includes(idx);
                const rarityStyle =
                  p.rarity === 'SSR'
                    ? 'border-amber-500/40 bg-amber-500/10 text-amber-300'
                    : p.rarity === 'SR'
                      ? 'border-violet-500/40 bg-violet-500/10 text-violet-300'
                      : 'border-sky-500/40 bg-sky-500/10 text-sky-300';
                const combinedLogline = `${p.logline}\n\n【金手指】${p.goldfinger}\n【开篇冲突】${p.opening_conflict}`;
                return (
                  <div
                    key={idx}
                    className={`rounded-xl border p-4 flex flex-col justify-between space-y-3 transition ${
                      cardChecked
                        ? 'border-slate-500 bg-slate-950/90 shadow-xs'
                        : 'border-slate-800 bg-slate-950/50'
                    }`}
                  >
                    <div className="space-y-2.5">
                      <div className="flex items-center justify-between gap-2">
                        <div className="flex items-center gap-2">
                          <button
                            type="button"
                            onClick={() =>
                              setGachaSelectedIdxs((prev) =>
                                prev.includes(idx) ? prev.filter((x) => x !== idx) : [...prev, idx]
                              )
                            }
                            title="勾选用于二次调整"
                            className={`w-4 h-4 rounded flex items-center justify-center border transition cursor-pointer ${
                              cardChecked
                                ? 'bg-slate-100 border-slate-100 text-slate-950'
                                : 'border-slate-700 bg-slate-900 text-transparent'
                            }`}
                          >
                            <Check className="w-3 h-3" />
                          </button>
                          <span className={`rounded-md border px-2 py-0.5 text-[11px] font-bold ${rarityStyle}`}>
                            {p.rarity || 'SR'} · {p.genre}
                          </span>
                        </div>
                        <span className="text-[11px] text-slate-500">方案 #{idx + 1}</span>
                      </div>
                      <h4 className="text-sm font-bold text-slate-100">《{p.title}》</h4>
                      <div className="flex flex-wrap gap-1">
                        {(p.hook_tags || []).map((ht, i) => (
                          <span
                            key={i}
                            className="rounded bg-slate-800 px-1.5 py-0.5 text-[10px] text-slate-300"
                          >
                            #{ht}
                          </span>
                        ))}
                      </div>
                      <p className="text-xs text-slate-200 font-medium leading-relaxed">{p.logline}</p>
                      <div className="space-y-1.5 pt-2 border-t border-slate-800 text-[11px] text-slate-300 leading-relaxed">
                        <div>
                          <span className="text-slate-400 font-semibold">金手指：</span>
                          {p.goldfinger}
                        </div>
                        <div>
                          <span className="text-slate-400 font-semibold">前三章冲突：</span>
                          {p.opening_conflict}
                        </div>
                      </div>
                    </div>
                    <div className="grid grid-cols-2 gap-2 pt-2">
                      <button
                        type="button"
                        disabled={gachaCreatingIdx !== null}
                        onClick={async () => {
                          setGachaCreatingIdx(idx);
                          try {
                            const created = await api.createProject({
                              title: p.title,
                              genre: p.genre,
                              logline: combinedLogline,
                              outline_style: 'chronicle',
                            });
                            await onCreatedProject(created.id, p.title);
                          } catch (err) {
                            setGachaError(err instanceof Error ? err.message : '立项失败');
                          } finally {
                            setGachaCreatingIdx(null);
                          }
                        }}
                        className="inline-flex items-center justify-center gap-1 rounded-lg bg-slate-100 hover:opacity-90 disabled:opacity-50 py-2 text-xs font-semibold text-slate-950 transition cursor-pointer"
                      >
                        {gachaCreatingIdx === idx ? (
                          <Loader2 className="w-3.5 h-3.5 animate-spin" />
                        ) : (
                          <BookPlus className="w-3.5 h-3.5" />
                        )}
                        直接立项
                      </button>
                      <button
                        type="button"
                        onClick={() => onOpenWizard(p.title, p.genre, combinedLogline)}
                        className="inline-flex items-center justify-center gap-1 rounded-lg border border-slate-700 bg-slate-900 hover:bg-slate-800 py-2 text-xs font-medium text-slate-100 transition cursor-pointer"
                      >
                        <Wand2 className="w-3.5 h-3.5" />
                        带入5步向导
                      </button>
                    </div>
                  </div>
                );
              })}
            </div>
          )}
    </ModalShell>
  );
}
