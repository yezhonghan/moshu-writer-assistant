import { useEffect, useState } from 'react';
import { AlertTriangle, Bot, Check, ShieldCheck } from 'lucide-react';
import { AiHistoryBar } from './ui/AiHistoryBar';
import { ModalShell } from './ui/ModalShell';
import { computeCharDiff } from '../utils/diff';
import type { AiGenerationHistoryItem, DirectorReport } from '../types';

interface Props {
  report: DirectorReport;
  draftText: string;
  historyItems?: AiGenerationHistoryItem[];
  activeHistoryId?: number | null;
  onSelectHistory?: (item: AiGenerationHistoryItem) => void;
  onDeleteHistory?: (item: AiGenerationHistoryItem) => void;
  onApplyFullText: (text: string, toastMsg: string) => void;
  onReplaceExcerpt: (original: string, revised: string) => boolean;
  onShowToast: (msg: string) => void;
  onClose: () => void;
}

export function DirectorReportModal({
  report,
  draftText,
  historyItems = [],
  activeHistoryId = null,
  onSelectHistory,
  onDeleteHistory,
  onApplyFullText,
  onReplaceExcerpt,
  onShowToast,
  onClose,
}: Props) {
  const [showDiff, setShowDiff] = useState(true);
  const [appliedPatchIds, setAppliedPatchIds] = useState<number[]>([]);
  const [dismissedPatchIds, setDismissedPatchIds] = useState<number[]>([]);

  useEffect(() => {
    setAppliedPatchIds([]);
    setDismissedPatchIds([]);
  }, [report]);

  return (
    <ModalShell
      onClose={onClose}
      maxWidthClass="max-w-4xl"
      heightClass="max-h-[85vh]"
      title={
        <>
          <Bot className="w-4 h-4 text-slate-300" />
          <span>导演级多智能体审稿团报告</span>
          {report.audited_segments && report.audited_segments > 1 && (
            <span className="rounded-md border border-slate-800 bg-slate-950 px-2 py-0.5 text-[10px] font-normal text-slate-300">
              长章无损分段并行三审 · 共 {report.audited_segments} 段
            </span>
          )}
        </>
      }
      bodyClassName="flex-1 overflow-y-auto p-5 space-y-4"
    >
          {historyItems.length > 0 && onSelectHistory && (
            <div className="rounded-lg border border-slate-800 bg-slate-950/70 px-3 py-2 flex items-center justify-between gap-2">
              <AiHistoryBar
                items={historyItems}
                activeId={activeHistoryId}
                label="审稿历史"
                onSelect={onSelectHistory}
                onDelete={onDeleteHistory}
              />
            </div>
          )}
          <div className="rounded-lg border border-slate-800 bg-slate-950 px-3.5 py-2.5 text-[11px] text-slate-400">
            审稿提示：AI 评分存在讨好与热点滞后盲区，仅供参考；若投稿严打 AI 的商业平台，建议仅用本工具做拆书、大纲与排雷，正文坚持手写。
          </div>

          <div className="grid grid-cols-5 gap-2.5">
            {(
              [
                ['logic', '逻辑一致性'],
                ['thrill', '爽点期待感'],
                ['craft', '动作质感'],
                ['retention', '试读留存'],
                ['voice', '台词声纹'],
              ] as const
            ).map(([k, label]) => {
              const val = report.scores[k];
              return (
                <div key={k} className="rounded-xl border border-slate-800 bg-slate-950 p-3 text-center">
                  <div className="text-[11px] text-slate-400">{label}</div>
                  <div className={`text-xl font-bold mt-1 ${val >= 80 ? 'text-emerald-400' : val >= 70 ? 'text-slate-100' : 'text-rose-400'}`}>
                    {val}
                  </div>
                </div>
              );
            })}
          </div>

          {report.style_diagnostics && (
            <div className="rounded-xl border border-slate-800 bg-slate-950 p-3 space-y-2 text-xs">
              <div className="flex flex-wrap items-center justify-between gap-2">
                <span className="font-semibold text-slate-200">本地零误差文体量化体检（已前置注入评审团）</span>
                <div className="flex flex-wrap items-center gap-2 text-[11px] tabular-nums text-slate-300">
                  <span className="rounded bg-slate-900 border border-slate-800 px-2 py-0.5">
                    去AI分 <strong className={report.style_diagnostics.de_ai_score >= 80 ? 'text-emerald-400' : 'text-amber-400'}>{report.style_diagnostics.de_ai_score}</strong>
                  </span>
                  {report.style_diagnostics.style_metrics && (
                    <>
                      <span className="rounded bg-slate-900 border border-slate-800 px-2 py-0.5">
                        均句长 {report.style_diagnostics.style_metrics.avg_sentence_len} 字 (σ={report.style_diagnostics.style_metrics.sentence_len_std})
                      </span>
                      <span className="rounded bg-slate-900 border border-slate-800 px-2 py-0.5">
                        短段率 {Math.round(report.style_diagnostics.style_metrics.short_para_ratio * 100)}%
                      </span>
                      <span className="rounded bg-slate-900 border border-slate-800 px-2 py-0.5">
                        对话率 {Math.round(report.style_diagnostics.style_metrics.dialogue_ratio * 100)}%
                      </span>
                    </>
                  )}
                </div>
              </div>
              {report.style_diagnostics.structural_warnings && report.style_diagnostics.structural_warnings.length > 0 && (
                <div className="flex flex-wrap gap-1.5">
                  {report.style_diagnostics.structural_warnings.map((w, i) => (
                    <span
                      key={i}
                      className="rounded-md border border-amber-500/30 bg-amber-500/10 px-2 py-0.5 text-[11px] text-amber-300"
                    >
                      {w}
                    </span>
                  ))}
                </div>
              )}
            </div>
          )}

          <div className="grid grid-cols-1 md:grid-cols-3 gap-2.5">
            {report.reader_comments.map((rc, idx) => (
              <div key={idx} className="rounded-xl border border-slate-800 bg-slate-950 p-3 text-xs space-y-1">
                <div className="font-semibold text-slate-100">{rc.persona} ({rc.score}分)</div>
                <p className="text-slate-300 leading-relaxed">{rc.comment}</p>
              </div>
            ))}
          </div>

          {report.critic_issues.length > 0 && (
            <div className="space-y-1.5">
              <div className="text-xs font-semibold text-rose-400">逻辑与吃书问题：</div>
              {report.critic_issues.map((ci, idx) => (
                <div key={idx} className="rounded-lg border border-rose-500/30 bg-rose-500/10 p-2.5 text-xs">
                  <span className="font-semibold text-rose-400">[{ci.severity}] {ci.detail}</span>
                  <div className="text-slate-300 mt-0.5">修复：{ci.fix}</div>
                </div>
              ))}
            </div>
          )}

          {report.ooc_warnings.length > 0 && (
            <div className="space-y-1.5">
              <div className="text-xs font-semibold text-slate-200">台词声纹 OOC 警告：</div>
              {report.ooc_warnings.map((ow, idx) => (
                <div key={idx} className="rounded-lg border border-slate-800 bg-slate-950 p-2.5 text-xs">
                  <span className="font-semibold text-slate-100">{ow.character}：「{ow.line}」</span>
                  <div className="text-slate-400 mt-0.5">{ow.reason}</div>
                </div>
              ))}
            </div>
          )}

          {report.post_patch_verification && !report.post_patch_verification.verified && report.post_patch_verification.warning && (
            <div className="rounded-xl border border-amber-500/40 bg-amber-500/10 px-3.5 py-2.5 text-xs text-amber-200 flex items-center gap-2">
              <AlertTriangle className="w-4 h-4 text-amber-400 shrink-0" />
              <span>补丁安全复验门控已拦截：{report.post_patch_verification.warning}</span>
            </div>
          )}

          {report.surgical_patches && report.surgical_patches.length > 0 && (
            <div className="rounded-xl border border-slate-800 bg-slate-950 p-4 space-y-3">
              <div className="flex items-center justify-between gap-2 flex-wrap">
                <div className="flex items-center gap-2 flex-wrap">
                  <span className="text-xs font-semibold text-slate-100">
                    手术级局部精修补丁（共 {report.surgical_patches.length} 处，非重叠原子替换）：
                  </span>
                  {report.post_patch_verification?.verified && (
                    <span className="inline-flex items-center gap-1 rounded-md border border-emerald-500/30 bg-emerald-500/10 px-2 py-0.5 text-[10px] text-emerald-300 tabular-nums">
                      <ShieldCheck className="w-3 h-3" />
                      复验通过 · 去AI分 {report.post_patch_verification.before_de_ai_score} → {report.post_patch_verification.after_de_ai_score}
                      {report.post_patch_verification.score_delta !== 0
                        ? ` (${report.post_patch_verification.score_delta > 0 ? '+' : ''}${report.post_patch_verification.score_delta})`
                        : ''}
                    </span>
                  )}
                </div>
                {report.patched_text && (
                  <button
                    type="button"
                    onClick={() => onApplyFullText(report.patched_text, '已一键采纳全部局部精修补丁')}
                    className="rounded-lg bg-slate-100 px-3 py-1 text-xs font-semibold text-slate-950 hover:opacity-90 cursor-pointer"
                  >
                    一键采纳全部
                  </button>
                )}
              </div>
              <div className="space-y-2.5 max-h-72 overflow-y-auto pr-1">
                {report.surgical_patches
                  .filter((sp) => !dismissedPatchIds.includes(sp.id))
                  .map((sp) => {
                    const isApplied = appliedPatchIds.includes(sp.id);
                    return (
                      <div
                        key={sp.id}
                        className="rounded-lg border border-slate-800 bg-slate-900/80 p-3 space-y-2 text-xs"
                      >
                        <div className="flex items-center justify-between gap-2 flex-wrap">
                          <div className="flex items-center gap-2 min-w-0">
                            <span className="rounded bg-slate-800 px-1.5 py-0.5 text-[10px] font-medium text-slate-200 uppercase">
                              {sp.issue_type}
                            </span>
                            {sp.match_tier && (
                              <span className="rounded border border-slate-700 bg-slate-950 px-1.5 py-0.5 text-[9px] text-slate-400">
                                {sp.match_tier}
                              </span>
                            )}
                            <span className="text-slate-300 truncate">{sp.reason}</span>
                          </div>
                          <div className="flex items-center gap-1.5 shrink-0">
                            {isApplied ? (
                              <span className="inline-flex items-center gap-1 text-[11px] text-emerald-400 font-medium">
                                <Check className="w-3 h-3" /> 已采纳
                              </span>
                            ) : (
                              <>
                                <button
                                  type="button"
                                  onClick={() => {
                                    const ok = onReplaceExcerpt(sp.original_excerpt, sp.revised_excerpt);
                                    if (!ok) {
                                      onShowToast('原文片段已变动，无法精准定位替换');
                                      return;
                                    }
                                    setAppliedPatchIds((prev) => [...prev, sp.id]);
                                    onShowToast(`已采纳第 #${sp.id} 条局部精修`);
                                  }}
                                  className="rounded bg-slate-100 px-2.5 py-0.5 text-[11px] font-semibold text-slate-950 hover:opacity-90 cursor-pointer"
                                >
                                  采纳此条
                                </button>
                                <button
                                  type="button"
                                  onClick={() => setDismissedPatchIds((prev) => [...prev, sp.id])}
                                  className="rounded border border-slate-700 bg-slate-950 px-2 py-0.5 text-[11px] text-slate-400 hover:text-slate-100 cursor-pointer"
                                >
                                  忽略
                                </button>
                              </>
                            )}
                          </div>
                        </div>
                        <div className="rounded bg-rose-500/10 border border-rose-500/20 px-2.5 py-1.5 text-rose-300 line-through whitespace-pre-wrap leading-relaxed">
                          {sp.original_excerpt}
                        </div>
                        <div className="rounded bg-emerald-500/10 border border-emerald-500/20 px-2.5 py-1.5 text-emerald-300 whitespace-pre-wrap leading-relaxed">
                          {sp.revised_excerpt}
                        </div>
                      </div>
                    );
                  })}
              </div>
            </div>
          )}

          {report.patched_text && (!report.surgical_patches || report.surgical_patches.length === 0) && (
            <div className="rounded-xl border border-slate-800 bg-slate-950 p-4 space-y-2.5">
              <div className="flex items-center justify-between">
                <span className="text-xs font-semibold text-slate-100">
                  Auto-Patch 精修对比（红删绿增 Diff）：
                </span>
                <div className="flex items-center gap-2">
                  <button
                    onClick={() => setShowDiff((d) => !d)}
                    className="rounded-lg border border-slate-800 bg-slate-900 px-2.5 py-1 text-[11px] text-slate-300 cursor-pointer"
                  >
                    {showDiff ? '切回纯文本' : '查看红绿 Diff'}
                  </button>
                  <button
                    onClick={() => onApplyFullText(report.patched_text, '已采纳导演级 Auto-Patch 精修版本')}
                    className="rounded-lg bg-slate-100 px-3 py-1 text-xs font-medium text-slate-950 hover:opacity-90 cursor-pointer"
                  >
                    一键采纳精修版
                  </button>
                </div>
              </div>
              <div className="text-xs text-slate-200 whitespace-pre-wrap leading-7 max-h-60 overflow-y-auto">
                {showDiff
                  ? computeCharDiff(draftText, report.patched_text).map((seg, i) => (
                      <span
                        key={i}
                        className={
                          seg.type === 'add'
                            ? 'bg-emerald-500/20 text-emerald-400'
                            : seg.type === 'del'
                              ? 'bg-rose-500/20 text-rose-400 line-through'
                              : ''
                        }
                      >
                        {seg.text}
                      </span>
                    ))
                  : report.patched_text}
              </div>
            </div>
          )}
    </ModalShell>
  );
}
