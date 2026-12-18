<#
.SYNOPSIS
    Deploys the end-to-end "RAG with Microsoft Foundry on Blob Storage" demo.

.DESCRIPTION
    1. Signs in to Azure and selects the subscription.
    2. Deploys the infrastructure with Bicep (infra/main.bicep, subscription scope).
    3. Uploads the sample documents to Blob Storage.
    4. Creates the Azure AI Search data source, index, skillset (chunking + embeddings), and indexer.
    5. Creates both Foundry IQ agents and their knowledge bases, with and without ACLs.
    6. Generates demo/.env for the console client (demo/chat.py).

.EXAMPLE
    ./deploy.ps1 -Subscription <subscription-guid> -SkipLogin
#>
#Requires -Version 7.0
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string]$Subscription,
    [string]$TenantId = "",              # Optional: specific tenant for sign-in
    [string]$EnvironmentName = "ragdemo",
    [string]$Location = "swedencentral",
    [string]$ChatModel = "gpt-5-mini",
    [string]$ChatModelVersion = "2025-08-07",
    [string]$EmbeddingModel = "text-embedding-3-large",
    [string]$EmbeddingModelVersion = "1",
    [ValidateSet('Full', 'InfraOnly', 'RbacOnly', 'SkipRbac', 'ResumePrivateBlob')] [string]$Mode = 'Full',
    [string]$OperatorObjectId = '',
    [switch]$PrivateBlob,
    [switch]$SkipLogin,
    [switch]$Force                       # Skip confirmation
)

$ErrorActionPreference = 'Stop'
$Root = $PSScriptRoot
. (Join-Path $Root 'scripts/lifecycle.ps1')
$IndexName = "technical-docs"
$SearchApiVersion = "2024-07-01"
$DeploymentName = "foundry-rag-demo-$EnvironmentName"

# ----------------------------------------------------------------------------- utilities
function Write-Step([string]$Message) { Write-Host "`n==> $Message" -ForegroundColor Cyan }
function Write-Ok([string]$Message) { Write-Host "    $Message" -ForegroundColor Green }
function Write-Note([string]$Message) { Write-Host "    $Message" -ForegroundColor Yellow }

function Invoke-AzRetry {
    # Retry while RBAC permissions propagate; this can take a few minutes.
    param(
        [Parameter(Mandatory)] [string[]]$AzArgs,
        [Parameter(Mandatory)] [string]$What,
        [int]$MaxAttempts = 20,
        [int]$DelaySeconds = 20
    )
    $ErrorActionPreference = 'Continue'
    $errFile = Join-Path $script:TempDir 'az-error.txt'
    $protected = @(Protect-AzArguments $AzArgs)
    for ($i = 1; $i -le $MaxAttempts; $i++) {
        $out = & az @protected 2> $errFile
        if ($LASTEXITCODE -eq 0) { Remove-Item $errFile -ErrorAction SilentlyContinue; return ($out -join "`n") }
        if ($i -eq $MaxAttempts) {
            Write-Host (Get-Content $errFile -Raw) -ForegroundColor Red
            throw "Could not complete: $What"
        }
        $firstError = (Get-Content $errFile | Where-Object { $_ -match '\S' } | Select-Object -First 1)
        Write-Note "$What - retry $i/$MaxAttempts in ${DelaySeconds}s ($firstError)"
        Start-Sleep -Seconds $DelaySeconds
    }
}

function New-RenderedFile([string]$Template, [hashtable]$Values) {
    # Replace __KEY__ placeholders in a JSON template and save it as UTF-8 without a BOM.
    $text = [System.IO.File]::ReadAllText($Template, [System.Text.Encoding]::UTF8)
    foreach ($key in $Values.Keys) { $text = $text.Replace("__${key}__", [string]$Values[$key]) }
    if ($text -match '__[A-Z_]+__') { throw "Unreplaced placeholders remain in $Template : $($Matches[0])" }
    $out = Join-Path $script:TempDir ([System.IO.Path]::GetFileName($Template))
    [System.IO.File]::WriteAllText($out, $text, (New-Object System.Text.UTF8Encoding($false)))
    return $out
}

