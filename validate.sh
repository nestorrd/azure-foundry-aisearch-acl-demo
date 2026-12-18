#!/usr/bin/env bash
# =============================================================================
# Validates the demo Bicep infrastructure WITHOUT creating Azure resources
#   1. az bicep build + az bicep lint for main.bicep and each module (no sign-in)
#   2. Model availability and remaining regional quota
#   3. az deployment sub validate  (ARM preflight)
#   4. az deployment sub what-if   (resources that would be created)
# All output is saved to validation.log.
#
# Usage:
#   ./validate.sh --subscription "Caldova"
#   ./validate.sh --offline              # build and lint only
# Options: --tenant <id> --env <name> --location <region> --chat-model <m>
#           --chat-model-version <v> --embedding-model <m> --embedding-model-version <v> --skip-login --private-blob
# =============================================================================
set -uo pipefail
export MSYS_NO_PATHCONV=1

SUBSCRIPTION=""; TENANT_ID=""; ENV_NAME="ragdemo"; LOCATION="swedencentral"
CHAT_MODEL="gpt-5-mini"; CHAT_MODEL_VERSION="2025-08-07"
EMB_MODEL="text-embedding-3-large"; EMB_MODEL_VERSION="1"
OFFLINE=false; SKIP_LOGIN=false; PRIVATE_BLOB=false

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
    --offline) OFFLINE=true; shift ;;
    --skip-login) SKIP_LOGIN=true; shift ;;
    --private-blob) PRIVATE_BLOB=true; shift ;;
    -h|--help) sed -n '2,15p' "$0"; exit 0 ;;
    *) echo "Unknown option: $1" >&2; exit 2 ;;
  esac
done

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$ROOT/scripts/lifecycle.sh"
LOG="$ROOT/validation.log"
TMP_DIR="$(mktemp -d)"; trap 'rm -rf "$TMP_DIR"' EXIT
FAILURES=(); WARNINGS=()
echo "Foundry RAG demo validation - $(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$LOG"

c_cyan=$'\033[36m'; c_green=$'\033[32m'; c_yellow=$'\033[33m'; c_red=$'\033[31m'; c_off=$'\033[0m'
log()  { echo "$*" >> "$LOG"; }
step() { echo; echo "${c_cyan}==> $*${c_off}"; log ""; log "==> $*"; }
ok()   { echo "${c_green}    [OK]    $*${c_off}"; log "    [OK]    $*"; }
warn() { echo "${c_yellow}    [WARNING] $*${c_off}"; log "    [WARNING] $*"; }
fail() { echo "${c_red}    [ERROR] $*${c_off}"; log "    [ERROR] $*"; }
info() { echo "            $*"; log "            $*"; }

LAST_OUT=""
check() {
  # check "<description>" az <args...>   -> logs stdout+stderr and records the result
  local what="$1"; shift
  log ""; log "--- $what"; log "> $*"
  LAST_OUT="$("$@" 2>&1)"; local code=$?
  [[ -n "$LAST_OUT" ]] && printf '%s\n' "$LAST_OUT" >> "$LOG"
  if [[ $code -ne 0 ]]; then
    FAILURES+=("$what"); fail "$what"; printf '%s\n' "$LAST_OUT" | head -n 40 | sed 's/^/        /'
  elif printf '%s' "$LAST_OUT" | grep -qi 'warning'; then
    WARNINGS+=("$what"); warn "$what (with warnings):"
    printf '%s\n' "$LAST_OUT" | grep -i 'warning' | sed 's/^/        /'
  else
    ok "$what"
  fi
  return $code
}

command -v az >/dev/null 2>&1 || { echo "Azure CLI was not found: https://aka.ms/installazurecli" >&2; exit 1; }

