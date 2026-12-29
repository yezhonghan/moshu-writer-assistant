import { useMemo, useState } from 'react';
import { Columns2, History, RotateCcw, Save, Search, Trash2, AlignLeft } from 'lucide-react';
import type { AiGenerationHistoryItem } from '../../types';
import { computeParagraphDiff } from '../../utils/diff';
import { ModalShell } from './ModalShell';

interface HistoryDiffModalProps {
  open: boolean;
  onClose: () => void;
  title: string;
  subtitle?: string;
  currentText: string;
  items: AiGenerationHistoryItem[];
  loading?: boolean;
  saving?: boolean;
  restoring?: boolean;
  onSaveSnapshot?: () => void;
  onRestore: (item: AiGenerationHistoryItem) => void;
  onDelete?: (item: AiGenerationHistoryItem) => void;
}

function formatShortTime(iso: string): string {
  if (!iso) return '';
  const clean = iso.replace('T', ' ');
  return clean.length >= 16 ? clean.slice(5, 16) : clean;
}

function getTriggerBadgeTone(trigger: string): string {
  switch (trigger) {
    case '首写':
      return 'bg-sky-500/15 text-sky-400 border-sky-500/30';
    case '重生成':
      return 'bg-amber-500/15 text-amber-400 border-amber-500/30';
    case '润色':
      return 'bg-emerald-500/15 text-emerald-400 border-emerald-500/30';
    case '微调':
      return 'bg-violet-500/15 text-violet-400 border-violet-500/30';
    case '恢复前备份':
      return 'bg-rose-500/15 text-rose-400 border-rose-500/30';
    default:
      return 'bg-slate-500/15 text-slate-300 border-slate-500/30';
  }
}

