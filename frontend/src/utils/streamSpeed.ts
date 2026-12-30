export interface LiveSpeedSnapshot {
  elapsedSec: number;
  ttftSec: number | null;
  chars: number;
  liveCharsPerSec: number;
  avgCharsPerSec: number;
  estTokPerSec: number;
  phase: 'waiting' | 'streaming' | 'done';
}

export class LiveSpeedTracker {
  private readonly startMs: number;
  private firstTokenMs: number | null = null;
  private totalChars = 0;
  private readonly samples: { t: number; len: number }[] = [];

  constructor() {
    this.startMs = performance.now();
  }

  onToken(chunk: string): LiveSpeedSnapshot {
    const now = performance.now();
    const cleanLen = (chunk || '').replace(/\s+/g, '').length;
    if (this.firstTokenMs === null && cleanLen > 0) {
      this.firstTokenMs = now;
    }
    if (cleanLen > 0) {
      this.totalChars += cleanLen;
      this.samples.push({ t: now, len: cleanLen });
      const cutoff = now - 2500;
      while (this.samples.length > 0 && this.samples[0].t < cutoff) {
        this.samples.shift();
      }
    }
    return this.snapshot('streaming', now);
  }

  snapshot(forcePhase?: 'waiting' | 'streaming' | 'done', nowMs?: number): LiveSpeedSnapshot {
    const now = nowMs ?? performance.now();
    const elapsedSec = Math.max(0.05, (now - this.startMs) / 1000);
    const ttftSec = this.firstTokenMs === null ? null : Math.max(0.01, (this.firstTokenMs - this.startMs) / 1000);
    const genSec = this.firstTokenMs === null ? elapsedSec : Math.max(0.15, (now - this.firstTokenMs) / 1000);
    const avgCharsPerSec = this.totalChars > 0 ? this.totalChars / genSec : 0;

    // Instantaneous rolling 2.5s rate when window has >= 2 samples spanning >= 0.35s
    const cutoff = now - 2500;
    while (this.samples.length > 0 && this.samples[0].t < cutoff) {
      this.samples.shift();
    }
    let liveCharsPerSec = avgCharsPerSec;
    if (this.samples.length >= 2) {
      const spanSec = Math.max(0.35, (now - this.samples[0].t) / 1000);
      const winChars = this.samples.reduce((acc, s) => acc + s.len, 0);
      liveCharsPerSec = winChars / spanSec;
    }
    const phase = forcePhase ?? (this.firstTokenMs === null ? 'waiting' : 'streaming');
    const activeRate = phase === 'done' ? avgCharsPerSec : liveCharsPerSec;
    return {
      elapsedSec: Math.round(elapsedSec * 10) / 10,
      ttftSec: ttftSec === null ? null : Math.round(ttftSec * 10) / 10,
      chars: this.totalChars,
      liveCharsPerSec: Math.round(liveCharsPerSec * 10) / 10,
      avgCharsPerSec: Math.round(avgCharsPerSec * 10) / 10,
      estTokPerSec: Math.round(activeRate * 0.75 * 10) / 10,
      phase,
    };
  }

  finish(finalChars?: number): LiveSpeedSnapshot {
    if (typeof finalChars === 'number' && finalChars > this.totalChars) {
      this.totalChars = finalChars;
    }
    return this.snapshot('done');
  }
}

export function formatLiveSpeedBadge(s: LiveSpeedSnapshot): string {
  if (s.phase === 'waiting' && s.chars === 0) {
    return `等待首字 ${s.elapsedSec.toFixed(1)}s`;
  }
  const rate = s.phase === 'done' ? s.avgCharsPerSec : s.liveCharsPerSec;
  const ttftPart = s.ttftSec !== null ? ` · 首响 ${s.ttftSec.toFixed(1)}s` : '';
  return `${rate.toFixed(1)} 字/s (≈${s.estTokPerSec.toFixed(1)} tok/s)${ttftPart} · ${s.chars} 字/${s.elapsedSec.toFixed(1)}s`;
}
