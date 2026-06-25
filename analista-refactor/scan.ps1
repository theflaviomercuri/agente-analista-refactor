#Requires -Version 5.1
<#
.SYNOPSIS
    Scansione deterministica di progetto Angular + BEFFE per l'agente analista-refactor.
    Output: output/scan-report.json

.DESCRIPTION
    Raccoglie in modo deterministico (senza LLM) tutti i dati strutturali del progetto:
    stack, feature areas, componenti, servizi, route, quality signals, statistiche.
    Elimina ~60-70% delle chiamate iterative agli strumenti da parte dell'LLM.
    Il file prodotto (scan-report.json) è la fonte primaria per l'agente.

.PARAMETER ProjectRoot
    Root del repository. Se omesso, viene rilevata automaticamente risalendo dall'ubicazione dello script.

.PARAMETER OutputDir
    Directory di output. Default: <script-dir>/output/

.EXAMPLE
    cd C:\my-project
    .\.github\agents\analista-refactor\scan.ps1
#>
param(
    [string]$ProjectRoot = "",
    [string]$OutputDir = ""
)

Set-StrictMode -Off
$ErrorActionPreference = "SilentlyContinue"
$SCRIPT_VERSION = "1.1.0"
$EXCLUDE_DIRS = "node_modules|\.git|dist|\.angular|coverage|bin|obj|packages|\.vs"

# ─────────────────────────────────────────────────────────────────────────────
# Console helpers
# ─────────────────────────────────────────────────────────────────────────────
function Write-Step { param($m) Write-Host "  >> $m" -ForegroundColor Cyan }
function Write-OK { param($m) Write-Host "  OK $m" -ForegroundColor Green }
function Write-Warn { param($m) Write-Host "  !! $m" -ForegroundColor Yellow }

# ─────────────────────────────────────────────────────────────────────────────
# Project root detection
# ─────────────────────────────────────────────────────────────────────────────
function Resolve-ProjectRoot {
    $dir = $PSScriptRoot
    for ($i = 0; $i -lt 8; $i++) {
        if ((Test-Path "$dir\package.json") -or
            (Test-Path "$dir\*.sln") -or
            (Test-Path "$dir\pom.xml") -or
            (Test-Path "$dir\build.gradle")) { return $dir }
        $parent = Split-Path $dir -Parent
        if ($parent -eq $dir) { break }
        $dir = $parent
    }
    return $PWD.Path
}

# ─────────────────────────────────────────────────────────────────────────────
# Utility: count lines in a file
# ─────────────────────────────────────────────────────────────────────────────
function Get-LineCount([string]$f) {
    if (-not (Test-Path $f)) { return 0 }
    $raw = Get-Content $f -Raw -ErrorAction SilentlyContinue
    if (-not $raw) { return 0 }
    $raw.Split("`n").Count
}

