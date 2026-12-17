#!/usr/bin/env bash
# Elimina el grupo exclusivo de la demo y libera los nombres de Foundry y Log Analytics.
# Uso: ./cleanup.sh --subscription <subscription-guid> [--env ragdemo] [--yes]
set -euo pipefail
export MSYS_NO_PATHCONV=1
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$ROOT/scripts/lifecycle.sh"
SUBSCRIPTION=""; ENV_NAME="ragdemo"; ASSUME_YES=false
while [[ $# -gt 0 ]]; do
  case "$1" in
    --subscription) SUBSCRIPTION="$2"; shift 2 ;;
    --env) ENV_NAME="$2"; shift 2 ;;
    --yes|-y) ASSUME_YES=true; shift ;;
    *) echo "Opción desconocida: $1"; exit 1 ;;
  esac
done
require_subscription
inspect_group
if [[ -z "$GROUP_TOKEN" ]]; then echo "El grupo $RG no existe en $SUBSCRIPTION."; exit 0; fi
TOKEN="$GROUP_TOKEN"
LOCATION="$GROUP_LOCATION"
SCOPE="/subscriptions/$SUBSCRIPTION/resourceGroups/$RG/providers"
FOUNDRY="aif-$TOKEN"
WORKSPACE="log-$TOKEN"
FOUNDRY_ID="$SCOPE/Microsoft.CognitiveServices/accounts/$FOUNDRY"
PROJECT_ID="$FOUNDRY_ID/projects/proj-rag-demo"
WORKSPACE_ID="$SCOPE/Microsoft.OperationalInsights/workspaces/$WORKSPACE"
INSIGHTS_ID="$SCOPE/Microsoft.Insights/components/appi-$TOKEN"
STORAGE_ID="$SCOPE/Microsoft.Storage/storageAccounts/st$TOKEN"
STORAGE_TOPIC_PREFIX="$(printf '%s' "$SCOPE/Microsoft.EventGrid/systemTopics/st$TOKEN-" | tr '[:upper:]' '[:lower:]')"
SMART_ALERT_ID="$SCOPE/Microsoft.AlertsManagement/smartDetectorAlertRules/Failure Anomalies - appi-$TOKEN"
DELETED_ID="/subscriptions/$SUBSCRIPTION/providers/Microsoft.CognitiveServices/locations/$LOCATION/resourceGroups/$RG/deletedAccounts/$FOUNDRY"
ALLOWED_ROOTS=("$FOUNDRY_ID" "$WORKSPACE_ID"
  "$SCOPE/Microsoft.Search/searchServices/srch-$TOKEN"
  "$STORAGE_ID"
  "$INSIGHTS_ID")

inspect_resources() {
  local id expected allowed normalized root alert topic source subscriptions
  RESOURCES="$(az_tsv resource list --subscription "$SUBSCRIPTION" --resource-group "$RG" --query '[].id')"
  while IFS= read -r id; do
    [[ -z "$id" ]] && continue
    normalized="$(printf '%s' "$id" | tr '[:upper:]' '[:lower:]')"
    allowed=false
    for expected in "${ALLOWED_ROOTS[@]}"; do
      root="$(printf '%s' "$expected" | tr '[:upper:]' '[:lower:]')"
      if [[ "$normalized" == "$root" || "$normalized" == "$root/"* ]]; then allowed=true; break; fi
    done
    if [[ "$normalized" == "$(printf '%s' "$SMART_ALERT_ID" | tr '[:upper:]' '[:lower:]')" ]]; then
      alert="$(az_tsv resource show --subscription "$SUBSCRIPTION" --ids "$id" --api-version 2021-04-01 \
        --query '[properties.detector.id, properties.scope[0], properties.scope[1]]')"
      expected="$(printf '%s' "$INSIGHTS_ID" | tr '[:upper:]' '[:lower:]')"
      if [[ "$(printf '%s' "$alert" | tr '[:upper:]' '[:lower:]')" == "failureanomaliesdetector"$'\n'"$expected"$'\n'none ]]; then
        allowed=true
      fi
    fi
    # Defender can create this system topic on the demo's storage account.
    if [[ "$normalized" == "$STORAGE_TOPIC_PREFIX"* && "${normalized#"$STORAGE_TOPIC_PREFIX"}" =~ $subscription_pattern ]]; then
      topic="${id##*/}"
      source="$(az_tsv eventgrid system-topic show --subscription "$SUBSCRIPTION" --resource-group "$RG" \
        --name "$topic" --query '[source,topicType]')"
      subscriptions="$(az_tsv eventgrid system-topic event-subscription list --subscription "$SUBSCRIPTION" \
        --resource-group "$RG" --system-topic-name "$topic" --query '[].name')"
      expected="$(printf '%s\nmicrosoft.storage.storageaccounts' "$STORAGE_ID" | tr '[:upper:]' '[:lower:]')"
      if [[ "$(printf '%s' "$source" | tr '[:upper:]' '[:lower:]')" == "$expected" &&
        ( -z "$subscriptions" || "$subscriptions" == StorageAntimalwareSubscription ) ]]; then
        allowed=true
      fi
    fi
    [[ "$allowed" == true ]] || die "El grupo contiene un recurso ajeno a la demo. No se borrará: $id"
  done <<< "$RESOURCES"
}

