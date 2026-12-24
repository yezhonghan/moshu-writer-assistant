import { useState } from 'react';
import {
  ChevronDown,
  ChevronUp,
  Compass,
  Eye,
  Loader2,
  Plus,
  RotateCw,
  ShieldAlert,
  Sparkles,
  Trash2,
} from 'lucide-react';
import type { DirectorBeat, SceneStateLedger, StyleMetricsSnapshot } from '../types';

const SCENE_OPTIONS = [
  { key: 'global', label: '常规叙事' },
  { key: 'battle', label: '战斗交锋' },
  { key: 'dialogue', label: '群像对话' },
  { key: 'thrill', label: '打脸爆发' },
  { key: 'suspense', label: '悬疑诡异' },
  { key: 'daily', label: '日常发育' },
  { key: 'scene', label: '场景氛围' },
];

interface Props {
  beats: DirectorBeat[];
  hookGoal: string;
  beatTexts: Record<number, string>;
  beatScores: Record<number, number>;
  beatStyleMetrics?: Record<number, StyleMetricsSnapshot>;
  sceneState?: SceneStateLedger | null;
  activeBeatIdx: number | null;
  rerollingIdx: number | null;
  variantsLoadingIdx?: number | null;
  generating: boolean;
  onChangeBeats: (next: DirectorBeat[]) => void;
  onClear: () => void;
  onRerollBeat: (idx: number) => void;
  onBestOfNBeat?: (idx: number) => void;
  onStartWithBeats: () => void;
}

