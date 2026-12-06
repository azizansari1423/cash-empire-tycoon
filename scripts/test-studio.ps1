# scripts/test-studio.ps1
# Automated Studio test runner for Cash Empire Tycoon.
#
# Usage (from repository root):
#   .\scripts\test-studio.ps1 -SkipLune
#       Stage 1 local-place mode: T-guid passes; T-stage1-01 FAILS (GetDataStore at module
#       level requires a published place). Use this to verify fixture + pipeline only.
#
#   .\scripts\test-studio.ps1 -PlaceId <id> -UniverseId <id> [-SkipLune]
#       Stage 1 published-place mode: all three suites run against a live Roblox place.
#       T-stage1-01 passes. Requires a private test universe set up once (see below).
#
#   .\scripts\test-studio.ps1 -StudioTimeout 180
#       Extend Studio wait timeout (default 120 s).
#
# ONE-TIME SETUP for published-place mode:
#   1. Create a new private experience on https://create.roblox.com (name: CashEmpireTest).
#   2. Note the PlaceId and UniverseId from the experience URL / dashboard.
#   3. In Studio: open the place, enable "Allow API Services" (Game Settings > Security).
#   4. Use Rojo to sync RobloxTycoon/stage1_test.project.json to that place, or
#      manually add PlayerDataManager + DataManagerCore + _Stage1Test_ErrorModule to
#      ServerStorage and publish once to register the DataStore key space.
#   5. Run: .\scripts\test-studio.ps1 -PlaceId <id> -UniverseId <id>
#
# KNOWN LIMITATION -- RP-T-11:
#   --runScriptFile executes at PluginSecurity level, so Script.Source is readable.
#   Stage1TestRunner RP-T-11 Part 1 looks for deepCopy in PlayerDataManager.lua.
#   That function moved to DataManagerCore in the Stage 2-6 rewrite.
#   Part 1 detects divergence and blocks Part 2 in both modes.
#   RP-T-11 will remain BLOCKED until Stage1TestRunner.lua is updated (off-limits).
#
# EXPECTED RESULTS (published-place mode):
#   T-stage1-01:             15/15  PASS
#   RP-T-11:                  0/ 0  BLOCKED (deepCopy source divergence)
#   T-guid-failure-isolated:  4/ 4  PASS
#   Overall verdict:          INCOMPLETE (RP-T-11 BLOCKED is not a PASS)

param(
    [switch]$SkipLune,
    [int]$StudioTimeout = 120,
    [switch]$NoReport,
    [string]$PlaceId     = "",
    [string]$UniverseId  = ""
)

Set-StrictMode -Version Latest

$repoRoot = Split-Path $PSScriptRoot -Parent

Write-Host ""
Write-Host "============================================================"
Write-Host " Cash Empire Tycoon -- Studio Test Runner"
Write-Host "============================================================"
Write-Host ""

# --- Tool discovery ----------------------------------------------------------

function Find-Rojo {
    $path = $null
    try { $path = (Get-Command rojo -ErrorAction Stop).Source } catch {}
    if ($path) { return $path }
    $candidates = @(
        "$env:USERPROFILE\.aftman\bin\rojo.exe",
        "$env:USERPROFILE\.rokit\bin\rojo.exe",
        "$env:LOCALAPPDATA\aftman\bin\rojo.exe",
        "$env:LOCALAPPDATA\rokit\bin\rojo.exe"
    )
    foreach ($c in $candidates) { if (Test-Path $c) { return $c } }
    return $null
}

function Find-Studio {
    $patterns = @(
        "$env:LOCALAPPDATA\Roblox\Versions\*\RobloxStudioBeta.exe",
        "C:\Program Files (x86)\Roblox\Versions\*\RobloxStudioBeta.exe",
        "C:\Program Files\Roblox\Versions\*\RobloxStudioBeta.exe"
    )
    foreach ($p in $patterns) {
        $found = Get-Item $p -ErrorAction SilentlyContinue |
            Sort-Object LastWriteTime -Descending |
            Select-Object -First 1
        if ($found) { return $found.FullName }
    }
    return $null
}

$rojoExe   = Find-Rojo
$studioExe = Find-Studio

if (-not $rojoExe) {
    Write-Error "Rojo not found. Install via aftman (aftman install) or add to PATH."
    exit 1
}
if (-not $studioExe) {
    Write-Error "RobloxStudioBeta.exe not found. Install Roblox Studio from https://create.roblox.com."
    exit 1
}

Write-Host "Rojo:   $rojoExe"
Write-Host "Studio: $studioExe"

