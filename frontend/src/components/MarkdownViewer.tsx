import React, { useEffect, useMemo, useRef, useState } from 'react';

interface Props {
  content: string;
  emptyText?: string;
}

interface MarkdownSection {
  id: string;
  level: number;
  title: string;
  lines: string[];
}

function escapeRegExp(str: string): string {
  return str.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
}

function highlightText(
  text: string,
  query: string,
  activeMatchIndex: number,
  matchCounter: { current: number },
  keyPrefix: string
): React.ReactNode {
  if (!query) return text;
  const re = new RegExp(`(${escapeRegExp(query)})`, 'gi');
  const parts = text.split(re);
  if (parts.length <= 1) return text;
  return parts.map((part, idx) => {
    if (part.toLowerCase() === query.toLowerCase()) {
      const mIdx = matchCounter.current++;
      const isActive = mIdx === activeMatchIndex;
      return (
        <mark
          key={`${keyPrefix}-m-${idx}`}
          data-md-match={mIdx}
          className={
            isActive
              ? 'rounded px-0.5 bg-amber-400 text-slate-950 font-semibold ring-1 ring-amber-500'
              : 'rounded px-0.5 bg-amber-500/25 text-slate-100'
          }
        >
          {part}
        </mark>
      );
    }
    return <React.Fragment key={`${keyPrefix}-t-${idx}`}>{part}</React.Fragment>;
  });
}

