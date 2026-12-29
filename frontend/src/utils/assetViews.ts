/**
 * Zero-token Markdown structure parsers for ProjectAssetsView hybrid views:
 * - world_bible -> hierarchical heading tree (H1/H2/H3)
 * - character_matrix -> character cards (card headings + role-pool tables)
 * - total_outline -> volume-aligned parallel lanes (天线 vs 地线 / 三线并行)
 * - volume_outlines -> chained story cards (故事卡 A -> B -> C) + matched chapters
 *
 * All parsers fail gracefully and return empty collections when Markdown does
 * not match expected structure, allowing the UI to fall back to MarkdownViewer.
 */
import type { Chapter } from '../types';

export interface WikiTreeNode {
  id: string;
  title: string;
  level: 1 | 2 | 3;
  body: string;
  fullText: string;
  children: WikiTreeNode[];
  /** 0-based line index of heading line in normalized \n markdown */
  startLine: number;
  /** 0-based line index where section body begins (after heading) */
  bodyStartLine: number;
  /** 0-based exclusive end line of this node's own body (before first child or next heading) */
  endLine: number;
}

export interface CharacterCardData {
  id: string;
  name: string;
  role: string;
  stance: string;
  summary: string;
  personality: string;
  tone: string;
  relations: string[];
  structuredFields?: Array<{ label: string; value: string }>;
  rawBody: string;
  isProtagonist: boolean;
  isCore: boolean;
  source: 'heading' | 'table';
  sourceStartLine: number;
  bodyStartLine: number;
  sourceEndLine: number;
  tableHeaders?: string[];
  tableCells?: string[];
}

export interface OutlineLaneField {
  label: string;
  value: string;
}

export interface OutlineLaneSection {
  title: string;
  timeLayer?: string;
  fields?: OutlineLaneField[];
  content: string;
}

export interface OutlineExtraSection {
  title: string;
  markdown: string;
}

export interface VolumeLaneLineRef {
  lineIndex: number;
  kind: 'sky_reveal' | 'ground' | 'three_line' | 'six_col' | 'other';
  headers: string[];
}

export interface VolumeLaneItem {
  id: string;
  volumeLabel: string;
  mapLabel: string;
  powerLevel: string;
  skyLine: string;
  groundLine: string;
  resourceGate: string;
  statusShift: string;
  hook: string;
  extraNotes: string;
  rawText: string;
  sourceLineRefs: VolumeLaneLineRef[];
}

export interface TotalOutlineParsed {
  headerNotes: string;
  skySections: OutlineLaneSection[];
  volumes: VolumeLaneItem[];
  extraSections: OutlineExtraSection[];
  hasStructuredData: boolean;
}

export interface StoryCardItem {
  id: string;
  code: string;
  title: string;
  chapterRangeText: string;
  startChapter: number | null;
  endChapter: number | null;
  wordTarget: string;
  climaxType: string;
  summary: string;
  monetizeItems: string[];
  villainLogic: string;
  rawBody: string;
  matchedChapters: Chapter[];
  startLine: number;
  bodyStartLine: number;
  endLine: number;
}

export interface VolumeStoryBoard {
  id: string;
  title: string;
  subtitle: string;
  cards: StoryCardItem[];
}