if ($PlaceId -ne "" -and $UniverseId -ne "") {
    Write-Host "Mode:   published-place (PlaceId=$PlaceId UniverseId=$UniverseId)"
} else {
    Write-Host "Mode:   local-place (GetDataStore blocked -- T-stage1-01 will FAIL)"
    Write-Host "        Pass -PlaceId and -UniverseId for full Stage 1 coverage."
}
Write-Host ""

# --- Step 1: Lune unit tests -------------------------------------------------

if (-not $SkipLune) {
    Write-Host "--- Step 1: Lune unit tests ---"
    & "$PSScriptRoot\test.ps1"
    if ($LASTEXITCODE -ne 0) {
        Write-Error "Lune unit tests FAILED. Fix before running Studio tests."
        exit 1
    }
    Write-Host ""
}

# --- Pre-flight: check for running Studio instances --------------------------

$runningStudio = Get-Process "RobloxStudioBeta" -ErrorAction SilentlyContinue
if ($runningStudio) {
    Write-Warning "RobloxStudioBeta is already running ($($runningStudio.Count) instance(s))."
    Write-Warning "A second Studio launch may hang waiting for a dialog from the existing instance."
    Write-Warning "Close all Studio windows before running this script, then re-run."
    Write-Error "Pre-flight check failed: Studio already running."
    exit 1
}

# --- Step 2: Build Stage 1 test place ----------------------------------------

Write-Host "--- Step 2: Build Stage 1 test place ---"

$buildDir    = Join-Path $repoRoot "build"
$placePath   = Join-Path $buildDir "stage1_test.rbxl"
$logPath     = Join-Path $buildDir "stage1_output.log"
$projectFile = Join-Path $repoRoot "RobloxTycoon\stage1_test.project.json"
$testRunner  = Join-Path $repoRoot "RobloxTycoon\_stage1_tests\Stage1TestRunner.lua"

if (-not (Test-Path $buildDir)) { New-Item -ItemType Directory -Force $buildDir | Out-Null }
if (-not (Test-Path $projectFile)) {
    Write-Error "stage1_test.project.json not found: $projectFile"
    exit 1
}
if (-not (Test-Path $testRunner)) {
    Write-Error "Stage1TestRunner.lua not found: $testRunner"
    exit 1
}

Push-Location (Join-Path $repoRoot "RobloxTycoon")
try {
    & $rojoExe build stage1_test.project.json -o $placePath 2>&1 | ForEach-Object { Write-Host "  $_" }
    if ($LASTEXITCODE -ne 0) {
        Write-Error "Rojo build failed."
        Pop-Location
        exit 1
    }
} finally {
    Pop-Location
}

$placeKB = [Math]::Round((Get-Item $placePath).Length / 1KB, 1)
Write-Host "  Built: $placePath ($placeKB KB)"
Write-Host ""

# --- Step 3: Launch Studio ---------------------------------------------------

Write-Host "--- Step 3: Launch Studio ---"
Write-Host "  Place:   $placePath"
Write-Host "  Script:  $testRunner"
Write-Host "  Output:  $logPath"
Write-Host "  Timeout: $StudioTimeout s"
Write-Host ""

if (Test-Path $logPath) { Remove-Item $logPath -Force }

# Build argument list based on mode
if ($PlaceId -ne "" -and $UniverseId -ne "") {
    # Published-place mode: DataStore accessible
    $studioArgs = @(
        "--task","RunScript",
        "--placeId",$PlaceId,
        "--universeId",$UniverseId,
        "--runScriptFile",$testRunner,
        "--outputFile",$logPath,
        "--quitAfterExecution"
    )
} else {
    # Local-place mode: DataStore NOT accessible (T-stage1-01 will fail at GetDataStore)
    $studioArgs = @(
        "--task","RunScript",
        "--localPlaceFile",$placePath,
        "--runScriptFile",$testRunner,
        "--outputFile",$logPath,
        "--quitAfterExecution"
    )
}

$proc = Start-Process -FilePath $studioExe -ArgumentList $studioArgs -PassThru

$timeoutMs = $StudioTimeout * 1000
$exited    = $proc.WaitForExit($timeoutMs)

if (-not $exited) {
    Write-Warning "Studio did not exit within $StudioTimeout s -- killing process."
    $proc.Kill()
    Write-Error "Studio timeout. Test did not complete."
    exit 1
}
Write-Host "Studio exited (code $($proc.ExitCode))."
Write-Host ""

# --- Step 4: Parse output log ------------------------------------------------

Write-Host "--- Step 4: Parse output ---"

