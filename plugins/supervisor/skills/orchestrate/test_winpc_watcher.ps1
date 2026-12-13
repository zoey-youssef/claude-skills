<#
Tests of winpc-watcher.ps1 and install-winpc-watcher.ps1, in the PowerShell that runs this file
(Windows PowerShell 5.1, as on the PC, or pwsh, also off Windows). Exits 0 when all pass, else 1.

  -Install   also install, rerun and uninstall the watcher for real. Needs an elevated Windows
             PowerShell, and refuses outside CI: it replaces this machine's watcher.
#>
[CmdletBinding()]
param([switch]$Install)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
$watcher = Join-Path $PSScriptRoot 'winpc-watcher.ps1'
$installer = Join-Path $PSScriptRoot 'install-winpc-watcher.ps1'
$shell = (Get-Process -Id $PID).Path
$onWindows = [IO.Path]::DirectorySeparatorChar -eq '\'
$script:failures = 0

function Check([string]$Name, [bool]$Ok, [string]$Detail = '') {
    if ($Ok) { Write-Host "ok:   $Name" } else { Write-Host "FAIL: ${Name}: $Detail"; $script:failures++ }
}

function Invoke-Script([string[]]$Arguments) {
    # Runs a script file in a new process; returns its exit code and output.
    $ErrorActionPreference = 'Continue'   # 5.1 turns a native program's stderr into errors
    $prefix = @('-NoProfile', '-NonInteractive')
    if ($onWindows) { $prefix += @('-ExecutionPolicy', 'Bypass') }
    $text = (& $shell @prefix -File @Arguments 2>&1 | ForEach-Object { "$_" }) -join "`n"
    return New-Object psobject -Property @{ Code = $LASTEXITCODE; Text = $text }
}

function Test-Says([string]$Text, [string]$Message) {
    # PowerShell wraps errors at the console's width, also inside words: compare without spaces.
    $squash = { param($t) $t -replace '\x1b\[[0-9;]*m', '' -replace '[\s|]+', '' }
    return (& $squash $Text).Contains((& $squash $Message))
}

function Check-Refusal([string]$Name, [string[]]$Arguments, [string]$Message) {
    $r = Invoke-Script $Arguments
    Check $Name ($r.Code -eq 1 -and (Test-Says $r.Text $Message)) "exit $($r.Code), want 1 and '$Message': $($r.Text)"
}

function Wait-Until([int]$Seconds, [scriptblock]$Condition) {
    $deadline = (Get-Date).AddSeconds($Seconds)
    while ((Get-Date) -lt $deadline) {
        try { if (& $Condition) { return $true } } catch { }   # e.g. the file is being replaced
        Start-Sleep -Milliseconds 200
    }
    return $false
}

function Get-Field([string]$File, [string]$Key) {
    foreach ($line in [IO.File]::ReadAllText($File).Split("`n")) {
        if ($line.StartsWith($Key + '=')) { return $line.Substring($Key.Length + 1) }
    }
    throw "no $Key in $File"
}

function Read-Field([string]$File, [string]$Key) {
    # Get-Field, again while a writer is replacing the file; '' if it never works
    $script:field = ''
    [void](Wait-Until 30 { $script:field = Get-Field $File $Key; $true })
    return $script:field
}

function Test-Rewritten([string]$File, [int]$Seconds) {
    # Whether the file's epoch moves on from now.
    $script:was = ''
    if (-not (Wait-Until 30 { $script:was = Get-Field $File 'epoch'; $true })) { return $false }
    return Wait-Until $Seconds { (Get-Field $File 'epoch') -ne $script:was }
}

# ---------------------------------------------------------------- self-test and syntax

$r = Invoke-Script @($watcher, '-SelfTest')
Check 'watcher self-test' ($r.Code -eq 0 -and $r.Text -match '(?m)^all passed\s*$') "exit $($r.Code): $($r.Text)"
foreach ($f in $watcher, $installer) {
    $errors = $null
    [void][Management.Automation.Language.Parser]::ParseFile($f, [ref]$null, [ref]$errors)
    Check "$(Split-Path -Leaf $f) parses" (@($errors).Count -eq 0) "$errors"
}

# ---------------------------------------------------------------- the two roles

