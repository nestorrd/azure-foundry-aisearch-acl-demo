<#
.SYNOPSIS
    Despliega de principio a fin la demo "RAG con Microsoft Foundry sobre Blob Storage".

.DESCRIPTION
    1. Inicia sesión en Azure y selecciona la suscripción.
    2. Despliega la infraestructura con Bicep (infra/main.bicep, ámbito suscripción).
    3. Sube los documentos de ejemplo a Blob Storage.
    4. Crea en Azure AI Search: origen de datos, índice, skillset (troceado + embeddings) e indexador.
    5. Crea los dos agentes de Foundry IQ y sus bases de conocimiento, con y sin ACL.
    6. Genera demo/.env para el cliente de consola (demo/chat.py).

.EXAMPLE
    ./deploy.ps1 -Subscription <subscription-guid> -SkipLogin
#>
#Requires -Version 7.0
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string]$Subscription,
    [string]$TenantId = "",              # Opcional: tenant concreto para el login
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
    [switch]$Force                       # No pedir confirmación
)

$ErrorActionPreference = 'Stop'
$Root = $PSScriptRoot
. (Join-Path $Root 'scripts/lifecycle.ps1')
$IndexName = "docs-tecnicos"
$SearchApiVersion = "2024-07-01"
$DeploymentName = "foundry-rag-demo-$EnvironmentName"

# ----------------------------------------------------------------------------- utilidades
function Write-Step([string]$Message) { Write-Host "`n==> $Message" -ForegroundColor Cyan }
function Write-Ok([string]$Message) { Write-Host "    $Message" -ForegroundColor Green }
function Write-Note([string]$Message) { Write-Host "    $Message" -ForegroundColor Yellow }

function Invoke-AzRetry {
    # Reintenta (útil mientras se propagan los permisos RBAC, puede tardar unos minutos)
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
            throw "No se pudo completar: $What"
        }
        $firstError = (Get-Content $errFile | Where-Object { $_ -match '\S' } | Select-Object -First 1)
        Write-Note "$What - reintento $i/$MaxAttempts en ${DelaySeconds}s ($firstError)"
        Start-Sleep -Seconds $DelaySeconds
    }
}

function New-RenderedFile([string]$Template, [hashtable]$Values) {
    # Sustituye los marcadores __CLAVE__ de una plantilla JSON y la guarda en UTF-8 sin BOM
    $text = [System.IO.File]::ReadAllText($Template, [System.Text.Encoding]::UTF8)
    foreach ($key in $Values.Keys) { $text = $text.Replace("__${key}__", [string]$Values[$key]) }
    if ($text -match '__[A-Z_]+__') { throw "Quedan marcadores sin sustituir en $Template : $($Matches[0])" }
    $out = Join-Path $script:TempDir ([System.IO.Path]::GetFileName($Template))
    [System.IO.File]::WriteAllText($out, $text, (New-Object System.Text.UTF8Encoding($false)))
    return $out
}

function Get-EmbeddingDimensions([string]$Model) {
    switch ($Model) {
        'text-embedding-3-large' { return 3072 }
        'text-embedding-3-small' { return 1536 }
        'text-embedding-ada-002' { return 1536 }
        default { throw "El pipeline no admite el modelo de embeddings $Model." }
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
        throw 'No se encontraron las identidades administradas de Foundry, su proyecto y Search.'
    }
    $roleArgs = @('--subscription', $Subscription, '--resource-group', $rgName, '--name', 'foundry-rag-demo-rbac',
        '--template-file', (Join-Path $Root 'infra/modules/rbac.bicep'), '--parameters',
        "accountName=$accountName", "searchName=$searchName", "storageName=st$resourceToken",
        "accountPrincipalId=$foundryIdentity", "searchPrincipalId=$searchIdentity",
        "userPrincipalId=$operatorId", "userPrincipalType=$operatorType")
    Write-Step "Aplicando roles de la demo en $rgName para $operatorId"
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
        Write-Warning "Si Azure deniega la asignación, una cuenta autorizada en $rgName debe ejecutar deploy.ps1 -Subscription $Subscription -EnvironmentName $EnvironmentName -Mode RbacOnly -OperatorObjectId $operatorId. Luego reintenta con -Mode SkipRbac."
        throw
    }
}