# ─────────────────────────────────────────────────────────────────────────────
# Utility: relative path from root
# ─────────────────────────────────────────────────────────────────────────────
function Rel([string]$abs, [string]$root) {
    $abs.Replace($root, "").TrimStart("\", "/").Replace("\", "/")
}

# ─────────────────────────────────────────────────────────────────────────────
# Utility: Get all files excluding common noise dirs
# ─────────────────────────────────────────────────────────────────────────────
function Get-CleanFiles([string]$root, [string]$filter) {
    Get-ChildItem -Path $root -Recurse -Filter $filter -ErrorAction SilentlyContinue |
    Where-Object { $_.FullName -notmatch $EXCLUDE_DIRS }
}

# ─────────────────────────────────────────────────────────────────────────────
# Grep: find pattern in files, return list of { file, lineNumber, snippet }
# ─────────────────────────────────────────────────────────────────────────────
function Grep-Files([string]$root, [string[]]$extensions, [string]$pattern, [int]$maxResults = 30) {
    $results = [System.Collections.Generic.List[object]]::new()
    foreach ($ext in $extensions) {
        Get-CleanFiles $root $ext | ForEach-Object {
            if ($results.Count -ge $maxResults) { return }
            $lines = Get-Content $_.FullName -ErrorAction SilentlyContinue
            if (-not $lines) { return }
            $lineNum = 0
            foreach ($line in $lines) {
                $lineNum++
                if ($line -match $pattern) {
                    $results.Add([PSCustomObject]@{
                            file    = Rel $_.FullName $root
                            line    = $lineNum
                            snippet = $line.Trim().Substring(0, [Math]::Min(100, $line.Trim().Length))
                        })
                    if ($results.Count -ge $maxResults) { break }
                }
            }
        }
    }
    return , $results.ToArray()
}

# ─────────────────────────────────────────────────────────────────────────────
# Angular frontend detection
# ─────────────────────────────────────────────────────────────────────────────
function Find-FrontendRoot([string]$root) {
    foreach ($candidate in @($root, "$root\ClientApp", "$root\frontend", "$root\client", "$root\ui", "$root\webapp", "$root\app")) {
        if (-not (Test-Path $candidate)) { continue }
        if (Test-Path "$candidate\angular.json") { return $candidate }
        $pkg = "$candidate\package.json"
        if (Test-Path $pkg) {
            $j = Get-Content $pkg -Raw -ErrorAction SilentlyContinue | ConvertFrom-Json -ErrorAction SilentlyContinue
            if ($j -and $j.dependencies -and $j.dependencies.'@angular/core') { return $candidate }
        }
    }
    return $null
}

# ─────────────────────────────────────────────────────────────────────────────
# Route extraction from a routing module file
# ─────────────────────────────────────────────────────────────────────────────
function Get-RoutesFromFile([string]$filePath) {
    if (-not (Test-Path $filePath)) { return @() }
    $content = Get-Content $filePath -Raw -ErrorAction SilentlyContinue
    if (-not $content) { return @() }

    $routes = [System.Collections.Generic.List[object]]::new()

    # Extract all path values
    $pathRx = [regex]::Matches($content, "path\s*:\s*[`"']([^`"']*)[`"']")
    # Extract all component references
    $compRx = [regex]::Matches($content, "component\s*:\s*(\w+)")
    # Extract lazy load imports
    $lazyRx = [regex]::Matches($content, "import\([`"']([^`"']+)[`"']\)")
    # Extract resolvers
    $resRx = [regex]::Matches($content, "resolve\s*:\s*\{[^}]+\}")

    foreach ($pm in $pathRx) {
        $routes.Add([PSCustomObject]@{ path = $pm.Groups[1].Value })
    }
    foreach ($cm in $compRx) {
        $routes.Add([PSCustomObject]@{ component = $cm.Groups[1].Value })
    }
    foreach ($lm in $lazyRx) {
        $routes.Add([PSCustomObject]@{ lazyModule = $lm.Groups[1].Value })
    }
    foreach ($rm in $resRx) {
        $routes.Add([PSCustomObject]@{ resolver = $rm.Value.Trim().Substring(0, [Math]::Min(80, $rm.Value.Trim().Length)) })
    }

    # Deduplicated summary
    return [PSCustomObject]@{
        paths        = @($pathRx | ForEach-Object { $_.Groups[1].Value })
        components   = @($compRx | ForEach-Object { $_.Groups[1].Value } | Select-Object -Unique)
        lazyModules  = @($lazyRx | ForEach-Object { $_.Groups[1].Value } | Select-Object -Unique)
        hasResolvers = ($resRx.Count -gt 0)
        hasGuards    = ($content -match "canActivate|canDeactivate|canLoad")
        hasChildren  = ($content -match "children\s*:")
    }
}

