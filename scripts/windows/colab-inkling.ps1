<#
.SYNOPSIS
Windows PowerShell wrapper for colab-inkling (runs inside WSL2 because google-colab-cli requires POSIX termios/fcntl).

.EXAMPLE
.\scripts\windows\colab-inkling.ps1 auth
.\scripts\windows\colab-inkling.ps1 serve-bg
.\scripts\windows\colab-inkling.ps1 status
.\scripts\windows\colab-inkling.ps1 stop
#>
[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [ValidateSet("serve", "serve-bg", "start", "stop", "status", "auth")]
    [string]$Command = "status",

    [string]$Distro = $env:COLAB_INKLING_WSL_DISTRO
)

$ErrorActionPreference = "Stop"

$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot "..\..")).Path
$scriptWinPath = Join-Path $repoRoot "pkgs\colab-inkling\colab_inkling.py"
if (-not (Test-Path $scriptWinPath)) {
    throw "colab_inkling.py not found at $scriptWinPath"
}

$wslArgs = @()
if ($Distro) {
    $wslArgs += @("-d", $Distro)
}

# Convert Windows path to WSL path (e.g. D:\Prog\MySettings\... -> /mnt/d/Prog/MySettings/...)
$wslScriptPath = (& wsl @wslArgs -- wslpath -u ($scriptWinPath -replace '\\', '/')).Trim()
if ($LASTEXITCODE -ne 0 -or -not $wslScriptPath) {
    throw "Failed to resolve WSL path for $scriptWinPath. Ensure a WSL2 distro is installed."
}

# Build a small POSIX shell script and base64-encode it to avoid Windows/WSL quoting bugs
# (e.g. Windows PATH entries containing spaces and parentheses like "Program Files (x86)").
$lines = @(
    'set -euo pipefail'
    'export PATH="$HOME/.local/bin:$PATH"'
)
Get-ChildItem Env:COLAB_INKLING_* -ErrorAction SilentlyContinue | ForEach-Object {
    if ($_.Name -ne "COLAB_INKLING_WSL_DISTRO") {
        $escaped = $_.Value.Replace("'", "'\''")
        $lines += "export $($_.Name)='$escaped'"
    }
}
if ($env:HF_TOKEN) {
    $escapedHf = $env:HF_TOKEN.Replace("'", "'\''")
    $lines += "export HF_TOKEN='$escapedHf'"
}

if ($Command -eq "serve-bg") {
    $port = if ($env:COLAB_INKLING_PORT) { $env:COLAB_INKLING_PORT } else { "18924" }
    $lines += "exec python3 '$wslScriptPath' serve >>/tmp/colab-inkling.log 2>&1"
    $b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(($lines -join "`n") + "`n"))
    $procArgs = @()
    if ($Distro) {
        $procArgs += @("-d", $Distro)
    }
    $procArgs += @("--", "bash", "-c", "eval `$(printf %s $b64 | base64 -d)")
    $proc = Start-Process -FilePath "wsl.exe" -ArgumentList $procArgs -WindowStyle Hidden -PassThru
    $ready = $false
    for ($i = 0; $i -lt 25; $i++) {
        Start-Sleep -Milliseconds 300
        try {
            $null = Invoke-RestMethod -Uri "http://127.0.0.1:$port/health" -TimeoutSec 2
            $ready = $true
            break
        } catch {
            if ($proc.HasExited) {
                break
            }
        }
    }
    if (-not $ready) {
        Write-Warning "Proxy did not respond on http://127.0.0.1:$port/health yet. Check WSL log: wsl -- cat /tmp/colab-inkling.log"
        exit 1
    }
    Write-Host "Started colab-inkling proxy in WSL2 (Windows host PID $($proc.Id)). Logs: /tmp/colab-inkling.log"
    Write-Host "Endpoint: http://127.0.0.1:$port/v1"
    exit 0
}

$lines += "exec python3 '$wslScriptPath' $Command"
$b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(($lines -join "`n") + "`n"))
& wsl @wslArgs -- bash -c "eval `$(printf %s $b64 | base64 -d)"
exit $LASTEXITCODE
