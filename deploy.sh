#!/usr/bin/env bash
# =============================================================================
# Despliega de principio a fin la demo "RAG con Microsoft Foundry sobre Blob Storage"
#   1. Login en Azure y selección de suscripción
#   2. Infraestructura con Bicep (infra/main.bicep, ámbito suscripción)
#   3. Documentos de ejemplo a Blob Storage
#   4. Pipeline de AI Search: origen de datos, índice, skillset e indexador
#   5. Dos agentes de Foundry IQ y sus bases de conocimiento, con y sin ACL
#   6. demo/.env para el cliente de consola
#
# Uso:
#   ./deploy.sh --subscription <subscription-guid> --skip-login
# Opciones: --tenant <id> --env <nombre> --location <región> --chat-model <m> --chat-model-version <v>
#           --embedding-model <m> --embedding-model-version <v> --skip-login --yes
# Etapas: --infra-only [--private-blob] | --rbac-only [--operator-object-id <guid>] | --skip-rbac | --resume-private-blob
# =============================================================================
set -euo pipefail
export MSYS_NO_PATHCONV=1   # Git Bash en Windows: no reescribir rutas /subscriptions/...

SUBSCRIPTION=""
TENANT_ID=""
ENV_NAME="ragdemo"
LOCATION="swedencentral"
CHAT_MODEL="gpt-5-mini"
CHAT_MODEL_VERSION="2025-08-07"
EMB_MODEL="text-embedding-3-large"
EMB_MODEL_VERSION="1"
SKIP_LOGIN=false
ASSUME_YES=false
MODE=full
PRIVATE_BLOB=false
OPERATOR_ID=''

while [[ $# -gt 0 ]]; do
  case "$1" in
    --subscription) SUBSCRIPTION="$2"; shift 2 ;;
    --tenant) TENANT_ID="$2"; shift 2 ;;
    --env) ENV_NAME="$2"; shift 2 ;;
    --location) LOCATION="$2"; shift 2 ;;
    --chat-model) CHAT_MODEL="$2"; shift 2 ;;
    --chat-model-version) CHAT_MODEL_VERSION="$2"; shift 2 ;;
    --embedding-model) EMB_MODEL="$2"; shift 2 ;;
    --embedding-model-version) EMB_MODEL_VERSION="$2"; shift 2 ;;
    --skip-login) SKIP_LOGIN=true; shift ;;
    --yes|-y) ASSUME_YES=true; shift ;;
    --private-blob) PRIVATE_BLOB=true; shift ;;
    --infra-only|--rbac-only|--skip-rbac|--resume-private-blob)
      [[ "$MODE" == full ]] || { echo 'Indica una sola etapa especial.' >&2; exit 1; }
      MODE="${1#--}"; shift ;;
    --operator-object-id) OPERATOR_ID="$2"; shift 2 ;;
    -h|--help) sed -n '2,17p' "$0"; exit 0 ;;
    *) echo "Opción desconocida: $1"; exit 1 ;;
  esac
done

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$ROOT/scripts/lifecycle.sh"
INDEX_NAME="docs-tecnicos"
SEARCH_API="2024-07-01"
DEPLOYMENT_NAME="foundry-rag-demo-${ENV_NAME}"
TMP_DIR="$(mktemp -d)"
STARTED=false
trap 'rc=$?; rm -rf "$TMP_DIR"; if [[ $rc -ne 0 && $STARTED == true ]]; then
  printf "Si quedaron recursos, vuelve a ejecutar deploy o usa cleanup.sh --subscription %s --env %s.\n" "$SUBSCRIPTION" "$ENV_NAME" >&2
fi' EXIT

# ----------------------------------------------------------------------------- utilidades
step() { printf '\n\033[36m==> %s\033[0m\n' "$1"; }
ok()   { printf '    \033[32m%s\033[0m\n' "$1"; }
note() { printf '    \033[33m%s\033[0m\n' "$1"; }

# Reintenta un comando (propagación de RBAC). Uso: retry "descripción" cmd args...
retry() {
  local what="$1"; shift
  local max=20 delay=20 i=1
  while true; do
    if "$@" 2>"$TMP_DIR/err"; then return 0; fi
    if [[ $i -ge $max ]]; then cat "$TMP_DIR/err" >&2; echo "No se pudo completar: $what" >&2; exit 1; fi
    note "$what - reintento $i/$max en ${delay}s ($(grep -m1 . "$TMP_DIR/err" || true))" >&2
    sleep "$delay"; i=$((i+1))
  done
}

