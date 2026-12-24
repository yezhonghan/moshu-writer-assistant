import { useEffect, useMemo, useRef, useState } from 'react';
import {
  BookmarkPlus,
  Check,
  Copy,
  Loader2,
  Redo2,
  Replace,
  Search,
  Sparkles,
  Undo2,
  X,
} from 'lucide-react';
import { v4Api } from '../api';
import type { ComplianceReport, DeAiReport, LorebookEntity } from '../types';

interface Props {
  editorRef: React.RefObject<HTMLTextAreaElement | null>;
  projectId: number | null;
  chapterId: number | null;
  chapterTitle: string;
  onChangeTitle: (next: string) => void;
  value: string;
  onChange: (next: string) => void;
  chapterOutline: string;
  styleScene: string;
  editorFont: 'serif' | 'sans';
  editorFontSize: number;
  editorMaxWidth: number; // px, 0 means full width (100%)
  onChangeEditorMaxWidth?: (next: number) => void;
  generating: boolean;
  entities: LorebookEntity[];
  deAiReport: DeAiReport | null;
  complianceReport: ComplianceReport | null;
  onSelectChange: () => void;
  onSaveShortcut: () => void;
  onToggleSlash: () => void;
  onGenerateShortcut: () => void;
  onProjectReplaced?: () => void;
  onShowToast: (msg: string) => void;
}

const MAX_HISTORY = 60;

