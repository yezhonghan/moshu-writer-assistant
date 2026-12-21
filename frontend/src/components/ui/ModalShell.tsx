import { useEffect, useRef, type ReactNode } from 'react';
import { createPortal } from 'react-dom';
import { X } from 'lucide-react';

const openModalCloseStack: Array<() => void> = [];

interface ModalShellProps {
  open?: boolean;
  onClose: () => void;
  title?: ReactNode;
  subtitle?: ReactNode;
  headerActions?: ReactNode;
  children: ReactNode;
  footer?: ReactNode;
  maxWidthClass?: string;
  heightClass?: string;
  zIndexClass?: string;
  closeOnBackdrop?: boolean;
  closeOnEsc?: boolean;
  bodyClassName?: string;
  hideCloseButton?: boolean;
}

export function ModalShell({
  open = true,
  onClose,
  title,
  subtitle,
  headerActions,
  children,
  footer,
  maxWidthClass = 'max-w-3xl',
  heightClass = 'max-h-[88vh]',
  zIndexClass = 'z-50',
  closeOnBackdrop = true,
  closeOnEsc = true,
  bodyClassName = 'flex-1 overflow-y-auto p-5',
  hideCloseButton = false,
}: ModalShellProps) {
  const onCloseRef = useRef(onClose);
  onCloseRef.current = onClose;

  useEffect(() => {
    if (!open || !closeOnEsc) return;
    const closer = () => onCloseRef.current();
    openModalCloseStack.push(closer);
    const onKeyDown = (e: KeyboardEvent) => {
      if (e.key === 'Escape') {
        const top = openModalCloseStack[openModalCloseStack.length - 1];
        if (top === closer) {
          e.stopPropagation();
          closer();
        }
      }
    };
    window.addEventListener('keydown', onKeyDown);
    return () => {
      window.removeEventListener('keydown', onKeyDown);
      const idx = openModalCloseStack.lastIndexOf(closer);
      if (idx !== -1) openModalCloseStack.splice(idx, 1);
    };
  }, [open, closeOnEsc]);

  if (!open) return null;

  return createPortal(
    <div
      className={`fixed inset-0 ${zIndexClass} bg-black/35 backdrop-blur-[2px] flex items-center justify-center p-4`}
      onClick={() => {
        if (closeOnBackdrop) onClose();
      }}
    >
      <div
        onClick={(e) => e.stopPropagation()}
        className={`w-full ${maxWidthClass} ${heightClass} rounded-xl border border-slate-800 bg-slate-900 shadow-2xl flex flex-col overflow-hidden`}
      >
        {(title || headerActions || !hideCloseButton) && (
          <div className="px-5 py-3.5 border-b border-slate-800 flex flex-col gap-2.5 shrink-0">
            <div className="flex items-start justify-between gap-3">
              <div className="min-w-0 flex-1">
                {title && (
                  <div className="text-sm font-semibold text-slate-100 flex items-center gap-2 flex-wrap">
                    {title}
                  </div>
                )}
                {subtitle && <div className="text-xs text-slate-400 mt-1">{subtitle}</div>}
              </div>
              {!hideCloseButton && (
                <button
                  type="button"
                  onClick={onClose}
                  title="关闭 (Esc)"
                  className="inline-flex items-center justify-center w-7 h-7 rounded-lg border border-slate-800 bg-slate-950 text-slate-400 hover:text-slate-100 hover:border-slate-700 transition cursor-pointer shrink-0"
                >
                  <X className="w-3.5 h-3.5" />
                </button>
              )}
            </div>
            {headerActions && (
              <div className="flex flex-wrap items-center gap-2 pt-0.5">{headerActions}</div>
            )}
          </div>
        )}
        <div className={bodyClassName}>{children}</div>
        {footer && (
          <div className="px-5 py-3.5 border-t border-slate-800 bg-slate-950/60 shrink-0">
            {footer}
          </div>
        )}
      </div>
    </div>,
    document.body
  );
}