# ─────────────────────────────────────────────────────────────────────────────
# Build feature area tree from app directory
# ─────────────────────────────────────────────────────────────────────────────
function Get-FeatureAreas([string]$appDir, [string]$feRoot) {
    $script:_feAreas = [System.Collections.Generic.List[object]]::new()
    if (-not (Test-Path $appDir)) { return , $script:_feAreas.ToArray() }

    $crossCutting = @("common", "shared", "core", "components", "ngrx", "api", "services", "environments", "assets")

    $dirs = @(Get-ChildItem -Path $appDir -Directory -ErrorAction SilentlyContinue |
        Where-Object { $_.FullName -notmatch $EXCLUDE_DIRS })

    foreach ($dirItem in $dirs) {
        $areaDir = $dirItem.FullName
        $areaName = $dirItem.Name
        $isCross = $crossCutting -contains $areaName

        # Find routing file
        $routingFile = Get-ChildItem -Path $areaDir -Filter "*routing*module*" -Recurse -ErrorAction SilentlyContinue |
        Where-Object { $_.FullName -notmatch $EXCLUDE_DIRS } | Select-Object -First 1

        # Enumerate key files
        $components = @(Get-CleanFiles $areaDir "*.component.ts" | ForEach-Object { Rel $_.FullName $feRoot })
        $services = @(Get-CleanFiles $areaDir "*.service.ts"   | ForEach-Object { Rel $_.FullName $feRoot })
        $resolvers = @(Get-CleanFiles $areaDir "*.resolver.ts"  | ForEach-Object { Rel $_.FullName $feRoot })
        $specs = @(Get-CleanFiles $areaDir "*.spec.ts"      | ForEach-Object { $_.FullName })
        $htmlFiles = @(Get-CleanFiles $areaDir "*.component.html" | ForEach-Object { $_.FullName })
        $scssFiles = @(Get-CleanFiles $areaDir "*.component.scss" | ForEach-Object { $_.FullName })
        $extensions = @(Get-CleanFiles $areaDir "*.extensions.ts" | ForEach-Object { Rel $_.FullName $feRoot })
        $providers = @(Get-CleanFiles $areaDir "*.providers.ts"  | ForEach-Object { Rel $_.FullName $feRoot })

        # Large template files (>100 lines)
        $largeTemplates = @(
            Get-CleanFiles $areaDir "*.component.html" |
            Where-Object { (Get-LineCount $_.FullName) -gt 100 } |
            ForEach-Object { [PSCustomObject]@{
                    file  = Rel $_.FullName $feRoot
                    lines = Get-LineCount $_.FullName
                } }
        )

        # Sub-directories (second level feature structure)
        $subDirs = @(
            Get-ChildItem -Path $areaDir -Directory -ErrorAction SilentlyContinue |
            Where-Object { $_.FullName -notmatch $EXCLUDE_DIRS } |
            ForEach-Object { $_.Name }
        )

        # Routes
        $routes = if ($routingFile) { Get-RoutesFromFile $routingFile.FullName } else { $null }

        $script:_feAreas.Add([PSCustomObject]@{
                name           = $areaName
                path           = Rel $areaDir $feRoot
                isCrossCutting = $isCross
                routingFile    = if ($routingFile) { Rel $routingFile.FullName $feRoot } else { "" }
                routes         = $routes
                subDirectories = $subDirs
                components     = $components
                services       = $services
                resolvers      = $resolvers
                extensions     = $extensions
                providers      = $providers
                hasModule      = ((Test-Path "$areaDir\*.module.ts") -or (Get-CleanFiles $areaDir "*.module.ts").Count -gt 0)
                stats          = [PSCustomObject]@{
                    componentFiles = $components.Count
                    serviceFiles   = $services.Count
                    specFiles      = $specs.Count
                    htmlTemplates  = $htmlFiles.Count
                    scssFiles      = $scssFiles.Count
                    extensionFiles = $extensions.Count
                    providerFiles  = $providers.Count
                    largeTemplates = $largeTemplates
                }
            })
    }

    return , $script:_feAreas.ToArray()
}

# ─────────────────────────────────────────────────────────────────────────────
# Cross-cutting Angular (pipes, directives, guards, interceptors)
# ─────────────────────────────────────────────────────────────────────────────
function Get-CrossCuttingFE([string]$appDir, [string]$feRoot) {
    function EnumFiles($dir, $filter) {
        if (-not (Test-Path $dir)) { return @() }
        @(Get-CleanFiles $dir $filter | ForEach-Object {
                [PSCustomObject]@{
                    name    = $_.BaseName
                    file    = Rel $_.FullName $feRoot
                    hasSpec = (Test-Path ($_.FullName -replace "\.ts$", ".spec.ts"))
                    lines   = Get-LineCount $_.FullName
                }
            })
    }

    $commonDir = @("$appDir\common", "$appDir\shared", "$appDir\core") |
    Where-Object { Test-Path $_ } | Select-Object -First 1

    return [PSCustomObject]@{
        pipes        = EnumFiles $commonDir "*.pipe.ts"
        directives   = EnumFiles $commonDir "*.directive.ts"
        guards       = EnumFiles $commonDir "*.guard.ts"
        interceptors = EnumFiles $commonDir "*.interceptor.ts"
        resolvers    = EnumFiles $commonDir "*.resolver.ts"
        services     = EnumFiles $commonDir "*.service.ts"
        pipes_global = @(Get-CleanFiles $appDir "*.pipe.ts" | ForEach-Object {
                [PSCustomObject]@{ name = $_.BaseName; file = Rel $_.FullName $feRoot }
            } | Where-Object { $_.file -notmatch "node_modules" } | Select-Object -First 30)
    }
}

# ─────────────────────────────────────────────────────────────────────────────
# NgRx store detection
# ─────────────────────────────────────────────────────────────────────────────
function Get-NgRxInfo([string]$appDir, [string]$feRoot) {
    $reducers = @(Get-CleanFiles $appDir "*.reducer.ts" | ForEach-Object { Rel $_.FullName $feRoot })
    $effects = @(Get-CleanFiles $appDir "*.effects.ts" | ForEach-Object { Rel $_.FullName $feRoot })
    $actions = @(Get-CleanFiles $appDir "*.actions.ts" | ForEach-Object { Rel $_.FullName $feRoot })
    $models = @(Get-CleanFiles $appDir "*.model.ts"   | ForEach-Object { Rel $_.FullName $feRoot })
    $selectors = @(Get-CleanFiles $appDir "*.selectors.ts" | ForEach-Object { Rel $_.FullName $feRoot })
    $storeFile = @(Get-CleanFiles $appDir "store.ts"     | ForEach-Object { Rel $_.FullName $feRoot })

    return [PSCustomObject]@{
        hasNgrx    = ($reducers.Count -gt 0 -or $effects.Count -gt 0)
        reducers   = $reducers
        effects    = $effects
        actions    = $actions
        selectors  = $selectors
        models     = $models
        storeFiles = $storeFile
    }
}