# ----------------------------------------------------------------------------- 1. build and lint
step "Building and linting the Bicep files (no sign-in)"
az bicep install >/dev/null 2>&1 || true
az bicep upgrade >/dev/null 2>&1 || true
info "$(az bicep version 2>&1 | tr '\n' ' ')"
for f in "$ROOT/infra/main.bicep" "$ROOT"/infra/modules/*.bicep; do
  rel="${f#"$ROOT"/}"
  check "build $rel" az bicep build --file "$(az_path "$f")" --outdir "$(az_path "$TMP_DIR")"
  check "lint  $rel" az bicep lint --file "$(az_path "$f")"
done

if [[ "$OFFLINE" == true ]]; then
  echo; warn "--offline mode: skipping checks against Azure."
else
  # --------------------------------------------------------------------------- 2. sign in
  step "Signing in to Azure"
  if [[ "$SKIP_LOGIN" != true ]]; then
    if [[ -n "$TENANT_ID" ]]; then az login --tenant "$TENANT_ID" --output none || exit 1
    else az login --output none || exit 1; fi
  fi
  if [[ -n "$SUBSCRIPTION" ]]; then az account set --subscription "$SUBSCRIPTION" || { echo "Subscription '$SUBSCRIPTION' was not found." >&2; exit 1; }; fi
  ok "Subscription: $(az account show --query "[name, id]" -o tsv | tr -d '\r' | tr '\n' ' ')"

  # --------------------------------------------------------------------------- 3. models and quota
  step "Models and quota in $LOCATION"
  for spec in "$CHAT_MODEL|$CHAT_MODEL_VERSION|GlobalStandard" "$EMB_MODEL|$EMB_MODEL_VERSION|Standard"; do
    IFS='|' read -r m v sku <<< "$spec"
    versions="$(az cognitiveservices model list --location "$LOCATION" --query "[?model.name=='$m'].model.version" -o tsv 2>/dev/null | tr -d '\r' | sort -u)"
    if printf '%s\n' "$versions" | grep -qx "$v"; then ok "$m $v available"
    elif [[ -n "$versions" ]]; then WARNINGS+=("model $m"); warn "$m $v is unavailable; choose one of these versions when deploying: $(echo $versions)"
    else WARNINGS+=("model $m"); warn "$m was not found in $LOCATION"; fi

    usage="$(az cognitiveservices usage list --location "$LOCATION" --query "[?name.value=='OpenAI.$sku.$m'] | [0].[currentValue, limit]" -o tsv 2>/dev/null | tr -d '\r' | tr '\n\t' '  ')"
    read -r used limit <<< "$usage"
    if [[ -n "${limit:-}" ]]; then
      free="$(awk -v a="$used" -v b="$limit" 'BEGIN{print b-a}')"
      info "$sku quota: $used of $limit used ($free remaining; template requires 50)"
      awk -v f="$free" 'BEGIN{exit !(f<50)}' && { WARNINGS+=("quota $m"); warn "Insufficient remaining quota for $m"; }
    else
      info "Could not read the OpenAI.$sku.$m quota."
    fi
  done

  PARAMS=(
    "environmentName=$ENV_NAME" "location=$LOCATION"
    "chatModelName=$CHAT_MODEL" "chatModelVersion=$CHAT_MODEL_VERSION"
    "embeddingModelName=$EMB_MODEL" "embeddingModelVersion=$EMB_MODEL_VERSION"
    "privateBlob=$PRIVATE_BLOB"
  )

  # --------------------------------------------------------------------------- 4. validate
  step "ARM preflight (creates nothing)"
  check "az deployment sub validate" az deployment sub validate \
    --name "foundry-rag-demo-$ENV_NAME-validate" --location "$LOCATION" \
    --template-file "$(az_path "$ROOT/infra/main.bicep")" --parameters "${PARAMS[@]}" --output json

  # --------------------------------------------------------------------------- 5. what-if
  step "What-if (creates nothing)"
  if check "az deployment sub what-if" az deployment sub what-if \
      --name "foundry-rag-demo-$ENV_NAME-whatif" --location "$LOCATION" \
      --template-file "$(az_path "$ROOT/infra/main.bicep")" --parameters "${PARAMS[@]}" \
      --no-pretty-print --output json; then
    json="$(printf '%s' "$LAST_OUT" | sed -n '/^{/,$p')"
    az_python="$(command -v python3 || command -v python || true)"
    if [[ -n "$az_python" ]]; then
      printf '%s' "$json" | "$az_python" -c '
import json, re, sys
from collections import Counter
d = json.load(sys.stdin); ch = d.get("changes", [])
for k, n in Counter(c["changeType"] for c in ch).items(): print("            %-8s %d" % (k, n))
for c in ch: print("            %-8s %s" % (c["changeType"], re.sub(r"^/subscriptions/[^/]+", "", c["resourceId"])))
' 2>/dev/null | tee -a "$LOG" || info "(Could not summarize what-if; see validation.log.)"
    else
      info "(What-if summary is available in validation.log.)"
    fi
  fi
fi

# ----------------------------------------------------------------------------- summary
step "Summary"
[[ ${#FAILURES[@]} -eq 0 && ${#WARNINGS[@]} -eq 0 ]] && ok "All checks passed. You can run ./deploy.sh"
[[ ${#WARNINGS[@]} -gt 0 ]] && warn "Warnings (${#WARNINGS[@]}): $(IFS=';'; echo "${WARNINGS[*]}")"
[[ ${#FAILURES[@]} -gt 0 ]] && fail "Errors (${#FAILURES[@]}): $(IFS=';'; echo "${FAILURES[*]}")"
info "Full details: $LOG"
[[ ${#FAILURES[@]} -eq 0 ]]