# ----------------------------------------------------------------------------- 0. prerrequisitos
Write-Step "Comprobando prerrequisitos"
if (-not (Get-Command az -ErrorAction SilentlyContinue)) {
    throw "No se encuentra Azure CLI. Instálalo desde https://aka.ms/installazurecli y vuelve a ejecutar."
}
Write-Ok "Azure CLI encontrado"
if ($Subscription -notmatch $SubscriptionPattern) { throw 'Indica el GUID exacto de la suscripción.' }
if ($EnvironmentName -cnotmatch $EnvironmentPattern -or $Location -cnotmatch '^[a-z0-9]+$') {
    throw 'Usa un nombre de entorno válido y el código de región en minúsculas.'
}
if ($OperatorObjectId -and ($Mode -ne 'RbacOnly' -or $OperatorObjectId -notmatch $SubscriptionPattern)) {
    throw '-OperatorObjectId requiere un GUID y -Mode RbacOnly.'
}
if ($PrivateBlob -and $Mode -ne 'InfraOnly') {
    throw '-PrivateBlob requiere -Mode InfraOnly. Aprueba el enlace antes de continuar con -Mode ResumePrivateBlob.'
}
$embeddingDimensions = Get-EmbeddingDimensions $EmbeddingModel

# ----------------------------------------------------------------------------- 1. login
Write-Step "Iniciando sesión en Azure"
if (-not $SkipLogin) {
    if ($TenantId) { Invoke-Az login --tenant $TenantId --output none | Out-Null }
    else { Invoke-Az login --output none | Out-Null }
}
$account = Get-DemoAccount $Subscription
if ($TenantId -and $account.tenantId -ine $TenantId) { throw "El tenant de la suscripción no coincide con $TenantId." }
if ($Mode -notin 'InfraOnly', 'RbacOnly' -and $account.user.type -ne 'user') {
    throw 'La demo ACL requiere iniciar sesión en Azure CLI con el usuario de Microsoft Entra que va a probar los agentes.'
}
Write-Ok "Suscripción : $($account.name) ($($account.id))"
Write-Ok "Tenant      : $($account.tenantId)"
Write-Ok "Usuario     : $($account.user.name)"