# Escapa un valor para usarlo como reemplazo en sed
sed_escape() { printf '%s' "$1" | sed -e 's/[\/&|]/\\&/g'; }

# render <plantilla> <salida> CLAVE=valor ...   (sustituye __CLAVE__)
render() {
  local tpl="$1" out="$2"; shift 2
  cp "$tpl" "$out"
  local kv key val
  for kv in "$@"; do
    key="${kv%%=*}"; val="${kv#*=}"
    sed -i.bak -e "s|__${key}__|$(sed_escape "$val")|g" "$out" && rm -f "$out.bak"
  done
  if grep -qE '__[A-Z_]+__' "$out"; then echo "Quedan marcadores sin sustituir en $tpl" >&2; exit 1; fi
}

require_model() {
  local name="$1" version="$2" sku="$3" available
  available="$(az_tsv cognitiveservices model list --subscription "$SUBSCRIPTION" --location "$LOCATION" \
    --query "[?model.name == '$name' && model.version == '$version'].model.skus[].name")"
  grep -Fxq "$sku" <<< "$available" || die "No disponible en $LOCATION: $name $version ($sku)."
  ok "$name $version ($sku)"
}

out() { az_tsv deployment sub show --subscription "$SUBSCRIPTION" --name "$DEPLOYMENT_NAME" --query "properties.outputs.$1.value"; }

# ----------------------------------------------------------------------------- 0. prerrequisitos
step "Comprobando prerrequisitos"
command -v az >/dev/null || { echo "Instala Azure CLI: https://aka.ms/installazurecli"; exit 1; }
ok "Azure CLI encontrado"
if [[ "$MODE" != infra-only && "$MODE" != rbac-only ]]; then
  command -v pwsh >/dev/null || die 'Instala PowerShell 7 (pwsh) para crear los agentes de Foundry IQ.'
fi
[[ "$SUBSCRIPTION" =~ $subscription_pattern ]] || die 'Indica el GUID exacto de la suscripción.'
[[ "$ENV_NAME" =~ $environment_pattern && "$LOCATION" =~ ^[a-z0-9]+$ ]] ||
  die 'Usa un nombre de entorno válido y el código de región en minúsculas.'
[[ -z "$OPERATOR_ID" || ( "$MODE" == rbac-only && "$OPERATOR_ID" =~ $subscription_pattern ) ]] ||
  die '--operator-object-id requiere un GUID y --rbac-only.'
[[ "$PRIVATE_BLOB" == false || "$MODE" == infra-only ]] ||
  die '--private-blob requiere --infra-only. Aprueba el enlace antes de continuar con --resume-private-blob.'
for param in "$CHAT_MODEL" "$CHAT_MODEL_VERSION" "$EMB_MODEL_VERSION"; do
  [[ "$param" =~ ^[a-zA-Z0-9._-]+$ ]] || die "Modelo o versión no válidos: $param"
done
case "$EMB_MODEL" in
  text-embedding-3-large) EMB_DIMS=3072 ;;
  text-embedding-3-small|text-embedding-ada-002) EMB_DIMS=1536 ;;
  *) die "El pipeline no admite el modelo de embeddings $EMB_MODEL." ;;
esac

# ----------------------------------------------------------------------------- 1. login
step "Iniciando sesión en Azure"
if [[ "$SKIP_LOGIN" == false ]]; then
  if [[ -n "$TENANT_ID" ]]; then az login --tenant "$TENANT_ID" --output none; else az login --output none; fi
fi
require_subscription
TENANT="$(az_tsv account show --subscription "$SUBSCRIPTION" --query tenantId)"
[[ -z "$TENANT_ID" || "$TENANT" == "$TENANT_ID" ]] || die "El tenant de la suscripción no coincide con $TENANT_ID."
ACCOUNT_TYPE="$(az_tsv account show --subscription "$SUBSCRIPTION" --query user.type)"
if [[ "$MODE" != infra-only && "$MODE" != rbac-only && "$ACCOUNT_TYPE" != user ]]; then
  die 'La demo ACL requiere iniciar sesión en Azure CLI con el usuario de Microsoft Entra que va a probar los agentes.'
