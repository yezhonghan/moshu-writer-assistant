import { useEffect, useMemo, useState } from 'react';
import {
  ArrowRight,
  BookOpen,
  Check,
  ChevronDown,
  ChevronRight,
  Compass,
  Copy,
  Layers,
  Network,
  Pencil,
  PenTool,
  Save,
  Sparkles,
  Users,
  X,
} from 'lucide-react';
import type { Chapter } from '../types';
import {
  countWikiNodes,
  formatChapterDisplayTitle,
  parseCharacterCards,
  parseTotalOutlineLanes,
  parseVolumeStoryCards,
  parseWorldBibleTree,
  replaceCharacterCardBlock,
  replaceCharacterTableRow,
  replaceStoryCardBody,
  replaceWikiSectionBody,
  updateVolumeLaneInMarkdown,
  type CharacterCardData,
  type VolumeLaneItem,
  type WikiTreeNode,
} from '../utils/assetViews';
import { MarkdownViewer } from './MarkdownViewer';
import { ModalShell } from './ui/ModalShell';

function stanceStyle(stance: string): string {
  if (/主角/.test(stance)) {
    return 'border-amber-500/50 bg-amber-500/15 text-amber-300';
  }
  if (/敌对|反派/.test(stance)) {
    return 'border-rose-500/40 bg-rose-500/15 text-rose-400';
  }
  if (/盟友|正方|恩人|亲友/.test(stance)) {
    return 'border-emerald-500/40 bg-emerald-500/15 text-emerald-400';
  }
  return 'border-slate-700 bg-slate-800/70 text-slate-300';
}

function filterWikiTree(nodes: WikiTreeNode[], q: string): WikiTreeNode[] {
  if (!q) return nodes;
  const low = q.toLowerCase();
  const out: WikiTreeNode[] = [];
  for (const n of nodes) {
    const childMatches = filterWikiTree(n.children, q);
    if (n.title.toLowerCase().includes(low) || n.body.toLowerCase().includes(low) || childMatches.length > 0) {
      out.push({ ...n, children: childMatches });
    }
  }
  return out;
}

function flattenWiki(nodes: WikiTreeNode[]): WikiTreeNode[] {
  const out: WikiTreeNode[] = [];
  for (const n of nodes) {
    out.push(n);
    out.push(...flattenWiki(n.children));
  }
  return out;
}

function fallbackView(content: string, label: string) {
  return (
    <div className="h-full flex flex-col gap-2 overflow-hidden">
      <div className="shrink-0 rounded-lg border border-slate-800 bg-slate-900/70 px-3 py-2 text-xs text-slate-400">
        当前「{label}」未检测到标准结构标题或表格，已自动回退为文档视图。
      </div>
      <div className="flex-1 min-h-0 overflow-hidden">
        <MarkdownViewer content={content} />
      </div>
    </div>
  );
}