# ─────────────────────────────────────────────────────────────────────────────
# Formly custom types detection
# ─────────────────────────────────────────────────────────────────────────────
function Get-FormlyTypes([string]$appDir, [string]$feRoot) {
    # Formly types are usually in components/formly/ or shared/formly/
    $formlyDirs = @("$appDir\components\formly", "$appDir\shared\formly", "$appDir\formly") |
    Where-Object { Test-Path $_ }

    $types = [System.Collections.Generic.List[object]]::new()
    foreach ($fd in $formlyDirs) {
        Get-ChildItem -Path $fd -Directory -ErrorAction SilentlyContinue | ForEach-Object {
            $typeName = $_.Name
            $compFile = Get-CleanFiles $_.FullName "*.component.ts" | Select-Object -First 1
            $types.Add([PSCustomObject]@{
                    name      = $typeName
                    path      = Rel $_.FullName $feRoot
                    hasSpec   = ((Get-CleanFiles $_.FullName "*.spec.ts").Count -gt 0)
                    fileCount = (Get-CleanFiles $_.FullName "*").Count
                })
        }
    }
    return , $types.ToArray()
}

# ─────────────────────────────────────────────────────────────────────────────
# Generated API clients detection
# ─────────────────────────────────────────────────────────────────────────────
function Get-ApiClients([string]$feRoot) {
    $apiDir = "$feRoot\src\api"
    if (-not (Test-Path $apiDir)) { return @() }
    @(Get-ChildItem -Path $apiDir -Filter "*.ts" -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -ne "index.ts" } |
        ForEach-Object {
            [PSCustomObject]@{
                name  = $_.BaseName
                file  = Rel $_.FullName $feRoot
                lines = Get-LineCount $_.FullName
            }
        })
}

# ─────────────────────────────────────────────────────────────────────────────
# BEFFE .NET scanning
# ─────────────────────────────────────────────────────────────────────────────
function Get-BeffeNetInfo([string]$root) {
    $csproj = Get-ChildItem -Path $root -Filter "*.csproj" -ErrorAction SilentlyContinue |
    Where-Object { $_.FullName -notmatch $EXCLUDE_DIRS } | Select-Object -First 1
    if (-not $csproj) { return $null }

    $csprojContent = Get-Content $csproj.FullName -Raw -ErrorAction SilentlyContinue
    $targetFw = if ($csprojContent -match '<TargetFramework[^>]*>([^<]+)<') { $Matches[1] }
    elseif ($csprojContent -match 'TargetFrameworkVersion.*?([0-9.]+)') { $Matches[1] }
    else { "unknown" }

    function EnumBeffeFiles($subDir, $filter) {
        $dir = Join-Path $root $subDir
        if (-not (Test-Path $dir)) { return @() }
        @(Get-CleanFiles $dir $filter | ForEach-Object {
                [PSCustomObject]@{
                    name  = $_.BaseName
                    file  = Rel $_.FullName $root
                    lines = Get-LineCount $_.FullName
                }
            })
    }

    # packages.config parsing for NuGet
    $packagesConfig = "$root\packages.config"
    $nugetPackages = @()
    if (Test-Path $packagesConfig) {
        $xml = [xml](Get-Content $packagesConfig -Raw -ErrorAction SilentlyContinue)
        if ($xml) {
            $nugetPackages = @($xml.packages.package | ForEach-Object {
                    if ($_) { "$($_.id)@$($_.version)" }
                } | Where-Object { $_ })
        }
    }

    return [PSCustomObject]@{
        projectFile          = Rel $csproj.FullName $root
        targetFramework      = $targetFw
        controllers          = EnumBeffeFiles "Controllers" "*.cs"
        generatedControllers = EnumBeffeFiles "GeneratedControllers" "*.cs"
        filters              = EnumBeffeFiles "Filters" "*.cs"
        helpers              = EnumBeffeFiles "Helpers" "*.cs"
        config               = EnumBeffeFiles "Config" "*.cs"
        models               = EnumBeffeFiles "Models" "*.cs"
        mappings             = EnumBeffeFiles "Mappings" "*.cs"
        viewControllers      = EnumBeffeFiles "ViewControllers" "*.cs"
        nugetPackages        = $nugetPackages | Select-Object -First 50
    }
}

