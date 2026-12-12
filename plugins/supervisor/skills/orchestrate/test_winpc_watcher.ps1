<#
Tests of winpc-watcher.ps1 and the installer's syntax, in the PowerShell that runs this file
(Windows PowerShell 5.1, as on the PC, or pwsh, also off Windows). Exits 0 when all pass, else 1.
#>
[CmdletBinding()]
param()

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

# ---------------------------------------------------------------- self-test and syntax

$r = Invoke-Script @($watcher, '-SelfTest')
Check 'watcher self-test' ($r.Code -eq 0 -and $r.Text -match '(?m)^all passed\s*$') "exit $($r.Code): $($r.Text)"
foreach ($f in $watcher, $installer) {
    $errors = $null
    [void][Management.Automation.Language.Parser]::ParseFile($f, [ref]$null, [ref]$errors)
    Check "$(Split-Path -Leaf $f) parses" (@($errors).Count -eq 0) "$errors"
}

if ($script:failures -gt 0) { Write-Host "$($script:failures) watcher test(s) failed"; exit 1 }
Write-Host 'all watcher tests passed'
exit 0