export function DirectorBeatPlannerPanel({
  beats,
  hookGoal,
  beatTexts,
  beatScores,
  beatStyleMetrics = {},
  sceneState = null,
  activeBeatIdx,
  rerollingIdx,
  variantsLoadingIdx = null,
  generating,
  onChangeBeats,
  onClear,
  onRerollBeat,
  onBestOfNBeat,
  onStartWithBeats,
}: Props) {
  const [expandedIdx, setExpandedIdx] = useState<number | null>(null);
  const [showStateLedger, setShowStateLedger] = useState(true);

  const updateBeat = (idx: number, patch: Partial<DirectorBeat>) => {
    const next = beats.map((b, i) => (i === idx ? { ...b, ...patch } : b));
    onChangeBeats(next);
  };

  const updateKnowledge = (
    idx: number,
    field: 'protagonist_knows' | 'protagonist_blind' | 'others_misjudge',
    value: string
  ) => {
    const target = beats[idx];
    const ck = { ...(target.character_knowledge || {}), [field]: value };
    updateBeat(idx, { character_knowledge: ck });
  };

  const removeBeat = (idx: number) => {
    const next = beats
      .filter((_, i) => i !== idx)
      .map((b, i) => ({ ...b, beat_no: i + 1 }));
    onChangeBeats(next);
    if (expandedIdx === idx) setExpandedIdx(null);
  };

  const addBeat = () => {
    const nextNo = beats.length + 1;
    onChangeBeats([
      ...beats,
      {
        beat_no: nextNo,
        scene_type: 'dialogue',
        pov_character: '主角',
        emotion_level: 6,
        goal: '推进核心冲突并留出下拍交接动作',
        character_knowledge: {
          protagonist_knows: '',
          protagonist_blind: '',
          others_misjudge: '',
        },
        exit_handoff: '',
        do_not_touch: '',
        target_words: 450,
      },
    ]);
    setExpandedIdx(beats.length);
  };

  const hasAnyWritten = Object.keys(beatTexts).length > 0;
  const hasSceneState = Boolean(
    sceneState &&
      (sceneState.location ||
        (sceneState.present_characters && sceneState.present_characters.length > 0) ||
        (sceneState.held_items && sceneState.held_items.length > 0) ||
        sceneState.injuries_and_status ||
        (sceneState.revealed_info && sceneState.revealed_info.length > 0))
  );

  return (
    <div className="rounded-xl bg-slate-950 border border-slate-800 p-3 space-y-2.5 text-[11px]">
      <div className="flex items-center justify-between gap-2">
        <div className="flex items-center gap-1.5 min-w-0">
          <span className="font-semibold text-slate-100 truncate">
            导演分镜台（{beats.length} 拍 · 认知隔离）
          </span>
        </div>
        <div className="flex items-center gap-1.5 shrink-0">
          {!generating && (
            <button
              type="button"
              onClick={addBeat}
              className="inline-flex items-center gap-0.5 rounded border border-slate-800 bg-slate-900 px-1.5 py-0.5 text-[10px] text-slate-300 hover:text-slate-100 hover:border-slate-700 cursor-pointer"
              data-tip={"新增分镜拍\n在末尾手动追加一拍，可自定义目标、POV 与脱敏止步线。"}
            >
              <Plus className="w-2.5 h-2.5" />
              加拍
            </button>
          )}
          <button
            type="button"
            disabled={generating || rerollingIdx !== null}
            onClick={onClear}
            data-tip={"清空当前分镜计划\n不影响正文区已写入的文字，清空后可重新规划。"}
            className="text-[10px] text-slate-500 hover:text-slate-200 disabled:opacity-40 cursor-pointer"
          >
            清空
          </button>
        </div>
      </div>

      {hookGoal && (
        <div className="rounded-lg border border-slate-800/80 bg-slate-900/60 px-2.5 py-1.5 text-[11px] text-slate-300 leading-relaxed">
          <span className="text-slate-500 font-medium">本章钩子目标：</span>
          {hookGoal}
        </div>
      )}

      {hasSceneState && sceneState && (
        <div className="rounded-lg border border-slate-800 bg-slate-900/80 px-2.5 py-1.5 space-y-1 text-[10px]">
          <button
            type="button"
            onClick={() => setShowStateLedger((v) => !v)}
            data-tip={"实时场景状态机\n每写完一拍自动提取在场人物、位置、道具与已曝光信息并注入下一拍，防止人物瞬移或意象复读。"}
            className="w-full flex items-center justify-between text-slate-200 font-semibold cursor-pointer"
          >
            <span className="inline-flex items-center gap-1">
              <Compass className="w-3 h-3" />
              实时场景状态机（防瞬移/防复读）
            </span>
            {showStateLedger ? <ChevronUp className="w-3 h-3" /> : <ChevronDown className="w-3 h-3" />}
          </button>
          {showStateLedger && (
            <div className="space-y-0.5 text-slate-300 leading-relaxed pt-0.5">
              {sceneState.location && (
                <div>
                  <span className="text-slate-500">位置：</span>
                  {sceneState.location}
                </div>
              )}
              {sceneState.present_characters && sceneState.present_characters.length > 0 && (
                <div>
                  <span className="text-slate-500">在场：</span>
                  {sceneState.present_characters.join('；')}
                </div>
              )}
              {sceneState.held_items && sceneState.held_items.length > 0 && (
                <div>
                  <span className="text-slate-500">道具：</span>
                  {sceneState.held_items.join('、')}
                </div>
              )}
              {sceneState.injuries_and_status && (
                <div>
                  <span className="text-slate-500">状态：</span>
                  {sceneState.injuries_and_status}
                </div>
              )}
              {sceneState.revealed_info && sceneState.revealed_info.length > 0 && (
                <div>
                  <span className="text-slate-500">已曝光：</span>
                  {sceneState.revealed_info.slice(-3).join('；')}
                </div>
              )}
            </div>
          )}
        </div>
      )}

      <div className="space-y-1.5 max-h-72 overflow-y-auto pr-0.5">
        {beats.map((b, idx) => {
          const isExpanded = expandedIdx === idx;
          const isWriting = activeBeatIdx === idx + 1;
          const isRerolling = rerollingIdx === idx;
          const hasText = Boolean(beatTexts[idx]);
          const score = beatScores[idx];
          const sm = beatStyleMetrics[idx];
          const emo = Math.max(1, Math.min(10, Number(b.emotion_level || 5)));
          const ck = b.character_knowledge || {};
          return (
            <div
              key={idx}
              className={`rounded-lg border p-2 transition space-y-1.5 ${
                isWriting || isRerolling
                  ? 'border-amber-500/50 bg-amber-500/5'
                  : 'border-slate-800 bg-slate-900/70'
              }`}
            >
              <div className="flex items-start justify-between gap-1.5">
                <button
                  type="button"
                  onClick={() => setExpandedIdx(isExpanded ? null : idx)}
                  className="flex-1 text-left flex items-start gap-1.5 min-w-0 cursor-pointer"
                >
                  <span className="font-semibold text-slate-100 shrink-0">P{idx + 1}</span>
                  <span className="rounded bg-slate-800 px-1 py-0.2 text-[10px] text-slate-400 shrink-0">
                    {SCENE_OPTIONS.find((s) => s.key === b.scene_type)?.label || b.scene_type || '叙事'}
                  </span>
                  <span
                    className={`rounded px-1 py-0.2 text-[10px] shrink-0 tabular-nums ${
                      emo >= 8
                        ? 'bg-rose-500/15 text-rose-400'
                        : emo >= 6
                          ? 'bg-amber-500/15 text-amber-400'
                          : 'bg-slate-800 text-slate-400'
                    }`}
                    title="本拍情绪水位上限"
                  >
                    情绪{emo}
                  </span>
                  {typeof score === 'number' && (
                    <span
                      className={`rounded px-1 py-0.2 text-[10px] shrink-0 tabular-nums ${
                        score >= 88 ? 'text-emerald-400' : 'text-amber-400'
                      }`}
                      title={
                        sm
                          ? `拍间去AI体检 ${score}分 · 均句${sm.avg_sentence_len}字 · 波动σ${sm.sentence_len_std} · 对话${Math.round(sm.dialogue_ratio * 100)}%`
                          : '拍间去AI味体检得分'
                      }
                    >
                      {score}分
                    </span>
                  )}
                  {sm && (
                    <span
                      className="rounded bg-slate-800/90 px-1 py-0.2 text-[9px] text-slate-400 shrink-0 tabular-nums"
                      title={`均句长 ${sm.avg_sentence_len} 字 / 句长标准差 ${sm.sentence_len_std} / 短段率 ${Math.round(sm.short_para_ratio * 100)}%`}
                    >
                      均{sm.avg_sentence_len}字·σ{sm.sentence_len_std}
                    </span>
                  )}
                  <span className="text-slate-300 truncate">{b.goal}</span>
                </button>

                <div className="flex items-center gap-1 shrink-0">
                  {isWriting || isRerolling || variantsLoadingIdx === idx ? (
                    <Loader2 className="w-3 h-3 animate-spin text-amber-400" />
                  ) : (
                    <>
                      {onBestOfNBeat && !generating && (
                        <button
                          type="button"
                          onClick={() => onBestOfNBeat(idx)}
                          data-tip={"高潮拍并发优选 (Best-of-N)\n用法：同时生成「冷峻压迫 / 强爽爆发 / 悬疑暗涌」3 个版本并按去AI分排序，择优一键替换本拍。"}
                          className="inline-flex items-center gap-0.5 rounded border border-slate-700 bg-slate-950 px-1.5 py-0.5 text-[10px] text-slate-200 hover:text-slate-100 hover:border-slate-600 cursor-pointer"
                        >
                          <Sparkles className="w-2.5 h-2.5 opacity-80" />
                          优选
                        </button>
                      )}
                      {hasText && !generating && (
                        <button
                          type="button"
                          onClick={() => onRerollBeat(idx)}
                          data-tip={"原地重Roll本拍\n保持角色认知隔离与前文衔接，只重新生成这一拍正文并原地替换。"}
                          className="inline-flex items-center gap-0.5 rounded border border-slate-700 bg-slate-950 px-1.5 py-0.5 text-[10px] text-slate-300 hover:text-slate-100 hover:border-slate-600 cursor-pointer"
                        >
                          <RotateCw className="w-2.5 h-2.5" />
                          重Roll
                        </button>
                      )}
                    </>
                  )}
                  <button
                    type="button"
                    onClick={() => setExpandedIdx(isExpanded ? null : idx)}
                    className="text-slate-500 hover:text-slate-200 p-0.5 cursor-pointer"
                    data-tip={isExpanded ? '收起本拍编辑面板' : '展开编辑本拍详细参数\n可手动修改视角、主角已知/盲区、脱敏止步线与负向禁区。'}
                  >
                    {isExpanded ? <ChevronUp className="w-3 h-3" /> : <ChevronDown className="w-3 h-3" />}
                  </button>
                </div>
              </div>

              {!isExpanded && (b.exit_handoff || b.do_not_touch || ck.protagonist_blind) && (
                <div className="flex flex-wrap gap-1.5 text-[10px] text-slate-500 pl-5">
                  {b.pov_character && (
                    <span className="inline-flex items-center gap-0.5">
                      <Eye className="w-2.5 h-2.5" />
                      {b.pov_character}
                    </span>
                  )}
                  {b.do_not_touch && (
                    <span className="inline-flex items-center gap-0.5 text-amber-400/90 truncate max-w-[180px]">
                      <ShieldAlert className="w-2.5 h-2.5 shrink-0" />
                      禁区:{b.do_not_touch}
                    </span>
                  )}
                </div>
              )}

              {isExpanded && (
                <div className="pt-2 border-t border-slate-800 space-y-2">
                  <div className="grid grid-cols-3 gap-1.5">
                    <select
                      value={b.scene_type || 'global'}
                      onChange={(e) => updateBeat(idx, { scene_type: e.target.value })}
                      className="rounded border border-slate-800 bg-slate-950 px-1.5 py-1 text-[10px] text-slate-200"
                    >
                      {SCENE_OPTIONS.map((o) => (
                        <option key={o.key} value={o.key}>
                          {o.label}
                        </option>
                      ))}
                    </select>
                    <input
                      type="text"
                      value={b.pov_character || ''}
                      onChange={(e) => updateBeat(idx, { pov_character: e.target.value })}
                      placeholder="锁定POV角色"
                      className="rounded border border-slate-800 bg-slate-950 px-1.5 py-1 text-[10px] text-slate-200"
                    />
                    <div className="flex items-center gap-1">
                      <span className="text-[10px] text-slate-500 shrink-0">情绪</span>
                      <input
                        type="number"
                        min={1}
                        max={10}
                        value={emo}
                        onChange={(e) =>
                          updateBeat(idx, {
                            emotion_level: Math.max(1, Math.min(10, Number(e.target.value) || 5)),
                          })
                        }
                        className="w-10 rounded border border-slate-800 bg-slate-950 px-1 py-1 text-[10px] text-slate-100 text-center font-mono"
                      />
                      <input
                        type="number"
                        min={200}
                        max={1000}
                        step={50}
                        value={b.target_words || 450}
                        onChange={(e) =>
                          updateBeat(idx, { target_words: Number(e.target.value) || 450 })
                        }
                        title="本拍字数预算"
                        className="w-12 rounded border border-slate-800 bg-slate-950 px-1 py-1 text-[10px] text-slate-100 text-center font-mono"
                      />
                    </div>
                  </div>

                  <div>
                    <label className="block text-[10px] text-slate-500 mb-0.5">本拍推进目标</label>
                    <textarea
                      rows={2}
                      value={b.goal}
                      onChange={(e) => updateBeat(idx, { goal: e.target.value })}
                      className="w-full rounded border border-slate-800 bg-slate-950 px-2 py-1 text-[11px] text-slate-200 resize-none"
                    />
                  </div>

                  <div className="space-y-1.5 rounded-lg border border-slate-800/80 bg-slate-950/60 p-2">
                    <div className="text-[10px] font-semibold text-slate-400">
                      角色认知隔离矩阵（杜绝未卜先知）
                    </div>
                    <input
                      type="text"
                      value={ck.protagonist_knows || ''}
                      onChange={(e) => updateKnowledge(idx, 'protagonist_knows', e.target.value)}
                      placeholder="主角此刻已知（仅限当前时间线前已获知）"
                      className="w-full rounded border border-slate-800 bg-slate-900 px-2 py-1 text-[10px] text-slate-200"
                    />
                    <input
                      type="text"
                      value={ck.protagonist_blind || ''}
                      onChange={(e) => updateKnowledge(idx, 'protagonist_blind', e.target.value)}
                      placeholder="主角此刻未知（严禁直觉暗示或提前察觉）"
                      className="w-full rounded border border-slate-800 bg-slate-900 px-2 py-1 text-[10px] text-slate-200"
                    />
                    <input
                      type="text"
                      value={ck.others_misjudge || ''}
                      onChange={(e) => updateKnowledge(idx, 'others_misjudge', e.target.value)}
                      placeholder="在场配角此刻的误判或信息盲区"
                      className="w-full rounded border border-slate-800 bg-slate-900 px-2 py-1 text-[10px] text-slate-200"
                    />
                  </div>

                  <div className="grid grid-cols-1 gap-1.5">
                    <input
                      type="text"
                      value={b.exit_handoff || ''}
                      onChange={(e) => updateBeat(idx, { exit_handoff: e.target.value })}
                      placeholder="脱敏止步线（写到哪个动作/台词即止，不含下拍剧透）"
                      className="w-full rounded border border-slate-800 bg-slate-950 px-2 py-1 text-[10px] text-slate-200"
                    />
                    <input
                      type="text"
                      value={b.do_not_touch || ''}
                      onChange={(e) => updateBeat(idx, { do_not_touch: e.target.value })}
                      placeholder="负向禁区（本拍严禁动用的底牌或禁释放高潮）"
                      className="w-full rounded border border-slate-800 bg-slate-950 px-2 py-1 text-[10px] text-slate-200"
                    />
                  </div>

                  {!generating && beats.length > 1 && (
                    <div className="flex justify-end">
                      <button
                        type="button"
                        onClick={() => removeBeat(idx)}
                        className="inline-flex items-center gap-0.5 text-[10px] text-slate-500 hover:text-rose-400 cursor-pointer"
                      >
                        <Trash2 className="w-2.5 h-2.5" />
                        删除此拍
                      </button>
                    </div>
                  )}
                </div>
              )}
            </div>
          );
        })}
      </div>

      {!generating && (
        <button
          type="button"
          onClick={onStartWithBeats}
          className="w-full inline-flex items-center justify-center gap-1.5 rounded-lg bg-slate-100 py-1.5 text-xs font-semibold text-slate-950 hover:opacity-90 transition cursor-pointer"
        >
          <Sparkles className="w-3.5 h-3.5" />
          {hasAnyWritten ? '按当前分镜全部重新精写' : '确认分镜 · 开始逐拍精写'}
        </button>
      )}
    </div>
  );
}
