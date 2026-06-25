#Requires -Version 5.1
<#
.SYNOPSIS
    Generatore deterministico di roadmap Gantt-ready per analista-refactor.

.DESCRIPTION
    Legge output/roadmap-input.json (prodotto dall'agente LLM) e genera:
      - output/roadmap.csv        → importabile in MS Project, Excel, Jira, etc.
      - output/roadmap-gantt.html → sezione HTML da accodare all'analisi per il PDF
      - output/roadmap.json       → roadmap arricchita con offsets di giorno calcolati

    Tutte le date sono espresse in "giorno relativo" (Giorno 1, Giorno 2, ...)
    senza riferimento al calendario, pronte per essere inserite in un Gantt esterno.

.PARAMETER InputPath
    Percorso al file roadmap-input.json.
    Default: <script-dir>/output/roadmap-input.json

.PARAMETER OutputDir
    Directory di output. Default: <script-dir>/output/

.PARAMETER ConversionRate
    Numero di GU per giornata lavorativa. Con 1 GU = 1 giornata (default), il valore
    di questo parametro rimane 1. Usare 2 per avere risoluzione a mezza giornata (0.5 GU).
    Sovrascrive il valore nel JSON se specificato.

.EXAMPLE
    .\.github\agents\analista-refactor\roadmap.ps1
    .\.github\agents\analista-refactor\roadmap.ps1 -ConversionRate 2
#>
param(
    [string]$InputPath = "",
    [string]$OutputDir = "",
    [int]$ConversionRate = 0
)

Set-StrictMode -Off
$ErrorActionPreference = "SilentlyContinue"
$SCRIPT_VERSION = "1.0.0"

# ─────────────────────────────────────────────────────────────────────────────
# Console helpers
# ─────────────────────────────────────────────────────────────────────────────
function Write-Step { param($m) Write-Host "  >> $m" -ForegroundColor Cyan }
function Write-OK { param($m) Write-Host "  OK $m" -ForegroundColor Green }
function Write-Warn { param($m) Write-Host "  !! $m" -ForegroundColor Yellow }
function Write-Err { param($m) Write-Host "  XX $m" -ForegroundColor Red }

# ─────────────────────────────────────────────────────────────────────────────
# Paths
# ─────────────────────────────────────────────────────────────────────────────
if (-not $InputPath) {
    $InputPath = Join-Path $PSScriptRoot "output\roadmap-input.json"
}
if (-not $OutputDir) {
    $OutputDir = Join-Path $PSScriptRoot "output"
}

Write-Host ""
Write-Host "================================================================" -ForegroundColor Blue
Write-Host "  analista-refactor - roadmap.ps1 v$SCRIPT_VERSION" -ForegroundColor Blue
Write-Host "================================================================" -ForegroundColor Blue
Write-Host ""

# ─────────────────────────────────────────────────────────────────────────────
# Validate input
# ─────────────────────────────────────────────────────────────────────────────
if (-not (Test-Path $InputPath)) {
    Write-Err "File non trovato: $InputPath"
    Write-Host ""
    Write-Host "  L'agente deve produrre roadmap-input.json prima di chiamare questo script." -ForegroundColor Yellow
    Write-Host "  Schema atteso: vedere analista-refactor.agent.md sezione 12." -ForegroundColor Yellow
    exit 1
}

Write-Step "Lettura roadmap-input.json..."
$rawJson = [System.IO.File]::ReadAllText($InputPath, [System.Text.Encoding]::UTF8)
$input = $rawJson | ConvertFrom-Json
if (-not $input) {
    Write-Err "Impossibile parsare $InputPath"
    exit 1
}
Write-OK "JSON letto: $($input.phases.Count) fasi"

# ─────────────────────────────────────────────────────────────────────────────
# Conversion rate
# ─────────────────────────────────────────────────────────────────────────────
if ($ConversionRate -le 0) {
    $ConversionRate = if ($input.conversionRate -and $input.conversionRate -gt 0) {
        [double]$input.conversionRate
    }
    else { 1 }
}
Write-OK "1 GU = 1 giornata/uomo (8h) | Tasso: $ConversionRate GU/gg"

# ─────────────────────────────────────────────────────────────────────────────
# Colors by type
# ─────────────────────────────────────────────────────────────────────────────
$typeColors = @{
    "tecnico"        = "#1a3a5c"
    "funzionale"     = "#1e6b3c"
    "test"           = "#7a4000"
    "documentazione" = "#555555"
    "default"        = "#444488"
}

# Phase palette (cycle through these if no color specified)
$phasePalette = @(
    "#1a3a5c", "#1e6b3c", "#7a4000", "#5c1a5c", "#1a5c5c",
    "#5c3a1a", "#1a4a1a", "#3a1a5c", "#5c1a3a", "#1a5c3a"
)

# ─────────────────────────────────────────────────────────────────────────────
# Calculate day offsets (sequential model)
# ─────────────────────────────────────────────────────────────────────────────
Write-Step "Calcolo offsets giornalieri..."

$allActivities = [System.Collections.Generic.List[object]]::new()
$currentDay = 1
$phaseIdx = 0
[double]$totalGU = 0

foreach ($phase in $input.phases) {
    $phaseColor = if ($phase.color) { $phase.color }
    else { $phasePalette[$phaseIdx % $phasePalette.Count] }
    $phaseIdx++

    foreach ($act in $phase.activities) {
        $gu = if ($act.guRecommended) { [double]$act.guRecommended } else { 0 }
        $days = [Math]::Max(1, [Math]::Ceiling($gu / $ConversionRate))
        $startDay = $currentDay
        $endDay = $currentDay + $days - 1

        $totalGU += $gu
        $currentDay = $endDay + 1

        $allActivities.Add([PSCustomObject]@{
                id            = if ($act.id) { $act.id } else { "A$($allActivities.Count + 1)".PadLeft(3, '0') }
                title         = $act.title
                phaseId       = $phase.id
                phaseTitle    = $phase.title
                phaseColor    = $phaseColor
                type          = if ($act.type) { $act.type } else { "funzionale" }
                guRecommended = $gu
                durationDays  = $days
                startDay      = $startDay
                endDay        = $endDay
                dependsOn     = if ($act.dependsOn) { $act.dependsOn -join ", " } else { "" }
                notes         = if ($act.notes) { $act.notes } else { "" }
            })
    }
}

$totalDays = $currentDay - 1
Write-OK "Totale: $($allActivities.Count) attivita', $totalDays giorni, $totalGU GU"

# ─────────────────────────────────────────────────────────────────────────────
# Ensure output dir
# ─────────────────────────────────────────────────────────────────────────────
if (-not (Test-Path $OutputDir)) {
    New-Item -ItemType Directory -Path $OutputDir -Force | Out-Null
}

# ─────────────────────────────────────────────────────────────────────────────
# Output 1: roadmap.json (enriched)
# ─────────────────────────────────────────────────────────────────────────────
Write-Step "Generazione roadmap.json..."
$enriched = [PSCustomObject]@{
    meta       = [PSCustomObject]@{
        version         = $SCRIPT_VERSION
        generatedAt     = (Get-Date -Format "yyyy-MM-ddTHH:mm:ss")
        conversionRate  = $ConversionRate
        totalActivities = $allActivities.Count
        totalDays       = $totalDays
        totalGU         = $totalGU
        projectName     = if ($input.projectName) { $input.projectName } else { "" }
    }
    activities = $allActivities
}
$jsonPath = Join-Path $OutputDir "roadmap.json"
$enriched | ConvertTo-Json -Depth 10 | 
ForEach-Object { [System.Text.Encoding]::UTF8.GetBytes($_) } |
Set-Content -Path $jsonPath -Encoding Byte
Write-OK "roadmap.json scritto"

# ─────────────────────────────────────────────────────────────────────────────
# Output 2: roadmap.csv
# ─────────────────────────────────────────────────────────────────────────────
Write-Step "Generazione roadmap.csv..."
$csvPath = Join-Path $OutputDir "roadmap.csv"
$csvLines = [System.Collections.Generic.List[string]]::new()
$csvLines.Add("ID,Titolo,Fase,Tipo,GU,GiornoInizio,GiornoFine,DurataGiorni,Dipendenze,Note")

foreach ($a in $allActivities) {
    $safeTitle = '"' + ($a.title -replace '"', '""') + '"'
    $safePhase = '"' + ($a.phaseTitle -replace '"', '""') + '"'
    $safeNotes = '"' + ($a.notes -replace '"', '""') + '"'
    $safeDeps = '"' + ($a.dependsOn -replace '"', '""') + '"'
    $csvLines.Add("$($a.id),$safeTitle,$safePhase,$($a.type),$($a.guRecommended),$($a.startDay),$($a.endDay),$($a.durationDays),$safeDeps,$safeNotes")
}
[System.IO.File]::WriteAllLines($csvPath, $csvLines, [System.Text.Encoding]::UTF8)
Write-OK "roadmap.csv scritto ($($csvLines.Count - 1) righe)"

# ─────────────────────────────────────────────────────────────────────────────
# Output 3: roadmap-gantt.html
# ─────────────────────────────────────────────────────────────────────────────
Write-Step "Generazione roadmap-gantt.html..."

# Build phase groups for rendering
$phaseGroups = [System.Collections.Generic.Dictionary[string, object]]::new()
foreach ($a in $allActivities) {
    if (-not $phaseGroups.ContainsKey($a.phaseId)) {
        $phaseGroups[$a.phaseId] = [PSCustomObject]@{
            id    = $a.phaseId
            title = $a.phaseTitle
            color = $a.phaseColor
            items = [System.Collections.Generic.List[object]]::new()
        }
    }
    $phaseGroups[$a.phaseId].items.Add($a)
}

# Build activity rows HTML
function Get-ActivityRow($act, $totalDays) {
    $barWidth = [Math]::Max(1, [Math]::Round(($act.durationDays / $totalDays) * 100, 1))
    $barOffset = [Math]::Round((($act.startDay - 1) / $totalDays) * 100, 1)
    $typeColor = if ($typeColors.ContainsKey($act.type)) { $typeColors[$act.type] } else { $typeColors["default"] }
    $depStr = if ($act.dependsOn) { "<span class='dep'>dep: $($act.dependsOn)</span>" } else { "" }
    $noteStr = if ($act.notes) { "<span class='note'>$([System.Net.WebUtility]::HtmlEncode($act.notes))</span>" } else { "" }

    return @"
        <tr>
          <td class='col-id'>$([System.Net.WebUtility]::HtmlEncode($act.id))</td>
          <td class='col-title'>
            <strong>$([System.Net.WebUtility]::HtmlEncode($act.title))</strong>
            $depStr $noteStr
          </td>
          <td class='col-type'>$([System.Net.WebUtility]::HtmlEncode($act.type))</td>
          <td class='col-gu'>$($act.guRecommended)</td>
          <td class='col-days'>$($act.durationDays)</td>
          <td class='col-range'>Gg $($act.startDay) &ndash; $($act.endDay)</td>
          <td class='col-gantt'>
            <div class='gantt-track'>
              <div class='gantt-bar' style='margin-left:$($barOffset)%;width:$($barWidth)%;background:$typeColor;' title='Gg $($act.startDay)-$($act.endDay): $($act.title)'></div>
            </div>
          </td>
        </tr>
"@
}

# Build phase sections HTML
$phaseSectionsHtml = ""
$phaseIdx2 = 0
foreach ($phaseKey in $phaseGroups.Keys) {
    $phase = $phaseGroups[$phaseKey]
    $phaseIdx2++
    $rowsHtml = ""
    foreach ($act in $phase.items) {
        $rowsHtml += (Get-ActivityRow $act $totalDays)
    }

    $phaseStart = $phase.items[0].startDay
    $phaseEnd = $phase.items[$phase.items.Count - 1].endDay
    $phaseGU = ($phase.items | Measure-Object -Property guRecommended -Sum).Sum
    $phaseDays = $phaseEnd - $phaseStart + 1

    $phaseSectionsHtml += @"
      <tr class='phase-header'>
        <td colspan='7' style='background:$($phase.color);color:#fff;padding:6px 10px;font-weight:bold;font-size:0.95em;'>
          $([System.Net.WebUtility]::HtmlEncode($phase.title))
          &nbsp;&mdash;&nbsp; Gg $phaseStart &ndash; $phaseEnd ($phaseDays gg, $phaseGU GU)
        </td>
      </tr>
      $rowsHtml
"@
}

# Day ruler ticks for the gantt header
$tickInterval = [Math]::Max(1, [Math]::Ceiling($totalDays / 10))
$ticksHtml = ""
for ($t = 0; $t -le $totalDays; $t += $tickInterval) {
    $pos = [Math]::Round(($t / $totalDays) * 100, 1)
    $ticksHtml += "<span style='position:absolute;left:$($pos)%;font-size:0.65em;color:#666;'>$t</span>"
}

$projectName = if ($input.projectName) { [System.Net.WebUtility]::HtmlEncode($input.projectName) } else { "Progetto" }

$ganttHtml = @"
<!DOCTYPE html>
<html lang="it">
<head>
<meta charset="UTF-8">
<style>
  @page { size: A4 landscape; margin: 15mm; }
  * { box-sizing: border-box; margin: 0; padding: 0; }
  body { font-family: 'Segoe UI', Arial, sans-serif; font-size: 11px; color: #1a1a2e; }
  h2  { font-size: 1.2em; color: #1a3a5c; border-bottom: 2px solid #1a3a5c; padding-bottom: 4px; margin-bottom: 12px; }
  .meta { display: flex; gap: 20px; margin-bottom: 14px; font-size: 0.9em; color: #444; }
  .meta span strong { color: #1a3a5c; }

  table { width: 100%; border-collapse: collapse; font-size: 10px; }
  th    { background: #1a3a5c; color: #fff; padding: 5px 6px; text-align: left; font-weight: 600; }
  td    { padding: 4px 6px; border-bottom: 1px solid #e8e8e8; vertical-align: middle; }
  tr:nth-child(even) td { background: #f7f8fa; }
  tr.phase-header td { background: #1a3a5c; color: #fff; page-break-inside: avoid; }

  .col-id    { width: 45px; font-family: monospace; }
  .col-title { width: 22%; }
  .col-type  { width: 8%; }
  .col-gu    { width: 4%; text-align: right; }
  .col-days  { width: 4%; text-align: right; }
  .col-range { width: 10%; white-space: nowrap; }
  .col-gantt { width: 43%; padding: 3px 6px; }

  .gantt-track { position: relative; height: 14px; background: #eef0f5; border-radius: 3px; overflow: hidden; }
  .gantt-bar   { position: absolute; top: 0; height: 100%; border-radius: 3px; opacity: 0.85; }

  .dep  { display: block; font-size: 0.8em; color: #777; margin-top: 2px; }
  .note { display: block; font-size: 0.8em; color: #555; font-style: italic; margin-top: 1px; }

  .legend { display: flex; gap: 16px; margin-top: 14px; font-size: 0.85em; flex-wrap: wrap; }
  .legend-item { display: flex; align-items: center; gap: 5px; }
  .legend-swatch { width: 14px; height: 14px; border-radius: 3px; }

  .ruler { position: relative; height: 18px; margin-bottom: 2px; }

  tfoot td { font-weight: bold; background: #f0f0f0; border-top: 2px solid #1a3a5c; padding: 5px 6px; }
</style>
</head>
<body>
<h2>9. Roadmap di sviluppo &mdash; $projectName</h2>

<div class="meta">
  <span><strong>Attivita':</strong> $($allActivities.Count)</span>
  <span><strong>Durata totale:</strong> $totalDays giorni lavorativi</span>
  <span><strong>Totale GU:</strong> $totalGU GU (1 GU = 1 giornata/uomo 8h)</span>
</div>

<table>
  <thead>
    <tr>
      <th class="col-id">ID</th>
      <th class="col-title">Attivita'</th>
      <th class="col-type">Tipo</th>
      <th class="col-gu">GU</th>
      <th class="col-days">Gg</th>
      <th class="col-range">Periodo</th>
      <th class="col-gantt">
        <div class="ruler" style="position:relative;height:16px;">$ticksHtml</div>
      </th>
    </tr>
  </thead>
  <tbody>
    $phaseSectionsHtml
  </tbody>
  <tfoot>
    <tr>
      <td colspan="3">TOTALE</td>
      <td>$totalGU</td>
      <td>$totalDays</td>
      <td>Gg 1 &ndash; $totalDays</td>
      <td></td>
    </tr>
  </tfoot>
</table>

<div class="legend">
  <div class="legend-item"><div class="legend-swatch" style="background:#1a3a5c"></div> Tecnico</div>
  <div class="legend-item"><div class="legend-swatch" style="background:#1e6b3c"></div> Funzionale</div>
  <div class="legend-item"><div class="legend-swatch" style="background:#7a4000"></div> Test</div>
  <div class="legend-item"><div class="legend-swatch" style="background:#555555"></div> Documentazione</div>
</div>

<p style="margin-top:10px;font-size:0.8em;color:#888;">
  I valori in "Gg" sono giorni lavorativi relativi (Giorno 1 = primo giorno di lavoro effettivo).
  Nessun riferimento al calendario &mdash; pronto per l'inserimento in strumenti Gantt esterni.
</p>

</body>
</html>
"@

$ganttPath = Join-Path $OutputDir "roadmap-gantt.html"
[System.IO.File]::WriteAllText($ganttPath, $ganttHtml, (New-Object System.Text.UTF8Encoding $true))
Write-OK "roadmap-gantt.html scritto"

# ─────────────────────────────────────────────────────────────────────────────
# Summary
# ─────────────────────────────────────────────────────────────────────────────
Write-Host ""
Write-Host "  +-- Output ------------------------------------------------+" -ForegroundColor Yellow
Write-Host "  |  roadmap.json       -> JSON arricchito con day offsets   |" -ForegroundColor Yellow
Write-Host "  |  roadmap.csv        -> importabile in Excel/Project/Jira |" -ForegroundColor Yellow
Write-Host "  |  roadmap-gantt.html -> sezione Gantt per il PDF          |" -ForegroundColor Yellow
Write-Host "  +-----------------------------------------------------------+" -ForegroundColor Yellow
Write-Host ""
Write-Host "  Prossimo passo: accodare roadmap-gantt.html all'analisi e generare il PDF" -ForegroundColor White
Write-Host "    pdf-export.ps1 -HtmlPath analysis.html (che include gia' il Gantt)" -ForegroundColor Gray
Write-Host ""