# ─────────────────────────────────────────────────────────────────────────────
# BEFFE Java scanning
# ─────────────────────────────────────────────────────────────────────────────
function Get-BeffeJavaInfo([string]$root) {
    $pom = Get-ChildItem -Path $root -Filter "pom.xml" -ErrorAction SilentlyContinue | Select-Object -First 1
    $gradle = Get-ChildItem -Path $root -Filter "build.gradle" -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $pom -and -not $gradle) { return $null }

    $buildTool = if ($pom) { "Maven" } else { "Gradle" }
    $javaVersion = "unknown"
    if ($pom) {
        $content = Get-Content $pom.FullName -Raw -ErrorAction SilentlyContinue
        if ($content -match '<java.version>([^<]+)<') { $javaVersion = $Matches[1] }
        elseif ($content -match '<source>([0-9]+)</source>') { $javaVersion = $Matches[1] }
    }

    $controllers = @(Get-CleanFiles $root "*Controller.java" | ForEach-Object {
            [PSCustomObject]@{ name = $_.BaseName; file = Rel $_.FullName $root; lines = Get-LineCount $_.FullName }
        })
    $services = @(Get-CleanFiles $root "*Service.java" | ForEach-Object {
            [PSCustomObject]@{ name = $_.BaseName; file = Rel $_.FullName $root; lines = Get-LineCount $_.FullName }
        })

    return [PSCustomObject]@{
        buildTool   = $buildTool
        javaVersion = $javaVersion
        controllers = $controllers
        services    = $services
    }
}

# ─────────────────────────────────────────────────────────────────────────────
# Quality signals
# ─────────────────────────────────────────────────────────────────────────────
function Get-QualitySignals([string]$feRoot, [string]$root) {
    Write-Step "Quality signals: inline styles..."
    $inlineStyles = Grep-Files $feRoot @("*.html") 'style\s*=\s*"[^"]{15,}"' 25

    Write-Step "Quality signals: hardcoded HTTP URLs..."
    $hardcodedUrls = Grep-Files $feRoot @("*.ts") "https?://(?!localhost|127\.0\.0\.1)[a-zA-Z0-9.\-]{5,}" 20

    Write-Step "Quality signals: lorem ipsum / placeholder text..."
    $loremIpsum = Grep-Files (Join-Path $feRoot "src") @("*.html", "*.ts") "lorem ipsum|repellendus|ullamcorper|Lorem Ipsum" 15

    Write-Step "Quality signals: obsolete files..."
    $obsoleteFiles = @(
        Get-ChildItem -Path $root -Recurse -ErrorAction SilentlyContinue |
        Where-Object { $_.FullName -notmatch $EXCLUDE_DIRS } |
        Where-Object { $_.Name -match "old|Old|OLD|deprecated|Deprecated|\.bak|_backup|moduleOld|moduleOld" } |
        Where-Object { $_.Extension -match "\.(ts|html|scss|cs|java)$" } |
        ForEach-Object { Rel $_.FullName $root }
    )

    Write-Step "Quality signals: large TypeScript files (>200 lines)..."
    $largeFiles = @(
        Get-CleanFiles (Join-Path $feRoot "src") "*.ts" |
        Where-Object { $_.Name -notmatch "\.spec\." } |
        ForEach-Object {
            $lc = Get-LineCount $_.FullName
            if ($lc -gt 200) { [PSCustomObject]@{ file = Rel $_.FullName $feRoot; lines = $lc } }
        } | Where-Object { $_ } | Sort-Object lines -Descending | Select-Object -First 20
    )

    Write-Step "Quality signals: test coverage ratio..."
    $srcTs = @(Get-CleanFiles (Join-Path $feRoot "src\app") "*.ts" | Where-Object { $_.Name -notmatch "\.spec\." })
    $specTs = @(Get-CleanFiles (Join-Path $feRoot "src\app") "*.spec.ts")
    $coverPct = if ($srcTs.Count -gt 0) { [Math]::Round($specTs.Count * 100 / $srcTs.Count) } else { 0 }

    Write-Step "Quality signals: commented-out code blocks..."
    $commentedCode = Grep-Files (Join-Path $feRoot "src\app") @("*.ts", "*.html") "//\s*<[a-zA-Z]|//.*component\s*\(|<!--\s*<[a-zA-Z][^>]{5}" 15

    return [PSCustomObject]@{
        inlineStyles        = $inlineStyles
        hardcodedUrls       = $hardcodedUrls
        loremIpsumFound     = $loremIpsum
        obsoleteFiles       = $obsoleteFiles
        largeFiles          = $largeFiles
        commentedCodeBlocks = $commentedCode
        testCoverage        = [PSCustomObject]@{
            sourceFiles  = $srcTs.Count
            specFiles    = $specTs.Count
            coverPercent = $coverPct
        }
    }
}