if (-not (Test-Path $logPath)) {
    Write-Error "Output log not created: $logPath"
    exit 1
}

$raw = Get-Content $logPath -Encoding UTF8

# Studio echoes the script source before actual output.
# Source lines precede the first recognizable runner sentinel.
$outputStart = -1
for ($i = 0; $i -lt $raw.Count; $i++) {
    if ($raw[$i] -match '^Stage1TestRunner:' -or $raw[$i] -match '^={3,}') {
        $outputStart = $i
        break
    }
}

if ($outputStart -lt 0) {
    Write-Warning "Could not find runner output in log. Full log follows:"
    $raw | ForEach-Object { Write-Host "  $_" }
    Write-Error "No recognizable output from Stage1TestRunner. Studio may have failed to run the script."
    exit 1
}

$outputLines = $raw[$outputStart..($raw.Count - 1)]

# Count [PASS] and [FAIL] lines
$passLines = $outputLines | Where-Object { $_ -match '^\[PASS\]' }
$failLines = $outputLines | Where-Object { $_ -match '^\[FAIL\]' }
$passCount = ($passLines | Measure-Object).Count
$failCount = ($failLines | Measure-Object).Count

# Extract per-suite counts
$t01Passed = 0; $t01Failed = 0; $t01Status = "NOT RUN"
$rp11Passed = 0; $rp11Failed = 0; $rp11Status = "NOT RUN"
$tguidPassed = 0; $tguidFailed = 0; $tguidStatus = "NOT RUN"

foreach ($line in $outputLines) {
    if ($line -match 'T-stage1-01 AUTOMATED:\s+(\d+) passed,\s*(\d+) failed') {
        $t01Passed = [int]$Matches[1]; $t01Failed = [int]$Matches[2]
    }
    if ($line -match 'RP-T-11 TOTAL:\s+(\d+) passed,\s*(\d+) failed') {
        $rp11Passed = [int]$Matches[1]; $rp11Failed = [int]$Matches[2]
    }
    if ($line -match 'T-guid-failure TOTAL:\s+(\d+) passed,\s*(\d+) failed') {
        $tguidPassed = [int]$Matches[1]; $tguidFailed = [int]$Matches[2]
    }
}

# Extract suite statuses from FINAL SUMMARY block
$inSummary = $false
foreach ($line in $outputLines) {
    if ($line -match 'STAGE 1 TEST RUNNER.*FINAL SUMMARY') { $inSummary = $true; continue }
    if (-not $inSummary) { continue }
    if ($line -match 'T-stage1-01\s+(\w+)\s') { $t01Status = $Matches[1] }
    if ($line -match 'RP-T-11\s+(\w+)\s')     { $rp11Status = $Matches[1] }
    if ($line -match 'T-guid-failure-isolated\s+(\w+)\s') { $tguidStatus = $Matches[1] }
}

# Overall verdict
$verdictLine = $outputLines | Where-Object { $_ -match 'Stage 1 verdict:' } | Select-Object -Last 1
$verdict = if ($verdictLine -match 'Stage 1 verdict:\s+(.+)') { $Matches[1].Trim() } else { "UNKNOWN" }

Write-Host ""
Write-Host "  Suite results:"
Write-Host "    T-stage1-01:             $t01Passed passed, $t01Failed failed  [$t01Status]"
Write-Host "    RP-T-11:                 $rp11Passed passed, $rp11Failed failed  [$rp11Status]"
Write-Host "    T-guid-failure-isolated: $tguidPassed passed, $tguidFailed failed  [$tguidStatus]"
Write-Host "    TOTAL (from log):        $passCount [PASS], $failCount [FAIL]"
Write-Host ""
Write-Host "  Verdict: $verdict"
Write-Host ""

if ($failCount -gt 0) {
    Write-Host "  FAILURES:"
    $failLines | ForEach-Object { Write-Host "    $_" }
    Write-Host ""
}

# --- Step 5: Append to IMPLEMENTATION_REPORT.md ------------------------------

$reportPath = Join-Path $repoRoot "_project_handoff\IMPLEMENTATION_REPORT.md"
$timestamp  = (Get-Date).ToString("yyyy-MM-dd HH:mm")
$isoDate    = (Get-Date).ToString("yyyy-MM-dd")

$rp11Note = switch ($rp11Status) {
    "BLOCKED" { "BLOCKED -- deepCopy moved from PlayerDataManager to DataManagerCore. Part 1 source-fragment check detects divergence. Update replicated function in Stage1TestRunner.lua to match DataManagerCore.deepCopy." }
    "PASS"    { "PASS" }
    default   { $rp11Status }
}

