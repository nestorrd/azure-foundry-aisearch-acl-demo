[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string]$Subscription,
    [string]$EnvironmentName = 'ragdemo'
)

$ErrorActionPreference = 'Stop'
$Root = Split-Path $PSScriptRoot -Parent
. (Join-Path $PSScriptRoot 'lifecycle.ps1')
$null = Get-DemoAccount $Subscription
$group = Get-DemoGroup $Subscription $EnvironmentName
if (-not $group) { throw 'El grupo de la demo no existe.' }
$storage = "st$($group.tags.ragDemoToken)"
$storeId = "$($group.id)/providers/Microsoft.Storage/storageAccounts/$storage"
$scope = "$storeId/blobServices/default/containers/documentos"
$uploadGroup = "$($group.name)-upload"
if ((Invoke-Az group exists --subscription $Subscription --name $uploadGroup -o tsv) -ne 'false') {
    throw "Ya existe $uploadGroup. Revisa ese grupo antes de reintentar."
}

$directory = Join-Path ([IO.Path]::GetTempPath()) ("rag-upload-" + [guid]::NewGuid().ToString('N'))
New-Item $directory -ItemType Directory | Out-Null
$ownsGroup = $false
$roleId = $null
try {
    $files = @{}
    Get-ChildItem (Join-Path $Root 'data\blob') -File | ForEach-Object {
        $files[$_.Name] = [Convert]::ToBase64String([IO.File]::ReadAllBytes($_.FullName))
    }
    if ($files.Count -eq 0) { throw 'No hay archivos para subir.' }

    Invoke-Az group create --subscription $Subscription --name $uploadGroup --location $group.location --tags 'purpose=foundry-rag-demo-upload' -o none | Out-Null
    $ownsGroup = $true
    $identity = Invoke-Az identity create --subscription $Subscription --resource-group $uploadGroup --name id-rag-upload -o json | ConvertFrom-Json
    $roleId = Invoke-Az role assignment create --subscription $Subscription --assignee-object-id $identity.principalId `
        --assignee-principal-type ServicePrincipal --role 'Storage Blob Data Contributor' --scope $scope --query id -o tsv

    $config = @{account = $storage; container = 'documentos'; clientId = $identity.clientId; files = $files}
    $scriptText = ([IO.File]::ReadAllText((Join-Path $PSScriptRoot 'private-upload-cloud.sh')) -replace "`r`n", "`n")
    $scriptText = $scriptText.Replace('__CONFIG__', ($config | ConvertTo-Json -Compress -Depth 4 -EscapeHandling EscapeNonAscii))
    $bytes = [Text.Encoding]::UTF8.GetBytes($scriptText)
    $memory = [IO.MemoryStream]::new()
    $gzip = [IO.Compression.GZipStream]::new($memory, [IO.Compression.CompressionLevel]::Optimal, $true)
    $gzip.Write($bytes, 0, $bytes.Length)
    $gzip.Dispose()
    $compressed = $memory.ToArray()
    $memory.Dispose()
    if ($compressed.Length -gt 65535) { throw 'Los documentos superan el límite de cloud-init para esta carga puntual.' }

    $key = Join-Path $directory 'ssh'
    & ssh-keygen -q -t ed25519 -N 'temporary-unused-key' -f $key
    if ($LASTEXITCODE -ne 0) { throw 'No se pudo generar la clave efímera de aprovisionamiento.' }
    $parameters = [ordered]@{
        '$schema' = 'https://schema.management.azure.com/schemas/2019-04-01/deploymentParameters.json#'
        contentVersion = '1.0.0.0'
        parameters = @{
            storageId = @{value = $storeId}
            cloudInit = @{value = [Convert]::ToBase64String($compressed)}
            sshPublicKey = @{value = [IO.File]::ReadAllText("$key.pub").Trim()}
            uploaderIdentityId = @{value = $identity.id}
        }
    }
    $file = Join-Path $directory 'parameters.json'
    [IO.File]::WriteAllText($file, ($parameters | ConvertTo-Json -Depth 5 -Compress))
    $arm = @('--subscription', $Subscription, '--resource-group', $uploadGroup, '--name', 'private-upload',
        '--template-file', (Join-Path $Root 'infra\private-upload.bicep'), '--parameters', "@$file", '-o', 'none')
    Invoke-Az deployment group validate @arm | Out-Null
    Invoke-Az deployment group create @arm | Out-Null
    $diagnosticsUrl = "https://management.azure.com/subscriptions/$Subscription/resourceGroups/$uploadGroup/providers/Microsoft.Compute/virtualMachines/vm-rag-upload/retrieveBootDiagnosticsData?api-version=2024-11-01"
    for ($i = 0; $i -lt 50; $i++) {
        $uri = & az rest --subscription $Subscription --method post --url $diagnosticsUrl --query serialConsoleLogBlobUri -o tsv --only-show-errors
        if ($LASTEXITCODE -eq 0 -and $uri) {
            $log = $null
            try {
                $log = (Invoke-WebRequest -Uri $uri -TimeoutSec 30 -UseBasicParsing).Content -split "`n"
            }
            catch {
                Write-Warning 'El registro de arranque todavía no está disponible.'
            }
            if ($log -match 'RAG_UPLOAD_COMPLETE') { Write-Host "Carga privada completada: $($files.Count) archivos."; return }
            if ($log -match 'RAG_UPLOAD_FAILED') { throw (($log -match 'RAG_UPLOAD_' | Select-Object -Last 4) -join "`n") }
        }
        Start-Sleep -Seconds 15
    }
    throw 'La VM no confirmó la carga privada.'
}
finally {
    Remove-Item -LiteralPath $directory -Recurse -Force
    try {
        if ($roleId) { Invoke-Az role assignment delete --subscription $Subscription --ids $roleId -o none | Out-Null }
    }
    finally {
        if ($ownsGroup) { Invoke-Az group delete --subscription $Subscription --name $uploadGroup --yes --no-wait -o none | Out-Null }
    }
}