fi
ok "Suscripción : $(az_tsv account show --subscription "$SUBSCRIPTION" --query name) ($SUBSCRIPTION)"
ok "Tenant      : $TENANT"
inspect_group
if [[ "$MODE" == rbac-only ]]; then
  [[ -n "$GROUP_TOKEN" ]] || die "Ejecuta --infra-only para crear $RG antes de asignar roles."
else
  [[ -z "$GROUP_LOCATION" || "$GROUP_LOCATION" == "$LOCATION" ]] || die 'Usa la región original o elimina primero el entorno.'
fi
if [[ -n "$GROUP_TOKEN" && "$PRIVATE_BLOB" == false && "$MODE" != rbac-only && "$MODE" != resume-private-blob ]]; then
  network="$(az_tsv storage account list --subscription "$SUBSCRIPTION" --resource-group "$RG" \
    --query "[?name=='st$GROUP_TOKEN'].publicNetworkAccess | [0]")"
  [[ -z "$network" || "$network" == Enabled || "$network" == None ]] ||
    die 'Blob Storage no tiene red pública. Usa --infra-only --private-blob para infraestructura o --resume-private-blob para inicializar los datos privados.'
fi
PRINCIPAL_ID="$(arm_principal "$TENANT")"
ok "Identidad ARM: $(az_tsv account show --subscription "$SUBSCRIPTION" --query user.name) ($PRINCIPAL_ID)"
PRINCIPAL_TYPE=User
if [[ -z "$OPERATOR_ID" && "$ACCOUNT_TYPE" != user ]]; then
  PRINCIPAL_TYPE=ServicePrincipal
fi
OPERATOR_ID="${OPERATOR_ID:-$PRINCIPAL_ID}"

apply_demo_roles() {
  local account_name="aif-$GROUP_TOKEN" search_name="srch-$GROUP_TOKEN" account_identity search_identity project_identity search_scope role
  account_identity="$(az_tsv cognitiveservices account show --subscription "$SUBSCRIPTION" \
    --resource-group "$RG" --name "$account_name" --query identity.principalId)"
  search_identity="$(az_tsv search service show --subscription "$SUBSCRIPTION" \
    --resource-group "$RG" --name "$search_name" --query identity.principalId)"
  project_identity="$(az_tsv rest --subscription "$SUBSCRIPTION" --method get \
    --url "https://management.azure.com/subscriptions/$SUBSCRIPTION/resourceGroups/$RG/providers/Microsoft.CognitiveServices/accounts/$account_name/projects/proj-rag-demo?api-version=2025-06-01" \
    --query identity.principalId)"
  [[ "$account_identity" =~ $subscription_pattern && "$search_identity" =~ $subscription_pattern && "$project_identity" =~ $subscription_pattern ]] ||
    die 'No se encontraron las identidades administradas de Foundry, su proyecto y Search.'
  local args=(--subscription "$SUBSCRIPTION" --resource-group "$RG" --name foundry-rag-demo-rbac
    --template-file "$(az_path "$ROOT/infra/modules/rbac.bicep")" --parameters
    "accountName=$account_name" "searchName=$search_name" "storageName=st$GROUP_TOKEN"
    "accountPrincipalId=$account_identity" "searchPrincipalId=$search_identity"
    "userPrincipalId=$OPERATOR_ID" "userPrincipalType=$PRINCIPAL_TYPE")
  step "Aplicando roles de la demo en $RG para $OPERATOR_ID"
  if ! az deployment group validate "${args[@]}" --validation-level Provider -o none ||
     ! az deployment group create "${args[@]}" -o none; then
    die "Una cuenta con permisos de despliegue y de asignación de estos roles en $RG debe ejecutar deploy.sh --subscription $SUBSCRIPTION --env $ENV_NAME --rbac-only --operator-object-id $OPERATOR_ID. Luego reintenta con --skip-rbac."
  fi
  search_scope="/subscriptions/$SUBSCRIPTION/resourceGroups/$RG/providers/Microsoft.Search/searchServices/$search_name"
  for role in 8ebe5a00-799e-43f5-93ac-243d3dce84a7 7ca78c08-252a-4471-8644-bb5ff32d4ba0; do
    az role assignment create --subscription "$SUBSCRIPTION" --assignee-object-id "$project_identity" \
      --assignee-principal-type ServicePrincipal --role "$role" --scope "$search_scope" -o none
  done
}

