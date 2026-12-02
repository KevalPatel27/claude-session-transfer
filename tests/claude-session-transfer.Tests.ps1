# Pester tests for claude-session-transfer.ps1 (Pester 3.4 and 5.x).
# Run:  Invoke-Pester .\tests
# These tests only ever touch temp copies of tests/fixtures.

Describe 'claude-session-transfer.ps1' {
    BeforeAll {
        . (Join-Path $PSScriptRoot 'TestHelpers.ps1')
    }
    BeforeEach { $null = New-TestEnv }
    AfterEach { Remove-TestEnv }

    It 'list shows both accounts, counts, the likely-current marker, and no session content' {
        $r = Invoke-Tool @('list')
        Assert-Equal $r.Code 0 'exit code'
        Assert-Contains $r.Out "Account $OldAcct" 'old account'
        Assert-Contains $r.Out "Account $NewAcct" 'new account'
        Assert-Contains $r.Out 'Sessions:        6 (1 archived, 1 unreadable)' 'old counts'
        Assert-Contains $r.Out 'likely current' 'current marker'
        Assert-Contains $r.Out 'Fix login bug' 'sample title'
        Assert-NotContains $r.Out 'SECRET-CONTENT' 'session content must never be printed'
    }

    It 'dry run changes nothing and explains every skip' {
        $before = Get-TreeState $env:CST_TEST_ROOT
        $r = Invoke-Tool @('transfer', '--from', 'aaaaaaaa', '--to', 'cccccccc')
        Assert-Equal $r.Code 0 'exit code'
        Assert-Equal (Get-TreeState $env:CST_TEST_ROOT) $before 'no file may change in a dry run'
        Assert-Contains $r.Out 'DRY RUN' 'dry run banner'
        Assert-Contains $r.Out 'Will copy (2)' 'copy count'
        Assert-Contains $r.Out 'Already moved  -- already in the new account' 'duplicate skip'
        Assert-Contains $r.Out 'Old archived chat  -- archived' 'archived skip'
        Assert-Contains $r.Out 'Deleted in new  -- it was deleted in the new account' 'tombstone skip'
        Assert-Contains $r.Out 'damaged or unreadable' 'corrupt card skip'
        Assert-Contains $r.Out 'Cloud sessions' 'cloud note'
        Assert-NotContains $r.Out 'SECRET-CONTENT' 'no content'
    }

    It 'warns about and skips a card whose transcript is missing' {
        $r = Invoke-Tool @('transfer', '--from', 'aaaaaaaa', '--to', 'cccccccc', '--apply')
        Assert-Equal $r.Code 0 'exit code'
        Assert-Contains $r.Out 'Lost transcript  -- conversation file not found' 'skip line'
        Assert-Contains $r.Out 'WARNING: 1 session(s) have no conversation file' 'warning'
        Assert-True (-not (Test-Path (Join-Path (Get-DstDir) 'local_10000003-0000-4000-8000-000000000003.json'))) 'not copied'
    }

    It 'apply copies cards, resets connector fields, keeps everything else, and backs up' {
        $dst = Get-DstDir
        $existingBefore = (Get-FileHash (Join-Path $dst 'local_10000004-0000-4000-8000-000000000004.json')).Hash
        $r = Invoke-Tool @('transfer', '--from', 'aaaaaaaa', '--to', 'cccccccc', '--apply')
        Assert-Equal $r.Code 0 "exit code. Output: $($r.Out)"
        Assert-Contains $r.Out 'Done. Copied 2 session(s).' 'done line'
        $c1 = Read-Json (Join-Path $dst 'local_10000001-0000-4000-8000-000000000001.json')
        Assert-Equal @($c1.enabledMcpTools.PSObject.Properties).Count 0 'enabledMcpTools reset'
        Assert-Equal @($c1.remoteMcpServersConfig).Count 0 'remoteMcpServersConfig reset'
        Assert-Equal @($c1.connectorKeyHolders.PSObject.Properties).Count 0 'connectorKeyHolders reset'
        Assert-True ($null -eq $c1.PSObject.Properties['bridgeSessionIds']) 'bridgeSessionIds removed'
        Assert-Equal $c1.title 'Fix login bug' 'title kept'
        Assert-Equal $c1.envScopeId 'builtin_local' 'envScopeId kept'
        Assert-Equal $c1.promptAppendSnapshot.text 'SECRET-CONTENT-DO-NOT-PRINT' 'content kept intact in the card'
        $c6 = Read-Json (Join-Path $dst 'local_10000006-0000-4000-8000-000000000006.json')
        Assert-Equal $c6.title ("Caf" + [char]0xE9 + ' ' + [char]0x2615 + ' notes') 'non-ASCII title survives'
        Assert-Equal (Get-FileHash (Join-Path $dst 'local_10000004-0000-4000-8000-000000000004.json')).Hash $existingBefore 'existing card untouched'
        Assert-True (@(Get-ChildItem (Join-Path $env:CST_HOME 'backups') -Filter '*.zip').Count -eq 1) 'backup zip made'
        Assert-True (@(Get-ChildItem (Join-Path $env:CST_HOME 'runs') -Recurse -Filter 'manifest.json').Count -eq 1) 'manifest written'
        Assert-NotContains $r.Out 'SECRET-CONTENT' 'no content'
    }

    It '--keep-account-fields copies cards byte for byte' {
        $r = Invoke-Tool @('transfer', '--from', 'aaaaaaaa', '--to', 'cccccccc', '--apply', '--keep-account-fields')
        Assert-Equal $r.Code 0 'exit code'
        $n = 'local_10000001-0000-4000-8000-000000000001.json'
        Assert-Equal (Get-FileHash (Join-Path (Get-DstDir) $n)).Hash (Get-FileHash (Join-Path (Get-SrcDir) $n)).Hash 'identical bytes'
    }

    It 'skips duplicates on a second run' {
        $null = Invoke-Tool @('transfer', '--from', 'aaaaaaaa', '--to', 'cccccccc', '--apply')
        $state = Get-TreeState (Get-DstDir)
        $r = Invoke-Tool @('transfer', '--from', 'aaaaaaaa', '--to', 'cccccccc', '--apply')
        Assert-Equal $r.Code 0 'exit code'
        Assert-Contains $r.Out 'Will copy (0)' 'nothing to copy'
        Assert-Contains $r.Out 'Nothing to copy. Nothing was changed.' 'no-op message'
        Assert-Equal (Get-TreeState (Get-DstDir)) $state 'target unchanged'
    }

    It '--archived copies archived cards and adds them to archived-sessions.idx' {
        $r = Invoke-Tool @('transfer', '--from', 'aaaaaaaa', '--to', 'cccccccc', '--archived', '--apply')
        Assert-Equal $r.Code 0 'exit code'
        $idx = Read-Json (Join-Path (Get-DstDir) 'archived-sessions.idx')
        Assert-Equal $idx.v 1 'idx version'
        Assert-True (@($idx.archived) -contains 'local_10000002-0000-4000-8000-000000000002') 'archived id listed'
    }

    It '--only limits the transfer to one project folder' {
        $r = Invoke-Tool @('transfer', '--from', 'aaaaaaaa', '--to', 'cccccccc', '--only', 'C:\Work\beta\', '--apply')
        Assert-Equal $r.Code 0 'exit code'
        Assert-Contains $r.Out 'Done. Copied 1 session(s).' 'one copied'
        Assert-True (Test-Path (Join-Path (Get-DstDir) 'local_10000006-0000-4000-8000-000000000006.json')) 'beta copied'
        Assert-True (-not (Test-Path (Join-Path (Get-DstDir) 'local_10000001-0000-4000-8000-000000000001.json'))) 'alpha not copied'
    }

    It 'skips a card that has a tombstone in the old account' {
        $src = Get-SrcDir
        Copy-Item (Join-Path $src 'local_10000001-0000-4000-8000-000000000001.json') (Join-Path $src 'local_10000009-0000-4000-8000-000000000009.json')
        $p = Join-Path $src 'local_10000009-0000-4000-8000-000000000009.json'
        $txt = [IO.File]::ReadAllText($p).Replace('local_10000001-0000-4000-8000-000000000001', 'local_10000009-0000-4000-8000-000000000009')
        [IO.File]::WriteAllText($p, $txt)
        [IO.File]::WriteAllText((Join-Path $src 'deleted_10000009-0000-4000-8000-000000000009'), '1')
        $r = Invoke-Tool @('transfer', '--from', 'aaaaaaaa', '--to', 'cccccccc')
        Assert-Contains $r.Out 'it was deleted in the old account' 'source tombstone respected'
    }

    It 'undo removes exactly what was added and nothing else' {
        $before = Get-TreeState (Get-DstDir)
        $srcBefore = Get-TreeState (Get-SrcDir)
        $null = Invoke-Tool @('transfer', '--from', 'aaaaaaaa', '--to', 'cccccccc', '--archived', '--apply')
        Assert-True ((Get-TreeState (Get-DstDir)) -ne $before) 'transfer changed the target'
        # Something the app (or the user) adds later must survive the undo.
        [IO.File]::WriteAllText((Join-Path (Get-DstDir) 'local_10000099-0000-4000-8000-000000000099.json'), '{"sessionId":"local_10000099-0000-4000-8000-000000000099"}')
        $r = Invoke-Tool @('undo')
        Assert-Equal $r.Code 0 "exit code. Output: $($r.Out)"
        Assert-Contains $r.Out 'Removed 3 file(s)' 'removed count'
        Assert-True (Test-Path (Join-Path (Get-DstDir) 'local_10000099-0000-4000-8000-000000000099.json')) 'unrelated file kept'
        Remove-Item (Join-Path (Get-DstDir) 'local_10000099-0000-4000-8000-000000000099.json')
        Assert-Equal (Get-TreeState (Get-DstDir)) $before 'target back to original'
        Assert-Equal (Get-TreeState (Get-SrcDir)) $srcBefore 'source never changed'
        $r2 = Invoke-Tool @('undo')
        Assert-Equal $r2.Code 1 'second undo has nothing to do'
        Assert-Contains $r2.Out 'nothing to undo' 'message'
    }

    It 'undo restores an archive index that existed before' {
        $idxPath = Join-Path (Get-DstDir) 'archived-sessions.idx'
        [IO.File]::WriteAllText($idxPath, '{"v":1,"archived":["local_10000004-0000-4000-8000-000000000004"]}')
        $orig = (Get-FileHash $idxPath).Hash
        $null = Invoke-Tool @('transfer', '--from', 'aaaaaaaa', '--to', 'cccccccc', '--archived', '--apply')
        Assert-True ((Get-FileHash $idxPath).Hash -ne $orig) 'idx changed'
        $null = Invoke-Tool @('undo')
        Assert-Equal (Get-FileHash $idxPath).Hash $orig 'idx restored byte for byte'
    }

    It 'refuses --apply while the desktop app is running (mocked) and changes nothing' {
        $before = Get-TreeState $env:CST_TEST_ROOT
        $r = Invoke-Tool @('transfer', '--from', 'aaaaaaaa', '--to', 'cccccccc', '--apply') -FakeProcesses 'C:\Program Files\WindowsApps\Claude_1.0_x64__abc\app\Claude.exe'
        Assert-Equal $r.Code 2 'refusal exit code'
        Assert-Contains $r.Out 'Claude desktop app is still running' 'message'
        Assert-Contains $r.Out 'system tray' 'tray hint'
        Assert-Equal (Get-TreeState $env:CST_TEST_ROOT) $before 'nothing changed'
    }

    It 'treats a process with an unreadable path as the desktop app' {
        $r = Invoke-Tool @('transfer', '--from', 'aaaaaaaa', '--to', 'cccccccc', '--apply') -FakeProcesses '<unknown>'
        Assert-Equal $r.Code 2 'refusal exit code'
    }

    It 'does not block on the Claude Code CLI alone' {
        $r = Invoke-Tool @('transfer', '--from', 'aaaaaaaa', '--to', 'cccccccc', '--apply') -FakeProcesses 'C:\Users\x\AppData\Local\Claude-Data\claude_x\claude-code\2.1.0\abc\claude.exe;C:\Users\x\.local\bin\claude.exe'
        Assert-Equal $r.Code 0 "exit code. Output: $($r.Out)"
    }

    It 'refuses undo and import while the app is running' {
        $null = Invoke-Tool @('transfer', '--from', 'aaaaaaaa', '--to', 'cccccccc', '--apply')
        $r = Invoke-Tool @('undo') -FakeProcesses '/Applications/Claude.app/Contents/MacOS/Claude'
        Assert-Equal $r.Code 2 'undo refused'
        $zip = Join-Path $env:CST_TEST_ROOT 'e.zip'
        $null = Invoke-Tool @('export', '--from', 'aaaaaaaa', '--out', $zip)
        $r = Invoke-Tool @('import', '--file', $zip, '--to', 'cccccccc', '--apply') -FakeProcesses '<unknown>'
        Assert-Equal $r.Code 2 'import refused'
    }

    It '--groups copies the custom sidebar group and undo removes it' {
        $cfgBefore = Read-Json (Get-ConfigPath)
        $cfgHash = (Get-FileHash (Get-ConfigPath)).Hash
        $r = Invoke-Tool @('transfer', '--from', 'aaaaaaaa', '--to', 'cccccccc', '--groups', '--apply')
        Assert-Equal $r.Code 0 "exit code. Output: $($r.Out)"
        $k = "$NewAcct/$NewOrg"
        $cfg = Read-Json (Get-ConfigPath)
        $gs = $cfg.preferences.epitaxyPrefs.'dframe-group-scopes'.$k
        Assert-Equal @($gs.groups).Count 1 'group copied'
        Assert-Equal $gs.assignments.'code:local_10000001-0000-4000-8000-000000000001' 'cg-99999999-0000-4000-8000-000000000001' 'assignment copied'
        Assert-True (@($cfg.preferences.epitaxyPrefs.'dframe-code-sections'.$k.sections | ForEach-Object { $_.id }) -contains 'cg-99999999-0000-4000-8000-000000000001') 'section added'
        Assert-Equal $cfg.coworkUserFilesPath $cfgBefore.coworkUserFilesPath 'other settings kept'
        $r = Invoke-Tool @('undo')
        Assert-Contains $r.Out 'restored the settings file exactly' 'byte restore path'
        Assert-Equal (Get-FileHash (Get-ConfigPath)).Hash $cfgHash 'settings file byte-identical after undo'
    }

    It '--groups undo removes only our keys if the app changed the settings file since' {
        $null = Invoke-Tool @('transfer', '--from', 'aaaaaaaa', '--to', 'cccccccc', '--groups', '--apply')
        $p = Get-ConfigPath
        $cfg = Read-Json $p
        $cfg.preferences.sidebarMode = 'changed-by-app'
        [IO.File]::WriteAllText($p, (ConvertTo-Json -InputObject $cfg -Depth 100))
        $r = Invoke-Tool @('undo')
        Assert-Contains $r.Out 'removed the groups and filings' 'fallback path'
        $k = "$NewAcct/$NewOrg"
        $cfg = Read-Json $p
        Assert-Equal $cfg.preferences.sidebarMode 'changed-by-app' 'later change kept'
        Assert-True ($null -eq $cfg.preferences.epitaxyPrefs.'dframe-group-scopes'.PSObject.Properties[$k]) 'group scope removed'
        Assert-Equal (@($cfg.preferences.epitaxyPrefs.'dframe-code-sections'.$k.sections | ForEach-Object { $_.id }) -join ',') 'pinned,sessions' 'sections restored'
    }

    It 'export then import with --map rewrites folders and the project folder name' {
        $zip = Join-Path $env:CST_TEST_ROOT 'export.zip'
        $r = Invoke-Tool @('export', '--from', 'aaaaaaaa', '--out', $zip)
        Assert-Equal $r.Code 0 'export exit'
        Remove-Item -Recurse -Force (Join-Path $env:CST_CLAUDE_HOME 'projects')
        $r = Invoke-Tool @('import', '--file', $zip, '--to', 'cccccccc', '--map', 'C:\Work=D:\Jobs')
        Assert-Contains $r.Out 'DRY RUN' 'import dry run'
        Assert-True (-not (Test-Path (Join-Path $env:CST_CLAUDE_HOME 'projects'))) 'dry run wrote nothing'
        $r = Invoke-Tool @('import', '--file', $zip, '--to', 'cccccccc', '--map', 'C:\Work=D:\Jobs', '--apply')
        Assert-Equal $r.Code 0 "import exit. Output: $($r.Out)"
        Assert-True (Test-Path (Join-Path $env:CST_CLAUDE_HOME 'projects\D--Jobs-beta\20000006-0000-4000-8000-000000000006.jsonl')) 'transcript in new slug folder'
        Assert-True (Test-Path (Join-Path $env:CST_CLAUDE_HOME 'projects\D--Jobs-beta\20000006-0000-4000-8000-000000000006\subagents\agent-1.jsonl')) 'sidecar folder'
        $c6 = Read-Json (Join-Path (Get-DstDir) 'local_10000006-0000-4000-8000-000000000006.json')
        Assert-Equal $c6.cwd 'D:\Jobs\beta' 'cwd mapped'
        Assert-Equal $c6.folderPlace.realPath 'D:\Jobs\beta' 'folderPlace mapped'
        Assert-Equal @($c6.remoteMcpServersConfig).Count 0 'connector fields reset on import'
        $r = Invoke-Tool @('undo')
        Assert-Equal $r.Code 0 'undo import'
        Assert-True (-not (Test-Path (Join-Path $env:CST_CLAUDE_HOME 'projects'))) 'imported transcripts and folders removed'
    }

    It 'lists ready-to-copy choices when an account has several workspaces' {
        $second = Join-Path $env:CST_TEST_ROOT "appdata\claude-code-sessions\$OldAcct\eeeeeeee-5555-4555-8555-555555555555"
        New-Item -ItemType Directory -Path $second | Out-Null
        $r = Invoke-Tool @('transfer', '--from', 'aaaaaaaa', '--to', 'cccccccc')
        Assert-Equal $r.Code 1 'exit code'
        Assert-Contains $r.Out 'Account aaaaaaaa has more than one workspace on this computer. Pick one:' 'header'
        Assert-Contains $r.Out '  --from aaaaaaaa/bbbbbbbb    6 sessions, newest ' 'line with sessions'
        Assert-Contains $r.Out '  --from aaaaaaaa/eeeeeeee    0 sessions' 'empty workspace line'
        Assert-True ($r.Out.IndexOf('aaaaaaaa/bbbbbbbb') -lt $r.Out.IndexOf('aaaaaaaa/eeeeeeee')) 'most sessions first'
        Assert-Contains $r.Out 'in place of --from aaaaaaaa.' 'hint'
        $r = Invoke-Tool @('transfer', '--from', 'aaaaaaaa/bbbbbbbb', '--to', 'cccccccc')
        Assert-Equal $r.Code 0 'the suggested value works'
    }

    It 'gives a plain-English error for an unknown account' {
        $r = Invoke-Tool @('transfer', '--from', 'ffffffff', '--to', 'cccccccc')
        Assert-Equal $r.Code 1 'exit code'
        Assert-Contains $r.Out "No account folder starts with 'ffffffff'" 'message'
    }
}

Describe 'JSON top-level editing (unit)' {
    BeforeAll {
        . (Join-Path $PSScriptRoot 'TestHelpers.ps1')
        $env:CST_NO_MAIN = '1'
        . (Join-Path (Split-Path -Parent $PSScriptRoot) 'claude-session-transfer.ps1')
        Remove-Item Env:CST_NO_MAIN
    }

    It 'replaces values and removes the first, middle and last keys without touching other bytes' {
        $s = '{"a":1,"b":{"x":"}{,]["},"c":[1,{"d":"\"q\""}],"e":"keep \\ me","f":true}'
        Assert-Equal (Edit-TopLevelJson $s @{ b = '{}'; c = '[]' } @()) '{"a":1,"b":{},"c":[],"e":"keep \\ me","f":true}' 'replace'
        Assert-Equal (Edit-TopLevelJson $s @{} @('a')) '{"b":{"x":"}{,]["},"c":[1,{"d":"\"q\""}],"e":"keep \\ me","f":true}' 'remove first'
        Assert-Equal (Edit-TopLevelJson $s @{} @('c')) '{"a":1,"b":{"x":"}{,]["},"e":"keep \\ me","f":true}' 'remove middle'
        Assert-Equal (Edit-TopLevelJson $s @{} @('f')) '{"a":1,"b":{"x":"}{,]["},"c":[1,{"d":"\"q\""}],"e":"keep \\ me"}' 'remove last'
        Assert-Equal (Edit-TopLevelJson '{"only":5}' @{} @('only')) '{}' 'remove only key'
    }

    It 'maps paths by prefix, case-insensitively, and converts separators' {
        $maps = @(Parse-Maps @('C:\Users\alice=C:\Users\bob', 'C:\Users\alice\work=/Users/bob/work'))
        Assert-Equal (Convert-MappedPath 'c:\users\ALICE\docs\x' $maps) 'C:\Users\bob\docs\x' 'windows map'
        Assert-Equal (Convert-MappedPath 'C:\Users\alice\work\proj' $maps) '/Users/bob/work/proj' 'longest prefix wins, separators converted'
        Assert-Equal (Convert-MappedPath 'C:\Users\alicex\a' $maps) 'C:\Users\alicex\a' 'no partial-name match'
    }

    It 'classifies desktop-app vs CLI process paths' {
        Assert-True (Test-DesktopAppPath 'C:\Program Files\WindowsApps\Claude_6_x64__x\app\Claude.exe') 'MSIX app'
        Assert-True (Test-DesktopAppPath '<unknown>') 'unknown counts as app'
        Assert-True (-not (Test-DesktopAppPath 'C:\Users\u\AppData\Local\Claude-Data\claude_x\claude-code\2.1\h\claude.exe')) 'bundled CLI'
    }
}