$modeNote = if ($PlaceId -ne "" -and $UniverseId -ne "") {
    "Published-place mode (PlaceId=$PlaceId UniverseId=$UniverseId). DataStore accessible."
} else {
    "Local-place mode (--localPlaceFile). DataStore NOT accessible. T-stage1-01 expected to FAIL at GetDataStore()."
}

$statusWord = if ($verdict -match "PASS") { "COMPLETE" } `
              elseif ($verdict -match "INCOMPLETE") { "PARTIAL" } `
              else { "FAIL" }

$nextAction = if ($verdict -match "^PASS") {
    "1. Set up a private test universe on Roblox.com for integration tests.`n2. Run five Stage 2-6 integration scenarios (see PHASE1-STAGES2-6 report).`n3. After all pass: commit validated source."
} else {
    "1. Update Stage1TestRunner.lua replicated deepCopy (RP-T-11 Part 2) to match DataManagerCore.deepCopy.`n2. Re-run .\scripts\test-studio.ps1 to confirm 37/37."
}

$remainingQ = if ($verdict -match "^PASS") { "None for Stage 1." } `
              else { "Resolve RP-T-11 BLOCKED (see Known Defects). Re-run after updating Stage1TestRunner.lua replicated deepCopy." }

$reportLines = @(
    "",
    "---",
    "",
    "## Report: T-STAGE1-STUDIO -- $isoDate",
    "",
    "### Implementation Status",
    "",
    "$statusWord -- Studio automated run",
    "",
    "### Task Reference",
    "",
    "Studio test automation via ``.\scripts\test-studio.ps1``. Recorded automatically.",
    "Run timestamp: $timestamp",
    "Mode: $modeNote",
    "",
    "### Files Modified",
    "",
    "None. Read-only test execution.",
    "",
    "### Technical Decisions",
    "",
    "None.",
    "",
    "### Tests Executed -- Actual Results",
    "",
    "| Test ID | Method | Actual Output | Result |",
    "|---------|--------|---------------|--------|",
    "| T-stage1-01 | Studio --task RunScript --localPlaceFile | $t01Passed passed, $t01Failed failed | $t01Status |",
    "| RP-T-11 | Studio --task RunScript --localPlaceFile | $rp11Passed passed, $rp11Failed failed | $rp11Status |",
    "| T-guid-failure-isolated | Studio --task RunScript --localPlaceFile | $tguidPassed passed, $tguidFailed failed | $tguidStatus |",
    "",
    "**Verdict:** $verdict",
    "",
    "**RP-T-11 note:** $rp11Note",
    "",
    "**DataStore:** Inaccessible in local .rbxl place. Integration tests require a published private test universe.",
    "",
    "### Tests Not Executed",
    "",
    "| Test ID | Reason Not Run |",
    "|---------|----------------|",
    "| Stage 2-6 integration scenarios | Require published test place with DataStore access |",
    "",
    "### Known Defects and Limitations",
    "",
    "- RP-T-11 BLOCKED: deepCopy moved from PlayerDataManager to DataManagerCore.",
    "  Stage1TestRunner.lua Part 1 source-fragment check detects the absence and blocks Part 2.",
    "  This is correct behavior -- the runner accurately reports divergence.",
    "  Resolution: update the replicated function in Stage1TestRunner.lua (currently off-limits).",
    "",
    "### Git Commit SHA",
    "",
    "Not committed.",
    "",
    "### Remaining Questions",
    "",
    $remainingQ,
    "",
    "### Recommended Next Action",
    "",
    $nextAction,
    "",
    "---"
)

if (-not $NoReport) {
    if (-not (Test-Path $reportPath)) {
        Write-Warning "IMPLEMENTATION_REPORT.md not found at $reportPath -- skipping report append."
    } else {
        Add-Content -Path $reportPath -Value $reportLines -Encoding UTF8
        Write-Host "  Appended results to: $reportPath"
    }
} else {
    Write-Host "  -NoReport specified; skipped IMPLEMENTATION_REPORT.md update."
}

# --- Final exit code ---------------------------------------------------------

Write-Host ""
Write-Host "============================================================"
if ($verdict -match "^PASS") {
    Write-Host " RESULT: PASS"
    Write-Host "============================================================"
    Write-Host ""
    exit 0
} elseif ($verdict -match "INCOMPLETE") {
    Write-Host " RESULT: $verdict"
    Write-Host "============================================================"
    Write-Host ""
    exit 2
} else {
    Write-Host " RESULT: $verdict"
    Write-Host "============================================================"
    Write-Host ""
    exit 1
}