echo
if [[ "$MODE" == rbac-only ]]; then
  echo "    Solo se asignarán roles en $RG al operador $OPERATOR_ID y a las identidades de la demo."
elif [[ "$MODE" == resume-private-blob ]]; then
  echo "    Se inicializarán Search y Foundry usando los blobs que ya se cargaron por la red privada."
else
  echo "    Se creará o actualizará '${RG}' en '${LOCATION}'."
  echo "    Coste aproximado: AI Search Basic (~2,5 USD/día) + consumo de modelos (céntimos en una demo)."
fi
if [[ "$ASSUME_YES" == false ]]; then
  read -r -p "    ¿Continuar? (s/N) " answer
  [[ "$answer" =~ ^([sS]|[sS][iI]|[yY])$ ]] || { note "Cancelado."; exit 0; }
fi
if [[ "$MODE" == rbac-only ]]; then apply_demo_roles; exit 0; fi

if [[ "$MODE" != resume-private-blob ]]; then
# ----------------------------------------------------------------------------- 2. proveedores y modelos
step "Registrando proveedores de recursos"
providers=(Microsoft.CognitiveServices Microsoft.Search Microsoft.Storage Microsoft.OperationalInsights Microsoft.Insights)
if [[ "$PRIVATE_BLOB" == true ]]; then providers+=(Microsoft.Network Microsoft.ManagedIdentity Microsoft.Compute); fi
for ns in "${providers[@]}"; do
  state="$(az_tsv provider show --subscription "$SUBSCRIPTION" --namespace "$ns" --query registrationState)"
  if [[ "$state" != "Registered" ]]; then note "Registrando $ns ..."; az provider register --subscription "$SUBSCRIPTION" --namespace "$ns" --wait; fi
  ok "$ns registrado"
done

step "Comprobando disponibilidad de modelos en $LOCATION"
require_model "$CHAT_MODEL" "$CHAT_MODEL_VERSION" GlobalStandard
require_model "$EMB_MODEL" "$EMB_MODEL_VERSION" Standard

# ----------------------------------------------------------------------------- 3. Bicep
step "Desplegando la infraestructura con Bicep (5-10 minutos)"
PARAMS=(
  "environmentName=$ENV_NAME"
  "location=$LOCATION"
  "chatModelName=$CHAT_MODEL"
  "chatModelVersion=$CHAT_MODEL_VERSION"
  "embeddingModelName=$EMB_MODEL"
  "embeddingModelVersion=$EMB_MODEL_VERSION"
  "privateBlob=$PRIVATE_BLOB"
)

STARTED=true
az deployment sub create --subscription "$SUBSCRIPTION" \
  --name "$DEPLOYMENT_NAME" \
  --location "$LOCATION" \
  --template-file "$(az_path "$ROOT/infra/main.bicep")" \
  --parameters "${PARAMS[@]}" \
  --output none

if [[ "$MODE" == infra-only ]]; then
  ok "Infraestructura lista en $RG. Faltan los permisos y la inicialización de la demo."
  if [[ "$PRIVATE_BLOB" == true ]]; then note 'Aprueba la conexión ragdemo-blob en Storage antes de inicializar la demo privada.'; fi
  exit 0
fi
if [[ "$MODE" != skip-rbac ]]; then inspect_group; apply_demo_roles; fi
else
  [[ -n "$GROUP_TOKEN" ]] || die 'No existe la infraestructura de la demo.'
  [[ "$(az_tsv deployment sub show --subscription "$SUBSCRIPTION" --name "$DEPLOYMENT_NAME" --query properties.provisioningState)" == Succeeded ]] ||
    die 'La infraestructura no tiene un despliegue correcto.'
  link="$(az_tsv search shared-private-link-resource show --subscription "$SUBSCRIPTION" -g "$RG" \
    --service-name "srch-$GROUP_TOKEN" --name ragdemo-blob --query 'properties.[status,provisioningState,groupId,privateLinkResourceId]')"
  expected="$(printf 'Approved\nSucceeded\nblob\n/subscriptions/%s/resourceGroups/%s/providers/Microsoft.Storage/storageAccounts/st%s' \
    "$SUBSCRIPTION" "$RG" "$GROUP_TOKEN")"
  [[ "$(printf '%s' "$link" | tr '[:upper:]' '[:lower:]')" == "$(printf '%s' "$expected" | tr '[:upper:]' '[:lower:]')" ]] ||
    die 'ragdemo-blob debe estar aprobado, aprovisionado y apuntar al Blob Storage de la demo.'
