<#
claude-session-transfer.ps1  (version 0.1.0)

Moves Claude Desktop "Code tab" session cards from one Claude account to
another on the same computer, so the sidebar shows your old sessions after
you sign in with a different email.

UNOFFICIAL. Not affiliated with Anthropic. Relies on the app's private file
format, which may change with updates.

Usage (run from the folder that contains this file):
  powershell -ExecutionPolicy Bypass -File .\claude-session-transfer.ps1 help

Works with Windows PowerShell 5.1. No dependencies. No network access.
This file is ASCII-only on purpose (PowerShell 5.1 reads BOM-less files as ANSI).
#>

$ErrorActionPreference = 'Stop'
$script:Version = '0.1.0'
$script:ToolName = 'claude-session-transfer'

# ---------------------------------------------------------------------------
# Output and errors
# ---------------------------------------------------------------------------

function Say([string]$s = '') { [Console]::Out.WriteLine($s) }

function Fail([string]$msg, [int]$code = 1) {
    $e = New-Object System.Exception $msg
    $e.Data['cst'] = $true
    $e.Data['code'] = $code
    throw $e
}

function Get-Stamp { return (Get-Date).ToString('yyyyMMdd-HHmmss-fff') }

function Format-Ms($ms) {
    if (-not $ms) { return 'unknown date' }
    try { return [DateTimeOffset]::FromUnixTimeMilliseconds([long]$ms).LocalDateTime.ToString('yyyy-MM-dd HH:mm') }
    catch { return 'unknown date' }
}

function Format-Title($t, [int]$max = 70) {
    if (-not $t) { return '(untitled)' }
    $s = ([string]$t) -replace '[\x00-\x1F\x7F]', ' '
    $s = $s.Trim()
    if ($s.Length -gt $max) { $s = $s.Substring(0, $max - 3) + '...' }
    return $s
}

# ---------------------------------------------------------------------------
# Command-line parsing. Accepts --name value, -name value and --name=value.
# ---------------------------------------------------------------------------

$script:ValueOptions = @('from', 'to', 'only', 'root', 'manifest', 'out', 'file', 'map')
$script:FlagOptions = @('apply', 'archived', 'keep-account-fields', 'groups', 'help')

function Parse-CliArgs([object[]]$argv) {
    $r = @{ command = $null; opts = @{}; map = (New-Object System.Collections.ArrayList) }
    if (-not $argv) { return $r }
    $i = 0
    while ($i -lt $argv.Count) {
        $a = [string]$argv[$i]
        if ($a -match '^--?([A-Za-z][A-Za-z-]*)(?:=(.*))?$') {
            $name = $Matches[1].ToLower()
            $inline = $Matches[2]
            if ($name -eq 'h') { $name = 'help' }
            if ($script:FlagOptions -contains $name) {
                $r.opts[$name] = $true
            }
            elseif ($script:ValueOptions -contains $name) {
                if ($null -ne $inline) { $val = $inline }
                else {
                    $i++
                    if ($i -ge $argv.Count) { Fail "The option --$name needs a value after it." }
                    $val = [string]$argv[$i]
                }
                if ($name -eq 'map') { [void]$r.map.Add($val) } else { $r.opts[$name] = $val }
            }
            else { Fail "Unknown option '$a'. Run the 'help' command to see the options." }
        }
        elseif (-not $r.command) { $r.command = $a.ToLower() }
        else { Fail "Unexpected extra word '$a'. Run the 'help' command to see how to use this tool." }
        $i++
    }
    return $r
}

# ---------------------------------------------------------------------------
# Locations. Everything is discovered at runtime; nothing is hardcoded.
# Test hooks (CST_*) are only for the automated tests.
# ---------------------------------------------------------------------------

function Test-TestMode { return ($env:CST_TEST_MODE -eq '1') }

function Get-UserHome {
    if ($env:USERPROFILE) { return $env:USERPROFILE }
    return [Environment]::GetFolderPath('UserProfile')
}

function Get-ClaudeHome {
    if ($env:CST_CLAUDE_HOME) { return $env:CST_CLAUDE_HOME }
    if (Test-TestMode) { Fail 'Test mode needs CST_CLAUDE_HOME.' }
    if ($env:CLAUDE_CONFIG_DIR) { return $env:CLAUDE_CONFIG_DIR }
    return (Join-Path (Get-UserHome) '.claude')
}

function Get-ToolHome {
    if ($env:CST_HOME) { return $env:CST_HOME }
    if (Test-TestMode) { Fail 'Test mode needs CST_HOME.' }
    return (Join-Path (Get-UserHome) 'ClaudeSessionTransfer')
}

function Get-FullPath([string]$p) { return [IO.Path]::GetFullPath($p) }

function Get-AppRoots($opts) {
    if ($opts['root']) {
        $p = Get-FullPath $opts['root']
        if (-not (Test-Path -LiteralPath (Join-Path $p 'claude-code-sessions'))) {
            Fail "The folder '$p' has no 'claude-code-sessions' folder inside it."
        }
        return @($p)
    }
    if ($env:CST_APPDATA_ROOTS) {
        return @($env:CST_APPDATA_ROOTS -split ';' | Where-Object { $_ } | ForEach-Object { Get-FullPath $_ })
    }
    if (Test-TestMode) { Fail 'Test mode needs CST_APPDATA_ROOTS.' }

    $cands = New-Object System.Collections.ArrayList
    if ($env:LOCALAPPDATA) {
        $cd = Join-Path $env:LOCALAPPDATA 'Claude-Data'
        if (Test-Path -LiteralPath $cd) {
            foreach ($d in @(Get-ChildItem -LiteralPath $cd -Directory -ErrorAction SilentlyContinue)) {
                if ($d.Name -like 'claude_*') { [void]$cands.Add($d.FullName) }
            }
            [void]$cands.Add($cd)
        }
        [void]$cands.Add((Join-Path $env:LOCALAPPDATA 'Claude'))
    }
    if ($env:APPDATA) { [void]$cands.Add((Join-Path $env:APPDATA 'Claude')) }
    $uh = Get-UserHome
    if ($uh) { [void]$cands.Add((Join-Path $uh 'Library/Application Support/Claude')) }

    $found = New-Object System.Collections.ArrayList
    foreach ($c in $cands) {
        if ((Test-Path -LiteralPath (Join-Path $c 'claude-code-sessions')) -and -not ($found -contains $c)) {
            [void]$found.Add((Get-FullPath $c))
        }
    }
    return @($found)
}

function Get-OrgFolders($roots) {
    $list = New-Object System.Collections.ArrayList
    foreach ($root in $roots) {
        $sess = Join-Path $root 'claude-code-sessions'
        foreach ($acct in @(Get-ChildItem -LiteralPath $sess -Directory -ErrorAction SilentlyContinue)) {
            foreach ($org in @(Get-ChildItem -LiteralPath $acct.FullName -Directory -ErrorAction SilentlyContinue)) {
                [void]$list.Add([pscustomobject]@{
                        Root        = $root
                        SessionsDir = $sess
                        AccountId   = $acct.Name
                        OrgId       = $org.Name
                        Path        = $org.FullName
                        Key         = "$($acct.Name)/$($org.Name)"
                    })
            }
        }
    }
    return @($list)
}

function Get-EmptyAccounts($roots) {
    $list = New-Object System.Collections.ArrayList
    foreach ($root in $roots) {
        $sess = Join-Path $root 'claude-code-sessions'
        foreach ($acct in @(Get-ChildItem -LiteralPath $sess -Directory -ErrorAction SilentlyContinue)) {
            if (@(Get-ChildItem -LiteralPath $acct.FullName -Directory -ErrorAction SilentlyContinue).Count -eq 0) {
                [void]$list.Add($acct.Name)
            }
        }
    }
    return @($list)
}

function Get-ShortId([string]$id) { return $id.Substring(0, [Math]::Min(8, $id.Length)) }

function Get-PickWorkspaceMessage($orgs, [string]$label, [string]$typed) {
    # One ready-to-copy line per workspace, the one with the most sessions first.
    $infos = @($orgs | ForEach-Object { Get-OrgInfo $_ } | Sort-Object Total -Descending)
    $acct = Get-ShortId $infos[0].Org.AccountId
    $lines = New-Object System.Collections.ArrayList
    [void]$lines.Add("Account $acct has more than one workspace on this computer. Pick one:")
    [void]$lines.Add('')
    foreach ($i in $infos) {
        $spec = "$acct/$(Get-ShortId $i.Org.OrgId)"
        $n = "$($i.Total) session"
        if ($i.Total -ne 1) { $n += 's' }
        if ($i.Newest) { $n += ", newest $(Format-Ms $i.Newest)" }
        [void]$lines.Add(("  --{0} {1}    {2}" -f $label, $spec, $n))
    }
    [void]$lines.Add('')
    if ($label -eq 'to') { [void]$lines.Add("Copy the new account's line (in 'list' it is usually marked likely current) into your command in place of --to $typed.") }
    else { [void]$lines.Add("Copy the line with your sessions into your command in place of --$label $typed.") }
    return ($lines -join "`n")
}

