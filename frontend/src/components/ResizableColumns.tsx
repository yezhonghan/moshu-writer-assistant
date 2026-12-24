import { useEffect, useRef, useState } from 'react';

interface TwoColProps {
  storageKey: string;
  defaultLeftWidth?: number;
  minLeft?: number;
  maxLeft?: number;
  left: React.ReactNode;
  right: React.ReactNode;
}

export function ResizableTwoColumns({
  storageKey,
  defaultLeftWidth = 340,
  minLeft = 220,
  maxLeft = 620,
  left,
  right,
}: TwoColProps) {
  const [leftW, setLeftW] = useState<number>(() => {
    try {
      const saved = localStorage.getItem(storageKey);
      if (saved) {
        const n = Number(saved);
        if (!Number.isNaN(n) && n >= minLeft && n <= maxLeft) return n;
      }
    } catch {}
    return defaultLeftWidth;
  });

  const dragging = useRef(false);

  useEffect(() => {
    const onMove = (e: MouseEvent) => {
      if (!dragging.current) return;
      const dynMax = Math.max(maxLeft, Math.floor(window.innerWidth * 0.6));
      const next = Math.max(minLeft, Math.min(dynMax, e.clientX));
      setLeftW(next);
      try {
        localStorage.setItem(storageKey, String(Math.round(next)));
      } catch {}
    };
    const onUp = () => {
      if (dragging.current) {
        dragging.current = false;
        document.body.style.cursor = '';
        document.body.style.userSelect = '';
      }
    };
    window.addEventListener('mousemove', onMove);
    window.addEventListener('mouseup', onUp);
    return () => {
      window.removeEventListener('mousemove', onMove);
      window.removeEventListener('mouseup', onUp);
    };
  }, [storageKey, minLeft, maxLeft]);

  return (
    <div className="h-[calc(100vh-3.5rem)] flex overflow-hidden">
      <div style={{ width: leftW }} className="shrink-0 h-full overflow-hidden flex flex-col">
        {left}
      </div>
      <div
        onMouseDown={() => {
          dragging.current = true;
          document.body.style.cursor = 'col-resize';
          document.body.style.userSelect = 'none';
        }}
        onDoubleClick={() => {
          setLeftW(defaultLeftWidth);
          try {
            localStorage.setItem(storageKey, String(defaultLeftWidth));
          } catch {}
        }}
        data-tip={"左右拖拽调整栏宽（自动记忆）\n双击恢复默认宽度。"}
        className="nf-resizer"
      />
      <div className="flex-1 min-w-0 h-full overflow-hidden flex flex-col">
        {right}
      </div>
    </div>
  );
}

interface ThreeColProps {
  storageKey: string;
  defaultLeftWidth?: number;
  defaultRightWidth?: number;
  hideSides?: boolean;
  left: React.ReactNode;
  center: React.ReactNode;
  right: React.ReactNode;
}

export function ResizableThreeColumns({
  storageKey,
  defaultLeftWidth = 320,
  defaultRightWidth = 330,
  hideSides = false,
  left,
  center,
  right,
}: ThreeColProps) {
  const [widths, setWidths] = useState<{ left: number; right: number }>(() => {
    try {
      const saved = localStorage.getItem(storageKey);
      if (saved) {
        const parsed = JSON.parse(saved);
        if (typeof parsed.left === 'number' && typeof parsed.right === 'number') {
          return parsed;
        }
      }
    } catch {}
    return { left: defaultLeftWidth, right: defaultRightWidth };
  });

  const dragSide = useRef<'left' | 'right' | null>(null);

  useEffect(() => {
    const onMove = (e: MouseEvent) => {
      if (!dragSide.current) return;
      const maxSide = Math.max(540, Math.floor(window.innerWidth * 0.42));
      setWidths((prev) => {
        const next = { ...prev };
        if (dragSide.current === 'left') {
          next.left = Math.max(180, Math.min(maxSide, e.clientX));
        } else {
          next.right = Math.max(200, Math.min(maxSide, window.innerWidth - e.clientX));
        }
        try {
          localStorage.setItem(storageKey, JSON.stringify(next));
        } catch {}
        return next;
      });
    };
    const onUp = () => {
      if (dragSide.current) {
        dragSide.current = null;
        document.body.style.cursor = '';
        document.body.style.userSelect = '';
      }
    };
    window.addEventListener('mousemove', onMove);
    window.addEventListener('mouseup', onUp);
    return () => {
      window.removeEventListener('mousemove', onMove);
      window.removeEventListener('mouseup', onUp);
    };
  }, [storageKey]);

  if (hideSides) {
    return (
      <div className="h-[calc(100vh-3.5rem)] flex justify-center overflow-hidden bg-slate-950">
        <div className="w-full h-full overflow-hidden flex flex-col">
          {center}
        </div>
      </div>
    );
  }

  return (
    <div className="h-[calc(100vh-3.5rem)] flex overflow-hidden">
      <div style={{ width: widths.left }} className="shrink-0 h-full overflow-hidden flex flex-col">
        {left}
      </div>
      <div
        onMouseDown={() => {
          dragSide.current = 'left';
          document.body.style.cursor = 'col-resize';
          document.body.style.userSelect = 'none';
        }}
        onDoubleClick={() => {
          const next = { ...widths, left: defaultLeftWidth };
          setWidths(next);
          try {
            localStorage.setItem(storageKey, JSON.stringify(next));
          } catch {}
        }}
        data-tip={"左右拖拽调整左栏宽度（自动记忆）\n双击恢复默认宽度。"}
        className="nf-resizer"
      />
      <div className="flex-1 min-w-0 h-full overflow-hidden flex flex-col">
        {center}
      </div>
      <div
        onMouseDown={() => {
          dragSide.current = 'right';
          document.body.style.cursor = 'col-resize';
          document.body.style.userSelect = 'none';
        }}
        onDoubleClick={() => {
          const next = { ...widths, right: defaultRightWidth };
          setWidths(next);
          try {
            localStorage.setItem(storageKey, JSON.stringify(next));
          } catch {}
        }}
        data-tip={"左右拖拽调整右栏宽度（自动记忆）\n双击恢复默认宽度。"}
        className="nf-resizer"
      />
      <div style={{ width: widths.right }} className="shrink-0 h-full overflow-hidden flex flex-col">
        {right}
      </div>
    </div>
  );
}
