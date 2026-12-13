<#
.SYNOPSIS
winpc availability watcher: writes whether the user is using the PC (busy) or not (idle) to a
status file that winpc reads before it grants a run, whether or not anyone is signed in.

.DESCRIPTION
Runs as two scheduled tasks, which install-winpc-watcher.ps1 registers:

  -Role service  task "winpc watcher service", as SYSTEM from startup. The only writer of
                 status.txt. While anyone is signed in to Windows it passes on the session
                 watcher's report; with nobody signed in there is no game or fullscreen app to
                 find, so it checks the graphics card alone. SYSTEM because the Windows GPU
                 counters aren't readable by an ordinary account that isn't signed in.
  -Role session  task "winpc watcher", unelevated in the user's own session, where the checks
                 below work. It writes only its report, in the user's own %LOCALAPPDATA%\winpc,
                 and can't write the status folder.

So the two never both write the status, with no handover to get wrong at sign-in or sign-out.
The service treats the report as data from an unprivileged process: it accepts only a fresh
report (at most 3 x interval + 30 s old) with a known state. Anything else, a missing report or
a failed session query is state=unknown. The script runs from %ProgramFiles%\winpc, which only
administrators can change, since SYSTEM must not run a script the user's processes can edit.

Every -IntervalSeconds the session watcher checks, and reports busy when any of these holds:

  steam       HKCU:\Software\Valve\Steam RunningAppID is nonzero (a Steam game is running).
  epic        a process runs from an Epic Games install folder (InstallLocation in
              C:\ProgramData\Epic\EpicGamesLauncher\Data\Manifests\*.item).
  gog         a process runs from a GOG game folder (HKLM GOG.com\Games\* "path").
  fullscreen  the foreground window covers its whole monitor (games, fullscreen video); the
              desktop, taskbar and lock screen don't count.
  gpu         a process of this user holds at least -GpuBusyPercent of a GPU engine
              (\GPU Engine(*)\Utilization Percentage). Only this user's processes count, so
              the claude user's runs never make the PC look busy. These Windows counters are
              used instead of nvidia-smi because under WDDM (the normal Windows driver mode
              for a GeForce card) nvidia-smi reports no per-process utilization, only memory,
              so it can't tell the user's game from the claude user's run.

With nobody signed in, the service makes only the gpu check, and there every process counts
except the claude user's and virtual machines' (WSL runs), so claude's runs don't preempt
themselves. A process over the threshold whose owner can't be read is an error.

A detector that fails (missing permissions, Add-Type blocked, counters unavailable) fails
closed: unless another detector already says busy, the state is unknown, which winpc refuses
like a stale file, and the reason names it ("error: <detector>: <message>") so `winpc status`
shows what to fix.

Known limitations:
  - Elevated (run-as-admin) processes: their paths and owners aren't readable unelevated, so
    an elevated game is caught only by Steam's flag or the fullscreen check, not by its
    install folder or its GPU use.
  - The GPU counters' names are English; on a Windows set to another display language the
    gpu detector fails, and the state stays unknown until that's fixed.
  - Only the watched user's session is checked. With another account signed in too (switch user),
    that account's games and GPU use aren't seen, and the state can be idle.
    With only another account signed in, there is no report, so the state is unknown.
  - A game shows up in status.txt up to about 5 s after the session watcher reports it.
  - Unknown (or stale) mid-run doesn't stop a run already going; only busy does.

The status file (UTF-8 without BOM, written atomically, LF line endings) is what winpc parses:

  state=idle|busy|unknown
  reason=<detectors that fired, "; "-separated, then errors; when idle "none", or "nobody signed
         in, graphics card only">
  updated=<ISO 8601 local time with offset>
  epoch=<Unix seconds>
  interval=<IntervalSeconds>

The report has the same format. winpc treats a status older than 3 x interval + 30 s as stale
(unknown), so stopping the service refuses grants rather than granting them.

.PARAMETER Role
session or service, as above. Required except with -SelfTest.

.PARAMETER ReportFile
The session watcher's report: written by -Role session, read by -Role service.

.PARAMETER StatusDir
-Role service only: the folder for status.txt; the claude user needs read access (the installer
sets it).

.PARAMETER ClaudeSid
-Role service only: SID of the account winpc logs in as, whose GPU use doesn't count.

.PARAMETER IntervalSeconds
Seconds between checks. Give both roles the same value.

.PARAMETER GpuBusyPercent
GPU engine utilization (percent) at which one process makes the PC busy.

.PARAMETER GpuCounter
The performance counter path the gpu detector samples (override only for the manual check of a
failing detector).

.PARAMETER Once
Check once, print the result and exit without writing any file (for manual checks; safe while
the tasks run).

.PARAMETER SelfTest
Run the tests of the pure functions and the file writes (in a temp folder) and exit 0 when all
pass, 1 otherwise.