function Resolve-OrgSpec([string]$spec, $orgs, [string]$label) {
    if (-not $spec) { Fail "Please say which account to use with --$label. Run the 'list' command to see them." }
    $parts = @($spec.Trim().Trim('/', '\') -split '[\\/]')
    $a = $parts[0].ToLower()
    $o = $null
    if ($parts.Count -gt 1) { $o = $parts[1].ToLower() }
    if ($a.Length -lt 4) { Fail "The account ID '$spec' is too short. Use at least the first 8 characters shown by 'list'." }
    $byAcct = @($orgs | Where-Object { $_.AccountId.ToLower().StartsWith($a) })
    if ($byAcct.Count -eq 0) {
        Fail ("No account folder starts with '$($parts[0])'. Run the 'list' command to see the accounts on this computer.`n" +
            "If you just signed in with this account, open the Code tab once, quit Claude completely, and try again.")
    }
    $acctIds = @($byAcct | ForEach-Object { $_.AccountId } | Select-Object -Unique)
    if ($acctIds.Count -gt 1) { Fail "'$($parts[0])' matches more than one account ($($acctIds -join ', ')). Type more of the ID." }
    if ($o) { $m = @($byAcct | Where-Object { $_.OrgId.ToLower().StartsWith($o) }) } else { $m = $byAcct }
    if ($m.Count -eq 0) { Fail "Account $($acctIds[0]) has no org folder starting with '$($parts[1])'. Run the 'list' command." }
    if ($m.Count -gt 1) {
        $orgIds = @($m | ForEach-Object { $_.OrgId } | Select-Object -Unique)
        if ($orgIds.Count -gt 1) { Fail (Get-PickWorkspaceMessage $m $label $parts[0]) }
        Fail ("This account appears in more than one Claude data folder: $((@($m | ForEach-Object { $_.Root })) -join ', ').`n" +
            "Pick one with --root <folder>.")
    }
    return $m[0]
}

# ---------------------------------------------------------------------------
# Is the Claude desktop app running?
# The desktop app and the bundled Claude Code CLI are both called "claude".
# The CLI lives in a "claude-code" folder (or ~/.local/bin, npm); it does not
# block us. Anything else, or a process whose path we cannot read, counts as
# the desktop app.
# ---------------------------------------------------------------------------

function Get-ClaudeProcessPaths {
    if (Test-TestMode) {
        if ($env:CST_TEST_FAKE_PROCESSES) { return @($env:CST_TEST_FAKE_PROCESSES -split ';' | Where-Object { $_ }) }
        return @()
    }
    $out = New-Object System.Collections.ArrayList
    foreach ($p in @(Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.ProcessName -eq 'claude' })) {
        $path = $null
        try { $path = $p.Path } catch { $path = $null }
        if (-not $path) { $path = '<unknown>' }
        [void]$out.Add($path)
    }
    return @($out)
}

function Test-DesktopAppPath([string]$path) {
    if (-not $path -or $path -eq '<unknown>') { return $true }
    $l = $path.ToLower().Replace('/', '\')
    foreach ($cli in @('\claude-code\', '\.local\bin\', '\.local\share\claude\', '\node_modules\', '\npm\')) {
        if ($l.Contains($cli)) { return $false }
    }
    return $true
}

function Assert-AppClosed {
    $app = @(Get-ClaudeProcessPaths | Where-Object { Test-DesktopAppPath $_ })
    if ($app.Count -gt 0) {
        Fail ("The Claude desktop app is still running ($($app.Count) process(es)). Nothing was changed.`n" +
            "Please quit it completely:`n" +
            "  1. In Claude, open the menu and choose Quit (closing the window is not enough).`n" +
            "  2. Check the system tray (bottom-right, near the clock). If there is a Claude icon, right-click it and choose Quit.`n" +
            "  3. Run this command again.") 2
    }
}

# ---------------------------------------------------------------------------
# Reading session cards. Only titles, folders and dates are ever printed.
# ---------------------------------------------------------------------------

function Read-CardFile([string]$path) {
    $name = [IO.Path]::GetFileName($path)
    $o = [pscustomobject]@{
        File = $path; FileName = $name; Ok = $false
        Uuid = (($name -replace '^local_', '') -replace '\.json$', '')
        SessionId = $null; CliSessionId = $null; Title = $null; Cwd = $null; OriginCwd = $null
        IsArchived = $false; LastActivity = [long]0
    }
    try {
        $bytes = [IO.File]::ReadAllBytes($path)
        if ($bytes.Length -eq 0 -or $bytes[0] -eq 0) { return $o }
        $text = (New-Object System.Text.UTF8Encoding($false, $true)).GetString($bytes)
        if ($text.Length -gt 0 -and $text[0] -eq [char]0xFEFF) { $text = $text.Substring(1) }
        $j = $text | ConvertFrom-Json
        if ($null -eq $j -or -not $j.sessionId) { return $o }
        $o.SessionId = [string]$j.sessionId
        if ($j.cliSessionId) { $o.CliSessionId = [string]$j.cliSessionId }
        if ($j.title) { $o.Title = [string]$j.title }
        if ($j.cwd) { $o.Cwd = [string]$j.cwd }
        if ($j.originCwd) { $o.OriginCwd = [string]$j.originCwd }
        $o.IsArchived = ($j.isArchived -eq $true)
        try { if ($j.lastActivityAt) { $o.LastActivity = [long]$j.lastActivityAt } } catch { }
        $o.Ok = $true
    }
    catch { }
    return $o
}

function Get-Cards([string]$dir) {
    $list = New-Object System.Collections.ArrayList
    foreach ($f in @(Get-ChildItem -LiteralPath $dir -Filter 'local_*.json' -File -ErrorAction SilentlyContinue | Sort-Object Name)) {
        [void]$list.Add((Read-CardFile $f.FullName))
    }
    return @($list)
}

function Get-Tombstones([string]$dir) {
    $h = @{}
    foreach ($f in @(Get-ChildItem -LiteralPath $dir -Filter 'deleted_*' -File -ErrorAction SilentlyContinue)) {
        $h[($f.Name -replace '^deleted_', '').ToLower()] = $true
    }
    return $h
}

function Get-TranscriptIndex {
    $h = @{}
    $p = Join-Path (Get-ClaudeHome) 'projects'
    if (Test-Path -LiteralPath $p) {
        foreach ($d in @(Get-ChildItem -LiteralPath $p -Directory -ErrorAction SilentlyContinue)) {
            foreach ($f in @(Get-ChildItem -LiteralPath $d.FullName -Filter '*.jsonl' -File -ErrorAction SilentlyContinue)) {
                $h[$f.BaseName.ToLower()] = $f.FullName
            }
        }
    }
    return $h
}

function Get-Slug([string]$p) { return ($p -replace '[^A-Za-z0-9]', '-') }

function Get-NormPath([string]$p) {
    if (-not $p) { return '' }
    return $p.Replace('/', '\').TrimEnd('\').ToLower()
}

function Test-UnderFolder([string]$path, [string]$folder) {
    if (-not $path) { return $false }
    $p = Get-NormPath $path
    $f = Get-NormPath $folder
    return ($p -eq $f -or $p.StartsWith($f + '\'))
}

# ---------------------------------------------------------------------------
# Byte-preserving edits of top-level JSON members.
# We never re-serialize a whole card: only the named top-level values change,
# every other byte stays exactly as the app wrote it.
# ---------------------------------------------------------------------------

$script:TokenRegex = New-Object System.Text.RegularExpressions.Regex('"[^"\\]*(?:\\.[^"\\]*)*"|[{}\[\],:]')

function Get-TopLevelMembers([string]$s) {
    $ms = $script:TokenRegex.Matches($s)
    $n = $ms.Count
    if ($n -eq 0 -or $ms[0].Value -ne '{') { throw 'Card is not a JSON object.' }
    $members = New-Object System.Collections.ArrayList
    $k = 1
    while ($k -lt $n) {
        $t = $ms[$k]
        if ($t.Value -eq '}') { break }
        if ($t.Value[0] -ne '"') { throw 'Unexpected JSON layout (key).' }
        $keyTok = $t
        if ($ms[$k + 1].Value -ne ':') { throw 'Unexpected JSON layout (colon).' }
        $vs = $ms[$k + 1].Index + 1
        while ($vs -lt $s.Length -and [char]::IsWhiteSpace($s[$vs])) { $vs++ }
        $k += 2
        $vt = $ms[$k]
        if ($vt.Index -eq $vs -and ($vt.Value -eq '{' -or $vt.Value -eq '[')) {
            $depth = 0
            while ($true) {
                $v = $ms[$k].Value
                if ($v -eq '{' -or $v -eq '[') { $depth++ }
                elseif ($v -eq '}' -or $v -eq ']') { $depth--; if ($depth -eq 0) { break } }
                $k++
            }
            $ve = $ms[$k].Index + 1
            $k++
        }
        elseif ($vt.Index -eq $vs -and $vt.Value[0] -eq '"') {
            $ve = $vt.Index + $vt.Length
            $k++
        }
        else {
            $ve = $vt.Index
            while ($ve -gt $vs -and [char]::IsWhiteSpace($s[$ve - 1])) { $ve-- }
        }
        $sep = $ms[$k]
        [void]$members.Add([pscustomobject]@{
                Name = $keyTok.Value.Substring(1, $keyTok.Length - 2)
                KeyStart = $keyTok.Index; ValueStart = $vs; ValueEnd = $ve
                SepIndex = $sep.Index; SepIsComma = ($sep.Value -eq ',')
            })
        if ($sep.Value -eq ',') { $k++ }
        elseif ($sep.Value -eq '}') { break }
        else { throw 'Unexpected JSON layout (separator).' }
    }
    return , $members
}

function Edit-TopLevelJson([string]$s, [hashtable]$replace, [string[]]$remove) {
    # Replacements: one pass, applied back to front.
    if ($replace -and $replace.Count -gt 0) {
        $members = Get-TopLevelMembers $s
        $edits = @($members | Where-Object { $replace.ContainsKey($_.Name) } | Sort-Object ValueStart -Descending)
        foreach ($m in $edits) {
            $s = $s.Substring(0, $m.ValueStart) + $replace[$m.Name] + $s.Substring($m.ValueEnd)
        }
    }
    # Removals: one key at a time so comma handling stays simple.
    foreach ($name in @($remove)) {
        if (-not $name) { continue }
        $members = Get-TopLevelMembers $s
        for ($i = 0; $i -lt $members.Count; $i++) {
            $m = $members[$i]
            if ($m.Name -cne $name) { continue }
            if ($m.SepIsComma) { $s = $s.Substring(0, $m.KeyStart) + $s.Substring($members[$i + 1].KeyStart) }
            elseif ($i -gt 0) { $s = $s.Substring(0, $members[$i - 1].SepIndex) + $s.Substring($m.ValueEnd) }
            else { $s = $s.Substring(0, $m.KeyStart) + $s.Substring($m.ValueEnd) }
            break
        }
    }
    $null = $s | ConvertFrom-Json   # must still be valid JSON
    return $s
}

$script:AccountFieldReplacements = @{ 'enabledMcpTools' = '{}'; 'remoteMcpServersConfig' = '[]'; 'connectorKeyHolders' = '{}' }
$script:AccountFieldRemovals = @('bridgeSessionIds')

function ConvertTo-JsonString([string]$v) {
    # JSON string literal for a plain string (paths).
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append('"')
    foreach ($ch in $v.ToCharArray()) {
        switch ($ch) {
            '"' { [void]$sb.Append('\"') }
            '\' { [void]$sb.Append('\\') }
            default {
                if ([int]$ch -lt 0x20) { [void]$sb.Append(('\u{0:x4}' -f [int]$ch)) } else { [void]$sb.Append($ch) }
            }
        }
    }
    [void]$sb.Append('"')
    return $sb.ToString()
}

function Get-CardBytesForTarget([string]$file, [bool]$keepAccountFields, $maps) {
    $bytes = [IO.File]::ReadAllBytes($file)
    if ($keepAccountFields -and (-not $maps -or $maps.Count -eq 0)) { return , $bytes }
    $text = (New-Object System.Text.UTF8Encoding($false, $true)).GetString($bytes)
    if ($text.Length -gt 0 -and $text[0] -eq [char]0xFEFF) { $text = $text.Substring(1) }
    $replace = @{}
    $remove = @()
    if (-not $keepAccountFields) {
        $members = Get-TopLevelMembers $text
        foreach ($m in $members) {
            if ($script:AccountFieldReplacements.ContainsKey($m.Name)) { $replace[$m.Name] = $script:AccountFieldReplacements[$m.Name] }
        }
        $remove = $script:AccountFieldRemovals
    }
    if ($maps -and $maps.Count -gt 0) {
        $j = $text | ConvertFrom-Json
        foreach ($f in @('cwd', 'originCwd', 'gitAnchorsFolderRealpath')) {
            $v = $j.PSObject.Properties[$f]
            if ($v -and $v.Value -is [string]) {
                $nv = Convert-MappedPath $v.Value $maps
                if ($nv -ne $v.Value) { $replace[$f] = ConvertTo-JsonString $nv }
            }
        }
        $fp = $j.PSObject.Properties['folderPlace']
        if ($fp -and $fp.Value) {
            $changed = $false
            foreach ($sub in @('cwd', 'realPath')) {
                $sp = $fp.Value.PSObject.Properties[$sub]
                if ($sp -and $sp.Value -is [string]) {
                    $nv = Convert-MappedPath $sp.Value $maps
                    if ($nv -ne $sp.Value) { $sp.Value = $nv; $changed = $true }
                }
            }
            if ($changed) { $replace['folderPlace'] = (ConvertTo-Json -InputObject $fp.Value -Depth 20 -Compress) }
        }
    }
    $out = Edit-TopLevelJson $text $replace $remove
    return , ((New-Object System.Text.UTF8Encoding($false)).GetBytes($out))
}

# ---------------------------------------------------------------------------
# Path mapping for import (--map OLD=NEW)
# ---------------------------------------------------------------------------

function Parse-Maps($rawMaps) {
    $list = New-Object System.Collections.ArrayList
    foreach ($m in @($rawMaps)) {
        if (-not $m) { continue }
        $idx = $m.IndexOf('=')
        if ($idx -lt 1 -or $idx -eq $m.Length - 1) { Fail "The --map value '$m' should look like OLD=NEW, for example C:\Users\alice=C:\Users\bob" }
        [void]$list.Add([pscustomobject]@{ Old = $m.Substring(0, $idx).TrimEnd('\', '/'); New = $m.Substring($idx + 1).TrimEnd('\', '/') })
    }
    return @($list | Sort-Object { $_.Old.Length } -Descending)
}

function Convert-MappedPath([string]$p, $maps) {
    if (-not $p) { return $p }
    foreach ($m in @($maps)) {
        $old = $m.Old
        if ($p.Length -ge $old.Length -and $p.Substring(0, $old.Length).ToLower() -eq $old.ToLower() -and
            ($p.Length -eq $old.Length -or $p[$old.Length] -eq '\' -or $p[$old.Length] -eq '/')) {
            $rest = $p.Substring($old.Length)
            $new = $m.New
            if ($new.Contains('/') -and -not $new.Contains('\')) { $rest = $rest.Replace('\', '/') }
            elseif ($new.Contains('\')) { $rest = $rest.Replace('/', '\') }
            return $new + $rest
        }
    }
    return $p
}

# ---------------------------------------------------------------------------
# Files: hashing, safe writes, zips, manifests
# ---------------------------------------------------------------------------

function Get-Sha256Bytes([byte[]]$b) {
    $h = [Security.Cryptography.SHA256]::Create()
    try { return ([BitConverter]::ToString($h.ComputeHash($b))).Replace('-', '').ToLower() } finally { $h.Dispose() }
}
function Get-Sha256File([string]$p) { return Get-Sha256Bytes ([IO.File]::ReadAllBytes($p)) }

function Write-NewFile([string]$path, [byte[]]$bytes) {
    # CreateNew: fails instead of overwriting if the file already exists.
    $fs = New-Object System.IO.FileStream($path, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
    try { $fs.Write($bytes, 0, $bytes.Length) } finally { $fs.Dispose() }
}

function Write-FileAtomic([string]$path, [string]$text) {
    $tmp = "$path.cst-tmp"
    [IO.File]::WriteAllText($tmp, $text, (New-Object System.Text.UTF8Encoding($false)))
    if (Test-Path -LiteralPath $path) { [IO.File]::Replace($tmp, $path, [NullString]::Value) } else { [IO.File]::Move($tmp, $path) }
}

function Initialize-Zip {
    Add-Type -AssemblyName System.IO.Compression
    Add-Type -AssemblyName System.IO.Compression.FileSystem
}

function New-BackupZip($orgs, [string]$label) {
    Initialize-Zip
    $dir = Join-Path (Get-ToolHome) 'backups'
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    $zipPath = Join-Path $dir ("backup-{0}-{1}.zip" -f (Get-Stamp), $label)
    $zip = [IO.Compression.ZipFile]::Open($zipPath, [IO.Compression.ZipArchiveMode]::Create)
    $count = 0
    try {
        $seen = @{}
        foreach ($org in @($orgs)) {
            if ($seen.ContainsKey($org.Path)) { continue }
            $seen[$org.Path] = $true
            $base = Get-FullPath $org.SessionsDir
            foreach ($f in @(Get-ChildItem -LiteralPath $org.Path -Recurse -File -Force -ErrorAction SilentlyContinue)) {
                if ($f.Name -like '*.cst-tmp') { continue }
                $rel = $f.FullName.Substring($base.Length).TrimStart('\', '/').Replace('\', '/')
                [void][IO.Compression.ZipFileExtensions]::CreateEntryFromFile($zip, $f.FullName, $rel)
                $count++
            }
        }
    }
    finally { $zip.Dispose() }
    return [pscustomobject]@{ Path = $zipPath; Files = $count }
}

function New-RunDir([string]$kind) {
    $d = Join-Path (Join-Path (Get-ToolHome) 'runs') ("{0}-{1}" -f (Get-Stamp), $kind)
    New-Item -ItemType Directory -Force -Path $d | Out-Null
    return $d
}

function Save-Manifest([string]$runDir, $m) {
    $json = ConvertTo-Json -InputObject $m -Depth 20
    [IO.File]::WriteAllText((Join-Path $runDir 'manifest.json'), $json, (New-Object System.Text.UTF8Encoding($false)))
}

function New-Manifest([string]$kind, $dst) {
    return [ordered]@{
        tool = $script:ToolName; version = $script:Version; kind = $kind; status = 'in-progress'
        createdAt = (Get-Date).ToString('o'); finishedAt = $null; undoneAt = $null
        from = $null; to = $dst.Key; targetDir = $dst.Path; claudeHome = (Get-ClaudeHome)
        backupZip = $null; keepAccountFields = $false
        addedFiles = (New-Object System.Collections.ArrayList)
        createdDirs = (New-Object System.Collections.ArrayList)
        archivedIdx = $null; groups = $null; configPath = $null; configBackup = $null; configWrittenSha256 = $null
    }
}

# ---------------------------------------------------------------------------
# archived-sessions.idx  ({"v":1,"archived":["local_<uuid>", ...]})
# ---------------------------------------------------------------------------

function Update-ArchivedIdx([string]$dir, [string[]]$ids, [string]$runDir) {
    $p = Join-Path $dir 'archived-sessions.idx'
    $rec = [ordered]@{ path = $p; existed = $false; originalCopy = $null; idsAdded = @(); writtenSha256 = $null; note = $null }
    if (-not $ids -or $ids.Count -eq 0) { return $rec }
    if (Test-Path -LiteralPath $p) {
        $rec.existed = $true
        $copy = Join-Path $runDir 'archived-sessions.idx.orig'
        [IO.File]::Copy($p, $copy, $true)
        $rec.originalCopy = $copy
        try { $obj = [IO.File]::ReadAllText($p, [Text.Encoding]::UTF8) | ConvertFrom-Json }
        catch { $rec.note = 'existing index was unreadable; left unchanged'; return $rec }
    }
    else { $obj = [pscustomobject]@{ v = 1; archived = @() } }
    $list = New-Object System.Collections.ArrayList
    $cur = $obj.PSObject.Properties['archived']
    if ($cur -and $cur.Value) { foreach ($x in @($cur.Value)) { [void]$list.Add([string]$x) } }
    $added = New-Object System.Collections.ArrayList
    foreach ($id in $ids) { if (-not ($list -contains $id)) { [void]$list.Add($id); [void]$added.Add($id) } }
    if ($added.Count -eq 0) { return $rec }
    if ($cur) { $obj.archived = @($list) } else { $obj | Add-Member -NotePropertyName archived -NotePropertyValue @($list) }
    $json = ConvertTo-Json -InputObject $obj -Depth 10 -Compress
    Write-FileAtomic $p $json
    $rec.idsAdded = @($added)
    $rec.writtenSha256 = Get-Sha256File $p
    return $rec
}

function Undo-ArchivedIdx($rec) {
    if (-not $rec -or -not $rec.idsAdded -or @($rec.idsAdded).Count -eq 0) { return 'nothing to change' }
    $p = $rec.path
    if (-not (Test-Path -LiteralPath $p)) { return 'index file is gone; nothing to change' }
    if ((Get-Sha256File $p) -eq $rec.writtenSha256) {
        if ($rec.existed -and $rec.originalCopy -and (Test-Path -LiteralPath $rec.originalCopy)) {
            Write-FileAtomic $p ([IO.File]::ReadAllText($rec.originalCopy, [Text.Encoding]::UTF8))
            return 'restored the original archive index'
        }
        if (-not $rec.existed) { Remove-Item -LiteralPath $p -Force; return 'removed the archive index we created' }
    }
    try { $obj = [IO.File]::ReadAllText($p, [Text.Encoding]::UTF8) | ConvertFrom-Json } catch { return 'archive index changed since and is unreadable; left alone' }
    $remaining = @(@($obj.archived) | Where-Object { $_ -and -not (@($rec.idsAdded) -contains $_) })
    $obj.archived = $remaining
    Write-FileAtomic $p (ConvertTo-Json -InputObject $obj -Depth 10 -Compress)
    return 'removed our entries from the archive index (it had changed since)'
}

# ---------------------------------------------------------------------------
# Sidebar groups (opt-in --groups). Stored in claude_desktop_config.json under
# preferences.epitaxyPrefs, keyed by "<accountId>/<orgId>".
# ---------------------------------------------------------------------------

function Get-Prop($o, [string]$n) {
    if ($null -eq $o) { return $null }
    $p = $o.PSObject.Properties[$n]
    if ($p) { return $p.Value }
    return $null
}

function Copy-Deep($o) {
    if ($null -eq $o) { return $null }
    return (ConvertTo-Json -InputObject $o -Depth 100 -Compress | ConvertFrom-Json)
}

function Set-Prop($o, [string]$n, $v) {
    if ($o.PSObject.Properties[$n]) { $o.$n = $v } else { $o | Add-Member -NotePropertyName $n -NotePropertyValue $v }
}

function Merge-Groups($cfg, [string]$srcKey, [string]$dstKey, [string[]]$sessionIds) {
    $rec = [ordered]@{
        srcKey = $srcKey; dstKey = $dstKey
        createdSectionsScope = $false; addedSectionIds = @()
        createdGroupScope = $false; addedGroupIds = @(); addedAssignmentKeys = @(); addedOrderKeys = @()
        addedNames = @()
    }
    $ep = Get-Prop (Get-Prop $cfg 'preferences') 'epitaxyPrefs'
    if (-not $ep) { return $rec }
    $names = New-Object System.Collections.ArrayList

    $cs = Get-Prop $ep 'dframe-code-sections'
    $srcCs = Get-Prop $cs $srcKey
    if ($srcCs) {
        $srcManual = @(@(Get-Prop $srcCs 'sections') | Where-Object { $_ -and (Get-Prop $_ 'kind') -eq 'manual' })
        $dstCs = Get-Prop $cs $dstKey
        if (-not $dstCs) {
            $cs | Add-Member -NotePropertyName $dstKey -NotePropertyValue (Copy-Deep $srcCs)
            $rec.createdSectionsScope = $true
            $rec.addedSectionIds = @($srcManual | ForEach-Object { [string](Get-Prop $_ 'id') })
            foreach ($s in $srcManual) { [void]$names.Add([string](Get-Prop $s 'name')) }
        }
        else {
            $existing = @(@(Get-Prop $dstCs 'sections') | Where-Object { $_ } | ForEach-Object { [string](Get-Prop $_ 'id') })
            $all = New-Object System.Collections.ArrayList
            $maxOrder = -1
            foreach ($s in @(Get-Prop $dstCs 'sections')) {
                if (-not $s) { continue }
                [void]$all.Add($s)
                $o = Get-Prop $s 'order'
                if ($null -ne $o -and [int]$o -gt $maxOrder) { $maxOrder = [int]$o }
            }
            $addedIds = New-Object System.Collections.ArrayList
            foreach ($s in $srcManual) {
                $id = [string](Get-Prop $s 'id')
                if ($existing -contains $id) { continue }
                $c = Copy-Deep $s
                $maxOrder++
                Set-Prop $c 'order' $maxOrder
                [void]$all.Add($c)
                [void]$addedIds.Add($id)
                [void]$names.Add([string](Get-Prop $s 'name'))
            }
            if ($addedIds.Count -gt 0) { Set-Prop $dstCs 'sections' @($all) }
            $rec.addedSectionIds = @($addedIds)
        }
    }

    $gs = Get-Prop $ep 'dframe-group-scopes'
    $srcGs = Get-Prop $gs $srcKey
    if ($srcGs) {
        $dstGs = Get-Prop $gs $dstKey
        if (-not $dstGs) {
            $dstGs = [pscustomobject]@{ groups = @(); assignments = (New-Object PSObject); order = (New-Object PSObject) }
            $gs | Add-Member -NotePropertyName $dstKey -NotePropertyValue $dstGs
            $rec.createdGroupScope = $true
        }
        if (-not $dstGs.PSObject.Properties['groups']) { Set-Prop $dstGs 'groups' @() }
        if (-not (Get-Prop $dstGs 'assignments')) { Set-Prop $dstGs 'assignments' (New-Object PSObject) }
        if (-not (Get-Prop $dstGs 'order')) { Set-Prop $dstGs 'order' (New-Object PSObject) }

        $existing = @(@(Get-Prop $dstGs 'groups') | Where-Object { $_ } | ForEach-Object { [string](Get-Prop $_ 'id') })
        $all = New-Object System.Collections.ArrayList
        foreach ($g in @(Get-Prop $dstGs 'groups')) { if ($g) { [void]$all.Add($g) } }
        $addedG = New-Object System.Collections.ArrayList
        foreach ($g in @(Get-Prop $srcGs 'groups')) {
            if (-not $g) { continue }
            $id = [string](Get-Prop $g 'id')
            if ($existing -contains $id) { continue }
            [void]$all.Add((Copy-Deep $g))
            [void]$addedG.Add($id)
            $nm = [string](Get-Prop $g 'name')
            if (-not ($names -contains $nm)) { [void]$names.Add($nm) }
        }
        if ($addedG.Count -gt 0) { Set-Prop $dstGs 'groups' @($all) }
        $rec.addedGroupIds = @($addedG)

        $srcAssign = Get-Prop $srcGs 'assignments'
        $dstAssign = Get-Prop $dstGs 'assignments'
        $addedA = New-Object System.Collections.ArrayList
        foreach ($sid in @($sessionIds)) {
            $key = "code:$sid"
            $v = Get-Prop $srcAssign $key
            if ($null -eq $v) { continue }
            if ($dstAssign.PSObject.Properties[$key]) { continue }
            $dstAssign | Add-Member -NotePropertyName $key -NotePropertyValue $v
            [void]$addedA.Add($key)
        }
        $rec.addedAssignmentKeys = @($addedA)

        $srcOrder = Get-Prop $srcGs 'order'
        $dstOrder = Get-Prop $dstGs 'order'
        $addedO = New-Object System.Collections.ArrayList
        foreach ($id in $addedG) {
            $v = Get-Prop $srcOrder $id
            if ($null -eq $v -or $dstOrder.PSObject.Properties[$id]) { continue }
            $dstOrder | Add-Member -NotePropertyName $id -NotePropertyValue @($v)
            [void]$addedO.Add($id)
        }
        $rec.addedOrderKeys = @($addedO)
    }
    $rec.addedNames = @($names | Where-Object { $_ })
    return $rec
}

function Undo-Groups($cfg, $rec) {
    $ep = Get-Prop (Get-Prop $cfg 'preferences') 'epitaxyPrefs'
    if (-not $ep) { return }
    $dstKey = $rec.dstKey
    $cs = Get-Prop $ep 'dframe-code-sections'
    if ($cs) {
        if ($rec.createdSectionsScope) { if ($cs.PSObject.Properties[$dstKey]) { $cs.PSObject.Properties.Remove($dstKey) } }
        elseif (@($rec.addedSectionIds).Count -gt 0) {
            $d = Get-Prop $cs $dstKey
            if ($d) { Set-Prop $d 'sections' @(@(Get-Prop $d 'sections') | Where-Object { $_ -and -not (@($rec.addedSectionIds) -contains [string](Get-Prop $_ 'id')) }) }
        }
    }
    $gs = Get-Prop $ep 'dframe-group-scopes'
    if ($gs) {
        if ($rec.createdGroupScope) { if ($gs.PSObject.Properties[$dstKey]) { $gs.PSObject.Properties.Remove($dstKey) } }
        else {
            $d = Get-Prop $gs $dstKey
            if ($d) {
                if (@($rec.addedGroupIds).Count -gt 0) {
                    Set-Prop $d 'groups' @(@(Get-Prop $d 'groups') | Where-Object { $_ -and -not (@($rec.addedGroupIds) -contains [string](Get-Prop $_ 'id')) })
                }
                $a = Get-Prop $d 'assignments'
                foreach ($k in @($rec.addedAssignmentKeys)) { if ($a -and $a.PSObject.Properties[$k]) { $a.PSObject.Properties.Remove($k) } }
                $o = Get-Prop $d 'order'
                foreach ($k in @($rec.addedOrderKeys)) { if ($o -and $o.PSObject.Properties[$k]) { $o.PSObject.Properties.Remove($k) } }
            }
        }
    }
}

function Assert-GroupsSupported {
    if ($PSVersionTable.PSVersion.Major -ge 6) {
        Fail ("--groups needs Windows PowerShell 5.1 (powershell.exe) or the Python version of this tool.`n" +
            "PowerShell 7 changes date text when it rewrites JSON, so it is not used for the settings file.")
    }
}

function Read-ConfigObject([string]$path) {
    if (-not (Test-Path -LiteralPath $path)) { return $null }
    try { return ([IO.File]::ReadAllText($path, [Text.Encoding]::UTF8) | ConvertFrom-Json) }
    catch { return $null }
}

# ---------------------------------------------------------------------------
# list
# ---------------------------------------------------------------------------

function Get-OrgInfo($org) {
    $cards = @(Get-Cards $org.Path)
    $ok = @($cards | Where-Object { $_.Ok })
    $lastChanged = (Get-Item -LiteralPath $org.Path).LastWriteTime
    foreach ($f in @(Get-ChildItem -LiteralPath $org.Path -File -ErrorAction SilentlyContinue)) {
        if ($f.LastWriteTime -gt $lastChanged) { $lastChanged = $f.LastWriteTime }
    }
    $newest = 0
    foreach ($c in $ok) { if ($c.LastActivity -gt $newest) { $newest = $c.LastActivity } }
    $samples = @($ok | Where-Object { -not $_.IsArchived } | Sort-Object LastActivity -Descending | Select-Object -First 3 | ForEach-Object { Format-Title $_.Title 50 })
    return [pscustomobject]@{
        Org = $org; Total = $ok.Count; Archived = @($ok | Where-Object { $_.IsArchived }).Count
        Unreadable = ($cards.Count - $ok.Count); Newest = $newest; LastChanged = $lastChanged; Samples = $samples
    }
}

function Invoke-List($opts) {
    $roots = @(Get-AppRoots $opts)
    if ($roots.Count -eq 0) {
        Fail ("Could not find Claude's data folder on this computer.`n" +
            "Make sure the Claude desktop app is installed and that you have opened the Code tab at least once.")
    }
    $orgs = @(Get-OrgFolders $roots)
    $infos = @($orgs | ForEach-Object { Get-OrgInfo $_ })
    $current = $null
    foreach ($i in $infos) { if (-not $current -or $i.LastChanged -gt $current.LastChanged) { $current = $i } }

    Say "Claude Code-tab session folders on this computer"
    Say "(Unofficial tool. Nothing is changed by 'list'.)"
    foreach ($root in $roots) {
        Say ''
        Say "Claude data folder: $root"
        $here = @($infos | Where-Object { $_.Org.Root -eq $root })
        if ($here.Count -eq 0) { Say '  (no account folders yet)' }
        foreach ($acct in @($here | ForEach-Object { $_.Org.AccountId } | Select-Object -Unique)) {
            Say ''
            Say "  Account $acct"
            foreach ($i in @($here | Where-Object { $_.Org.AccountId -eq $acct })) {
                $mark = ''
                if ($i -eq $current) { $mark = '   <-- likely current (changed most recently)' }
                Say "    Org $($i.Org.OrgId)$mark"
                $extra = @()
                if ($i.Archived) { $extra += "$($i.Archived) archived" }
                if ($i.Unreadable) { $extra += "$($i.Unreadable) unreadable" }
                $ex = ''
                if ($extra.Count) { $ex = " ($($extra -join ', '))" }
                Say "      Sessions:        $($i.Total)$ex"
                Say "      Newest activity: $(Format-Ms $i.Newest)"
                Say "      Last changed:    $($i.LastChanged.ToString('yyyy-MM-dd HH:mm'))"
                if ($i.Samples.Count) { Say ("      Recent titles:   " + (($i.Samples | ForEach-Object { '"' + $_ + '"' }) -join ', ')) }
                Say "      Use it as:       $($i.Org.AccountId.Substring(0, [Math]::Min(8, $i.Org.AccountId.Length)))/$($i.Org.OrgId.Substring(0, [Math]::Min(8, $i.Org.OrgId.Length)))"
            }
        }
        foreach ($e in @(Get-EmptyAccounts @($root))) {
            Say ''
            Say "  Account $e"
            Say "    (no workspace folder yet: sign in with this account and open the Code tab once)"
        }
    }
    Say ''
    Say 'Cloud sessions (cloud icon in the sidebar) are kept by Anthropic, not on this computer, so they are not listed here.'
    Say ''
    Say 'Next step: preview a transfer (nothing is changed):'
    Say '  .\claude-session-transfer.ps1 transfer --from <old account> --to <new account>'
}

# ---------------------------------------------------------------------------
# transfer
# ---------------------------------------------------------------------------

$script:ReasonText = @{
    'unreadable'        = 'the card file is damaged or unreadable'
    'id-mismatch'       = "the file name and the session ID inside don't match"
    'archived'          = 'archived (add --archived to include it)'
    'deleted-in-source' = 'it was deleted in the old account'
    'exists'            = 'already in the new account'
    'deleted-in-target' = 'it was deleted in the new account'
    'no-transcript'     = 'conversation file not found under .claude\projects (it may have been cleaned up)'
}

function Get-TransferPlan($src, $dst, $opts, $tIndex) {
    $srcTomb = Get-Tombstones $src.Path
    $dstTomb = @{}
    if ($dst) { $dstTomb = Get-Tombstones $dst.Path }
    $only = $opts['only']
    $items = New-Object System.Collections.ArrayList
    $outside = 0
    foreach ($c in @(Get-Cards $src.Path)) {
        $reason = $null
        if (-not $c.Ok) { $reason = 'unreadable' }
        elseif ($only -and -not (Test-UnderFolder $c.Cwd $only) -and -not (Test-UnderFolder $c.OriginCwd $only)) { $outside++; continue }
        elseif ($c.SessionId -ne "local_$($c.Uuid)") { $reason = 'id-mismatch' }
        elseif ($c.IsArchived -and -not $opts['archived']) { $reason = 'archived' }
        elseif ($srcTomb.ContainsKey($c.Uuid.ToLower()) -or ($c.CliSessionId -and $srcTomb.ContainsKey($c.CliSessionId.ToLower()))) { $reason = 'deleted-in-source' }
        elseif ($dst -and (Test-Path -LiteralPath (Join-Path $dst.Path $c.FileName))) { $reason = 'exists' }
        elseif ($dstTomb.ContainsKey($c.Uuid.ToLower()) -or ($c.CliSessionId -and $dstTomb.ContainsKey($c.CliSessionId.ToLower()))) { $reason = 'deleted-in-target' }
        elseif (-not $c.CliSessionId -or -not $tIndex.ContainsKey($c.CliSessionId.ToLower())) { $reason = 'no-transcript' }
        $action = 'copy'
        if ($reason) { $action = 'skip' }
        [void]$items.Add([pscustomobject]@{ Card = $c; Action = $action; Reason = $reason })
    }
    return [pscustomobject]@{ Items = @($items); Outside = $outside }
}

function Write-Plan($plan, [string]$verbCopy) {
    $copy = @($plan.Items | Where-Object { $_.Action -eq 'copy' } | Sort-Object { $_.Card.LastActivity } -Descending)
    $skip = @($plan.Items | Where-Object { $_.Action -eq 'skip' } | Sort-Object { $_.Card.LastActivity } -Descending)
    Say ''
    Say "$verbCopy ($($copy.Count)):"
    if ($copy.Count -eq 0) { Say '  (none)' }
    foreach ($i in $copy) {
        $a = ''
        if ($i.Card.IsArchived) { $a = ' [archived]' }
        Say ("  + {0}  {1}{2}   [{3}]" -f (Format-Ms $i.Card.LastActivity), (Format-Title $i.Card.Title), $a, $i.Card.Cwd)
    }
    Say ''
    Say "Will skip ($($skip.Count)):"
    if ($skip.Count -eq 0) { Say '  (none)' }
    foreach ($i in $skip) {
        $label = Format-Title $i.Card.Title
        if (-not $i.Card.Ok) { $label = $i.Card.FileName }
        Say ("  - {0}  -- {1}" -f $label, $script:ReasonText[$i.Reason])
    }
    if ($plan.Outside -gt 0) { Say ''; Say "($($plan.Outside) other session(s) are outside the --only folder and were ignored.)" }
    $counts = @{}
    foreach ($i in $skip) { $counts[$i.Reason] = 1 + [int]$counts[$i.Reason] }
    $parts = @($counts.Keys | Sort-Object | ForEach-Object { "$($counts[$_]) $_" })
    Say ''
    $sum = "Summary: $($copy.Count) to copy, $($skip.Count) skipped"
    if ($parts.Count) { $sum += " (" + ($parts -join ', ') + ")" }
    Say $sum
    $missing = @($skip | Where-Object { $_.Reason -eq 'no-transcript' }).Count
    if ($missing -gt 0) {
        Say "WARNING: $missing session(s) have no conversation file on this computer, so they would open empty. They are skipped."
    }
    return $copy
}

function Invoke-Transfer($opts) {
    $roots = @(Get-AppRoots $opts)
    if ($roots.Count -eq 0) { Fail "Could not find Claude's data folder on this computer." }
    $orgs = @(Get-OrgFolders $roots)
    $src = Resolve-OrgSpec $opts['from'] $orgs 'from'
    $dst = Resolve-OrgSpec $opts['to'] $orgs 'to'
    if ($src.Path -eq $dst.Path) { Fail '--from and --to point to the same folder. Pick two different accounts.' }
    $keep = [bool]$opts['keep-account-fields']
    $apply = [bool]$opts['apply']
    if ($opts['groups']) { Assert-GroupsSupported }

    Say 'Transfer of Code-tab sessions'
    Say "  From (old): $($src.Key)"
    Say "  To   (new): $($dst.Key)"
    Say "  Data folder: $($dst.Root)"
    if ($keep) { Say '  Connector settings: copied exactly as they are (--keep-account-fields)' }
    else { Say '  Connector settings: reset in the copies, so the new account uses its own connectors' }
    if ($opts['only']) { Say "  Only sessions in folder: $($opts['only'])" }

    $tIndex = Get-TranscriptIndex
    $plan = Get-TransferPlan $src $dst $opts $tIndex
    $copy = @(Write-Plan $plan 'Will copy')

    # Sidebar groups preview / plan
    $cfgPath = Join-Path $dst.Root 'claude_desktop_config.json'
    $groupsPreview = $null
    if ($opts['groups']) {
        Say ''
        if ($src.Root -ne $dst.Root) { Say 'Sidebar groups: skipped (the two accounts are in different Claude data folders).' }
        else {
            $cfg = Read-ConfigObject $cfgPath
            if (-not $cfg) { Say "Sidebar groups: skipped (couldn't read the app's settings file)." }
            else {
                $groupsPreview = Merge-Groups $cfg $src.Key $dst.Key @($copy | ForEach-Object { $_.Card.SessionId })
                $n = @($groupsPreview.addedNames)
                if ($n.Count -eq 0 -and @($groupsPreview.addedAssignmentKeys).Count -eq 0) { Say 'Sidebar groups: nothing to add.' }
                else {
                    Say ("Sidebar groups: would add $($n.Count) group(s)" + $(if ($n.Count) { ': ' + (($n | ForEach-Object { '"' + (Format-Title $_ 40) + '"' }) -join ', ') } else { '' }) +
                        " and file $(@($groupsPreview.addedAssignmentKeys).Count) session(s) into them.")
                }
            }
        }
    }

    Say ''
    Say 'Cloud sessions (cloud icon in the sidebar) are stored by Anthropic, not on this computer. They are not part of this transfer.'

    if (-not $apply) {
        Say ''
        Say 'DRY RUN: nothing was changed.'
        if ($copy.Count -gt 0) {
            Say 'To do it for real: quit Claude completely (also from the tray), then run the same command with --apply added.'
        }
        return
    }

    Assert-AppClosed
    if ($copy.Count -eq 0 -and -not ($groupsPreview -and (@($groupsPreview.addedNames).Count -gt 0 -or @($groupsPreview.addedAssignmentKeys).Count -gt 0))) {
        Say ''
        Say 'Nothing to copy. Nothing was changed.'
        return
    }
    Say ''
    Say 'Making a backup first...'
    $bk = New-BackupZip @($src, $dst) 'transfer'
    Say "  Backup saved: $($bk.Path) ($($bk.Files) files)"

    $runDir = New-RunDir 'transfer'
    $m = New-Manifest 'transfer' $dst
    $m.from = $src.Key
    $m.backupZip = $bk.Path
    $m.keepAccountFields = $keep
    Save-Manifest $runDir $m

    $done = 0
    $failed = 0
    $archivedIds = New-Object System.Collections.ArrayList
    $copiedIds = New-Object System.Collections.ArrayList
    foreach ($i in $copy) {
        $target = Join-Path $dst.Path $i.Card.FileName
        try {
            $bytes = Get-CardBytesForTarget $i.Card.File $keep $null
            Write-NewFile $target $bytes
            [void]$m.addedFiles.Add([ordered]@{ path = $target; sha256 = (Get-Sha256Bytes $bytes) })
            [void]$copiedIds.Add($i.Card.SessionId)
            if ($i.Card.IsArchived) { [void]$archivedIds.Add($i.Card.SessionId) }
            $done++
        }
        catch {
            $failed++
            Say ("  ! Could not copy '{0}': {1}" -f (Format-Title $i.Card.Title), $_.Exception.GetType().Name)
        }
        Save-Manifest $runDir $m
    }

    if ($archivedIds.Count -gt 0) {
        $m.archivedIdx = Update-ArchivedIdx $dst.Path @($archivedIds) $runDir
        Save-Manifest $runDir $m
    }

    if ($opts['groups'] -and $src.Root -eq $dst.Root) {
        $cfg = Read-ConfigObject $cfgPath
        if ($cfg) {
            $rec = Merge-Groups $cfg $src.Key $dst.Key @($copiedIds)
            if (@($rec.addedSectionIds).Count -or @($rec.addedGroupIds).Count -or @($rec.addedAssignmentKeys).Count -or $rec.createdSectionsScope -or $rec.createdGroupScope) {
                # Keep the original bytes so undo can put the file back exactly.
                $cfgCopy = Join-Path $runDir 'claude_desktop_config.json.orig'
                [IO.File]::Copy($cfgPath, $cfgCopy, $true)
                $m.configPath = $cfgPath
                $m.configBackup = $cfgCopy
                $m.groups = $rec
                Save-Manifest $runDir $m
                Write-FileAtomic $cfgPath (ConvertTo-Json -InputObject $cfg -Depth 100)
                $m.configWrittenSha256 = Get-Sha256File $cfgPath
                Say "  Sidebar groups added: $(@($rec.addedNames).Count)"
            }
        }
    }

    $m.status = 'complete'
    $m.finishedAt = (Get-Date).ToString('o')
    Save-Manifest $runDir $m

    Say ''
    $doneMsg = "Done. Copied $done session(s)."
    if ($failed) { $doneMsg += " $failed could not be copied." }
    Say $doneMsg
    Say "Undo record: $(Join-Path $runDir 'manifest.json')"
    Say 'Now open Claude, go to the Code tab, and check the sidebar.'
    Say 'If anything looks wrong, quit Claude and run:  .\claude-session-transfer.ps1 undo'
}

# ---------------------------------------------------------------------------
# backup
# ---------------------------------------------------------------------------

function Invoke-Backup($opts) {
    $roots = @(Get-AppRoots $opts)
    if ($roots.Count -eq 0) { Fail "Could not find Claude's data folder on this computer." }
    $orgs = @(Get-OrgFolders $roots)
    $pick = New-Object System.Collections.ArrayList
    if ($opts['from']) { [void]$pick.Add((Resolve-OrgSpec $opts['from'] $orgs 'from')) }
    if ($opts['to']) { [void]$pick.Add((Resolve-OrgSpec $opts['to'] $orgs 'to')) }
    $label = 'selected'
    if ($pick.Count -eq 0) { $pick = $orgs; $label = 'all' }
    if (@($pick).Count -eq 0) { Fail 'There are no session folders to back up.' }
    $bk = New-BackupZip @($pick) $label
    Say "Backup saved: $($bk.Path)"
    Say "It contains $($bk.Files) file(s) from $(@($pick).Count) account/org folder(s). Your sign-in details are not included."
}

# ---------------------------------------------------------------------------
# undo
# ---------------------------------------------------------------------------

function Test-Inside([string]$path, [string]$dir) {
    if (-not $path -or -not $dir) { return $false }
    $p = (Get-FullPath $path).ToLower()
    $d = (Get-FullPath $dir).TrimEnd('\', '/').ToLower()
    return $p.StartsWith($d + '\') -or $p.StartsWith($d + '/')
}

function Find-LatestManifest {
    $runs = Join-Path (Get-ToolHome) 'runs'
    if (-not (Test-Path -LiteralPath $runs)) { return $null }
    foreach ($d in @(Get-ChildItem -LiteralPath $runs -Directory | Sort-Object Name -Descending)) {
        $mp = Join-Path $d.FullName 'manifest.json'
        if (-not (Test-Path -LiteralPath $mp)) { continue }
        try { $m = [IO.File]::ReadAllText($mp, [Text.Encoding]::UTF8) | ConvertFrom-Json } catch { continue }
        if (-not $m.undoneAt) { return $mp }
    }
    return $null
}

function Invoke-Undo($opts) {
    $mp = $opts['manifest']
    if (-not $mp) { $mp = Find-LatestManifest }
    if (-not $mp) { Fail 'There is nothing to undo (no transfer or import record was found).' }
    if (-not (Test-Path -LiteralPath $mp)) { Fail "Undo record not found: $mp" }
    $m = [IO.File]::ReadAllText($mp, [Text.Encoding]::UTF8) | ConvertFrom-Json
    if ($m.tool -ne $script:ToolName) { Fail "That file is not an undo record from this tool: $mp" }
    if ($m.undoneAt) { Fail "That $($m.kind) was already undone on $($m.undoneAt)." }
    if ($m.groups -and $m.configPath) { Assert-GroupsSupported }
    Assert-AppClosed

    $targetDir = [string]$m.targetDir
    if (-not (Test-Inside $targetDir (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $targetDir)))) -or
        -not ((Split-Path -Leaf (Split-Path -Parent (Split-Path -Parent $targetDir))) -eq 'claude-code-sessions')) {
        Fail 'The undo record points somewhere unexpected. Nothing was changed.'
    }
    $projects = Join-Path ([string]$m.claudeHome) 'projects'

    Say "Undoing the $($m.kind) from $($m.createdAt)"
    $removed = 0; $gone = 0; $refused = 0
    foreach ($f in @($m.addedFiles)) {
        if (-not $f) { continue }
        $p = [string]$f.path
        if (-not ((Test-Inside $p $targetDir) -or ($m.kind -eq 'import' -and (Test-Inside $p $projects)))) { $refused++; continue }
        if (Test-Path -LiteralPath $p) { Remove-Item -LiteralPath $p -Force; $removed++ } else { $gone++ }
    }
    foreach ($d in @(@($m.createdDirs) | Sort-Object { $_.Length } -Descending)) {
        if (-not $d) { continue }
        if (-not ((Test-Inside $d $projects) -or ((Get-NormPath $d) -eq (Get-NormPath $projects)))) { continue }
        if ((Test-Path -LiteralPath $d) -and @(Get-ChildItem -LiteralPath $d -Force).Count -eq 0) { Remove-Item -LiteralPath $d -Force }
    }
    Say "  Removed $removed file(s) that this tool had added."
    if ($gone) { Say "  $gone file(s) were already gone." }
    if ($refused) { Say "  $refused entry(ies) pointed outside the expected folders and were left alone." }

    if ($m.archivedIdx) { Say "  Archive index: $(Undo-ArchivedIdx $m.archivedIdx)" }

    if ($m.groups -and $m.configPath) {
        $cp = [string]$m.configPath
        $bk = Get-Prop $m 'configBackup'
        $ws = Get-Prop $m 'configWrittenSha256'
        if ($bk -and $ws -and (Test-Path -LiteralPath $cp) -and (Test-Path -LiteralPath $bk) -and ((Get-Sha256File $cp) -eq $ws)) {
            $tmp = "$cp.cst-tmp"
            [IO.File]::Copy($bk, $tmp, $true)
            [IO.File]::Replace($tmp, $cp, [NullString]::Value)
            Say '  Sidebar groups: restored the settings file exactly as it was.'
        }
        elseif ($cfg = Read-ConfigObject $cp) {
            Undo-Groups $cfg $m.groups
            Write-FileAtomic ([string]$m.configPath) (ConvertTo-Json -InputObject $cfg -Depth 100)
            Say '  Sidebar groups: removed the groups and filings this tool had added.'
        }
        else { Say "  Sidebar groups: couldn't read the settings file; left alone." }
    }

    $m.undoneAt = (Get-Date).ToString('o')
    [IO.File]::WriteAllText($mp, (ConvertTo-Json -InputObject $m -Depth 20), (New-Object System.Text.UTF8Encoding($false)))
    Say 'Undo finished. Nothing else was touched.'
}

# ---------------------------------------------------------------------------
# export / import (move to a different computer)
# ---------------------------------------------------------------------------

$script:UuidRe = '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'

function Invoke-Export($opts) {
    $roots = @(Get-AppRoots $opts)
    if ($roots.Count -eq 0) { Fail "Could not find Claude's data folder on this computer." }
    $orgs = @(Get-OrgFolders $roots)
    $src = Resolve-OrgSpec $opts['from'] $orgs 'from'
    $out = $opts['out']
    if (-not $out) { $out = Join-Path (Get-Location).Path ("claude-sessions-export-{0}.zip" -f (Get-Stamp)) }
    $out = Get-FullPath $out
    if (Test-Path -LiteralPath $out) { Fail "The file '$out' already exists. Choose another name with --out." }

    $tIndex = Get-TranscriptIndex
    $plan = Get-TransferPlan $src $null $opts $tIndex
    Say "Export of Code-tab sessions from $($src.Key)"
    $copy = @(Write-Plan $plan 'Will export')
    if ($copy.Count -eq 0) { Say ''; Say 'Nothing to export.'; return }

    Initialize-Zip
    $sessions = New-Object System.Collections.ArrayList
    $zip = [IO.Compression.ZipFile]::Open($out, [IO.Compression.ZipArchiveMode]::Create)
    try {
        foreach ($i in $copy) {
            $c = $i.Card
            $tpath = $tIndex[$c.CliSessionId.ToLower()]
            $slugDir = Split-Path -Parent $tpath
            $slug = Split-Path -Leaf $slugDir
            [void][IO.Compression.ZipFileExtensions]::CreateEntryFromFile($zip, $c.File, "cards/$($c.FileName)")
            [void][IO.Compression.ZipFileExtensions]::CreateEntryFromFile($zip, $tpath, "transcripts/$slug/$($c.CliSessionId).jsonl")
            $side = Join-Path $slugDir $c.CliSessionId
            if (Test-Path -LiteralPath $side) {
                $base = (Get-FullPath $slugDir)
                foreach ($f in @(Get-ChildItem -LiteralPath $side -Recurse -File -Force)) {
                    $rel = $f.FullName.Substring($base.Length).TrimStart('\', '/').Replace('\', '/')
                    [void][IO.Compression.ZipFileExtensions]::CreateEntryFromFile($zip, $f.FullName, "transcripts/$slug/$rel")
                }
            }
            [void]$sessions.Add([ordered]@{
                    sessionId = $c.SessionId; cliSessionId = $c.CliSessionId; cwd = $c.Cwd
                    slug = $slug; isArchived = $c.IsArchived
                })
        }
        $meta = [ordered]@{
            tool = $script:ToolName; version = $script:Version; kind = 'export'
            createdAt = (Get-Date).ToString('o'); sourceUserHome = (Get-UserHome); from = $src.Key
            sessions = @($sessions)
        }
        $entry = $zip.CreateEntry('export.json')
        $w = New-Object System.IO.StreamWriter($entry.Open(), (New-Object System.Text.UTF8Encoding($false)))
        try { $w.Write((ConvertTo-Json -InputObject $meta -Depth 10)) } finally { $w.Dispose() }
    }
    finally { $zip.Dispose() }
    Say ''
    Say "Export saved: $out"
    Say 'This file contains your full conversations. Treat it like a private document.'
    Say 'On the other computer: sign in, open the Code tab once, quit Claude, then run the import command.'
}

function Read-ZipText($zip, [string]$name) {
    $e = $zip.GetEntry($name)
    if (-not $e) { return $null }
    $r = New-Object System.IO.StreamReader($e.Open(), [Text.Encoding]::UTF8)
    try { return $r.ReadToEnd() } finally { $r.Dispose() }
}

function Read-ZipBytes($entry) {
    $ms = New-Object System.IO.MemoryStream
    $s = $entry.Open()
    try { $s.CopyTo($ms) } finally { $s.Dispose() }
    return , $ms.ToArray()
}

function Invoke-Import($opts, $rawMaps) {
    $file = $opts['file']
    if (-not $file) { Fail 'Please give the export file with --file <path-to-zip>.' }
    $file = Get-FullPath $file
    if (-not (Test-Path -LiteralPath $file)) { Fail "File not found: $file" }
    $roots = @(Get-AppRoots $opts)
    if ($roots.Count -eq 0) { Fail "Could not find Claude's data folder on this computer." }
    $orgs = @(Get-OrgFolders $roots)
    $dst = Resolve-OrgSpec $opts['to'] $orgs 'to'
    $keep = [bool]$opts['keep-account-fields']
    $apply = [bool]$opts['apply']
    $maps = @(Parse-Maps $rawMaps)

    Initialize-Zip
    $zip = [IO.Compression.ZipFile]::OpenRead($file)
    try {
        $metaText = Read-ZipText $zip 'export.json'
        if (-not $metaText) { Fail 'This zip is not an export made by this tool (export.json is missing).' }
        $meta = $metaText | ConvertFrom-Json
        if ($meta.tool -ne $script:ToolName -or $meta.kind -ne 'export') { Fail 'This zip is not an export made by this tool.' }

        $uh = Get-UserHome
        if ($meta.sourceUserHome -and ((Get-NormPath $meta.sourceUserHome) -ne (Get-NormPath $uh))) {
            $covered = $false
            foreach ($mp in $maps) { if ((Get-NormPath $mp.Old) -eq (Get-NormPath $meta.sourceUserHome)) { $covered = $true } }
            if (-not $covered) {
                $maps = @(@($maps) + [pscustomobject]@{ Old = ([string]$meta.sourceUserHome).TrimEnd('\', '/'); New = $uh.TrimEnd('\', '/') } | Sort-Object { $_.Old.Length } -Descending)
                Say "Note: the export came from '$($meta.sourceUserHome)'. Folders will be changed to '$uh'. Use --map OLD=NEW to change this."
            }
        }

        $claudeHome = Get-ClaudeHome
        $projects = Join-Path $claudeHome 'projects'
        $tIndex = Get-TranscriptIndex
        $dstTomb = Get-Tombstones $dst.Path
        $items = New-Object System.Collections.ArrayList
        foreach ($s in @($meta.sessions)) {
            if (-not $s) { continue }
            $sid = [string]$s.sessionId; $cli = [string]$s.cliSessionId; $slug = [string]$s.slug
            $uuid = $sid -replace '^local_', ''
            $reason = $null
            $newCwd = Convert-MappedPath ([string]$s.cwd) $maps
            $newSlug = $slug
            if ($slug -eq (Get-Slug ([string]$s.cwd))) { $newSlug = Get-Slug $newCwd }
            if (-not ($sid -like 'local_*') -or -not ($uuid -match $script:UuidRe) -or -not ($cli -match $script:UuidRe) -or -not ($slug -match '^[A-Za-z0-9._-]+$')) { $reason = 'bad-entry' }
            elseif (-not $zip.GetEntry("cards/$sid.json")) { $reason = 'bad-entry' }
            elseif ($s.isArchived -and -not $opts['archived']) { $reason = 'archived' }
            elseif ($opts['only'] -and -not (Test-UnderFolder $newCwd $opts['only'])) { continue }
            elseif (Test-Path -LiteralPath (Join-Path $dst.Path "$sid.json")) { $reason = 'exists' }
            elseif ($dstTomb.ContainsKey($uuid.ToLower()) -or $dstTomb.ContainsKey($cli.ToLower())) { $reason = 'deleted-in-target' }
            $haveT = $tIndex.ContainsKey($cli.ToLower())
            [void]$items.Add([pscustomobject]@{ S = $s; Sid = $sid; Cli = $cli; NewCwd = $newCwd; NewSlug = $newSlug; Reason = $reason; HaveTranscript = $haveT })
        }

        $copy = @($items | Where-Object { -not $_.Reason })
        $skip = @($items | Where-Object { $_.Reason })
        Say "Import of Code-tab sessions into $($dst.Key)"
        Say ''
        Say "Will import ($($copy.Count)):"
        foreach ($i in $copy) {
            $note = ''
            if ($i.HaveTranscript) { $note = ' (conversation already on this computer; kept as is)' }
            elseif (-not (Test-Path -LiteralPath $i.NewCwd)) { $note = ' (folder not found on this computer)' }
            Say "  + $($i.NewCwd)  [$($i.Sid)]$note"
        }
        Say ''
        Say "Will skip ($($skip.Count)):"
        foreach ($i in $skip) {
            $r = $script:ReasonText[$i.Reason]
            if ($i.Reason -eq 'bad-entry') { $r = 'damaged or unexpected entry in the export file' }
            Say "  - $($i.Sid)  -- $r"
        }
        if (-not $apply) {
            Say ''
            Say 'DRY RUN: nothing was changed. Quit Claude completely, then run the same command with --apply added.'
            return
        }
        Assert-AppClosed
        if ($copy.Count -eq 0) { Say ''; Say 'Nothing to import. Nothing was changed.'; return }
        Say ''
        Say 'Making a backup first...'
        $bk = New-BackupZip @($dst) 'import'
        Say "  Backup saved: $($bk.Path)"
        $runDir = New-RunDir 'import'
        $m = New-Manifest 'import' $dst
        $m.from = "file:$file"
        $m.backupZip = $bk.Path
        $m.keepAccountFields = $keep
        Save-Manifest $runDir $m

        $done = 0
        $archivedIds = New-Object System.Collections.ArrayList
        foreach ($i in $copy) {
            try {
                if (-not $i.HaveTranscript) {
                    $tdir = Join-Path $projects $i.NewSlug
                    foreach ($d in @($projects, $tdir)) {
                        if (-not (Test-Path -LiteralPath $d)) { New-Item -ItemType Directory -Path $d | Out-Null; [void]$m.createdDirs.Add($d) }
                    }
                    $prefix = "transcripts/$($i.S.slug)/"
                    foreach ($e in @($zip.Entries)) {
                        if (-not $e.FullName.StartsWith($prefix)) { continue }
                        $rel = $e.FullName.Substring($prefix.Length)
                        if (-not ($rel -eq "$($i.Cli).jsonl" -or $rel.StartsWith("$($i.Cli)/"))) { continue }
                        $segs = @($rel -split '/')
                        if (@($segs | Where-Object { $_ -eq '' -or $_ -eq '.' -or $_ -eq '..' -or $_ -match '[:\\]' }).Count -gt 0) { continue }
                        $dest = $tdir
                        for ($x = 0; $x -lt $segs.Count - 1; $x++) {
                            $dest = Join-Path $dest $segs[$x]
                            if (-not (Test-Path -LiteralPath $dest)) { New-Item -ItemType Directory -Path $dest | Out-Null; [void]$m.createdDirs.Add($dest) }
                        }
                        $dest = Join-Path $dest $segs[-1]
                        if (Test-Path -LiteralPath $dest) { continue }
                        $b = Read-ZipBytes $e
                        Write-NewFile $dest $b
                        [void]$m.addedFiles.Add([ordered]@{ path = $dest; sha256 = (Get-Sha256Bytes $b) })
                    }
                }
                $tmpCard = Join-Path $runDir "$($i.Sid).json.in"
                [IO.File]::WriteAllBytes($tmpCard, (Read-ZipBytes $zip.GetEntry("cards/$($i.Sid).json")))
                $bytes = Get-CardBytesForTarget $tmpCard $keep $maps
                Remove-Item -LiteralPath $tmpCard -Force
                $target = Join-Path $dst.Path "$($i.Sid).json"
                Write-NewFile $target $bytes
                [void]$m.addedFiles.Add([ordered]@{ path = $target; sha256 = (Get-Sha256Bytes $bytes) })
                if ($i.S.isArchived) { [void]$archivedIds.Add($i.Sid) }
                $done++
            }
            catch { Say "  ! Could not import $($i.Sid): $($_.Exception.GetType().Name)" }
            Save-Manifest $runDir $m
        }
        if ($archivedIds.Count -gt 0) { $m.archivedIdx = Update-ArchivedIdx $dst.Path @($archivedIds) $runDir }
        $m.status = 'complete'
        $m.finishedAt = (Get-Date).ToString('o')
        Save-Manifest $runDir $m
        Say ''
        Say "Done. Imported $done session(s)."
        Say "Undo record: $(Join-Path $runDir 'manifest.json')"
    }
    finally { $zip.Dispose() }
}

# ---------------------------------------------------------------------------
# help / main
# ---------------------------------------------------------------------------

function Show-Help {
    Say "claude-session-transfer $script:Version  (UNOFFICIAL - not affiliated with Anthropic)"
    Say ''
    Say 'Moves Claude Desktop Code-tab sessions from one account to another on this computer.'
    Say ''
    Say 'Commands:'
    Say '  list                          Show the accounts found, with session counts and recent titles.'
    Say '  transfer --from OLD --to NEW  Preview copying sessions from OLD to NEW (changes nothing).'
    Say '           --apply              ...really copy them (Claude must be fully closed). Makes a backup first.'
    Say '           --archived           ...include archived sessions.'
    Say '           --only FOLDER        ...only sessions from this project folder.'
    Say '           --keep-account-fields ...copy connector settings as they are (default: reset them).'
    Say '           --groups             ...also copy custom sidebar groups.'
    Say '  backup [--from X] [--to Y]    Zip the session folders (all of them if none given).'
    Say '  undo [--manifest FILE]        Remove exactly what the last transfer/import added.'
    Say '  export --from OLD [--out F]   Save sessions and their conversations to a zip for another PC.'
    Say '  import --file F --to NEW      Preview importing that zip (add --apply to do it).'
    Say '         --map OLD=NEW          Change folder paths, e.g. --map C:\Users\alice=C:\Users\bob'
    Say '  version                       Show the version.'
    Say ''
    Say 'OLD and NEW are account IDs from "list". The first 8 characters are enough.'
    Say 'If an account has several orgs, use ACCOUNT/ORG.'
}

function Invoke-Main([object[]]$argv) {
    $a = Parse-CliArgs $argv
    if (-not $a.command -or $a.opts['help'] -or $a.command -eq 'help') { Show-Help; return }
    switch ($a.command) {
        'list' { Invoke-List $a.opts }
        'transfer' { Invoke-Transfer $a.opts }
        'backup' { Invoke-Backup $a.opts }
        'undo' { Invoke-Undo $a.opts }
        'export' { Invoke-Export $a.opts }
        'import' { Invoke-Import $a.opts $a.map }
        'version' { Say "$script:ToolName $script:Version" }
        default { Fail "Unknown command '$($a.command)'. Run the 'help' command to see the commands." }
    }
}

if ($env:CST_NO_MAIN -eq '1') { return }   # lets tests dot-source the functions

try {
    Invoke-Main $args | Out-Null
    exit 0
}
catch {
    $ex = $_.Exception
    if ($ex.Data['cst']) {
        Say ''
        Say ('ERROR: ' + $ex.Message)
        exit ([int]$ex.Data['code'])
    }
    $msg = $ex.Message
    if ($msg.Length -gt 200) { $msg = $msg.Substring(0, 200) + '...' }
    Say ''
    Say "UNEXPECTED ERROR ($($ex.GetType().Name)): $msg"
    Say 'Please report this. If a transfer was running, run the undo command to remove what was added.'
    exit 1
}