fi
write_az_data_headers https://search.azure.com "$TMP_DIR/search-headers.json"
SEARCH_HEADERS="@$(az_path "$TMP_DIR/search-headers.json")"

RG="$(out resourceGroupName)"
STORAGE="$(out storageAccountName)"
STORAGE_ID="$(out storageAccountId)"
CONTAINER="$(out storageContainer)"
SEARCH_ENDPOINT="$(out searchEndpoint)"
SEARCH_NAME="$(out searchServiceName)"
FOUNDRY_ACCOUNT="$(out foundryAccountName)"
PROJECT_NAME="$(out foundryProjectName)"
PROJECT_ENDPOINT="$(out foundryProjectEndpoint)"
OPENAI_ENDPOINT="$(out openAiEndpoint)"
CHAT_DEPLOYMENT="$(out chatDeployment)"
EMB_DEPLOYMENT="$(out embeddingDeployment)"
EMB_MODEL_OUT="$(out embeddingModel)"
ok "Grupo de recursos : $RG"
ok "Foundry           : $FOUNDRY_ACCOUNT / $PROJECT_NAME"
ok "AI Search         : $SEARCH_NAME"
ok "Storage           : $STORAGE"

# ----------------------------------------------------------------------------- 4. documentos a Blob
step "Subiendo documentos de ejemplo a Blob Storage"
private_execution=''
if [[ "$MODE" == resume-private-blob ]]; then
  private_execution=', "executionEnvironment": "private"'
  ok 'Se omite la carga local de los blobs.'
  case "$EMB_MODEL_OUT" in
    text-embedding-3-large) EMB_DIMS=3072 ;;
    text-embedding-3-small|text-embedding-ada-002) EMB_DIMS=1536 ;;
    *) die "El pipeline no admite el modelo de embeddings $EMB_MODEL_OUT." ;;
  esac
else
  retry "Subida a Blob" az storage blob upload-batch --subscription "$SUBSCRIPTION" \
    --account-name "$STORAGE" --destination "$CONTAINER" --source "$(az_path "$ROOT/data/blob")" \
    --auth-mode login --overwrite --only-show-errors --output none
  ok "Documentos subidos al contenedor '$CONTAINER'"
fi

# ----------------------------------------------------------------------------- 5. AI Search
step "Creando el pipeline de indexación en Azure AI Search"
SEARCH_VALUES=(
  "DATASOURCE_NAME=${INDEX_NAME}-ds"
  "INDEX_NAME=${INDEX_NAME}"
  "SKILLSET_NAME=${INDEX_NAME}-skillset"
  "INDEXER_NAME=${INDEX_NAME}-indexer"
  "STORAGE_ID=${STORAGE_ID}"
  "CONTAINER=${CONTAINER}"
  "OPENAI_ENDPOINT=${OPENAI_ENDPOINT}"
  "EMBEDDING_DEPLOYMENT=${EMB_DEPLOYMENT}"
  "EMBEDDING_MODEL=${EMB_MODEL_OUT}"
  "EMBEDDING_DIMENSIONS=${EMB_DIMS}"
  "PRIVATE_EXECUTION=${private_execution}"
)
for pair in "datasource.json:datasources('${INDEX_NAME}-ds')" \
            "index.json:indexes('${INDEX_NAME}')" \
            "skillset.json:skillsets('${INDEX_NAME}-skillset')" \
            "indexer.json:indexers('${INDEX_NAME}-indexer')"; do
  file="${pair%%:*}"; path="${pair#*:}"
  render "$ROOT/search/$file" "$TMP_DIR/$file" "${SEARCH_VALUES[@]}"
  retry "AI Search: $path" az rest --subscription "$SUBSCRIPTION" --method put \
    --url "${SEARCH_ENDPOINT}/${path}?api-version=${SEARCH_API}" \
    --headers "$SEARCH_HEADERS" \
    --body "@$(az_path "$TMP_DIR/$file")" --output none
  ok "$path"
