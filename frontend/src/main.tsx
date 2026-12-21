import { StrictMode } from 'react'
import { createRoot } from 'react-dom/client'
import './index.css'
import App from './App.tsx'

// Global frontend runtime crash & unhandled promise rejection capture -> backend system_logs
const _recentClientErrors = new Map<string, number>()
function _reportFrontendError(source: string, message: string, detail: string, context: Record<string, unknown> = {}) {
  try {
    const key = `${source}|${message.slice(0, 120)}`
    const now = Date.now()
    const prev = _recentClientErrors.get(key) || 0
    if (now - prev < 5000) return
    _recentClientErrors.set(key, now)
    if (_recentClientErrors.size > 40) _recentClientErrors.clear()
    void fetch('/api/settings/logs/client', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({
        level: 'ERROR',
        category: 'frontend',
        source,
        message: message.slice(0, 800),
        detail: detail.slice(0, 4000),
        context: { url: window.location.href, ...context },
      }),
    }).catch(() => {})
  } catch {
    // ignore
  }
}

window.addEventListener('error', (event) => {
  const errObj = event.error as Error | undefined
  const msg = event.message || errObj?.message || 'Unknown window error'
  const detail = errObj?.stack || `${event.filename || ''}:${event.lineno || 0}:${event.colno || 0}`
  _reportFrontendError('window.onerror', msg, detail, {
    filename: event.filename || '',
    lineno: event.lineno || 0,
    colno: event.colno || 0,
  })
})

window.addEventListener('unhandledrejection', (event) => {
  const reason = event.reason
  const msg = reason instanceof Error ? reason.message : String(reason || 'Unhandled Promise Rejection')
  const detail = reason instanceof Error ? reason.stack || '' : String(reason || '')
  _reportFrontendError('window.unhandledrejection', msg, detail)
})

createRoot(document.getElementById('root')!).render(
  <StrictMode>
    <App />
  </StrictMode>,
)
