import React from 'react';

interface Props {
  content: string;
  emptyText?: string;
}

/**
 * Renders structured Chinese webnovel Markdown (headings, tables, key-value bullets,
 * and ——[节点]—— timelines) into clean visual cards without external dependencies.
 */
export function MarkdownViewer({ content, emptyText = '暂无内容，可点击「AI 按龙空模板生成」或切换为「Markdown 编辑」输入。' }: Props) {
  if (!content || !content.trim()) {
    return (
      <div className="flex-1 flex items-center justify-center rounded-xl border border-dashed border-slate-800 text-xs text-slate-500 p-8">
        {emptyText}
      </div>
    );
  }

  const lines = content.split(/\r?\n/);
  const elements: React.ReactNode[] = [];
  let i = 0;

  while (i < lines.length) {
    const line = lines[i].trim();
    if (!line) {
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
          <div key={`tbl-${i}`} className="overflow-x-auto rounded-lg border border-slate-800 bg-slate-900 my-3">
            <table className="w-full text-left text-xs border-collapse">
              <thead>
                <tr className="bg-slate-950 border-b border-slate-800 text-slate-200">
                  {header.map((h, idx) => (
                    <th key={idx} className="px-3.5 py-2.5 font-semibold whitespace-nowrap">
                      {h}
                    </th>
                  ))}
                </tr>
              </thead>
              <tbody className="divide-y divide-slate-800/70">
                {body.map((r, rIdx) => (
                  <tr key={rIdx} className="hover:bg-slate-950/60 transition-colors">
                    {r.map((cell, cIdx) => (
                      <td key={cIdx} className="px-3.5 py-2.5 text-slate-300 align-top leading-relaxed">
                        {cell}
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
    if (line.startsWith('### ')) {
      elements.push(
        <h4 key={`h3-${i}`} className="text-[13px] font-semibold text-slate-200 pt-3 pb-1 border-b border-slate-800/70">
          {line.slice(4)}
        </h4>
      );
      i++;
      continue;
    }
    if (line.startsWith('## ')) {
      elements.push(
        <h3 key={`h2-${i}`} className="text-[15px] font-semibold text-slate-100 pt-4 pb-1 tracking-tight">
          {line.slice(3)}
        </h3>
      );
      i++;
      continue;
    }
    if (line.startsWith('# ')) {
      elements.push(
        <h2 key={`h1-${i}`} className="text-lg font-bold text-slate-100 pb-1.5 tracking-tight">
          {line.slice(2)}
        </h2>
      );
      i++;
      continue;
    }

    // Timeline node: ——[节点]—— or - ——[节点]——
    if (line.includes('——')) {
      const clean = line.replace(/^[-*]\s*/, '');
      const parts = clean.split('——').filter(Boolean);
      elements.push(
        <div key={`tl-${i}`} className="flex items-start gap-3 pl-3 border-l border-slate-700 py-1.5">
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
                {p}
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
        <div key={`kv-${i}`} className="rounded-lg border border-slate-800 bg-slate-950/60 px-3.5 py-2.5 text-xs flex flex-wrap gap-1.5">
          <span className="font-semibold text-slate-100 shrink-0">{kvMatch[1]}：</span>
          <span className="text-slate-300 leading-relaxed">{kvMatch[2]}</span>
        </div>
      );
      i++;
      continue;
    }

    // Plain bullet
    if (line.startsWith('- ') || line.startsWith('* ')) {
      elements.push(
        <div key={`li-${i}`} className="flex items-start gap-2 text-xs text-slate-300 pl-2">
          <span className="text-slate-500 mt-0.5">•</span>
          <span className="leading-relaxed">{line.slice(2).replace(/\*\*/g, '')}</span>
        </div>
      );
      i++;
      continue;
    }

    // Normal paragraph
    elements.push(
      <p key={`p-${i}`} className="text-[13px] text-slate-300 leading-7">
        {line.replace(/\*\*/g, '')}
      </p>
    );
    i++;
  }

  return <div className="flex-1 overflow-y-auto rounded-xl border border-slate-800 bg-slate-900 p-6 space-y-2.5">{elements}</div>;
}
