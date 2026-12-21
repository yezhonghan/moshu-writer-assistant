import { useEffect, useState } from 'react';
import { CheckCircle2, Info, X, XCircle } from 'lucide-react';

export type ToastType = 'success' | 'error' | 'info';

export interface ToastItem {
  id: number;
  type: ToastType;
  message: string;
}

type Listener = (items: ToastItem[]) => void;

let nextId = 1;
let items: ToastItem[] = [];
const listeners = new Set<Listener>();
const timers = new Map<number, ReturnType<typeof setTimeout>>();

function emit() {
  const snapshot = [...items];
  listeners.forEach((fn) => fn(snapshot));
}

export function dismissToast(id: number) {
  const timer = timers.get(id);
  if (timer) {
    clearTimeout(timer);
    timers.delete(id);
  }
  items = items.filter((t) => t.id !== id);
  emit();
}

export function pushToast(message: string, type: ToastType = 'success', durationMs = 3600) {
  const text = (message || '').trim();
  if (!text) return;
  const id = nextId++;
  items = [...items.slice(-3), { id, type, message: text }];
  emit();
  const timer = setTimeout(() => {
    dismissToast(id);
  }, durationMs);
  timers.set(id, timer);
}

export const toast = {
  success: (msg: string, durationMs = 3600) => pushToast(msg, 'success', durationMs),
  error: (msg: string, durationMs = 4500) => pushToast(msg, 'error', durationMs),
  info: (msg: string, durationMs = 3600) => pushToast(msg, 'info', durationMs),
};

export function ToastViewport() {
  const [list, setList] = useState<ToastItem[]>(items);

  useEffect(() => {
    listeners.add(setList);
    return () => {
      listeners.delete(setList);
    };
  }, []);

  if (list.length === 0) return null;

  return (
    <div className="fixed bottom-5 left-1/2 -translate-x-1/2 z-[70] flex flex-col items-center gap-2 pointer-events-none px-4 max-w-[92vw]">
      {list.map((item) => {
        const tone =
          item.type === 'error'
            ? 'border-rose-500/40 bg-slate-900 text-rose-400'
            : item.type === 'info'
              ? 'border-slate-700 bg-slate-900 text-slate-200'
              : 'border-emerald-500/40 bg-slate-900 text-emerald-400';
        return (
          <div
            key={item.id}
            className={`pointer-events-auto inline-flex items-center gap-2 rounded-xl border px-3.5 py-2 text-xs font-medium shadow-2xl backdrop-blur-md max-w-md ${tone}`}
          >
            {item.type === 'error' ? (
              <XCircle className="w-3.5 h-3.5 shrink-0" />
            ) : item.type === 'info' ? (
              <Info className="w-3.5 h-3.5 shrink-0 text-slate-400" />
            ) : (
              <CheckCircle2 className="w-3.5 h-3.5 shrink-0" />
            )}
            <span className="leading-snug break-words text-slate-100">{item.message}</span>
            <button
              type="button"
              onClick={() => dismissToast(item.id)}
              className="ml-1 text-slate-500 hover:text-slate-100 cursor-pointer shrink-0"
              aria-label="关闭提示"
            >
              <X className="w-3.5 h-3.5" />
            </button>
          </div>
        );
      })}
    </div>
  );
}