export function NovelIdeEditor({
  editorRef,
  projectId,
  chapterId,
  chapterTitle,
  onChangeTitle,
  value,
  onChange,
  chapterOutline,
  styleScene,
  editorFont,
  editorFontSize,
  editorMaxWidth,
  onChangeEditorMaxWidth,
  generating,
  entities,
  deAiReport,
  complianceReport,
  onSelectChange,
  onSaveShortcut,
  onToggleSlash,
  onGenerateShortcut,
  onProjectReplaced,
  onShowToast,
}: Props) {
  // Multi-step Undo/Redo stack that survives AI rewrites, surgical patches & formatting
  const [undoStack, setUndoStack] = useState<string[]>([]);
  const [redoStack, setRedoStack] = useState<string[]>([]);
  const lastCommittedRef = useRef<string>(value);
  const lastCommitTimeRef = useRef<number>(0);
  const lastChapterIdRef = useRef<number | null>(chapterId);

  // Find & Replace (Chapter + Full-Book)
  const [findOpen, setFindOpen] = useState(false);
  const [findQuery, setFindQuery] = useState('');
  const [replaceQuery, setReplaceQuery] = useState('');
  const [syncEntitiesOnReplace, setSyncEntitiesOnReplace] = useState(true);
  const [replacingAllBook, setReplacingAllBook] = useState(false);

  // Copilot Ghost Text
  const [ghostText, setGhostText] = useState('');
  const [ghostLoading, setGhostLoading] = useState(false);

  // Inline Entity Inspector & Highlight Backdrop
  const [showHighlights, setShowHighlights] = useState(true);
  const [inspectedEntity, setInspectedEntity] = useState<LorebookEntity | null>(null);
  const [pinningExemplar, setPinningExemplar] = useState(false);
  const [copiedPlatform, setCopiedPlatform] = useState<string | null>(null);

  const backdropRef = useRef<HTMLDivElement | null>(null);
  const sheetRef = useRef<HTMLDivElement | null>(null);

  const startDragSheetWidth = (side: 'left' | 'right', e: React.MouseEvent) => {
    if (!onChangeEditorMaxWidth || !sheetRef.current) return;
    e.preventDefault();
    const startX = e.clientX;
    const startW = sheetRef.current.getBoundingClientRect().width;
    const parentW = sheetRef.current.parentElement?.getBoundingClientRect().width ?? window.innerWidth;
    document.body.style.cursor = 'col-resize';
    document.body.style.userSelect = 'none';
    const onMove = (ev: MouseEvent) => {
      const delta = (ev.clientX - startX) * (side === 'right' ? 2 : -2);
      const raw = Math.round(startW + delta);
      if (raw >= parentW - 24) {
        onChangeEditorMaxWidth(0);
      } else {
        onChangeEditorMaxWidth(Math.max(520, Math.min(Math.max(1600, parentW), raw)));
      }
    };
    const onUp = () => {
      document.body.style.cursor = '';
      document.body.style.userSelect = '';
      window.removeEventListener('mousemove', onMove);
      window.removeEventListener('mouseup', onUp);
    };
    window.addEventListener('mousemove', onMove);
    window.addEventListener('mouseup', onUp);
  };

  // Reset history cleanly on chapter switch
  useEffect(() => {
    if (lastChapterIdRef.current !== chapterId) {
      lastChapterIdRef.current = chapterId;
      setUndoStack([]);
      setRedoStack([]);
      lastCommittedRef.current = value;
      setGhostText('');
      setInspectedEntity(null);
    }
  }, [chapterId, value]);

  // Capture external mutations (AI generate, surgical diff patch, format) into undo stack
  useEffect(() => {
    if (generating) return;
    if (value !== lastCommittedRef.current) {
      const prev = lastCommittedRef.current;
      const now = Date.now();
      const delta = Math.abs(value.length - prev.length);
      if (delta > 15 || now - lastCommitTimeRef.current > 1200) {
        setUndoStack((s) => [...s.slice(-(MAX_HISTORY - 1)), prev]);
        setRedoStack([]);
        lastCommitTimeRef.current = now;
      }
      lastCommittedRef.current = value;
    }
  }, [value, generating]);

  const commitChange = (next: string, forceSnapshot = false) => {
    const now = Date.now();
    if (forceSnapshot || now - lastCommitTimeRef.current > 900 || Math.abs(next.length - value.length) > 12) {
      setUndoStack((s) => [...s.slice(-(MAX_HISTORY - 1)), value]);
      setRedoStack([]);
      lastCommitTimeRef.current = now;
    }
    lastCommittedRef.current = next;
    if (ghostText) setGhostText('');
    onChange(next);
  };

  const handleUndo = () => {
    if (undoStack.length === 0) return;
    const prev = undoStack[undoStack.length - 1];
    setUndoStack((s) => s.slice(0, -1));
    setRedoStack((r) => [...r.slice(-(MAX_HISTORY - 1)), value]);
    lastCommittedRef.current = prev;
    onChange(prev);
  };

  const handleRedo = () => {
    if (redoStack.length === 0) return;
    const next = redoStack[redoStack.length - 1];
    setRedoStack((r) => r.slice(0, -1));
    setUndoStack((s) => [...s.slice(-(MAX_HISTORY - 1)), value]);
    lastCommittedRef.current = next;
    onChange(next);
  };

  // Detect Lorebook entities mentioned in current manuscript for 1-click inline hover/click inspection
  const mentionedEntities = useMemo(() => {
    if (!value || entities.length === 0) return [];
    const matched: LorebookEntity[] = [];
    for (const ent of entities) {
      if (ent.name && ent.name.length >= 2 && value.includes(ent.name)) {
        matched.push(ent);
      }
      if (matched.length >= 12) break;
    }
    return matched;
  }, [value, entities]);

  // Build synchronized highlight tokens for De-AI, Compliance, Find query & Entity mentions
  const highlightTokens = useMemo(() => {
    const map = new Map<string, 'ai' | 'compliance' | 'find' | 'entity'>();
    if (findOpen && findQuery.trim().length >= 1) {
      map.set(findQuery.trim(), 'find');
    }
    if (complianceReport && !complianceReport.passed) {
      for (const h of complianceReport.hits) {
        if (h.match) map.set(h.match, 'compliance');
      }
    }
    if (deAiReport) {
      for (const h of deAiReport.blacklist_hits || []) {
        if (h.match && !map.has(h.match)) map.set(h.match, 'ai');
      }
      for (const ph of deAiReport.psych_tell_hits || []) {
        if (ph.match && !map.has(ph.match)) map.set(ph.match, 'ai');
      }
    }
    for (const ent of mentionedEntities) {
      if (ent.name && !map.has(ent.name)) map.set(ent.name, 'entity');
    }
    return map;
  }, [findOpen, findQuery, complianceReport, deAiReport, mentionedEntities]);

  const highlightedNodes = useMemo(() => {
    if (!showHighlights || highlightTokens.size === 0 || value.length > 24000) return null;
    const escaped = Array.from(highlightTokens.keys())
      .sort((a, b) => b.length - a.length)
      .slice(0, 40)
      .map((k) => k.replace(/[.*+?^${}()|[\]\\]/g, '\\$&'));
    if (escaped.length === 0) return null;
    const re = new RegExp(`(${escaped.join('|')})`, 'g');
    const parts = value.split(re);
    return parts.map((part, idx) => {
      const kind = highlightTokens.get(part);
      if (!kind) return <span key={idx}>{part}</span>;
      const cls =
        kind === 'find'
          ? 'bg-amber-400/35 text-transparent rounded-xs'
          : kind === 'compliance'
            ? 'bg-rose-500/25 underline decoration-rose-500 decoration-wavy text-transparent rounded-xs'
            : kind === 'ai'
              ? 'bg-amber-500/20 underline decoration-amber-500 decoration-wavy text-transparent rounded-xs'
              : 'underline decoration-slate-400 decoration-dotted text-transparent';
      return (
        <mark key={idx} className={cls}>
          {part}
        </mark>
      );
    });
  }, [showHighlights, highlightTokens, value]);

  const chapterFindMatches = useMemo(() => {
    if (!findQuery) return 0;
    return value.split(findQuery).length - 1;
  }, [value, findQuery]);

  const handleReplaceInChapter = () => {
    if (!findQuery || findQuery === replaceQuery) return;
    if (chapterFindMatches === 0) {
      onShowToast('本章未找到匹配内容');
      return;
    }
    commitChange(value.split(findQuery).join(replaceQuery), true);
    onShowToast(`已在本章替换 ${chapterFindMatches} 处`);
  };

  const handleReplaceFullBook = async () => {
    if (!projectId || !findQuery || findQuery === replaceQuery) return;
    const ok = window.confirm(
      `确定在全书所有章节与设定中将「${findQuery}」替换为「${replaceQuery}」吗？（系统会自动保留替换前版本快照）`
    );
    if (!ok) return;
    setReplacingAllBook(true);
    try {
      const res = await v4Api.findReplaceProject(projectId, {
        find_text: findQuery,
        replace_text: replaceQuery,
        include_assets: true,
        sync_entities: syncEntitiesOnReplace,
      });
      if (value.includes(findQuery)) {
        commitChange(value.split(findQuery).join(replaceQuery), true);
      }
      onProjectReplaced?.();
      onShowToast(
        `全书替换完成：更新 ${res.chapters_updated} 章、${res.entities_updated} 个实体，共替换 ${res.occurrences_replaced} 处`
      );
    } catch (err) {
      onShowToast(`全书替换失败：${(err as Error).message}`);
    } finally {
      setReplacingAllBook(false);
    }
  };

  const handleTriggerGhost = async () => {
    if (ghostLoading || generating) return;
    const el = editorRef.current;
    const pos = el ? el.selectionStart : value.length;
    const preceding = value.slice(0, pos);
    if (preceding.trim().length < 15) {
      onShowToast('请先写至少 15 字再触发灰字续写 (Alt+Space)');
      return;
    }
    setGhostLoading(true);
    try {
      const res = await v4Api.ghostComplete({
        project_id: projectId,
        chapter_id: chapterId,
        preceding_text: preceding,
        chapter_outline: chapterOutline,
        style_scene: styleScene,
      });
      if (res.suggestion) {
        setGhostText(res.suggestion);
      } else {
        onShowToast('暂无续写建议');
      }
    } catch (err) {
      onShowToast(`灰字续写失败：${(err as Error).message}`);
    } finally {
      setGhostLoading(false);
    }
  };

  const acceptGhostText = () => {
    if (!ghostText) return;
    const el = editorRef.current;
    const pos = el ? el.selectionStart : value.length;
    const next = value.slice(0, pos) + ghostText + value.slice(pos);
    const nextCursor = pos + ghostText.length;
    commitChange(next, true);
    setGhostText('');
    requestAnimationFrame(() => {
      if (editorRef.current) {
        editorRef.current.focus();
        editorRef.current.setSelectionRange(nextCursor, nextCursor);
      }
    });
  };

  const handlePinSelectionAsExemplar = async () => {
    if (!projectId) {
      onShowToast('请先选择所属小说项目');
      return;
    }
    const el = editorRef.current;
    const selected = el ? value.slice(el.selectionStart, el.selectionEnd).trim() : '';
    if (selected.length < 20) {
      onShowToast('请先在正文划选至少 20 字的满意片段，再存入个人文风标本库');
      return;
    }
    setPinningExemplar(true);
    try {
      await v4Api.createAuthorExemplar(projectId, {
        scene_type: styleScene === 'auto' ? 'global' : styleScene,
        label: chapterTitle || '手写高光',
        excerpt: selected,
      });
      onShowToast('已存入「个人高光文风标本库」，后续写书将自动作为最高优先级范本注入！');
    } catch (err) {
      onShowToast(`存入失败：${(err as Error).message}`);
    } finally {
      setPinningExemplar(false);
    }
  };

  const handlePlatformCopy = async (platform: 'qidian' | 'fanqie') => {
    if (!value.trim()) return;
    try {
      const res = await v4Api.platformFormat(value, platform);
      await navigator.clipboard.writeText(res.formatted_text);
      setCopiedPlatform(platform);
      setTimeout(() => setCopiedPlatform(null), 2000);
      onShowToast(
        `已按${platform === 'fanqie' ? '番茄短段' : '起点标准'}清洗排版并复制（${res.char_count} 字 / ${res.paragraph_count} 段）`
      );
    } catch (err) {
      onShowToast(`排版复制失败：${(err as Error).message}`);
    }
  };

  const fontCls = editorFont === 'serif' ? 'nf-manuscript-serif' : 'nf-manuscript-sans';

  return (
    <div className="flex-1 flex flex-col overflow-hidden">
      {/* Minimalist Editorial Sub-Toolbar */}
      <div className="border-b border-slate-800/70 bg-slate-950/60 px-4 py-1.5 flex flex-wrap items-center justify-between gap-2 shrink-0 text-[11px]">
        <div className="flex items-center gap-1.5 flex-wrap">
          <button
            type="button"
            onClick={handleUndo}
            disabled={undoStack.length === 0}
            data-tip={"撤销 (Ctrl+Z)\n支持跨 AI 改写、导演精修补丁与排版操作的 60 步撤销。"}
            className="inline-flex items-center gap-1 rounded-md border border-slate-800 bg-slate-900 px-2 py-0.5 text-slate-300 hover:border-slate-700 hover:text-slate-100 disabled:opacity-35 cursor-pointer"
          >
            <Undo2 className="w-3 h-3" />
            <span>撤销({undoStack.length})</span>
          </button>
          <button
            type="button"
            onClick={handleRedo}
            disabled={redoStack.length === 0}
            data-tip={"重做 (Ctrl+Y)\n恢复刚撤销的正文修改。"}
            className="inline-flex items-center gap-1 rounded-md border border-slate-800 bg-slate-900 px-2 py-0.5 text-slate-300 hover:border-slate-700 hover:text-slate-100 disabled:opacity-35 cursor-pointer"
          >
            <Redo2 className="w-3 h-3" />
          </button>
          <button
            type="button"
            onClick={() => setFindOpen((v) => !v)}
            data-tip={"查找替换 (Ctrl+F / Ctrl+H)\n支持本章替换或全书一键改名（同步改设定集与图谱实体，自动留快照）。"}
            className={`inline-flex items-center gap-1 rounded-md border px-2 py-0.5 transition cursor-pointer ${
              findOpen
                ? 'border-slate-100 bg-slate-100 text-slate-950 font-medium'
                : 'border-slate-800 bg-slate-900 text-slate-300 hover:border-slate-700 hover:text-slate-100'
            }`}
          >
            <Search className="w-3 h-3" />
            <span>查找替换</span>
          </button>
          <button
            type="button"
            onClick={handleTriggerGhost}
            disabled={ghostLoading || generating}
            data-tip={"灰字续写 (Alt+Space)\n用法：光标停在想续写处点击或按 Alt+Space，极速生成 1~2 句衔接建议；按 Tab 采纳，Esc 忽略。"}
            className="inline-flex items-center gap-1 rounded-md border border-slate-800 bg-slate-900 px-2 py-0.5 text-slate-300 hover:border-slate-700 hover:text-slate-100 disabled:opacity-45 cursor-pointer"
          >
            {ghostLoading ? <Loader2 className="w-3 h-3 animate-spin" /> : <Sparkles className="w-3 h-3 opacity-80" />}
            <span>灰字续写</span>
          </button>
          <button
            type="button"
            onClick={handlePinSelectionAsExemplar}
            disabled={pinningExemplar || !projectId}
            data-tip={"收藏个人文风标本\n用法：先在正文划选至少 20 字自己最满意的段落，点击收藏；后续 AI 生成会优先模仿你的真实笔法。"}
            className="inline-flex items-center gap-1 rounded-md border border-slate-800 bg-slate-900 px-2 py-0.5 text-slate-300 hover:border-slate-700 hover:text-slate-100 disabled:opacity-40 cursor-pointer"
          >
            <BookmarkPlus className="w-3 h-3 opacity-80" />
            <span>收藏标本</span>
          </button>
        </div>

        <div className="flex items-center gap-1.5 flex-wrap">
          <label
            data-tip={"行内标错高亮\n开启后在正文内标出：查找命中(黄底)、AI套壳词/心理直述(黄波浪)、违禁/毒点词(红波浪)与已建档设定词(点划线)。"}
            className="inline-flex items-center gap-1 text-[10px] text-slate-400 cursor-pointer select-none mr-1"
          >
            <input
              type="checkbox"
              checked={showHighlights}
              onChange={(e) => setShowHighlights(e.target.checked)}
              className="accent-slate-500"
            />
            <span>行内标错高亮</span>
          </label>
          <button
            type="button"
            onClick={() => void handlePlatformCopy('qidian')}
            className="inline-flex items-center gap-1 rounded-md border border-slate-800 bg-slate-900 px-2 py-0.5 text-[10px] text-slate-300 hover:border-slate-700 hover:text-slate-100 cursor-pointer"
            data-tip={"起点复制\n按起点作家后台规范自动清理多余空行与段首空格后复制全文，直接粘贴发章。"}
          >
            {copiedPlatform === 'qidian' ? <Check className="w-3 h-3 text-emerald-500" /> : <Copy className="w-3 h-3 opacity-75" />}
            起点复制
          </button>
          <button
            type="button"
            onClick={() => void handlePlatformCopy('fanqie')}
            className="inline-flex items-center gap-1 rounded-md border border-slate-800 bg-slate-900 px-2 py-0.5 text-[10px] text-slate-300 hover:border-slate-700 hover:text-slate-100 cursor-pointer"
            data-tip={"番茄复制\n按番茄手机端短段阅读规范清洗拆段并复制全文，适合直接粘贴投稿。"}
          >
            {copiedPlatform === 'fanqie' ? <Check className="w-3 h-3 text-emerald-500" /> : <Copy className="w-3 h-3 opacity-75" />}
            番茄复制
          </button>
        </div>
      </div>

      {/* Find & Full-Book Replace Bar */}
      {findOpen && (
        <div className="border-b border-slate-800 bg-slate-900 px-4 py-2 flex flex-wrap items-center gap-2 shrink-0 text-xs">
          <input
            autoFocus
            type="text"
            value={findQuery}
            onChange={(e) => setFindQuery(e.target.value)}
            placeholder="查找关键词 / 旧人名..."
            className="w-40 rounded-lg border border-slate-800 bg-slate-950 px-2.5 py-1 text-xs text-slate-100"
          />
          <Replace className="w-3.5 h-3.5 text-slate-500" />
          <input
            type="text"
            value={replaceQuery}
            onChange={(e) => setReplaceQuery(e.target.value)}
            placeholder="替换为..."
            className="w-40 rounded-lg border border-slate-800 bg-slate-950 px-2.5 py-1 text-xs text-slate-100"
          />
          <span className="text-[11px] text-slate-400 tabular-nums">本章命中 {chapterFindMatches} 处</span>
          <button
            type="button"
            onClick={handleReplaceInChapter}
            disabled={!findQuery}
            className="rounded-md border border-slate-700 bg-slate-950 px-2.5 py-1 text-[11px] text-slate-200 hover:bg-slate-800 disabled:opacity-40 cursor-pointer"
          >
            替换本章
          </button>
          {projectId && (
            <>
              <button
                type="button"
                onClick={handleReplaceFullBook}
                disabled={!findQuery || replacingAllBook}
                className="rounded-md bg-slate-100 px-2.5 py-1 text-[11px] font-semibold text-slate-950 hover:opacity-90 disabled:opacity-40 cursor-pointer"
              >
                {replacingAllBook ? '替换中...' : '全书替换（含设定）'}
              </button>
              <label className="inline-flex items-center gap-1 text-[11px] text-slate-400 cursor-pointer">
                <input
                  type="checkbox"
                  checked={syncEntitiesOnReplace}
                  onChange={(e) => setSyncEntitiesOnReplace(e.target.checked)}
                  className="accent-slate-500"
                />
                同步改实体/图谱名
              </label>
            </>
          )}
          <button
            type="button"
            onClick={() => setFindOpen(false)}
            className="ml-auto text-slate-400 hover:text-slate-100 cursor-pointer"
          >
            <X className="w-3.5 h-3.5" />
          </button>
        </div>
      )}

      {/* Copilot Ghost Text Bar */}
      {ghostText && (
        <div className="border-b border-slate-800 bg-slate-900 px-4 py-2 flex items-center justify-between gap-3 shrink-0 text-xs">
          <div className="min-w-0 flex-1 text-slate-200 leading-relaxed">
            <span className="font-semibold text-slate-100 mr-1.5">[灰字续写建议]</span>
            <span className="text-slate-300">{ghostText}</span>
          </div>
          <div className="flex items-center gap-1.5 shrink-0">
            <button
              type="button"
              onClick={acceptGhostText}
              className="rounded-md bg-slate-100 px-2.5 py-1 text-[11px] font-semibold text-slate-950 hover:opacity-90 cursor-pointer"
            >
              Tab 采纳
            </button>
            <button
              type="button"
              onClick={() => setGhostText('')}
              className="rounded-md border border-slate-800 bg-slate-950 px-2 py-1 text-[11px] text-slate-300 hover:text-slate-100 cursor-pointer"
            >
              Esc 忽略
            </button>
          </div>
        </div>
      )}

      {/* Active Lorebook Entity Quick Inspector Strip */}
      {mentionedEntities.length > 0 && (
        <div className="border-b border-slate-800/60 bg-slate-950/70 px-4 py-1.5 flex flex-wrap items-center gap-1.5 shrink-0 text-[11px]">
          <span className="text-slate-500">本章提及设定（点击速查）：</span>
          {mentionedEntities.map((ent) => (
            <button
              key={ent.id}
              type="button"
              onClick={() => setInspectedEntity((prev) => (prev?.id === ent.id ? null : ent))}
              className={`rounded-md border px-2 py-0.5 text-[10px] transition cursor-pointer ${
                inspectedEntity?.id === ent.id
                  ? 'border-slate-100 bg-slate-100 text-slate-950 font-semibold'
                  : 'border-slate-800 bg-slate-900 text-slate-300 hover:border-slate-700 hover:text-slate-100'
              }`}
            >
              {ent.name} · {ent.status}
            </button>
          ))}
        </div>
      )}

      {inspectedEntity && (
        <div className="border-b border-slate-800 bg-slate-900 px-4 py-2 text-xs flex items-start justify-between gap-3 shrink-0">
          <div className="space-y-0.5 min-w-0">
            <div className="flex items-center gap-2 flex-wrap">
              <span className="rounded border border-slate-800 bg-slate-950 px-1.5 py-0.5 text-[10px] text-slate-300">
                {inspectedEntity.category}
              </span>
              <span className="font-semibold text-slate-100">{inspectedEntity.name}</span>
              <span className="text-[11px] text-emerald-500">当前状态：{inspectedEntity.status}</span>
              {inspectedEntity.aliases && (
                <span className="text-[11px] text-slate-400">别名：{inspectedEntity.aliases}</span>
              )}
            </div>
            <p className="text-slate-300 leading-relaxed">{inspectedEntity.description || '（暂无设定描述）'}</p>
          </div>
          <button
            type="button"
            onClick={() => setInspectedEntity(null)}
            className="text-slate-400 hover:text-slate-100 cursor-pointer shrink-0"
          >
            <X className="w-3.5 h-3.5" />
          </button>
        </div>
      )}

      {/* Centered Editorial Manuscript Sheet with Single-Scroll Synchronized Inline Highlight Layer */}
      <div className="flex-1 overflow-y-auto">
        <div
          ref={sheetRef}
          style={editorMaxWidth > 0 ? { maxWidth: `${editorMaxWidth}px` } : undefined}
          className="relative mx-auto w-full px-6 sm:px-10 pt-7 pb-24 min-h-full flex flex-col"
        >
          {/* Subtle edge drag handles for resizing manuscript column width directly */}
          {onChangeEditorMaxWidth && (
            <>
              <div
                onMouseDown={(e) => startDragSheetWidth('left', e)}
                onDoubleClick={() => onChangeEditorMaxWidth(0)}
                data-tip={"拖拽调整稿纸正文宽度（自动保存）\n双击切换为铺满可用宽度。"}
                className="hidden md:block absolute left-1 top-6 bottom-6 w-2 cursor-col-resize rounded-full hover:bg-slate-600/30 transition-colors z-20"
              />
              <div
                onMouseDown={(e) => startDragSheetWidth('right', e)}
                onDoubleClick={() => onChangeEditorMaxWidth(0)}
                data-tip={"拖拽调整稿纸正文宽度（自动保存）\n双击切换为铺满可用宽度。"}
                className="hidden md:block absolute right-1 top-6 bottom-6 w-2 cursor-col-resize rounded-full hover:bg-slate-600/30 transition-colors z-20"
              />
            </>
          )}

          <input
            type="text"
            value={chapterTitle}
            onChange={(e) => onChangeTitle(e.target.value)}
            placeholder="输入章节标题（如：第1章 边陲武馆）..."
            className={`w-full bg-transparent border-b border-slate-800/80 pb-3 mb-5 text-xl sm:text-2xl font-bold tracking-tight text-slate-100 placeholder:text-slate-600 focus:outline-none ${fontCls}`}
          />

          {/* Single-scroll CSS Grid auto-grow stack: mirror and textarea share identical box width,
              zero inner scrollbar, and pixel-identical typography so highlights never drift on scroll. */}
          <div className="grid flex-1 min-h-[64vh] relative">
            <div
              ref={backdropRef}
              aria-hidden="true"
              style={{
                fontSize: `${editorFontSize}px`,
                lineHeight: 1.95,
                letterSpacing: 'normal',
                fontVariantLigatures: 'none',
                tabSize: 4,
              }}
              className={`col-start-1 row-start-1 pointer-events-none select-none m-0 p-0 border-0 whitespace-pre-wrap break-words text-transparent ${fontCls}`}
            >
              {highlightedNodes ? highlightedNodes : value}
              {'\n\u200b'}
            </div>
            <textarea
              ref={editorRef}
              value={value}
              onChange={(e) => commitChange(e.target.value)}
              onMouseUp={onSelectChange}
              onKeyUp={onSelectChange}
              onKeyDown={(e) => {
                if (ghostText && e.key === 'Tab') {
                  e.preventDefault();
                  acceptGhostText();
                  return;
                }
                if (ghostText && e.key === 'Escape') {
                  e.preventDefault();
                  setGhostText('');
                  return;
                }
                if (e.altKey && e.code === 'Space') {
                  e.preventDefault();
                  void handleTriggerGhost();
                  return;
                }
                if ((e.ctrlKey || e.metaKey) && e.key.toLowerCase() === 'z' && !e.shiftKey) {
                  if (undoStack.length > 0) {
                    e.preventDefault();
                    handleUndo();
                  }
                  return;
                }
                if (
                  (e.ctrlKey || e.metaKey) &&
                  (e.key.toLowerCase() === 'y' || (e.shiftKey && e.key.toLowerCase() === 'z'))
                ) {
                  if (redoStack.length > 0) {
                    e.preventDefault();
                    handleRedo();
                  }
                  return;
                }
                if ((e.ctrlKey || e.metaKey) && (e.key.toLowerCase() === 'f' || e.key.toLowerCase() === 'h')) {
                  e.preventDefault();
                  setFindOpen(true);
                  return;
                }
                if ((e.ctrlKey || e.metaKey) && e.key.toLowerCase() === 's') {
                  e.preventDefault();
                  onSaveShortcut();
                } else if ((e.ctrlKey || e.metaKey) && e.key === '/') {
                  e.preventDefault();
                  onToggleSlash();
                } else if ((e.ctrlKey || e.metaKey) && e.key === 'Enter' && !generating) {
                  e.preventDefault();
                  onGenerateShortcut();
                }
              }}
              style={{
                fontSize: `${editorFontSize}px`,
                lineHeight: 1.95,
                letterSpacing: 'normal',
                fontVariantLigatures: 'none',
                tabSize: 4,
              }}
              placeholder="专注码字（Ctrl+S 保存 · Ctrl+Z 多步撤销 · Ctrl+F 查找替换 · Alt+Space 灰字续写 · Ctrl+Enter 流式生成 · Ctrl+/ 节拍插入）..."
              className={`col-start-1 row-start-1 relative z-10 m-0 p-0 border-0 min-h-[64vh] w-full overflow-hidden whitespace-pre-wrap break-words bg-transparent text-slate-200 placeholder:text-slate-500 focus:outline-none resize-none ${fontCls}`}
            />
          </div>
        </div>
      </div>
    </div>
  );
}