/** 1) 世界观 → 左树右文百科 (Wiki 式) + 原地编辑本条 */
export function WorldBibleWikiView({
  content,
  searchQuery,
  onChangeContent,
  onClearSearch,
}: {
  content: string;
  searchQuery: string;
  onChangeContent?: (nextMarkdown: string, label?: string) => void;
  onClearSearch?: () => void;
}) {
  const tree = useMemo(() => parseWorldBibleTree(content), [content]);
  const q = searchQuery.trim();
  const visibleTree = useMemo(() => filterWikiTree(tree, q), [tree, q]);
  const flatVisible = useMemo(() => flattenWiki(visibleTree), [visibleTree]);
  const totalCount = useMemo(() => countWikiNodes(tree), [tree]);

  const [activeId, setActiveId] = useState<string>('');
  const [collapsed, setCollapsed] = useState<Record<string, boolean>>({});
  const [editingId, setEditingId] = useState<string | null>(null);
  const [editDraft, setEditDraft] = useState<string>('');

  useEffect(() => {
    if (!flatVisible.length) return;
    if (!activeId || !flatVisible.some((n) => n.id === activeId)) {
      const firstWithBody = flatVisible.find((n) => n.body.length > 0) || flatVisible[0];
      setActiveId(firstWithBody.id);
    }
  }, [flatVisible, activeId]);

  useEffect(() => {
    if (editingId && editingId !== activeId) {
      setEditingId(null);
      setEditDraft('');
    }
  }, [activeId, editingId]);

  if (!content.trim() || tree.length === 0) {
    return fallbackView(content, '世界观');
  }

  const activeNode = flatVisible.find((n) => n.id === activeId) || flatVisible[0] || null;
  const isEditingActive = Boolean(activeNode && editingId === activeNode.id);
  const activeMarkdown = activeNode
    ? `${'#'.repeat(activeNode.level)} ${activeNode.title}\n\n${activeNode.body || (activeNode.children.length ? '请从左侧目录选择子条目查看详情。' : '（本节暂无正文）')}`
    : '';

  const startEdit = (node: WikiTreeNode) => {
    setEditingId(node.id);
    setEditDraft(node.body);
  };

  const commitEdit = () => {
    if (!activeNode || !onChangeContent) return;
    const next = replaceWikiSectionBody(content, activeNode, editDraft);
    onChangeContent(next, activeNode.title);
    setEditingId(null);
    setEditDraft('');
  };

  const renderTree = (nodes: WikiTreeNode[], depth = 0) =>
    nodes.map((node) => {
      const hasChildren = node.children.length > 0;
      const isClosed = !q && Boolean(collapsed[node.id]);
      const isActive = activeNode?.id === node.id;
      return (
        <div key={node.id}>
          <div
            className={`group flex items-center gap-1 rounded-lg px-2 py-1.5 text-xs transition cursor-pointer ${
              isActive
                ? 'bg-slate-800 text-slate-100 font-semibold border border-amber-500/40'
                : 'text-slate-300 hover:bg-slate-800/60 border border-transparent'
            }`}
            style={{ paddingLeft: `${8 + depth * 12}px` }}
            onClick={() => setActiveId(node.id)}
          >
            {hasChildren ? (
              <button
                type="button"
                onClick={(e) => {
                  e.stopPropagation();
                  setCollapsed((prev) => ({ ...prev, [node.id]: !prev[node.id] }));
                }}
                className="p-0.5 text-slate-500 hover:text-slate-200"
                title={isClosed ? '展开' : '折叠'}
              >
                {isClosed ? <ChevronRight className="w-3 h-3" /> : <ChevronDown className="w-3 h-3" />}
              </button>
            ) : (
              <span className="w-4 shrink-0" />
            )}
            <span className="truncate flex-1">{node.title}</span>
          </div>
          {hasChildren && !isClosed && <div className="mt-0.5">{renderTree(node.children, depth + 1)}</div>}
        </div>
      );
    });

  return (
    <div className="h-full flex gap-3 overflow-hidden">
      <aside className="w-64 lg:w-72 shrink-0 flex flex-col rounded-xl border border-slate-800 bg-slate-900 overflow-hidden">
        <div className="px-3 py-2.5 border-b border-slate-800 flex items-center justify-between text-xs text-slate-300 font-medium gap-1">
          <span className="inline-flex items-center gap-1.5">
            <BookOpen className="w-3.5 h-3.5 text-amber-400" />
            百科目录
          </span>
          <span className="text-[11px] text-slate-500 inline-flex items-center gap-1.5">
            {q ? `${flatVisible.length} / ${totalCount}` : `${totalCount} 节`}
            {q && onClearSearch && (
              <button
                type="button"
                onClick={onClearSearch}
                className="text-amber-300 hover:underline cursor-pointer"
              >
                清除
              </button>
            )}
          </span>
        </div>
        <div className="flex-1 overflow-y-auto p-2 space-y-0.5">
          {visibleTree.length > 0 ? (
            renderTree(visibleTree)
          ) : (
            <p className="px-2 py-6 text-center text-xs text-slate-500">未匹配到「{q}」</p>
          )}
        </div>
      </aside>
      <div className="flex-1 min-w-0 h-full flex flex-col overflow-hidden rounded-xl border border-slate-800 bg-slate-900">
        {activeNode ? (
          <>
            <div className="shrink-0 px-4 py-2 border-b border-slate-800 flex items-center justify-between gap-2 bg-slate-950/40">
              <div className="text-xs font-semibold text-slate-200 truncate">
                {activeNode.title}
                <span className="ml-2 text-[10px] font-normal text-slate-500">
                  H{activeNode.level}
                  {activeNode.children.length > 0 ? ' · 含子条目（编辑不影响子节）' : ''}
                </span>
              </div>
              {onChangeContent && !isEditingActive && (
                <button
                  type="button"
                  onClick={() => startEdit(activeNode)}
                  className="inline-flex items-center gap-1 rounded-lg border border-slate-700 bg-slate-900 px-2.5 py-1 text-[11px] font-medium text-slate-200 hover:border-amber-500/50 hover:text-amber-300 transition cursor-pointer shrink-0"
                >
                  <Pencil className="w-3 h-3" />
                  编辑本条
                </button>
              )}
              {isEditingActive && (
                <div className="flex items-center gap-1.5 shrink-0">
                  <span className="hidden sm:inline text-[10px] text-slate-500">Ctrl+Enter 应用</span>
                  <button
                    type="button"
                    onClick={() => {
                      setEditingId(null);
                      setEditDraft('');
                    }}
                    className="inline-flex items-center gap-1 rounded-lg border border-slate-700 bg-slate-900 px-2.5 py-1 text-[11px] text-slate-300 hover:text-slate-100 cursor-pointer"
                  >
                    <X className="w-3 h-3" />
                    取消
                  </button>
                  <button
                    type="button"
                    onClick={commitEdit}
                    className="inline-flex items-center gap-1 rounded-lg bg-slate-100 px-2.5 py-1 text-[11px] font-semibold text-slate-950 hover:opacity-90 cursor-pointer"
                  >
                    <Save className="w-3 h-3" />
                    应用修改
                  </button>
                </div>
              )}
            </div>
            {isEditingActive ? (
              <div className="flex-1 min-h-0 p-3 flex flex-col gap-2">
                <textarea
                  value={editDraft}
                  onChange={(e) => setEditDraft(e.target.value)}
                  onKeyDown={(e) => {
                    if ((e.ctrlKey || e.metaKey) && e.key === 'Enter') {
                      e.preventDefault();
                      commitEdit();
                    } else if (e.key === 'Escape') {
                      e.preventDefault();
                      setEditingId(null);
                      setEditDraft('');
                    }
                  }}
                  autoFocus
                  placeholder="在此直接编辑本条 Markdown 正文，不会改动其他章节..."
                  className="flex-1 w-full rounded-lg border border-slate-700 bg-slate-950 p-3 text-[13px] font-mono leading-6 text-slate-100 focus:outline-none focus:border-amber-500/60 resize-none"
                />
              </div>
            ) : (
              <div className="flex-1 min-h-0 overflow-y-auto p-1">
                <MarkdownViewer content={activeMarkdown} />
              </div>
            )}
          </>
        ) : (
          <div className="h-full flex items-center justify-center text-xs text-slate-500">
            未找到匹配条目，请调整搜索关键词
          </div>
        )}
      </div>
    </div>
  );
}

