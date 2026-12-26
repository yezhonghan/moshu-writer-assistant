import type { Chapter } from '../types';

export interface OutlineStage {
  id: string;
  volumeTitle: string;
  title: string;
  startChapter: number;
  endChapter: number;
  summary: string;
  chapters: Chapter[];
  outlineCount: number;
  writtenCount: number;
  status: 'empty' | 'outlined' | 'completed';
}

export interface OutlineVolumeGroup {
  volumeTitle: string;
  stages: OutlineStage[];
}

export interface OutlineDeepLink {
  projectId: number;
  chapterNum?: number;
  stageStart?: number;
  stageEnd?: number;
  nonce: number;
}

function parseChapterRange(text: string): { start: number; end: number } | null {
  const mRange = text.match(/第?\s*(\d{1,4})\s*(?:[-~–—至到])\s*(\d{1,4})\s*章/);
  if (mRange) {
    const a = Number(mRange[1]);
    const b = Number(mRange[2]);
    if (a > 0 && b >= a && b - a <= 120) return { start: a, end: b };
  }
  const mSingle = text.match(/第\s*(\d{1,4})\s*章/);
  if (mSingle) {
    const a = Number(mSingle[1]);
    if (a > 0) return { start: a, end: a };
  }
  return null;
}

function isChapterWritten(ch: Chapter): boolean {
  return (ch.word_count || 0) > 0 || Boolean(ch.content && ch.content.trim().length > 0);
}

export function buildOutlineVolumeGroups(
  volumeOutlines: string,
  chapters: Chapter[],
  defaultStageSize = 10
): OutlineVolumeGroup[] {
  const sorted = [...chapters].sort((a, b) => a.chapter_num - b.chapter_num);
  const maxCh = sorted.reduce((m, c) => Math.max(m, c.chapter_num), 0);
  const rawStages: { volumeTitle: string; title: string; start: number; end: number; summary: string }[] = [];

  const lines = (volumeOutlines || '').split(/\r?\n/);
  let currentVol = '第 1 卷';
  for (let i = 0; i < lines.length; i++) {
    const line = lines[i].trim();
    const hm = line.match(/^(#{1,4})\s+(.+)$/);
    if (!hm) continue;
    const level = hm[1].length;
    const heading = hm[2].trim();
    if (level <= 2 && /卷/.test(heading) && !parseChapterRange(heading)) {
      currentVol = heading.replace(/\*\*/g, '');
      continue;
    }
    const range = parseChapterRange(heading);
    if (range && (level >= 2 || /阶段|故事卡|单元|章/.test(heading))) {
      const snippetLines: string[] = [];
      for (let j = i + 1; j < lines.length && snippetLines.length < 2; j++) {
        const ln = lines[j].trim();
        if (/^#{1,4}\s+/.test(ln)) break;
        if (ln) snippetLines.push(ln.replace(/^[-*]\s*/, ''));
      }
      rawStages.push({
        volumeTitle: currentVol,
        title: heading.replace(/\*\*/g, ''),
        start: range.start,
        end: range.end,
        summary: snippetLines.join(' ').slice(0, 120),
      });
    }
  }

  const stages: OutlineStage[] = [];
  if (rawStages.length > 0) {
    const dedup = new Map<string, typeof rawStages[number]>();
    for (const rs of rawStages) {
      const key = `${rs.start}-${rs.end}`;
      if (!dedup.has(key)) dedup.set(key, rs);
    }
    const ordered = [...dedup.values()].sort((a, b) => a.start - b.start);
    for (const rs of ordered) {
      const chs = sorted.filter((c) => c.chapter_num >= rs.start && c.chapter_num <= rs.end);
      const outlineCount = chs.filter((c) => Boolean(c.outline && c.outline.trim())).length;
      const writtenCount = chs.filter(isChapterWritten).length;
      const span = Math.max(1, rs.end - rs.start + 1);
      const status: OutlineStage['status'] =
        writtenCount >= span || (chs.length > 0 && outlineCount > 0 && writtenCount === chs.length)
          ? 'completed'
          : outlineCount > 0
            ? 'outlined'
            : 'empty';
      stages.push({
        id: `stage-${rs.start}-${rs.end}`,
        volumeTitle: rs.volumeTitle,
        title: rs.title,
        startChapter: rs.start,
        endChapter: rs.end,
        summary: rs.summary,
        chapters: chs,
        outlineCount,
        writtenCount,
        status,
      });
    }
    const lastEnd = ordered[ordered.length - 1].end;
    if (maxCh > lastEnd) {
      let cursor = lastEnd + 1;
      let idx = ordered.length + 1;
      while (cursor <= maxCh) {
        const end = cursor + defaultStageSize - 1;
        const chs = sorted.filter((c) => c.chapter_num >= cursor && c.chapter_num <= end);
        const outlineCount = chs.filter((c) => Boolean(c.outline && c.outline.trim())).length;
        const writtenCount = chs.filter(isChapterWritten).length;
        stages.push({
          id: `stage-${cursor}-${end}`,
          volumeTitle: currentVol,
          title: `第 ${idx} 阶段（第 ${cursor}–${end} 章）`,
          startChapter: cursor,
          endChapter: end,
          summary: '',
          chapters: chs,
          outlineCount,
          writtenCount,
          status: writtenCount > 0 && writtenCount === chs.length && outlineCount > 0 ? 'completed' : outlineCount > 0 ? 'outlined' : 'empty',
        });
        cursor = end + 1;
        idx++;
      }
    }
  } else {
    const stageCount = Math.max(2, Math.ceil(Math.max(1, maxCh) / defaultStageSize));
    for (let i = 0; i < stageCount; i++) {
      const start = i * defaultStageSize + 1;
      const end = start + defaultStageSize - 1;
      const chs = sorted.filter((c) => c.chapter_num >= start && c.chapter_num <= end);
      const outlineCount = chs.filter((c) => Boolean(c.outline && c.outline.trim())).length;
      const writtenCount = chs.filter(isChapterWritten).length;
      const status: OutlineStage['status'] =
        chs.length > 0 && outlineCount > 0 && writtenCount === chs.length
          ? 'completed'
          : outlineCount > 0
            ? 'outlined'
            : 'empty';
      stages.push({
        id: `stage-${start}-${end}`,
        volumeTitle: `第 ${Math.floor(i / 5) + 1} 卷`,
        title: `第 ${i + 1} 阶段（第 ${start}–${end} 章）`,
        startChapter: start,
        endChapter: end,
        summary: '',
        chapters: chs,
        outlineCount,
        writtenCount,
        status,
      });
    }
  }

  const groups: OutlineVolumeGroup[] = [];
  for (const st of stages) {
    const last = groups[groups.length - 1];
    if (last && last.volumeTitle === st.volumeTitle) last.stages.push(st);
    else groups.push({ volumeTitle: st.volumeTitle, stages: [st] });
  }
  return groups;
}

export function flattenStages(groups: OutlineVolumeGroup[]): OutlineStage[] {
  return groups.flatMap((g) => g.stages);
}

export function findStageForChapter(stages: OutlineStage[], chapterNum: number): OutlineStage | null {
  return stages.find((s) => chapterNum >= s.startChapter && chapterNum <= s.endChapter) || null;
}
