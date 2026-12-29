import { useState } from 'react';
import {
  AlertTriangle,
  CheckCircle2,
  History,
  Loader2,
  Lock,
  RotateCcw,
  ShieldAlert,
  ShieldCheck,
  X,
} from 'lucide-react';
import type {
  GuardBatchSnapshot,
  GuardImpactPreviewResult,
  GuardPostCheckResult,
} from '../../types';

export type SafetyGuardModalMode = 'impact' | 'post_check' | 'snapshots';

interface SafetyGuardModalProps {
  open: boolean;
  mode: SafetyGuardModalMode;
  title?: string;
  onClose: () => void;
  // Layer 2: Impact ripple preview
  impact?: GuardImpactPreviewResult | null;
  impactLoading?: boolean;
  onConfirmImpact?: () => void;
  // Layer 3: POST self-check
  postCheck?: GuardPostCheckResult | null;
  onForceProceed?: () => void;
  forceLabel?: string;
  // Layer 4: Dual-BIOS batch snapshots
  snapshots?: GuardBatchSnapshot[];
  snapshotsLoading?: boolean;
  onCreateSnapshot?: (label: string) => Promise<void> | void;
  onRestoreSnapshot?: (historyId: number) => Promise<void> | void;
}

export function SafetyGuardModal({
  open,
  mode,
  title,
  onClose,
  impact,
  impactLoading = false,
  onConfirmImpact,
  postCheck,
  onForceProceed,
  forceLabel = '忽略告警并继续落盘',
  snapshots = [],
  snapshotsLoading = false,
  onCreateSnapshot,
  onRestoreSnapshot,
}: SafetyGuardModalProps) {
  const [snapLabel, setSnapLabel] = useState('');
  const [busyId, setBusyId] = useState<number | null>(null);
  const [creating, setCreating] = useState(false);

  if (!open) return null;

  const heading =
    title ||
    (mode === 'impact'
      ? '修改影响波及预览（零 Token 扫描）'
      : mode === 'post_check'
        ? '落盘前 POST 自检告警'
        : '批次级双 BIOS 快照中心');

  const hasBlock = Boolean(postCheck && !postCheck.ok);

  const handleCreate = async () => {
    if (!onCreateSnapshot || creating) return;
    setCreating(true);
    try {
      await onCreateSnapshot(snapLabel.trim());
      setSnapLabel('');
    } finally {
      setCreating(false);
    }
  };

  const handleRestore = async (id: number) => {
    if (!onRestoreSnapshot || busyId !== null) return;
    setBusyId(id);
    try {
      await onRestoreSnapshot(id);
    } finally {
      setBusyId(null);
    }
  };

  return (
    <div className="fixed inset-0 z-50 flex items-center justify-center bg-slate-800/40 p-4 backdrop-blur-[1px]">
      <div className="flex max-h-[85vh] w-full max-w-2xl flex-col overflow-hidden rounded-xl border border-slate-700 bg-slate-900 shadow-xl">
        {/* Header */}
        <div className="flex items-center justify-between border-b border-slate-700 px-5 py-3.5">
          <div className="flex items-center gap-2 text-sm font-semibold text-slate-100">
            {mode === 'impact' && <AlertTriangle className="h-4 w-4 text-amber-600" />}
            {mode === 'post_check' &&
              (hasBlock ? (
                <ShieldAlert className="h-4 w-4 text-rose-600" />
              ) : (
                <AlertTriangle className="h-4 w-4 text-amber-600" />
              ))}
            {mode === 'snapshots' && <History className="h-4 w-4 text-indigo-600" />}
            <span>{heading}</span>
          </div>
          <button
            type="button"
            onClick={onClose}
            className="rounded-md p-1 text-slate-400 transition-colors hover:bg-slate-800 hover:text-slate-100"
            aria-label="关闭"
          >
            <X className="h-4 w-4" />
          </button>
        </div>

        {/* Body */}
        <div className="flex-1 overflow-y-auto px-5 py-4 text-sm text-slate-200">
          {mode === 'impact' && (
            <div className="space-y-4">
              {impactLoading ? (
                <div className="flex items-center justify-center gap-2 py-10 text-slate-500">
                  <Loader2 className="h-4 w-4 animate-spin" />
                  <span>正在零 Token 扫描受影响的下游设定与章节…</span>
                </div>
              ) : impact ? (
                <>
                  <div className="grid grid-cols-4 gap-2">
                    <div className="rounded-lg border border-slate-700 bg-slate-800 p-2.5 text-center">
                      <div className="text-lg font-semibold text-slate-100">
                        {impact.summary.assets_count}
                      </div>
                      <div className="text-xs text-slate-300">下游设定</div>
                    </div>
                    <div className="rounded-lg border border-slate-700 bg-slate-800 p-2.5 text-center">
                      <div className="text-lg font-semibold text-slate-100">
                        {impact.summary.chapters_count}
                      </div>
                      <div className="text-xs text-slate-300">波及章节</div>
                    </div>
                    <div className="rounded-lg border border-slate-700 bg-slate-800 p-2.5 text-center">
                      <div className="text-lg font-semibold text-slate-100">
                        {impact.summary.entities_count}
                      </div>                      <div className="text-xs text-slate-300">波及实体</div>
                    </div>
                    <div
                      className={`rounded-lg border p-2.5 text-center ${                          impact.summary.locked_count > 0
                          ? 'border-amber-500/40 bg-amber-500/10'
                          : 'border-slate-700 bg-slate-800'
                      }`}
                    >
                      <div
                        className={`text-lg font-semibold ${                            impact.summary.locked_count > 0 ? 'text-amber-300' : 'text-slate-100'
                        }`}
                      >
                        {impact.summary.locked_count}
                      </div>
                      <div className="text-xs text-slate-300">含锁定项</div>
                    </div>
                  </div>

                  {impact.summary.total_count === 0 ? (
                    <div className="flex items-center gap-2 rounded-lg border border-emerald-500/40 bg-emerald-500/10 p-3 text-emerald-300">
                      <ShieldCheck className="h-4 w-4 shrink-0" />
                      <span>未扫描到直接关联的下游内容，可放心保存。</span>
                    </div>
                  ) : (
                    <div className="space-y-3">
                      <p className="text-xs text-slate-500">
                        确认生效后，系统仅对以下下游项打上「待同步/上游已更新」脏标记，绝不会自动重写或覆盖已写正文与已定稿章纲。
                      </p>

                      {impact.affected_assets.length > 0 && (
                        <div>
                          <div className="mb-1.5 text-xs font-medium text-slate-300">
                            受影响的下游设定 / 总纲 / 故事卡
                          </div>
                          <ul className="space-y-1.5">
                            {impact.affected_assets.map((a) => (
                              <li
                                key={a.field}
                                className="flex items-center justify-between rounded-md border border-slate-700 bg-slate-800 px-3 py-2 text-xs"
                              >
                                <div className="flex items-center gap-2">
                                  <span className="font-medium text-slate-100">{a.label}</span>
                                  {a.is_locked && (
                                    <span className="inline-flex items-center gap-0.5 rounded bg-amber-500/15 px-1.5 py-0.5 text-[11px] font-medium text-amber-300">
                                      <Lock className="h-3 w-3" /> 已锁定
                                    </span>
                                  )}
                                </div>
                                <span className="text-slate-500">
                                  {a.matched_terms.length > 0
                                    ? `命中: ${a.matched_terms.join('、')}`
                                    : `${a.char_count} 字`}
                                </span>
                              </li>
                            ))}
                          </ul>
                        </div>
                      )}

                      {impact.affected_chapters.length > 0 && (
                        <div>
                          <div className="mb-1.5 text-xs font-medium text-slate-300">
                            受影响的章节（细纲 / 正文）
                          </div>
                          <ul className="max-h-44 space-y-1.5 overflow-y-auto pr-1">
                            {impact.affected_chapters.map((ch) => (
                              <li
                                key={ch.id}
                                className="rounded-md border border-slate-700 bg-slate-900 px-3 py-2 text-xs"
                              >
                                <div className="flex items-center justify-between">
                                  <div className="flex items-center gap-2 font-medium text-slate-100">
                                    <span>
                                      第{ch.chapter_num}章 {ch.title}
                                    </span>
                                    {ch.is_locked && (
                                      <span className="inline-flex items-center gap-0.5 rounded bg-amber-500/15 px-1.5 py-0.5 text-[11px] text-amber-300">
                                        <Lock className="h-3 w-3" /> 已锁
                                      </span>
                                    )}
                                  </div>
                                  <span className="text-slate-400">
                                    {ch.has_content ? '含正文' : ch.has_outline ? '含细纲' : ''}
                                  </span>
                                </div>
                                {ch.matched_terms.length > 0 && (
                                  <div className="mt-1 text-[11px] text-slate-500">
                                    命中词：{ch.matched_terms.join('、')}
                                  </div>
                                )}
                              </li>
                            ))}
                          </ul>
                        </div>
                      )}

                      {impact.affected_entities.length > 0 && (
                        <div>
                          <div className="mb-1.5 text-xs font-medium text-slate-300">
                            受影响的设定实体
                          </div>
                          <div className="flex flex-wrap gap-1.5">
                            {impact.affected_entities.map((ent) => (
                              <span
                                key={ent.id}
                                className="inline-flex items-center gap-1 rounded-md border border-slate-700 bg-slate-800 px-2 py-1 text-xs text-slate-200"
                              >
                                {ent.is_locked && <Lock className="h-3 w-3 text-amber-600" />}
                                <span>{ent.name}</span>
                              </span>
                            ))}
                          </div>
                        </div>
                      )}
                    </div>
                  )}
                </>
              ) : (
                <div className="py-6 text-center text-slate-400">暂无扫描数据</div>
              )}
            </div>
          )}

          {mode === 'post_check' && postCheck && (
            <div className="space-y-3">
              {postCheck.issues.length === 0 ? (
                <div className="flex items-center gap-2 rounded-lg border border-emerald-500/40 bg-emerald-500/10 p-3 text-emerald-300">
                  <CheckCircle2 className="h-4 w-4 shrink-0" />
                  <span>POST 零 Token 自检通过，未发现拦截或告警项。</span>
                </div>
              ) : (
                <>
                  <p className="text-xs text-slate-500">
                    {hasBlock
                      ? '检测到高风险变更（拦截级），默认禁止静默落盘。请先修复问题，或确认风险后强制继续。'
                      : '检测到潜在风险提示（告警级），建议核对后决定是否继续落盘。'}
                  </p>
                  <ul className="space-y-2">
                    {postCheck.issues.map((issue, idx) => (
                      <li
                        key={`${issue.code}-${idx}`}
                        className={`rounded-lg border p-3 text-xs ${
                          issue.severity === 'block'
                            ? 'border-rose-500/40 bg-rose-500/10 text-rose-300'
                            : 'border-amber-500/40 bg-amber-500/10 text-amber-300'
                        }`}
                      >
                        <div className="flex items-center gap-2 font-semibold">
                          <span>
                            {issue.severity === 'block' ? '[拦截]' : '[告警]'} {issue.message}
                          </span>
                        </div>
                        {issue.detail && (
                          <div className="mt-1 text-[11px] opacity-85">{issue.detail}</div>
                        )}
                      </li>
                    ))}
                  </ul>
                </>
              )}
            </div>
          )}

          {mode === 'snapshots' && (
            <div className="space-y-4">
              {onCreateSnapshot && (
                <div className="flex items-center gap-2 rounded-lg border border-slate-700 bg-slate-800 p-3">
                  <input
                    type="text"
                    value={snapLabel}
                    onChange={(e) => setSnapLabel(e.target.value)}
                    placeholder="输入快照备注（可选，例如：批量章纲前备份）"
                    className="flex-1 rounded-md border border-slate-700 bg-slate-900 px-3 py-1.5 text-xs text-slate-100 outline-none focus:border-indigo-400"
                  />
                  <button
                    type="button"
                    onClick={handleCreate}
                    disabled={creating}
                    className="inline-flex items-center gap-1.5 rounded-md bg-indigo-600 px-3 py-1.5 text-xs font-medium text-white hover:bg-indigo-700 disabled:opacity-60"
                  >
                    {creating && <Loader2 className="h-3.5 w-3.5 animate-spin" />}
                    <span>新建双BIOS快照</span>
                  </button>
                </div>
              )}

              {snapshotsLoading ? (
                <div className="flex items-center justify-center gap-2 py-8 text-slate-500">
                  <Loader2 className="h-4 w-4 animate-spin" />
                  <span>正在加载快照列表…</span>
                </div>
              ) : snapshots.length === 0 ? (
                <div className="rounded-lg border border-dashed border-slate-700 py-8 text-center text-xs text-slate-400">
                  暂无批次级双 BIOS 快照。批量操作或重大修改前可在此创建回滚点。
                </div>
              ) : (
                <ul className="space-y-2">
                  {snapshots.map((snap) => (
                    <li
                      key={snap.id}
                      className="flex items-center justify-between gap-3 rounded-lg border border-slate-700 bg-slate-900 px-3.5 py-2.5 text-xs"
                    >
                      <div className="min-w-0 flex-1">
                        <div className="truncate font-medium text-slate-100">{snap.title}</div>
                        <div className="mt-0.5 flex items-center gap-3 text-[11px] text-slate-500">
                          <span>{snap.created_at?.replace('T', ' ')}</span>
                          {snap.meta?.chapter_count !== undefined && (
                            <span>{snap.meta.chapter_count} 章</span>
                          )}
                          {snap.meta?.char_count !== undefined && (
                            <span>{snap.meta.char_count} 字</span>
                          )}
                          {snap.meta?.trigger && (
                            <span className="rounded bg-slate-800 px-1.5 py-0.5 text-slate-300">
                              {snap.meta.trigger}
                            </span>
                          )}
                        </div>
                      </div>
                      {onRestoreSnapshot && (
                        <button
                          type="button"
                          onClick={() => handleRestore(snap.id)}
                          disabled={busyId !== null}
                          className="inline-flex shrink-0 items-center gap-1 rounded-md border border-slate-700 bg-slate-900 px-2.5 py-1 text-xs font-medium text-slate-200 hover:bg-slate-800 disabled:opacity-50"
                        >
                          {busyId === snap.id ? (
                            <Loader2 className="h-3.5 w-3.5 animate-spin" />
                          ) : (
                            <RotateCcw className="h-3.5 w-3.5" />
                          )}
                          <span>回滚至此</span>
                        </button>
                      )}
                    </li>
                  ))}
                </ul>
              )}
            </div>
          )}
        </div>

        {/* Footer */}
        <div className="flex items-center justify-end gap-2 border-t border-slate-700 bg-slate-800 px-5 py-3">
          <button
            type="button"
            onClick={onClose}
            className="rounded-md border border-slate-700 bg-slate-900 px-3.5 py-1.5 text-xs font-medium text-slate-200 hover:bg-slate-800"
          >
            {mode === 'snapshots' ? '关闭' : '取消 / 返回修改'}
          </button>
          {mode === 'impact' && onConfirmImpact && !impactLoading && (
            <button
              type="button"
              onClick={onConfirmImpact}
              className="rounded-md bg-slate-100 px-3.5 py-1.5 text-xs font-medium text-slate-900 hover:opacity-90"
            >
              确认保存并仅标记下游
            </button>
          )}
          {mode === 'post_check' && onForceProceed && (
            <button
              type="button"
              onClick={onForceProceed}
              className={`rounded-md px-3.5 py-1.5 text-xs font-medium text-white ${
                hasBlock ? 'bg-rose-600 hover:bg-rose-700' : 'bg-amber-700 hover:bg-amber-800'
              }`}
            >
              {forceLabel}
            </button>
          )}
        </div>
      </div>
    </div>
  );
}
