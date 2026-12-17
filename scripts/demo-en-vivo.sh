#!/usr/bin/env bash
# Momento "en vivo" de la demo: sube un documento nuevo a Blob y relanza el indexador.
# Pregunta al agente por el error E07 antes y después de ejecutarlo.
set -euo pipefail
export MSYS_NO_PATHCONV=1
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$ROOT/scripts/lifecycle.sh"
FILE="${1:-$ROOT/data/demo-en-vivo/Boletin_Tecnico_BT-2026-14.pdf}"
while IFS='=' read -r key value; do
  case "$key" in
    AZURE_SUBSCRIPTION_ID|STORAGE_ACCOUNT|STORAGE_CONTAINER|SEARCH_ENDPOINT|SEARCH_INDEX)
      printf -v "$key" '%s' "$value" ;;
  esac
done < <(tr -d '\r' < "$ROOT/demo/.env")
SUBSCRIPTION="${AZURE_SUBSCRIPTION_ID:?Ejecuta deploy para generar demo/.env}"
require_subscription
INDEXER="${SEARCH_INDEX}-indexer"
tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT
write_az_data_headers https://search.azure.com "$tmp_dir/headers.json"
headers="@$(az_path "$tmp_dir/headers.json")"

echo "Subiendo $(basename "$FILE") a Blob Storage..."
az storage blob upload --subscription "$SUBSCRIPTION" --account-name "$STORAGE_ACCOUNT" --container-name "$STORAGE_CONTAINER" \
  --file "$(az_path "$FILE")" --name "$(basename "$FILE")" --auth-mode login --overwrite --only-show-errors --output none

echo "Relanzando el indexador..."
url="${SEARCH_ENDPOINT}/indexers('${INDEXER}')"
status_args=(rest --subscription "$SUBSCRIPTION" --method get --url "$url/search.status?api-version=2024-07-01" --headers "$headers")
before="$(az_tsv "${status_args[@]}" --query lastResult.startTime)"
az rest --subscription "$SUBSCRIPTION" --method post --url "$url/search.run?api-version=2024-07-01" \
  --headers "$headers" --output none

for i in $(seq 1 20); do
  sleep 10
  result="$(az_tsv "${status_args[@]}" --query 'lastResult.[status,startTime,itemsFailed]')"
  { IFS= read -r status; IFS= read -r start; IFS= read -r failed; } <<< "$result" || true
  if [[ -z "$start" || "$start" == None || "$start" == "$before" || "$status" == inProgress ]]; then continue; fi
  if [[ "$status" != success || "$failed" != 0 ]]; then
    az "${status_args[@]}" --query lastResult -o json >&2
    die 'Falló la indexación del boletín.'
  fi
  echo "Listo. Vuelve a preguntar al agente: '¿Qué hago con un error E07 en una X200 fabricada en julio de 2026?'"
  exit 0
done
die 'Se agotó la espera del indexador.'