.NOTES
Windows PowerShell 5.1 syntax (the version every Windows 10/11 has). -SelfTest covers the pure
logic and the file writes. test_winpc_watcher.ps1 runs it, both roles and, on CI's Windows
runner, the installer. This list covers the rest on the PC. S = powershell -ExecutionPolicy Bypass -File
"C:\Program Files\winpc\winpc-watcher.ps1", in the user's own session:

  1. S -SelfTest                                       -> "all passed", exit code 0.
  2. Nothing open: S -Role session -Once               -> state=idle, reason=none. An "error:"
                                                          there would leave the PC permanently
                                                          unknown while the user is signed in.
  3. Start a Steam game; the same                      -> busy, reason has "steam: app <id>".
  4. Start an Epic game (and a GOG game if installed)  -> busy, "epic: <exe>" / "gog: <exe>".
  5. Play a video fullscreen in a browser              -> busy, "fullscreen: <process>".
  6. With a GPU-heavy app windowed (e.g. a benchmark)  -> busy, "gpu: <process> <n>%".
  7. While idle, keep the GPU above 50% as the claude user for a few minutes, once with
     `winpc run native` and once with `winpc run wsl` -> stays idle (not "gpu"), no preemption.
     Repeat both with nobody signed in. The wsl run matters most there: which account owns WSL's
     GPU use is an assumption (Test-OwnerCounts). If it is wrong, the run preempts itself
     ("gpu: vmmem...") or the state goes unknown.
  8. After install: winpc status on the Mac, twice, a minute apart -> watcher idle, age under
                                                          the interval both times.
  9. Sign out; winpc status after 30 s, and again after 5 min -> idle, "nobody signed in".
 10. Restart and don't sign in; winpc status           -> the same. (If Windows signs the user
                                                          in by itself and locks, "none".)
 11. Sign in, start a game; winpc status within 30 s   -> busy. Before the first report it may
                                                          say unknown.
 12. End the "winpc watcher" task in Task Scheduler    -> running again within a minute. Disable
                                                          it first: unknown after
                                                          3 x interval + 30 s. Enable it again.
 13. S -Role session -Once -GpuCounter '\No Such(*)\Counter' -> unknown, "error: gpu: ...".
 14. As the claude user (ssh in): create a file in the status folder, e.g.
     cmd /c "echo x > C:\ProgramData\winpc\x.txt"      -> Access is denied; `type` of
                                                          status.txt works.
