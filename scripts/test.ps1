# scripts/test.ps1 -- Local unit test runner for Cash Empire Tycoon.
# Usage (from repository root): .\scripts\test.ps1
#
# Tests exercise DataManagerCore.lua -- the same module PlayerDataManager.lua requires.
# These tests do not substitute for Studio integration tests.
#
# Lune installed via: lune-org/lune@0.11.1 (GitHub releases)
# Binary location:    C:\Users\abdulaziz.a\.local\bin\lune.exe
# Or via aftman:      aftman install (after aftman.toml has lune = "lune-org/lune@0.11.1")

Set-StrictMode -Version Latest
# Note: $ErrorActionPreference is intentionally NOT set to 'Stop' here.
# PowerShell 5.1 does not throw terminating errors for native executable failures.
# All native process results are checked via $LASTEXITCODE explicitly.

# Pinned version -- must match installed lune.
# Update when upgrading lune. Verify with: lune --version
$EXPECTED_LUNE_VERSION = "0.11.1"

Write-Host ""
Write-Host "=== Cash Empire Tycoon -- Local Unit Tests ==="
Write-Host ""

# -- Step 1: Verify lune is on PATH and version matches -----------------------
Write-Host "--- Toolchain verification ---"

$luneOutput = $null
try {
    $luneOutput = & lune --version 2>&1
} catch [System.Management.Automation.CommandNotFoundException] {
    Write-Error ("lune is not on PATH.`n" +
                 "  Install options:`n" +
                 "  1. aftman.toml already has lune = 'lune-org/lune@0.11.1' -- run: aftman install`n" +
                 "     (close Studio first if rojo.exe is locked)`n" +
                 "  2. Download directly: gh release download v0.11.1 --repo lune-org/lune`n" +
                 "     Extract lune.exe to C:\Users\$env:USERNAME\.local\bin\ and add to PATH`n" +
                 "  3. Scoop: scoop install lune")
    exit 1
}

$lune_ver_exit = $LASTEXITCODE
if ($lune_ver_exit -ne 0) {
    Write-Error "lune --version exited with code $lune_ver_exit. Output: $luneOutput"
    exit 1
}

if ($luneOutput -notmatch [regex]::Escape($EXPECTED_LUNE_VERSION)) {
    Write-Error ("Lune version mismatch.`n" +
                 "  Expected to contain: $EXPECTED_LUNE_VERSION`n" +
                 "  Installed:           $luneOutput`n" +
                 "  Update EXPECTED_LUNE_VERSION in scripts/test.ps1 to match installed version.")
    exit 1
}

Write-Host "  lune $EXPECTED_LUNE_VERSION verified."
Write-Host ""

# -- Step 2: Pure logic unit tests --------------------------------------------
Write-Host "--- Pure logic unit tests ---"
Write-Host "    Module under test: RobloxTycoon/src/ServerScripts/DataManagerCore.lua"
Write-Host ""

$repoRoot = Split-Path $PSScriptRoot -Parent
$testEntry = Join-Path $repoRoot "RobloxTycoon\_unit_tests\run_all.luau"
$testEntry = [System.IO.Path]::GetFullPath($testEntry)

if (-not (Test-Path $testEntry)) {
    Write-Error "Test entry point not found: $testEntry"
    exit 1
}

& lune run $testEntry
$lune_test_exit = $LASTEXITCODE

Write-Host ""

if ($lune_test_exit -ne 0) {
    Write-Error "Unit tests FAILED (lune exit code: $lune_test_exit). See output above."
    exit 1
}

# -- Summary ------------------------------------------------------------------
Write-Host "=== All local unit tests passed. ==="
Write-Host ""
Write-Host "Coverage: deepCopy (15), makeDefaultData (22), mergeWithDefaults (26), receiptProcessor (26) = 89 assertions"
Write-Host "Modules:  DataManagerCore.lua, ReceiptProcessor.lua (production modules)"
Write-Host ""
Write-Host "Not covered locally (Studio required):"
Write-Host "  T-stage1-01    module load, API surface check, manual inspection checklist"
Write-Host "  RP-T-11        source fragment verification (PluginSecurity restriction)"
Write-Host "  T-guid         require() error propagation (Roblox Instance API)"
Write-Host "  DataStore      session acquisition, save, release, BindToClose"
Write-Host ""
Write-Host "Studio runner: RobloxTycoon/_stage1_tests/Stage1TestRunner.lua"