done

step "Esperando a que el indexador procese los documentos"
INDEXER_URL="${SEARCH_ENDPOINT}/indexers('${INDEX_NAME}-indexer')"
STATUS_ARGS=(rest --subscription "$SUBSCRIPTION" --method get --url "${INDEXER_URL}/search.status?api-version=${SEARCH_API}"
  --headers "$SEARCH_HEADERS")
initial="$(retry "Consultar el indexador" az_tsv "${STATUS_ARGS[@]}" --query 'lastResult.[status,startTime]')"
previous_start=''
if [[ "${initial%%$'\n'*}" != inProgress ]]; then
  previous_start="${initial#*$'\n'}"
  retry "Ejecutar el indexador" az rest --subscription "$SUBSCRIPTION" --method post \
    --url "${INDEXER_URL}/search.run?api-version=${SEARCH_API}" --headers "$SEARCH_HEADERS" -o none
fi
INDEXED=false
for i in $(seq 1 30); do
  sleep 15
  result="$(az_tsv "${STATUS_ARGS[@]}" --query 'lastResult.[status,startTime,itemsFailed]')"
  { IFS= read -r status; IFS= read -r start; IFS= read -r failed; } <<< "$result" || true
  if [[ -z "$start" || "$start" == None || "$start" == "$previous_start" || "$status" == inProgress ]]; then continue; fi
  if [[ "$status" != success || "$failed" != 0 ]]; then
    az "${STATUS_ARGS[@]}" --query 'lastResult' -o json >&2
    die "Indexación fallida ($status, $failed fallidos)."
  fi
  INDEXED=true
  break
done
[[ "$INDEXED" == true ]] || die 'Se agotó la espera del indexador. Revisa Azure AI Search antes de reintentar.'
count="$(az_tsv rest --subscription "$SUBSCRIPTION" --method get \
  --url "${SEARCH_ENDPOINT}/indexes('$INDEX_NAME')/docs/\$count?api-version=${SEARCH_API}" --headers "$SEARCH_HEADERS")"
[[ "$count" =~ ^[1-9][0-9]*$ ]] || die "El índice $INDEX_NAME no contiene fragmentos."
ok "Índice '$INDEX_NAME': $count fragmentos"

# ----------------------------------------------------------------------------- 6. agentes
step "Creando los agentes de Foundry IQ y sus bases de conocimiento"
pwsh -NoLogo -NoProfile -File "$(az_path "$ROOT/scripts/configure-foundry-iq.ps1")" \
  -Subscription "$SUBSCRIPTION" -EnvironmentName "$ENV_NAME" -ChatDeployment "$CHAT_DEPLOYMENT"

# ----------------------------------------------------------------------------- 7. .env
cat > "$ROOT/demo/.env" <<EOF
FOUNDRY_PROJECT_ENDPOINT=${PROJECT_ENDPOINT}
AGENT_NAME=agent-foundry-iq
AZURE_SUBSCRIPTION_ID=${SUBSCRIPTION}
AZURE_TENANT_ID=${TENANT}
AZURE_RESOURCE_GROUP=${RG}
SEARCH_ENDPOINT=${SEARCH_ENDPOINT}
SEARCH_INDEX=${INDEX_NAME}
STORAGE_ACCOUNT=${STORAGE}
STORAGE_CONTAINER=${CONTAINER}
EOF

step "¡Listo!"
cat <<EOF

  Portal de Foundry : https://ai.azure.com  (proyecto '${PROJECT_NAME}')
  Portal de Azure   : https://portal.azure.com/#@${TENANT}/resource/subscriptions/${SUBSCRIPTION}/resourceGroups/${RG}/overview
  Endpoint proyecto : ${PROJECT_ENDPOINT}

  Agentes           : agent-foundry-iq, agent-foundry-iq-acl

  Compara las respuestas de ambos agentes al preguntar por el error E07 y por las tarifas de servicio.

  Consola: cd demo && pip install -r requirements.txt && python chat.py
  Guion completo: GUION-DEMO.md
EOF
exit 0