/** 2) 人物卡与关系网 → 卡片墙 + 关系网一键聚焦 + 单卡原地编辑 */
export function CharacterCardsView({
  content,
  searchQuery,
  onFocusInGraph,
  onToast,
  onChangeContent,
  onClearSearch,
}: {
  content: string;
  searchQuery: string;
  onFocusInGraph?: (name: string | null) => void;
  onToast?: (msg: string) => void;
  onChangeContent?: (nextMarkdown: string, label?: string) => void;
  onClearSearch?: () => void;
}) {
  const cards = useMemo(() => parseCharacterCards(content), [content]);
  const [expandedId, setExpandedId] = useState<string | null>(null);
  const [copiedId, setCopiedId] = useState<string | null>(null);
  const [coreFilter, setCoreFilter] = useState<'all' | 'core'>('all');
  const [editingCard, setEditingCard] = useState<CharacterCardData | null>(null);
  const [editBodyDraft, setEditBodyDraft] = useState<string>('');
  const [editRowDraft, setEditRowDraft] = useState<string[]>([]);

  if (!content.trim() || cards.length === 0) {
    return fallbackView(content, '人物卡与关系网');
  }

  const q = searchQuery.trim().toLowerCase();
  const filtered = cards.filter((c) => {
    if (coreFilter === 'core' && !c.isCore) return false;
    if (!q) return true;
    return `${c.name} ${c.role} ${c.stance} ${c.summary} ${c.personality} ${c.tone} ${c.relations.join(' ')} ${c.rawBody}`
      .toLowerCase()
      .includes(q);
  });

  const handleCopyCard = async (card: CharacterCardData) => {
    try {
      await navigator.clipboard.writeText(`### ${card.name}（${card.role}）\n${card.rawBody}`);
      setCopiedId(card.id);
      onToast?.(`已复制「${card.name}」人物卡`);
      setTimeout(() => setCopiedId((prev) => (prev === card.id ? null : prev)), 1600);
    } catch {
      onToast?.('复制失败，请手动选中复制');
    }
  };

  const openEditCard = (card: CharacterCardData) => {
    setEditingCard(card);
    if (card.source === 'table' && card.tableCells) {
      setEditRowDraft([...card.tableCells]);
      setEditBodyDraft('');
    } else {
      setEditBodyDraft(card.rawBody);
      setEditRowDraft([]);
    }
  };

  const saveEditCard = () => {
    if (!editingCard || !onChangeContent) return;
    const next =
      editingCard.source === 'table' && editingCard.tableHeaders
        ? replaceCharacterTableRow(content, editingCard, editRowDraft)
        : replaceCharacterCardBlock(content, editingCard, editBodyDraft);
    onChangeContent(next, `人物卡 · ${editingCard.name}`);
    setEditingCard(null);
    setEditBodyDraft('');
    setEditRowDraft([]);
  };

  const expandedCard = expandedId ? cards.find((c) => c.id === expandedId) || null : null;

  return (
    <div className="h-full flex flex-col gap-3 overflow-hidden">
      <div className="shrink-0 flex flex-wrap items-center justify-between gap-2 rounded-xl border border-slate-800 bg-slate-900 px-3.5 py-2">
        <div className="flex items-center gap-2 text-xs flex-wrap">
          <Users className="w-3.5 h-3.5 text-amber-400" />
          <span className="font-medium text-slate-200">
            共 {cards.length} 张人物卡{q ? `（匹配 ${filtered.length}）` : ''}
          </span>
          {q && onClearSearch && (
            <button
              type="button"
              onClick={onClearSearch}
              className="rounded border border-amber-500/40 bg-amber-500/10 px-1.5 py-0.5 text-[10px] text-amber-300 hover:bg-amber-500/20 cursor-pointer"
            >
              清除筛选「{searchQuery.trim()}」
            </button>
          )}
          <div className="inline-flex rounded-lg border border-slate-800 bg-slate-950/60 p-0.5 ml-1">
            <button
              type="button"
              onClick={() => setCoreFilter('all')}
              className={`px-2 py-0.5 rounded text-[11px] cursor-pointer ${
                coreFilter === 'all' ? 'bg-slate-800 text-slate-100 font-medium' : 'text-slate-400 hover:text-slate-200'
              }`}
            >
              全部
            </button>
            <button
              type="button"
              onClick={() => setCoreFilter('core')}
              className={`px-2 py-0.5 rounded text-[11px] cursor-pointer ${
                coreFilter === 'core' ? 'bg-slate-800 text-slate-100 font-medium' : 'text-slate-400 hover:text-slate-200'
              }`}
            >
              核心卡
            </button>
          </div>
        </div>
        {onFocusInGraph && (
          <button
            type="button"
            onClick={() => onFocusInGraph(null)}
            className="inline-flex items-center gap-1.5 rounded-lg border border-amber-500/40 bg-amber-500/15 px-3 py-1 text-xs font-medium text-amber-300 hover:bg-amber-500/25 transition cursor-pointer"
          >
            <Network className="w-3.5 h-3.5" />
            打开人物关系网
          </button>
        )}
      </div>

      <div className="flex-1 overflow-y-auto pr-1">
        {filtered.length === 0 ? (
          <div className="py-12 text-center text-xs text-slate-500">未匹配到包含「{searchQuery}」的人物卡</div>
        ) : (
          <div className="grid grid-cols-1 md:grid-cols-2 xl:grid-cols-3 gap-3 pb-4">
            {filtered.map((card) => (
              <div
                key={card.id}
                className="flex flex-col rounded-xl border border-slate-800 bg-slate-900 p-3.5 gap-2.5 hover:border-slate-700 transition"
              >
                <div className="flex items-start justify-between gap-2">
                  <div className="min-w-0">
                    <div className="flex items-center gap-1.5 flex-wrap">
                      <span className="text-sm font-semibold text-slate-100 truncate">{card.name}</span>
                      <span className={`inline-flex items-center rounded border px-1.5 py-0.5 text-[10px] font-medium ${stanceStyle(card.stance)}`}>
                        {card.stance}
                      </span>
                    </div>
                    <p className="text-[11px] text-slate-500 mt-0.5 truncate">{card.role}</p>
                  </div>
                  <div className="flex items-center gap-1 shrink-0">
                    {onChangeContent && (
                      <button
                        type="button"
                        onClick={() => openEditCard(card)}
                        title="编辑该人物卡"
                        className="rounded-md border border-slate-800 p-1 text-slate-400 hover:text-amber-300 hover:border-amber-500/40 cursor-pointer"
                      >
                        <Pencil className="w-3.5 h-3.5" />
                      </button>
                    )}
                    <button
                      type="button"
                      onClick={() => void handleCopyCard(card)}
                      title="复制单张人物卡"
                      className="rounded-md border border-slate-800 p-1 text-slate-400 hover:text-slate-100 hover:border-slate-700 cursor-pointer"
                    >
                      {copiedId === card.id ? <Check className="w-3.5 h-3.5 text-emerald-400" /> : <Copy className="w-3.5 h-3.5" />}
                    </button>
                    {onFocusInGraph && (
                      <button
                        type="button"
                        onClick={() => onFocusInGraph(card.name)}
                        title="在关系网中聚焦该人物"
                        className="rounded-md border border-slate-800 p-1 text-slate-400 hover:text-amber-300 hover:border-amber-500/40 cursor-pointer"
                      >
                        <Network className="w-3.5 h-3.5" />
                      </button>
                    )}
                  </div>
                </div>

                {card.source === 'table' && card.structuredFields && card.structuredFields.length > 0 ? (
                  <div className="space-y-1">
                    {card.structuredFields.slice(0, 4).map((sf, sIdx) => (
                      <div key={`${card.id}-sf-${sIdx}`} className="text-[11px] leading-relaxed text-slate-300 line-clamp-2">
                        <span className="text-slate-500 font-medium">{sf.label}：</span>
                        <span>{sf.value}</span>
                      </div>
                    ))}
                  </div>
                ) : (
                  card.summary && (
                    <p className="text-xs text-slate-300 leading-relaxed line-clamp-3">{card.summary}</p>
                  )
                )}
                {card.personality && (
                  <p className="text-[11px] text-slate-400 leading-relaxed line-clamp-2">
                    <span className="text-slate-500">特质：</span>
                    {card.personality}
                  </p>
                )}
                {card.tone && (
                  <p className="text-[11px] text-slate-400 truncate">
                    <span className="text-slate-500">语气：</span>
                    {card.tone}
                  </p>
                )}

                {card.relations.length > 0 && (
                  <div className="flex flex-wrap gap-1 pt-0.5">
                    {card.relations.map((rel, i) => (
                      <span
                        key={`${card.id}-r-${i}`}
                        className="rounded border border-slate-800 bg-slate-950/60 px-1.5 py-0.5 text-[10px] text-slate-300"
                      >
                        {rel}
                      </span>
                    ))}
                  </div>
                )}

                <div className="mt-auto pt-1 flex items-center justify-between border-t border-slate-800/80">
                  <button
                    type="button"
                    onClick={() => setExpandedId(expandedId === card.id ? null : card.id)}
                    className="text-[11px] text-amber-300 hover:text-amber-200 cursor-pointer"
                  >
                    {expandedId === card.id ? '收起完整卡' : '展开完整卡'}
                  </button>
                  <div className="flex items-center gap-2.5">
                    {onChangeContent && (
                      <button
                        type="button"
                        onClick={() => openEditCard(card)}
                        className="text-[11px] text-slate-400 hover:text-amber-300 cursor-pointer"
                      >
                        编辑
                      </button>
                    )}
                    {onFocusInGraph && (
                      <button
                        type="button"
                        onClick={() => onFocusInGraph(card.name)}
                        className="text-[11px] text-slate-400 hover:text-amber-300 cursor-pointer"
                      >
                        关系网聚焦 →
                      </button>
                    )}
                  </div>
                </div>
              </div>
            ))}
          </div>
        )}
      </div>

      {expandedCard && (
        <div className="shrink-0 max-h-[42%] flex flex-col rounded-xl border border-amber-500/40 bg-slate-900 overflow-hidden">
          <div className="px-3.5 py-2 border-b border-slate-800 flex items-center justify-between text-xs gap-2">
            <span className="font-semibold text-slate-100 truncate">
              {expandedCard.name} · 完整人物卡（{expandedCard.role}）
            </span>
            <div className="flex items-center gap-2 shrink-0">
              {onChangeContent && (
                <button
                  type="button"
                  onClick={() => openEditCard(expandedCard)}
                  className="inline-flex items-center gap-1 rounded border border-slate-700 bg-slate-950 px-2 py-0.5 text-[11px] text-slate-200 hover:border-amber-500/40 hover:text-amber-300 cursor-pointer"
                >
                  <Pencil className="w-3 h-3" />
                  编辑
                </button>
              )}
              <button
                type="button"
                onClick={() => setExpandedId(null)}
                className="text-slate-400 hover:text-slate-100 cursor-pointer"
              >
                关闭
              </button>
            </div>
          </div>
          <div className="flex-1 overflow-y-auto p-1">
            <MarkdownViewer content={expandedCard.rawBody} />
          </div>
        </div>
      )}

      {editingCard && (
        <ModalShell
          open={Boolean(editingCard)}
          onClose={() => setEditingCard(null)}
          title={`编辑人物卡 · ${editingCard.name}`}
          subtitle={
            editingCard.source === 'table'
              ? '修改将精准写回角色池表格的对应行，不影响其他角色。'
              : '修改将精准写回该角色独立 Markdown 小节，不影响其他角色。'
          }
          maxWidthClass="max-w-2xl"
          footer={
            <div className="flex items-center justify-between gap-2">
              <span className="text-[11px] text-slate-500">支持 Ctrl+Enter 快速应用（仍需点击右上角保存入库）</span>
              <div className="flex items-center gap-2">
                <button
                  type="button"
                  onClick={() => setEditingCard(null)}
                  className="rounded-lg border border-slate-700 bg-slate-900 px-3 py-1.5 text-xs text-slate-300 hover:text-slate-100 cursor-pointer"
                >
                  取消
                </button>
                <button
                  type="button"
                  onClick={saveEditCard}
                  className="inline-flex items-center gap-1.5 rounded-lg bg-slate-100 px-3.5 py-1.5 text-xs font-semibold text-slate-950 hover:opacity-90 cursor-pointer"
                >
                  <Save className="w-3.5 h-3.5" />
                  应用修改
                </button>
              </div>
            </div>
          }
        >
          {editingCard.source === 'table' && editingCard.tableHeaders ? (
            <div className="space-y-3">
              {editingCard.tableHeaders.map((header, idx) => (
                <div key={`${editingCard.id}-col-${idx}`} className="space-y-1">
                  <label className="text-[11px] font-medium text-slate-400">{header}</label>
                  <textarea
                    rows={idx === 0 ? 1 : 2}
                    value={editRowDraft[idx] ?? ''}
                    onChange={(e) => {
                      const next = [...editRowDraft];
                      next[idx] = e.target.value;
                      setEditRowDraft(next);
                    }}
                    onKeyDown={(e) => {
                      if ((e.ctrlKey || e.metaKey) && e.key === 'Enter') {
                        e.preventDefault();
                        saveEditCard();
                      }
                    }}
                    className="w-full rounded-lg border border-slate-700 bg-slate-950 px-3 py-2 text-xs text-slate-100 leading-relaxed focus:outline-none focus:border-amber-500/60"
                  />
                </div>
              ))}
            </div>
          ) : (
            <textarea
              value={editBodyDraft}
              onChange={(e) => setEditBodyDraft(e.target.value)}
              onKeyDown={(e) => {
                if ((e.ctrlKey || e.metaKey) && e.key === 'Enter') {
                  e.preventDefault();
                  saveEditCard();
                }
              }}
              rows={12}
              autoFocus
              className="w-full min-h-[260px] rounded-lg border border-slate-700 bg-slate-950 p-3 text-[13px] font-mono leading-6 text-slate-100 focus:outline-none focus:border-amber-500/60"
            />
          )}
        </ModalShell>
      )}
    </div>
  );
}

