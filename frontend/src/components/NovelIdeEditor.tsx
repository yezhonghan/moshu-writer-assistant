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
            title="撤销 (Ctrl+Z · 跨 AI 改写与补丁生效)"
            className="inline-flex items-center gap-1 rounded-md border border-slate-800 bg-slate-900 px-2 py-0.5 text-slate-300 hover:border-slate-700 hover:text-slate-100 disabled:opacity-35 cursor-pointer"
          >
            <Undo2 className="w-3 h-3" />
            <span>撤销({undoStack.length})</span>
          </button>
          <button
            type="button"
            onClick={handleRedo}
            disabled={redoStack.length === 0}
            title="重做 (Ctrl+Y)"
            className="inline-flex items-center gap-1 rounded-md border border-slate-800 bg-slate-900 px-2 py-0.5 text-slate-300 hover:border-slate-700 hover:text-slate-100 disabled:opacity-35 cursor-pointer"
          >
            <Redo2 className="w-3 h-3" />
          </button>
          <button
            type="button"
            onClick={() => setFindOpen((v) => !v)}
            title="本章 / 全书查找替换 (Ctrl+F / Ctrl+H)"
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
            title="触发 Copilot 灰字续写 (Alt+Space，按 Tab 采纳)"
            className="inline-flex items-center gap-1 rounded-md border border-slate-800 bg-slate-900 px-2 py-0.5 text-slate-300 hover:border-slate-700 hover:text-slate-100 disabled:opacity-45 cursor-pointer"
          >
            {ghostLoading ? <Loader2 className="w-3 h-3 animate-spin" /> : <Sparkles className="w-3 h-3 opacity-80" />}
            <span>灰字续写</span>
          </button>
          <button
            type="button"
            onClick={handlePinSelectionAsExemplar}
            disabled={pinningExemplar || !projectId}
            title="将当前划选的满意手写段落存入个人文风标本库（Author Style Clone）"
            className="inline-flex items-center gap-1 rounded-md border border-slate-800 bg-slate-900 px-2 py-0.5 text-slate-300 hover:border-slate-700 hover:text-slate-100 disabled:opacity-40 cursor-pointer"
          >
            <BookmarkPlus className="w-3 h-3 opacity-80" />
            <span>收藏标本</span>
          </button>
        </div>

        <div className="flex items-center gap-1.5 flex-wrap">
          <label className="inline-flex items-center gap-1 text-[10px] text-slate-400 cursor-pointer select-none mr-1">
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
            title="按起点规范清洗排版并复制"
          >
            {copiedPlatform === 'qidian' ? <Check className="w-3 h-3 text-emerald-500" /> : <Copy className="w-3 h-3 opacity-75" />}
            起点复制
          </button>
          <button
            type="button"
            onClick={() => void handlePlatformCopy('fanqie')}
            className="inline-flex items-center gap-1 rounded-md border border-slate-800 bg-slate-900 px-2 py-0.5 text-[10px] text-slate-300 hover:border-slate-700 hover:text-slate-100 cursor-pointer"
            title="按番茄短段规范清洗排版并复制"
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

      {/* Centered Editorial Manuscript Sheet with Synchronized Inline Highlight Layer */}
      <div className="flex-1 overflow-y-auto">
        <div className="max-w-[72ch] mx-auto w-full px-6 sm:px-10 pt-7 pb-20 min-h-full flex flex-col">
          <input
            type="text"
            value={chapterTitle}
            onChange={(e) => onChangeTitle(e.target.value)}
            placeholder="输入章节标题（如：第1章 边陲武馆）..."
            className={`w-full bg-transparent border-b border-slate-800/80 pb-3 mb-5 text-xl sm:text-2xl font-bold tracking-tight text-slate-100 placeholder:text-slate-600 focus:outline-none ${fontCls}`}
          />

          <div className="relative flex-1 min-h-[64vh]">
            {highlightedNodes && (
              <div
                ref={backdropRef}
                aria-hidden="true"
                style={{ fontSize: `${editorFontSize}px` }}
                className={`pointer-events-none absolute inset-0 overflow-hidden whitespace-pre-wrap break-words text-transparent leading-[1.95] ${fontCls}`}
              >
                {highlightedNodes}
                {'\n'}
              </div>
            )}
            <textarea
              ref={editorRef}
              value={value}
              onChange={(e) => commitChange(e.target.value)}
              onScroll={(e) => {
                if (backdropRef.current) {
                  backdropRef.current.scrollTop = e.currentTarget.scrollTop;
                  backdropRef.current.scrollLeft = e.currentTarget.scrollLeft;
                }
              }}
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
              style={{ fontSize: `${editorFontSize}px` }}
              placeholder="专注码字（Ctrl+S 保存 · Ctrl+Z 多步撤销 · Ctrl+F 查找替换 · Alt+Space 灰字续写 · Ctrl+Enter 流式生成 · Ctrl+/ 节拍插入）..."
              className={`relative z-10 min-h-[64vh] h-full w-full bg-transparent text-slate-200 placeholder:text-slate-500 leading-[1.95] focus:outline-none resize-none ${fontCls}`}
            />
          </div>
        </div>
      </div>
    </div>
  );
}
