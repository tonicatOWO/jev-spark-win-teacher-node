[CmdletBinding()]
param(
    [ValidateSet('preflight','setup','smoke','status','publish','stop')][string]$Action = 'preflight',
    [ValidateSet('qwen3:8b','qwen3.5:4b')][string]$Model = 'qwen3:8b',
    [string]$OllamaImage,
    [string]$PythonImage,
    [ValidatePattern('^[0-9a-f]{64}$')][string]$ModelDigest,
    [ValidatePattern('^\d+\.\d+\.\d+([-.][A-Za-z0-9.-]+)?$')][string]$OllamaVersion
)

# Keep the script ASCII for Windows PowerShell 5.1. Smoke data is read as UTF-8.
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$base = 'http://127.0.0.1:11449'
$composeOptions = @('--project-name', 'jev-spark-win-teacher-node', '--project-directory', $PSScriptRoot,
    '--file', (Join-Path $PSScriptRoot 'compose.yaml'))

function Require-Command([string]$Name) {
    if (-not (Get-Command $Name -CommandType Application -ErrorAction SilentlyContinue)) {
        throw "Missing prerequisite: $Name. Ask the owner to install or enable it."
    }
}

function Invoke-Docker {
    & docker.exe --context desktop-linux @args
    if ($LASTEXITCODE -ne 0) { throw "Docker command failed (exit $LASTEXITCODE)." }
}

function Invoke-Compose {
    Invoke-Docker compose @composeOptions @args
}

function Assert-LocalDocker {
    Require-Command 'docker.exe'
    # Explicit context keeps a configured remote/default engine out of scope.
    $contextJson = & docker.exe context inspect desktop-linux --format '{{json .Endpoints.docker.Host}}'
    if ($LASTEXITCODE -ne 0 -or ($contextJson | ConvertFrom-Json) -cne 'npipe:////./pipe/dockerDesktopLinuxEngine') {
        throw 'The desktop-linux context must point to the local Docker Desktop Linux engine pipe.'
    }
}

function Test-Prerequisites {
    Assert-LocalDocker
    Require-Command 'wsl.exe'
    & wsl.exe --status | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'WSL is unavailable.' }

    $engine = Invoke-Docker info --format '{{json .}}' | ConvertFrom-Json
    if ($engine.OSType -ne 'linux' -or $engine.KernelVersion -notmatch 'microsoft.*wsl2' -or
        $engine.ServerVersion -notmatch '^\d+\.' -or [int]($engine.ServerVersion.Split('.')[0]) -lt 28) {
        throw 'Start Docker Desktop with its WSL2 Linux engine (Docker Engine 28 or newer).'
    }
    $composeVersion = Invoke-Docker compose version --short
    if ($composeVersion -notmatch '^v?(\d+\.\d+(?:\.\d+)?)' -or [version]$Matches[1] -lt [version]'2.30') {
        throw 'Docker Compose 2.30 or newer is required for GPU device requests.'
    }

    $smi = Get-Command 'nvidia-smi.exe' -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $smi) { throw 'NVIDIA driver tooling is unavailable (nvidia-smi.exe). Run from an environment where the owner makes it available.' }
    & $smi.Source --query-gpu=name,memory.total,driver_version --format=csv
    if ($LASTEXITCODE -ne 0) { throw 'NVIDIA driver could not report a GPU.' }
    Write-Host 'Preflight passed. Run smoke after setup to verify actual GPU offload.'
}

function Get-TeacherHealth {
    $state = Invoke-RestMethod -Uri "$base/health" -TimeoutSec 10
    if ($state.status -cne 'ok' -or $state.api_version -ne 1 -or $state.model -cnotin @('qwen3:8b','qwen3.5:4b') -or
        $state.model_digest -cnotmatch '^[0-9a-f]{64}$') {
        throw 'Classification proxy health check failed.'
    }
    return $state
}