export function HistoryDiffModal({
  open,
  onClose,
  title,
  subtitle,
  currentText,
  items,
  loading = false,
  saving = false,
  restoring = false,
  onSaveSnapshot,
  onRestore,
  onDelete,
}: HistoryDiffModalProps) {
  const [selectedId, setSelectedId] = useState<number | null>(null);
  const [filterQuery, setFilterQuery] = useState('');
  const [viewMode, setViewMode] = useState<'unified' | 'side'>('unified');

  const filteredItems = useMemo(() => {
    const q = filterQuery.trim().toLowerCase();
    if (!q) return items;
    return items.filter((item) => {
      const trig = String(item.meta?.trigger || '');
      const model = String(item.meta?.model_name || '');
      return (
        (item.title || '').toLowerCase().includes(q) ||
        (item.content || '').toLowerCase().includes(q) ||
        trig.toLowerCase().includes(q) ||
        model.toLowerCase().includes(q) ||
        (item.created_at || '').toLowerCase().includes(q)
      );
    });
  }, [items, filterQuery]);

  const activeItem = useMemo(() => {
    if (selectedId !== null) {
      const found = filteredItems.find((i) => i.id === selectedId);
      if (found) return found;
    }
    return filteredItems[0] || null;
  }, [filteredItems, selectedId]);

  const diffOps = useMemo(() => {
    if (!activeItem) return [];
    return computeParagraphDiff(activeItem.content || '', currentText || '');
  }, [activeItem, currentText]);

  const diffStats = useMemo(() => {
    let added = 0;
    let removed = 0;
    for (const op of diffOps) {
      if (op.type === 'add') added++;
      else if (op.type === 'del') removed++;
    }
    return { added, removed };
  }, [diffOps]);

  if (!open) return null;

  return (
    <ModalShell
      open={open}
      onClose={onClose}
      maxWidthClass="max-w-5xl"
      heightClass="h-[88vh]"
      zIndexClass="z-50"
      hideCloseButton
      bodyClassName="flex flex-col flex-1 min-h-0 p-0 overflow-hidden"
    >
      <div className="flex items-center justify-between gap-3 px-4 py-3 border-b border-slate-800 shrink-0">
        <div className="min-w-0">
          <div className="flex items-center gap-2 text-sm font-semibold">
            <History className="w-4 h-4 text-amber-400 shrink-0" />
            <span className="truncate">{title}</span>
            <span className="text-[11px] font-normal text-slate-400">
              ({items.length} 条快照)
            </span>
          </div>
          {subtitle && (
            <div className="text-[11px] text-slate-400 mt-0.5 truncate">{subtitle}</div>
          )}
        </div>
        <div className="flex items-center gap-2 shrink-0">
          {onSaveSnapshot && (
            <button
              type="button"
              disabled={saving}
              onClick={onSaveSnapshot}
              className="inline-flex items-center gap-1 px-2.5 py-1.5 rounded-lg border border-emerald-500/35 bg-emerald-500/10 text-emerald-300 hover:bg-emerald-500/20 text-xs transition cursor-pointer disabled:opacity-50"
            >
              <Save className="w-3.5 h-3.5" />
              <span>{saving ? '保存中...' : '存快照'}</span>
            </button>
          )}
          <div className="inline-flex rounded-lg border border-slate-700 overflow-hidden text-[11px]">
            <button
              type="button"
              onClick={() => setViewMode('unified')}
              className={`inline-flex items-center gap-1 px-2 py-1 cursor-pointer transition ${
                viewMode === 'unified'
                  ? 'bg-slate-700 text-slate-100'
                  : 'bg-slate-900 text-slate-400 hover:text-slate-200'
              }`}
            >
              <AlignLeft className="w-3 h-3" />
              统一
            </button>
            <button
              type="button"
              onClick={() => setViewMode('side')}
              className={`inline-flex items-center gap-1 px-2 py-1 cursor-pointer transition ${
                viewMode === 'side'
                  ? 'bg-slate-700 text-slate-100'
                  : 'bg-slate-900 text-slate-400 hover:text-slate-200'
              }`}
            >
              <Columns2 className="w-3 h-3" />
              并排
            </button>
          </div>
          <button
            type="button"
            onClick={onClose}
            className="px-2.5 py-1 rounded-lg border border-slate-700 text-xs text-slate-300 hover:bg-slate-800 cursor-pointer"
          >
            关闭
          </button>
        </div>
      </div>

      <div className="flex flex-1 min-h-0 overflow-hidden">
        <div className="w-72 shrink-0 border-r border-slate-800 flex flex-col min-h-0 bg-slate-900/40">
          <div className="p-2.5 border-b border-slate-800">
            <div className="relative">
              <Search className="w-3.5 h-3.5 text-slate-500 absolute left-2.5 top-1/2 -translate-y-1/2" />
              <input
                type="text"
                value={filterQuery}
                onChange={(e) => setFilterQuery(e.target.value)}
                placeholder="筛选快照（触发类型/时间/关键词）"
                className="w-full pl-8 pr-2.5 py-1.5 rounded-lg border border-slate-700 bg-slate-950 text-xs text-slate-200 placeholder:text-slate-500 focus:outline-none focus:border-amber-500/60"
              />
            </div>
          </div>

          <div className="flex-1 overflow-y-auto p-2 space-y-1.5">
            {loading ? (
              <div className="text-xs text-slate-400 p-3 text-center">加载快照中...</div>
            ) : filteredItems.length === 0 ? (
              <div className="text-xs text-slate-500 p-4 text-center">
                {items.length === 0 ? '暂无历史快照，点击右上角「存快照」可手动留档。' : '未找到匹配的快照'}
              </div>
            ) : (
              filteredItems.map((item, idx) => {
                const isActive = activeItem?.id === item.id;
                const trigger = String(item.meta?.trigger || '手存');
                const charCount = Number(item.meta?.char_count || (item.content || '').replace(/\s+/g, '').length);
                const charDelta = typeof item.meta?.char_delta === 'number' ? item.meta.char_delta : null;
                const modelName = String(item.meta?.model_name || '');
                return (
                  <button
                    key={item.id}
                    type="button"
                    onClick={() => setSelectedId(item.id)}
                    className={`w-full text-left p-2.5 rounded-lg border transition cursor-pointer ${
                      isActive
                        ? 'border-amber-500/60 bg-amber-500/10'
                        : 'border-slate-800 bg-slate-950/70 hover:border-slate-700'
                    }`}
                  >
                    <div className="flex items-center justify-between gap-1.5">
                      <span
                        className={`text-[10px] px-1.5 py-0.5 rounded border ${getTriggerBadgeTone(trigger)}`}
                      >
                        {trigger}
                      </span>
                      <span className="text-[10px] text-slate-400">
                        {idx === 0 && !filterQuery ? '最新 · ' : ''}
                        {formatShortTime(item.created_at)}
                      </span>
                    </div>
                    <div className="text-xs text-slate-200 mt-1 truncate">
                      {item.title || `快照 #${item.id}`}
                    </div>
                    <div className="flex items-center justify-between text-[10px] text-slate-400 mt-1">
                      <span>
                        {charCount} 字
                        {charDelta !== null && charDelta !== 0 && (
                          <span className={charDelta > 0 ? 'text-emerald-400 ml-1' : 'text-rose-400 ml-1'}>
                            ({charDelta > 0 ? `+${charDelta}` : charDelta})
                          </span>
                        )}
                      </span>
                      {modelName && <span className="truncate max-w-[110px]">{modelName}</span>}
                    </div>
                  </button>
                );
              })
            )}
          </div>
        </div>

        <div className="flex-1 flex flex-col min-w-0 min-h-0">
          {!activeItem ? (
            <div className="flex-1 flex items-center justify-center text-xs text-slate-500">
              选择左侧一条快照以对比与当前版本的差异
            </div>
          ) : (
            <>
              <div className="flex items-center justify-between gap-2 px-4 py-2 border-b border-slate-800 bg-slate-900/30 shrink-0 text-xs">
                <div className="flex items-center gap-3 min-w-0">
                  <span className="text-slate-300 truncate">
                    对比：<span className="text-amber-300">历史快照</span> → <span className="text-sky-300">当前编辑版</span>
                  </span>
                  <span className="text-[11px] shrink-0">
                    <span className="text-emerald-400">+{diffStats.added} 行</span>
                    <span className="text-slate-600 mx-1">/</span>
                    <span className="text-rose-400">-{diffStats.removed} 行</span>
                  </span>
                </div>
                <div className="flex items-center gap-2 shrink-0">
                  {onDelete && (
                    <button
                      type="button"
                      onClick={() => onDelete(activeItem)}
                      className="inline-flex items-center gap-1 px-2 py-1 rounded-md border border-slate-700 text-[11px] text-slate-400 hover:text-rose-400 hover:border-rose-500/40 cursor-pointer"
                    >
                      <Trash2 className="w-3 h-3" />
                      删除
                    </button>
                  )}
                  <button
                    type="button"
                    disabled={restoring}
                    onClick={() => onRestore(activeItem)}
                    className="inline-flex items-center gap-1 px-3 py-1 rounded-md bg-amber-500/20 border border-amber-500/45 text-amber-200 hover:bg-amber-500/30 text-[11px] font-medium cursor-pointer disabled:opacity-50"
                  >
                    <RotateCcw className="w-3.5 h-3.5" />
                    <span>{restoring ? '恢复中...' : '恢复此版本（先自动备份当前版）'}</span>
                  </button>
                </div>
              </div>

              <div className="flex-1 overflow-auto p-3 font-mono text-xs leading-6">
                {diffStats.added === 0 && diffStats.removed === 0 ? (
                  <div className="text-slate-400 p-6 text-center">该快照内容与当前编辑版完全一致。</div>
                ) : viewMode === 'unified' ? (
                  <div className="space-y-0.5">
                    {diffOps.map((op, i) => (
                      <div
                        key={i}
                        className={`flex gap-2 px-2 py-0.5 rounded whitespace-pre-wrap break-words ${
                          op.type === 'add'
                            ? 'bg-emerald-500/12 text-emerald-200 border-l-2 border-emerald-500/60'
                            : op.type === 'del'
                              ? 'bg-rose-500/12 text-rose-200 border-l-2 border-rose-500/60 line-through decoration-rose-400/50'
                              : 'text-slate-300'
                        }`}
                      >
                        <span className="w-4 shrink-0 select-none opacity-70">
                          {op.type === 'add' ? '+' : op.type === 'del' ? '-' : ' '}
                        </span>
                        <span className="flex-1">{op.text || ' '}</span>
                      </div>
                    ))}
                  </div>
                ) : (
                  <div className="grid grid-cols-2 gap-3">
                    <div>
                      <div className="text-[10px] text-rose-300 mb-1 px-2">历史快照</div>
                      <div className="space-y-0.5">
                        {diffOps
                          .filter((op) => op.type !== 'add')
                          .map((op, i) => (
                            <div
                              key={i}
                              className={`px-2 py-0.5 rounded whitespace-pre-wrap break-words ${
                                op.type === 'del'
                                  ? 'bg-rose-500/12 text-rose-200 border-l-2 border-rose-500/60'
                                  : 'text-slate-400'
                              }`}
                            >
                              {op.text || ' '}
                            </div>
                          ))}
                      </div>
                    </div>
                    <div>
                      <div className="text-[10px] text-emerald-300 mb-1 px-2">当前编辑版</div>
                      <div className="space-y-0.5">
                        {diffOps
                          .filter((op) => op.type !== 'del')
                          .map((op, i) => (
                            <div
                              key={i}
                              className={`px-2 py-0.5 rounded whitespace-pre-wrap break-words ${
                                op.type === 'add'
                                  ? 'bg-emerald-500/12 text-emerald-200 border-l-2 border-emerald-500/60'
                                  : 'text-slate-300'
                              }`}
                            >
                              {op.text || ' '}
                            </div>
                          ))}
                      </div>
                    </div>
                  </div>
                )}
              </div>
            </>
          )}
        </div>
      </div>
    </ModalShell>
  );
}
