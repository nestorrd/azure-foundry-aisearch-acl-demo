<#
.SYNOPSIS
    Validates the demo Bicep infrastructure WITHOUT creating Azure resources.

.DESCRIPTION
    1. Compiles main.bicep and each module (az bicep build) and runs the linter (az bicep lint). No sign-in required.
    2. Checks model availability in the region and reports remaining quota.
    3. ARM preflight (az deployment sub validate): schemas, API versions, names, policies, and permissions.
    4. What-if (az deployment sub what-if): lists the resources that would be created.
    All output is saved to validation.log.

.EXAMPLE
    ./validate.ps1 -Subscription "Caldova"

.EXAMPLE
    ./validate.ps1 -Offline        # build and lint only
#>
[CmdletBinding()]
param(
    [string]$Subscription = "",
    [string]$TenantId = "",
    [string]$EnvironmentName = "ragdemo",
    [string]$Location = "swedencentral",
    [string]$ChatModel = "gpt-5-mini",
    [string]$ChatModelVersion = "2025-08-07",
    [string]$EmbeddingModel = "text-embedding-3-large",
    [string]$EmbeddingModelVersion = "1",
    [switch]$PrivateBlob,
    [switch]$Offline,
    [switch]$SkipLogin
)

$ErrorActionPreference = 'Stop'
$Root = $PSScriptRoot
$LogFile = Join-Path $Root "validation.log"
$Failures = New-Object System.Collections.Generic.List[string]
$Warnings = New-Object System.Collections.Generic.List[string]
[System.IO.File]::WriteAllText($LogFile, "Foundry RAG demo validation - $(Get-Date -Format s)`n", (New-Object System.Text.UTF8Encoding($false)))

function Write-Log([string]$Text, [string]$Color = 'Gray') {
    Write-Host $Text -ForegroundColor $Color
    Add-Content -Path $LogFile -Value $Text -Encoding UTF8
}
function Write-Step([string]$Message) { Write-Log "`n==> $Message" 'Cyan' }

function Invoke-Check {
    # Run az, log all output (stdout + stderr), and record the result.
    param([Parameter(Mandatory)] [string]$What, [Parameter(Mandatory)] [string[]]$AzArgs, [switch]$WarnOnly)
    $ErrorActionPreference = 'Continue'
    Add-Content -Path $LogFile -Value "`n--- $What`n> az $($AzArgs -join ' ')" -Encoding UTF8
    $out = & az @AzArgs 2>&1 | ForEach-Object { "$_" }
    $code = $LASTEXITCODE
    $text = ($out -join "`n").Trim()
    if ($text) { Add-Content -Path $LogFile -Value $text -Encoding UTF8 }
    $hasWarning = $text -match '(?im)\bwarning\b'
    if ($code -ne 0) {
        if ($WarnOnly) { $Warnings.Add($What); Write-Log "    [WARNING] $What" 'Yellow' }
        else { $Failures.Add($What); Write-Log "    [ERROR] $What" 'Red' }
        if ($text) { Write-Host $text -ForegroundColor DarkYellow }
    }
    elseif ($hasWarning) {
        $Warnings.Add($What); Write-Log "    [WARNING] $What (see warnings below)" 'Yellow'
        ($text -split "`n") | Where-Object { $_ -match '(?i)warning' } | ForEach-Object { Write-Host "        $_" -ForegroundColor DarkYellow }
    }
    else { Write-Log "    [OK]    $What" 'Green' }
    return @{ Code = $code; Output = $text }
}

if (-not (Get-Command az -ErrorAction SilentlyContinue)) {
    throw "Azure CLI was not found. Install it from https://aka.ms/installazurecli."
}

# ----------------------------------------------------------------------------- 1. build and lint
Write-Step "Building and linting the Bicep files (no sign-in)"
$ErrorActionPreference = 'Continue'
& az bicep install 2>&1 | Out-Null
& az bicep upgrade 2>&1 | Out-Null
$bicepVersion = (& az bicep version 2>&1 | ForEach-Object { "$_" }) -join ' '
$ErrorActionPreference = 'Stop'
Write-Log "    $bicepVersion"