#>
[CmdletBinding()]
param(
    [ValidateSet('session', 'service')][string]$Role,
    [string]$ReportFile,
    [string]$StatusDir,
    [string]$ClaudeSid,
    [ValidateRange(2, 3600)][int]$IntervalSeconds = 15,
    [ValidateRange(1, 100)][int]$GpuBusyPercent = 50,
    [string]$GpuCounter = '\GPU Engine(*)\Utilization Percentage',
    [switch]$Once,
    [switch]$SelfTest
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------------- pure functions (self-tested)

function Test-PathUnderFolder {
    # True when $Path is inside one of $Folders (case-insensitive, whole path components).
    param([string]$Path, [string[]]$Folders)
    if ([string]::IsNullOrEmpty($Path)) { return $false }
    $p = $Path.Replace('/', '\').ToLowerInvariant()
    foreach ($f in $Folders) {
        if ([string]::IsNullOrEmpty($f)) { continue }
        $d = $f.Replace('/', '\').TrimEnd('\').ToLowerInvariant()
        if ($d.Length -lt 3) { continue }   # never treat a drive root as a game folder
        if ($p.StartsWith($d + '\')) { return $true }
    }
    return $false
}

function Get-EpicInstallLocations {
    # InstallLocation of each Epic manifest (*.item JSON text); unparsable ones are skipped.
    param([string[]]$ManifestTexts)
    $out = @()
    foreach ($t in $ManifestTexts) {
        try { $j = $t | ConvertFrom-Json } catch { continue }
        if ($null -ne $j -and $j.PSObject.Properties['InstallLocation'] -and $j.InstallLocation) {
            $out += [string]$j.InstallLocation
        }
    }
    return , $out
}

function Test-RectCoversMonitor {
    # True when a window rectangle covers the monitor rectangle (each has Left, Top, Right, Bottom).
    param($Window, $Monitor)
    return ($Window.Left -le $Monitor.Left -and $Window.Top -le $Monitor.Top -and
            $Window.Right -ge $Monitor.Right -and $Window.Bottom -ge $Monitor.Bottom)
}

function Test-IgnoredWindowClass {
    # Shell windows that cover the screen without the user being in a fullscreen app.
    param([string]$ClassName)
    return @('Progman', 'WorkerW', 'Shell_TrayWnd', 'Shell_SecondaryTrayWnd',
             'Windows.UI.Core.CoreWindow', 'LockScreenControllerProxyWindow') -contains $ClassName
}

function Get-GpuHogs {
    # From GPU Engine counter samples (each has Path and CookedValue, as PerformanceCounterSample does), the pids whose busiest engine
    # type (utilization summed over that type's engines) reaches $Threshold, as objects with
    # Pid and Percent, busiest first.
    param($Samples, [double]$Threshold)
    $sum = @{}
    foreach ($s in $Samples) {
        if ($s.Path -notmatch 'pid_(\d+)_.*engtype_([^)\\]+)') { continue }
        $key = $Matches[1] + '|' + $Matches[2]
        if (-not $sum.ContainsKey($key)) { $sum[$key] = 0.0 }
        $sum[$key] += [double]$s.CookedValue
    }
    $best = @{}
    foreach ($k in $sum.Keys) {
        $procId = [int]($k.Split('|')[0])
        if (-not $best.ContainsKey($procId) -or $sum[$k] -gt $best[$procId]) { $best[$procId] = $sum[$k] }
    }
    $out = @()
    foreach ($procId in $best.Keys) {
        if ($best[$procId] -ge $Threshold) {
            $out += New-Object psobject -Property @{ Pid = $procId; Percent = [math]::Round($best[$procId]) }
        }
    }
    return , @($out | Sort-Object -Property Percent -Descending)
}

function New-DetectorResult {
    param([string]$Name, [bool]$Busy = $false, [string]$Reason = '', [string]$ErrorText = '')
    return New-Object psobject -Property @{ Name = $Name; Busy = $Busy; Reason = $Reason; ErrorText = $ErrorText }
}

function Get-Verdict {
    # Combines detector results: busy when any detector is busy; otherwise unknown (fail closed)
    # when any detector failed; otherwise idle.
    param($Results)
    $reasons = @(); $errors = @()
    foreach ($r in $Results) {
        if ($r.Busy) { $reasons += ($r.Name + ': ' + $r.Reason) }
        if ($r.ErrorText) { $errors += ('error: ' + $r.Name + ': ' + $r.ErrorText) }
    }
    $state = 'idle'
    if ($reasons.Count -gt 0) { $state = 'busy' } elseif ($errors.Count -gt 0) { $state = 'unknown' }
    $all = $reasons + $errors
    $reason = 'none'
    if ($all.Count -gt 0) { $reason = $all -join '; ' }
    return New-Verdict $state $reason
}

function Test-ProcessAlive([int]$ProcId) {
    # Only "no such process" is false; any other failure throws.
    try { [Diagnostics.Process]::GetProcessById($ProcId).Dispose(); return $true }
    catch [ArgumentException] { return $false }
}

function New-ProcessOwner {
    # A process's Name, owner Sid ('' when not known) and Denied, from what WMI's GetOwnerSid gave:
    # an object with ReturnValue and Sid, or nothing when the call itself failed. Denied (return
    # value 2) is the normal answer for another account's process; anything else is a failure.
    param([string]$Name, $Result)
    $sid = ''; $denied = $false
    if ($Result) {
        if ($Result.ReturnValue -eq 0) { $sid = [string]$Result.Sid }
        $denied = ($Result.ReturnValue -eq 2)
    }
    return New-Object psobject -Property @{ Name = $Name; Sid = $sid; Denied = $denied }
}

function Get-GpuResult {
    # The gpu detector's result for the processes over the threshold. $Owner returns a pid's
    # New-ProcessOwner, or nothing; $Alive whether the pid still runs. A process that can't be
    # looked up is skipped only if it has exited: otherwise it is an error, so the state is unknown
    # rather than idle. The others are still checked, since busy wins over an error.
    param($Hogs, [string]$Role, [string]$UserSid, [string]$ClaudeSid, [scriptblock]$Owner, [scriptblock]$Alive)
    $busy = @(); $errors = @()
    foreach ($hog in $Hogs) {
        try {
            $p = & $Owner $hog.Pid
            if ($p -and $p.Sid) {
                if (Test-OwnerCounts $Role $p.Sid $UserSid $ClaudeSid) { $busy += ($p.Name + ' ' + $hog.Percent + '%') }
                continue
            }
            # In the session, denied means another account. SYSTEM may read every owner.
            if ($p -and $p.Denied -and $Role -eq 'session') { continue }
            if (-not (& $Alive $hog.Pid)) { continue }
            if ($p) { $errors += "can't read the owner of $($p.Name) ($($hog.Percent)%)" }
            else { $errors += "can't look up process $($hog.Pid) ($($hog.Percent)%): is WMI working?" }
        } catch { $errors += $_.Exception.Message }
    }
    return New-DetectorResult 'gpu' ($busy.Count -gt 0) ($busy -join ',') ($errors -join ', ')
}

function New-Verdict([string]$State, [string]$Reason) {
    return New-Object psobject -Property @{ State = $State; Reason = $Reason }
}

function Test-OwnerCounts {
    # Whether a GPU-heavy process owned by $Sid makes the PC busy. In the user's session only the
    # user's own do; with nobody signed in, all but the claude user's and virtual machines'
    # (S-1-5-83-*, assumed to own WSL's GPU use: manual check 7).
    param([string]$Role, [string]$Sid, [string]$UserSid, [string]$ClaudeSid)
    if ($Role -eq 'session') { return ($Sid -eq $UserSid) }
    return ($Sid -ne $ClaudeSid -and -not $Sid.StartsWith('S-1-5-83-'))
}

function Get-ReportVerdict {
    # The verdict in the session watcher's report, or unknown unless it is valid and fresh.
    # $Interval is the service's own: the report can't choose how long it stays fresh.
    param([string]$Text, [long]$NowEpoch, [int]$Interval)
    $f = @{}
    foreach ($line in $Text.Split("`n")) {
        $i = $line.IndexOf('=')
        if ($i -gt 0) { $f[$line.Substring(0, $i)] = $line.Substring($i + 1).Trim() }
    }
    if (@('idle', 'busy', 'unknown') -cnotcontains $f['state'] -or "$($f['epoch'])" -notmatch '^[0-9]{1,12}$') {
        return New-Verdict 'unknown' 'error: report: not a valid report from the signed-in watcher'
    }
    $age = $NowEpoch - [long]$f['epoch']
    $limit = 3 * $Interval + 30
    if ($age -gt $limit -or $age -lt -$limit) {
        return New-Verdict 'unknown' "error: report: the signed-in watcher's report is ${age}s old (limit ${limit}s): is the task 'winpc watcher' running?"
    }
    return New-Verdict $f['state'] "$($f['reason'])"
}

function Get-ServiceVerdict {
    # What the service writes. $SignedIn returns whether anyone is signed in, $Report the session
    # watcher's report and $Gpu a detector result; one that throws makes the state unknown.
    param([scriptblock]$SignedIn, [scriptblock]$Report, [scriptblock]$Gpu, [long]$NowEpoch, [int]$Interval)
    $what = 'sessions'
    try {
        if (& $SignedIn) {
            $what = 'report'
            $v = Get-ReportVerdict (& $Report) $NowEpoch $Interval
        } else {
            $what = 'gpu'
            $v = Get-Verdict @(& $Gpu)
            if ($v.State -eq 'idle') { $v.Reason = 'nobody signed in, graphics card only' }
        }
        return $v
    } catch {
        return New-Verdict 'unknown' ('error: ' + $what + ': ' + $_.Exception.Message)
    }
}

function Format-StatusText {
    # The status file's content; $Now is a DateTimeOffset.
    param([string]$State, [string]$Reason, [DateTimeOffset]$Now, [int]$Interval)
    $oneLine = ($Reason -replace '[\x00-\x1f\x7f]+', ' ').Trim()
    if (-not $oneLine) { $oneLine = 'none' }
    return ("state={0}`nreason={1}`nupdated={2}`nepoch={3}`ninterval={4}`n" -f
            $State, $oneLine, $Now.ToString('yyyy-MM-ddTHH:mm:sszzz', [Globalization.CultureInfo]::InvariantCulture), $Now.ToUnixTimeSeconds(), $Interval)
}

# ---------------------------------------------------------------- file writes (self-tested)

function Write-FileAtomic([string]$Path, [string]$Text) {
    # Readers see the old or the new text, never a part. Each file has one writer, so the temp name
    # is fixed and a killed writer leaves at most one behind.
    $tmp = $Path + '.tmp'
    [IO.File]::WriteAllText($tmp, $Text, (New-Object System.Text.UTF8Encoding $false))
    for ($try = 1; ; $try++) {
        try {
            # [NullString]::Value, not $null: PowerShell passes $null to a .NET string parameter as
            # "", which Replace rejects as a backup path, so every write after the first would fail.
            if (Test-Path $Path) { [IO.File]::Replace($tmp, $Path, [NullString]::Value) }
            else { [IO.File]::Move($tmp, $Path) }
            return
        } catch {
            # a reader (winpc's `type`) can hold the file open for a moment
            if ($try -ge 5) { throw }
            Start-Sleep -Milliseconds 200
        }
    }
}

function Lock-Writer([string]$Path) {
    # Holds $Path.lock open for as long as the process lives, so each file has one writer even if
    # the script is also started by hand. Windows drops it when the process dies.
    try { return [IO.File]::Open($Path + '.lock', 'OpenOrCreate', 'ReadWrite', 'None') }
    catch { throw "can't lock $Path, another watcher is probably writing it: $($_.Exception.Message)" }
}

# ---------------------------------------------------------------- self test

function Invoke-SelfTest {
    $script:fails = 0
    function Check([string]$Name, $Got, $Want) {
        if ("$Got" -ceq "$Want") { Write-Host "ok $Name" }
        else { Write-Host "FAIL $Name`n  got:  $Got`n  want: $Want"; $script:fails++ }
    }
    $games = @('C:\Games\Foo', 'D:/Epic/Bar\')
    Check 'path inside' (Test-PathUnderFolder 'C:\Games\Foo\bin\foo.exe' $games) $true
    Check 'path case-insensitive' (Test-PathUnderFolder 'c:\games\FOO\foo.exe' $games) $true
    Check 'path sibling prefix' (Test-PathUnderFolder 'C:\Games\FooBar\x.exe' $games) $false
    Check 'path slashes, trailing sep' (Test-PathUnderFolder 'D:\Epic\Bar\Win64\b.exe' $games) $true
    Check 'path folder itself' (Test-PathUnderFolder 'C:\Games\Foo' $games) $false
    Check 'path null' (Test-PathUnderFolder $null $games) $false
    Check 'path drive root ignored' (Test-PathUnderFolder 'C:\x.exe' @('C:\')) $false

    $epic = Get-EpicInstallLocations @('{"DisplayName":"A","InstallLocation":"C:\\Program Files\\Epic Games\\A"}',
                                       'not json', '{"DisplayName":"B"}', '{"InstallLocation":""}')
    Check 'epic count' $epic.Count 1
    Check 'epic location' $epic[0] 'C:\Program Files\Epic Games\A'
    Check 'epic none' (Get-EpicInstallLocations @()).Count 0

    $mon = New-Object psobject -Property @{ Left = 0; Top = 0; Right = 2560; Bottom = 1440 }
    $r = { param([int]$l, [int]$t, [int]$rr, [int]$b) New-Object psobject -Property @{ Left = $l; Top = $t; Right = $rr; Bottom = $b } }
    Check 'rect exact' (Test-RectCoversMonitor (& $r 0 0 2560 1440) $mon) $true
    Check 'rect larger (borderless)' (Test-RectCoversMonitor (& $r -8 -8 2568 1448) $mon) $true
    Check 'rect maximized window' (Test-RectCoversMonitor (& $r 0 0 2560 1400) $mon) $false
    $mon2 = New-Object psobject -Property @{ Left = 2560; Top = 0; Right = 4480; Bottom = 1080 }
    Check 'rect second monitor' (Test-RectCoversMonitor (& $r 2560 0 4480 1080) $mon2) $true
    Check 'rect other monitor' (Test-RectCoversMonitor (& $r 0 0 2560 1440) $mon2) $false

    Check 'class desktop' (Test-IgnoredWindowClass 'WorkerW') $true
    Check 'class game' (Test-IgnoredWindowClass 'UnrealWindow') $false

    $s = { param($p, $v) New-Object psobject -Property @{ Path = $p; CookedValue = $v } }
    $samples = @(
        (& $s '\\pc\gpu engine(pid_100_luid_0x0_0x1_phys_0_eng_0_engtype_3d)\utilization percentage' 40),
        (& $s '\\pc\gpu engine(pid_100_luid_0x0_0x1_phys_0_eng_1_engtype_3d)\utilization percentage' 30),
        (& $s '\\pc\gpu engine(pid_100_luid_0x0_0x1_phys_0_eng_5_engtype_copy)\utilization percentage' 90),
        (& $s '\\pc\gpu engine(pid_200_luid_0x0_0x1_phys_0_eng_0_engtype_3d)\utilization percentage' 49.4),
        (& $s '\\pc\gpu engine(pid_300_luid_0x0_0x1_phys_0_eng_2_engtype_compute_0)\utilization percentage' 75),
        (& $s '\\pc\gpu engine(garbage)\utilization percentage' 99))
    $hogs = Get-GpuHogs $samples 50
    Check 'gpu hog count' $hogs.Count 2
    Check 'gpu hog order' (($hogs | ForEach-Object { "$($_.Pid):$($_.Percent)" }) -join ',') '100:90,300:75'
    Check 'gpu none' (Get-GpuHogs @() 50).Count 0

    $v = Get-Verdict @((New-DetectorResult 'steam'), (New-DetectorResult 'gpu'))
    Check 'verdict idle' "$($v.State)|$($v.Reason)" 'idle|none'
    $v = Get-Verdict @((New-DetectorResult 'steam' $true 'app 570'), (New-DetectorResult 'fullscreen' $true 'game.exe'))
    Check 'verdict busy' "$($v.State)|$($v.Reason)" 'busy|steam: app 570; fullscreen: game.exe'
    $v = Get-Verdict @((New-DetectorResult 'gpu' $false '' 'counters unavailable'), (New-DetectorResult 'steam'))
    Check 'verdict failed detector is unknown' "$($v.State)|$($v.Reason)" 'unknown|error: gpu: counters unavailable'
    $v = Get-Verdict @((New-DetectorResult 'gog' $false '' 'denied'), (New-DetectorResult 'epic' $true 'a.exe'))
    Check 'verdict busy wins over a failure' "$($v.State)|$($v.Reason)" 'busy|epic: a.exe; error: gog: denied'

    $now = New-Object DateTimeOffset 2026, 11, 1, 12, 30, 5, ([TimeSpan]::FromHours(-5))
    Check 'status text' (Format-StatusText 'busy' "a`r`nb" $now 15) "state=busy`nreason=a b`nupdated=2026-11-01T12:30:05-05:00`nepoch=1793554205`ninterval=15`n"
    Check 'status text empty reason' ((Format-StatusText 'idle' '' $now 15).Split("`n")[1]) 'reason=none'

    Check 'owner session: own' (Test-OwnerCounts 'session' 'S-1-5-21-1-1001' 'S-1-5-21-1-1001' '') $true
    Check 'owner session: other' (Test-OwnerCounts 'session' 'S-1-5-21-1-1002' 'S-1-5-21-1-1001' '') $false
    Check 'owner service: claude' (Test-OwnerCounts 'service' 'S-1-5-21-1-1002' 'S-1-5-18' 'S-1-5-21-1-1002') $false
    Check 'owner service: WSL' (Test-OwnerCounts 'service' 'S-1-5-83-1-2' 'S-1-5-18' 'S-1-5-21-1-1002') $false
    Check 'owner service: user' (Test-OwnerCounts 'service' 'S-1-5-21-1-1001' 'S-1-5-18' 'S-1-5-21-1-1002') $true
    Check 'owner service: system' (Test-OwnerCounts 'service' 'S-1-5-18' 'S-1-5-18' 'S-1-5-21-1-1002') $true

    $hog = @(New-Object psobject -Property @{ Pid = 7; Percent = 90 })
    $runs = { $true }; $exited = { $false }
    $none = { }
    $answer = { param([int]$Code, [string]$Sid) New-Object psobject -Property @{ ReturnValue = $Code; Sid = $Sid } }
    $by = { param([string]$Sid) New-ProcessOwner 'x.exe' (& $answer 0 $Sid) }
    $gpu = {
        param([string]$AsRole, [scriptblock]$OwnerOf, [scriptblock]$IsAlive)
        $d = Invoke-Detector 'gpu' { Get-GpuResult $hog $AsRole 'S-1-5-21-1-1001' 'S-1-5-21-1-1002' $OwnerOf $IsAlive }
        "$($d.Busy)|$($d.Reason)|$($d.ErrorText)"
    }
    foreach ($as in 'service', 'session') {
        Check "gpu ${as}: failed process lookup is an error" (& $gpu $as $none $runs) "False||can't look up process 7 (90%): is WMI working?"
        Check "gpu ${as}: exited process is skipped" (& $gpu $as $none $exited) 'False||'
        Check "gpu ${as}: failed liveness check is an error" (& $gpu $as $none { throw 'denied' }) 'False||denied'
        Check "gpu ${as}: the user's process is busy" (& $gpu $as { & $by 'S-1-5-21-1-1001' } $runs) 'True|x.exe 90%|'
        Check "gpu ${as}: claude's process isn't" (& $gpu $as { & $by 'S-1-5-21-1-1002' } $runs) 'False||'
    }
    $denied = { New-ProcessOwner 'x.exe' (& $answer 2 '') }
    Check 'gpu service: denied owner is an error' (& $gpu 'service' $denied $runs) "False||can't read the owner of x.exe (90%)"
    Check 'gpu session: denied owner is another account' (& $gpu 'session' $denied $runs) 'False||'
    foreach ($as in 'service', 'session') {
        Check "gpu ${as}: failed owner call is an error" (& $gpu $as { New-ProcessOwner 'x.exe' $null } $runs) "False||can't read the owner of x.exe (90%)"
        Check "gpu ${as}: other owner failure is an error" (& $gpu $as { New-ProcessOwner 'x.exe' (& $answer 8 '') } $runs) "False||can't read the owner of x.exe (90%)"
    }
    # Busy wins over another process's failed lookup, whichever comes first
    $game = New-Object psobject -Property @{ Pid = 1; Percent = 95 }
    $lost = New-Object psobject -Property @{ Pid = 2; Percent = 60 }
    $byPid = { param($id) if ($id -eq 1) { & $by 'S-1-5-21-1-1001' } }
    foreach ($both in @($game, $lost), @($lost, $game)) {
        foreach ($as in 'service', 'session') {
            $v = Get-Verdict @(Get-GpuResult $both $as 'S-1-5-21-1-1001' 'S-1-5-21-1-1002' $byPid $runs)
            Check "gpu ${as}: busy survives a failed lookup ($($both[0].Pid) first)" "$($v.State)|$($v.Reason)" "busy|gpu: x.exe 95%; error: gpu: can't look up process 2 (60%): is WMI working?"
        }
    }
    $v = Get-ServiceVerdict { $false } { throw 'must not be called' } {
        Get-GpuResult $hog 'service' 'S-1-5-18' 'S-1-5-21-1-1002' $none $runs } 1000 15
    Check 'signed out: failed process lookup is unknown' $v.State 'unknown'
    Check 'alive: this process' (Test-ProcessAlive $PID) $true
    Check 'alive: no such process' (Test-ProcessAlive ([int]::MaxValue)) $false

    # The service, at epoch 1000 with interval 15 (reports are fresh for 75 s)
    $rep = { param([string]$state, [int]$epoch) "state=$state`nreason=r`nupdated=x`nepoch=$epoch`ninterval=3600`n" }
    $show = { param($v) "$($v.State)|$($v.Reason)" }
    $no = { $false }; $yes = { $true }
    $never = { throw 'must not be called' }
    $gpuIdle = { New-DetectorResult 'gpu' }
    $v = Get-ServiceVerdict $no $never $gpuIdle 1000 15
    Check 'signed out: idle without a report' (& $show $v) 'idle|nobody signed in, graphics card only'
    $v = Get-ServiceVerdict $no $never { New-DetectorResult 'gpu' $true 'x.exe 80%' } 1000 15
    Check 'signed out: gpu busy' (& $show $v) 'busy|gpu: x.exe 80%'
    $v = Get-ServiceVerdict $no $never { throw 'no samples' } 1000 15
    Check 'signed out: failed gpu check is unknown' (& $show $v) 'unknown|error: gpu: no samples'
    $v = Get-ServiceVerdict { throw 'denied' } $never $never 1000 15
    Check 'failed session query is unknown' (& $show $v) 'unknown|error: sessions: denied'
    foreach ($state in 'idle', 'busy', 'unknown') {
        $v = Get-ServiceVerdict $yes { & $rep $state 990 } $never 1000 15
        Check "signed in: passes on $state" (& $show $v) "$state|r"
    }
    $v = Get-ServiceVerdict $yes { throw 'no file' } $never 1000 15
    Check 'signed in: missing report is unknown, never gpu only' (& $show $v) 'unknown|error: report: no file'
    $v = Get-ServiceVerdict $yes { & $rep 'idle' 925 } $never 1000 15
    Check 'signed in: report at the age limit' $v.State 'idle'
    $v = Get-ServiceVerdict $yes { & $rep 'idle' 924 } $never 1000 15
    Check 'signed in: stale report is unknown, whatever interval it claims' $v.State 'unknown'
    $v = Get-ServiceVerdict $yes { & $rep 'idle' 1076 } $never 1000 15
    Check 'signed in: report from the future is unknown' $v.State 'unknown'
    foreach ($bad in '', 'junk', "state=IDLE`nepoch=1000", "state=idle`nepoch=", "state=idle`nepoch=-5") {
        Check "bad report '$($bad -replace "`n", ' ')' is unknown" (Get-ReportVerdict $bad 1000 15).State 'unknown'
    }

    $dir = Join-Path ([IO.Path]::GetTempPath()) ('winpc-selftest-' + [Guid]::NewGuid().ToString('N'))
    [void](New-Item -ItemType Directory -Path $dir)
    try {
        $f = Join-Path $dir 'status.txt'
        foreach ($text in 'one', 'two', 'three') {   # the first write moves, later ones replace
            $got = ''
            try { Write-FileAtomic $f $text; $got = [IO.File]::ReadAllText($f) } catch { $got = $_.Exception.Message }
            Check "write $text" $got $text
        }
        Check 'write leaves no temp file' @(Get-ChildItem -Path $dir).Count 1
        $lock = Lock-Writer $f
        $second = 'allowed'
        try { (Lock-Writer $f).Dispose() } catch { $second = 'refused' }
        Check 'second writer' $second 'refused'
        $lock.Dispose()
    } finally { Remove-Item -Recurse -Force $dir }

    if ($script:fails -eq 0) { Write-Host 'all passed' } else { Write-Host "$($script:fails) failed" }
}

# ---------------------------------------------------------------- detectors (need Windows)

function Get-UserProcesses {
    # This session's processes with a readable path (other users' paths aren't readable).
    return @(Get-Process | Where-Object { $_.Path })
}

function Test-Steam {
    $key = 'HKCU:\Software\Valve\Steam'
    if (-not (Test-Path $key)) { return New-DetectorResult 'steam' }
    $p = Get-ItemProperty -Path $key
    if ($p.PSObject.Properties['RunningAppID'] -and [int64]$p.RunningAppID -ne 0) {
        return New-DetectorResult 'steam' $true ('app ' + $p.RunningAppID)
    }
    return New-DetectorResult 'steam'
}

function Test-ProcessesUnder([string]$Name, [string[]]$Folders, $Processes) {
    if ($Folders.Count -eq 0) { return New-DetectorResult $Name }
    $hits = @($Processes | Where-Object { Test-PathUnderFolder $_.Path $Folders } |
              ForEach-Object { $_.ProcessName + '.exe' } | Sort-Object -Unique)
    if ($hits.Count -gt 0) { return New-DetectorResult $Name $true ($hits -join ',') }
    return New-DetectorResult $Name
}

function Test-Epic($Processes) {
    $dir = 'C:\ProgramData\Epic\EpicGamesLauncher\Data\Manifests'
    if (-not (Test-Path $dir)) { return New-DetectorResult 'epic' }
    $texts = @(Get-ChildItem -Path $dir -Filter '*.item' -File |
               ForEach-Object { [IO.File]::ReadAllText($_.FullName) })
    return Test-ProcessesUnder 'epic' (Get-EpicInstallLocations $texts) $Processes
}

function Test-Gog($Processes) {
    $folders = @()
    foreach ($key in 'HKLM:\SOFTWARE\WOW6432Node\GOG.com\Games', 'HKLM:\SOFTWARE\GOG.com\Games') {
        if (-not (Test-Path $key)) { continue }
        foreach ($g in Get-ChildItem -Path $key) {
            $p = Get-ItemProperty -Path $g.PSPath
            if ($p.PSObject.Properties['path'] -and $p.path) { $folders += [string]$p.path }
        }
    }
    return Test-ProcessesUnder 'gog' $folders $Processes
}

$script:user32Loaded = $false
function Initialize-User32 {
    if ($script:user32Loaded) { return }
    Add-Type -Namespace WinpcWatcher -Name User32 -MemberDefinition @'
[StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left, Top, Right, Bottom; }
[StructLayout(LayoutKind.Sequential)] public struct MONITORINFO { public int cbSize; public RECT rcMonitor; public RECT rcWork; public uint dwFlags; }
[DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
[DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr hWnd, out RECT rect);
[DllImport("user32.dll")] public static extern IntPtr MonitorFromWindow(IntPtr hWnd, uint flags);
[DllImport("user32.dll")] public static extern bool GetMonitorInfo(IntPtr hMonitor, ref MONITORINFO info);
[DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetClassName(IntPtr hWnd, System.Text.StringBuilder name, int max);
[DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint pid);
[DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
'@
    # Physical pixels for both rectangles, whatever the display scaling.
    [void][WinpcWatcher.User32]::SetProcessDPIAware()
    $script:user32Loaded = $true
}

function Test-Fullscreen {
    Initialize-User32
    $h = [WinpcWatcher.User32]::GetForegroundWindow()
    if ($h -eq [IntPtr]::Zero) { return New-DetectorResult 'fullscreen' }
    $sb = New-Object System.Text.StringBuilder 256
    [void][WinpcWatcher.User32]::GetClassName($h, $sb, $sb.Capacity)
    if (Test-IgnoredWindowClass $sb.ToString()) { return New-DetectorResult 'fullscreen' }
    $wr = New-Object WinpcWatcher.User32+RECT
    if (-not [WinpcWatcher.User32]::GetWindowRect($h, [ref]$wr)) { return New-DetectorResult 'fullscreen' }
    $mi = New-Object WinpcWatcher.User32+MONITORINFO
    $mi.cbSize = [Runtime.InteropServices.Marshal]::SizeOf($mi)
    $mon = [WinpcWatcher.User32]::MonitorFromWindow($h, 2)   # MONITOR_DEFAULTTONEAREST
    if (-not [WinpcWatcher.User32]::GetMonitorInfo($mon, [ref]$mi)) { return New-DetectorResult 'fullscreen' }
    if (-not (Test-RectCoversMonitor $wr $mi.rcMonitor)) { return New-DetectorResult 'fullscreen' }
    $procId = [uint32]0
    [void][WinpcWatcher.User32]::GetWindowThreadProcessId($h, [ref]$procId)
    $name = 'pid ' + $procId
    $proc = Get-Process -Id $procId -ErrorAction SilentlyContinue
    if ($proc) { $name = $proc.ProcessName + '.exe' }
    return New-DetectorResult 'fullscreen' $true $name
}

function Get-ProcessOwner([int]$ProcId) {
    # The process's New-ProcessOwner, or nothing when WMI gives no such process, which is also what
    # a failing WMI gives.
    $cim = Get-CimInstance -ClassName Win32_Process -Filter ('ProcessId = ' + $ProcId) -ErrorAction SilentlyContinue
    if (-not $cim) { return }
    return New-ProcessOwner $cim.Name (Invoke-CimMethod -InputObject $cim -MethodName GetOwnerSid -ErrorAction SilentlyContinue)
}

function Test-Gpu([int]$Threshold) {
    # Samples of processes that exit mid-sample raise non-terminating errors; only no data at
    # all (counters missing, e.g. a non-English counter name) is a failure.
    $set = Get-Counter -Counter $GpuCounter -ErrorAction SilentlyContinue
    if (-not $set) { throw "no samples from $GpuCounter" }
    $userSid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    return Get-GpuResult (Get-GpuHogs $set.CounterSamples $Threshold) $Role $userSid $ClaudeSid `
        { param($id) Get-ProcessOwner $id } { param($id) Test-ProcessAlive $id }
}

function Invoke-Detector([string]$Name, [scriptblock]$Block) {
    try { return & $Block }
    catch { return New-DetectorResult $Name $false '' (($_.Exception.Message -replace '[\r\n]+', ' ').Trim()) }
}

$script:wtsLoaded = $false
function Test-AnyoneSignedIn {
    # True when any Windows session, active, locked or disconnected, belongs to a user. The
    # sign-in screen's session has no user name, and ssh and service logons have no session.
    if (-not $script:wtsLoaded) {
        Add-Type -Namespace WinpcWatcher -Name Wts -MemberDefinition @'
[StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)] public struct SESSION_INFO { public int Id; public IntPtr Name; public int State; }
[DllImport("wtsapi32.dll", EntryPoint = "WTSEnumerateSessionsW", SetLastError = true)] public static extern bool Enumerate(IntPtr server, int reserved, int version, out IntPtr sessions, out int count);
[DllImport("wtsapi32.dll", EntryPoint = "WTSQuerySessionInformationW", SetLastError = true)] public static extern bool Query(IntPtr server, int id, int infoClass, out IntPtr buffer, out int bytes);
[DllImport("wtsapi32.dll", EntryPoint = "WTSFreeMemory")] public static extern void Free(IntPtr memory);
public static bool AnyUser() {
    IntPtr sessions; int count;
    if (!Enumerate(IntPtr.Zero, 0, 1, out sessions, out count)) throw new System.ComponentModel.Win32Exception();
    try {
        for (int i = 0; i < count; i++) {
            SESSION_INFO s = (SESSION_INFO)Marshal.PtrToStructure(new IntPtr(sessions.ToInt64() + (long)i * Marshal.SizeOf(typeof(SESSION_INFO))), typeof(SESSION_INFO));
            if (s.State == 6) continue;   // WTSListen: a remote desktop listener, never a user's session
            IntPtr name; int bytes;
            if (!Query(IntPtr.Zero, s.Id, 5, out name, out bytes)) throw new System.ComponentModel.Win32Exception();   // 5 = WTSUserName
            try { if (!string.IsNullOrEmpty(Marshal.PtrToStringUni(name))) return true; } finally { Free(name); }
        }
        return false;
    } finally { Free(sessions); }
}
'@
        $script:wtsLoaded = $true
    }
    return [WinpcWatcher.Wts]::AnyUser()
}

function Read-Report([string]$Path) {
    # Shares everything, so the session watcher can replace the file meanwhile. Reads at most
    # 4 KB: the file belongs to an unprivileged process, which could also make it a link. That gains
    # nothing: what it points to must parse as a report, and a pipe only blocks the service, whose
    # status then goes stale and refuses grants.
    $stream = New-Object IO.FileStream $Path, ([IO.FileMode]::Open), ([IO.FileAccess]::Read), ([IO.FileShare]'ReadWrite, Delete')
    try {
        $buffer = New-Object byte[] 4096
        $n = $stream.Read($buffer, 0, $buffer.Length)
        return [Text.Encoding]::UTF8.GetString($buffer, 0, $n)
    } finally { $stream.Dispose() }
}

function Get-CurrentVerdict {
    if ($Role -eq 'service') {
        return Get-ServiceVerdict { Test-AnyoneSignedIn } { Read-Report $ReportFile } { Test-Gpu $GpuBusyPercent } `
            ([DateTimeOffset]::Now.ToUnixTimeSeconds()) $IntervalSeconds
    }

    $procs = @()
    $procError = ''
    try { $procs = Get-UserProcesses } catch { $procError = $_.Exception.Message }
    $results = @(
        (Invoke-Detector 'steam' { Test-Steam }),
        (Invoke-Detector 'epic' { if ($procError) { throw $procError }; Test-Epic $procs }),
        (Invoke-Detector 'gog' { if ($procError) { throw $procError }; Test-Gog $procs }),
        (Invoke-Detector 'fullscreen' { Test-Fullscreen }),
        (Invoke-Detector 'gpu' { Test-Gpu $GpuBusyPercent }))
    return Get-Verdict $results
}

# ---------------------------------------------------------------- main

if ($SelfTest) {
    Invoke-SelfTest
    if ($script:fails -eq 0) { exit 0 } else { exit 1 }
}

if (-not $Role) { throw '-Role session or -Role service is required' }
if (-not $ReportFile -and -not ($Once -and $Role -eq 'session')) { throw '-ReportFile is required' }
if ($Role -eq 'service') {
    if (-not $ClaudeSid) { throw '-Role service needs -ClaudeSid' }
    if (-not $StatusDir -and -not $Once) { throw '-Role service needs -StatusDir' }
} elseif ($StatusDir) { throw '-StatusDir is for -Role service: the session watcher never writes the status' }

if ($Once) {
    $v = Get-CurrentVerdict
    Write-Output (Format-StatusText $v.State $v.Reason ([DateTimeOffset]::Now) $IntervalSeconds)
    exit 0
}

if ($Role -eq 'service') {
    # never recreate the folder: it would get the inherited ACL, so claude could create files in it
    if (-not (Test-Path $StatusDir)) { throw "$StatusDir is missing; rerun install-winpc-watcher.ps1 (no status is written, so winpc treats the PC as unknown)" }
    $output = Join-Path $StatusDir 'status.txt'
    # A round is cheap (read the report, or sample the counters), so pass a change on quickly.
    $sleep = [math]::Min(5, $IntervalSeconds)
} else {
    $output = $ReportFile
    $dir = Split-Path -Parent $ReportFile
    if (-not (Test-Path $dir)) { [void](New-Item -ItemType Directory -Path $dir) }
    $sleep = $IntervalSeconds
}
$writerLock = Lock-Writer $output

# The loop never dies on an error; a round that can't write the file leaves it to go stale, which
# the service and winpc refuse. If the process dies, its task's one-minute trigger restarts it.
while ($true) {
    try {
        $v = Get-CurrentVerdict
        Write-FileAtomic $output (Format-StatusText $v.State $v.Reason ([DateTimeOffset]::Now) $IntervalSeconds)
    } catch {
        Write-Warning ('this round failed: ' + $_.Exception.Message)
    }
    Start-Sleep -Seconds $sleep
}
