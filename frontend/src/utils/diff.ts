export interface DiffSegment {
  type: 'equal' | 'add' | 'del';
  text: string;
}

/**
 * Lightweight line-and-char diff for Chinese prose comparison.
 * Limits DP matrix size so even 4000-char chapters diff in <10ms.
 */
export function computeCharDiff(oldText: string, newText: string): DiffSegment[] {
  const a = Array.from(oldText.slice(0, 2500));
  const b = Array.from(newText.slice(0, 2500));
  const m = a.length;
  const n = b.length;

  // For very long texts, fallback to line-level diff for speed
  if (m * n > 400000) {
    return computeLineDiff(oldText, newText);
  }

  const dp = new Int32Array((m + 1) * (n + 1));
  const w = n + 1;
  for (let i = m - 1; i >= 0; i--) {
    for (let j = n - 1; j >= 0; j--) {
      if (a[i] === b[j]) {
        dp[i * w + j] = dp[(i + 1) * w + (j + 1)] + 1;
      } else {
        const down = dp[(i + 1) * w + j];
        const right = dp[i * w + (j + 1)];
        dp[i * w + j] = down >= right ? down : right;
      }
    }
  }

  const raw: DiffSegment[] = [];
  let i = 0;
  let j = 0;
  while (i < m && j < n) {
    if (a[i] === b[j]) {
      raw.push({ type: 'equal', text: a[i] });
      i++;
      j++;
    } else if (dp[(i + 1) * w + j] >= dp[i * w + (j + 1)]) {
      raw.push({ type: 'del', text: a[i] });
      i++;
    } else {
      raw.push({ type: 'add', text: b[j] });
      j++;
    }
  }
  while (i < m) raw.push({ type: 'del', text: a[i++] });
  while (j < n) raw.push({ type: 'add', text: b[j++] });

  return mergeSegments(raw);
}

function computeLineDiff(oldText: string, newText: string): DiffSegment[] {
  const oldLines = oldText.split('\n');
  const newLines = newText.split('\n');
  const oldSet = new Set(oldLines);
  const newSet = new Set(newLines);
  const out: DiffSegment[] = [];

  for (const l of oldLines) {
    if (!newSet.has(l) && l.trim()) {
      out.push({ type: 'del', text: l + '\n' });
    }
  }
  for (const l of newLines) {
    if (oldSet.has(l)) {
      out.push({ type: 'equal', text: l + '\n' });
    } else {
      out.push({ type: 'add', text: l + '\n' });
    }
  }
  return mergeSegments(out);
}

function mergeSegments(segs: DiffSegment[]): DiffSegment[] {
  const merged: DiffSegment[] = [];
  for (const s of segs) {
    const last = merged[merged.length - 1];
    if (last && last.type === s.type) {
      last.text += s.text;
    } else {
      merged.push({ ...s });
    }
  }
  return merged;
}

/**
 * Standard Chinese webnovel one-click auto-formatting:
 * - Strips extra blank lines
 * - Adds 2 full-width spaces (　　) to paragraph starts
 * - Normalizes basic Chinese punctuation
 */
export function formatWebnovelProse(text: string): string {
  const cleaned = text
    .replace(/\r\n/g, '\n')
    .replace(/[△▲▼▽★☆♥♡♛♕√✔✕✖✦✧※]/g, '')
    .replace(/\.{3,}/g, '……')
    .replace(/(?<!—)—(?!—)/g, '——')
    .replace(
      /(?<=[\u4e00-\u9fff，。！？；：、“”‘’（）])[^\S\r\n]+(?=[\u4e00-\u9fff，。！？；：、“”‘’（）])/g,
      '',
    );
  const lines = cleaned
    .split(/\n/)
    .map((l) => l.trim().replace(/^[　\s]+/, ''))
    .filter((l) => l.length > 0);
  const stitched: string[] = [];
  const headOrMeta = /^(?:[【\[]|[-*•・#]|第[零一二三四五六七八九十百千万两0-9]+[章节回卷集篇]\b)/;
  const startsMetaOrQuote = /^(?:[“「『【\[]|[-*•・#]|第[零一二三四五六七八九十百千万两0-9]+[章节回卷集篇]\b)/;
  for (const l of lines) {
    if (
      stitched.length > 0 &&
      /[，、]$/.test(stitched[stitched.length - 1]) &&
      !headOrMeta.test(stitched[stitched.length - 1]) &&
      !startsMetaOrQuote.test(l)
    ) {
      stitched[stitched.length - 1] += l;
    } else {
      stitched.push(l);
    }
  }
  return stitched
    .map((l) => {
      if (l.startsWith('#') || l.startsWith('——')) return l;
      return `　　${l}`;
    })
    .join('\n\n');
}

export interface DiffLineOp {
  type: 'equal' | 'add' | 'del';
  oldLineNo: number | null;
  newLineNo: number | null;
  text: string;
}

/**
 * Paragraph/line-level LCS diff for HistoryDiffModal (unified & side-by-side).
 */
export function computeParagraphDiff(oldText: string, newText: string): DiffLineOp[] {
  const a = (oldText || '').split(/\r?\n/);
  const b = (newText || '').split(/\r?\n/);
  const m = a.length;
  const n = b.length;
  if (m * n > 250000) {
    const out: DiffLineOp[] = [];
    const bSet = new Set(b);
    const aSet = new Set(a);
    a.forEach((line, idx) => {
      if (!bSet.has(line)) out.push({ type: 'del', oldLineNo: idx + 1, newLineNo: null, text: line });
    });
    b.forEach((line, idx) => {
      if (aSet.has(line)) out.push({ type: 'equal', oldLineNo: null, newLineNo: idx + 1, text: line });
      else out.push({ type: 'add', oldLineNo: null, newLineNo: idx + 1, text: line });
    });
    return out;
  }
  const w = n + 1;
  const dp = new Int32Array((m + 1) * w);
  for (let i = m - 1; i >= 0; i--) {
    for (let j = n - 1; j >= 0; j--) {
      if (a[i] === b[j]) dp[i * w + j] = dp[(i + 1) * w + (j + 1)] + 1;
      else dp[i * w + j] = Math.max(dp[(i + 1) * w + j], dp[i * w + (j + 1)]);
    }
  }
  const ops: DiffLineOp[] = [];
  let i = 0;
  let j = 0;
  while (i < m && j < n) {
    if (a[i] === b[j]) {
      ops.push({ type: 'equal', oldLineNo: i + 1, newLineNo: j + 1, text: a[i] });
      i++;
      j++;
    } else if (dp[(i + 1) * w + j] >= dp[i * w + (j + 1)]) {
      ops.push({ type: 'del', oldLineNo: i + 1, newLineNo: null, text: a[i] });
      i++;
    } else {
      ops.push({ type: 'add', oldLineNo: null, newLineNo: j + 1, text: b[j] });
      j++;
    }
  }
  while (i < m) { ops.push({ type: 'del', oldLineNo: i + 1, newLineNo: null, text: a[i] }); i++; }
  while (j < n) { ops.push({ type: 'add', oldLineNo: null, newLineNo: j + 1, text: b[j] }); j++; }
  return ops;
}
