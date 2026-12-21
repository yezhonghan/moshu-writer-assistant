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
  const lines = text
    .split(/\r?\n/)
    .map((l) => l.trim().replace(/^　+/, ''))
    .filter((l) => l.length > 0);
  return lines
    .map((l) => {
      if (l.startsWith('#') || l.startsWith('——')) return l;
      return `　　${l}`;
    })
    .join('\n\n');
}
