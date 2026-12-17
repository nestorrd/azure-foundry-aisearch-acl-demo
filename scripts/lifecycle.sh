subscription_pattern='^[[:xdigit:]]{8}(-[[:xdigit:]]{4}){3}-[[:xdigit:]]{12}$'
environment_pattern='^[a-z][a-z0-9-]{1,10}[a-z0-9]$'

die() { printf '%s\n' "$*" >&2; exit 1; }

az_tsv() { az "$@" -o tsv | tr -d '\r'; }
az_path() {
  if command -v cygpath >/dev/null; then cygpath -am "$1"; else printf '%s\n' "$1"; fi
}

arm_principal() {
  local jwt payload claims oid tid
  jwt="$(az_tsv account get-access-token --subscription "$SUBSCRIPTION" \
    --resource https://management.azure.com/ --query accessToken)" || return 1
  IFS=. read -r _ payload _ <<< "$jwt"
  [[ "${payload:-}" =~ ^[a-zA-Z0-9_-]+$ ]] || die 'Azure CLI no devolvió un token de ARM válido.'
  payload="${payload//-/+}"
  payload="${payload//_/\/}"
  while (( ${#payload} % 4 )); do payload+='='; done
  claims="$(printf '%s' "$payload" | base64 -d)" || return 1
  oid="$(sed -nE 's/.*"oid"[[:space:]]*:[[:space:]]*"([0-9a-fA-F-]+)".*/\1/p' <<< "$claims")"
  tid="$(sed -nE 's/.*"tid"[[:space:]]*:[[:space:]]*"([0-9a-fA-F-]+)".*/\1/p' <<< "$claims")"
  [[ "$oid" =~ $subscription_pattern && "$tid" == "$1" ]] || die 'El token de ARM no identifica un principal del tenant esperado.'
  printf '%s\n' "$oid"
}

write_az_data_headers() {
  local audience="$1" file="$2" token
  token="$(az_tsv account get-access-token --subscription "$SUBSCRIPTION" --resource "$audience" --query accessToken)" || return 1
  [[ "$token" =~ ^[a-zA-Z0-9._-]+$ ]] || die "No se pudo obtener el token para $audience."
  (umask 077; printf '{"Authorization":"Bearer %s","Content-Type":"application/json"}\n' "$token" > "$file")
}

require_subscription() {
  local active
  [[ "$SUBSCRIPTION" =~ $subscription_pattern ]] || die 'Indica el GUID exacto de la suscripción.'
  active="$(az_tsv account show --subscription "$SUBSCRIPTION" --query '[id,state]')" || return 1
  [[ "$(printf '%s' "$active" | tr '[:upper:]' '[:lower:]')" == "$(printf '%s' "$SUBSCRIPTION" | tr '[:upper:]' '[:lower:]')"$'\n'enabled ]] ||
    die "La suscripción $SUBSCRIPTION no coincide o no está habilitada."
}

inspect_group() {
  local exists metadata
  [[ "$ENV_NAME" =~ $environment_pattern ]] || die "Nombre de entorno no válido: $ENV_NAME"
  RG="rg-$ENV_NAME"
  GROUP_TOKEN=''
  GROUP_LOCATION=''
  exists="$(az_tsv group exists --subscription "$SUBSCRIPTION" --name "$RG")" || return 1
  if [[ "$exists" == false ]]; then return 0; fi
  [[ "$exists" == true ]] || die "No se pudo determinar si existe $RG."
  metadata="$(az_tsv group show --subscription "$SUBSCRIPTION" --name "$RG" \
    --query '[tags.purpose,tags.ragDemoEnvironment,tags.ragDemoToken,location]')" || return 1
  local purpose environment
  { IFS= read -r purpose; IFS= read -r environment; IFS= read -r GROUP_TOKEN; IFS= read -r GROUP_LOCATION; } <<< "$metadata"
  [[ "$purpose" == foundry-rag-demo && "$environment" == "$ENV_NAME" &&
     "$GROUP_TOKEN" =~ ^[a-z0-9]{13}$ && "$GROUP_LOCATION" =~ ^[a-z0-9]+$ ]] ||
    die "El grupo $RG no está identificado como grupo exclusivo de esta demo. No se modificará."
}
