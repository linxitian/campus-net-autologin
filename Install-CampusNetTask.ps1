param(
    [string]$TaskName = "CampusNetAutoLogin",
    [int]$RepeatMinutes = 5,
    [switch]$BeforeLogon,
    [string]$ConfigPath = "$env:ProgramData\CampusNetAutoLogin\config.json",
    [string]$LogPath = "$env:ProgramData\CampusNetAutoLogin\login.log"
)

[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$ErrorActionPreference = "Stop"

$ScriptPath = Join-Path $PSScriptRoot "CampusNetLogin.ps1"
if (!(Test-Path $ScriptPath)) {
    throw "Script not found: $ScriptPath"
}

$PowerShellPath = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
$arguments = "-NoProfile -ExecutionPolicy Bypass -File `"$ScriptPath`" -Once -ConfigPath `"$ConfigPath`" -LogPath `"$LogPath`""

$action = New-ScheduledTaskAction -Execute $PowerShellPath -Argument $arguments
$startupTrigger = New-ScheduledTaskTrigger -AtStartup
$repeatTrigger = New-ScheduledTaskTrigger -Once -At (Get-Date).Date.AddMinutes(1) `
    -RepetitionInterval (New-TimeSpan -Minutes $RepeatMinutes) `
    -RepetitionDuration (New-TimeSpan -Days 3650)

$settings = New-ScheduledTaskSettingsSet `
    -AllowStartIfOnBatteries `
    -DontStopIfGoingOnBatteries `
    -StartWhenAvailable `
    -MultipleInstances IgnoreNew `
    -ExecutionTimeLimit (New-TimeSpan -Minutes 2)

$triggers = @($startupTrigger, $repeatTrigger)

if ($BeforeLogon) {
    $principal = New-ScheduledTaskPrincipal `
        -UserId "SYSTEM" `
        -LogonType ServiceAccount `
        -RunLevel Highest
} else {
    $logonTrigger = New-ScheduledTaskTrigger -AtLogOn
    $triggers = @($logonTrigger, $startupTrigger, $repeatTrigger)

    $principal = New-ScheduledTaskPrincipal `
        -UserId $env:USERNAME `
        -LogonType Interactive `
        -RunLevel Limited
}

Register-ScheduledTask `
    -TaskName $TaskName `
    -Action $action `
    -Trigger $triggers `
    -Settings $settings `
    -Principal $principal `
    -Force | Out-Null

Write-Host "Scheduled task installed: $TaskName"
if ($BeforeLogon) {
    Write-Host "It runs as SYSTEM at startup and every $RepeatMinutes minutes."
} else {
    Write-Host "It runs at user logon, startup, and every $RepeatMinutes minutes."
}
Write-Host "Config path: $ConfigPath"
Write-Host "Log path: $LogPath"
