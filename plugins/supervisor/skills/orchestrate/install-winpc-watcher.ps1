<#
.SYNOPSIS
Installs (or with -Uninstall removes) the winpc availability watcher's two scheduled tasks.

.DESCRIPTION
Run as administrator (one of the tasks runs as SYSTEM), in Windows PowerShell, from the folder
that holds winpc-watcher.ps1, while the watched user is signed in:

  powershell -ExecutionPolicy Bypass -File .\install-winpc-watcher.ps1 -WatchUser <you> -ClaudeUser claude

It:
  1. runs the watcher's -SelfTest and stops if it fails, with nothing changed;
  2. stops and removes the tasks of an earlier install, and that install's copy of the script in
     the user's %LOCALAPPDATA%\winpc;
  3. copies winpc-watcher.ps1 to %ProgramFiles%\winpc, which only administrators can change: the
     SYSTEM task must not run a script that the user's own processes could edit;
  4. makes -StatusDir owned by Administrators, writable by SYSTEM and Administrators only, and
     readable by -WatchUser and -ClaudeUser, and deletes the old status files. The ACL inherited
     from C:\ProgramData would let every user, claude included, plant a fresh "state=idle"
     status.txt. It stops if the folder is a link or holds anything it doesn't know;
  5. registers the tasks, both with no time limit and one instance, and both tried again every
     minute, so a watcher that died comes back:
       "winpc watcher service"  SYSTEM, from startup, signed in or not; the only status writer;
       "winpc watcher"          -WatchUser, unelevated and hidden, while signed in; only reports;
  6. starts both and prints the status once it is no longer "unknown" (exit 1 if it stays so).

Rerunning it updates the installed copy and the tasks. Then go through the manual check list in
winpc-watcher.ps1's header, which also says what the watcher detects and its known limitations.

.PARAMETER WatchUser
The Windows account of the person who uses the PC, whose session is checked for games.

.PARAMETER ClaudeUser
The Windows account winpc logs in as. It gets read access to the status folder, and its GPU use
doesn't count as busy.

.PARAMETER IntervalSeconds
Seconds between the watcher's checks (winpc treats the file as stale after 3 x this + 30 s).

.PARAMETER StatusDir
Folder for status.txt; must match `status_file` in the Mac's ~/.config/winpc.conf.

.PARAMETER Uninstall
Unregister the tasks, and delete the installed copy and the status file (grants then refuse). The
user's last report stays in %LOCALAPPDATA%\winpc.
#>
[CmdletBinding(DefaultParameterSetName = 'Install')]
param(
    [Parameter(Mandatory = $true, ParameterSetName = 'Install')][string]$WatchUser,
    [Parameter(Mandatory = $true, ParameterSetName = 'Install')][string]$ClaudeUser,
    [Parameter(ParameterSetName = 'Install')][ValidateRange(2, 3600)][int]$IntervalSeconds = 15,
    [string]$StatusDir = 'C:\ProgramData\winpc',
    [Parameter(Mandatory = $true, ParameterSetName = 'Uninstall')][switch]$Uninstall
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$sessionTask = 'winpc watcher'
$serviceTask = 'winpc watcher service'
$installDir = Join-Path $env:ProgramFiles 'winpc'
$installed = Join-Path $installDir 'winpc-watcher.ps1'
$statusFile = Join-Path $StatusDir 'status.txt'

if (-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'this PowerShell is not elevated; rerun the installer from one opened with "Run as administrator"'
}

function Remove-WatcherTasks {
    foreach ($name in $sessionTask, $serviceTask) {
        if (-not (Get-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue)) { continue }
        # disable first, or the one-minute trigger could start it again after the stop
        Disable-ScheduledTask -TaskName $name | Out-Null
        Stop-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue
        Unregister-ScheduledTask -TaskName $name -Confirm:$false
        Write-Host "removed task '$name'"
    }
    Start-Sleep -Seconds 2   # a stopped watcher's files stay open for a moment
}

if ($Uninstall) {
    Remove-WatcherTasks
    foreach ($f in $installed, $statusFile, "$statusFile.tmp", "$statusFile.lock") {
        if (Test-Path $f) { Remove-Item -Force $f; Write-Host "removed $f" }
    }
    exit 0
}

$source = Join-Path $PSScriptRoot 'winpc-watcher.ps1'
if (-not (Test-Path $source)) { throw "winpc-watcher.ps1 not found next to the installer ($PSScriptRoot)" }

# 1. Everything that can fail without changing anything: the accounts, the folder, the self-test
#    (in a separate process, so its exit code is the verdict).
function Get-Sid([string]$User) {
    try { return (New-Object Security.Principal.NTAccount $User).Translate([Security.Principal.SecurityIdentifier]) }
    catch { throw "'$User' isn't an account on this PC" }
}
$watchSid = Get-Sid $WatchUser
$claudeSid = Get-Sid $ClaudeUser
$watchAccount = $watchSid.Translate([Security.Principal.NTAccount]).Value
$profileKey = "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList\$($watchSid.Value)"
if (-not (Test-Path $profileKey)) { throw "$watchAccount has no profile on this PC (never signed in?)" }
$userDir = Join-Path (Get-ItemProperty -Path $profileKey).ProfileImagePath 'AppData\Local\winpc'
$reportFile = Join-Path $userDir 'report.txt'

if (Test-Path $StatusDir) {
    if ((Get-Item -Force $StatusDir).Attributes -band [IO.FileAttributes]::ReparsePoint) { throw "$StatusDir is a link; remove it and rerun" }
    $unknown = @(Get-ChildItem -Force $StatusDir | Where-Object { $_.PSIsContainer -or $_.Name -notmatch '^status\.(\d+\.tmp|txt(\.tmp|\.lock)?)$' })
    if ($unknown.Count -gt 0) { throw "$StatusDir holds something that isn't the watcher's ($($unknown[0].Name)); remove it and rerun" }
}

& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $source -SelfTest | Out-Host
if ($LASTEXITCODE -ne 0) { throw 'watcher self-test failed; nothing installed' }

# 2. The earlier install.
Remove-WatcherTasks
$oldCopy = Join-Path $userDir 'winpc-watcher.ps1'
if (Test-Path $oldCopy) { Remove-Item -Force $oldCopy; Write-Host "removed $oldCopy" }

# 3. The script.
if (-not (Test-Path $installDir)) { [void](New-Item -ItemType Directory -Path $installDir) }
Copy-Item -Force $source $installed
Write-Host "installed $installed"

# 4. The status folder, with a new ACL rather than an edited one, so no earlier entry survives.
if (-not (Test-Path $StatusDir)) { [void](New-Item -ItemType Directory -Path $StatusDir) }
$admins = New-Object Security.Principal.SecurityIdentifier 'S-1-5-32-544'
$system = New-Object Security.Principal.SecurityIdentifier 'S-1-5-18'
$acl = New-Object Security.AccessControl.DirectorySecurity
$acl.SetAccessRuleProtection($true, $false)
$acl.SetOwner($admins)
foreach ($entry in @($system, 'FullControl'), @($admins, 'FullControl'), @($watchSid, 'ReadAndExecute'), @($claudeSid, 'ReadAndExecute')) {
    $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule $entry[0], $entry[1], 'ContainerInherit, ObjectInherit', 'None', 'Allow'))
}
Set-Acl -Path $StatusDir -AclObject $acl
# the old files may have been written by anyone who could before
Get-ChildItem -Force -File $StatusDir | ForEach-Object { Remove-Item -Force -LiteralPath $_.FullName }

