# Runs the shared setup through a fake Azure CLI and REST API; never contacts Azure.
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$subscription = '11111111-2222-3333-4444-555555555555'
$tenant = 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee'
$user = 'aaaaaaaa-1111-2222-3333-eeeeeeeeeeee'
$demoModel = 'gpt-5.4-mini'
$manual = 'AeroTherm_X200_Technical_Manual.pdf'
$warranty = 'Warranties_and_Service_Rates_2026.pdf'
$chunks = @(
    @{ chunk_id = 'one'; parent_id = 'manual'; title = $manual; content = 'Error E07' }
    @{ chunk_id = 'two'; parent_id = 'warranty'; title = $warranty; content = 'Service prices' }
)
$semantic = @{ defaultConfiguration = 'semantic-config' }
$state = @{ index = $null; uploads = 0; agents = @(); sources = @{}; knowledgeBases = @(); probes = @() }

class MockNotFound : System.Exception {
    [hashtable]$Response = @{ StatusCode = 404 }
}

function az {
    $global:LASTEXITCODE = 0
    switch ($args[0..1] -join ' ') {
        'account show' { @{ id = $subscription; state = 'Enabled'; tenantId = $tenant; user = @{ type = 'user'; name = 'demo' } } | ConvertTo-Json }
        'group exists' { 'true' }
        'group show' { @{ id = "/subscriptions/$subscription/resourceGroups/rg-ragdemo"; name = 'rg-ragdemo'; location = 'swedencentral'; tags = @{ purpose = 'foundry-rag-demo'; ragDemoEnvironment = 'ragdemo'; ragDemoToken = 'abcd123456789' } } | ConvertTo-Json }
        'account get-access-token' {
            $payload = @{ oid = $user; tid = $tenant } | ConvertTo-Json -Compress
            $encoded = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($payload)).TrimEnd('=')
            "header.$encoded.signature"
        }
        default { throw "Unexpected Azure CLI call: $($args -join ' ')" }
    }
}

function Invoke-RestMethod {
    param($Method, $Uri, $Headers, $TimeoutSec, $MaximumRedirection, $ContentType, $Body)
    $op = "$Method $(([uri]$Uri).AbsolutePath)"
    $request = if ($Body) { $Body | ConvertFrom-Json -AsHashtable }
    switch -Regex ($op) {
        "^POST /indexes\('technical-docs'\)/docs/search\.post\.search$" {
            return @{ '@odata.count' = $chunks.Count; value = $chunks }
        }
        "^GET /indexes\('technical-docs'\)$" { return @{ semantic = $semantic } }
        "^GET /indexes\('technical-docs-acl'\)$" {
            if (-not $state.index) { throw [MockNotFound]::new() }
            return $state.index | ConvertTo-Json -Depth 20 | ConvertFrom-Json
        }
        "^PUT /indexes\('technical-docs-acl'\)$" {
            if ($state.index -and -not $Headers['If-Match']) { throw 'ACL index update lacked its ETag.' }
            $request['@odata.etag'] = 'demo-etag'
            $state.index = $request
            return
        }
        '^POST .*?/docs/search\.index$' {
            if ($request.value[0].userIds[0] -ne $user -or $request.value[1].userIds.Count -ne 0) { throw 'Incorrect user grants.' }
            $state.uploads++
            return @{ value = @(foreach ($entry in $request.value) { @{ status = $true } }) }
        }
        "^POST /indexes\('technical-docs-acl'\)/docs/search\.post\.search$" {
            if (-not $Headers['x-ms-query-source-authorization']) { throw 'Missing delegated user.' }
            return @{ '@odata.count' = 1; value = @($chunks[0]) }
        }
        '^PUT /knowledgesources' {
            $state.sources[$request.name] = $request.searchIndexParameters.searchIndexName
            return
        }
        '^PUT /knowledgebases' {
            if ($request.models[0].azureOpenAIParameters.modelName -ne $demoModel) { throw 'Planner model was not propagated.' }
            $state.knowledgeBases += "$($request.name):$($state.sources[$request.knowledgeSources[0].name])"
            return
        }
        "^POST /knowledgebases\('technical-documents-kb'\)/retrieve$" {
            return [pscustomobject]@{ references = @(@{}); activity = @([pscustomobject]@{ type = 'modelQueryPlanning' }) }
        }
        "^POST /knowledgebases\('technical-documents-acl-kb'\)/retrieve$" {
            if ($Headers['x-ms-query-source-authorization'] -and $request.knowledgeSourceParams[0].filterAddOn -match $manual) {
                return [pscustomobject]@{ references = @([pscustomobject]@{ sourceData = [pscustomobject]@{ title = $manual } }) }
            }
            return [pscustomobject]@{ references = @() }
        }
        '^PUT .*/connections/' { return }
        '^POST .*/agents/([^/]+)/versions$' {
            if ($request.definition.model -ne $demoModel -or $request.definition.tools[0].type -ne 'mcp') { throw 'Incorrect agent definition.' }
            $state.agents += $Matches[1]
            return @{ version = '1' }
        }
        '^POST .*/openai/v1/responses$' {
            $state.probes += $request.agent_reference.name
            return '{"status":"completed","output":[{"type":"mcp_call","name":"knowledge_base_retrieve"},{"type":"message","content":[{"annotations":[{"type":"url_citation","url":"https://example.test/"}]}]}]}' | ConvertFrom-Json
        }
        default { throw "Unexpected API call: $op" }
    }
}

$setup = Join-Path $root 'scripts\configure-foundry-iq.ps1'
foreach ($run in 1, 2) {
    $state.agents = @()
    $state.knowledgeBases = @()
    $state.probes = @()
    & $setup -Subscription $subscription -ChatDeployment $demoModel
    if (($state.agents -join ',') -ne 'agent-foundry-iq,agent-foundry-iq-acl' -or
        ($state.knowledgeBases -join ',') -ne 'technical-documents-kb:technical-docs,technical-documents-acl-kb:technical-docs-acl' -or
        ($state.probes -join ',') -ne ($state.agents -join ',') -or $state.uploads -ne 1) {
        throw "Unexpected Foundry IQ deployment on run $run."
    }
}
