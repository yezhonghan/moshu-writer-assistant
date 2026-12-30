import { useCallback, useEffect, useRef, useState } from 'react';
import {
  ArrowLeft,
  ArrowRight,
  BookOpenCheck,
  Check,
  Loader2,
  Lock,
  PenTool,
  RefreshCw,
  Sparkles,
  Unlock,
  X,
} from 'lucide-react';
import { api, guardApi, invalidateProjectCache, streamSSE } from '../api';
import type { NovelProject } from '../types';

interface GuidedCreationWizardProps {
  open: boolean;
  onClose: (createdProjectId?: number | null) => void;
  onCreated: (project: NovelProject, openChapterOne?: boolean) => void;
  showToast: (msg: string) => void;
}

const STARTER_CARDS = [
  {
    id: 'xianxia_prof',
    title: '凡人修仙 / 熟练度',
    genre: '仙侠',
    desc: '底层苦修、资源算计、稳步破境，拒绝无脑碾压。',
    defaultTaboo: '不弹窗、无提示音、无数据面板',
  },
  {
    id: 'urban_brainhole',
    title: '都市脑洞',
    genre: '都市',
    desc: '现实规则错位、信息差变现、小人物快速破局。',
    defaultTaboo: '不强行降智配角、拒绝空喊口号装逼',
  },
  {
    id: 'suspense_rules',
    title: '悬疑规则',
    genre: '悬疑',
    desc: '密闭空间、逻辑博弈、代价递增的怪谈破译。',
    defaultTaboo: '严禁机械降神，线索须提前埋设',
  },
  {
    id: 'history_intrigue',
    title: '历史权谋',
    genre: '历史',
    desc: '朝堂博弈、粮草兵制、以实利驱动的群体算计。',
    defaultTaboo: '禁出现现代网络热词与无依据黑科技',
  },
  {
    id: 'cyber_apocalypse',
    title: '赛博 / 末世',
    genre: '科幻',
    desc: '资源匮乏、势力割据、高压生存下的秩序重建。',
    defaultTaboo: '拒绝无痛满配开局，代价必须可感',
  },
  {
    id: 'custom',
    title: '自定义',
    genre: '其他',
    desc: '自由输入你的核心脑洞、时代背景与阅读爽点。',
    defaultTaboo: '无数据面板、不弹窗',
  },
];

const CHEAT_OPTIONS = [
  '熟练度 / 勤能补拙',
  '信息差 / 先知视野',
  '规则漏洞 / 代价转移',
  '器物传承 / 残卷推演',
  '人脉权术 / 借力打力',
];

const SCALE_OPTIONS = [
  '低魔写实（重细节与代价）',
  '中阶成长（稳步破境换地图）',
  '高烈度升级（冲突密集快节奏）',
  '强规则约束（解谜破局主导）',
];

const HOOK_OPTIONS = [
  '被逼退婚/赔款/背锅，首句即对峙',
  '意外发现致命异常细节，当场验伪',
  '生死危局只剩最后三息，借势反制',
  '看似普通日常，一句话撕开残酷真相',
];

type BlueprintKey = 'logline' | 'world_bible' | 'character_matrix' | 'total_outline';
type GuardLockableKey = Exclude<BlueprintKey, 'logline'>;

const GUARD_LOCKABLE_KEYS: GuardLockableKey[] = ['world_bible', 'character_matrix', 'total_outline'];

const BLUEPRINT_META: Array<{ key: BlueprintKey; label: string; hint: string }> = [
  { key: 'logline', label: '一句话卖点', hint: '主角 + 核心困境 + 反差破局路径' },
  { key: 'world_bible', label: '世界观与负面约束', hint: '势力规则、力量刻度与明确禁写项' },
  { key: 'character_matrix', label: '人物关系网', hint: '主角/对手/关键配角的利益冲突' },
  { key: 'total_outline', label: '天地总纲', hint: '主线推进与卷级转折骨架' },
];

const EMPTY_BLUEPRINT: Record<BlueprintKey, string> = {
  logline: '',
  world_bible: '',
  character_matrix: '',
  total_outline: '',
};

