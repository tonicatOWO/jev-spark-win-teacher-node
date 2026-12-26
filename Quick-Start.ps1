[CmdletBinding()]
param(
    [string]$Destination = (Join-Path $HOME 'jev-spark-win-teacher-node'),
    [string]$Repository = 'tonicatOWO/jev-spark-win-teacher-node',
    [string]$Ref = 'main',
    [switch]$SkipPreflight
)

# Keep this file ASCII for Windows PowerShell 5.1.
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
if ($Repository -cnotmatch '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$') { throw 'Invalid repository name.' }
if ($Ref -cnotmatch '^[A-Za-z0-9._/-]+$' -or $Ref -match '\.\.') { throw 'Invalid Git ref.' }
if ((Test-Path -LiteralPath $Destination) -and -not (Test-Path -LiteralPath $Destination -PathType Container)) {
    throw "Destination exists and is not a directory: $Destination"
}

$tempRoot = Join-Path $env:TEMP ('jev-teacher-' + [guid]::NewGuid().ToString('N'))
$zip = Join-Path $tempRoot 'repository.zip'
$expanded = Join-Path $tempRoot 'expanded'
$archiveUrl = "https://github.com/$Repository/archive/refs/heads/$Ref.zip"
try {
    New-Item -ItemType Directory -Path $tempRoot, $expanded -Force | Out-Null
    Invoke-WebRequest -UseBasicParsing -Uri $archiveUrl -OutFile $zip -TimeoutSec 300
    Expand-Archive -LiteralPath $zip -DestinationPath $expanded
    $roots = @(Get-ChildItem -LiteralPath $expanded -Directory -Force)
    if ($roots.Count -ne 1) { throw 'Unexpected archive layout.' }
    New-Item -ItemType Directory -Path $Destination -Force | Out-Null
    foreach ($item in @(Get-ChildItem -LiteralPath $roots[0].FullName -Force)) {
        Copy-Item -LiteralPath $item.FullName -Destination $Destination -Recurse -Force
    }
} finally {
    if (Test-Path -LiteralPath $tempRoot) {
        Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Write-Host "Files ready in: $Destination"
Write-Host 'Read PLAN.zh-Hant.md first. For dependency installation, open an elevated PowerShell and run:'
Write-Host "  Set-Location '$Destination'"
Write-Host '  powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Bootstrap-Teacher.ps1 -InstallDependencies'
Write-Host 'After Docker Desktop is running, configure the approved pins with Bootstrap-Teacher.ps1 -Configure.'
if (-not $SkipPreflight) {
    if (Get-Command 'docker.exe' -CommandType Application -ErrorAction SilentlyContinue) {
        & (Join-Path $Destination 'Teacher-Docker.ps1') preflight
    } else {
        Write-Host 'docker.exe is not installed yet; skipping preflight. Finish dependency installation first.'
    }
}
