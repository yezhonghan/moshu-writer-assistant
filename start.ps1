$root = Split-Path -Parent $MyInvocation.MyCommand.Path
Write-Host "Starting Backend (FastAPI on http://127.0.0.1:8000)..." -ForegroundColor Yellow
$backendJob = Start-Process -FilePath "$root\backend\.venv\Scripts\python.exe" `
    -ArgumentList "-m", "uvicorn", "app.main:app", "--host", "127.0.0.1", "--port", "8000", "--reload" `
    -WorkingDirectory "$root\backend" -PassThru

Write-Host "Starting Frontend (Vite on http://localhost:5173)..." -ForegroundColor Cyan
Set-Location "$root\frontend"
try {
    npm run dev
} finally {
    if ($backendJob -and !$backendJob.HasExited) {
        try {
            & taskkill /F /T /PID $backendJob.Id 2>$null | Out-Null
        } catch {
            Stop-Process -Id $backendJob.Id -Force -ErrorAction SilentlyContinue
        }
    }
}
