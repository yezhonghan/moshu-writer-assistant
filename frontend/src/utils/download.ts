export interface DownloadFileResult {
  ok: boolean;
  filename: string;
  path?: string;
  cancelled?: boolean;
}

interface PyWebViewApi {
  save_text_file?: (
    filename: string,
    content: string
  ) => Promise<{ ok?: boolean; path?: string; cancelled?: boolean; fallback?: boolean; error?: string }>;
}

function parseFilenameFromHeader(disposition: string | null, fallback: string): string {
  if (!disposition) return fallback;
  const utf8Match = disposition.match(/filename\*=UTF-8''([^;\n]+)/i);
  if (utf8Match?.[1]) {
    try {
      return decodeURIComponent(utf8Match[1].trim());
    } catch {
      return utf8Match[1].trim();
    }
  }
  const plainMatch = disposition.match(/filename="?([^";\n]+)"?/i);
  if (plainMatch?.[1]) return plainMatch[1].trim();
  return fallback;
}

/**
 * Reliable cross-platform text file download for both Web Browsers and Windows PyWebView Desktop App.
 * Uses native Windows Save File Dialog when PyWebView bridge is present, with automatic Blob fallback.
 */
export async function downloadTextFromApi(
  url: string,
  fallbackFilename: string
): Promise<DownloadFileResult> {
  const res = await fetch(url);
  if (!res.ok) {
    let detail = res.statusText || `HTTP ${res.status}`;
    try {
      const errJson = await res.json();
      if (errJson?.detail) detail = String(errJson.detail);
    } catch {
      // ignore non-json error body
    }
    throw new Error(detail);
  }

  const filename = parseFilenameFromHeader(res.headers.get('Content-Disposition'), fallbackFilename);
  const text = await res.text();
  if (!text.trim()) {
    throw new Error('下载内容为空');
  }

  // 1. Desktop PyWebView / Android native Save File bridge
  const pyApi = (window as unknown as { pywebview?: { api?: PyWebViewApi } }).pywebview?.api;
  if (pyApi && typeof pyApi.save_text_file === 'function') {
    const saved = await pyApi.save_text_file(filename, text);
    if (saved?.ok) {
      return { ok: true, filename, path: saved.path };
    }
    if (saved?.cancelled) {
      return { ok: false, filename, cancelled: true };
    }
    if (saved?.error && !saved.fallback) {
      throw new Error(saved.error);
    }
  }

  // 2. Standard browser Blob download (keep object URL alive briefly for WebView2/Chrome)
  const mime = filename.toLowerCase().endsWith('.md')
    ? 'text/markdown;charset=utf-8'
    : 'text/plain;charset=utf-8';
  const blob = new Blob([text], { type: mime });
  const objectUrl = URL.createObjectURL(blob);
  const a = document.createElement('a');
  a.href = objectUrl;
  a.download = filename;
  a.style.display = 'none';
  document.body.appendChild(a);
  a.click();
  document.body.removeChild(a);
  window.setTimeout(() => URL.revokeObjectURL(objectUrl), 3000);
  return { ok: true, filename };
}