function Get-EmbeddingDimensions([string]$Model) {
    switch ($Model) {
        'text-embedding-3-large' { return 3072 }
        'text-embedding-3-small' { return 1536 }
        'text-embedding-ada-002' { return 1536 }
        default { throw "The pipeline does not support embedding model $Model." }
    }
}

function Set-DemoRoles($group) {
    $rgName = $group.name
    $resourceToken = $group.tags.ragDemoToken
    $accountName = "aif-$resourceToken"
    $searchName = "srch-$resourceToken"
    $foundryIdentity = Invoke-Az cognitiveservices account show --subscription $Subscription --resource-group $rgName --name $accountName --query identity.principalId -o tsv
    $searchIdentity = Invoke-Az search service show --subscription $Subscription --resource-group $rgName --name $searchName --query identity.principalId -o tsv
    $projectUrl = "https://management.azure.com$($group.id)/providers/Microsoft.CognitiveServices/accounts/$accountName/projects/proj-rag-demo?api-version=2025-06-01"
    $projectIdentity = Invoke-Az rest --subscription $Subscription --method get --url $projectUrl --query identity.principalId -o tsv
    if ($foundryIdentity -notmatch $SubscriptionPattern -or $searchIdentity -notmatch $SubscriptionPattern -or $projectIdentity -notmatch $SubscriptionPattern) {
        throw 'Could not find the managed identities for Foundry, its project, and Search.'
    }
    $roleArgs = @('--subscription', $Subscription, '--resource-group', $rgName, '--name', 'foundry-rag-demo-rbac',
        '--template-file', (Join-Path $Root 'infra/modules/rbac.bicep'), '--parameters',
        "accountName=$accountName", "searchName=$searchName", "storageName=st$resourceToken",
        "accountPrincipalId=$foundryIdentity", "searchPrincipalId=$searchIdentity",
        "userPrincipalId=$operatorId", "userPrincipalType=$operatorType")
    Write-Step "Assigning demo roles in $rgName to $operatorId"
    try {
        Invoke-Az deployment group validate @roleArgs --validation-level Provider -o none | Out-Null
        Invoke-Az deployment group create @roleArgs -o none | Out-Null
        $searchScope = "$($group.id)/providers/Microsoft.Search/searchServices/$searchName"
        foreach ($role in '8ebe5a00-799e-43f5-93ac-243d3dce84a7', '7ca78c08-252a-4471-8644-bb5ff32d4ba0') {
            Invoke-Az role assignment create --subscription $Subscription --assignee-object-id $projectIdentity `
                --assignee-principal-type ServicePrincipal --role $role --scope $searchScope -o none | Out-Null
        }
    }
    catch {
        Write-Warning "If Azure denies the assignment, an authorized account in $rgName must run deploy.ps1 -Subscription $Subscription -EnvironmentName $EnvironmentName -Mode RbacOnly -OperatorObjectId $operatorId. Then retry with -Mode SkipRbac."
        throw
    }
}

# ----------------------------------------------------------------------------- 0. prerequisites
Write-Step "Checking prerequisites"
if (-not (Get-Command az -ErrorAction SilentlyContinue)) {
    throw "Azure CLI was not found. Install it from https://aka.ms/installazurecli and try again."
}
Write-Ok "Azure CLI found"
if ($Subscription -notmatch $SubscriptionPattern) { throw 'Provide the exact subscription GUID.' }
if ($EnvironmentName -cnotmatch $EnvironmentPattern -or $Location -cnotmatch '^[a-z0-9]+$') {
    throw 'Use a valid environment name and a lowercase region code.'
}
if ($OperatorObjectId -and ($Mode -ne 'RbacOnly' -or $OperatorObjectId -notmatch $SubscriptionPattern)) {
    throw '-OperatorObjectId requires a GUID and -Mode RbacOnly.'
}
if ($PrivateBlob -and $Mode -ne 'InfraOnly') {
    throw '-PrivateBlob requires -Mode InfraOnly. Approve the link before continuing with -Mode ResumePrivateBlob.'
}
$embeddingDimensions = Get-EmbeddingDimensions $EmbeddingModel

# ----------------------------------------------------------------------------- 1. sign in
Write-Step "Signing in to Azure"
if (-not $SkipLogin) {
    if ($TenantId) { Invoke-Az login --tenant $TenantId --output none | Out-Null }
    else { Invoke-Az login --output none | Out-Null }
}
$account = Get-DemoAccount $Subscription
if ($TenantId -and $account.tenantId -ine $TenantId) { throw "The subscription tenant does not match $TenantId." }
if ($Mode -notin 'InfraOnly', 'RbacOnly' -and $account.user.type -ne 'user') {
    throw 'The ACL demo requires signing in to Azure CLI as the Microsoft Entra user who will test the agents.'
}
Write-Ok "Subscription: $($account.name) ($($account.id))"
Write-Ok "Tenant      : $($account.tenantId)"
Write-Ok "User        : $($account.user.name)"

$existingGroup = Get-DemoGroup $Subscription $EnvironmentName
if ($Mode -eq 'RbacOnly') {
    if (-not $existingGroup) { throw "Run -Mode InfraOnly to create rg-$EnvironmentName before assigning roles." }
}
elseif ($existingGroup -and $existingGroup.location -cne $Location) { throw 'Use the original region or delete the environment first.' }
if ($existingGroup -and -not $PrivateBlob -and $Mode -in 'Full', 'InfraOnly', 'SkipRbac') {
    $storageName = "st$($existingGroup.tags.ragDemoToken)"
    $network = Invoke-Az storage account list --subscription $Subscription --resource-group $existingGroup.name `
        --query "[?name=='$storageName'].publicNetworkAccess | [0]" -o tsv
    if ($network -and $network -notin 'Enabled', 'None') {
        throw 'Blob Storage has no public network access. Use -Mode InfraOnly -PrivateBlob for infrastructure or -Mode ResumePrivateBlob to initialize private data.'
    }
}
$principalId = Get-ArmPrincipal $Subscription $account.tenantId
Write-Ok "ARM identity: $principalId"
$operatorId = if ($OperatorObjectId) { $OperatorObjectId } else { $principalId }
$operatorType = if (-not $OperatorObjectId -and $account.user.type -ne 'user') { 'ServicePrincipal' } else { 'User' }

Write-Host ""
if ($Mode -eq 'RbacOnly') {
    Write-Host "    Roles will only be assigned in rg-$EnvironmentName to operator $operatorId and the demo identities."
}
elseif ($Mode -eq 'ResumePrivateBlob') {
    Write-Host '    Search and Foundry will be initialized using blobs already uploaded over the private network.'
}
else {
    Write-Host "    'rg-$EnvironmentName' will be created or updated in '$Location'." -ForegroundColor White
    Write-Host "    Estimated cost: AI Search Basic (~2.50 USD/day) + model usage (a few cents for a demo)." -ForegroundColor White
}
if (-not $Force) {
    $answer = Read-Host "    Continue? (y/N)"
    if ($answer -notmatch '^(y|yes)$') { Write-Note "Cancelled."; exit 0 }
}
if ($Mode -eq 'RbacOnly') { Set-DemoRoles $existingGroup; exit 0 }

if ($Mode -ne 'ResumePrivateBlob') {
# ----------------------------------------------------------------------------- 2. resource providers and models
Write-Step "Registering resource providers"
$providers = @('Microsoft.CognitiveServices', 'Microsoft.Search', 'Microsoft.Storage', 'Microsoft.OperationalInsights', 'Microsoft.Insights')
if ($PrivateBlob) { $providers += 'Microsoft.Network', 'Microsoft.ManagedIdentity', 'Microsoft.Compute' }
foreach ($ns in $providers) {
    $state = Invoke-Az provider show --subscription $Subscription --namespace $ns --query registrationState -o tsv
    if ($state -ne 'Registered') {
        Write-Note "Registering $ns ..."
        Invoke-Az provider register --subscription $Subscription --namespace $ns --wait | Out-Null
    }
    Write-Ok "$ns registered"
}

Write-Step "Checking model availability in $Location"
$models = Invoke-Az cognitiveservices model list --subscription $Subscription --location $Location -o json | ConvertFrom-Json
foreach ($spec in @(
    @{Name = $ChatModel; Version = $ChatModelVersion; Sku = 'GlobalStandard'},
    @{Name = $EmbeddingModel; Version = $EmbeddingModelVersion; Sku = 'Standard'}
)) {
    if (-not ($models | Where-Object {
        $_.model.name -ceq $spec.Name -and $_.model.version -ceq $spec.Version -and $_.model.skus.name -ccontains $spec.Sku
    })) { throw "Not available in ${Location}: $($spec.Name) $($spec.Version) ($($spec.Sku))." }
    Write-Ok "$($spec.Name) $($spec.Version) ($($spec.Sku))"
}
}

$script:TempDir = Join-Path ([System.IO.Path]::GetTempPath()) ("ragdemo-" + [guid]::NewGuid().ToString('N'))
New-Item -Path $script:TempDir -ItemType Directory | Out-Null
try {
if ($Mode -ne 'ResumePrivateBlob') {
# ----------------------------------------------------------------------------- 3. Bicep
Write-Step "Deploying the infrastructure with Bicep (5-10 minutes)"
$bicepParams = @(
    "environmentName=$EnvironmentName",
    "location=$Location",
    "chatModelName=$ChatModel",
    "chatModelVersion=$ChatModelVersion",
    "embeddingModelName=$EmbeddingModel",
    "embeddingModelVersion=$EmbeddingModelVersion",
    "privateBlob=$($PrivateBlob.IsPresent.ToString().ToLowerInvariant())"
)

Invoke-Az deployment sub create `
    --subscription $Subscription `
    --name $DeploymentName `
    --location $Location `
    --template-file (Join-Path $Root "infra/main.bicep") `
    --parameters @bicepParams `
    --output none | Out-Null

if ($Mode -eq 'InfraOnly') {
    Write-Ok "Infrastructure is ready in rg-$EnvironmentName. Permissions and demo initialization are still required."
    if ($PrivateBlob) { Write-Note 'Approve the ragdemo-blob connection in Storage before initializing the private demo.' }
    exit 0
}
if ($Mode -ne 'SkipRbac') { Set-DemoRoles (Get-DemoGroup $Subscription $EnvironmentName) }
}
else {
    if (-not $existingGroup) { throw 'The demo infrastructure does not exist.' }
    $state = Invoke-Az deployment sub show --subscription $Subscription --name $DeploymentName --query properties.provisioningState -o tsv
    if ($state -ne 'Succeeded') { throw 'The infrastructure does not have a successful deployment.' }
    $searchName = "srch-$($existingGroup.tags.ragDemoToken)"
    $link = Invoke-Az search shared-private-link-resource show --subscription $Subscription --resource-group $existingGroup.name `
        --service-name $searchName --name ragdemo-blob --query properties -o json | ConvertFrom-Json
    $storageId = "$($existingGroup.id)/providers/Microsoft.Storage/storageAccounts/st$($existingGroup.tags.ragDemoToken)"
    if ($link.status -ne 'Approved' -or $link.provisioningState -ne 'Succeeded' -or
        $link.groupId -ne 'blob' -or $link.privateLinkResourceId -ne $storageId) {
        throw 'ragdemo-blob must be approved, provisioned, and point to the demo Blob Storage account.'
    }
}
$searchHeaderFile = Join-Path $script:TempDir 'search-headers.json'
Write-AzDataHeaders $Subscription 'https://search.azure.com' $searchHeaderFile

$o = Invoke-Az deployment sub show --subscription $Subscription --name $DeploymentName --query properties.outputs -o json | ConvertFrom-Json
$cfg = @{}
foreach ($p in $o.PSObject.Properties) { $cfg[$p.Name] = [string]$p.Value.value }
Write-Ok "Resource group    : $($cfg.resourceGroupName)"
Write-Ok "Foundry           : $($cfg.foundryAccountName) / $($cfg.foundryProjectName)"
Write-Ok "AI Search         : $($cfg.searchServiceName)"
Write-Ok "Storage           : $($cfg.storageAccountName)"

# ----------------------------------------------------------------------------- 4. upload documents to Blob Storage
Write-Step "Uploading sample documents to Blob Storage"
$privateExecution = ''
if ($Mode -eq 'ResumePrivateBlob') {
    $privateExecution = ', "executionEnvironment": "private"'
    $embeddingDimensions = Get-EmbeddingDimensions $cfg.embeddingModel
    Write-Ok 'Skipping the local blob upload.'
}
else {
Invoke-AzRetry -What "Blob upload" -AzArgs @(
    "storage", "blob", "upload-batch",
    "--subscription", $Subscription,
    "--account-name", $cfg.storageAccountName,
    "--destination", $cfg.storageContainer,
    "--source", (Join-Path $Root "data/blob"),
    "--auth-mode", "login", "--overwrite", "--only-show-errors", "--output", "none") | Out-Null
Write-Ok "Documents uploaded to container '$($cfg.storageContainer)'"
}

# ----------------------------------------------------------------------------- 5. AI Search
Write-Step "Creating the Azure AI Search indexing pipeline"
$searchValues = @{
    DATASOURCE_NAME      = "$IndexName-ds"
    INDEX_NAME           = $IndexName
    SKILLSET_NAME        = "$IndexName-skillset"
    INDEXER_NAME         = "$IndexName-indexer"
    STORAGE_ID           = $cfg.storageAccountId
    CONTAINER            = $cfg.storageContainer
    OPENAI_ENDPOINT      = $cfg.openAiEndpoint
    EMBEDDING_DEPLOYMENT = $cfg.embeddingDeployment
    EMBEDDING_MODEL      = $cfg.embeddingModel
    EMBEDDING_DIMENSIONS = $embeddingDimensions
    PRIVATE_EXECUTION    = $privateExecution
}
$searchObjects = @(
    @{ File = "datasource.json"; Path = "datasources('$($searchValues.DATASOURCE_NAME)')" },
    @{ File = "index.json";      Path = "indexes('$($searchValues.INDEX_NAME)')" },
    @{ File = "skillset.json";   Path = "skillsets('$($searchValues.SKILLSET_NAME)')" },
    @{ File = "indexer.json";    Path = "indexers('$($searchValues.INDEXER_NAME)')" }
)
foreach ($obj in $searchObjects) {
    $body = New-RenderedFile (Join-Path $Root "search/$($obj.File)") $searchValues
    $url = "$($cfg.searchEndpoint)/$($obj.Path)?api-version=$SearchApiVersion"
    Invoke-AzRetry -What "AI Search: $($obj.Path)" -AzArgs @(
        "rest", "--subscription", $Subscription, "--method", "put", "--url", $url,
        "--headers", "@$searchHeaderFile",
        "--body", "@$body", "--output", "none") | Out-Null
    Write-Ok "$($obj.Path)"
}

Write-Step "Waiting for the indexer to process the documents"
$indexerUrl = "$($cfg.searchEndpoint)/indexers('$($searchValues.INDEXER_NAME)')"
$statusArgs = @('rest', '--subscription', $Subscription, '--method', 'get', '--url',
    "$indexerUrl/search.status?api-version=$SearchApiVersion", '--headers', "@$searchHeaderFile", '--query', 'lastResult', '-o', 'json')
$initial = Invoke-AzRetry -What 'Checking the indexer' -AzArgs $statusArgs | ConvertFrom-Json
$previousStart = $null
if ($initial.status -ne 'inProgress') {
    $previousStart = $initial.startTime
    Invoke-AzRetry -What 'Running the indexer' -AzArgs @('rest', '--subscription', $Subscription,
        '--method', 'post', '--url', "$indexerUrl/search.run?api-version=$SearchApiVersion",
        '--headers', "@$searchHeaderFile", '-o', 'none') | Out-Null
}
$indexed = $false
for ($i = 1; $i -le 30; $i++) {
    Start-Sleep -Seconds 15
    $st = Invoke-Az @statusArgs | ConvertFrom-Json
    if (-not $st.startTime -or $st.startTime -eq $previousStart -or $st.status -eq 'inProgress') { continue }
    if ($st.status -ne 'success' -or $null -eq $st.itemsFailed -or $st.itemsFailed -ne 0) {
        throw "Indexing failed ($($st.status), $($st.itemsFailed) failed): $($st.errorMessage) $($st.errors.errorMessage -join '; ')"
    }
    $indexed = $true
    break
}
if (-not $indexed) { throw 'Timed out waiting for the indexer. Check Azure AI Search before retrying.' }
$countUrl = "$($cfg.searchEndpoint)/indexes('$IndexName')/docs/`$count?api-version=$SearchApiVersion"
$count = Invoke-Az rest --subscription $Subscription --method get --url $countUrl --headers "@$searchHeaderFile" -o tsv
if ($count -notmatch '^[1-9][0-9]*$') { throw "Index $IndexName contains no chunks." }
Write-Ok "Index '$IndexName': $count chunks"

# ----------------------------------------------------------------------------- 6. agents
Write-Step "Creating the Foundry IQ agents and their knowledge bases"
& (Join-Path $Root 'scripts/configure-foundry-iq.ps1') -Subscription $Subscription -EnvironmentName $EnvironmentName -ChatDeployment $cfg.chatDeployment

# ----------------------------------------------------------------------------- 7. .env for demo/chat.py
$envLines = @(
    "FOUNDRY_PROJECT_ENDPOINT=$($cfg.foundryProjectEndpoint)",
    "AGENT_NAME=agent-foundry-iq",
    "AZURE_SUBSCRIPTION_ID=$Subscription",
    "AZURE_TENANT_ID=$($account.tenantId)",
    "AZURE_RESOURCE_GROUP=$($cfg.resourceGroupName)",
    "SEARCH_ENDPOINT=$($cfg.searchEndpoint)",
    "SEARCH_INDEX=$IndexName",
    "STORAGE_ACCOUNT=$($cfg.storageAccountName)",
    "STORAGE_CONTAINER=$($cfg.storageContainer)"
)
[System.IO.File]::WriteAllText((Join-Path $Root "demo/.env"), ($envLines -join "`n") + "`n", (New-Object System.Text.UTF8Encoding($false)))

# ----------------------------------------------------------------------------- summary
Write-Step "Done!"
Write-Host @"

  Foundry portal    : https://ai.azure.com  (project '$($cfg.foundryProjectName)')
  Azure portal      : https://portal.azure.com/#@$($account.tenantId)/resource/subscriptions/$($account.id)/resourceGroups/$($cfg.resourceGroupName)/overview
  Project endpoint  : $($cfg.foundryProjectEndpoint)
  Agents            : agent-foundry-iq, agent-foundry-iq-acl

  Compare both agents' answers to questions about error E07 and service pricing.

  Console: cd demo; pip install -r requirements.txt; python chat.py
  Complete demo guide: DEMO-GUIDE.md
"@
}
catch {
    Write-Warning "If any resources remain, run deploy again or use cleanup.ps1 -Subscription $Subscription -EnvironmentName $EnvironmentName."
    throw
}
finally {
    Remove-Item -LiteralPath $script:TempDir -Recurse -Force
}
