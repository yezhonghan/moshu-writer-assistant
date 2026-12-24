import { History, Trash2 } from 'lucide-react';
import type { AiGenerationHistoryItem } from '../../types';

interface Props {
  items: AiGenerationHistoryItem[];
  activeId: number | null;
  onSelect: (item: AiGenerationHistoryItem) => void;
  onDelete?: (item: AiGenerationHistoryItem) => void;
  label?: string;
  compact?: boolean;
}

function formatShortTime(iso: string): string {
  if (!iso) return '';
  const clean = iso.replace('T', ' ');
  return clean.length >= 16 ? clean.slice(5, 16) : clean;
}

/**
 * Reusable version-history switcher for any AI generated / diagnostic output.
 * Lets writers browse, switch between, or remove past generated versions without ever losing data.
 */
export function AiHistoryBar({
  items,
  activeId,
  onSelect,
  onDelete,
  label = '生成历史',
  compact = false,
}: Props) {
  if (!items || items.length === 0) return null;
  const activeItem = items.find((i) => i.id === activeId) || items[0];

  return (
    <div
      className={`flex items-center gap-1.5 flex-wrap ${
        compact ? 'text-[10px]' : 'text-[11px]'
      }`}
    >
      <span className="inline-flex items-center gap-1 text-slate-400 shrink-0">
        <History className={compact ? 'w-3 h-3' : 'w-3.5 h-3.5'} />
        <span>
          {label} ({items.length})
        </span>
      </span>
      <select
        value={activeItem ? String(activeItem.id) : ''}
        onChange={(e) => {
          const picked = items.find((i) => String(i.id) === e.target.value);
          if (picked) onSelect(picked);
        }}
        data-tip={"切换查看历次生成记录\n每次生成都会自动存档并同步云端，不会覆盖丢弃历史版本。"}
        className={`rounded-md border border-slate-800 bg-slate-950 text-slate-200 max-w-[240px] truncate cursor-pointer ${
          compact ? 'px-1.5 py-0.5 text-[10px]' : 'px-2 py-1 text-[11px]'
        }`}
      >
        {items.map((item, idx) => (
          <option key={item.id} value={String(item.id)}>
            {idx === 0 ? '[最新] ' : `#${items.length - idx} `}
            {formatShortTime(item.created_at)}
            {item.title ? ` · ${item.title.slice(0, 26)}` : ''}
          </option>
        ))}
      </select>
      {onDelete && activeItem && (
        <button
          type="button"
          onClick={() => onDelete(activeItem)}
          data-tip="删除当前选中的这条历史记录"
          className="p-1 rounded-md border border-slate-800 bg-slate-950 text-slate-500 hover:text-rose-400 hover:border-rose-500/30 transition cursor-pointer"
        >
          <Trash2 className="w-3 h-3" />
        </button>
      )}
    </div>
  );
}
