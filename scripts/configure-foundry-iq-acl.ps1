[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Subscription,
    [string]$EnvironmentName = 'ragdemo',
    [ValidatePattern('^[a-zA-Z0-9._-]+$')][string]$ChatDeployment = 'gpt-5-mini'
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lifecycle.ps1')
$root = Split-Path -Parent $PSScriptRoot
$account = Get-DemoAccount $Subscription
if ($account.user.type -ne 'user') { throw 'Sign in as the demo user so the setup can verify document access.' }
$group = Get-DemoGroup $Subscription $EnvironmentName
if (-not $group) { throw "Deploy rg-$EnvironmentName before configuring the ACL agent." }

$token = $group.tags.ragDemoToken
$searchUrl = "https://srch-$token.search.windows.net"
$projectUrl = "https://aif-$token.services.ai.azure.com/api/projects/proj-rag-demo"
$projectId = "$($group.id)/providers/Microsoft.CognitiveServices/accounts/aif-$token/projects/proj-rag-demo"
$searchApi = '2026-10-01'
$mcpApi = '2026-11-01-preview'
$searchHeaders = Get-AzApiHeaders $Subscription 'https://search.azure.com'
$armHeaders = Get-AzApiHeaders $Subscription 'https://management.azure.com/'
$foundryHeaders = Get-AzApiHeaders $Subscription 'https://ai.azure.com'
$userHeaders = $searchHeaders.Clone()
$userHeaders['x-ms-query-source-authorization'] = $searchHeaders.Authorization.Substring(7)

$source = Get-Content -Raw -Encoding UTF8 (Join-Path $root 'search/knowledge-source-acl.json') | ConvertFrom-Json
$indexUri = "$searchUrl/indexes('$($source.searchIndexParameters.searchIndexName)')?api-version=$searchApi"
$index = Invoke-DemoApi GET $indexUri $searchHeaders
if ($index.permissionFilterOption -ne 'enabled' -or
    -not ($index.fields | Where-Object permissionFilter -eq 'userIds')) {
    throw 'The demo ACL index must enforce userIds permissions before attaching it to an agent.'
}
$description = 'Permission-filtered snapshot of the technical document chunks for the Foundry IQ ACL agent.'
if ($index.semantic.defaultConfiguration -ne $source.searchIndexParameters.semanticConfigurationName -or $index.description -ne $description) {
    $headers = $searchHeaders.Clone()
    $headers['If-Match'] = $index.'@odata.etag'
    if (-not $headers['If-Match']) { throw 'Search did not return an ETag for the ACL index.' }
    foreach ($field in @('@odata.context', '@odata.etag')) { $index.PSObject.Properties.Remove($field) }
    $index.description = $description
    if ($index.semantic.defaultConfiguration -ne $source.searchIndexParameters.semanticConfigurationName) {
        $baseline = Invoke-DemoApi GET "$searchUrl/indexes('docs-tecnicos')?api-version=$searchApi" $searchHeaders
        $index | Add-Member -NotePropertyName semantic -NotePropertyValue $baseline.semantic -Force
    }
    $null = Invoke-DemoApi PUT $indexUri $headers $index
}

$null = Invoke-DemoApi PUT "$searchUrl/knowledgesources('$($source.name)')?api-version=$searchApi" $searchHeaders $source
$kb = (Get-Content -Raw -Encoding UTF8 (Join-Path $root 'search/knowledge-base-acl.json')).
    Replace('__OPENAI_ENDPOINT__', "https://aif-$token.openai.azure.com").Replace('__CHAT_DEPLOYMENT__', $ChatDeployment) | ConvertFrom-Json
$null = Invoke-DemoApi PUT "$searchUrl/knowledgebases('$($kb.name)')?api-version=$searchApi" $searchHeaders $kb

$retrieveUri = "$searchUrl/knowledgebases('$($kb.name)')/retrieve?api-version=$mcpApi"
function Get-ProbeRequest($Title, $SearchText) {
    return @{
        intents = @(@{ type = 'semantic'; search = $SearchText })
        retrievalReasoningEffort = @{ kind = 'minimal' }
        outputMode = 'extractiveData'
        knowledgeSourceParams = @(@{
            knowledgeSourceName = $source.name
            kind = 'searchIndex'
            filterAddOn = "title eq '$Title'"
            includeReferences = $true
            includeReferenceSourceData = $true
            failOnError = $true
        })
    }
}
$manualTitle = 'Manual_Tecnico_AeroTherm_X200.pdf'
$warrantyTitle = 'Garantias_y_Tarifas_Servicio_2026.pdf'
$manualRequest = Get-ProbeRequest $manualTitle 'E07 fallo sensor de alta presion AeroTherm X200'
$warrantyRequest = Get-ProbeRequest $warrantyTitle 'tarifas 2026 precio de los servicios'
$withUser = Invoke-DemoApi POST $retrieveUri $userHeaders $manualRequest
$restricted = Invoke-DemoApi POST $retrieveUri $userHeaders $warrantyRequest
$withoutUser = Invoke-DemoApi POST $retrieveUri $searchHeaders $manualRequest
if (-not ($withUser.references.sourceData.title -contains $manualTitle) -or $restricted.references -or $withoutUser.references) {
    throw 'The ACL knowledge base failed the allowed, restricted, or missing-user retrieval checks.'
}

$mcpUrl = "$searchUrl/knowledgebases/$($kb.name)/mcp?api-version=$mcpApi"
$connection = @{
    name = $kb.name
    type = 'Microsoft.MachineLearningServices/workspaces/connections'
    properties = @{
        category = 'RemoteTool'
        authType = 'ProjectManagedIdentity'
        target = $mcpUrl
        audience = 'https://search.azure.com/'
        isSharedToAll = $true
        metadata = @{ ApiType = 'Azure' }
    }
}
$null = Invoke-DemoApi PUT "https://management.azure.com$projectId/connections/$($kb.name)?api-version=2026-11-01" $armHeaders $connection
$agent = 'agent-foundry-iq-acl'
$definition = (Get-Content -Raw -Encoding UTF8 (Join-Path $root "agents/$agent.json")).
    Replace('__MCP_ENDPOINT__', $mcpUrl).Replace('__CHAT_DEPLOYMENT__', $ChatDeployment) | ConvertFrom-Json
$version = Invoke-DemoApi POST "$projectUrl/agents/$agent/versions?api-version=v1" $foundryHeaders $definition
Test-FoundryIqCitation $projectUrl $foundryHeaders $agent $version.version
Write-Host "$agent version $($version.version) returned citations through $($kb.name)."