const EMPTY_LOCKED: Record<BlueprintKey, boolean> = {
  logline: false,
  world_bible: false,
  character_matrix: false,
  total_outline: false,
};

export function GuidedCreationWizard({ open, onClose, onCreated, showToast }: GuidedCreationWizardProps) {
  const sessionRef = useRef<number>(0);
  const [step, setStep] = useState<number>(1);
  const [selectedCard, setSelectedCard] = useState<string>(STARTER_CARDS[0].id);
  const [bookTitle, setBookTitle] = useState<string>('');
  const [customIdea, setCustomIdea] = useState<string>('');

  // Step 2 choices
  const [cheatChoice, setCheatChoice] = useState<string>(CHEAT_OPTIONS[0]);
  const [scaleChoice, setScaleChoice] = useState<string>(SCALE_OPTIONS[1]);
  const [hookChoice, setHookChoice] = useState<string>(HOOK_OPTIONS[0]);
  const [extraNote, setExtraNote] = useState<string>('');

  // Step 3 blueprint state
  const [projectId, setProjectId] = useState<number | null>(null);
  const [busyKey, setBusyKey] = useState<string>('');
  const [blueprint, setBlueprint] = useState<Record<BlueprintKey, string>>(() => ({ ...EMPTY_BLUEPRINT }));
  const [locked, setLocked] = useState<Record<BlueprintKey, boolean>>(() => ({ ...EMPTY_LOCKED }));

  // Step 4 outlines
  const [chCount, setChCount] = useState<number>(3);
  const [outlinesDone, setOutlinesDone] = useState<boolean>(false);
  const [finalProject, setFinalProject] = useState<NovelProject | null>(null);

  const resetWizard = useCallback(() => {
    sessionRef.current += 1;
    setStep(1);
    setSelectedCard(STARTER_CARDS[0].id);
    setBookTitle('');
    setCustomIdea('');
    setCheatChoice(CHEAT_OPTIONS[0]);
    setScaleChoice(SCALE_OPTIONS[1]);
    setHookChoice(HOOK_OPTIONS[0]);
    setExtraNote('');
    setProjectId(null);
    setBusyKey('');
    setBlueprint({ ...EMPTY_BLUEPRINT });
    setLocked({ ...EMPTY_LOCKED });
    setChCount(3);
    setOutlinesDone(false);
    setFinalProject(null);
  }, []);

  useEffect(() => {
    if (!open) {
      resetWizard();
    }
  }, [open, resetWizard]);

  if (!open) return null;

  const activeCard = STARTER_CARDS.find((c) => c.id === selectedCard) || STARTER_CARDS[0];

  const syncLocks = async (pid: number, lockMap: Record<BlueprintKey, boolean>) => {
    for (const field of GUARD_LOCKABLE_KEYS) {
      if (lockMap[field]) {
        await guardApi.setLock(pid, { target_type: 'asset', field, locked: true });
      }
    }
  };

  const ensureProject = async (): Promise<number> => {
    if (projectId) return projectId;
    const mySession = sessionRef.current;
    const title = bookTitle.trim() || `${activeCard.genre}新书`;
    const initialLogline =
      (blueprint.logline || '').trim() ||
      `${title}：${cheatChoice}，${scaleChoice}，开篇切入「${hookChoice}」。${customIdea.trim()}`.trim();
    const initialWorldBible =
      (blueprint.world_bible || '').trim() ||
      `核心机制：${cheatChoice}\n战力/规则刻度：${scaleChoice}\n负面约束：${activeCard.defaultTaboo}`;
    const created = await api.createProject({
      title,
      genre: activeCard.genre,
      logline: initialLogline,
    });
    await api.updateProject(created.id, {
      world_bible: initialWorldBible,
      character_matrix: blueprint.character_matrix || undefined,
      total_outline: blueprint.total_outline || undefined,
      skip_post_check: true,
    });
    await syncLocks(created.id, locked);
    if (sessionRef.current === mySession) {
      setProjectId(created.id);
      setFinalProject(created);
    }
    return created.id;
  };

  const toggleCardLock = async (key: BlueprintKey) => {
    const nextLocked = !locked[key];
    setLocked((prev) => ({ ...prev, [key]: nextLocked }));
    if (projectId && key !== 'logline') {
      try {
        if (nextLocked) {
          await api.updateProject(projectId, { [key]: blueprint[key], skip_post_check: true });
        }
        await guardApi.setLock(projectId, { target_type: 'asset', field: key, locked: nextLocked });
      } catch (err) {
        setLocked((prev) => ({ ...prev, [key]: !nextLocked }));
        showToast(`同步锁定状态失败：${(err as Error).message}`);
      }
    }
  };

  const buildPromptContext = () =>
    [
      `题材方向：${activeCard.title}（${activeCard.genre}）`,
      `核心脑洞：${customIdea.trim() || activeCard.desc}`,
      `金手指/核心机制：${cheatChoice}`,
      `战力/规则刻度：${scaleChoice}`,
      `开篇核心矛盾与首句钩子：${hookChoice}`,
      `负面约束：${activeCard.defaultTaboo}`,
      extraNote.trim() ? `补充要求：${extraNote.trim()}` : '',
    ]
      .filter(Boolean)
      .join('\n');

  const generateSingleCard = async (key: BlueprintKey, opts?: { keepBusy?: boolean }) => {
    if (locked[key]) return;
    if (!opts?.keepBusy) setBusyKey(key);
    const mySession = sessionRef.current;
    try {
      const pid = await ensureProject();
      const targetMap: Record<BlueprintKey, string> = {
        logline: 'logline',
        world_bible: 'world_bible',
        character_matrix: 'character_matrix',
        total_outline: 'total_outline',
      };
      const curText = (blueprint[key] || '').trim();
      let content = '';
      if (!curText) {
        await streamSSE(
          `/api/projects/${pid}/generate-asset`,
          { asset_type: targetMap[key], extra_instruction: buildPromptContext() },
          (tok) => {
            if (sessionRef.current !== mySession) return;
            content += tok;
            setBlueprint((prev) => ({ ...prev, [key]: content }));
          },
          (full) => {
            if (sessionRef.current !== mySession) return;
            content = full || content;
            setBlueprint((prev) => ({ ...prev, [key]: String(content || '') }));
          }
        );
      } else {
        const res = await api.refineProjectAsset(pid, {
          field: targetMap[key],
          current_content: curText,
          instruction: buildPromptContext(),
        });
        content = res.content ?? '';
        if (sessionRef.current === mySession) {
          setBlueprint((prev) => ({ ...prev, [key]: String(content || '') }));
        }
      }
      invalidateProjectCache(pid);
      if (sessionRef.current === mySession) {
        showToast(`已生成「${BLUEPRINT_META.find((b) => b.key === key)?.label}」`);
      }
    } catch (err) {
      if (sessionRef.current === mySession) {
        showToast(`生成失败：${(err as Error).message}`);
      }
    } finally {
      if (!opts?.keepBusy && sessionRef.current === mySession) setBusyKey('');
    }
  };

  const generateAllUnlocked = async () => {
    setBusyKey('all');
    try {
      await ensureProject();
      for (const item of BLUEPRINT_META) {
        if (locked[item.key]) continue;
        await generateSingleCard(item.key, { keepBusy: true });
      }
      showToast('蓝图卡片已生成完毕，可逐卡微调或锁定');
    } finally {
      setBusyKey('');
    }
  };

  const saveUnlockedBlueprint = async (pid: number, hadProject: boolean) => {
    const updatePayload: Partial<NovelProject> & { skip_post_check?: boolean } = {
      skip_post_check: true,
    };
    let hasFields = false;
    if ((!hadProject || !locked.logline) && blueprint.logline.trim()) {
      updatePayload.logline = blueprint.logline;
      hasFields = true;
    }
    if ((!hadProject || !locked.world_bible) && blueprint.world_bible.trim()) {
      updatePayload.world_bible = blueprint.world_bible;
      hasFields = true;
    }
    if ((!hadProject || !locked.character_matrix) && blueprint.character_matrix.trim()) {
      updatePayload.character_matrix = blueprint.character_matrix;
      hasFields = true;
    }
    if ((!hadProject || !locked.total_outline) && blueprint.total_outline.trim()) {
      updatePayload.total_outline = blueprint.total_outline;
      hasFields = true;
    }
    if (hasFields) {
      await api.updateProject(pid, updatePayload);
    }
  };

  const handleSaveAndBuildOutlines = async () => {
    const mySession = sessionRef.current;
    setBusyKey('outlines');
    try {
      const hadProject = Boolean(projectId);
      const pid = await ensureProject();
      await saveUnlockedBlueprint(pid, hadProject);
      await api.batchChapterOutlines(pid, {
        start_chapter: 1,
        count: chCount,
        auto_create_chapters: true,
        extra_instruction: [
          `请为第 1~${chCount} 章生成紧凑细纲。`,
          '【首句钩子 first_line_hook】：第 1 章首句直接落入正在发生的冲突、动作或反常细节，严禁先铺背景。',
          '【卖点揭示节拍 premise_reveal_beat】：第 1 场戏内通过利益博弈自然亮出核心设定与代价。',
          '【前三章防总结腔】：章末严禁使用“既然这条路走得通/才刚刚开始”等总结收尾，停在行动或悬念上。',
          buildPromptContext(),
        ].join('\n'),
      });
      const fresh = await api.getProject(pid);
      if (sessionRef.current !== mySession) return;
      setFinalProject(fresh);
      setOutlinesDone(true);
      setStep(5);
      showToast(`第 1~${chCount} 章细纲已生成`);
    } catch (err) {
      if (sessionRef.current === mySession) {
        showToast(`细纲生成失败：${(err as Error).message}`);
      }
    } finally {
      if (sessionRef.current === mySession) setBusyKey('');
    }
  };

  const finishAndOpen = async (openChapterOne: boolean) => {
    try {
      const hadProject = Boolean(projectId);
      const pid = await ensureProject();
      if (!outlinesDone) {
        await saveUnlockedBlueprint(pid, hadProject);
      }
      invalidateProjectCache(pid);
      const fresh = !outlinesDone || finalProject?.id !== pid ? await api.getProject(pid) : finalProject;
      onCreated(fresh, openChapterOne);
      resetWizard();
      onClose(null);
    } catch (err) {
      showToast(`进入写作台失败：${(err as Error).message}`);
    }
  };

  const handleClose = () => {
    const createdPid = projectId;
    resetWizard();
    onClose(createdPid);
  };

  const steps = ['灵感卡片', '两轮追问', '蓝图卡片', '前3–5章细纲', '直达写作台'];

  return (
    <div className="fixed inset-0 z-50 flex items-center justify-center bg-slate-950/80 p-4 backdrop-blur-xs">
      <div className="w-full max-w-4xl max-h-[90vh] flex flex-col rounded-2xl border border-slate-800 bg-slate-900 shadow-2xl overflow-hidden">
        {/* Header */}
        <div className="flex items-center justify-between border-b border-slate-800 px-5 py-3.5 shrink-0">
          <div className="flex items-center gap-2">
            <Sparkles className="w-4 h-4 text-amber-400" />
            <h3 className="text-sm font-semibold text-slate-100">5步引导开书向导</h3>
            <span className="text-[11px] text-slate-400">（不影响原有手动设定与高级模式）</span>
          </div>
          <button
            type="button"
            onClick={handleClose}
            aria-label="关闭向导"
            className="rounded-lg p-1 text-slate-400 hover:bg-slate-800 hover:text-slate-100 cursor-pointer"
          >
            <X className="w-4 h-4" />
          </button>
        </div>

        {/* Stepper */}
        <div className="flex items-center gap-2 border-b border-slate-800 bg-slate-950/50 px-5 py-2.5 overflow-x-auto shrink-0">
          {steps.map((label, idx) => {
            const num = idx + 1;
            const active = step === num;
            const done = step > num;
            return (
              <button
                key={label}
                type="button"
                onClick={() => setStep(num)}
                className={`inline-flex items-center gap-1.5 rounded-lg px-2.5 py-1 text-xs whitespace-nowrap transition cursor-pointer ${
                  active
                    ? 'bg-slate-100 text-slate-950 font-semibold'
                    : done
                      ? 'bg-emerald-500/10 text-emerald-400 border border-emerald-500/30'
                      : 'text-slate-400 hover:text-slate-200 hover:bg-slate-800'
                }`}
              >
                <span className="text-[10px]">{done ? '✓' : num}</span>
                <span>{label}</span>
              </button>
            );
          })}
        </div>

        {/* Body */}
        <div className="flex-1 overflow-y-auto p-5 space-y-4">
          {step === 1 && (
            <div className="space-y-4">
              <div className="grid grid-cols-1 sm:grid-cols-2 lg:grid-cols-3 gap-3">
                {STARTER_CARDS.map((card) => {
                  const selected = selectedCard === card.id;
                  return (
                    <button
                      key={card.id}
                      type="button"
                      onClick={() => setSelectedCard(card.id)}
                      className={`text-left rounded-xl border p-3.5 space-y-1.5 transition cursor-pointer ${
                        selected
                          ? 'border-amber-500/60 bg-amber-500/10'
                          : 'border-slate-800 bg-slate-950/60 hover:border-slate-600'
                      }`}
                    >
                      <div className="flex items-center justify-between">
                        <span className="text-xs font-semibold text-slate-100">{card.title}</span>
                        {selected && <Check className="w-3.5 h-3.5 text-amber-400" />}
                      </div>
                      <p className="text-[11px] text-slate-400 leading-relaxed">{card.desc}</p>
                    </button>
                  );
                })}
              </div>
              <div className="grid grid-cols-1 sm:grid-cols-3 gap-3">
                <div>
                  <label className="block text-[11px] text-slate-400 mb-1">暂定书名（可选）</label>
                  <input
                    value={bookTitle}
                    onChange={(e) => setBookTitle(e.target.value)}
                    placeholder="如：青衫试刀录"
                    className="w-full rounded-lg border border-slate-800 bg-slate-950 px-3 py-2 text-xs text-slate-100 placeholder:text-slate-500 focus:border-slate-600 outline-none"
                  />
                </div>
                <div className="sm:col-span-2">
                  <label className="block text-[11px] text-slate-400 mb-1">自由补充一句话脑洞（可选）</label>
                  <input
                    value={customIdea}
                    onChange={(e) => setCustomIdea(e.target.value)}
                    placeholder="哪怕只有半句灵感也可以，下一步会帮你收束成清晰方案"
                    className="w-full rounded-lg border border-slate-800 bg-slate-950 px-3 py-2 text-xs text-slate-100 placeholder:text-slate-500 focus:border-slate-600 outline-none"
                  />
                </div>
              </div>
            </div>
          )}

          {step === 2 && (
            <div className="space-y-4">
              {[
                { label: '第 1 问 · 金手指 / 核心机制', items: CHEAT_OPTIONS, value: cheatChoice, setValue: setCheatChoice },
                { label: '第 2 问 · 战力 / 规则刻度', items: SCALE_OPTIONS, value: scaleChoice, setValue: setScaleChoice },
                { label: '第 3 问 · 开篇核心矛盾与首句钩子', items: HOOK_OPTIONS, value: hookChoice, setValue: setHookChoice },
              ].map((group) => (
                <div key={group.label} className="space-y-2">
                  <div className="text-xs font-medium text-slate-200">{group.label}</div>
                  <div className="flex flex-wrap gap-2">
                    {group.items.map((opt) => {
                      const active = group.value === opt;
                      return (
                        <button
                          key={opt}
                          type="button"
                          onClick={() => group.setValue(opt)}
                          className={`rounded-full border px-3 py-1.5 text-xs transition cursor-pointer ${
                            active
                              ? 'border-slate-200 bg-slate-100 text-slate-950 font-medium'
                              : 'border-slate-800 bg-slate-950 text-slate-300 hover:border-slate-600'
                          }`}
                        >
                          {opt}
                        </button>
                      );
                    })}
                  </div>
                </div>
              ))}
              <div>
                <label className="block text-[11px] text-slate-400 mb-1">其他自定义限制或偏好（可选）</label>
                <input
                  value={extraNote}
                  onChange={(e) => setExtraNote(e.target.value)}
                  placeholder="如：节奏偏稳、反派讲利益逻辑、严禁系统流提示音"
                  className="w-full rounded-lg border border-slate-800 bg-slate-950 px-3 py-2 text-xs text-slate-100 placeholder:text-slate-500 focus:border-slate-600 outline-none"
                />
              </div>
            </div>
          )}

          {step === 3 && (
            <div className="space-y-3">
              <div className="flex items-center justify-between">
                <p className="text-xs text-slate-400">可一键生成全部未锁定蓝图卡片，也可逐卡手改、重绘或锁定保护。</p>
                <button
                  type="button"
                  disabled={Boolean(busyKey)}
                  onClick={generateAllUnlocked}
                  className="inline-flex items-center gap-1.5 rounded-lg bg-slate-100 px-3 py-1.5 text-xs font-medium text-slate-950 hover:opacity-90 disabled:opacity-50 cursor-pointer"
                >
                  {busyKey === 'all' ? <Loader2 className="w-3.5 h-3.5 animate-spin" /> : <Sparkles className="w-3.5 h-3.5" />}
                  一键生成蓝图
                </button>
              </div>
              <div className="grid grid-cols-1 md:grid-cols-2 gap-3">
                {BLUEPRINT_META.map((item) => {
                  const isLocked = locked[item.key];
                  const isBusy = busyKey === item.key;
                  return (
                    <div key={item.key} className="rounded-xl border border-slate-800 bg-slate-950/60 p-3 space-y-2">
                      <div className="flex items-center justify-between gap-2">
                        <div>
                          <div className="text-xs font-semibold text-slate-100">{item.label}</div>
                          <div className="text-[10px] text-slate-500">{item.hint}</div>
                        </div>
                        <div className="flex items-center gap-1">
                          <button
                            type="button"
                            onClick={() => void toggleCardLock(item.key)}
                            title={isLocked ? '点击解锁' : '锁定此卡片防止覆盖'}
                            className={`rounded-md border p-1 cursor-pointer ${
                              isLocked
                                ? 'border-amber-500/40 bg-amber-500/10 text-amber-400'
                                : 'border-slate-800 text-slate-400 hover:text-slate-100'
                            }`}
                          >
                            {isLocked ? <Lock className="w-3.5 h-3.5" /> : <Unlock className="w-3.5 h-3.5" />}
                          </button>
                          <button
                            type="button"
                            disabled={isLocked || Boolean(busyKey)}
                            onClick={() => generateSingleCard(item.key)}
                            title="重新生成此卡片"
                            className="rounded-md border border-slate-800 p-1 text-slate-400 hover:text-slate-100 disabled:opacity-40 cursor-pointer"
                          >
                            {isBusy ? <Loader2 className="w-3.5 h-3.5 animate-spin" /> : <RefreshCw className="w-3.5 h-3.5" />}
                          </button>
                        </div>
                      </div>
                      <textarea
                        rows={4}
                        readOnly={isLocked}
                        value={blueprint[item.key]}
                        onChange={(e) => setBlueprint((prev) => ({ ...prev, [item.key]: e.target.value }))}
                        placeholder="点击右上角刷新按钮生成，或直接在这里手写"
                        className={`w-full rounded-lg border border-slate-800 px-2.5 py-2 text-xs text-slate-200 placeholder:text-slate-500 focus:border-slate-600 outline-none resize-y ${
                          isLocked ? 'bg-slate-900/70 opacity-80' : 'bg-slate-900'
                        }`}
                      />
                    </div>
                  );
                })}
              </div>
            </div>
          )}

          {step === 4 && (
            <div className="space-y-4">
              <div className="rounded-xl border border-slate-800 bg-slate-950/60 p-4 space-y-3">
                <div className="text-xs font-semibold text-slate-100">衔接第一卷与黄金开篇细纲</div>
                <p className="text-xs text-slate-400 leading-relaxed">
                  生成时将显式锚定 <span className="text-slate-200 font-medium">首句钩子（first_line_hook）</span> 与{' '}
                  <span className="text-slate-200 font-medium">卖点揭示节拍（premise_reveal_beat）</span>，并避开前三章章末总结腔收尾。
                </p>
                <div className="flex items-center gap-2">
                  {[3, 4, 5].map((n) => (
                    <button
                      key={n}
                      type="button"
                      onClick={() => setChCount(n)}
                      className={`rounded-lg border px-3 py-1.5 text-xs cursor-pointer ${
                        chCount === n
                          ? 'border-slate-200 bg-slate-100 text-slate-950 font-medium'
                          : 'border-slate-800 bg-slate-900 text-slate-300 hover:border-slate-600'
                      }`}
                    >
                      前 {n} 章细纲
                    </button>
                  ))}
                </div>
                <button
                  type="button"
                  disabled={Boolean(busyKey)}
                  onClick={handleSaveAndBuildOutlines}
                  className="inline-flex items-center gap-1.5 rounded-lg bg-slate-100 px-4 py-2 text-xs font-medium text-slate-950 hover:opacity-90 disabled:opacity-50 cursor-pointer"
                >
                  {busyKey === 'outlines' ? <Loader2 className="w-3.5 h-3.5 animate-spin" /> : <BookOpenCheck className="w-3.5 h-3.5" />}
                  生成第 1~{chCount} 章细纲并进入下一步
                </button>
              </div>
            </div>
          )}

          {step === 5 && (
            <div className="rounded-xl border border-emerald-500/30 bg-emerald-500/5 p-5 space-y-3 text-center">
              <div className="text-sm font-semibold text-slate-100">
                {outlinesDone ? '新书蓝图与黄金开篇细纲已就绪' : '已准备就绪，可先进入资产库或写作台'}
              </div>
              <p className="text-xs text-slate-400">
                进入写作台第一章后，细纲会自动钉在编辑区旁；你也可以随时回到项目资产库精修全部设定。
              </p>
              <div className="flex flex-wrap items-center justify-center gap-3 pt-2">
                <button
                  type="button"
                  onClick={() => finishAndOpen(true)}
                  className="inline-flex items-center gap-1.5 rounded-lg bg-slate-100 px-4 py-2 text-xs font-medium text-slate-950 hover:opacity-90 cursor-pointer"
                >
                  <PenTool className="w-3.5 h-3.5" />
                  直达写作台第一章
                </button>
                <button
                  type="button"
                  onClick={() => finishAndOpen(false)}
                  className="inline-flex items-center gap-1.5 rounded-lg border border-slate-700 bg-slate-950 px-4 py-2 text-xs text-slate-200 hover:border-slate-500 cursor-pointer"
                >
                  先留在项目资产库
                </button>
              </div>
            </div>
          )}
        </div>

        {/* Footer */}
        <div className="flex items-center justify-between border-t border-slate-800 px-5 py-3 shrink-0">
          <button
            type="button"
            disabled={step <= 1}
            onClick={() => setStep((s) => Math.max(1, s - 1))}
            className="inline-flex items-center gap-1 rounded-lg border border-slate-800 bg-slate-950 px-3 py-1.5 text-xs text-slate-300 hover:border-slate-600 disabled:opacity-40 cursor-pointer"
          >
            <ArrowLeft className="w-3.5 h-3.5" />
            上一步
          </button>
          <span className="text-[11px] text-slate-500">第 {step} / 5 步</span>
          {step < 5 ? (
            <button
              type="button"
              onClick={() => setStep((s) => Math.min(5, s + 1))}
              className="inline-flex items-center gap-1 rounded-lg bg-slate-100 px-3 py-1.5 text-xs font-medium text-slate-950 hover:opacity-90 cursor-pointer"
            >
              下一步
              <ArrowRight className="w-3.5 h-3.5" />
            </button>
          ) : (
            <button
              type="button"
              onClick={() => finishAndOpen(true)}
              className="inline-flex items-center gap-1 rounded-lg bg-slate-100 px-3 py-1.5 text-xs font-medium text-slate-950 hover:opacity-90 cursor-pointer"
            >
              完成开书
            </button>
          )}
        </div>
      </div>
    </div>
  );
}