$existingGroup = Get-DemoGroup $Subscription $EnvironmentName
if ($Mode -eq 'RbacOnly') {
    if (-not $existingGroup) { throw "Ejecuta -Mode InfraOnly para crear rg-$EnvironmentName antes de asignar roles." }
}
elseif ($existingGroup -and $existingGroup.location -cne $Location) { throw 'Usa la región original o elimina primero el entorno.' }
if ($existingGroup -and -not $PrivateBlob -and $Mode -in 'Full', 'InfraOnly', 'SkipRbac') {
    $storageName = "st$($existingGroup.tags.ragDemoToken)"
    $network = Invoke-Az storage account list --subscription $Subscription --resource-group $existingGroup.name `
        --query "[?name=='$storageName'].publicNetworkAccess | [0]" -o tsv
    if ($network -and $network -notin 'Enabled', 'None') {
        throw 'Blob Storage no tiene red pública. Usa -Mode InfraOnly -PrivateBlob para infraestructura o -Mode ResumePrivateBlob para inicializar los datos privados.'
    }
}
$principalId = Get-ArmPrincipal $Subscription $account.tenantId
Write-Ok "Identidad ARM: $principalId"
$operatorId = if ($OperatorObjectId) { $OperatorObjectId } else { $principalId }
$operatorType = if (-not $OperatorObjectId -and $account.user.type -ne 'user') { 'ServicePrincipal' } else { 'User' }

Write-Host ""
if ($Mode -eq 'RbacOnly') {
    Write-Host "    Solo se asignarán roles en rg-$EnvironmentName al operador $operatorId y a las identidades de la demo."
}
elseif ($Mode -eq 'ResumePrivateBlob') {
    Write-Host '    Se inicializarán Search y Foundry usando los blobs que ya se cargaron por la red privada.'
}
else {
    Write-Host "    Se creará o actualizará 'rg-$EnvironmentName' en '$Location'." -ForegroundColor White
    Write-Host "    Coste aproximado: AI Search Basic (~2,5 USD/día) + consumo de modelos (céntimos en una demo)." -ForegroundColor White
}
if (-not $Force) {
    $answer = Read-Host "    ¿Continuar? (s/N)"
    if ($answer -notmatch '^(s|si|sí|y|yes)$') { Write-Note "Cancelado."; exit 0 }
}
if ($Mode -eq 'RbacOnly') { Set-DemoRoles $existingGroup; exit 0 }

if ($Mode -ne 'ResumePrivateBlob') {
# ----------------------------------------------------------------------------- 2. proveedores y modelos
Write-Step "Registrando proveedores de recursos"
$providers = @('Microsoft.CognitiveServices', 'Microsoft.Search', 'Microsoft.Storage', 'Microsoft.OperationalInsights', 'Microsoft.Insights')
if ($PrivateBlob) { $providers += 'Microsoft.Network', 'Microsoft.ManagedIdentity', 'Microsoft.Compute' }
foreach ($ns in $providers) {
    $state = Invoke-Az provider show --subscription $Subscription --namespace $ns --query registrationState -o tsv
    if ($state -ne 'Registered') {
        Write-Note "Registrando $ns ..."
        Invoke-Az provider register --subscription $Subscription --namespace $ns --wait | Out-Null
    }
    Write-Ok "$ns registrado"
}

Write-Step "Comprobando disponibilidad de modelos en $Location"
$models = Invoke-Az cognitiveservices model list --subscription $Subscription --location $Location -o json | ConvertFrom-Json
foreach ($spec in @(
    @{Name = $ChatModel; Version = $ChatModelVersion; Sku = 'GlobalStandard'},
    @{Name = $EmbeddingModel; Version = $EmbeddingModelVersion; Sku = 'Standard'}
)) {
    if (-not ($models | Where-Object {
        $_.model.name -ceq $spec.Name -and $_.model.version -ceq $spec.Version -and $_.model.skus.name -ccontains $spec.Sku
    })) { throw "No disponible en ${Location}: $($spec.Name) $($spec.Version) ($($spec.Sku))." }
    Write-Ok "$($spec.Name) $($spec.Version) ($($spec.Sku))"
}
}

$script:TempDir = Join-Path ([System.IO.Path]::GetTempPath()) ("ragdemo-" + [guid]::NewGuid().ToString('N'))
New-Item -Path $script:TempDir -ItemType Directory | Out-Null
try {
if ($Mode -ne 'ResumePrivateBlob') {
# ----------------------------------------------------------------------------- 3. Bicep
Write-Step "Desplegando la infraestructura con Bicep (5-10 minutos)"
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
    Write-Ok "Infraestructura lista en rg-$EnvironmentName. Faltan los permisos y la inicialización de la demo."
    if ($PrivateBlob) { Write-Note 'Aprueba la conexión ragdemo-blob en Storage antes de inicializar la demo privada.' }
    exit 0
}
if ($Mode -ne 'SkipRbac') { Set-DemoRoles (Get-DemoGroup $Subscription $EnvironmentName) }
}
else {
    if (-not $existingGroup) { throw 'No existe la infraestructura de la demo.' }
    $state = Invoke-Az deployment sub show --subscription $Subscription --name $DeploymentName --query properties.provisioningState -o tsv
    if ($state -ne 'Succeeded') { throw 'La infraestructura no tiene un despliegue correcto.' }
    $searchName = "srch-$($existingGroup.tags.ragDemoToken)"
    $link = Invoke-Az search shared-private-link-resource show --subscription $Subscription --resource-group $existingGroup.name `
        --service-name $searchName --name ragdemo-blob --query properties -o json | ConvertFrom-Json
    $storageId = "$($existingGroup.id)/providers/Microsoft.Storage/storageAccounts/st$($existingGroup.tags.ragDemoToken)"
    if ($link.status -ne 'Approved' -or $link.provisioningState -ne 'Succeeded' -or
        $link.groupId -ne 'blob' -or $link.privateLinkResourceId -ne $storageId) {
        throw 'ragdemo-blob debe estar aprobado, aprovisionado y apuntar al Blob Storage de la demo.'
    }
}
$searchHeaderFile = Join-Path $script:TempDir 'search-headers.json'
Write-AzDataHeaders $Subscription 'https://search.azure.com' $searchHeaderFile

$o = Invoke-Az deployment sub show --subscription $Subscription --name $DeploymentName --query properties.outputs -o json | ConvertFrom-Json
$cfg = @{}
foreach ($p in $o.PSObject.Properties) { $cfg[$p.Name] = [string]$p.Value.value }
Write-Ok "Grupo de recursos : $($cfg.resourceGroupName)"
Write-Ok "Foundry           : $($cfg.foundryAccountName) / $($cfg.foundryProjectName)"
Write-Ok "AI Search         : $($cfg.searchServiceName)"
Write-Ok "Storage           : $($cfg.storageAccountName)"

