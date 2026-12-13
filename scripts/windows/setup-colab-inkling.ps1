<#
.SYNOPSIS
Idempotent Windows setup for colab-inkling (OpenCode provider config + WSL2 google-colab-cli install).

.EXAMPLE
.\scripts\windows\setup-colab-inkling.ps1
.\scripts\windows\setup-colab-inkling.ps1 -RegisterStartup
#>
[CmdletBinding()]
param(
    [string]$Distro = $env:COLAB_INKLING_WSL_DISTRO,
    [switch]$SkipWslInstall,
    [switch]$RegisterStartup
)

$ErrorActionPreference = "Stop"

# 1. Merge colab-inkling provider into %USERPROFILE%\.config\opencode\opencode.json
$opencodeDir = Join-Path $env:USERPROFILE ".config\opencode"
$opencodeFile = Join-Path $opencodeDir "opencode.json"
New-Item -ItemType Directory -Force -Path $opencodeDir | Out-Null

$config = @{}
if (Test-Path $opencodeFile) {
    $raw = Get-Content -Path $opencodeFile -Raw
    if ($raw.Trim()) {
        $config = $raw | ConvertFrom-Json -AsHashtable
    }
}

if (-not $config.ContainsKey('$schema')) {
    $config['$schema'] = 'https://opencode.ai/config.json'
}
if (-not $config.ContainsKey('provider') -or -not ($config['provider'] -is [hashtable])) {
    $config['provider'] = @{}
}

$config['provider']['colab-inkling'] = [ordered]@{
    npm     = '@ai-sdk/openai-compatible'
    name    = 'Google Colab (Inkling 2 Mini)'
    options = [ordered]@{
        baseURL = 'http://127.0.0.1:18924/v1'
        apiKey  = 'colab-local'
        timeout = 600000
    }
    models  = [ordered]@{
        'inkling-2-mini'                 = [ordered]@{
            name      = 'Inkling 2 Mini (Colab On-Demand)'
            tool_call = $true
            reasoning = $true
            limit     = [ordered]@{
                context = 32768
                output  = 8192
            }
        }
        'huihui-qwen3.8-27b-abliterated' = [ordered]@{
            name      = 'Huihui Qwen3.8 27B Abliterated (Colab On-Demand)'
            tool_call = $true
            reasoning = $true
            limit     = [ordered]@{
                context = 32768
                output  = 8192
            }
        }
    }
}

$json = $config | ConvertTo-Json -Depth 10
Set-Content -Path $opencodeFile -Value $json -Encoding utf8NoBOM
Write-Host "Updated OpenCode config: $opencodeFile"

# 2. Install uv + google-colab-cli inside WSL2
if (-not $SkipWslInstall) {
    $wslArgs = @()
    if ($Distro) {
        $wslArgs += @("-d", $Distro)
    }
    Write-Host "Ensuring uv and google-colab-cli are installed in WSL2..."
    $installCmd = @'
set -euo pipefail
export PATH="$HOME/.local/bin:$PATH"
if ! command -v uv >/dev/null 2>&1; then
  curl -LsSf https://astral.sh/uv/install.sh | sh
fi
uv tool install --upgrade --with keyrings.alt google-colab-cli
'@
    & wsl @wslArgs -- bash -lc $installCmd
    if ($LASTEXITCODE -ne 0) {
        Write-Warning "WSL2 install of google-colab-cli failed (exit $LASTEXITCODE). Install manually in WSL2 with: uv tool install google-colab-cli"
    }
}

# 3. Optional Windows Startup Scheduled Task
if ($RegisterStartup) {
    $wrapperPath = (Resolve-Path (Join-Path $PSScriptRoot "colab-inkling.ps1")).Path
    $action = New-ScheduledTaskAction -Execute "pwsh.exe" -Argument "-NoProfile -WindowStyle Hidden -File `"$wrapperPath`" serve-bg"
    $trigger = New-ScheduledTaskTrigger -AtLogOn
    Register-ScheduledTask -TaskName "ColabInklingProxy" -Action $action -Trigger $trigger -Description "On-demand Google Colab Inkling 2 Mini proxy (WSL2)" -Force | Out-Null
    Write-Host "Registered Windows logon task: ColabInklingProxy"
}

Write-Host ""
Write-Host "Next steps:"
Write-Host "  1. Authenticate once:  .\scripts\windows\colab-inkling.ps1 auth"
Write-Host "  2. Start proxy:        .\scripts\windows\colab-inkling.ps1 serve-bg"
Write-Host "  3. Check status:       .\scripts\windows\colab-inkling.ps1 status"