/** 3) 天地双线总纲 → 卷级时间线 / 对照泳道 + 筛选提示 + 原地编辑本卷 */
export function TotalOutlineLanesView({
  content,
  searchQuery,
  onChangeContent,
  onClearSearch,
}: {
  content: string;
  searchQuery: string;
  onChangeContent?: (nextMarkdown: string, label?: string) => void;
  onClearSearch?: () => void;
}) {
  const parsed = useMemo(() => parseTotalOutlineLanes(content), [content]);
  const [expandedVolId, setExpandedVolId] = useState<string | null>(null);
  const [editingVolId, setEditingVolId] = useState<string | null>(null);
  const [volDraft, setVolDraft] = useState<{
    skyLine: string;
    groundLine: string;
    powerLevel: string;
    hook: string;
  }>({ skyLine: '', groundLine: '', powerLevel: '', hook: '' });

  if (!content.trim() || !parsed.hasStructuredData) {
    return fallbackView(content, '天地双线总纲');
  }

  const q = searchQuery.trim().toLowerCase();
  const visibleSky = q
    ? parsed.skySections.filter((s) => {
        const fieldsText = s.fields ? s.fields.map((f) => `${f.label} ${f.value}`).join(' ') : '';
        return `${s.title} ${s.timeLayer || ''} ${fieldsText} ${s.content}`.toLowerCase().includes(q);
      })
    : parsed.skySections;
  const visibleVols = q
    ? parsed.volumes.filter((v) =>
        `${v.volumeLabel} ${v.mapLabel} ${v.powerLevel} ${v.skyLine} ${v.groundLine} ${v.resourceGate} ${v.statusShift} ${v.hook} ${v.rawText}`
          .toLowerCase()
          .includes(q)
      )
    : parsed.volumes;
  const visibleExtra = q
    ? parsed.extraSections.filter((s) => `${s.title} ${s.markdown}`.toLowerCase().includes(q))
    : parsed.extraSections;

  const isFiltered = Boolean(q);

  const startEditVol = (vol: VolumeLaneItem) => {
    setEditingVolId(vol.id);
    setVolDraft({
      skyLine: vol.skyLine,
      groundLine: vol.groundLine,
      powerLevel: vol.powerLevel,
      hook: vol.hook,
    });
  };

  const commitEditVol = (vol: VolumeLaneItem) => {
    if (!onChangeContent) return;
    const next = updateVolumeLaneInMarkdown(content, vol, volDraft);
    onChangeContent(next, `${vol.volumeLabel}${vol.mapLabel ? ` · ${vol.mapLabel}` : ''}`);
    setEditingVolId(null);
  };

  return (
    <div className="h-full overflow-y-auto space-y-4 pr-1 pb-4">
      {parsed.headerNotes && (
        <div className="rounded-xl border border-slate-800 bg-slate-900 px-4 py-2.5 text-xs text-slate-300 leading-relaxed">
          {parsed.headerNotes}
        </div>
      )}

      {isFiltered && (
        <div className="flex flex-wrap items-center justify-between gap-2 rounded-xl border border-amber-500/40 bg-amber-500/10 px-3.5 py-2 text-xs text-amber-300">
          <span>
            当前正按关键词「{searchQuery.trim()}」筛选，显示 {visibleVols.length} / {parsed.volumes.length} 卷
          </span>
          {onClearSearch && (
            <button
              type="button"
              onClick={onClearSearch}
              className="rounded-md border border-amber-500/40 bg-slate-900 px-2 py-0.5 text-[11px] text-amber-300 hover:bg-slate-800 cursor-pointer"
            >
              清除筛选，显示全部 {parsed.volumes.length} 卷
            </button>
          )}
        </div>
      )}

      {visibleSky.length > 0 && (
        <section className="rounded-xl border border-slate-800 bg-slate-900 p-4 space-y-2.5">
          <div className="flex items-center gap-2 text-xs font-semibold text-slate-100">
            <Sparkles className="w-3.5 h-3.5 text-amber-400" />
            天线总览 · 世界顶点暗流
          </div>
          <div className="grid grid-cols-1 md:grid-cols-3 gap-2.5">
            {visibleSky.map((sec, idx) => (
              <div key={idx} className="rounded-lg border border-slate-800 bg-slate-950/60 p-3 space-y-2">
                {sec.timeLayer && (
                  <span className="inline-block rounded border border-amber-500/35 bg-amber-500/10 px-1.5 py-0.5 text-[10px] font-medium text-amber-300">
                    {sec.timeLayer}
                  </span>
                )}
                {sec.fields && sec.fields.length > 0 ? (
                  <div className="space-y-2 pt-0.5">
                    {sec.fields.map((field, fIdx) => (
                      <div key={fIdx} className={fIdx > 0 ? 'space-y-0.5 border-t border-slate-800/80 pt-1.5' : 'space-y-0.5'}>
                        <div className="text-[10px] font-medium text-slate-400">{field.label}</div>
                        <p className="text-xs text-slate-300 leading-relaxed whitespace-pre-wrap">{field.value}</p>
                      </div>
                    ))}
                  </div>
                ) : (
                  <p className="text-xs text-slate-300 leading-relaxed whitespace-pre-wrap">{sec.content}</p>
                )}
              </div>
            ))}
          </div>
        </section>
      )}

      {parsed.volumes.length > 0 && (
        <section className="space-y-2.5">
          <div className="flex items-center justify-between gap-2 px-1">
            <div className="flex items-center gap-2 text-xs font-semibold text-slate-200">
              <Compass className="w-3.5 h-3.5 text-amber-400" />
              {isFiltered
                ? `卷级对照泳道（匹配 ${visibleVols.length} / ${parsed.volumes.length} 卷）`
                : `卷级对照泳道（共 ${parsed.volumes.length} 卷）`}
            </div>
          </div>
          {visibleVols.length === 0 ? (
            <div className="rounded-xl border border-slate-800 bg-slate-900 p-8 text-center text-xs text-slate-500">
              未匹配到包含「{searchQuery.trim()}」的卷级泳道
            </div>
          ) : (
            <div className="space-y-2.5">
              {visibleVols.map((vol) => {
                const isOpen = expandedVolId === vol.id;
                const isEditing = editingVolId === vol.id;
                return (
                  <div key={vol.id} className="rounded-xl border border-slate-800 bg-slate-900 p-3.5 space-y-2.5">
                    <div className="flex flex-wrap items-center justify-between gap-2">
                      <div className="flex items-center gap-2 flex-wrap">
                        <span className="rounded-md bg-slate-800 px-2 py-0.5 text-xs font-semibold text-slate-100">
                          {vol.volumeLabel}
                        </span>
                        {vol.mapLabel && <span className="text-xs text-amber-300">{vol.mapLabel}</span>}
                        {vol.powerLevel && !isEditing && (
                          <span className="rounded border border-slate-700 px-1.5 py-0.5 text-[10px] text-slate-300">
                            {vol.powerLevel}
                          </span>
                        )}
                      </div>
                      <div className="flex items-center gap-2">
                        {onChangeContent && !isEditing && (
                          <button
                            type="button"
                            onClick={() => startEditVol(vol)}
                            className="inline-flex items-center gap-1 rounded border border-slate-700 bg-slate-950 px-2 py-0.5 text-[11px] text-slate-200 hover:border-amber-500/40 hover:text-amber-300 cursor-pointer"
                          >
                            <Pencil className="w-3 h-3" />
                            编辑本卷
                          </button>
                        )}
                        <button
                          type="button"
                          onClick={() => setExpandedVolId(isOpen ? null : vol.id)}
                          className="text-[11px] text-slate-400 hover:text-amber-300 cursor-pointer"
                        >
                          {isOpen ? '收起详情' : '展开详情'}
                        </button>
                      </div>
                    </div>

                    {isEditing ? (
                      <div className="space-y-2.5 pt-1">
                        <div className="grid grid-cols-1 md:grid-cols-2 gap-2.5">
                          <div className="space-y-1">
                            <label className="text-[10px] font-medium text-amber-300">天线 · 世界暗流</label>
                            <textarea
                              rows={3}
                              value={volDraft.skyLine}
                              onChange={(e) => setVolDraft((d) => ({ ...d, skyLine: e.target.value }))}
                              onKeyDown={(e) => {
                                if ((e.ctrlKey || e.metaKey) && e.key === 'Enter') {
                                  e.preventDefault();
                                  commitEditVol(vol);
                                }
                              }}
                              className="w-full rounded-lg border border-amber-500/35 bg-slate-950 p-2 text-xs text-slate-100 leading-relaxed focus:outline-none focus:border-amber-500/70"
                            />
                          </div>
                          <div className="space-y-1">
                            <label className="text-[10px] font-medium text-emerald-400">地线 · 主角升级/主线</label>
                            <textarea
                              rows={3}
                              value={volDraft.groundLine}
                              onChange={(e) => setVolDraft((d) => ({ ...d, groundLine: e.target.value }))}
                              onKeyDown={(e) => {
                                if ((e.ctrlKey || e.metaKey) && e.key === 'Enter') {
                                  e.preventDefault();
                                  commitEditVol(vol);
                                }
                              }}
                              className="w-full rounded-lg border border-emerald-500/35 bg-slate-950 p-2 text-xs text-slate-100 leading-relaxed focus:outline-none focus:border-emerald-500/70"
                            />
                          </div>
                        </div>
                        <div className="grid grid-cols-1 md:grid-cols-2 gap-2.5">
                          <div className="space-y-1">
                            <label className="text-[10px] font-medium text-slate-400">境界 / 刻度</label>
                            <input
                              type="text"
                              value={volDraft.powerLevel}
                              onChange={(e) => setVolDraft((d) => ({ ...d, powerLevel: e.target.value }))}
                              className="w-full rounded-lg border border-slate-700 bg-slate-950 px-2.5 py-1.5 text-xs text-slate-100 focus:outline-none focus:border-amber-500/60"
                            />
                          </div>
                          <div className="space-y-1">
                            <label className="text-[10px] font-medium text-slate-400">阶段出口 / 卷末钩子</label>
                            <input
                              type="text"
                              value={volDraft.hook}
                              onChange={(e) => setVolDraft((d) => ({ ...d, hook: e.target.value }))}
                              className="w-full rounded-lg border border-slate-700 bg-slate-950 px-2.5 py-1.5 text-xs text-slate-100 focus:outline-none focus:border-amber-500/60"
                            />
                          </div>
                        </div>
                        <div className="flex items-center justify-end gap-2">
                          <button
                            type="button"
                            onClick={() => setEditingVolId(null)}
                            className="inline-flex items-center gap-1 rounded-lg border border-slate-700 bg-slate-950 px-2.5 py-1 text-[11px] text-slate-300 hover:text-slate-100 cursor-pointer"
                          >
                            <X className="w-3 h-3" />
                            取消
                          </button>
                          <button
                            type="button"
                            onClick={() => commitEditVol(vol)}
                            className="inline-flex items-center gap-1 rounded-lg bg-slate-100 px-3 py-1 text-[11px] font-semibold text-slate-950 hover:opacity-90 cursor-pointer"
                          >
                            <Save className="w-3 h-3" />
                            应用修改
                          </button>
                        </div>
                      </div>
                    ) : (
                      <>
                        <div className="grid grid-cols-1 md:grid-cols-2 gap-2.5">
                          <div className="rounded-lg border border-amber-500/25 bg-slate-950/50 p-2.5 space-y-1">
                            <div className="text-[10px] font-medium text-amber-300">天线 · 世界暗流</div>
                            <p className="text-xs text-slate-300 leading-relaxed">
                              {vol.skyLine || '暂未在三线并行表中单列本卷暗流'}
                            </p>
                          </div>
                          <div className="rounded-lg border border-emerald-500/25 bg-slate-950/50 p-2.5 space-y-1">
                            <div className="text-[10px] font-medium text-emerald-400">地线 · 主角升级/主线</div>
                            <p className="text-xs text-slate-300 leading-relaxed">{vol.groundLine || '—'}</p>
                          </div>
                        </div>

                        {(vol.statusShift || vol.hook) && (
                          <div className="flex flex-wrap gap-2 text-[11px] text-slate-400">
                            {vol.statusShift && (
                              <span className="rounded border border-slate-800 bg-slate-950/50 px-2 py-0.5">
                                地位：{vol.statusShift}
                              </span>
                            )}
                            {vol.hook && (
                              <span className="rounded border border-rose-500/25 bg-rose-500/10 px-2 py-0.5 text-rose-400">
                                卷末钩子：{vol.hook}
                              </span>
                            )}
                          </div>
                        )}
                      </>
                    )}

                    {isOpen && (
                      <div className="pt-1 border-t border-slate-800">
                        <MarkdownViewer content={vol.rawText || vol.groundLine} />
                      </div>
                    )}
                  </div>
                );
              })}
            </div>
          )}
        </section>
      )}

      {visibleExtra.length > 0 && (
        <section className="space-y-2.5">
          <div className="flex items-center gap-2 px-1 text-xs font-semibold text-slate-200">
            <Sparkles className="w-3.5 h-3.5 text-amber-400" />
            总纲补充与路线明细（共 {visibleExtra.length} 节）
          </div>
          {visibleExtra.map((sec, idx) => (
            <div key={idx} className="rounded-xl border border-slate-800 bg-slate-900 p-4 space-y-2">
              <div className="text-xs font-semibold text-slate-100 border-b border-slate-800 pb-1.5">{sec.title}</div>
              <MarkdownViewer content={sec.markdown} />
            </div>
          ))}
        </section>
      )}
    </div>
  );
}