# ─────────────────────────────────────────────────────────────────────────────
# Global statistics
# ─────────────────────────────────────────────────────────────────────────────
function Get-Statistics([string]$appDir) {
    [PSCustomObject]@{
        components    = @(Get-CleanFiles $appDir "*.component.ts"     | Where-Object { $_.Name -notmatch "\.spec\." }).Count
        services      = @(Get-CleanFiles $appDir "*.service.ts"       | Where-Object { $_.Name -notmatch "\.spec\." }).Count
        pipes         = @(Get-CleanFiles $appDir "*.pipe.ts"          | Where-Object { $_.Name -notmatch "\.spec\." }).Count
        directives    = @(Get-CleanFiles $appDir "*.directive.ts"     | Where-Object { $_.Name -notmatch "\.spec\." }).Count
        guards        = @(Get-CleanFiles $appDir "*.guard.ts"         | Where-Object { $_.Name -notmatch "\.spec\." }).Count
        interceptors  = @(Get-CleanFiles $appDir "*.interceptor.ts"   | Where-Object { $_.Name -notmatch "\.spec\." }).Count
        resolvers     = @(Get-CleanFiles $appDir "*.resolver.ts"      | Where-Object { $_.Name -notmatch "\.spec\." }).Count
        modules       = @(Get-CleanFiles $appDir "*.module.ts"        | Where-Object { $_.Name -notmatch "\.spec\." }).Count
        reducers      = @(Get-CleanFiles $appDir "*.reducer.ts"       | Where-Object { $_.Name -notmatch "\.spec\." }).Count
        effects       = @(Get-CleanFiles $appDir "*.effects.ts"       | Where-Object { $_.Name -notmatch "\.spec\." }).Count
        htmlTemplates = @(Get-CleanFiles $appDir "*.component.html").Count
        scssFiles     = @(Get-CleanFiles $appDir "*.component.scss").Count
        specFiles     = @(Get-CleanFiles $appDir "*.spec.ts").Count
        totalTsFiles  = @(Get-CleanFiles $appDir "*.ts").Count
    }
}

# ─────────────────────────────────────────────────────────────────────────────
# MAIN
# ─────────────────────────────────────────────────────────────────────────────
Write-Host ""
Write-Host "================================================================" -ForegroundColor Blue
Write-Host "  analista-refactor - scan.ps1 v$SCRIPT_VERSION" -ForegroundColor Blue
Write-Host "================================================================" -ForegroundColor Blue
Write-Host ""

# ── Resolve paths ─────────────────────────────────────────────────────────────
if (-not $ProjectRoot) { $ProjectRoot = Resolve-ProjectRoot }
if (-not $OutputDir) { $OutputDir = Join-Path $PSScriptRoot "output" }
$ProjectRoot = (Resolve-Path $ProjectRoot).Path
if (-not (Test-Path $OutputDir)) { New-Item -ItemType Directory -Path $OutputDir -Force | Out-Null }

Write-OK "Project root : $ProjectRoot"
Write-OK "Output dir   : $OutputDir"

# ── Frontend detection ────────────────────────────────────────────────────────
Write-Step "Detecting frontend root..."
$feRoot = Find-FrontendRoot $ProjectRoot
if (-not $feRoot) { Write-Warn "Angular frontend not detected"; $feRoot = $ProjectRoot }
else { Write-OK  "Frontend root: $feRoot" }

$appDir = "$feRoot\src\app"
$packageJson = "$feRoot\package.json"

# ── Parse package.json ───────────────────────────────────────────────────────
Write-Step "Parsing package.json..."
$pkg = $null
if (Test-Path $packageJson) {
    $pkg = Get-Content $packageJson -Raw | ConvertFrom-Json -ErrorAction SilentlyContinue
}

$angularVersion = if ($pkg -and $pkg.dependencies.'@angular/core') {
    $pkg.dependencies.'@angular/core' -replace "[^0-9.]", ""
}
else { "unknown" }

$keyDeps = if ($pkg) {
    $allDeps = @{}
    if ($pkg.dependencies) { $pkg.dependencies.PSObject.Properties    | ForEach-Object { $allDeps[$_.Name] = $_.Value } }
    if ($pkg.devDependencies) { $pkg.devDependencies.PSObject.Properties | ForEach-Object { $allDeps["dev:$($_.Name)"] = $_.Value } }
    $allDeps
}
else { @{} }

# Detect architecture flags from deps
$usesNgrx = $keyDeps.ContainsKey("@ngrx/store") -or $keyDeps.ContainsKey("@ngrx/effects")
$usesFormly = $keyDeps.Keys -match "formly"
$usesRxjs = $keyDeps.ContainsKey("rxjs")
$usesAkita = $keyDeps.Keys -match "akita"
$usesSignals = $angularVersion -and [version]::TryParse(($angularVersion -replace "[^0-9.]", ""), [ref]$null) -and
[version]($angularVersion -replace "[^0-9.]", "") -ge [version]"17.0.0"