$files = @(Join-Path $Root "infra/main.bicep") + @(Get-ChildItem (Join-Path $Root "infra/modules") -Filter *.bicep | ForEach-Object { $_.FullName })
$buildDir = Join-Path ([System.IO.Path]::GetTempPath()) "ragdemo-build"
New-Item -ItemType Directory -Force -Path $buildDir | Out-Null
foreach ($f in $files) {
    $rel = $f.Substring($Root.Length).TrimStart('\', '/')
    Invoke-Check -What "build $rel" -AzArgs @("bicep", "build", "--file", $f, "--outdir", $buildDir) | Out-Null
    Invoke-Check -What "lint  $rel" -AzArgs @("bicep", "lint", "--file", $f) | Out-Null
}

if ($Offline) {
    Write-Log "`n    -Offline mode: skipping checks against Azure." 'Yellow'
}
else {
    # ------------------------------------------------------------------------- 2. sign in
    Write-Step "Signing in to Azure"
    if (-not $SkipLogin) {
        $ErrorActionPreference = 'Continue'
        if ($TenantId) { & az login --tenant $TenantId --output none } else { & az login --output none }
        $ErrorActionPreference = 'Stop'
        if ($LASTEXITCODE -ne 0) { throw "az login failed" }
    }
    if ($Subscription) { & az account set --subscription $Subscription; if ($LASTEXITCODE -ne 0) { throw "Subscription '$Subscription' was not found." } }
    $account = (& az account show -o json) -join "`n" | ConvertFrom-Json
    Write-Log "    Subscription: $($account.name) ($($account.id))" 'Green'

    # ------------------------------------------------------------------------- 3. models and quota
    Write-Step "Models and quota in $Location"
    $ErrorActionPreference = 'Continue'
    foreach ($m in @(@{ Name = $ChatModel; Version = $ChatModelVersion; Sku = 'GlobalStandard' },
                     @{ Name = $EmbeddingModel; Version = $EmbeddingModelVersion; Sku = 'Standard' })) {
        $versions = @(& az cognitiveservices model list --location $Location --query "[?model.name=='$($m.Name)'].model.version" -o tsv 2>$null) |
            ForEach-Object { "$_".Trim() } | Where-Object { $_ } | Sort-Object -Unique
        if ($versions -contains $m.Version) { Write-Log "    [OK]    $($m.Name) $($m.Version) available" 'Green' }
        elseif ($versions) { $Warnings.Add("model $($m.Name)"); Write-Log "    [WARNING] $($m.Name) $($m.Version) is unavailable; choose one of these versions when deploying: $($versions -join ', ')" 'Yellow' }
        else { $Warnings.Add("model $($m.Name)"); Write-Log "    [WARNING] $($m.Name) was not found in $Location" 'Yellow' }

        $usage = (& az cognitiveservices usage list --location $Location --query "[?name.value=='OpenAI.$($m.Sku).$($m.Name)'] | [0].[currentValue, limit]" -o tsv 2>$null) -join ' '
        if ($usage.Trim()) {
            $parts = $usage.Trim() -split '\s+'
            $free = [double]$parts[1] - [double]$parts[0]
            $color = if ($free -ge 50) { 'Green' } else { $Warnings.Add("quota $($m.Name)"); 'Yellow' }
            Write-Log "            $($m.Sku) quota: $($parts[0]) of $($parts[1]) used ($free remaining; template requires 50)" $color
        }
        else { Write-Log "            Could not read the OpenAI.$($m.Sku).$($m.Name) quota." 'Yellow' }
    }
    $ErrorActionPreference = 'Stop'

    $params = @(
        "environmentName=$EnvironmentName", "location=$Location",
        "chatModelName=$ChatModel", "chatModelVersion=$ChatModelVersion",
        "embeddingModelName=$EmbeddingModel", "embeddingModelVersion=$EmbeddingModelVersion",
        "privateBlob=$($PrivateBlob.IsPresent.ToString().ToLowerInvariant())"
    )
    $common = @("--location", $Location, "--template-file", (Join-Path $Root "infra/main.bicep"), "--parameters") + $params

    # ------------------------------------------------------------------------- 4. validate
    Write-Step "ARM preflight (creates nothing)"
    $r = Invoke-Check -What "az deployment sub validate" -AzArgs (@("deployment", "sub", "validate", "--name", "foundry-rag-demo-$EnvironmentName-validate") + $common + @("--output", "json"))

    # ------------------------------------------------------------------------- 5. what-if
    Write-Step "What-if (creates nothing)"
    $r = Invoke-Check -What "az deployment sub what-if" -AzArgs (@("deployment", "sub", "what-if", "--name", "foundry-rag-demo-$EnvironmentName-whatif", "--no-pretty-print") + $common + @("--output", "json"))
    if ($r.Code -eq 0) {
        try {
            $json = $r.Output.Substring($r.Output.IndexOf('{'))
            $changes = ($json | ConvertFrom-Json).changes
            $changes | Group-Object changeType | ForEach-Object { Write-Log ("            {0,-8} {1}" -f $_.Name, $_.Count) }
            $changes | ForEach-Object { Write-Log ("            {0,-8} {1}" -f $_.changeType, ($_.resourceId -replace '^/subscriptions/[^/]+', '')) 'DarkGray' }
        }
        catch { Write-Log "            (Could not summarize what-if; see validation.log.)" 'Yellow' }
    }
}

# ----------------------------------------------------------------------------- summary
Write-Step "Summary"
if ($Failures.Count -eq 0 -and $Warnings.Count -eq 0) { Write-Log "    All checks passed. You can run ./deploy.ps1" 'Green' }
if ($Warnings.Count) { Write-Log "    Warnings ($($Warnings.Count)): $($Warnings -join '; ')" 'Yellow' }
if ($Failures.Count) { Write-Log "    Errors ($($Failures.Count)): $($Failures -join '; ')" 'Red' }
Write-Log "    Full details: $LogFile"
if ($Failures.Count) { exit 1 } else { exit 0 }
