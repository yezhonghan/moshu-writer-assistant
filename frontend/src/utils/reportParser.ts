import type { RankBookDeconstructReport } from '../types';

export function repairAndParseJsonObject(raw: string): Record<string, unknown> | null {
  const cleaned = raw
    .replace(/<think>[\s\S]*?<\/think>/gi, '')
    .replace(/^```(?:json)?\s*/i, '')
    .replace(/\s*```$/i, '')
    .replace(/(^|\n)\s*[-*]\s+(?=")/g, '$1')
    .trim();
  const start = cleaned.indexOf('{');
  if (start === -1) return null;
  const end = cleaned.lastIndexOf('}');
  const candidate = end > start ? cleaned.slice(start, end + 1) : cleaned.slice(start);

  const tryParse = (s: string): Record<string, unknown> | null => {
    try {
      const o = JSON.parse(s);
      return o && typeof o === 'object' && !Array.isArray(o) ? (o as Record<string, unknown>) : null;
    } catch {
      return null;
    }
  };

  const direct = tryParse(candidate.replace(/,\s*([}\]])/g, '$1'));
  if (direct) return direct;

  let out = '';
  let inStr = false;
  let esc = false;
  const n = candidate.length;
  for (let i = 0; i < n; i++) {
    const ch = candidate[i];
    if (esc) {
      out += ch;
      esc = false;
      continue;
    }
    if (ch === '\\') {
      out += ch;
      esc = true;
      continue;
    }
    if (ch === '"') {
      if (!inStr) {
        inStr = true;
        out += ch;
      } else {
        let j = i + 1;
        while (
          j < n &&
          (candidate[j] === ' ' || candidate[j] === '\t' || candidate[j] === '\r' || candidate[j] === '\n')
        ) {
          j++;
        }
        if (j >= n || ',}]:'.includes(candidate[j])) {
          inStr = false;
          out += ch;
        } else {
          out += '\\"';
        }
      }
      continue;
    }
    if (inStr) {
      if (ch === '\n') out += '\\n';
      else if (ch === '\r') continue;
      else if (ch === '\t') out += '  ';
      else if (ch.charCodeAt(0) < 32) continue;
      else out += ch;
    } else {
      out += ch;
    }
  }
  const fixed = out.replace(/,\s*([}\]])/g, '$1');
  const parsed = tryParse(fixed);
  if (parsed) return parsed;

  let attempt = fixed.replace(/[, \n\t:]+$/, '');
  let sIn = false;
  let sEsc = false;
  const stack: string[] = [];
  for (let i = 0; i < attempt.length; i++) {
    const ch = attempt[i];
    if (sEsc) {
      sEsc = false;
      continue;
    }
    if (ch === '\\') {
      sEsc = true;
      continue;
    }
    if (ch === '"') {
      sIn = !sIn;
    } else if (!sIn) {
      if (ch === '{') stack.push('}');
      else if (ch === '[') stack.push(']');
      else if ((ch === '}' || ch === ']') && stack.length > 0 && stack[stack.length - 1] === ch) {
        stack.pop();
      }
    }
  }
  if (sIn) attempt += '"';
  attempt = attempt.replace(/,\s*$/, '') + stack.reverse().join('');
  attempt = attempt.replace(/,\s*([}\]])/g, '$1');
  const closedParsed = tryParse(attempt);
  if (closedParsed) return closedParsed;

  // Field-level anchor fallback for severely malformed deconstruct JSON
  const fieldKeys = [
    'summary_verdict',
    'commercial_packaging',
    'title_formula',
    'logline',
    'target_audience',
    'goldfinger_grade',
    'goldfinger_loop',
    'golden_three_chapters',
    'ch1',
    'ch2',
    'ch3',
    'chapter_beats',
    'pacing_and_expectation',
    'climax_cycle',
    'expectation_ladder',
    'reaction_chain',
    'style_dna_rules',
    'scene_style_dna',
    'reusable_formulas',
    'world_and_characters',
    'protagonist_profile',
    'world_hook',
  ];
  const containerKeys = new Set([
    'commercial_packaging',
    'golden_three_chapters',
    'pacing_and_expectation',
    'scene_style_dna',
    'world_and_characters',
  ]);
  const anchors: { start: number; valStart: number; key: string }[] = [];
  for (const k of fieldKeys) {
    const re = new RegExp(`"${k}"\\s*:`, 'g');
    let m: RegExpExecArray | null;
    while ((m = re.exec(cleaned)) !== null) {
      anchors.push({ start: m.index, valStart: m.index + m[0].length, key: k });
    }
  }
  if (anchors.length > 0) {
    anchors.sort((a, b) => a.start - b.start);
    const extracted: Record<string, string> = {};
    for (let idx = 0; idx < anchors.length; idx++) {
      const { valStart, key } = anchors[idx];
      if (containerKeys.has(key)) continue;
      const valEnd = idx + 1 < anchors.length ? anchors[idx + 1].start : cleaned.length;
      let seg = cleaned.slice(valStart, valEnd).trim();
      seg = seg.replace(/[\s,}\]]+$/, '').trim();
      if (seg.startsWith('"')) seg = seg.slice(1);
      if (seg.endsWith('"')) seg = seg.slice(0, -1);
      seg = seg.replace(/\\"/g, '"').replace(/\\n/g, '\n').trim();
      if (seg) extracted[key] = seg;
    }
    if (extracted.summary_verdict || extracted.logline || extracted.ch1) {
      const resObj: Record<string, unknown> = {
        chapter_beats: [],
        reusable_formulas: [],
      };
      if (extracted.summary_verdict) resObj.summary_verdict = extracted.summary_verdict;
      const pkg: Record<string, string> = {};
      for (const k of ['title_formula', 'logline', 'target_audience', 'goldfinger_grade', 'goldfinger_loop']) {
        if (extracted[k]) pkg[k] = extracted[k];
      }
      if (Object.keys(pkg).length > 0) resObj.commercial_packaging = pkg;
      const g3: Record<string, string> = {};
      for (const k of ['ch1', 'ch2', 'ch3']) {
        if (extracted[k]) g3[k] = extracted[k];
      }
      if (Object.keys(g3).length > 0) resObj.golden_three_chapters = g3;
      const pacing: Record<string, string> = {};
      for (const k of ['climax_cycle', 'expectation_ladder', 'reaction_chain']) {
        if (extracted[k]) pacing[k] = extracted[k];
      }
      if (Object.keys(pacing).length > 0) resObj.pacing_and_expectation = pacing;
      if (extracted.reusable_formulas) {
        const rawRf = extracted.reusable_formulas.replace(/^\[/, '').replace(/\]$/, '');
        resObj.reusable_formulas = rawRf
          .split(/"\s*,\s*"|\n+/)
          .map((s) => s.trim().replace(/^["']|["']$/g, ''))
          .filter(Boolean);
      }
      return resObj;
    }
  }
  return null;
}

export function parseReportJson(raw?: string): RankBookDeconstructReport | null {
  if (!raw || !raw.trim()) return null;
  let obj: Record<string, unknown> | null = null;
  try {
    const parsed = JSON.parse(raw);
    if (parsed && typeof parsed === 'object') {
      obj = parsed as Record<string, unknown>;
    }
  } catch {
    obj = repairAndParseJsonObject(raw);
  }
  if (!obj) return null;
  if (
    typeof obj.raw_markdown === 'string' &&
    obj.raw_markdown.includes('{') &&
    (obj.raw_markdown.includes('"summary_verdict"') || obj.raw_markdown.includes('"commercial_packaging"'))
  ) {
    const healed = repairAndParseJsonObject(obj.raw_markdown);
    if (healed && (healed.summary_verdict || healed.commercial_packaging)) {
      const { raw_markdown: _omit, ...rest } = obj;
      return { ...rest, ...healed } as unknown as RankBookDeconstructReport;
    }
  }
  return obj as unknown as RankBookDeconstructReport;
}

export function sourceModeLabel(mode?: string): string {
  if (mode === 'local_rag_fulltext') return '本地全文精拆';
  if (mode === 'online_free_chapters') return '在线免费章实拆';
  if (mode === 'metadata_only') return '商业元数据推演';
  return '待拆解';
}

export function confidenceBadge(mode?: string): { label: string; cls: string } {
  if (mode === 'local_rag_fulltext') {
    return { label: '高置信·全文实拆', cls: 'border-emerald-500/30 bg-emerald-500/10 text-emerald-400' };
  }
  if (mode === 'online_free_chapters') {
    return { label: '中置信·免费章实拆', cls: 'border-sky-500/30 bg-sky-500/10 text-sky-400' };
  }
  return { label: '低置信·元数据推演', cls: 'border-amber-500/30 bg-amber-500/10 text-amber-400' };
}