$designSystem = if ($keyDeps.Keys -match "sirio|primeng|ng-zorro|ant-design") {
    ($keyDeps.Keys | Where-Object { $_ -match "sirio|primeng|ng-zorro|ant-design" } | Select-Object -First 1)
}
else { "none detected" }

$formLibraries = @($keyDeps.Keys | Where-Object { $_ -match "formly|form|reactive" } | Where-Object { $_ -notmatch "dev:" })

Write-OK "Angular $angularVersion | NgRx:$usesNgrx | Formly:$($usesFormly -as [bool]) | Design:$designSystem"

# ── angular.json ─────────────────────────────────────────────────────────────
$angularJson = $null
if (Test-Path "$feRoot\angular.json") {
    $angularJson = Get-Content "$feRoot\angular.json" -Raw | ConvertFrom-Json -ErrorAction SilentlyContinue
}
$appProjectName = if ($angularJson -and $angularJson.defaultProject) { $angularJson.defaultProject }
elseif ($pkg -and $pkg.name) { $pkg.name }
else { Split-Path $ProjectRoot -Leaf }

# ── Feature areas ─────────────────────────────────────────────────────────────
Write-Step "Scanning feature areas under src/app..."
$featureAreas = Get-FeatureAreas $appDir $feRoot
Write-OK "$($featureAreas.Count) areas found"

# ── Cross-cutting ─────────────────────────────────────────────────────────────
Write-Step "Scanning cross-cutting (pipes, directives, guards, interceptors)..."
$crossCutting = Get-CrossCuttingFE $appDir $feRoot

# ── NgRx ─────────────────────────────────────────────────────────────────────
Write-Step "Scanning NgRx store..."
$ngrx = Get-NgRxInfo $appDir $feRoot

# ── Formly ───────────────────────────────────────────────────────────────────
Write-Step "Scanning Formly custom types..."
$formlyTypes = Get-FormlyTypes $appDir $feRoot

# ── API clients ───────────────────────────────────────────────────────────────
Write-Step "Scanning generated API clients..."
$apiClients = Get-ApiClients $feRoot

