<#
.SYNOPSIS
    Deletes the demo-only resource group and releases the Foundry and Log Analytics names.
.EXAMPLE
    ./cleanup.ps1 -Subscription <subscription-guid>
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string]$Subscription,
    [string]$EnvironmentName = "ragdemo",
    [switch]$Force
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'scripts/lifecycle.ps1')
$account = Get-DemoAccount $Subscription
$rg = "rg-$EnvironmentName"

$group = Get-DemoGroup $Subscription $EnvironmentName
if (-not $group) { Write-Host "Group $rg does not exist in $($account.name)."; exit 0 }
$token = $group.tags.ragDemoToken
$location = $group.location
$foundry = "aif-$token"
$workspace = "log-$token"
$scope = "/subscriptions/$Subscription/resourceGroups/$rg/providers"
$foundryId = "$scope/Microsoft.CognitiveServices/accounts/$foundry"
$projectId = "$foundryId/projects/proj-rag-demo"
$workspaceId = "$scope/Microsoft.OperationalInsights/workspaces/$workspace"
$insightsId = "$scope/Microsoft.Insights/components/appi-$token"
$storageId = "$scope/Microsoft.Storage/storageAccounts/st$token"
$storageTopicPrefix = "$scope/Microsoft.EventGrid/systemTopics/st$token-"
$smartAlertId = "$scope/Microsoft.AlertsManagement/smartDetectorAlertRules/Failure Anomalies - appi-$token"
$deletedId = "/subscriptions/$Subscription/providers/Microsoft.CognitiveServices/locations/$location/resourceGroups/$rg/deletedAccounts/$foundry"
$allowedRoots = @($foundryId, $workspaceId,
    "$scope/Microsoft.Search/searchServices/srch-$token",
    $storageId,
    $insightsId)

function Get-DemoResourceIds {
    $listed = Invoke-Az resource list --subscription $Subscription --resource-group $rg --query '[].id' -o json | ConvertFrom-Json
    foreach ($id in $listed) {
        $allowed = $allowedRoots | Where-Object { $id -ieq $_ -or $id.StartsWith("$_/", [StringComparison]::OrdinalIgnoreCase) }
        if ($id -ieq $smartAlertId) {
            $alert = Invoke-Az resource show --subscription $Subscription --ids $id --api-version 2021-04-01 -o json | ConvertFrom-Json
            $allowed = @($alert.properties.scope).Count -eq 1 -and $alert.properties.scope[0] -ieq $insightsId -and
                $alert.properties.detector.id -eq 'FailureAnomaliesDetector'
        }
        # Defender can create this system topic on the demo's storage account.
        if ($id.StartsWith($storageTopicPrefix, [StringComparison]::OrdinalIgnoreCase) -and
            $id.Substring($storageTopicPrefix.Length) -match $SubscriptionPattern) {
            $topicName = ($id -split '/')[-1]
            $topic = Invoke-Az eventgrid system-topic show --subscription $Subscription --resource-group $rg --name $topicName -o json | ConvertFrom-Json
            $eventSubscriptions = Invoke-Az eventgrid system-topic event-subscription list --subscription $Subscription `
                --resource-group $rg --system-topic-name $topicName --query '[].name' -o json | ConvertFrom-Json
            $allowed = $topic.source -ieq $storageId -and $topic.topicType -ieq 'Microsoft.Storage.StorageAccounts' -and
                @($eventSubscriptions | Where-Object { $_ -cne 'StorageAntimalwareSubscription' }).Count -eq 0
        }
        if (-not $allowed) { throw "The group contains a resource unrelated to the demo. It will not be deleted: $id" }
        $id
    }
}

function Test-FoundryDeleted {
    $ids = Invoke-Az cognitiveservices account list-deleted --subscription $Subscription --query '[].id' -o json | ConvertFrom-Json
    return ($ids -contains $foundryId -or $ids -contains $deletedId)
}

$resources = @(Get-DemoResourceIds)
if (-not $Force) {
    Write-Host "Subscription: $($account.name) ($Subscription) | Tenant: $($account.tenantId)"
    $answer = Read-Host "Type $rg to confirm the irreversible deletion of the demo"
    if ($answer -cne $rg) { Write-Host 'Cancelled.'; exit 0 }
}

$wasLive = $resources -contains $foundryId
if ($wasLive) {
    $projects = @(Invoke-Az rest --subscription $Subscription --method get `
        --url "https://management.azure.com$foundryId/projects?api-version=2025-06-01" --query 'value[].id' -o json | ConvertFrom-Json | Where-Object { $_ })
    if ($projects.Count -gt 0) {
        if ($projects.Count -ne 1 -or $projects[0] -ine $projectId) {
            throw "Foundry contains a project unrelated to the demo. It will not be deleted: $projects"
        }
        Write-Host 'Deleting Foundry project: proj-rag-demo'
        Invoke-Az resource delete --subscription $Subscription --ids $projectId --api-version 2025-06-01 -o none | Out-Null
    }
    Write-Host "Deleting Foundry: $foundry"
    Invoke-Az cognitiveservices account delete --subscription $Subscription --name $foundry --resource-group $rg -o none | Out-Null
}
$deleted = Test-FoundryDeleted
for ($i = 0; $wasLive -and -not $deleted -and $i -lt 12; $i++) {
    Start-Sleep -Seconds 5
    $deleted = Test-FoundryDeleted
}
if ($wasLive -and -not $deleted) { throw "The soft deletion of $foundry is not visible yet. Keeping ${rg}; run cleanup again." }
if ($deleted) {
    Write-Host "Purging Foundry: $foundry"
    Invoke-Az cognitiveservices account purge --subscription $Subscription --name $foundry --resource-group $rg --location $location -o none | Out-Null
    if (Test-FoundryDeleted) { throw "The purge is not visible yet. Keeping ${rg}; run cleanup again." }
}
if ($resources -contains $workspaceId) {
    Write-Host "Permanently deleting Log Analytics: $workspace"
    Invoke-Az monitor log-analytics workspace delete --subscription $Subscription --resource-group $rg --name $workspace --force --yes -o none | Out-Null
}

$currentGroup = Get-DemoGroup $Subscription $EnvironmentName
if ($currentGroup.tags.ragDemoToken -cne $token) { throw "Group $rg changed during cleanup." }
$null = Get-DemoResourceIds
Write-Host "Deleting $rg (this may take several minutes)..."
Invoke-Az group delete --subscription $Subscription --name $rg --yes -o none | Out-Null
$exists = Invoke-Az group exists --subscription $Subscription --name $rg -o tsv
if ($exists -ne 'false') { throw "Azure has not confirmed deletion of $rg yet." }
Write-Host "Deleted: $rg." -ForegroundColor Green
