[CmdletBinding()]
param(
    [string]$GitHubUser = 'YOUR_USER',
    [string]$Repository = 'HybridRemoteDev',
    [string]$Branch = 'main',
    [switch]$SkipGenerate,
    [switch]$Force
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Get-ProjectContext {
    $root = Split-Path -Parent $PSCommandPath
    return [pscustomobject]@{
        Root  = $root
        Scope = Split-Path -Leaf $root
    }
}

function Ensure-Directory {
    param([Parameter(Mandatory = $true)][string]$Path)

    if (-not (Test-Path -LiteralPath $Path)) {
        New-Item -ItemType Directory -Path $Path | Out-Null
    }
}

function Install-OrUpdateScript {
    param(
        [Parameter(Mandatory = $true)][string]$Uri,
        [Parameter(Mandatory = $true)][string]$Destination,
        [switch]$ForceWrite
    )

    $targetExists = Test-Path -LiteralPath $Destination
    if ($targetExists -and -not $ForceWrite) {
        Write-Host "Updating $Destination"
    }

    Invoke-WebRequest -Uri $Uri -OutFile $Destination -UseBasicParsing
}

$context = Get-ProjectContext
$scriptsDir = Join-Path $context.Root '.scripts'
$orchestratorPath = Join-Path $scriptsDir 'vps_orchestrator.ps1'
$wrapperPath = Join-Path $scriptsDir 'remote_wrapper.sh'

Ensure-Directory -Path $scriptsDir

$baseUrl = "https://raw.githubusercontent.com/$GitHubUser/$Repository/$Branch"
Write-Host "Project root: $($context.Root)"
Write-Host "Project scope: $($context.Scope)"
Write-Host "Remote source: $baseUrl"

Install-OrUpdateScript -Uri "$baseUrl/vps_orchestrator.ps1" -Destination $orchestratorPath -ForceWrite:$Force
Install-OrUpdateScript -Uri "$baseUrl/remote_wrapper.sh" -Destination $wrapperPath -ForceWrite:$Force

if (-not $SkipGenerate) {
    Write-Host "Generating IntelliJ VPS configurations..."
    & $orchestratorPath -Mode generate -ProjectRoot $context.Root -ProjectScope $context.Scope
}

Write-Host "Bootstrap complete. Files available at $scriptsDir"

