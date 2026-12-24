import { useCallback, useEffect, useState } from 'react';
import { Loader2, MessageSquareText, Sparkles } from 'lucide-react';
import { aiHistoryApi, v4Api } from '../api';
import { AiHistoryBar } from './ui/AiHistoryBar';
import { ModalShell } from './ui/ModalShell';
import type { AiGenerationHistoryItem, LorebookEntity } from '../types';

interface Props {
  projectId: number | null;
  chapterId: number | null;
  entities: LorebookEntity[];
  onInsertDialogue: (text: string) => void;
  onClose: () => void;
}

export function DialogueTheaterModal({
  projectId,
  chapterId,
  entities,
  onInsertDialogue,
  onClose,
}: Props) {
  const charNames = entities.filter((e) => e.category === '角色').map((e) => e.name);
  const [selectedChars, setSelectedChars] = useState<string[]>(() => charNames.slice(0, 2));
  const [customChar, setCustomChar] = useState('');
  const [conflictSetup, setConflictSetup] = useState('');
  const [hiddenInfoGap, setHiddenInfoGap] = useState('');
  const [tone, setTone] = useState('试探拉扯与潜台词交锋');
  const [turns, setTurns] = useState(6);
  const [loading, setLoading] = useState(false);
  const [resultText, setResultText] = useState('');
  const [score, setScore] = useState<number | null>(null);
  const [errMsg, setErrMsg] = useState('');
  const [historyItems, setHistoryItems] = useState<AiGenerationHistoryItem[]>([]);
  const [activeHistoryId, setActiveHistoryId] = useState<number | null>(null);

  const applyHistoryItem = (item: AiGenerationHistoryItem) => {
    setActiveHistoryId(item.id);
    try {
      const parsed = JSON.parse(item.content);
      if (parsed && typeof parsed === 'object') {
        setResultText(String(parsed.dialogue_text || ''));
        setScore(typeof parsed.de_ai_score === 'number' ? parsed.de_ai_score : null);
        if (Array.isArray(parsed.characters) && parsed.characters.length >= 2) {
          setSelectedChars(parsed.characters.map((x: unknown) => String(x)));
        }
        if (typeof parsed.conflict_setup === 'string' && parsed.conflict_setup) {
          setConflictSetup(parsed.conflict_setup);
        }
        if (typeof parsed.hidden_info_gap === 'string') {
          setHiddenInfoGap(parsed.hidden_info_gap);
        }
        if (typeof parsed.tone === 'string' && parsed.tone) setTone(parsed.tone);
        if (typeof parsed.turns === 'number') setTurns(parsed.turns);
        return;
      }
    } catch {
      // plain text fallback
    }
    setResultText(item.content || '');
  };

  const loadHistory = useCallback(
    async (autoHydrate = false, selectLatestIdOnly = false) => {
      try {
        const res = await aiHistoryApi.list({
          kind: 'dialogue_theater',
          project_id: projectId ?? 0,
          limit: 20,
        });
        const items = res.items || [];
        setHistoryItems(items);
        if (autoHydrate && items.length > 0) {
          applyHistoryItem(items[0]);
        } else if (selectLatestIdOnly && items.length > 0) {
          setActiveHistoryId(items[0].id);
        }
      } catch {
        // non-fatal
      }
    },
    [projectId]
  );

  useEffect(() => {
    void loadHistory(true);
  }, [loadHistory]);

  const toggleChar = (name: string) => {
    setSelectedChars((prev) =>
      prev.includes(name) ? prev.filter((x) => x !== name) : prev.length < 4 ? [...prev, name] : prev
    );
  };

  const addCustomChar = () => {
    const clean = customChar.trim();
    if (!clean || selectedChars.includes(clean) || selectedChars.length >= 4) return;
    setSelectedChars((prev) => [...prev, clean]);
    setCustomChar('');
  };

  const handleRun = async () => {
    if (selectedChars.length < 2) {
      setErrMsg('请至少选择或添加 2 位参演角色');
      return;
    }
    if (conflictSetup.trim().length < 4) {
      setErrMsg('请描述本场对话冲突与场景');
      return;
    }
    setLoading(true);
    setErrMsg('');
    try {
      const res = await v4Api.dialogueTheater({
        project_id: projectId,
        chapter_id: chapterId,
        characters: selectedChars,
        conflict_setup: conflictSetup.trim(),
        hidden_info_gap: hiddenInfoGap.trim(),
        turns,
        tone,
      });
      setResultText(res.dialogue_text);
      setScore(res.de_ai_score);
      void loadHistory(false, true);
    } catch (e) {
      setErrMsg((e as Error).message);
    } finally {
      setLoading(false);
    }
  };

  return (
    <ModalShell
      onClose={onClose}
      maxWidthClass="max-w-3xl"
      heightClass="max-h-[86vh]"
      title={
        <>
          <MessageSquareText className="w-4 h-4 text-slate-300" />
          <span>小黑屋对话飙戏沙盒（声纹卡 + 认知盲区）</span>
        </>
      }
      subtitle="拉 2~4 个角色进场飙戏，自动注入结构化角色声纹卡与信息差，一键插入正文光标处"
      bodyClassName="flex-1 overflow-y-auto p-5 space-y-4 text-xs"
    >
      {historyItems.length > 0 && (
        <div className="rounded-lg border border-slate-800 bg-slate-950/70 px-3 py-2 flex items-center justify-between gap-2">
          <AiHistoryBar
            items={historyItems}
            activeId={activeHistoryId}
            label="飙戏历史"
            onSelect={applyHistoryItem}
            onDelete={async (item) => {
              try {
                await aiHistoryApi.remove(item.id);
                const next = historyItems.filter((x) => x.id !== item.id);
                setHistoryItems(next);
                if (activeHistoryId === item.id) {
                  if (next.length > 0) applyHistoryItem(next[0]);
                  else {
                    setActiveHistoryId(null);
                    setResultText('');
                    setScore(null);
                  }
                }
              } catch {
                // ignore
              }
            }}
          />
        </div>
      )}
      <div className="space-y-2">
        <div className="font-semibold text-slate-200">1. 选择参演角色（2~4 人）：</div>
        <div className="flex flex-wrap gap-1.5">
          {charNames.slice(0, 14).map((nm) => (
            <button
              key={nm}
              type="button"
              onClick={() => toggleChar(nm)}
              className={`rounded-md border px-2.5 py-1 text-xs transition cursor-pointer ${
                selectedChars.includes(nm)
                  ? 'border-slate-100 bg-slate-100 text-slate-950 font-semibold'
                  : 'border-slate-800 bg-slate-950 text-slate-400 hover:border-slate-700 hover:text-slate-100'
              }`}
            >
              {nm}
            </button>
          ))}
        </div>
        <div className="flex items-center gap-2">
          <input
            type="text"
            value={customChar}
            onChange={(e) => setCustomChar(e.target.value)}
            onKeyDown={(e) => e.key === 'Enter' && addCustomChar()}
            placeholder="或手动添加角色名（如：掌柜 / 执法长老）..."
            className="flex-1 rounded-lg border border-slate-800 bg-slate-950 px-3 py-1.5 text-xs text-slate-100"
          />
          <button
            type="button"
            onClick={addCustomChar}
            className="rounded-lg border border-slate-800 bg-slate-900 px-3 py-1.5 text-xs text-slate-200 hover:border-slate-700 cursor-pointer"
          >
            + 加入
          </button>
        </div>
        {selectedChars.length > 0 && (
          <div className="text-[11px] font-medium text-slate-300">已上场：{selectedChars.join('  VS  ')}</div>
        )}
      </div>

      <div className="grid grid-cols-1 md:grid-cols-2 gap-3">
        <div className="space-y-1">
          <label className="text-slate-400">2. 本场冲突与物理场景</label>
          <textarea
            rows={3}
            value={conflictSetup}
            onChange={(e) => setConflictSetup(e.target.value)}
            placeholder="例：茶楼二楼雅间，执事刻意压价抢夺血纹草，主角亮出缺角木牌反将一军..."
            className="w-full rounded-lg border border-slate-800 bg-slate-950 p-2.5 text-xs text-slate-100 resize-none"
          />
        </div>
        <div className="space-y-1">
          <label className="text-slate-400">3. 信息差与认知盲区（防全知视角）</label>
          <textarea
            rows={3}
            value={hiddenInfoGap}
            onChange={(e) => setHiddenInfoGap(e.target.value)}
            placeholder="例：执事以为主角只是无背景外门杂役，不知道主角背后站着内门周管事..."
            className="w-full rounded-lg border border-slate-800 bg-slate-950 p-2.5 text-xs text-slate-100 resize-none"
          />
        </div>
      </div>

      <div className="flex flex-wrap items-center justify-between gap-2">
        <div className="flex items-center gap-2">
          <select
            value={tone}
            onChange={(e) => setTone(e.target.value)}
            className="rounded-lg border border-slate-800 bg-slate-950 px-2.5 py-1.5 text-xs text-slate-200"
          >
            <option value="试探拉扯与潜台词交锋">试探拉扯与潜台词交锋</option>
            <option value="剑拔弩张的公开对峙打脸">剑拔弩张的公开对峙打脸</option>
            <option value="笑里藏刀的利益谈判">笑里藏刀的利益谈判</option>
            <option value="轻松市井互怼与暗藏伏笔">轻松市井互怼与暗藏伏笔</option>
          </select>
          <select
            value={turns}
            onChange={(e) => setTurns(Number(e.target.value))}
            className="rounded-lg border border-slate-800 bg-slate-950 px-2.5 py-1.5 text-xs text-slate-200"
          >
            <option value={4}>4 轮短交锋</option>
            <option value={6}>6 轮标准对手戏</option>
            <option value={8}>8 轮深度拉扯</option>
          </select>
        </div>
        <button
          type="button"
          disabled={loading}
          onClick={handleRun}
          className="inline-flex items-center gap-1.5 rounded-lg bg-slate-100 px-4 py-1.5 text-xs font-semibold text-slate-950 hover:opacity-90 disabled:opacity-50 cursor-pointer"
        >
          {loading ? <Loader2 className="w-3.5 h-3.5 animate-spin" /> : <Sparkles className="w-3.5 h-3.5" />}
          {loading ? '飙戏推演中...' : '开拍对手戏'}
        </button>
      </div>

      {errMsg && <div className="text-rose-400">{errMsg}</div>}

      {resultText && (
        <div className="rounded-xl border border-slate-800 bg-slate-950 p-4 space-y-3">
          <div className="flex items-center justify-between">
            <span className="font-semibold text-slate-100">
              飙戏成稿 {score !== null ? `（去AI分：${score}/100）` : ''}
            </span>
            <button
              type="button"
              onClick={() => {
                onInsertDialogue(resultText);
                onClose();
              }}
              className="rounded-lg bg-slate-100 px-3 py-1 text-xs font-semibold text-slate-950 hover:opacity-90 cursor-pointer"
            >
              插入正文光标处
            </button>
          </div>
          <div className="text-[13px] text-slate-200 whitespace-pre-wrap leading-7 max-h-72 overflow-y-auto">
            {resultText}
          </div>
        </div>
      )}
    </ModalShell>
  );
}