$dir = Join-Path ([IO.Path]::GetTempPath()) ('winpc-test-' + [Guid]::NewGuid().ToString('N'))
$statusDir = Join-Path $dir 'status'
$status = Join-Path $statusDir 'status.txt'
$report = Join-Path $dir 'report.txt'
[void](New-Item -ItemType Directory -Path $statusDir)
$service = @('-Role', 'service', '-StatusDir', $statusDir, '-ReportFile', $report, '-ClaudeSid', 'S-1-5-21-1', '-IntervalSeconds', '2')
$session = @('-Role', 'session', '-ReportFile', $report, '-IntervalSeconds', '2')
$started = @()

function Start-Watcher([string]$Name, [string[]]$Arguments) {
    $line = '-NoProfile -NonInteractive '
    if ($onWindows) { $line += '-ExecutionPolicy Bypass ' }
    $line += '-File ' + ((@($watcher) + $Arguments | ForEach-Object { '"' + $_ + '"' }) -join ' ')
    return Start-Process -FilePath $shell -ArgumentList $line -PassThru -NoNewWindow `
        -RedirectStandardOutput (Join-Path $dir "$Name.out") -RedirectStandardError (Join-Path $dir "$Name.err")
}

try {
    Check-Refusal 'no role' @($watcher, '-ReportFile', $report) '-Role session or -Role service is required'
    Check-Refusal 'the session watcher refuses a status folder' (@($watcher) + $session + @('-StatusDir', $statusDir)) 'the session watcher never writes the status'
    Check-Refusal 'the service refuses a missing status folder' @($watcher, '-Role', 'service', '-StatusDir', (Join-Path $dir 'none'), '-ReportFile', $report, '-ClaudeSid', 'S-1-5-21-1') 'is missing; rerun install-winpc-watcher.ps1'

    $started += Start-Watcher 'session' $session
    Check 'the session watcher keeps its report fresh' (Test-Rewritten $report 60) 'the epoch never changed'
    Check "the session watcher doesn't write the status" (@(Get-ChildItem -Force $statusDir).Count -eq 0) 'the status folder has files'
    Check-Refusal 'a second session watcher' (@($watcher) + $session) "can't lock"

    $started += Start-Watcher 'service' $service
    Check 'the service keeps the status fresh' (Test-Rewritten $status 60) 'the epoch never changed'
    Check-Refusal 'a second service' (@($watcher) + $service) "can't lock"

    # A reader that blocks the replace for longer than the retries costs rounds, not the watcher.
    $script:reader = $null
    Check 'a reader opens the status' (Wait-Until 30 { $script:reader = [IO.File]::Open($status, 'Open', 'Read', 'Read'); $true }) "it couldn't"
    try { Start-Sleep -Seconds 4 } finally { if ($script:reader) { $script:reader.Dispose() } }
    Check 'the service recovers from a blocking reader' (Test-Rewritten $status 60) 'the epoch never changed'

    $reason = Read-Field $status 'reason'
    Write-Host "      status here: $reason"
    if ($onWindows) { Check 'the session query works' ($reason -notmatch 'error: sessions') $reason }
    else { Check 'a failed session query is unknown' ((Read-Field $status 'state') -eq 'unknown' -and $reason -match '^error: sessions: ') $reason }
} finally {
    foreach ($p in $started) { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue; $p.WaitForExit() }
    foreach ($f in Get-ChildItem -Path $dir -Filter '*.err') { if ($f.Length -gt 0) { Write-Host "      $($f.Name): $([IO.File]::ReadAllText($f.FullName))" } }
    Remove-Item -Recurse -Force $dir
}

if ($onWindows) {
    # The WMI owner lookup, with the watcher's own functions
    $ast = [Management.Automation.Language.Parser]::ParseFile($watcher, [ref]$null, [ref]$null)
    $defs = $ast.FindAll({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and @('Get-ProcessOwner', 'New-ProcessOwner') -contains $n.Name }, $true)
    $script:ownerCode = ($defs | ForEach-Object { $_.Extent.Text }) -join "`n"
    . ([scriptblock]::Create($script:ownerCode))
    $owner = Get-ProcessOwner $PID
    $me = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    Check "a process's owner" ($owner -and $owner.Sid -eq $me) "got '$owner', want $me"
    Check 'no owner for no process' ($null -eq (Get-ProcessOwner ([int]::MaxValue))) 'got one'
}