function Invoke-Smoke {
    $state = Get-TeacherHealth
    if ($state.model -cne $Model) { throw "Proxy model is $($state.model); select the same -Model as setup." }
    $samples = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'smoke.zh-TW.json') -Raw -Encoding UTF8 | ConvertFrom-Json
    foreach ($sample in $samples) {
        $id = 'smoke-' + [guid]::NewGuid().ToString('N')
        $body = @{case_id = $id; text = $sample.text} | ConvertTo-Json -Compress
        $result = Invoke-RestMethod -Uri "$base/classify" -Method Post -ContentType 'application/json; charset=utf-8' `
            -Body ([Text.Encoding]::UTF8.GetBytes($body)) -TimeoutSec 195
        if ($result.case_id -cne $id -or $result.model -cne $Model -or $result.label -cne $sample.label -or
            $result.api_version -ne 1 -or $result.model_digest -cne $state.model_digest) {
            throw "Smoke failed for expected label $($sample.label)."
        }
        Write-Host "PASS $($sample.label)"
    }
    Write-Host 'Six synthetic labels passed. The proxy verified full GPU residency using Ollama /api/ps for each result.'
}

$composeEnvironment = @('COMPOSE_DISABLE_ENV_FILE','TEACHER_OLLAMA_IMAGE','TEACHER_PYTHON_IMAGE','TEACHER_MODEL',
    'TEACHER_MODEL_DIGEST','TEACHER_OLLAMA_VERSION')
$previous = @{}
foreach ($name in $composeEnvironment) { $previous[$name] = [Environment]::GetEnvironmentVariable($name, 'Process') }
try {
    $env:COMPOSE_DISABLE_ENV_FILE = '1'
    foreach ($name in $composeEnvironment[1..5]) { [Environment]::SetEnvironmentVariable($name, $null, 'Process') }
    switch ($Action) {
        'preflight' { Test-Prerequisites }
        'setup' {
            if ($OllamaImage -cnotmatch '^(?:docker\.io/)?ollama/ollama:[A-Za-z0-9_.-]+@sha256:[a-f0-9]{64}$' -or
                $PythonImage -cnotmatch '^(?:docker\.io/library/)?python:[A-Za-z0-9_.-]+@sha256:[a-f0-9]{64}$') {
                throw 'Supply official Docker Hub -OllamaImage and -PythonImage, both with an owner-verified version tag and sha256 digest.'
            }
            if ($ModelDigest -cnotmatch '^[0-9a-f]{64}$' -or -not $OllamaVersion) {
                throw 'Supply -ModelDigest (full approved manifest SHA-256, no prefix) and -OllamaVersion.'
            }
            Test-Prerequisites
            $env:TEACHER_OLLAMA_IMAGE = $OllamaImage
            $env:TEACHER_PYTHON_IMAGE = $PythonImage
            $env:TEACHER_MODEL = $Model
            $env:TEACHER_MODEL_DIGEST = $ModelDigest
            $env:TEACHER_OLLAMA_VERSION = $OllamaVersion
            Invoke-Compose stop proxy
            Invoke-Compose pull ollama
            Invoke-Compose build --pull proxy
            Invoke-Compose up -d --no-build --pull never ollama
            $ready = $false
            for ($attempt = 0; $attempt -lt 30; $attempt++) {
                & docker.exe --context desktop-linux compose @composeOptions exec -T -e OLLAMA_HOST=127.0.0.1:11434 ollama ollama list *> $null
                if ($LASTEXITCODE -eq 0) { $ready = $true; break }
                Start-Sleep -Seconds 2
            }
            if (-not $ready) { throw 'The local Ollama container did not become ready.' }
            Invoke-Compose exec -T -e OLLAMA_HOST=127.0.0.1:11434 ollama ollama pull $Model
            Invoke-Compose run --rm --no-deps -T proxy python -B /app/proxy.py verify-pin
            Invoke-Compose up -d --no-build --pull never proxy
            $ready = $false
            for ($attempt = 0; $attempt -lt 10; $attempt++) {
                try {
                    $health = Get-TeacherHealth
                    if ($health.model -ceq $Model -and $health.model_digest -ceq $ModelDigest -and
                        $health.ollama_version -ceq $OllamaVersion) { $ready = $true; break }
                } catch { }
                Start-Sleep -Seconds 1
            }
            if (-not $ready) { throw 'The loopback proxy did not become ready with the selected model.' }
            Write-Host 'Loopback setup complete. Run smoke before permitting access.'
        }
        'smoke' { Invoke-Smoke }
        'status' {
            Assert-LocalDocker
            Invoke-Compose ps -a
            Invoke-RestMethod -Uri "$base/diagnostics" -TimeoutSec 10 | ConvertTo-Json -Depth 5
        }
        'publish' {
            Require-Command 'tailscale.exe'
            Invoke-Smoke
            & tailscale.exe serve status --json
            if ($LASTEXITCODE -ne 0) { throw 'Could not inspect Tailscale Serve status.' }
            & tailscale.exe funnel status --json
            if ($LASTEXITCODE -ne 0) { throw 'Could not inspect Tailscale Funnel status.' }
            Write-Host 'No changes applied. Only the owner can verify effective grants and publish; follow the README.'
        }
        'stop' {
            Assert-LocalDocker
            Invoke-Compose down
            Write-Host 'Compose project stopped; model volume preserved.'
        }
    }
} finally {
    foreach ($name in $composeEnvironment) { [Environment]::SetEnvironmentVariable($name, $previous[$name], 'Process') }
}
