<#
.SYNOPSIS
    Live demo update: upload a new document to Blob Storage and rerun the indexer.
    Ask the agent about error E07 before running this script, then ask again to see
    the updated answer citing bulletin BT-2026-14.
.EXAMPLE
    ./scripts/live-demo-update.ps1
#>
param([string]$File = "")
$ErrorActionPreference = 'Stop'
$Root = Split-Path $PSScriptRoot -Parent
. (Join-Path $PSScriptRoot 'lifecycle.ps1')
if (-not $File) { $File = Join-Path $Root "data/live-update/Technical_Bulletin_BT-2026-14.pdf" }

$cfg = @{}
Get-Content (Join-Path $Root "demo/.env") | ForEach-Object {
    if ($_ -match '^\s*([^#=]+)=(.*)$') { $cfg[$Matches[1].Trim()] = $Matches[2].Trim() }
}
$subscription = $cfg.AZURE_SUBSCRIPTION_ID
$null = Get-DemoAccount $subscription
$tempDirectory = Join-Path ([IO.Path]::GetTempPath()) ("ragdemo-" + [guid]::NewGuid().ToString('N'))
New-Item -Path $tempDirectory -ItemType Directory | Out-Null
$headerFile = Join-Path $tempDirectory 'headers.json'
try {
Write-AzDataHeaders $subscription 'https://search.azure.com' $headerFile

Write-Host "Uploading $(Split-Path $File -Leaf) to Blob Storage..." -ForegroundColor Cyan
Invoke-Az storage blob upload --subscription $subscription --account-name $cfg.STORAGE_ACCOUNT --container-name $cfg.STORAGE_CONTAINER `
    --file $File --name (Split-Path $File -Leaf) --auth-mode login --overwrite --only-show-errors --output none | Out-Null

Write-Host "Rerunning the indexer..." -ForegroundColor Cyan
$indexer = "$($cfg.SEARCH_INDEX)-indexer"
$url = "$($cfg.SEARCH_ENDPOINT)/indexers('$indexer')"
$statusArgs = @('rest', '--subscription', $subscription, '--method', 'get', '--url', "$url/search.status?api-version=2024-07-01",
    '--headers', "@$headerFile", '--query', 'lastResult', '-o', 'json')
$before = Invoke-Az @statusArgs | ConvertFrom-Json
Invoke-Az rest --subscription $subscription --method post --url "$url/search.run?api-version=2024-07-01" --headers "@$headerFile" -o none | Out-Null

for ($i = 1; $i -le 20; $i++) {
    Start-Sleep -Seconds 10
    $st = Invoke-Az @statusArgs | ConvertFrom-Json
    if (-not $st.startTime -or $st.startTime -eq $before.startTime -or $st.status -eq 'inProgress') { continue }
    if ($st.status -ne 'success' -or $st.itemsFailed -ne 0) { throw "Indexing failed: $($st.errorMessage) $($st.errors.errorMessage -join '; ')" }
    Write-Host "Done. Ask the agent again: 'What should I do about an E07 error on an X200 built in July 2026?'" -ForegroundColor Green
    exit 0
}
throw 'Timed out waiting for the indexer.'
}
finally {
    Remove-Item -LiteralPath $tempDirectory -Recurse -Force
}