# ---------------------------------------------------------------- another account's process

function Test-DeniedOwner {
    # What an unprivileged account (LOCAL SERVICE, through a task) gets for this process's owner.
    # The session watcher relies on it being "denied", not a failure, while claude's runs are going.
    $dir = 'C:\ProgramData\winpc-owner-test'
    [void](New-Item -ItemType Directory -Path $dir)
    & icacls.exe $dir /grant '*S-1-5-19:(OI)(CI)M' | Out-Null
    $out = "$dir\out.txt"
    $show = { param($o) if ($o) { "sid=$($o.Sid) denied=$($o.Denied)" } else { 'nothing' } }
    [IO.File]::WriteAllText("$dir\ask.ps1", "$script:ownerCode`n`$show = {$show}`n" +
        "[IO.File]::WriteAllText('$out.tmp', (& `$show (Get-ProcessOwner `$PID)) + '; ' + (& `$show (Get-ProcessOwner $PID)))`n[IO.File]::Move('$out.tmp', '$out')`n")
    $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File $dir\ask.ps1"
    $principal = New-ScheduledTaskPrincipal -UserId 'S-1-5-19' -LogonType ServiceAccount
    [void](Register-ScheduledTask -TaskName 'winpc owner test' -Action $action -Principal $principal)
    Start-ScheduledTask -TaskName 'winpc owner test'
    $got = 'no answer'
    if (Wait-Until 60 { Test-Path $out }) { $got = [IO.File]::ReadAllText($out) }
    Unregister-ScheduledTask -TaskName 'winpc owner test' -Confirm:$false
    Check "another account's owner is denied, its own isn't" ($got -eq 'sid=S-1-5-19 denied=False; sid= denied=True') $got
}

# ---------------------------------------------------------------- the installer

