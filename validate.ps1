<#
.SYNOPSIS
    Valida la infraestructura Bicep de la demo SIN crear ningún recurso en Azure.

.DESCRIPTION
    1. Compila main.bicep y cada módulo (az bicep build) y pasa el linter (az bicep lint). No requiere login.
    2. Comprueba que los modelos existen en la región y muestra la cuota libre.
    3. Validación previa de ARM (az deployment sub validate): esquemas, versiones de API, nombres, políticas y permisos.
    4. What-if (az deployment sub what-if): lista de recursos que se crearían.
    Todo se guarda en validacion.log.

.EXAMPLE
    ./validate.ps1 -Subscription "Caldova"

.EXAMPLE
    ./validate.ps1 -Offline        # solo compilación y linter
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
$LogFile = Join-Path $Root "validacion.log"
$Failures = New-Object System.Collections.Generic.List[string]
$Warnings = New-Object System.Collections.Generic.List[string]
[System.IO.File]::WriteAllText($LogFile, "Validación de la demo Foundry RAG - $(Get-Date -Format s)`n", (New-Object System.Text.UTF8Encoding($false)))

function Write-Log([string]$Text, [string]$Color = 'Gray') {
    Write-Host $Text -ForegroundColor $Color
    Add-Content -Path $LogFile -Value $Text -Encoding UTF8
}
function Write-Step([string]$Message) { Write-Log "`n==> $Message" 'Cyan' }

function Invoke-Check {
    # Ejecuta az, registra toda la salida (stdout + stderr) y anota el resultado
    param([Parameter(Mandatory)] [string]$What, [Parameter(Mandatory)] [string[]]$AzArgs, [switch]$WarnOnly)
    $ErrorActionPreference = 'Continue'
    Add-Content -Path $LogFile -Value "`n--- $What`n> az $($AzArgs -join ' ')" -Encoding UTF8
    $out = & az @AzArgs 2>&1 | ForEach-Object { "$_" }
    $code = $LASTEXITCODE
    $text = ($out -join "`n").Trim()
    if ($text) { Add-Content -Path $LogFile -Value $text -Encoding UTF8 }
    $hasWarning = $text -match '(?im)\bwarning\b'
    if ($code -ne 0) {
        if ($WarnOnly) { $Warnings.Add($What); Write-Log "    [AVISO] $What" 'Yellow' }
        else { $Failures.Add($What); Write-Log "    [ERROR] $What" 'Red' }
        if ($text) { Write-Host $text -ForegroundColor DarkYellow }
    }
    elseif ($hasWarning) {
        $Warnings.Add($What); Write-Log "    [AVISO] $What (ver avisos abajo)" 'Yellow'
        ($text -split "`n") | Where-Object { $_ -match '(?i)warning' } | ForEach-Object { Write-Host "        $_" -ForegroundColor DarkYellow }
    }
    else { Write-Log "    [OK]    $What" 'Green' }
    return @{ Code = $code; Output = $text }
}

if (-not (Get-Command az -ErrorAction SilentlyContinue)) {
    throw "No se encuentra Azure CLI. Instálalo desde https://aka.ms/installazurecli"
}