/** 4) 分卷故事卡与细纲 → 串联阶段看板 + 下钻章节清单 + 原地编辑本卡 */
export function VolumeStoryCardsView({
  content,
  chapters,
  searchQuery,
  onJumpToWriter,
  onJumpToChapters,
  onChangeContent,
  onClearSearch,
}: {
  content: string;
  chapters: Chapter[];
  searchQuery: string;
  onJumpToWriter?: (chapterId?: number) => void;
  onJumpToChapters?: () => void;
  onChangeContent?: (nextMarkdown: string, label?: string) => void;
  onClearSearch?: () => void;
}) {
  const outlinedChapterCount = useMemo(() => chapters.filter((c) => (c.outline || '').trim()).length, [chapters]);
  const boards = useMemo(() => parseVolumeStoryCards(content, chapters), [content, chapters]);
  const [selectedCardId, setSelectedCardId] = useState<string>('');
  const [editingCardId, setEditingCardId] = useState<string | null>(null);
  const [cardDraft, setCardDraft] = useState<string>('');

  const allCards = useMemo(() => boards.flatMap((b) => b.cards), [boards]);
  useEffect(() => {
    if (!allCards.length) return;
    if (!selectedCardId || !allCards.some((c) => c.id === selectedCardId)) {
      setSelectedCardId(allCards[0].id);
    }
  }, [allCards, selectedCardId]);

  useEffect(() => {
    if (editingCardId && editingCardId !== selectedCardId) {
      setEditingCardId(null);
      setCardDraft('');
    }
  }, [selectedCardId, editingCardId]);

  if (!content.trim() || boards.length === 0) {
    return fallbackView(content, '分卷故事卡与细纲');
  }

  const q = searchQuery.trim().toLowerCase();
  const activeCard = allCards.find((c) => c.id === selectedCardId) || allCards[0];
  const isEditingActive = Boolean(activeCard && editingCardId === activeCard.id);

  const commitCardEdit = () => {
    if (!activeCard || !onChangeContent) return;
    const next = replaceStoryCardBody(content, activeCard, cardDraft);
    onChangeContent(next, activeCard.title);
    setEditingCardId(null);
    setCardDraft('');
  };

  return (
    <div className="h-full overflow-y-auto space-y-4 pr-1 pb-4">
      {q && onClearSearch && (
        <div className="flex flex-wrap items-center justify-between gap-2 rounded-xl border border-amber-500/40 bg-amber-500/10 px-3.5 py-2 text-xs text-amber-300">
          <span>当前正按关键词「{searchQuery.trim()}」筛选故事卡</span>
          <button
            type="button"
            onClick={onClearSearch}
            className="rounded-md border border-amber-500/40 bg-slate-900 px-2 py-0.5 text-[11px] text-amber-300 hover:bg-slate-800 cursor-pointer"
          >
            清除筛选
          </button>
        </div>
      )}

      {boards.map((board) => {
        const visibleCards = q
          ? board.cards.filter((c) =>
              `${c.code} ${c.title} ${c.summary} ${c.monetizeItems.join(' ')} ${c.villainLogic} ${c.rawBody}`
                .toLowerCase()
                .includes(q)
            )
          : board.cards;
        if (visibleCards.length === 0) return null;

        return (
          <section key={board.id} className="space-y-2.5">
            <div className="px-1">
              <div className="flex items-center gap-2 text-xs font-semibold text-slate-100">
                <Layers className="w-3.5 h-3.5 text-amber-400" />
                {board.title}
              </div>
              {board.subtitle && <p className="text-[11px] text-slate-500 mt-0.5">{board.subtitle}</p>}
            </div>

            <div className="flex items-stretch gap-2 overflow-x-auto pb-2">
              {visibleCards.map((card, idx) => {
                const isSelected = activeCard?.id === card.id;
                return (
                  <div key={card.id} className="flex items-stretch gap-2 shrink-0">
                    <div
                      onClick={() => setSelectedCardId(card.id)}
                      className={`w-72 md:w-80 flex flex-col gap-2 rounded-xl border p-3.5 transition cursor-pointer ${
                        isSelected
                          ? 'border-amber-500/60 bg-slate-800/90'
                          : 'border-slate-800 bg-slate-900 hover:border-slate-700'
                      }`}
                    >
                      <div className="flex items-center justify-between gap-2">
                        <span className="rounded bg-amber-500/15 border border-amber-500/40 px-1.5 py-0.5 text-[10px] font-semibold text-amber-300">
                          故事卡 {card.code}
                        </span>
                        <div className="flex items-center gap-1.5 text-[10px] text-slate-400">
                          {card.chapterRangeText && <span>{card.chapterRangeText}</span>}
                          {card.wordTarget && <span>· {card.wordTarget}</span>}
                        </div>
                      </div>

                      <h4 className="text-xs font-semibold text-slate-100 leading-snug">{card.title}</h4>
                      {card.climaxType && (
                        <span className="self-start rounded border border-emerald-500/35 bg-emerald-500/10 px-1.5 py-0.5 text-[10px] text-emerald-400">
                          {card.climaxType}
                        </span>
                      )}
                      {card.summary && (
                        <p className="text-[11px] text-slate-300 leading-relaxed line-clamp-3">{card.summary}</p>
                      )}

                      {card.monetizeItems.length > 0 && (
                        <div className="pt-1 space-y-1">
                          <div className="text-[10px] text-slate-500">下幕变现物品</div>
                          <div className="flex flex-wrap gap-1">
                            {card.monetizeItems.slice(0, 4).map((it, i) => (
                              <span
                                key={`${card.id}-m-${i}`}
                                className="rounded border border-slate-700 bg-slate-950/60 px-1.5 py-0.5 text-[10px] text-slate-300 max-w-full truncate"
                                title={it}
                              >
                                {it}
                              </span>
                            ))}
                          </div>
                        </div>
                      )}
                    </div>
                    {idx < visibleCards.length - 1 && (
                      <div className="flex items-center justify-center text-slate-500 shrink-0">
                        <ArrowRight className="w-4 h-4" />
                      </div>
                    )}
                  </div>
                );
              })}
            </div>
          </section>
        );
      })}

      {activeCard && (
        <section className="rounded-xl border border-slate-800 bg-slate-900 overflow-hidden">
          <div className="px-4 py-2.5 border-b border-slate-800 flex flex-wrap items-center justify-between gap-2">
            <div className="flex items-center gap-2 text-xs font-semibold text-slate-100">
              <span>阶段详情：{activeCard.title}</span>
              {activeCard.chapterRangeText && (
                <span className="text-[11px] font-normal text-slate-400">{activeCard.chapterRangeText}</span>
              )}
            </div>
            <div className="flex items-center gap-2">
              {onChangeContent && !isEditingActive && (
                <button
                  type="button"
                  onClick={() => {
                    setEditingCardId(activeCard.id);
                    setCardDraft(activeCard.rawBody);
                  }}
                  className="inline-flex items-center gap-1 rounded-lg border border-slate-700 bg-slate-950 px-2.5 py-1 text-[11px] font-medium text-slate-200 hover:border-amber-500/40 hover:text-amber-300 cursor-pointer"
                >
                  <Pencil className="w-3 h-3" />
                  编辑本卡
                </button>
              )}
              {isEditingActive && (
                <>
                  <button
                    type="button"
                    onClick={() => {
                      setEditingCardId(null);
                      setCardDraft('');
                    }}
                    className="inline-flex items-center gap-1 rounded-lg border border-slate-700 bg-slate-950 px-2.5 py-1 text-[11px] text-slate-300 hover:text-slate-100 cursor-pointer"
                  >
                    <X className="w-3 h-3" />
                    取消
                  </button>
                  <button
                    type="button"
                    onClick={commitCardEdit}
                    className="inline-flex items-center gap-1 rounded-lg bg-slate-100 px-2.5 py-1 text-[11px] font-semibold text-slate-950 hover:opacity-90 cursor-pointer"
                  >
                    <Save className="w-3 h-3" />
                    应用修改
                  </button>
                </>
              )}
              {onJumpToWriter && (
                <button
                  type="button"
                  onClick={() => onJumpToWriter(activeCard.matchedChapters[0]?.id)}
                  className="inline-flex items-center gap-1 rounded-lg border border-amber-500/40 bg-amber-500/15 px-2.5 py-1 text-[11px] font-medium text-amber-300 hover:bg-amber-500/25 cursor-pointer"
                >
                  <PenTool className="w-3 h-3" />
                  去写作台推进本阶段
                </button>
              )}
            </div>
          </div>

          {outlinedChapterCount > 0 && (
            <div className="px-4 py-2 border-b border-amber-500/20 bg-amber-500/10 flex flex-wrap items-center justify-between gap-2 text-[11px] text-amber-200/95">
              <span>
                分卷大纲更新不会自动覆盖已有细纲（当前共 {chapters.length} 章，其中 {outlinedChapterCount} 章已有细纲）。如需按新分卷重写，请前往「章节与诊断」重新生成对应章纲。
              </span>
              {onJumpToChapters && (
                <button
                  type="button"
                  onClick={onJumpToChapters}
                  className="inline-flex items-center gap-1 rounded-md border border-amber-400/40 bg-amber-500/20 px-2 py-0.5 text-[11px] font-medium text-amber-100 hover:bg-amber-500/30 cursor-pointer shrink-0"
                >
                  去章节与诊断
                </button>
              )}
            </div>
          )}

          {activeCard.matchedChapters.length > 0 && (
            <div className="px-4 py-3 border-b border-slate-800 bg-slate-950/40 space-y-2">
              <div className="text-[11px] font-medium text-slate-400">
                已匹配章节清单（{activeCard.matchedChapters.length} 章）
              </div>
              <div className="grid grid-cols-1 sm:grid-cols-2 lg:grid-cols-3 gap-2">
                {activeCard.matchedChapters.map((ch) => (
                  <button
                    key={ch.id}
                    type="button"
                    onClick={() => onJumpToWriter?.(ch.id)}
                    className="flex items-center justify-between gap-2 rounded-lg border border-slate-800 bg-slate-900 px-3 py-2 text-left hover:border-amber-500/40 transition cursor-pointer"
                  >
                    <div className="min-w-0">
                      <div className="text-xs font-medium text-slate-100 truncate">
                        {formatChapterDisplayTitle(ch.chapter_num, ch.title)}
                      </div>
                      <div className="text-[10px] text-slate-500 mt-0.5">
                        {ch.word_count > 0 ? `${ch.word_count} 字` : ch.outline?.trim() ? '已有细纲' : '待写'}
                      </div>
                    </div>
                    <PenTool className="w-3.5 h-3.5 text-slate-500 shrink-0" />
                  </button>
                ))}
              </div>
            </div>
          )}

          {isEditingActive ? (
            <div className="p-3">
              <textarea
                value={cardDraft}
                onChange={(e) => setCardDraft(e.target.value)}
                onKeyDown={(e) => {
                  if ((e.ctrlKey || e.metaKey) && e.key === 'Enter') {
                    e.preventDefault();
                    commitCardEdit();
                  } else if (e.key === 'Escape') {
                    e.preventDefault();
                    setEditingCardId(null);
                    setCardDraft('');
                  }
                }}
                rows={12}
                autoFocus
                placeholder="在此直接编辑本张故事卡 Markdown 正文，不会改动其他卡片..."
                className="w-full min-h-[260px] rounded-lg border border-slate-700 bg-slate-950 p-3 text-[13px] font-mono leading-6 text-slate-100 focus:outline-none focus:border-amber-500/60"
              />
            </div>
          ) : (
            <div className="p-1">
              <MarkdownViewer content={activeCard.rawBody} />
            </div>
          )}
        </section>
      )}
    </div>
  );
}
