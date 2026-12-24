import { useEffect, useRef, useState } from 'react';

interface TipState {
  text: string;
  rect: DOMRect;
}

/**
 * Global viewport-aware hover tooltip driven by `data-tip="..."` attributes.
 * Escapes overflow-hidden/overflow-y-auto containers (sidebars, modals, scroll panels)
 * via fixed positioning and clamps within the viewport cleanly.
 */
export function GlobalTooltip() {
  const [tip, setTip] = useState<TipState | null>(null);
  const [pos, setPos] = useState<{ top: number; left: number; ready: boolean }>({
    top: -9999,
    left: -9999,
    ready: false,
  });
  const tipRef = useRef<HTMLDivElement | null>(null);
  const timerRef = useRef<number | null>(null);
  const activeElRef = useRef<HTMLElement | null>(null);

  useEffect(() => {
    const clearTimer = () => {
      if (timerRef.current !== null) {
        window.clearTimeout(timerRef.current);
        timerRef.current = null;
      }
    };

    const hide = () => {
      clearTimer();
      activeElRef.current = null;
      setTip(null);
      setPos({ top: -9999, left: -9999, ready: false });
    };

    const onPointerOver = (e: PointerEvent) => {
      if (e.pointerType === 'touch') return;
      const target = e.target as HTMLElement | null;
      const host = target?.closest?.('[data-tip]') as HTMLElement | null;
      if (!host) {
        if (activeElRef.current) hide();
        return;
      }
      const text = (host.getAttribute('data-tip') || '').trim();
      if (!text) {
        if (activeElRef.current) hide();
        return;
      }
      if (activeElRef.current === host) return;
      clearTimer();
      activeElRef.current = host;
      timerRef.current = window.setTimeout(() => {
        if (!host.isConnected) return;
        const rect = host.getBoundingClientRect();
        if (rect.width === 0 && rect.height === 0) return;
        setTip({ text, rect });
      }, 180);
    };

    const onPointerOut = (e: PointerEvent) => {
      if (!activeElRef.current) return;
      const related = e.relatedTarget as HTMLElement | null;
      if (related && activeElRef.current.contains(related)) return;
      const nextHost = related?.closest?.('[data-tip]') as HTMLElement | null;
      if (nextHost && nextHost === activeElRef.current) return;
      hide();
    };

    document.addEventListener('pointerover', onPointerOver, true);
    document.addEventListener('pointerout', onPointerOut, true);
    window.addEventListener('scroll', hide, true);
    window.addEventListener('pointerdown', hide, true);
    window.addEventListener('keydown', hide, true);
    window.addEventListener('blur', hide);
    return () => {
      clearTimer();
      document.removeEventListener('pointerover', onPointerOver, true);
      document.removeEventListener('pointerout', onPointerOut, true);
      window.removeEventListener('scroll', hide, true);
      window.removeEventListener('pointerdown', hide, true);
      window.removeEventListener('keydown', hide, true);
      window.removeEventListener('blur', hide);
    };
  }, []);

  useEffect(() => {
    if (!tip || !tipRef.current) return;
    const box = tipRef.current.getBoundingClientRect();
    const vw = window.innerWidth;
    const vh = window.innerHeight;
    const gap = 8;
    const pad = 10;

    let top = tip.rect.top - box.height - gap;
    if (top < pad) {
      top = tip.rect.bottom + gap;
    }
    if (top + box.height > vh - pad) {
      top = Math.max(pad, vh - box.height - pad);
    }

    let left = tip.rect.left + tip.rect.width / 2 - box.width / 2;
    if (left < pad) left = pad;
    if (left + box.width > vw - pad) {
      left = Math.max(pad, vw - box.width - pad);
    }
    setPos({ top, left, ready: true });
  }, [tip]);

  if (!tip) return null;

  return (
    <div
      ref={tipRef}
      role="tooltip"
      style={{
        top: `${pos.top}px`,
        left: `${pos.left}px`,
        opacity: pos.ready ? 1 : 0,
      }}
      className="pointer-events-none fixed z-[100] max-w-[290px] rounded-lg border border-slate-700 bg-slate-900 px-3 py-2 text-[11px] leading-relaxed text-slate-200 shadow-2xl whitespace-pre-line transition-opacity duration-100"
    >
      {tip.text}
    </div>
  );
}