function cleanMd(input: string): string {
  return (input || '')
    .replace(/\*\*/g, '')
    .replace(/`/g, '')
    .replace(/<br\s*\/?>/gi, '；')
    .replace(/\s+/g, ' ')
    .trim();
}

function stripDividerLines(text: string): string {
  return text
    .split(/\r?\n/)
    .filter((ln) => !/^\s*[-*_]{3,}\s*$/.test(ln))
    .join('\n')
    .trim();
}

function isTableSeparator(line: string): boolean {
  return /^\|[\s\-:|]+\|$/.test(line.trim());
}

function parseTableRow(line: string): string[] {
  return line
    .trim()
    .replace(/^\|/, '')
    .replace(/\|$/, '')
    .split('|')
    .map((c) => c.trim());
}

function slugId(prefix: string, index: number, title: string): string {
  const safe = title.replace(/[^\u4e00-\u9fa5A-Za-z0-9]+/g, '-').replace(/^-|-$/g, '').slice(0, 24);
  return `${prefix}-${index}-${safe || 'item'}`;
}

/** 1) world_bible -> Hierarchical Wiki tree (H1/H2/H3) */
export function parseWorldBibleTree(markdown: string): WikiTreeNode[] {
  const src = (markdown || '').replace(/\r\n/g, '\n').trim();
  if (!src) return [];

  const lines = src.split('\n');
  const roots: WikiTreeNode[] = [];
  const stack: WikiTreeNode[] = [];
  let seq = 0;

  const ensureNode = (level: 1 | 2 | 3, title: string, lineIdx: number): WikiTreeNode => {
    seq += 1;
    const node: WikiTreeNode = {
      id: slugId('wiki', seq, title),
      title: cleanMd(title) || `章节 ${seq}`,
      level,
      body: '',
      fullText: '',
      children: [],
      startLine: lineIdx,
      bodyStartLine: lineIdx + 1,
      endLine: lines.length,
    };
    while (stack.length > 0 && stack[stack.length - 1].level >= level) {
      stack.pop();
    }
    if (stack.length === 0) {
      roots.push(node);
    } else {
      stack[stack.length - 1].children.push(node);
    }
    stack.push(node);
    return node;
  };

  let cur: WikiTreeNode | null = null;
  let preamble: string[] = [];

  for (let i = 0; i < lines.length; i += 1) {
    const raw = lines[i];
    const hm = raw.match(/^(#{1,3})\s+(.+?)\s*$/);
    if (hm) {
      if (cur) {
        cur.endLine = i;
      }
      const level = hm[1].length as 1 | 2 | 3;
      cur = ensureNode(level, hm[2], i);
      if (preamble.length > 0 && !cur.body) {
        const pre = stripDividerLines(preamble.join('\n'));
        if (pre) cur.body = pre;
        preamble = [];
      }
      continue;
    }
    if (/^\s*[-*_]{3,}\s*$/.test(raw)) continue;
    if (cur) {
      cur.body += (cur.body ? '\n' : '') + raw;
    } else {
      preamble.push(raw);
    }
  }
  if (cur) {
    cur.endLine = lines.length;
  }

  if (roots.length === 0) {
    const cleaned = stripDividerLines(src);
    if (!cleaned) return [];
    return [{ id: 'wiki-1-root', title: '总览', level: 1, body: cleaned, fullText: cleaned, children: [], startLine: 0, bodyStartLine: 0, endLine: lines.length }];
  }

  const finalize = (node: WikiTreeNode): string => {
    node.body = node.body.trim();
    const childTexts = node.children.map(finalize).join('\n');
    node.fullText = `${node.title}\n${node.body}\n${childTexts}`.toLowerCase();
    return node.fullText;
  };
  roots.forEach(finalize);
  return roots;
}

export function countWikiNodes(nodes: WikiTreeNode[]): number {
  return nodes.reduce((acc, n) => acc + 1 + countWikiNodes(n.children), 0);
}

/** 2) character_matrix -> Character cards (supports heading cards + role-pool tables with clean dedupe) */
const NON_CHAR_HEADING_RE = /(?:人设总纲|核心角色卡|角色池|关系网|关系总览|人物关系|关系边清单|出场表|附录|说明|总览|写作前先查|反派矩阵|配角池|阵营总表|引路人预埋)/;
const ROLE_PREFIX_RE = /^(?:核心|主要|关键|阶段|终极|幕后|主角|女主|男主|女配|男配|反派|配角|长辈|引路人|师父|盟友|死敌|对手|中立|正方|反方|中方|女[一二三四五六七八九十\d]|第[一二三四五六七八九十\d]+|[①②③④⑤⑥⑦⑧⑨⑩/\s])+$/;
const JUNK_REL_CHIP_RE = /^(?:[—\-–_~·\s]+|无|暂无|待定|未知|略|四阶关系|当前关系阶段|牵出源头|关系|无备注|—（主角）)$/;

function normalizeCharKey(name: string): string {
  return (name || '').replace(/[·・•\s（）()]/g, '').toLowerCase();
}

function splitOutsideParens(input: string, sepChars = /[；;、,，]/): string[] {
  const out: string[] = [];
  let buf = '';
  let depth = 0;
  for (let i = 0; i < input.length; i += 1) {
    const ch = input[i];
    if (ch === '（' || ch === '(') {
      depth += 1;
      buf += ch;
    } else if (ch === '）' || ch === ')') {
      depth = Math.max(0, depth - 1);
      buf += ch;
    } else if (depth === 0 && sepChars.test(ch)) {
      const part = buf.trim();
      if (part) out.push(part);
      buf = '';
    } else {
      buf += ch;
    }
  }
  const tail = buf.trim();
  if (tail) out.push(tail);
  return out;
}

function isJunkRelationChip(chip: string): boolean {
  const c = cleanMd(chip);
  if (!c || c.length < 2) return true;
  if (JUNK_REL_CHIP_RE.test(c)) return true;
  if (/^[—\-–_~]+$/.test(c)) return true;
  return false;
}

function extractCharNameFromHeading(rawHeading: string): { name: string; role: string } | null {
  let h = cleanMd(rawHeading);
  if (!h || NON_CHAR_HEADING_RE.test(h)) return null;
  // Strip leading section numbers like "1.2 ", "2 ", "一、"
  h = h.replace(/^(?:\d+(?:\.\d+)*\s*[、.．]?\s*|[一二三四五六七八九十]+[、.．]\s*|[①②③④⑤⑥⑦⑧⑨⑩]+\s*)/, '').trim();

  // Extract trailing parenthetical title FIRST so inner '·' never corrupts the name
  let parenRole = '';
  const trailingParenM = h.match(/^(.+?)\s*[（(]([^）)]+)[）)]\s*$/);
  if (trailingParenM) {
    h = trailingParenM[1].trim();
    parenRole = trailingParenM[2].trim();
  }

  // Only split on '·' if the LEFT side is a role prefix (e.g. "主角·秦朗"),
  // preserving Western/fantasy names like "霍峥·沃伦", "巴洛·格雷", "苏绮·林"
  const parts = h.split('·').map((p) => p.trim()).filter(Boolean);
  if (parts.length >= 2 && ROLE_PREFIX_RE.test(parts[0])) {
    const name = parts.slice(1).join('·').trim();
    const role = [parts[0], parenRole].filter(Boolean).join('｜');
    if (name.length >= 2 && name.length <= 16 && !/^\d+$/.test(name)) {
      return { name, role };
    }
  }

  const cleanedName = h.trim();
  if (/^[\u4e00-\u9fa5A-Za-z·・•]{2,16}$/.test(cleanedName)) {
    return { name: cleanedName, role: parenRole };
  }
  return null;
}

function inferStanceBadge(text: string): string {
  const s = text || '';
  if (/(死敌|敌对|反派|恶魔|血魔|半敌对)/.test(s)) return '敌对';
  if (/(盟友|亲友|恩人|师徒|伙伴|核心女主|女主|商道合作|正方|损友|相知|同盟)/.test(s)) return '盟友';
  if (/(中方|中立|利益|交易|灰)/.test(s)) return '中立';
  return '';
}

function extractRelationChips(text: string, selfName: string): string[] {
  const chips: string[] = [];
  const seen = new Set<string>();
  const add = (val: string) => {
    const v = cleanMd(val).slice(0, 18);
    if (!v || v === selfName || seen.has(v) || isJunkRelationChip(v)) return;
    seen.add(v);
    chips.push(v);
  };

  for (const m of text.matchAll(/(?:与|和|对)([\u4e00-\u9fa5·]{2,6})(?:为敌|结盟|合作|欠|交易|师徒)/g)) {
    add(m[0].replace(/^(?:与|和|对)/, ''));
  }
  for (const m of text.matchAll(/([\u4e00-\u9fa5·]{2,6})\s*(?:->|→)\s*([\u4e00-\u9fa5·]{2,6})/g)) {
    if (m[1] === selfName) add(`→ ${m[2]}`);
    else if (m[2] === selfName) add(`${m[1]} →`);
  }
  return chips.slice(0, 5);
}

function shortColLabel(header: string): string {
  const h = cleanMd(header);
  if (/牵出源头|关联对象|关系锚点|来源/.test(h)) return '关联';
  if (/当前关系阶段|关系阶段|阶段/.test(h)) return '阶段';
  if (/战力锚定|战力|实力|境界/.test(h)) return '战力';
  if (/下一次复出|藏着用|节点|作用|功能/.test(h)) return '节点';
  if (/立场|阵营/.test(h)) return '阵营';
  if (/定位|身份/.test(h)) return '定位';
  return h.replace(/[（(].*?[）)]/g, '').trim().slice(0, 6) || h.slice(0, 6);
}

export function parseCharacterCards(markdown: string): CharacterCardData[] {
  const src = (markdown || '').replace(/\r\n/g, '\n').trim();
  if (!src) return [];

  const cards: CharacterCardData[] = [];
  const cardByKey = new Map<string, CharacterCardData>();
  const allLines = src.split('\n');

  // Pass 1: H3 (or H4) character card blocks with exact line offsets
  const headingPositions: number[] = [];
  for (let i = 0; i < allLines.length; i += 1) {
    if (/^#{3,4}\s+/.test(allLines[i])) headingPositions.push(i);
  }
  let seq = 0;
  for (let hi = 0; hi < headingPositions.length; hi += 1) {
    const startLine = headingPositions[hi];
    let endLine = hi + 1 < headingPositions.length ? headingPositions[hi + 1] : allLines.length;
    for (let k = startLine + 1; k < endLine; k += 1) {
      if (/^#{1,2}\s+/.test(allLines[k])) {
        endLine = k;
        break;
      }
    }
    const headerLine = allLines[startLine];
    const m = headerLine.match(/^#{3,4}\s+(.+?)\s*$/);
    if (!m) continue;
    const parsed = extractCharNameFromHeading(m[1]);
    if (!parsed) continue;
    const key = normalizeCharKey(parsed.name);
    if (!key || cardByKey.has(key)) continue;
    const bodyText = allLines.slice(startLine + 1, endLine).join('\n');
    const rawBody = stripDividerLines(bodyText);
    if (!rawBody) continue;

    let isProtagonist = /(?:^|[｜|（(])\s*主角\s*(?:$|[｜|）)])/.test(parsed.role);
    let stance = isProtagonist ? '主角' : inferStanceBadge(parsed.role);
    let summary = '';
    let personality = '';
    let tone = '';
    const rels: string[] = [];

    for (const line of rawBody.split('\n')) {
      const t = line.trim();
      if (!t.startsWith('|') || isTableSeparator(t)) continue;
      const cells = parseTableRow(t);
      if (cells.length < 2) continue;
      const k = cleanMd(cells[0]);
      const v = cleanMd(cells.slice(1).join('｜'));
      if (!v || k === '人设项' || k === '项目') continue;
      if (/阵营|定位|立场/.test(k)) {
        if (/(?:^|[｜|\s])主角(?:$|[｜|\s])/.test(v)) {
          isProtagonist = true;
          stance = '主角';
        } else if (!stance) {
          stance = inferStanceBadge(v) || v.slice(0, 10);
        }
        if (!summary) summary = v;
      } else if (/性格|决策|反差|类型模型/.test(k)) {
        if (!personality) personality = v.slice(0, 96);
        const toneM = v.match(/说话节奏[：:]([^。；]+)/);
        if (toneM && !tone) tone = toneM[1].trim().slice(0, 48);
      } else if (/基本信息|身世|核心动机/.test(k)) {
        if (!summary) summary = v.slice(0, 96);
      } else if (/关系|羁绊|仇怨|恩怨/.test(k)) {
        for (const piece of splitOutsideParens(v, /[；;、,，]/)) {
          if (!isJunkRelationChip(piece)) rels.push(piece.slice(0, 24));
        }
      }
    }

    if (!summary) {
      const firstLine = rawBody
        .split('\n')
        .map((l) => cleanMd(l))
        .find((l) => l && !l.startsWith('|') && !l.startsWith('#'));
      summary = (firstLine || '').slice(0, 100);
    }

    const combinedRels = [...rels, ...extractRelationChips(rawBody, parsed.name)]
      .filter((c) => !isJunkRelationChip(c))
      .slice(0, 5);
    seq += 1;
    const card: CharacterCardData = {
      id: slugId('char', seq, parsed.name),
      name: parsed.name,
      role: parsed.role || (isProtagonist ? '主角' : '核心角色'),
      stance: stance || '核心',
      summary,
      personality,
      tone,
      relations: combinedRels,
      rawBody,
      isProtagonist,
      isCore: true,
      source: 'heading',
      sourceStartLine: startLine,
      bodyStartLine: startLine + 1,
      sourceEndLine: endLine,
    };
    cardByKey.set(key, card);
    cards.push(card);
  }

  // Pass 2: Role-pool Markdown tables (| 角色名 | 牵出源头 | 当前关系阶段 | ... |)
  let activeHeaders: string[] = [];
  for (let i = 0; i < allLines.length; i += 1) {
    const t = allLines[i].trim();
    if (!t.startsWith('|') || !t.endsWith('|')) {
      activeHeaders = [];
      continue;
    }
    if (isTableSeparator(t)) continue;
    const rawCells = parseTableRow(t);
    const cells = rawCells.map(cleanMd);
    if (
      cells.length >= 2 &&
      /^(?:姓名|角色|人物|名字|角色名)$/.test(cells[0]) &&
      cells.some((c) => /立场|阵营|定位|关系|作用|功能|牵出|战力|源头/.test(c))
    ) {
      activeHeaders = cells;
      continue;
    }
    if (activeHeaders.length === 0) continue;
    const rawName = (cells[0] || '').replace(/[（(].*?[）)]$/, '').trim();
    if (!rawName || rawName.length < 2 || rawName.length > 16) continue;
    if (/^(?:姓名|角色|人物|项目|人设项|阶段|卷)$/.test(rawName)) continue;

    const getCol = (re: RegExp) => {
      const idx = activeHeaders.findIndex((h) => re.test(h));
      return idx >= 0 && cells[idx] ? cells[idx] : '';
    };
    const anchorVal = getCol(/牵出源头|关联对象|关系锚点|来源/);
    const relVal = getCol(/当前关系阶段|关系阶段|关系|互动|羁绊/);
    const powerVal = getCol(/战力锚定|战力|实力|境界/);
    const roleVal = getCol(/身份|定位|类型|职能|作用/);
    const stanceVal = getCol(/立场|阵营/);
    const nodeVal = getCol(/复出|藏着用|节点|特征|简介|说明|动机|功能|利益|冲突/);

    const structuredFields: Array<{ label: string; value: string }> = [];
    for (let ci = 1; ci < activeHeaders.length; ci += 1) {
      const val = cells[ci] || '';
      if (!val || /^[—\-–_~]+$/.test(val)) continue;
      structuredFields.push({ label: shortColLabel(activeHeaders[ci]), value: val });
    }

    const rowChips = [relVal]
      .flatMap((s) => splitOutsideParens(s, /[；;、,，]/))
      .map((s) => s.trim())
      .filter((c) => !isJunkRelationChip(c))
      .slice(0, 4);

    // Guard: ONLY mark a row as 主角 when its self-role explicitly says （主角） (e.g. "—（主角）"),
    // NEVER because 牵出源头 says "主角（第一笔原石交易）" (which means "connected to the protagonist")!
    const isSelfProtagonist =
      /^[—\-–\s]*[（(]主角[）)]$/.test(anchorVal) ||
      /(?:^|[｜|\s（(])主角(?:$|[｜|\s）)])/.test(roleVal) ||
      /(?:^|[｜|\s（(])主角(?:$|[｜|\s）)])/.test(stanceVal);

    const key = normalizeCharKey(rawName);
    const existing = cardByKey.get(key);
    if (existing) {
      // Merge table row info into existing core card WITHOUT duplicating!
      if (!existing.structuredFields && structuredFields.length > 0) {
        existing.structuredFields = structuredFields;
      }
      if (isSelfProtagonist) {
        existing.isProtagonist = true;
        existing.stance = '主角';
      }
      const mergedRels = [...existing.relations];
      for (const rc of rowChips) {
        if (!mergedRels.includes(rc)) mergedRels.push(rc);
      }
      existing.relations = mergedRels.filter((c) => !isJunkRelationChip(c)).slice(0, 5);
      continue;
    }

    const stanceSource = `${stanceVal} ${roleVal} ${relVal}`;
    const stance = isSelfProtagonist
      ? '主角'
      : inferStanceBadge(stanceSource) || stanceVal.slice(0, 8) || '配角';

    const labeledSummary = structuredFields
      .slice(0, 2)
      .map((f) => `${f.label}：${f.value}`)
      .join(' ｜ ');

    seq += 1;
    const card: CharacterCardData = {
      id: slugId('char', seq, rawName),
      name: rawName,
      role: roleVal || stanceVal || (powerVal ? powerVal.slice(0, 24) : '角色池'),
      stance,
      summary: (labeledSummary || nodeVal || cells.slice(1).filter(Boolean).join('；')).slice(0, 120),
      personality: getCol(/性格|特点|反差/).slice(0, 80),
      tone: getCol(/口癖|语气|说话/).slice(0, 40),
      relations: rowChips,
      structuredFields,
      rawBody: activeHeaders.map((h, idx) => `- **${h}**：${cells[idx] || '—'}`).join('\n'),
      isProtagonist: isSelfProtagonist,
      isCore: false,
      source: 'table',
      sourceStartLine: i,
      bodyStartLine: i,
      sourceEndLine: i + 1,
      tableHeaders: [...activeHeaders],
      tableCells: rawCells,
    };
    cardByKey.set(key, card);
    cards.push(card);
  }

  return cards;
}

function parseVolOrStageRow(label: string, isStageTable: boolean): { key: string; mapLabel: string; powerHint: string } | null {
  const cleaned = cleanMd(label);
  if (!cleaned) return null;
  const volMatch = cleaned.match(/^(卷[一二三四五六七八九十\d]+|第[一二三四五六七八九十\d]+卷)(?:\s*[·:：\-—]?\s*(.*))?$/);
  if (volMatch) {
    return { key: volMatch[1], mapLabel: (volMatch[2] || '').trim(), powerHint: '' };
  }
  const stageMatch = cleaned.match(/^(阶段[一二三四五六七八九十\d]+|第[一二三四五六七八九十\d]+阶段)(?:\s*([·:：\-—])\s*(.*))?$/);
  if (stageMatch) {
    const sep = stageMatch[2] || '';
    const tail = (stageMatch[3] || '').trim();
    const isPowerHint = sep === ':' || sep === '：' || /级|境|刻度|觉醒|圣域|神/.test(tail);
    return {
      key: stageMatch[1],
      mapLabel: isPowerHint ? '' : tail,
      powerHint: isPowerHint ? tail : '',
    };
  }
  if (isStageTable) {
    const numMatch = cleaned.match(/^([一二三四五六七八九十]+)(?:\s*[·:：\-—]\s*(.*))?$/);
    if (numMatch) {
      return {
        key: `阶段${numMatch[1]}`,
        mapLabel: (numMatch[2] || '').trim(),
        powerHint: '',
      };
    }
  }
  return null;
}

/** 3) total_outline -> Volume/Stage-aligned parallel lanes (天线 vs 地线 / 三线并行) + extraSections */
export function parseTotalOutlineLanes(markdown: string): TotalOutlineParsed {
  const src = (markdown || '').replace(/\r\n/g, '\n').trim();
  if (!src) return { headerNotes: '', skySections: [], volumes: [], extraSections: [], hasStructuredData: false };

  const headerNotesMatch = src.match(/^>[^\n]+(?:\n>[^\n]+)*/m);
  const headerNotesRaw = headerNotesMatch ? headerNotesMatch[0].trim() : '';
  const headerNotes = headerNotesMatch ? cleanMd(headerNotesMatch[0].replace(/^>\s?/gm, '')) : '';

  const skySections: OutlineLaneSection[] = [];
  const volumeMap = new Map<string, VolumeLaneItem>();
  const ensureVol = (key: string, mapLabel: string): VolumeLaneItem => {
    let item = volumeMap.get(key);
    if (!item) {
      item = {
        id: slugId('vol', volumeMap.size + 1, key),
        volumeLabel: key,
        mapLabel,
        powerLevel: '',
        skyLine: '',
        groundLine: '',
        resourceGate: '',
        statusShift: '',
        hook: '',
        extraNotes: '',
        rawText: '',
        sourceLineRefs: [],
      };
      volumeMap.set(key, item);
    } else if (!item.mapLabel && mapLabel) {
      item.mapLabel = mapLabel;
    }
    return item;
  };

  // Preserve unparsed sections/tables/notes so zero content from total_outline is ever silently dropped
  const extraBuckets: Array<{ title: string; lines: string[] }> = [];
  const bucketMap = new Map<string, { title: string; lines: string[] }>();
  const pushExtra = (heading: string, line: string) => {
    const t = line.trim();
    if (!t || /^---+$/.test(t)) return;
    const title = heading || '补充内容';
    let b = bucketMap.get(title);
    if (!b) {
      b = { title, lines: [] };
      bucketMap.set(title, b);
      extraBuckets.push(b);
    }
    b.lines.push(line);
  };

  const lines = src.split('\n');
  let curHeading = '';
  let headers: string[] = [];
  let inSky = false;
  let curTableUsed = false;
  let curHeaderLine = '';
  let curSepLine = '';
  let pendingSep = false;
  let curUnparsed: string[] = [];
  let inHeaderNote = false;

  const flushTable = () => {
    if (curHeaderLine && (curUnparsed.length > 0 || !curTableUsed)) {
      pushExtra(curHeading, curHeaderLine);
      if (curSepLine) pushExtra(curHeading, curSepLine);
      for (const r of curUnparsed) pushExtra(curHeading, r);
    }
    curTableUsed = false;
    curHeaderLine = '';
    curSepLine = '';
    pendingSep = false;
    curUnparsed = [];
  };

  for (let lineIdx = 0; lineIdx < lines.length; lineIdx += 1) {
    const raw = lines[lineIdx];
    const t = raw.trim();

    if (/^#\s+/.test(raw) && !/^#{2,}/.test(raw)) continue;
    if (headerNotesRaw && t.startsWith('>') && headerNotesRaw.includes(t)) {
      inHeaderNote = true;
      continue;
    }
    if (inHeaderNote && !t) inHeaderNote = false;

    const hm = raw.match(/^#{2,3}\s+(.+?)\s*$/);
    if (hm) {
      flushTable();
      curHeading = cleanMd(hm[1]);
      inSky = /天线|终局|世界顶点/.test(curHeading);
      headers = [];
      continue;
    }

    if (!t.startsWith('|') || !t.endsWith('|')) {
      flushTable();
      headers = [];
      if (t) pushExtra(curHeading, raw);
      continue;
    }

    if (isTableSeparator(t)) {
      if (pendingSep) {
        curSepLine = raw;
        pendingSep = false;
      }
      continue;
    }

    const cells = parseTableRow(t).map(cleanMd);
    if (cells.length < 2) {
      curUnparsed.push(raw);
      continue;
    }

    // Header detection
    if (
      headers.length === 0 &&
      (
        /^(?:时间层|层级|卷|卷\/地图|卷次|阶段|阶段等级)$/.test(cells[0]) ||
        cells.some((c) => /世界线|世界顶点|主线行动|升级线|剧情线|天线露出|核心BOSS|换图触发|资源闸/.test(c))
      )
    ) {
      flushTable();
      headers = cells;
      curHeaderLine = raw;
      curSepLine = '';
      pendingSep = true;
      continue;
    }

    if (headers.length === 0) {
      if (!curHeaderLine) {
        curHeaderLine = raw;
        pendingSep = true;
      } else {
        curUnparsed.push(raw);
      }
      continue;
    }

    const isStageTable = /^(?:阶段|阶段等级|卷|卷\/地图|卷次)$/.test(headers[0]);
    const parsedKey = parseVolOrStageRow(cells[0], isStageTable);

    if ((inSky || /过去|现在|未来/.test(cells[0])) && !parsedKey) {
      const fields: OutlineLaneField[] = headers
        .slice(1)
        .map((label, i) => ({ label: cleanMd(label), value: cells[i + 1] || '' }))
        .filter((f) => Boolean(f.value));
      skySections.push({
        title: curHeading || '天线 · 世界暗流',
        timeLayer: cells[0],
        fields,
        content:
          fields.length > 0
            ? fields.map((f) => `${f.label}：${f.value}`).join('\n')
            : cells.slice(1).filter(Boolean).join('\n'),
      });
      curTableUsed = true;
      continue;
    }

    if (parsedKey) {
      const vol = ensureVol(parsedKey.key, parsedKey.mapLabel);
      const findCol = (re: RegExp) => {
        const idx = headers.findIndex((h) => re.test(h));
        return idx >= 0 && cells[idx] ? cells[idx] : '';
      };
      const isSkyReveal = inSky || headers.some((h) => /天线露出|露出方式/.test(h));
      const isThreeLine = headers.some((h) => /世界线|暗流/.test(h));
      const isGround = /地线/.test(curHeading) || headers.some((h) => /一句话阶段目标|阶段出口|换图触发/.test(h));
      const isSixCol = headers.some((h) => /核心BOSS|挑战前置/.test(h));

      const sky = findCol(/世界线|暗流|天线露出|天线/);
      const ground = findCol(/主线行动|剧情线|核心目标|核心动作|一句话阶段目标|阶段目标|地线/);
      const power = findCol(/实力|刻度|升级线|境界/) || parsedKey.powerHint;
      const res = findCol(/资源|门槛/);
      const shift = findCol(/地位|跃升/);
      const hook = findCol(/钩子|悬念|阶段出口|换图触发/);
      const geo = findCol(/地理|势力圈/);

      if (geo && !vol.mapLabel.includes(geo)) vol.mapLabel = vol.mapLabel ? `${vol.mapLabel} · ${geo}` : geo;
      if (sky && !vol.skyLine.includes(sky)) vol.skyLine = vol.skyLine ? `${vol.skyLine}；${sky}` : sky;
      if (ground && !vol.groundLine.includes(ground)) vol.groundLine = vol.groundLine ? `${vol.groundLine}；${ground}` : ground;
      if (power && !vol.powerLevel.includes(power)) vol.powerLevel = vol.powerLevel ? `${vol.powerLevel}｜${power}` : power;
      if (res && !vol.resourceGate) vol.resourceGate = res;
      if (shift && !vol.statusShift) vol.statusShift = shift;
      if (hook && !vol.hook) vol.hook = hook;

      vol.sourceLineRefs.push({
        lineIndex: lineIdx,
        kind: isSkyReveal ? 'sky_reveal' : isThreeLine ? 'three_line' : isGround ? 'ground' : isSixCol ? 'six_col' : 'other',
        headers: [...headers],
      });
      vol.rawText += `${vol.rawText ? '\n\n' : ''}**${curHeading || '阶段明细'}**\n${headers.map((h, i) => `- **${h}**：${cells[i] || '—'}`).join('\n')}`;
      curTableUsed = true;
    } else {
      curUnparsed.push(raw);
    }
  }
  flushTable();

  const volumes = Array.from(volumeMap.values());
  const extraSections: OutlineExtraSection[] = extraBuckets
    .map((b) => ({ title: b.title, markdown: b.lines.join('\n').trim() }))
    .filter((s) => Boolean(s.markdown));

  return {
    headerNotes,
    skySections,
    volumes,
    extraSections,
    hasStructuredData: volumes.length > 0 || skySections.length > 0 || extraSections.length > 0,
  };
}

/** 4) volume_outlines -> Chained story cards (故事卡 A -> B -> C) + matched chapters */
function parseChapterRange(text: string): { start: number | null; end: number | null; wordTarget: string } {
  const rm = text.match(/第?\s*(\d{1,4})\s*[-~–—至到]\s*(\d{1,4})\s*章/);
  const sm = !rm ? text.match(/第\s*(\d{1,4})\s*章/) : null;
  const wm = text.match(/(?:约|共)?\s*([\d.]+\s*[万千]?\s*字)/);
  return {
    start: rm ? Number(rm[1]) : sm ? Number(sm[1]) : null,
    end: rm ? Number(rm[2]) : sm ? Number(sm[1]) : null,
    wordTarget: wm ? wm[1].replace(/\s+/g, '') : '',
  };
}

function splitMonetizeChips(text: string): string[] {
  const cleaned = cleanMd(text);
  if (!cleaned) return [];
  const parts = cleaned
    .split(/(?:[①②③④⑤⑥⑦⑧⑨⑩]|\s*[;；]\s*)/)
    .map((p) => p.replace(/^[\d.、\s]+/, '').trim())
    .filter((p) => p.length >= 2);
  return parts.slice(0, 6).map((p) => (p.length > 36 ? `${p.slice(0, 35)}…` : p));
}

export function parseVolumeStoryCards(markdown: string, chapters: Chapter[] = []): VolumeStoryBoard[] {
  const src = (markdown || '').replace(/\r\n/g, '\n').trim();
  if (!src) return [];

  const boards: VolumeStoryBoard[] = [];
  let curBoard: VolumeStoryBoard | null = null;
  const lines = src.split('\n');

  let curCardTitle = '';
  let curCardStartLine = 0;
  let curCardLines: string[] = [];

  const ensureBoard = (title: string): VolumeStoryBoard => {
    const b: VolumeStoryBoard = {
      id: slugId('board', boards.length + 1, title),
      title: cleanMd(title),
      subtitle: '',
      cards: [],
    };
    boards.push(b);
    return b;
  };

  const flushCard = (endLine: number) => {
    if (!curCardTitle) return;
    const body = stripDividerLines(curCardLines.join('\n'));
    const fullTitle = cleanMd(curCardTitle);
    const codeM = fullTitle.match(/(?:故事卡\s*([A-Z\d一二三四五六七八九十]+)|阶段\s*([A-Z\d一二三四五六七八九十]+))/);
    const rangeInfo = parseChapterRange(`${fullTitle} ${body.slice(0, 200)}`);

    let climaxType = '';
    let summary = '';
    let monetizeRaw = '';
    let villainLogic = '';

    for (const ln of body.split('\n')) {
      const t = ln.trim();
      if (t.startsWith('|') && !isTableSeparator(t)) {
        const cells = parseTableRow(t).map(cleanMd);
        if (cells.length >= 2) {
          const k = cells[0];
          const v = cells.slice(1).join('｜');
          if (/预设高潮|高潮结局/.test(k)) {
            const tm = v.match(/“([^”]+型)”/);
            if (tm) climaxType = tm[1];
            summary = v;
          } else if (/下幕变现|变现物品|交接物品|延续物品/.test(k)) {
            monetizeRaw = v;
          }
        }
      } else if (/反派利益算式/.test(t)) {
        villainLogic = cleanMd(t.replace(/^.*?[：:]\s*/, ''));
      }
    }

    if (!curBoard) {
      curBoard = ensureBoard('第一卷 · 故事卡看板');
    }

    const matchedChapters =
      rangeInfo.start !== null && rangeInfo.end !== null
        ? chapters.filter((ch) => ch.chapter_num >= rangeInfo.start! && ch.chapter_num <= rangeInfo.end!)
        : [];

    const displayTitle = fullTitle.replace(/[（(][^）)]*章[^）)]*[）)]\s*$/, '').trim();
    const rangeText =
      rangeInfo.start !== null && rangeInfo.end !== null
        ? rangeInfo.start === rangeInfo.end
          ? `第${rangeInfo.start}章`
          : `第${rangeInfo.start}–${rangeInfo.end}章`
        : '';

    curBoard.cards.push({
      id: slugId('card', curBoard.cards.length + 1, displayTitle),
      code: codeM ? (codeM[1] || codeM[2]) : String.fromCharCode(65 + curBoard.cards.length),
      title: displayTitle,
      chapterRangeText: rangeText,
      startChapter: rangeInfo.start,
      endChapter: rangeInfo.end,
      wordTarget: rangeInfo.wordTarget,
      climaxType,
      summary: summary.slice(0, 140),
      monetizeItems: splitMonetizeChips(monetizeRaw),
      villainLogic,
      rawBody: body,
      matchedChapters,
      startLine: curCardStartLine,
      bodyStartLine: curCardStartLine + 1,
      endLine,
    });

    curCardTitle = '';
    curCardLines = [];
  };

  for (let i = 0; i < lines.length; i += 1) {
    const raw = lines[i];
    const h1 = raw.match(/^#\s+(.+?)\s*$/);
    if (h1) {
      flushCard(i);
      curBoard = ensureBoard(h1[1]);
      continue;
    }
    const h3 = raw.match(/^###\s+(.+?)\s*$/);
    if (h3 && /(?:故事卡|阶段|幕|卡\s*[A-Z\d])/.test(h3[1])) {
      flushCard(i);
      curCardTitle = h3[1];
      curCardStartLine = i;
      continue;
    }
    const h2 = raw.match(/^##\s+(.+?)\s*$/);
    if (h2 && curCardTitle) {
      flushCard(i);
      continue;
    }
    if (curCardTitle) {
      curCardLines.push(raw);
    } else if (curBoard && !curBoard.subtitle && raw.trim().startsWith('>')) {
      curBoard.subtitle = cleanMd(raw.trim().replace(/^>\s*/, ''));
    }
  }
  flushCard(lines.length);

  return boards.filter((b) => b.cards.length > 0);
}


/** Deduplicate chapter display title so placeholder '第1章' never renders as '第1章 · 第1章'. */
export function formatChapterDisplayTitle(chapterNum: number, rawTitle?: string): string {
  const t = (rawTitle || '').trim();
  if (!t) return `第${chapterNum}章（待命名）`;
  const dupRe = new RegExp(`^第\\s*${chapterNum}\\s*章$`);
  if (dupRe.test(t)) return `第${chapterNum}章（待命名）`;
  const prefixRe = new RegExp(`^第\\s*${chapterNum}\\s*章[\\s·:：—-]+`);
  const stripped = t.replace(prefixRe, '').trim();
  if (!stripped) return `第${chapterNum}章（待命名）`;
  return `第${chapterNum}章 · ${stripped}`;
}

function escapeTableCell(val: string): string {
  return (val || '').replace(/\r?\n+/g, '；').replace(/\|/g, '｜').trim();
}

/** Exact line-range replacement for a WikiTreeNode body (never touches other sections or child headings). */
export function replaceWikiSectionBody(markdown: string, node: WikiTreeNode, newBody: string): string {
  const lines = (markdown || '').replace(/\r\n/g, '\n').split('\n');
  const start = Math.max(0, Math.min(node.bodyStartLine, lines.length));
  const end = Math.max(start, Math.min(node.endLine, lines.length));
  const replacementLines = newBody.replace(/\r\n/g, '\n').trim().split('\n');
  const hasBlankAfter = end < lines.length && lines[end].trim() !== '';
  const bodyBlock = replacementLines.length === 1 && replacementLines[0] === '' ? [] : ['', ...replacementLines, ...(hasBlankAfter ? [''] : [])];
  const next = [...lines.slice(0, start), ...bodyBlock, ...lines.slice(end)];
  return next.join('\n').replace(/\n{3,}/g, '\n\n').trimEnd();
}

/** Exact line-range replacement for a heading-based CharacterCardData block. */
export function replaceCharacterCardBlock(markdown: string, card: CharacterCardData, newRawBody: string): string {
  const lines = (markdown || '').replace(/\r\n/g, '\n').split('\n');
  const start = Math.max(0, Math.min(card.bodyStartLine, lines.length));
  const end = Math.max(start, Math.min(card.sourceEndLine, lines.length));
  const replacementLines = newRawBody.replace(/\r\n/g, '\n').trim().split('\n');
  const hasBlankAfter = end < lines.length && lines[end].trim() !== '';
  const bodyBlock = replacementLines.length === 1 && replacementLines[0] === '' ? [] : ['', ...replacementLines, ...(hasBlankAfter ? [''] : [])];
  return [...lines.slice(0, start), ...bodyBlock, ...lines.slice(end)].join('\n').replace(/\n{3,}/g, '\n\n').trimEnd();
}

/** Exact single-row replacement for a table-based CharacterCardData entry. */
export function replaceCharacterTableRow(markdown: string, card: CharacterCardData, newCells: string[]): string {
  const lines = (markdown || '').replace(/\r\n/g, '\n').split('\n');
  const idx = card.sourceStartLine;
  if (idx < 0 || idx >= lines.length) return markdown;
  const colCount = Math.max(card.tableHeaders?.length || 0, newCells.length);
  const rowCells = Array.from({ length: colCount }, (_, i) => escapeTableCell(newCells[i] ?? ''));
  lines[idx] = `| ${rowCells.join(' | ')} |`;
  return lines.join('\n');
}

/** Patch edited 天线 / 地线 / 境界刻度 / 钩子 cells directly into the matching table row(s) of total_outline. */
export function updateVolumeLaneInMarkdown(
  markdown: string,
  vol: VolumeLaneItem,
  patch: { skyLine?: string; groundLine?: string; powerLevel?: string; hook?: string }
): string {
  const lines = (markdown || '').replace(/\r\n/g, '\n').split('\n');

  const updateRowCol = (ref: VolumeLaneLineRef, colRe: RegExp, newVal: string | undefined): boolean => {
    if (newVal === undefined) return false;
    const colIdx = ref.headers.findIndex((h) => colRe.test(h));
    if (colIdx < 0 || ref.lineIndex < 0 || ref.lineIndex >= lines.length) return false;
    const rawLine = lines[ref.lineIndex];
    if (!rawLine.trim().startsWith('|')) return false;
    const cells = parseTableRow(rawLine);
    while (cells.length < ref.headers.length) cells.push('');
    cells[colIdx] = escapeTableCell(newVal);
    lines[ref.lineIndex] = `| ${cells.join(' | ')} |`;
    return true;
  };

  // Prefer three_line row for skyLine/groundLine/powerLevel; fallback to sky_reveal/ground rows
  const threeLineRef = vol.sourceLineRefs.find((r) => r.kind === 'three_line');
  const skyRevealRef = vol.sourceLineRefs.find((r) => r.kind === 'sky_reveal');
  const groundRef = vol.sourceLineRefs.find((r) => r.kind === 'ground');

  if (patch.skyLine !== undefined) {
    const ok =
      (threeLineRef && updateRowCol(threeLineRef, /世界线|暗流|天线/, patch.skyLine)) ||
      (skyRevealRef && updateRowCol(skyRevealRef, /天线露出|天线/, patch.skyLine));
    if (!ok) {
      for (const r of vol.sourceLineRefs) {
        if (updateRowCol(r, /世界线|暗流|天线/, patch.skyLine)) break;
      }
    }
  }
  if (patch.groundLine !== undefined) {
    const ok =
      (threeLineRef && updateRowCol(threeLineRef, /主线行动|剧情线|核心目标|地线/, patch.groundLine)) ||
      (groundRef && updateRowCol(groundRef, /一句话阶段目标|阶段目标|地线/, patch.groundLine));
    if (!ok) {
      for (const r of vol.sourceLineRefs) {
        if (updateRowCol(r, /主线行动|剧情线|核心目标|一句话阶段目标|阶段目标|地线/, patch.groundLine)) break;
      }
    }
  }
  if (patch.powerLevel !== undefined) {
    const ok =
      (groundRef && updateRowCol(groundRef, /境界区间|刻度|实力|境界/, patch.powerLevel)) ||
      (threeLineRef && updateRowCol(threeLineRef, /升级线|实力|刻度|境界/, patch.powerLevel));
    if (!ok) {
      for (const r of vol.sourceLineRefs) {
        if (updateRowCol(r, /实力|刻度|升级线|境界/, patch.powerLevel)) break;
      }
    }
  }
  if (patch.hook !== undefined) {
    const ok =
      (groundRef && updateRowCol(groundRef, /阶段出口|钩子|悬念/, patch.hook)) ||
      (threeLineRef && updateRowCol(threeLineRef, /钩子|悬念|阶段出口/, patch.hook));
    if (!ok) {
      for (const r of vol.sourceLineRefs) {
        if (updateRowCol(r, /钩子|悬念|阶段出口/, patch.hook)) break;
      }
    }
  }

  return lines.join('\n');
}

/** Exact line-range replacement for a StoryCardItem body inside volume_outlines. */
export function replaceStoryCardBody(markdown: string, card: StoryCardItem, newBody: string): string {
  const lines = (markdown || '').replace(/\r\n/g, '\n').split('\n');
  const start = Math.max(0, Math.min(card.bodyStartLine, lines.length));
  const end = Math.max(start, Math.min(card.endLine, lines.length));
  const replacementLines = newBody.replace(/\r\n/g, '\n').trim().split('\n');
  const hasBlankAfter = end < lines.length && lines[end].trim() !== '';
  const bodyBlock = replacementLines.length === 1 && replacementLines[0] === '' ? [] : ['', ...replacementLines, ...(hasBlankAfter ? [''] : [])];
  return [...lines.slice(0, start), ...bodyBlock, ...lines.slice(end)].join('\n').replace(/\n{3,}/g, '\n\n').trimEnd();
}
