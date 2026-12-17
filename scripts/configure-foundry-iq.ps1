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
if ($account.user.type -ne 'user') { throw 'Sign in with the Entra account that will use the ACL demo.' }
$group = Get-DemoGroup $Subscription $EnvironmentName
if (-not $group) { throw "Deploy rg-$EnvironmentName before configuring Foundry IQ." }

& (Join-Path $PSScriptRoot 'demo-search-acl.ps1') -Subscription $Subscription -EnvironmentName $EnvironmentName -Configure

$token = $group.tags.ragDemoToken
$accountId = "$($group.id)/providers/Microsoft.CognitiveServices/accounts/aif-$token"
$projectId = "$accountId/projects/proj-rag-demo"
$searchUrl = "https://srch-$token.search.windows.net"
$projectUrl = "https://aif-$token.services.ai.azure.com/api/projects/proj-rag-demo"
$armUrl = "https://management.azure.com$projectId"
$knowledgeApi = '2026-10-01'

$armHeaders = Get-AzApiHeaders $Subscription 'https://management.azure.com/'
$searchHeaders = Get-AzApiHeaders $Subscription 'https://search.azure.com'
$foundryHeaders = Get-AzApiHeaders $Subscription 'https://ai.azure.com'
function Read-Template($File, $Values = @{}) {
    $json = Get-Content -Raw -Encoding UTF8 (Join-Path $root $File)
    foreach ($key in $Values.Keys) { $json = $json.Replace("__${key}__", $Values[$key]) }
    return $json | ConvertFrom-Json
}

$source = Read-Template 'search/knowledge-source.json'
$null = Invoke-DemoApi PUT "$searchUrl/knowledgesources('$($source.name)')?api-version=$knowledgeApi" $searchHeaders $source
$kb = Read-Template 'search/knowledge-base.json' @{
    OPENAI_ENDPOINT = "https://aif-$token.openai.azure.com"
    CHAT_DEPLOYMENT = $ChatDeployment
}
$null = Invoke-DemoApi PUT "$searchUrl/knowledgebases('$($kb.name)')?api-version=$knowledgeApi" $searchHeaders $kb
$planningQuestion = 'What does E07 mean on the AeroTherm X200, and what are the warranty conditions for a five-year-old unit?'
$retrieve = Invoke-DemoApi POST "$searchUrl/knowledgebases('$($kb.name)')/retrieve?api-version=$knowledgeApi" $searchHeaders @{
    messages = @(@{ role = 'user'; content = @(@{ type = 'text'; text = $planningQuestion }) })
    retrievalReasoningEffort = @{ kind = 'low' }
    includeActivity = $true
}
if (-not $retrieve.references -or -not ($retrieve.activity | Where-Object type -eq 'modelQueryPlanning')) {
    throw 'The knowledge base did not return references with a model-backed query plan.'
}
Write-Host "Foundry IQ: $($retrieve.references.Count) references; activity: $($retrieve.activity.type -join ', ')."

$mcpUrl = "$searchUrl/knowledgebases/$($kb.name)/mcp?api-version=2026-11-01-preview"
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
$null = Invoke-DemoApi PUT "$armUrl/connections/$($kb.name)?api-version=2026-11-01" $armHeaders $connection
$iq = Read-Template 'agents/agent-foundry-iq.json' @{
    CHAT_DEPLOYMENT = $ChatDeployment
    MCP_ENDPOINT = $mcpUrl
}
$agent = 'agent-foundry-iq'
$iqVersion = Invoke-DemoApi POST "$projectUrl/agents/$agent/versions?api-version=v1" $foundryHeaders $iq
Test-FoundryIqCitation $projectUrl $foundryHeaders $agent $iqVersion.version
Write-Host "$agent version $($iqVersion.version) returned citations through Foundry IQ."

& (Join-Path $PSScriptRoot 'configure-foundry-iq-acl.ps1') -Subscription $Subscription -EnvironmentName $EnvironmentName -ChatDeployment $ChatDeployment