function renderInline(
  raw: string,
  query: string,
  activeMatchIndex: number,
  matchCounter: { current: number },
  keyPrefix: string
): React.ReactNode[] {
  const nodes: React.ReactNode[] = [];
  // Handle <br> tags first
  const brChunks = raw.split(/<br\s*\/?>/gi);
  brChunks.forEach((chunk, bIdx) => {
    if (bIdx > 0) {
      nodes.push(<br key={`${keyPrefix}-br-${bIdx}`} />);
    }
    // Parse **bold**, *italic*, `code`, and [text](url)
    const tokenRe = /(\*\*[^*]+\*\*|`[^`]+`|\[[^\]]+\]\(https?:\/\/[^)\s]+\)|\*[^*\s][^*]*\*)/g;
    let last = 0;
    let m: RegExpExecArray | null;
    let tIdx = 0;
    while ((m = tokenRe.exec(chunk)) !== null) {
      if (m.index > last) {
        nodes.push(
          <React.Fragment key={`${keyPrefix}-${bIdx}-txt-${tIdx++}`}>
            {highlightText(chunk.slice(last, m.index), query, activeMatchIndex, matchCounter, `${keyPrefix}-${bIdx}-${tIdx}`)}
          </React.Fragment>
        );
      }
      const tok = m[0];
      if (tok.startsWith('**') && tok.endsWith('**')) {
        const inner = tok.slice(2, -2);
        nodes.push(
          <strong key={`${keyPrefix}-${bIdx}-b-${tIdx++}`} className="font-semibold text-slate-100">
            {highlightText(inner, query, activeMatchIndex, matchCounter, `${keyPrefix}-${bIdx}-b-${tIdx}`)}
          </strong>
        );
      } else if (tok.startsWith('`') && tok.endsWith('`')) {
        const inner = tok.slice(1, -1);
        nodes.push(
          <code
            key={`${keyPrefix}-${bIdx}-c-${tIdx++}`}
            className="rounded bg-slate-800/80 px-1.5 py-0.5 font-mono text-[11px] text-slate-100"
          >
            {highlightText(inner, query, activeMatchIndex, matchCounter, `${keyPrefix}-${bIdx}-c-${tIdx}`)}
          </code>
        );
      } else if (tok.startsWith('[')) {
        const lm = tok.match(/^\[([^\]]+)\]\((https?:\/\/[^)\s]+)\)$/);
        if (lm) {
          nodes.push(
            <a
              key={`${keyPrefix}-${bIdx}-a-${tIdx++}`}
              href={lm[2]}
              target="_blank"
              rel="noreferrer"
              className="underline decoration-slate-500 hover:decoration-slate-200 text-slate-100"
            >
              {highlightText(lm[1], query, activeMatchIndex, matchCounter, `${keyPrefix}-${bIdx}-a-${tIdx}`)}
            </a>
          );
        } else {
          nodes.push(highlightText(tok, query, activeMatchIndex, matchCounter, `${keyPrefix}-${bIdx}-l-${tIdx++}`));
        }
      } else if (tok.startsWith('*') && tok.endsWith('*')) {
        const inner = tok.slice(1, -1);
        nodes.push(
          <em key={`${keyPrefix}-${bIdx}-i-${tIdx++}`} className="italic text-slate-200">
            {highlightText(inner, query, activeMatchIndex, matchCounter, `${keyPrefix}-${bIdx}-i-${tIdx}`)}
          </em>
        );
      }
      last = tokenRe.lastIndex;
    }
    if (last < chunk.length) {
      nodes.push(
        <React.Fragment key={`${keyPrefix}-${bIdx}-end`}>
          {highlightText(chunk.slice(last), query, activeMatchIndex, matchCounter, `${keyPrefix}-${bIdx}-end`)}
        </React.Fragment>
      );
    }
  });
  return nodes;
}

function splitMarkdownSections(content: string): {
  titleLines: string[];
  sections: MarkdownSection[];
} {
  const rawLines = content.split(/\r?\n/);
  const titleLines: string[] = [];
  const sections: MarkdownSection[] = [];
  let current: MarkdownSection | null = null;
  let secCounter = 0;

  for (const rawLine of rawLines) {
    const trimmed = rawLine.trim();
    if (trimmed.startsWith('## ') && !trimmed.startsWith('### ')) {
      if (current) sections.push(current);
      const headingText = trimmed.slice(3).replace(/\*\*/g, '').trim();
      current = {
        id: `md-sec-${secCounter++}`,
        level: 2,
        title: headingText,
        lines: [],
      };
    } else if (current) {
      current.lines.push(rawLine);
    } else {
      titleLines.push(rawLine);
    }
  }
  if (current) sections.push(current);
  return { titleLines, sections };
}

function countQueryMatches(text: string, query: string): number {
  if (!query) return 0;
  const re = new RegExp(escapeRegExp(query), 'gi');
  const m = text.match(re);
  return m ? m.length : 0;
}

function renderBlocks(
  lines: string[],
  query: string,
  activeMatchIndex: number,
  matchCounter: { current: number },
  scopeKey: string
): React.ReactNode[] {
  const elements: React.ReactNode[] = [];
  let i = 0;

  while (i < lines.length) {
    const line = lines[i].trim();
    if (!line) {
      i++;
      continue;
    }

    // Horizontal rule
    if (/^(-{3,}|\*{3,}|_{3,})$/.test(line)) {
      elements.push(
        <div key={`${scopeKey}-hr-${i}`} className="my-2.5 border-t border-slate-800/80" />
      );
      i++;
      continue;
    }

    // Markdown Table block
    if (line.startsWith('|') && line.endsWith('|')) {
      const tableLines: string[] = [];
      while (i < lines.length && lines[i].trim().startsWith('|')) {
        tableLines.push(lines[i].trim());
        i++;
      }
      const rows = tableLines
        .filter((l) => !/^\|[\s\-:|]+\|$/.test(l))
        .map((l) =>
          l
            .slice(1, -1)
            .split('|')
            .map((cell) => cell.trim())
        );

      if (rows.length > 0) {
        const [header, ...body] = rows;
        elements.push(
          <div key={`${scopeKey}-tbl-${i}`} className="overflow-x-auto rounded-lg border border-slate-800 bg-slate-900 my-3">
            <table className="w-full text-left text-xs border-collapse">
              <thead>
                <tr className="bg-slate-950 border-b border-slate-800 text-slate-200">
                  {header.map((h, idx) => (
                    <th key={idx} className="px-3.5 py-2.5 font-semibold whitespace-nowrap">
                      {renderInline(h, query, activeMatchIndex, matchCounter, `${scopeKey}-th-${i}-${idx}`)}
                    </th>
                  ))}
                </tr>
              </thead>
              <tbody className="divide-y divide-slate-800/70">
                {body.map((r, rIdx) => (
                  <tr key={rIdx} className="hover:bg-slate-950/60 transition-colors">
                    {r.map((cell, cIdx) => (
                      <td key={cIdx} className="px-3.5 py-2.5 text-slate-300 align-top leading-relaxed">
                        {renderInline(cell, query, activeMatchIndex, matchCounter, `${scopeKey}-td-${i}-${rIdx}-${cIdx}`)}
                      </td>
                    ))}
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        );
      }
      continue;
    }

    // Headings
    if (line.startsWith('#### ')) {
      elements.push(
        <h5 key={`${scopeKey}-h4-${i}`} className="text-xs font-semibold text-slate-200 pt-2.5 pb-0.5">
          {renderInline(line.slice(5), query, activeMatchIndex, matchCounter, `${scopeKey}-h4-${i}`)}
        </h5>
      );
      i++;
      continue;
    }
    if (line.startsWith('### ')) {
      elements.push(
        <h4 key={`${scopeKey}-h3-${i}`} className="text-[13px] font-semibold text-slate-200 pt-3 pb-1 border-b border-slate-800/70">
          {renderInline(line.slice(4), query, activeMatchIndex, matchCounter, `${scopeKey}-h3-${i}`)}
        </h4>
      );
      i++;
      continue;
    }
    if (line.startsWith('## ')) {
      elements.push(
        <h3 key={`${scopeKey}-h2-${i}`} className="text-[15px] font-semibold text-slate-100 pt-4 pb-1 tracking-tight">
          {renderInline(line.slice(3), query, activeMatchIndex, matchCounter, `${scopeKey}-h2-${i}`)}
        </h3>
      );
      i++;
      continue;
    }
    if (line.startsWith('# ')) {
      elements.push(
        <h2 key={`${scopeKey}-h1-${i}`} className="text-lg font-bold text-slate-100 pb-1.5 tracking-tight">
          {renderInline(line.slice(2), query, activeMatchIndex, matchCounter, `${scopeKey}-h1-${i}`)}
        </h2>
      );
      i++;
      continue;
    }

    // Blockquote
    if (line.startsWith('> ')) {
      elements.push(
        <blockquote
          key={`${scopeKey}-bq-${i}`}
          className="border-l-2 border-slate-600 bg-slate-950/50 rounded-r-lg px-3.5 py-2 text-xs text-slate-300 leading-relaxed"
        >
          {renderInline(line.slice(2), query, activeMatchIndex, matchCounter, `${scopeKey}-bq-${i}`)}
        </blockquote>
      );
      i++;
      continue;
    }

    // Timeline node: ——[节点]—— or - ——[节点]——
    if (line.includes('——')) {
      const clean = line.replace(/^[-*]\s*/, '');
      const parts = clean.split('——').filter(Boolean);
      elements.push(
        <div key={`${scopeKey}-tl-${i}`} className="flex items-start gap-3 pl-3 border-l border-slate-700 py-1.5">
          <span className="w-2 h-2 rounded-full bg-slate-400 -ml-[16.5px] mt-1.5 shrink-0" />
          <div className="flex flex-wrap items-center gap-1.5 text-xs">
            {parts.map((p, pIdx) => (
              <span
                key={pIdx}
                className={
                  pIdx === 0
                    ? 'rounded-md bg-slate-800 px-2 py-0.5 font-medium text-slate-100'
                    : 'text-slate-300'
                }
              >
                {renderInline(p, query, activeMatchIndex, matchCounter, `${scopeKey}-tl-${i}-${pIdx}`)}
              </span>
            ))}
          </div>
        </div>
      );
      i++;
      continue;
    }

    // Key-value bullet: - **Key**：Value
    const kvMatch = line.match(/^[-*]\s*\*\*(.+?)\*\*[：:]\s*(.*)$/);
    if (kvMatch) {
      elements.push(
        <div key={`${scopeKey}-kv-${i}`} className="rounded-lg border border-slate-800 bg-slate-950/60 px-3.5 py-2.5 text-xs flex flex-wrap gap-1.5">
          <span className="font-semibold text-slate-100 shrink-0">
            {highlightText(kvMatch[1], query, activeMatchIndex, matchCounter, `${scopeKey}-kvk-${i}`)}：
          </span>
          <span className="text-slate-300 leading-relaxed">
            {renderInline(kvMatch[2], query, activeMatchIndex, matchCounter, `${scopeKey}-kvv-${i}`)}
          </span>
        </div>
      );
      i++;
      continue;
    }

    // Plain bullet
    if (line.startsWith('- ') || line.startsWith('* ')) {
      elements.push(
        <div key={`${scopeKey}-li-${i}`} className="flex items-start gap-2 text-xs text-slate-300 pl-2">
          <span className="text-slate-500 mt-0.5">•</span>
          <span className="leading-relaxed">
            {renderInline(line.slice(2), query, activeMatchIndex, matchCounter, `${scopeKey}-li-${i}`)}
          </span>
        </div>
      );
      i++;
      continue;
    }

    // Normal paragraph
    elements.push(
      <p key={`${scopeKey}-p-${i}`} className="text-[13px] text-slate-300 leading-7">
        {renderInline(line, query, activeMatchIndex, matchCounter, `${scopeKey}-p-${i}`)}
      </p>
    );
    i++;
  }

  return elements;
}

/**
 * Renders structured Chinese webnovel Markdown (headings, tables, key-value bullets,
 * blockquotes, and ——[节点]—— timelines) into clean collapsible sections with
 * in-asset keyword search and a jumpable section outline.
 */
export function MarkdownViewer({ content, emptyText = '暂无内容，可点击「AI 按龙空模板生成」或切换为「Markdown 编辑」输入。' }: Props) {
  const [searchQuery, setSearchQuery] = useState('');
  const [activeMatchIdx, setActiveMatchIdx] = useState(0);
  const [collapsedMap, setCollapsedMap] = useState<Record<string, boolean>>({});
  const containerRef = useRef<HTMLDivElement>(null);

  const trimmedQuery = searchQuery.trim();
  const { titleLines, sections } = useMemo(() => splitMarkdownSections(content || ''), [content]);

  // Reset match cursor and collapsed states when content changes significantly
  useEffect(() => {
    setActiveMatchIdx(0);
  }, [trimmedQuery, content]);

  const sectionMatchCounts = useMemo(() => {
    const map: Record<string, number> = {};
    if (!trimmedQuery) return map;
    for (const sec of sections) {
      map[sec.id] =
        countQueryMatches(sec.title, trimmedQuery) +
        countQueryMatches(sec.lines.join('\n'), trimmedQuery);
    }
    return map;
  }, [sections, trimmedQuery]);

  const totalMatches = useMemo(() => {
    if (!trimmedQuery) return 0;
    return countQueryMatches(content || '', trimmedQuery);
  }, [content, trimmedQuery]);

  // Auto-expand matching sections while searching and scroll active match into view
  useEffect(() => {
    if (!trimmedQuery || totalMatches === 0) return;
    const clampedIdx = ((activeMatchIdx % totalMatches) + totalMatches) % totalMatches;
    const el = containerRef.current?.querySelector(`[data-md-match="${clampedIdx}"]`);
    if (el instanceof HTMLElement) {
      el.scrollIntoView({ block: 'center', behavior: 'smooth' });
    }
  }, [activeMatchIdx, trimmedQuery, totalMatches, collapsedMap]);

  if (!content || !content.trim()) {
    return (
      <div className="flex-1 flex items-center justify-center rounded-xl border border-dashed border-slate-800 text-xs text-slate-500 p-8">
        {emptyText}
      </div>
    );
  }

  const allCollapsed =
    sections.length > 0 && sections.every((sec) => Boolean(collapsedMap[sec.id]));

  const toggleSection = (id: string) => {
    setCollapsedMap((prev) => ({ ...prev, [id]: !prev[id] }));
  };

  const setAllCollapsed = (collapsed: boolean) => {
    const next: Record<string, boolean> = {};
    for (const sec of sections) next[sec.id] = collapsed;
    setCollapsedMap(next);
  };

  const jumpToSection = (id: string) => {
    setCollapsedMap((prev) => ({ ...prev, [id]: false }));
    requestAnimationFrame(() => {
      const target = containerRef.current?.querySelector(`[data-md-sec="${id}"]`);
      if (target instanceof HTMLElement) {
        target.scrollIntoView({ block: 'start', behavior: 'smooth' });
      }
    });
  };

  const handleStepMatch = (delta: number) => {
    if (totalMatches === 0) return;
    // Expand any collapsed section that has matches so the target match is mounted
    if (sections.length > 0) {
      const toExpand: Record<string, boolean> = {};
      let dirty = false;
      for (const sec of sections) {
        if ((sectionMatchCounts[sec.id] || 0) > 0 && collapsedMap[sec.id]) {
          toExpand[sec.id] = false;
          dirty = true;
        }
      }
      if (dirty) setCollapsedMap((prev) => ({ ...prev, ...toExpand }));
    }
    setActiveMatchIdx((prev) => (prev + delta + totalMatches) % totalMatches);
  };

  const showToolbar = content.length >= 120 || sections.length >= 2;
  const matchCounter = { current: 0 };

  return (
    <div className="flex-1 flex flex-col min-h-0 rounded-xl border border-slate-800 bg-slate-900 overflow-hidden">
      {showToolbar && (
        <div className="shrink-0 border-b border-slate-800 bg-slate-950/70 px-4 py-2.5 space-y-2">
          <div className="flex flex-wrap items-center gap-2">
            <div className="relative flex-1 min-w-[180px] max-w-sm">
              <input
                type="text"
                value={searchQuery}
                onChange={(e) => {
                  const val = e.target.value;
                  setSearchQuery(val);
                  if (val.trim()) {
                    setCollapsedMap({});
                  }
                }}
                onKeyDown={(e) => {
                  if (e.key === 'Enter') {
                    e.preventDefault();
                    handleStepMatch(e.shiftKey ? -1 : 1);
                  } else if (e.key === 'Escape') {
                    setSearchQuery('');
                  }
                }}
                placeholder="在当前资产中搜索关键词…"
                aria-label="在当前资产中搜索关键词"
                className="w-full rounded-lg border border-slate-800 bg-slate-900 px-3 py-1.5 text-xs text-slate-100 placeholder:text-slate-500 focus:outline-none focus:border-slate-600"
              />
            </div>

            {trimmedQuery && (
              <div className="flex items-center gap-1.5 text-[11px]">
                <span className="text-slate-400 tabular-nums">
                  {totalMatches > 0 ? `${((activeMatchIdx % totalMatches) + totalMatches) % totalMatches + 1} / ${totalMatches} 处匹配` : '无匹配'}
                </span>
                <button
                  type="button"
                  onClick={() => handleStepMatch(-1)}
                  disabled={totalMatches === 0}
                  className="rounded border border-slate-800 bg-slate-900 px-2 py-1 text-slate-300 hover:bg-slate-800 disabled:opacity-40"
                >
                  上一个
                </button>
                <button
                  type="button"
                  onClick={() => handleStepMatch(1)}
                  disabled={totalMatches === 0}
                  className="rounded border border-slate-800 bg-slate-900 px-2 py-1 text-slate-300 hover:bg-slate-800 disabled:opacity-40"
                >
                  下一个
                </button>
                <button
                  type="button"
                  onClick={() => setSearchQuery('')}
                  className="rounded border border-slate-800 bg-slate-900 px-2 py-1 text-slate-400 hover:bg-slate-800"
                >
                  清空
                </button>
              </div>
            )}

            {sections.length >= 2 && (
              <div className="ml-auto flex items-center gap-1.5 text-[11px]">
                <button
                  type="button"
                  onClick={() => setAllCollapsed(!allCollapsed)}
                  className="rounded-md border border-slate-800 bg-slate-900 px-2.5 py-1 text-slate-300 hover:bg-slate-800 transition-colors"
                >
                  {allCollapsed ? '全部展开' : '全部折叠'}
                </button>
              </div>
            )}
          </div>

          {sections.length >= 2 && (
            <div className="flex flex-wrap items-center gap-1.5">
              <span className="text-[11px] text-slate-500 mr-0.5 shrink-0">目录：</span>
              {sections.map((sec) => {
                const cnt = sectionMatchCounts[sec.id] || 0;
                return (
                  <button
                    key={sec.id}
                    type="button"
                    onClick={() => jumpToSection(sec.id)}
                    className="rounded-md border border-slate-800 bg-slate-900 px-2 py-0.5 text-[11px] text-slate-300 hover:bg-slate-800 hover:text-slate-100 transition-colors max-w-[220px] truncate"
                    title={sec.title}
                  >
                    {sec.title}
                    {trimmedQuery && cnt > 0 && (
                      <span className="ml-1 rounded bg-amber-500/25 px-1 text-[10px] text-amber-200 tabular-nums">
                        {cnt}
                      </span>
                    )}
                  </button>
                );
              })}
            </div>
          )}
        </div>
      )}

      <div ref={containerRef} className="flex-1 overflow-y-auto p-6 space-y-3">
        {titleLines.length > 0 && (
          <div className="space-y-2.5">
            {renderBlocks(titleLines, trimmedQuery, activeMatchIdx, matchCounter, 'intro')}
          </div>
        )}

        {sections.map((sec) => {
          const isCollapsed = Boolean(collapsedMap[sec.id]) && !trimmedQuery;
          const cnt = sectionMatchCounts[sec.id] || 0;
          return (
            <section
              key={sec.id}
              data-md-sec={sec.id}
              className="rounded-xl border border-slate-800/90 bg-slate-950/30 overflow-hidden"
            >
              <button
                type="button"
                onClick={() => toggleSection(sec.id)}
                className="w-full flex items-center justify-between gap-2 px-4 py-2.5 bg-slate-950/60 hover:bg-slate-950 text-left transition-colors"
                aria-expanded={!isCollapsed}
              >
                <span className="text-[14px] font-semibold text-slate-100 tracking-tight truncate">
                  {highlightText(sec.title, trimmedQuery, activeMatchIdx, matchCounter, `${sec.id}-title`)}
                </span>
                <span className="flex items-center gap-2 shrink-0 text-[11px] text-slate-400">
                  {trimmedQuery && cnt > 0 && (
                    <span className="rounded bg-amber-500/25 px-1.5 py-0.5 text-[10px] text-amber-200 tabular-nums">
                      {cnt} 处
                    </span>
                  )}
                  <span>{isCollapsed ? '展开 ▸' : '收起 ▾'}</span>
                </span>
              </button>
              {!isCollapsed && (
                <div className="px-4 py-3 space-y-2.5 border-t border-slate-800/60">
                  {renderBlocks(sec.lines, trimmedQuery, activeMatchIdx, matchCounter, sec.id)}
                </div>
              )}
            </section>
          );
        })}
      </div>
    </div>
  );
}
