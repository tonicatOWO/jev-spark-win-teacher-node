[CmdletBinding()]
param(
    [switch]$InstallDependencies,
    [switch]$Configure,
    [ValidateSet('qwen3:8b','qwen3.5:4b')][string]$Model = 'qwen3:8b',
    [string]$OllamaImage,
    [string]$PythonImage,
    [string]$ModelDigest,
    [string]$OllamaVersion
)

# Run installation separately from configuration. Never self-elevate or reboot.
$ErrorActionPreference = 'Stop'
if ($InstallDependencies -and $Configure) { throw 'Run dependency installation and configuration separately.' }
if ($Configure) {
    & (Join-Path $PSScriptRoot 'Teacher-Docker.ps1') setup -Model $Model -OllamaImage $OllamaImage `
        -PythonImage $PythonImage -ModelDigest $ModelDigest -OllamaVersion $OllamaVersion
    return
}
if (-not $InstallDependencies) {
    Write-Host 'Owner plan: prepare WSL2 and NVIDIA driver, install Docker.DockerDesktop and Tailscale.Tailscale via winget, then run -Configure in a fresh non-elevated session. No action taken.'
    return
}

$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$principal = New-Object Security.Principal.WindowsPrincipal($identity)
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'The owner must open an elevated PowerShell and rerun -InstallDependencies.'
}
if (-not (Get-Command winget.exe -CommandType Application -ErrorAction SilentlyContinue)) {
    throw 'winget is unavailable. Have the owner prepare Microsoft App Installer first.'
}
if ((Read-Host 'Install only Docker Desktop and Tailscale from winget (including their vendor installers and prerequisites)? Type INSTALL to approve') -cne 'INSTALL') {
    throw 'Installation not authorized.'
}

foreach ($id in @('Docker.DockerDesktop','Tailscale.Tailscale')) {
    $installed = & winget.exe list --id $id --exact --source winget
    if ($LASTEXITCODE -eq 0 -and ($installed -join "`n") -match ('(?m)\s' + [regex]::Escape($id) + '\s')) {
        Write-Host "$id already installed; leaving its version unchanged."
        continue
    }
    & winget.exe install --id $id --exact --source winget --no-upgrade
    $code = $LASTEXITCODE
    if ($code -in @(3010, 1641)) {
        Write-Host 'Installer reported a reboot requirement. Save work, reboot manually, then rerun -InstallDependencies.'
        return
    }
    if ($code -ne 0) { throw "winget failed for $id (exit $code); review output before rerunning. Reboot manually if requested." }
}
Write-Host 'Install stage complete. Follow any vendor reboot notice, start Docker Desktop with its WSL2 Linux backend, then open a new normal PowerShell and run -Configure. Tailscale login is a separate owner action.'