# 5. The tasks. IgnoreNew makes the one-minute trigger do nothing while the watcher runs.
$settings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew `
    -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable
$everyMinute = New-ScheduledTaskTrigger -Once -At (Get-Date) -RepetitionInterval (New-TimeSpan -Minutes 1)
$common = "-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$installed`"" +
          " -ReportFile `"$reportFile`" -IntervalSeconds $IntervalSeconds"

$action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument ("$common -Role service -StatusDir `"$StatusDir`" -ClaudeSid $($claudeSid.Value)")
$principal = New-ScheduledTaskPrincipal -UserId 'S-1-5-18' -LogonType ServiceAccount -RunLevel Highest
[void](Register-ScheduledTask -TaskName $serviceTask -Action $action -Principal $principal -Settings $settings `
    -Trigger @((New-ScheduledTaskTrigger -AtStartup), $everyMinute) `
    -Description 'Writes whether the PC is in use for winpc, signed in or not (claude-skills).')
Write-Host "registered task '$serviceTask' for SYSTEM"

$action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "$common -Role session"
$principal = New-ScheduledTaskPrincipal -UserId $watchAccount -LogonType Interactive -RunLevel Limited
[void](Register-ScheduledTask -TaskName $sessionTask -Action $action -Principal $principal -Settings $settings `
    -Trigger @((New-ScheduledTaskTrigger -AtLogOn -User $watchAccount), $everyMinute) `
    -Description 'Reports games and GPU use in this session to the winpc watcher service (claude-skills).')
Write-Host "registered task '$sessionTask' for $watchAccount"

# 6. Start them and show the status. It is unknown until the session watcher's first report.
Start-ScheduledTask -TaskName $sessionTask
Start-ScheduledTask -TaskName $serviceTask
$text = ''
$deadline = (Get-Date).AddSeconds(60)
while ((Get-Date) -lt $deadline) {
    Start-Sleep -Seconds 1
    try { $text = [IO.File]::ReadAllText($statusFile) } catch { continue }   # not written yet
    if ($text -match '(?m)^state=(idle|busy)') { break }
}
Write-Host "`n${statusFile}:`n$text"
if ($text -notmatch '(?m)^state=(idle|busy)') {
    Write-Warning "no idle or busy status within 60 s. If there is a reason above, start there; otherwise see Task Scheduler > '$serviceTask' and '$sessionTask' (Last Run Result)"
    exit 1
}
Write-Host 'done; check from the Mac with: winpc status'