# ----------------------------------------------------------------------------- 1. compilación y linter
Write-Step "Compilando y pasando el linter a los Bicep (sin login)"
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
    Write-Log "`n    Modo -Offline: se omiten las comprobaciones contra Azure." 'Yellow'
}
else {
    # ------------------------------------------------------------------------- 2. login
    Write-Step "Iniciando sesión en Azure"
    if (-not $SkipLogin) {
        $ErrorActionPreference = 'Continue'
        if ($TenantId) { & az login --tenant $TenantId --output none } else { & az login --output none }
        $ErrorActionPreference = 'Stop'
        if ($LASTEXITCODE -ne 0) { throw "az login falló" }
    }
    if ($Subscription) { & az account set --subscription $Subscription; if ($LASTEXITCODE -ne 0) { throw "No se encuentra la suscripción '$Subscription'" } }
    $account = (& az account show -o json) -join "`n" | ConvertFrom-Json
    Write-Log "    Suscripción : $($account.name) ($($account.id))" 'Green'

    # ------------------------------------------------------------------------- 3. modelos y cuota
    Write-Step "Modelos y cuota en $Location"
    $ErrorActionPreference = 'Continue'
    foreach ($m in @(@{ Name = $ChatModel; Version = $ChatModelVersion; Sku = 'GlobalStandard' },
                     @{ Name = $EmbeddingModel; Version = $EmbeddingModelVersion; Sku = 'Standard' })) {
        $versions = @(& az cognitiveservices model list --location $Location --query "[?model.name=='$($m.Name)'].model.version" -o tsv 2>$null) |
            ForEach-Object { "$_".Trim() } | Where-Object { $_ } | Sort-Object -Unique
        if ($versions -contains $m.Version) { Write-Log "    [OK]    $($m.Name) $($m.Version) disponible" 'Green' }
        elseif ($versions) { $Warnings.Add("modelo $($m.Name)"); Write-Log "    [AVISO] $($m.Name) $($m.Version) no está; indica una de estas versiones al desplegar: $($versions -join ', ')" 'Yellow' }
        else { $Warnings.Add("modelo $($m.Name)"); Write-Log "    [AVISO] No se encontró $($m.Name) en $Location" 'Yellow' }

        $usage = (& az cognitiveservices usage list --location $Location --query "[?name.value=='OpenAI.$($m.Sku).$($m.Name)'] | [0].[currentValue, limit]" -o tsv 2>$null) -join ' '
        if ($usage.Trim()) {
            $parts = $usage.Trim() -split '\s+'
            $free = [double]$parts[1] - [double]$parts[0]
            $color = if ($free -ge 50) { 'Green' } else { $Warnings.Add("cuota $($m.Name)"); 'Yellow' }
            Write-Log "            cuota $($m.Sku): usado $($parts[0]) de $($parts[1]) (libre $free; la plantilla pide 50)" $color
        }
        else { Write-Log "            no se pudo leer la cuota de OpenAI.$($m.Sku).$($m.Name)" 'Yellow' }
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
    Write-Step "Validación previa de ARM (no crea nada)"
    $r = Invoke-Check -What "az deployment sub validate" -AzArgs (@("deployment", "sub", "validate", "--name", "foundry-rag-demo-$EnvironmentName-validate") + $common + @("--output", "json"))

    # ------------------------------------------------------------------------- 5. what-if
    Write-Step "What-if (no crea nada)"
    $r = Invoke-Check -What "az deployment sub what-if" -AzArgs (@("deployment", "sub", "what-if", "--name", "foundry-rag-demo-$EnvironmentName-whatif", "--no-pretty-print") + $common + @("--output", "json"))
    if ($r.Code -eq 0) {
        try {
            $json = $r.Output.Substring($r.Output.IndexOf('{'))
            $changes = ($json | ConvertFrom-Json).changes
            $changes | Group-Object changeType | ForEach-Object { Write-Log ("            {0,-8} {1}" -f $_.Name, $_.Count) }
            $changes | ForEach-Object { Write-Log ("            {0,-8} {1}" -f $_.changeType, ($_.resourceId -replace '^/subscriptions/[^/]+', '')) 'DarkGray' }
        }
        catch { Write-Log "            (no se pudo resumir el what-if; ver validacion.log)" 'Yellow' }
    }
}

# ----------------------------------------------------------------------------- resumen
Write-Step "Resumen"
if ($Failures.Count -eq 0 -and $Warnings.Count -eq 0) { Write-Log "    Todo correcto. Puedes ejecutar ./deploy.ps1" 'Green' }
if ($Warnings.Count) { Write-Log "    Avisos ($($Warnings.Count)): $($Warnings -join '; ')" 'Yellow' }
if ($Failures.Count) { Write-Log "    Errores ($($Failures.Count)): $($Failures -join '; ')" 'Red' }
Write-Log "    Detalle completo en: $LogFile"
if ($Failures.Count) { exit 1 } else { exit 0 }