# ── Styles ───────────────────────────────────────────────────────────────────
$stylesFile = "$feRoot\src\styles.scss"
$stylesContent = if (Test-Path $stylesFile) { Get-Content $stylesFile -Raw } else { "" }
$dsImports = @([regex]::Matches($stylesContent, "@import\s+[`"']([^`"']+)[`"']") | ForEach-Object { $_.Groups[1].Value })

# ── BEFFE ─────────────────────────────────────────────────────────────────────
Write-Step "Scanning BEFFE..."
$beffe = Get-BeffeNetInfo  $ProjectRoot
$beffeJava = Get-BeffeJavaInfo $ProjectRoot
if ($beffe) { Write-OK "BEFFE .NET detected: $($beffe.targetFramework)" }
if ($beffeJava) { Write-OK "BEFFE Java detected: $($beffeJava.javaVersion)" }
if (-not $beffe -and -not $beffeJava) { Write-Warn "No BEFFE detected" }

# ── Quality signals ───────────────────────────────────────────────────────────
Write-Step "Running quality signal analysis..."
$quality = Get-QualitySignals $feRoot $ProjectRoot

# ── Statistics ────────────────────────────────────────────────────────────────
Write-Step "Computing statistics..."
$stats = Get-Statistics $appDir

# ─────────────────────────────────────────────────────────────────────────────
# Assemble report
# ─────────────────────────────────────────────────────────────────────────────
$report = [PSCustomObject]@{
    meta           = [PSCustomObject]@{
        scriptVersion = $SCRIPT_VERSION
        generatedAt   = (Get-Date -Format "o")
        projectRoot   = $ProjectRoot
        frontendRoot  = $feRoot
        projectName   = $appProjectName
    }
    projectType    = [PSCustomObject]@{
        hasFrontend  = ($feRoot -ne $null)
        frontendPath = if ($feRoot) { Rel $feRoot $ProjectRoot } else { "" }
        sameRepo     = ($feRoot -and ($feRoot -ne $ProjectRoot -or (Test-Path "$ProjectRoot\*.csproj") -or (Test-Path "$ProjectRoot\pom.xml")))
        hasNetBeffe  = ($beffe -ne $null)
        hasJavaBeffe = ($beffeJava -ne $null)
    }
    frontend       = [PSCustomObject]@{
        angularVersion  = $angularVersion
        projectName     = $appProjectName
        architecture    = [PSCustomObject]@{
            usesNgModule   = ($null -ne (Get-CleanFiles $appDir "*.module.ts" | Select-Object -First 1))
            usesStandalone = ($keyDeps.ContainsKey("@angular/core") -and $usesSignals)
            usesSignals    = $usesSignals
            usesNgrx       = $usesNgrx
            usesFormly     = ($usesFormly -as [bool])
            usesRxjs       = $usesRxjs
            usesAkita      = ($usesAkita -as [bool])
            designSystem   = $designSystem
            formLibraries  = $formLibraries
            cssFramework   = if ($stylesContent -match "sirio-kit-web") { "sirio-kit-web" }
            elseif ($stylesContent -match "bootstrap") { "bootstrap" }
            elseif ($stylesContent -match "tailwind") { "tailwind" }
            else { "custom" }
        }
        keyDependencies = [PSCustomObject]@{
            angular      = $angularVersion
            rxjs         = if ($keyDeps.ContainsKey("rxjs")) { $keyDeps["rxjs"] } else { "" }
            ngrx         = if ($keyDeps.ContainsKey("@ngrx/store")) { $keyDeps["@ngrx/store"] } else { "" }
            formly       = if ($keyDeps.ContainsKey("@ngx-formly/core")) { $keyDeps["@ngx-formly/core"] } else { "" }
            designSystem = if ($keyDeps.ContainsKey($designSystem)) { $keyDeps[$designSystem] } else { "" }
        }
        appStructure    = [PSCustomObject]@{
            featureAreas = $featureAreas
            crossCutting = $crossCutting
            ngrx         = $ngrx
            formlyTypes  = $formlyTypes
            apiClients   = $apiClients
            styles       = [PSCustomObject]@{
                mainStyleFile = if (Test-Path $stylesFile) { "src/styles.scss" } else { "" }
                dsImports     = $dsImports
            }
        }
    }
    beffe          = $beffe
    beffeJava      = $beffeJava
    qualitySignals = $quality
    statistics     = $stats
}

# ─────────────────────────────────────────────────────────────────────────────
# Write output
# ─────────────────────────────────────────────────────────────────────────────
$outFile = Join-Path $OutputDir "scan-report.json"
$report | ConvertTo-Json -Depth 12 -Compress:$false | Set-Content $outFile -Encoding UTF8
$size = (Get-Item $outFile).Length
Write-Host ""
Write-OK "scan-report.json written: $outFile ($([Math]::Round($size/1024, 1)) KB)"
Write-Host ""
Write-Host "  ┌─ Summary ───────────────────────────────────────────────────┐" -ForegroundColor Yellow
Write-Host "  │  Components   : $($stats.components.ToString().PadLeft(5))                                       │" -ForegroundColor Yellow
Write-Host "  │  Services     : $($stats.services.ToString().PadLeft(5))                                       │" -ForegroundColor Yellow
Write-Host "  │  Pipes        : $($stats.pipes.ToString().PadLeft(5))                                       │" -ForegroundColor Yellow
Write-Host "  │  Directives   : $($stats.directives.ToString().PadLeft(5))                                       │" -ForegroundColor Yellow
Write-Host "  │  Guards       : $($stats.guards.ToString().PadLeft(5))                                       │" -ForegroundColor Yellow
Write-Host "  │  Interceptors : $($stats.interceptors.ToString().PadLeft(5))                                       │" -ForegroundColor Yellow
Write-Host "  │  Spec files   : $($stats.specFiles.ToString().PadLeft(5))  / $($stats.totalTsFiles) total TS               │" -ForegroundColor Yellow
Write-Host "  │  Feature areas: $($featureAreas.Count.ToString().PadLeft(5))                                       │" -ForegroundColor Yellow
Write-Host "  │  Formly types : $($formlyTypes.Count.ToString().PadLeft(5))                                       │" -ForegroundColor Yellow
Write-Host "  │  Quality flags:                                             │" -ForegroundColor Yellow
Write-Host "  │    inline styles  : $($quality.inlineStyles.Count.ToString().PadLeft(3))                                    │" -ForegroundColor Yellow
Write-Host "  │    hardcoded URLs : $($quality.hardcodedUrls.Count.ToString().PadLeft(3))                                    │" -ForegroundColor Yellow
Write-Host "  │    lorem ipsum    : $($quality.loremIpsumFound.Count.ToString().PadLeft(3))                                    │" -ForegroundColor Yellow
Write-Host "  │    obsolete files : $($quality.obsoleteFiles.Count.ToString().PadLeft(3))                                    │" -ForegroundColor Yellow
Write-Host "  │    large TS files : $($quality.largeFiles.Count.ToString().PadLeft(3))                                    │" -ForegroundColor Yellow
Write-Host "  │    test coverage  : $($quality.testCoverage.coverPercent.ToString().PadLeft(3))%                                   │" -ForegroundColor Yellow
Write-Host "  └─────────────────────────────────────────────────────────────┘" -ForegroundColor Yellow
Write-Host ""
Write-Host "  Next step: open GitHub Copilot Chat -> Agent Mode -> @analista-refactor" -ForegroundColor White
Write-Host ""
