# Shared helpers for the Pester tests. Works with Pester 3.4 and 5.x.
# Every test runs against a fresh temp copy of tests/fixtures (fake data only).
# CST_TEST_MODE=1 makes the tool refuse to look at any real Claude folder.

$RepoRoot = Split-Path -Parent (Split-Path -Parent $PSCommandPath)
$Tool = Join-Path $RepoRoot 'claude-session-transfer.ps1'
$Fixtures = Join-Path $RepoRoot 'tests\fixtures'

$OldAcct = 'aaaaaaaa-1111-4111-8111-111111111111'
$OldOrg = 'bbbbbbbb-2222-4222-8222-222222222222'
$NewAcct = 'cccccccc-3333-4333-8333-333333333333'
$NewOrg = 'dddddddd-4444-4444-8444-444444444444'

function New-TestEnv {
    $t = Join-Path ([IO.Path]::GetTempPath()) ('cst-test-' + [guid]::NewGuid().ToString('N').Substring(0, 10))
    Copy-Item -Recurse -LiteralPath $Fixtures -Destination $t
    # A corrupt card, like the one found on a real machine (all zero bytes).
    [IO.File]::WriteAllBytes((Join-Path (Get-SrcDir $t) 'local_10000005-0000-4000-8000-000000000005.json'), (New-Object byte[] 128))
    $env:CST_TEST_MODE = '1'
    $env:CST_APPDATA_ROOTS = Join-Path $t 'appdata'
    $env:CST_CLAUDE_HOME = Join-Path $t 'claude-home'
    $env:CST_HOME = Join-Path $t 'toolhome'
    $env:CST_TEST_FAKE_PROCESSES = ''
    $env:CST_TEST_ROOT = $t
    return $t
}

function Remove-TestEnv {
    if ($env:CST_TEST_ROOT -and (Test-Path -LiteralPath $env:CST_TEST_ROOT)) { Remove-Item -Recurse -Force -LiteralPath $env:CST_TEST_ROOT }
    foreach ($n in 'CST_TEST_MODE', 'CST_APPDATA_ROOTS', 'CST_CLAUDE_HOME', 'CST_HOME', 'CST_TEST_FAKE_PROCESSES', 'CST_TEST_ROOT', 'CST_NO_MAIN') {
        Remove-Item -Path "Env:$n" -ErrorAction SilentlyContinue
    }
}

function Get-SrcDir([string]$t = $env:CST_TEST_ROOT) { Join-Path $t "appdata\claude-code-sessions\$OldAcct\$OldOrg" }
function Get-DstDir([string]$t = $env:CST_TEST_ROOT) { Join-Path $t "appdata\claude-code-sessions\$NewAcct\$NewOrg" }
function Get-ConfigPath { Join-Path $env:CST_TEST_ROOT 'appdata\claude_desktop_config.json' }

function Invoke-Tool {
    param([string[]]$ToolArgs, [string]$FakeProcesses = '')
    $env:CST_TEST_FAKE_PROCESSES = $FakeProcesses
    $exe = Join-Path $PSHOME 'powershell.exe'
    if (-not (Test-Path $exe)) { $exe = 'powershell' }
    $out = & $exe -NoProfile -ExecutionPolicy Bypass -File $Tool @ToolArgs 2>&1 | Out-String
    return [pscustomobject]@{ Out = $out; Code = $LASTEXITCODE }
}

function Get-TreeState([string]$dir) {
    if (-not (Test-Path -LiteralPath $dir)) { return '' }
    $base = (Resolve-Path -LiteralPath $dir).Path
    $lines = foreach ($f in @(Get-ChildItem -LiteralPath $dir -Recurse -File -Force | Sort-Object FullName)) {
        $f.FullName.Substring($base.Length) + '=' + (Get-FileHash -LiteralPath $f.FullName -Algorithm SHA256).Hash
    }
    return ($lines -join "`n")
}

function Read-Json([string]$p) { return ([IO.File]::ReadAllText($p, [Text.Encoding]::UTF8) | ConvertFrom-Json) }

# Assertions that behave the same on Pester 3.4 and 5.x.
function Assert-True($cond, [string]$msg) { if (-not $cond) { throw "Assertion failed: $msg" } }
function Assert-Equal($actual, $expected, [string]$msg) { if ($actual -ne $expected) { throw "Assertion failed: $msg (expected '$expected', got '$actual')" } }
function Assert-Contains([string]$text, [string]$part, [string]$msg) { if (-not $text.Contains($part)) { throw "Assertion failed: $msg (missing '$part')`n--- output ---`n$text" } }
function Assert-NotContains([string]$text, [string]$part, [string]$msg) { if ($text.Contains($part)) { throw "Assertion failed: $msg (found '$part')" } }