# ----------------------------------------------------------------------------- 4. documentos a Blob
Write-Step "Subiendo documentos de ejemplo a Blob Storage"
$privateExecution = ''
if ($Mode -eq 'ResumePrivateBlob') {
    $privateExecution = ', "executionEnvironment": "private"'
    $embeddingDimensions = Get-EmbeddingDimensions $cfg.embeddingModel
    Write-Ok 'Se omite la carga local de los blobs.'
}
else {
Invoke-AzRetry -What "Subida a Blob" -AzArgs @(
    "storage", "blob", "upload-batch",
    "--subscription", $Subscription,
    "--account-name", $cfg.storageAccountName,
    "--destination", $cfg.storageContainer,
    "--source", (Join-Path $Root "data/blob"),
    "--auth-mode", "login", "--overwrite", "--only-show-errors", "--output", "none") | Out-Null
Write-Ok "Documentos subidos al contenedor '$($cfg.storageContainer)'"
}

# ----------------------------------------------------------------------------- 5. AI Search
Write-Step "Creando el pipeline de indexación en Azure AI Search"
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

Write-Step "Esperando a que el indexador procese los documentos"
$indexerUrl = "$($cfg.searchEndpoint)/indexers('$($searchValues.INDEXER_NAME)')"
$statusArgs = @('rest', '--subscription', $Subscription, '--method', 'get', '--url',
    "$indexerUrl/search.status?api-version=$SearchApiVersion", '--headers', "@$searchHeaderFile", '--query', 'lastResult', '-o', 'json')
$initial = Invoke-AzRetry -What 'Consultar el indexador' -AzArgs $statusArgs | ConvertFrom-Json
$previousStart = $null
if ($initial.status -ne 'inProgress') {
    $previousStart = $initial.startTime
    Invoke-AzRetry -What 'Ejecutar el indexador' -AzArgs @('rest', '--subscription', $Subscription,
        '--method', 'post', '--url', "$indexerUrl/search.run?api-version=$SearchApiVersion",
        '--headers', "@$searchHeaderFile", '-o', 'none') | Out-Null
}
$indexed = $false
for ($i = 1; $i -le 30; $i++) {
    Start-Sleep -Seconds 15
    $st = Invoke-Az @statusArgs | ConvertFrom-Json
    if (-not $st.startTime -or $st.startTime -eq $previousStart -or $st.status -eq 'inProgress') { continue }
    if ($st.status -ne 'success' -or $null -eq $st.itemsFailed -or $st.itemsFailed -ne 0) {
        throw "Indexación fallida ($($st.status), $($st.itemsFailed) fallidos): $($st.errorMessage) $($st.errors.errorMessage -join '; ')"
    }
    $indexed = $true
    break
}
if (-not $indexed) { throw 'Se agotó la espera del indexador. Revisa Azure AI Search antes de reintentar.' }
$countUrl = "$($cfg.searchEndpoint)/indexes('$IndexName')/docs/`$count?api-version=$SearchApiVersion"
$count = Invoke-Az rest --subscription $Subscription --method get --url $countUrl --headers "@$searchHeaderFile" -o tsv
if ($count -notmatch '^[1-9][0-9]*$') { throw "El índice $IndexName no contiene fragmentos." }
Write-Ok "Índice '$IndexName': $count fragmentos"

# ----------------------------------------------------------------------------- 6. agentes
Write-Step "Creando los agentes de Foundry IQ y sus bases de conocimiento"
& (Join-Path $Root 'scripts/configure-foundry-iq.ps1') -Subscription $Subscription -EnvironmentName $EnvironmentName -ChatDeployment $cfg.chatDeployment

# ----------------------------------------------------------------------------- 7. .env para demo/chat.py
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

# ----------------------------------------------------------------------------- resumen
Write-Step "¡Listo!"
Write-Host @"

  Portal de Foundry : https://ai.azure.com  (proyecto '$($cfg.foundryProjectName)')
  Portal de Azure   : https://portal.azure.com/#@$($account.tenantId)/resource/subscriptions/$($account.id)/resourceGroups/$($cfg.resourceGroupName)/overview
  Endpoint proyecto : $($cfg.foundryProjectEndpoint)
  Agentes           : agent-foundry-iq, agent-foundry-iq-acl

  Compara las respuestas de ambos agentes al preguntar por el error E07 y por las tarifas de servicio.

  Consola: cd demo; pip install -r requirements.txt; python chat.py
  Guion completo: GUION-DEMO.md
"@
}
catch {
    Write-Warning "Si quedaron recursos, vuelve a ejecutar deploy o usa cleanup.ps1 -Subscription $Subscription -EnvironmentName $EnvironmentName."
    throw
}
finally {
    Remove-Item -LiteralPath $script:TempDir -Recurse -Force
}
