$SubscriptionPattern = '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$'
$EnvironmentPattern = '^[a-z][a-z0-9-]{1,10}[a-z0-9]$'

function Protect-AzArguments([string[]]$Arguments) {
    $usesCmd = (Get-Command az -ErrorAction Stop).Name -like '*.cmd'
    foreach ($argument in $Arguments) {
        # Windows az.cmd expands %*, so its intermediate shell needs literal quotes around OData URLs.
        if ($usesCmd -and $argument -match '^https://.*[&()]') { '"' + $argument + '"' }
        else { $argument }
    }
}

function Invoke-Az {
    $ErrorActionPreference = 'Continue'
    $protected = @(Protect-AzArguments $args)
    $result = & az @protected
    if ($LASTEXITCODE -ne 0) { throw "Falló el comando: az $($args -join ' ')" }
    return ($result -join "`n").Trim()
}

function Get-DemoAccount {
    param([string]$SubscriptionId)
    if ($SubscriptionId -notmatch $SubscriptionPattern) { throw 'Indica el GUID exacto de la suscripción.' }
    $account = Invoke-Az account show --subscription $SubscriptionId -o json | ConvertFrom-Json
    if ($account.id -ine $SubscriptionId -or $account.state -ne 'Enabled') {
        throw "La suscripción $SubscriptionId no coincide o no está habilitada."
    }
    return $account
}

function Get-ArmPrincipal([string]$SubscriptionId, [string]$ExpectedTenant) {
    $jwt = Invoke-Az account get-access-token --subscription $SubscriptionId --resource 'https://management.azure.com/' --query accessToken -o tsv
    $parts = $jwt.Split('.')
    if ($parts.Length -ne 3 -or $parts[1] -notmatch '^[a-zA-Z0-9_-]+$') { throw 'Azure CLI no devolvió un token de ARM válido.' }
    $payload = $parts[1].Replace('-', '+').Replace('_', '/')
    $payload = $payload.PadRight($payload.Length + ((4 - $payload.Length % 4) % 4), '=')
    $claims = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($payload)) | ConvertFrom-Json
    if ($claims.oid -notmatch $SubscriptionPattern -or $claims.tid -ine $ExpectedTenant) {
        throw 'El token de ARM no identifica un principal del tenant esperado.'
    }
    return $claims.oid
}

function Write-AzDataHeaders([string]$SubscriptionId, [string]$Audience, [string]$Path) {
    $token = Invoke-Az account get-access-token --subscription $SubscriptionId --resource $Audience --query accessToken -o tsv
    if ($token -notmatch '^[a-zA-Z0-9._-]+$') { throw "No se pudo obtener el token para $Audience." }
    $json = @{Authorization = "Bearer $token"; 'Content-Type' = 'application/json'} | ConvertTo-Json -Compress
    [IO.File]::WriteAllText($Path, $json, [Text.UTF8Encoding]::new($false))
}

function Get-AzApiHeaders([string]$SubscriptionId, [string]$Audience) {
    $accessToken = Invoke-Az account get-access-token --subscription $SubscriptionId --resource $Audience --query accessToken -o tsv
    return @{ Authorization = ("Bearer " + $accessToken) }
}

function Invoke-DemoApi($Method, $Uri, $Headers, $Body) {
    $request = @{
        Method = $Method
        Uri = $Uri
        Headers = $Headers
        TimeoutSec = 180
        MaximumRedirection = 0
    }
    if ($null -ne $Body) {
        $request.ContentType = 'application/json; charset=utf-8'
        $request.Body = ConvertTo-Json -InputObject $Body -Depth 50 -Compress
    }
    Invoke-RestMethod @request
}

function Test-FoundryIqCitation($ProjectUrl, $Headers, $AgentName, $Version) {
    if (-not $Version) { throw "Foundry did not return a version for $AgentName." }
    $result = Invoke-DemoApi POST "$ProjectUrl/openai/v1/responses" $Headers @{
        input = 'According to the AeroTherm X200 technical manual, what does error E07 mean? Cite the manual and answer in English.'
        agent_reference = @{ type = 'agent_reference'; name = $AgentName; version = $Version }
    }
    $call = $result.output | Where-Object { $_.type -eq 'mcp_call' -and $_.name -eq 'knowledge_base_retrieve' -and -not $_.error }
    $citation = $result.output.content.annotations | Where-Object { $_.type -eq 'url_citation' -and $_.url }
    if ($result.status -ne 'completed' -or -not $call -or -not $citation) {
        throw "$AgentName did not complete a knowledge base call with a citation."
    }
}

function Get-DemoGroup {
    param([string]$SubscriptionId, [string]$Environment)
    if ($Environment -cnotmatch $EnvironmentPattern) { throw "Nombre de entorno no válido: $Environment" }
    $name = "rg-$Environment"
    $exists = Invoke-Az group exists --subscription $SubscriptionId --name $name -o tsv
    if ($exists -eq 'false') { return }
    if ($exists -ne 'true') { throw "No se pudo determinar si existe $name." }
    $group = Invoke-Az group show --subscription $SubscriptionId --name $name -o json | ConvertFrom-Json
    if ($group.tags.purpose -cne 'foundry-rag-demo' -or
        $group.tags.ragDemoEnvironment -cne $Environment -or
        $group.tags.ragDemoToken -cnotmatch '^[a-z0-9]{13}$' -or
        $group.location -cnotmatch '^[a-z0-9]+$') {
        throw "El grupo $name no está identificado como grupo exclusivo de esta demo. No se modificará."
    }
    return $group
}
