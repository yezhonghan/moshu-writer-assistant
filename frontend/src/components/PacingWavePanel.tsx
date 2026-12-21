import { Activity, AlertTriangle, CheckCircle2, Flame } from 'lucide-react';
import type { ForeshadowDashboard, PacingWaveReport } from '../types';

interface Props {
  wave: PacingWaveReport | null;
  foreshadows: ForeshadowDashboard | null;
}

export function PacingWavePanel({ wave, foreshadows }: Props) {
  const pts = (wave?.points || []).filter((p) => p.word_count > 0);
  const benchScores = wave?.benchmark?.beat_scores || [];

  return (
    <div className="space-y-4">
      {/* 1. Full-Book Tension & Rhythm Waveform SVG Chart */}
      <div className="rounded-xl border border-slate-800 bg-slate-900 p-4 space-y-3">
        <div className="flex flex-wrap items-center justify-between gap-2">
          <div className="flex items-center gap-2 text-xs font-semibold text-slate-100">
            <Activity className="w-4 h-4 text-slate-300" />
            <span>全书张力节奏波形图（Tension Wave）</span>
          </div>
          <div className="flex items-center gap-3 text-[11px] text-slate-400">
            <span className="inline-flex items-center gap-1">
              <span className="w-2.5 h-0.5 bg-slate-100 inline-block" />
              本书冲突张力 (0-10)
            </span>
            {benchScores.length > 0 && (
              <span className="inline-flex items-center gap-1">
                <span className="w-2.5 h-0.5 bg-amber-500 inline-block" />
                对标《{wave?.benchmark?.title}》基准线
              </span>
            )}
          </div>
        </div>

        {pts.length < 2 ? (
          <div className="rounded-lg border border-dashed border-slate-800 p-6 text-center text-xs text-slate-500">
            至少完成 2 章正文后自动绘制全书张力波形与对标曲线。
          </div>
        ) : (
          <div className="rounded-lg border border-slate-800 bg-slate-950 p-3 overflow-x-auto">
            <svg viewBox="0 0 680 180" className="w-full h-44 min-w-[520px]">
              {/* Grid lines */}
              {[2, 5, 8, 10].map((v) => {
                const y = 155 - (v / 10) * 135;
                return (
                  <g key={v}>
                    <line x1="36" y1={y} x2="664" y2={y} stroke="var(--color-slate-800)" strokeDasharray="3 3" />
                    <text x="28" y={y + 3} fill="var(--color-slate-500)" fontSize="9" textAnchor="end">
                      {v}
                    </text>
                  </g>
                );
              })}

              {/* Benchmark dashed curve if available */}
              {benchScores.length >= 2 && (() => {
                const maxN = Math.max(pts.length, benchScores.length);
                const step = 620 / Math.max(1, maxN - 1);
                const d = benchScores
                  .slice(0, maxN)
                  .map((b, i) => `${i === 0 ? 'M' : 'L'} ${(40 + i * step).toFixed(1)} ${(155 - (Math.min(10, Math.max(1, b.pacing_score)) / 10) * 135).toFixed(1)}`)
                  .join(' ');
                return <path d={d} fill="none" stroke="var(--color-amber-500)" strokeWidth="1.6" strokeDasharray="4 3" opacity="0.85" />;
              })()}

              {/* Project tension curve */}
              {(() => {
                const step = 620 / Math.max(1, pts.length - 1);
                const coords = pts.map((p, i) => ({
                  x: 40 + i * step,
                  y: 155 - (Math.min(10, Math.max(0, p.tension_score)) / 10) * 135,
                  p,
                }));
                const d = coords.map((c, i) => `${i === 0 ? 'M' : 'L'} ${c.x.toFixed(1)} ${c.y.toFixed(1)}`).join(' ');
                return (
                  <>
                    <path d={d} fill="none" stroke="var(--color-slate-100)" strokeWidth="2.2" />
                    {coords.map((c, idx) => (
                      <g key={c.p.chapter_num}>
                        <circle
                          cx={c.x}
                          cy={c.y}
                          r="3.5"
                          fill={c.p.tension_score >= 7.5 ? 'var(--color-rose-500)' : 'var(--color-slate-100)'}
                        >
                          <title>
                            第{c.p.chapter_num}章《{c.p.title}》张力 {c.p.tension_score} | 对话 {Math.round(c.p.dialogue_ratio * 100)}% | 去AI {c.p.de_ai_score}分
                            {c.p.story_day ? ` | ${c.p.story_day}` : ''}
                            {c.p.story_location ? ` @ ${c.p.story_location}` : ''}
                          </title>
                        </circle>
                        {(pts.length <= 15 || idx % Math.ceil(pts.length / 10) === 0 || idx === pts.length - 1) && (
                          <text x={c.x} y="172" fill="var(--color-slate-500)" fontSize="9" textAnchor="middle">
                            C{c.p.chapter_num}
                          </text>
                        )}
                      </g>
                    ))}
                  </>
                );
              })()}
            </svg>
          </div>
        )}
      </div>

      {/* 2. Foreshadow Lifecycle Board */}
      {foreshadows && (
        <div className="rounded-xl border border-slate-800 bg-slate-900 p-4 space-y-3">
          <div className="flex flex-wrap items-center justify-between gap-2">
            <div className="flex items-center gap-2 text-xs font-semibold text-slate-100">
              <Flame className="w-4 h-4 text-amber-400" />
              <span>全书伏笔生命周期看板（共 {foreshadows.total_count} 条）</span>
            </div>
            <div className="flex items-center gap-2 text-[11px] tabular-nums">
              <span className="rounded bg-slate-950 border border-slate-800 px-2 py-0.5 text-slate-300">
                未回收 {foreshadows.open_count}
              </span>
              {foreshadows.overdue_count > 0 && (
                <span className="rounded bg-rose-500/15 border border-rose-500/30 px-2 py-0.5 text-rose-300 font-semibold">
                  超期预警 {foreshadows.overdue_count}
                </span>
              )}
            </div>
          </div>

          {foreshadows.items.length === 0 ? (
            <div className="rounded-lg border border-dashed border-slate-800 p-5 text-center text-xs text-slate-500">
              暂无伏笔记录。在「设定词条」中新增分类为「伏笔」的条目或执行章节闭环审计后将自动追踪。
            </div>
          ) : (
            <div className="grid grid-cols-1 md:grid-cols-2 gap-2.5">
              {foreshadows.items.map((fs) => {
                const badge =
                  fs.urgency === 'closed'
                    ? { label: '已回收', cls: 'border-emerald-500/30 bg-emerald-500/10 text-emerald-300', icon: CheckCircle2 }
                    : fs.urgency === 'overdue'
                      ? { label: `已悬空 ${fs.elapsed_chapters} 章·急需回收`, cls: 'border-rose-500/40 bg-rose-500/15 text-rose-300', icon: AlertTriangle }
                      : fs.urgency === 'reminder'
                        ? { label: `已埋 ${fs.elapsed_chapters} 章·可考虑呼应`, cls: 'border-amber-500/40 bg-amber-500/15 text-amber-300', icon: Flame }
                        : { label: `正常酝酿 (${fs.elapsed_chapters}章)`, cls: 'border-slate-700 bg-slate-950 text-slate-300', icon: Activity };
                const Icon = badge.icon;
                return (
                  <div
                    key={fs.id}
                    className="rounded-lg border border-slate-800 bg-slate-950 p-3 space-y-1.5 text-xs"
                  >
                    <div className="flex items-center justify-between gap-2">
                      <span className="font-semibold text-slate-100 truncate">{fs.name}</span>
                      <span className={`inline-flex items-center gap-1 rounded border px-1.5 py-0.5 text-[10px] shrink-0 ${badge.cls}`}>
                        <Icon className="w-3 h-3" />
                        {badge.label}
                      </span>
                    </div>
                    <p className="text-[11px] text-slate-400 leading-relaxed">{fs.description || '（暂无描述）'}</p>
                    <div className="text-[10px] text-slate-500 tabular-nums">
                      埋设：第 {fs.planted_chapter} 章 · 最近呼应：第 {fs.last_updated_chapter} 章
                    </div>
                  </div>
                );
              })}
            </div>
          )}
        </div>
      )}
    </div>
  );
}
