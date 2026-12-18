[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Subscription,
    [string]$EnvironmentName = 'ragdemo',
    [switch]$Configure
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lifecycle.ps1')
$account = Get-DemoAccount $Subscription
if ($account.user.type -ne 'user') { throw 'Sign in with a Microsoft Entra user account to run this demo.' }
$group = Get-DemoGroup $Subscription $EnvironmentName
if (-not $group) { throw "Deploy rg-$EnvironmentName before running the permissions demo." }

$searchUrl = "https://srch-$($group.tags.ragDemoToken).search.windows.net"
$apiVersion = '2026-10-01'
$indexName = 'technical-docs-acl'
$restrictedTitle = 'Warranties_and_Service_Rates_2026.pdf'
$accessToken = Invoke-Az account get-access-token --subscription $Subscription --resource 'https://search.azure.com' --query accessToken -o tsv
$headers = @{ Authorization = ("Bearer " + $accessToken) }

function Invoke-SearchApi($Method, $Path, $RequestHeaders, $Body) {
    $request = @{
        Method = $Method
        Uri = "$searchUrl/${Path}?api-version=$apiVersion"
        Headers = $RequestHeaders
        TimeoutSec = 30
        MaximumRedirection = 0
    }
    if ($null -ne $Body) {
        $request.ContentType = 'application/json; charset=utf-8'
        $request.Body = ConvertTo-Json -InputObject $Body -Depth 15 -Compress
    }
    Invoke-RestMethod @request
}

$searchPath = "indexes('$indexName')/docs/search.post.search"
$query = @{ search = '*'; select = 'title,chunk_id'; count = $true; top = 1000 }
$userHeaders = $headers.Clone()
$userHeaders['x-ms-query-source-authorization'] = $accessToken

if ($Configure) {
    $userId = Get-ArmPrincipal $Subscription $account.tenantId
    $source = Invoke-SearchApi POST "indexes('technical-docs')/docs/search.post.search" $headers @{
        search = '*'
        select = 'chunk_id,parent_id,title,content'
        count = $true
        top = 1000
    }
    $chunks = @($source.value)
    if ($chunks.Count -ne $source.'@odata.count' -or
        -not ($chunks | Where-Object title -eq $restrictedTitle) -or
        -not ($chunks | Where-Object title -ne $restrictedTitle)) {
        throw 'Expected a complete source snapshot containing the warranty file and other files.'
    }

    $indexPath = "indexes('$indexName')"
    $existing = $null
    try { $existing = Invoke-SearchApi GET $indexPath $headers }
    catch {
        if ([int]$_.Exception.Response.StatusCode -ne 404) { throw }
    }
    if ($existing) {
        if ($existing.permissionFilterOption -ne 'enabled' -or
            -not ($existing.fields | Where-Object permissionFilter -eq 'userIds')) {
            throw "$indexName exists but does not enforce the demo user ACLs."
        }
        Write-Host "Keeping the existing ACL snapshot and its grants."
    }
    else {
        $definition = @{
            name = $indexName
            description = 'Permission-filtered snapshot of the technical document chunks for the Foundry IQ ACL agent.'
            permissionFilterOption = 'enabled'
            fields = @(
                @{ name = 'chunk_id'; type = 'Edm.String'; key = $true }
                @{ name = 'parent_id'; type = 'Edm.String'; filterable = $true }
                @{ name = 'title'; type = 'Edm.String'; searchable = $true; filterable = $true }
                @{ name = 'content'; type = 'Edm.String'; searchable = $true }
                @{ name = 'userIds'; type = 'Collection(Edm.String)'; filterable = $true; retrievable = $false; searchable = $false; permissionFilter = 'userIds' }
            )
        }
        $createHeaders = $headers.Clone()
        $createHeaders['If-None-Match'] = '*'
        $null = Invoke-SearchApi PUT $indexPath $createHeaders $definition

        $records = @(foreach ($chunk in $chunks) {
            $grants = @()
            if ($chunk.title -ne $restrictedTitle) { $grants = @($userId) }
            @{
                '@search.action' = 'upload'
                chunk_id = $chunk.chunk_id
                parent_id = $chunk.parent_id
                title = $chunk.title
                content = $chunk.content
                userIds = $grants
            }
        })
        $upload = Invoke-SearchApi POST "indexes('$indexName')/docs/search.index" $headers @{ value = $records }
        if (@($upload.value).Count -ne $records.Count -or ($upload.value | Where-Object { -not $_.status })) {
            throw 'The demo index did not accept all chunks.'
        }
    }

    $allowedIds = @($chunks | Where-Object title -ne $restrictedTitle | ForEach-Object chunk_id | Sort-Object)
    $attempts = if ($existing) { 1 } else { 12 }
    for ($i = 0; $i -lt $attempts; $i++) {
        $visible = Invoke-SearchApi POST $searchPath $userHeaders $query
        $returnedIds = @($visible.value.chunk_id | Sort-Object)
        if ($visible.'@odata.count' -eq $allowedIds.Count -and -not (Compare-Object $allowedIds $returnedIds)) { break }
        if ($visible.value | Where-Object title -eq $restrictedTitle) { throw 'The restricted file was returned.' }
        if ($i + 1 -lt $attempts) { Start-Sleep -Seconds 2 }
    }
    if ($i -eq $attempts) { throw 'The ACL snapshot does not match the current index and signed-in demo user. Existing grants were not changed.' }
}
else {
    $visible = Invoke-SearchApi POST $searchPath $userHeaders $query
}

Write-Host "Indexed chunks visible to $($account.user.name): $($visible.'@odata.count')"
$visible.value | Group-Object title | Sort-Object Name | Select-Object @{n='File';e={$_.Name}}, @{n='Chunks';e={$_.Count}} | Format-Table -AutoSize