inspect_deleted() {
  DELETED_ACCOUNTS="$(az_tsv cognitiveservices account list-deleted --subscription "$SUBSCRIPTION" --query '[].id')"
}
foundry_deleted() {
  grep -Fxiq -e "$FOUNDRY_ID" -e "$DELETED_ID" <<< "$DELETED_ACCOUNTS"
}

inspect_resources
if [[ "$ASSUME_YES" == false ]]; then
  echo "Suscripción: $(az_tsv account show --subscription "$SUBSCRIPTION" --query name) ($SUBSCRIPTION)"
  read -r -p "Escribe $RG para confirmar el borrado irreversible de la demo: " answer
  [[ "$answer" == "$RG" ]] || { echo "Cancelado."; exit 0; }
fi
was_live=false
if grep -Fxiq "$FOUNDRY_ID" <<< "$RESOURCES"; then
  was_live=true
  projects="$(az_tsv rest --subscription "$SUBSCRIPTION" --method get \
    --url "https://management.azure.com$FOUNDRY_ID/projects?api-version=2025-06-01" --query 'value[].id')"
  if [[ -n "$projects" ]]; then
    [[ "$(printf '%s' "$projects" | tr '[:upper:]' '[:lower:]')" == "$(printf '%s' "$PROJECT_ID" | tr '[:upper:]' '[:lower:]')" ]] ||
      die "Foundry contiene un proyecto ajeno a la demo. No se borrará: $projects"
    echo "Eliminando el proyecto de Foundry: proj-rag-demo"
    az resource delete --subscription "$SUBSCRIPTION" --ids "$PROJECT_ID" --api-version 2025-06-01 -o none
  fi
  echo "Eliminando Foundry: $FOUNDRY"
  az cognitiveservices account delete --subscription "$SUBSCRIPTION" --name "$FOUNDRY" --resource-group "$RG" -o none
fi

inspect_deleted
if [[ "$was_live" == true ]]; then
  for i in {1..12}; do
    foundry_deleted && break
    sleep 5
    inspect_deleted
  done
  foundry_deleted ||
    die "No aparece todavía el borrado temporal de $FOUNDRY. Se conserva $RG: vuelve a ejecutar cleanup."
fi
if foundry_deleted; then
  echo "Purgando Foundry: $FOUNDRY"
  az cognitiveservices account purge --subscription "$SUBSCRIPTION" --name "$FOUNDRY" --resource-group "$RG" --location "$LOCATION" -o none
  inspect_deleted
  if foundry_deleted; then
    die "La purga aún no se refleja. Se conserva $RG: vuelve a ejecutar cleanup."
  fi
fi
if grep -Fxiq "$WORKSPACE_ID" <<< "$RESOURCES"; then
  echo "Eliminando permanentemente Log Analytics: $WORKSPACE"
  az monitor log-analytics workspace delete --subscription "$SUBSCRIPTION" --resource-group "$RG" --name "$WORKSPACE" --force --yes -o none
fi

inspect_group
[[ "$TOKEN" == "$GROUP_TOKEN" ]] || die "El grupo $RG cambió durante la limpieza."
inspect_resources
echo "Eliminando $RG (puede tardar varios minutos)..."
az group delete --subscription "$SUBSCRIPTION" --name "$RG" --yes -o none
exists="$(az_tsv group exists --subscription "$SUBSCRIPTION" --name "$RG")"
[[ "$exists" == false ]] || die "Azure todavía no confirma el borrado de $RG."
echo "Eliminado: $RG."