function Test-Installer {
    $statusDir = 'C:\ProgramData\winpc'
    $status = "$statusDir\status.txt"
    $installed = Join-Path $env:ProgramFiles 'winpc\winpc-watcher.ps1'
    $oldCopy = Join-Path $env:LOCALAPPDATA 'winpc\winpc-watcher.ps1'
    $claude = 'winpctest'
    $arguments = @($installer, '-WatchUser', $env:USERNAME, '-ClaudeUser', $claude)
    New-LocalUser -Name $claude -NoPassword | Out-Null
    $claudeSid = (Get-LocalUser -Name $claude).SID.Value
    $me = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value

    function Check-Install([string]$Name) {
        # A runner may have no GPU counters or no session, so "unknown" (exit 1) is right there too.
        $r = Invoke-Script $arguments
        $state = ''
        if (Wait-Until 5 { Test-Path $status }) { $state = Read-Field $status 'state' }
        $good = ($r.Code -eq 0 -and $state -match '^(idle|busy)$') -or
                ($r.Code -eq 1 -and $state -eq 'unknown' -and (Test-Says $r.Text 'no idle or busy status within 60 s'))
        Check $Name $good "exit $($r.Code), state '$state': $($r.Text)"
        Write-Host "      exit $($r.Code), state=$state, reason=$(if ($state) { Read-Field $status 'reason' })"
    }

    # An earlier install: its task, its copy in the profile, a folder the user owns, old files
    [void](New-Item -ItemType Directory -Force -Path (Split-Path -Parent $oldCopy))
    [IO.File]::WriteAllText($oldCopy, 'exit 0')
    [void](New-Item -ItemType Directory -Path $statusDir)
    [IO.File]::WriteAllText("$statusDir\status.123.tmp", 'x')
    [IO.File]::WriteAllText($status, "state=idle`nepoch=1`n")
    [void](Register-ScheduledTask -TaskName 'winpc watcher' -Action (New-ScheduledTaskAction -Execute 'cmd.exe' -Argument '/c rem old'))

    [IO.File]::WriteAllText("$statusDir\stray.txt", 'x')
    Check-Refusal 'installer: an unknown file in the status folder' $arguments "holds something that isn't the watcher's (stray.txt)"
    Check 'installer: a refusal changes nothing' ((Test-Path $oldCopy) -and (Test-Path "$statusDir\status.123.tmp") -and -not (Test-Path $installed) -and
        (Get-ScheduledTask -TaskName 'winpc watcher').Actions[0].Execute -eq 'cmd.exe') 'the earlier install was touched'
    Remove-Item -LiteralPath "$statusDir\stray.txt"
    Check-Refusal 'installer: no such account' @($installer, '-WatchUser', $env:USERNAME, '-ClaudeUser', 'nosuchuser') "'nosuchuser' isn't an account"
    Check-Refusal 'installer: the status folder is a link' ($arguments + @('-StatusDir', $(
        [void](New-Item -ItemType Junction -Path 'C:\ProgramData\winpc-link' -Value $statusDir); 'C:\ProgramData\winpc-link'))) 'is a link'

    Check-Install 'installer: over an earlier install'
    Check 'installer: the earlier files are gone' (-not (Test-Path $oldCopy) -and -not (Test-Path "$statusDir\status.123.tmp")) 'some are left'
    Check 'installer: the installed copy' ((Get-FileHash $installed).Hash -eq (Get-FileHash $watcher).Hash) 'differs'

    $want = @('S-1-5-18:FullControl', 'S-1-5-32-544:FullControl', "${me}:ReadAndExecute, Synchronize", "${claudeSid}:ReadAndExecute, Synchronize") | Sort-Object
    foreach ($path in $statusDir, $status) {
        $acl = Get-Acl $path
        $got = @($acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier]) |
                 ForEach-Object { "$($_.IdentityReference.Value):$($_.FileSystemRights)" } | Sort-Object)
        Check "installer: who can access $path" (($got -join ';') -eq ($want -join ';')) "got $($got -join '; '), want $($want -join '; ')"
    }
    $acl = Get-Acl $statusDir
    Check 'installer: the folder inherits nothing' $acl.AreAccessRulesProtected 'it inherits'
    Check 'installer: the folder belongs to Administrators' ($acl.GetOwner([Security.Principal.SecurityIdentifier]).Value -eq 'S-1-5-32-544') $acl.Owner

    $t = Get-ScheduledTask -TaskName 'winpc watcher service'
    Check 'installer: the service task' ($t.Principal.UserId -eq 'SYSTEM' -and @($t.Triggers).Count -eq 2 -and $t.Actions[0].Arguments -match '-StatusDir') ($t.Principal | Out-String)
    $t = Get-ScheduledTask -TaskName 'winpc watcher'
    Check 'installer: the session task' ("$($t.Principal.LogonType)" -eq 'Interactive' -and "$($t.Principal.RunLevel)" -eq 'Limited' -and
        @($t.Triggers).Count -eq 2 -and $t.Actions[0].Arguments -notmatch '-StatusDir') ($t.Principal | Out-String)

    Check 'SYSTEM keeps the status fresh' (Test-Rewritten $status 60) 'the epoch never changed'
    $reason = Read-Field $status 'reason'
    Check "SYSTEM's session query works" ($reason -notmatch 'error: sessions') $reason
    Stop-ScheduledTask -TaskName 'winpc watcher service'
    Check 'the service stops' (Wait-Until 30 { (Get-ScheduledTask -TaskName 'winpc watcher service').State -ne 'Running' }) 'still running'
    Check 'a dead service comes back by itself' (Test-Rewritten $status 150) 'the epoch never changed'

    Check-Install 'installer: rerun'
    $r = Invoke-Script @($installer, '-Uninstall')
    Check 'uninstall' ($r.Code -eq 0) "exit $($r.Code): $($r.Text)"
    Check 'uninstall: nothing is left' (-not (Get-ScheduledTask -TaskName 'winpc watcher*' -ErrorAction SilentlyContinue) -and
        -not (Test-Path $installed) -and @(Get-ChildItem -Force $statusDir).Count -eq 0) 'something is'
}

if ($Install) {
    if (-not $env:CI) { throw "-Install replaces this machine's watcher; it runs only in CI" }
    Test-DeniedOwner
    Test-Installer
}

if ($script:failures -gt 0) { Write-Host "$($script:failures) watcher test(s) failed"; exit 1 }
Write-Host 'all watcher tests passed'
exit 0
