#Requires -Version 5.1
<#
.SYNOPSIS
    Converte un file HTML in PDF usando il browser headless (Edge o Chrome).
    Usato dall'agente analista-refactor per esportare l'analisi finale.

.PARAMETER HtmlPath
    Percorso assoluto o relativo al file HTML da convertire.

.PARAMETER OutputPath
    Percorso di output per il PDF.
    Default: Desktop dell'utente corrente con lo stesso nome del file HTML.

.PARAMETER OpenAfter
    Se presente, apre il PDF dopo la generazione.

.EXAMPLE
    # Esporta sul Desktop
    .\.github\agents\analista-refactor\pdf-export.ps1 -HtmlPath "output\analisi.html"

.EXAMPLE
    # Percorso output personalizzato
    .\.github\agents\analista-refactor\pdf-export.ps1 `
        -HtmlPath "output\analisi.html" `
        -OutputPath "C:\Documenti\analisi.pdf" `
        -OpenAfter
#>
param(
    [Parameter(Mandatory = $true)]
    [string]$HtmlPath,

    [string]$OutputPath = "",

    [switch]$OpenAfter
)

Set-StrictMode -Off
$ErrorActionPreference = "Stop"

# ─────────────────────────────────────────────────────────────────────────────
# Resolve HTML path
# ─────────────────────────────────────────────────────────────────────────────
if (-not [System.IO.Path]::IsPathRooted($HtmlPath)) {
    $HtmlPath = Join-Path $PWD.Path $HtmlPath
}
$HtmlPath = [System.IO.Path]::GetFullPath($HtmlPath)

if (-not (Test-Path $HtmlPath)) {
    Write-Error "File HTML non trovato: $HtmlPath"
    exit 1
}

# ─────────────────────────────────────────────────────────────────────────────
# Resolve output PDF path
# ─────────────────────────────────────────────────────────────────────────────
if (-not $OutputPath) {
    $baseName = [System.IO.Path]::GetFileNameWithoutExtension($HtmlPath)
    $OutputPath = Join-Path (Split-Path $HtmlPath -Parent) "$baseName.pdf"
}
if (-not [System.IO.Path]::IsPathRooted($OutputPath)) {
    $OutputPath = Join-Path $PWD.Path $OutputPath
}
$OutputPath = [System.IO.Path]::GetFullPath($OutputPath)

# Ensure output directory exists
$outDir = Split-Path $OutputPath -Parent
if (-not (Test-Path $outDir)) { New-Item -ItemType Directory -Path $outDir -Force | Out-Null }

# ─────────────────────────────────────────────────────────────────────────────
# Find headless browser
# ─────────────────────────────────────────────────────────────────────────────
$browserPath = $null
$browserArgs = $null

$edgeCandidates = @(
    "C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe",
    "C:\Program Files\Microsoft\Edge\Application\msedge.exe",
    "$env:LOCALAPPDATA\Microsoft\Edge\Application\msedge.exe"
)
$chromeCandidates = @(
    "C:\Program Files\Google\Chrome\Application\chrome.exe",
    "C:\Program Files (x86)\Google\Chrome\Application\chrome.exe",
    "$env:LOCALAPPDATA\Google\Chrome\Application\chrome.exe"
)

foreach ($p in $edgeCandidates) { if (Test-Path $p) { $browserPath = $p; break } }
if (-not $browserPath) {
    foreach ($p in $chromeCandidates) { if (Test-Path $p) { $browserPath = $p; break } }
}
if (-not $browserPath) {
    Write-Error "Nessun browser compatibile trovato (Edge o Chrome richiesti)."
    exit 1
}

$browserName = if ($browserPath -match "edge") { "Microsoft Edge" } else { "Google Chrome" }

# ─────────────────────────────────────────────────────────────────────────────
# Build file:/// URI  (Windows path -> URI)
# ─────────────────────────────────────────────────────────────────────────────
$htmlUri = "file:///" + $HtmlPath.Replace("\", "/")

# ─────────────────────────────────────────────────────────────────────────────
# Launch headless print-to-PDF
# ─────────────────────────────────────────────────────────────────────────────
Write-Host "  >> Browser    : $browserName" -ForegroundColor Cyan
Write-Host "  >> Input HTML : $HtmlPath"    -ForegroundColor Cyan
Write-Host "  >> Output PDF : $OutputPath"  -ForegroundColor Cyan

$browserArgs = @(
    "--headless",
    "--disable-gpu",
    "--no-sandbox",
    "--disable-extensions",
    "--print-to-pdf=`"$OutputPath`"",
    "--print-to-pdf-no-header",
    "`"$htmlUri`""
)

$proc = Start-Process -FilePath $browserPath -ArgumentList $browserArgs -PassThru -WindowStyle Hidden
$proc.WaitForExit(30000) | Out-Null

# Give the browser a moment to flush the file
Start-Sleep -Milliseconds 1500

if (-not (Test-Path $OutputPath)) {
    Write-Error "PDF non generato. Verificare che il browser supporti --print-to-pdf headless."
    exit 1
}

$size = [Math]::Round((Get-Item $OutputPath).Length / 1024, 1)
Write-Host "  OK PDF generato: $OutputPath ($size KB)" -ForegroundColor Green

if ($OpenAfter) {
    Start-Process $OutputPath
}

return $OutputPath
