[CmdletBinding()]
param(
    [string]$WorkDir,
    [string]$OutputDir
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# Resolve paths after script initialization so $PSScriptRoot is available in Windows PowerShell 5.1.
$scriptDir = $PSScriptRoot
if ([string]::IsNullOrWhiteSpace($scriptDir)) {
    $scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
}
if ([string]::IsNullOrWhiteSpace($scriptDir)) {
    throw 'Unable to determine the script directory.'
}
$repoRoot = Split-Path -Parent $scriptDir
if ([string]::IsNullOrWhiteSpace($WorkDir)) {
    $WorkDir = Join-Path $repoRoot '.wa-js-build'
}
if ([string]::IsNullOrWhiteSpace($OutputDir)) {
    $OutputDir = Join-Path $repoRoot 'out'
}

$repo = 'https://github.com/wppconnect-team/wa-js.git'
$commit = '8e74a060'
$sourceDir = Join-Path $WorkDir 'wa-js'
$bundle = Join-Path $sourceDir 'dist\wppconnect-wa.js'
$lidPatch = Join-Path $repoRoot 'patches\wa-js-v4.7.1-lid-getter.patch'
$linkPreviewPatch = Join-Path $repoRoot 'patches\wa-js-v4.7.1-link-preview.patch'

function Require-Command([string]$Name) {
    if (-not (Get-Command $Name -ErrorAction SilentlyContinue)) {
        throw "Required command '$Name' was not found in PATH."
    }
}

Require-Command git
Require-Command node
Require-Command npm

Write-Host "Node: $(node --version)"
Write-Host "npm:  $(npm --version)"
Write-Host "Git:  $(git --version)"
Write-Host "WA-JS base commit: $commit"

if (Test-Path $WorkDir) { Remove-Item $WorkDir -Recurse -Force }
New-Item -ItemType Directory -Path $WorkDir -Force | Out-Null

git clone --no-checkout $repo $sourceDir
if ($LASTEXITCODE -ne 0) { throw 'git clone failed.' }

Push-Location $sourceDir
try {
    git checkout --detach $commit
    if ($LASTEXITCODE -ne 0) { throw 'git checkout failed.' }

    $actualCommit = (git rev-parse --short=8 HEAD).Trim()
    if (-not $actualCommit.StartsWith('8e74a060')) {
        throw "Unexpected commit checked out: $actualCommit"
    }

    if (-not (Test-Path $lidPatch)) {
        throw "Required source patch was not found: $lidPatch"
    }

    Write-Host 'Applying WA-JS v4.7.1 LID getter compatibility patch...'
    git apply --check $lidPatch
    if ($LASTEXITCODE -ne 0) { throw 'LID getter patch validation failed.' }
    git apply $lidPatch
    if ($LASTEXITCODE -ne 0) { throw 'LID getter patch failed.' }

    $patchedSource = Get-Content 'src\conn\functions\getMyUserLid.ts' -Raw
    if ($patchedSource -notmatch 'getMaybeMeLidUser\(\)') {
        throw 'LID getter patch verification failed.'
    }

    if (-not (Test-Path $linkPreviewPatch)) {
        throw "Required source patch was not found: $linkPreviewPatch"
    }

    Write-Host 'Applying WA-JS v4.7.1 native link-preview compatibility patch...'
    git apply --check $linkPreviewPatch
    if ($LASTEXITCODE -ne 0) { throw 'Link-preview patch validation failed.' }
    git apply $linkPreviewPatch
    if ($LASTEXITCODE -ne 0) { throw 'Link-preview patch failed.' }

    $previewSource = Get-Content 'src\chat\functions\prepareLinkPreview.ts' -Raw
    if ($previewSource -match 'loader\.onFullReady|link_preview_wait_time|wrapModuleFunction') {
        throw 'Link-preview patch verification failed.'
    }
    if ($previewSource -notmatch 'export async function prepareLinkPreview') {
        throw 'Explicit prepareLinkPreview API was removed unexpectedly.'
    }

    Write-Host 'Installing locked dependencies with npm ci...'
    npm ci
    if ($LASTEXITCODE -ne 0) { throw 'npm ci failed.' }

    Write-Host 'Building production bundle...'
    npm run build:prd
    if ($LASTEXITCODE -ne 0) { throw 'npm run build:prd failed.' }

    if (-not (Test-Path $bundle)) { throw "Expected bundle was not created: $bundle" }

    $hash = (Get-FileHash $bundle -Algorithm SHA256).Hash.ToLowerInvariant()
    $size = (Get-Item $bundle).Length

    New-Item -ItemType Directory -Path $OutputDir -Force | Out-Null
    $outputBundle = Join-Path $OutputDir 'wppconnect-wa.js'
    Copy-Item $bundle $outputBundle -Force

    Write-Host ''
    Write-Host 'Build complete.' -ForegroundColor Green
    Write-Host "Bundle: $outputBundle"
    Write-Host "Bytes:  $size"
    Write-Host "SHA-256: $hash"
} finally {
    Pop-Location
}

