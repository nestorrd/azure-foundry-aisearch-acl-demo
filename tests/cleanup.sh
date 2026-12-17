#!/usr/bin/env bash
# Runs cleanup against a fake Azure CLI; never contacts Azure.
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
state="$(mktemp -d)"
trap 'rm -rf "$state"' EXIT
export state
export sub='11111111-2222-3333-4444-555555555555'
export foundry="/subscriptions/$sub/resourceGroups/rg-ragdemo/providers/Microsoft.CognitiveServices/accounts/aif-abcd123456789"
export project="$foundry/projects/proj-rag-demo"
export workspace="/subscriptions/$sub/resourceGroups/rg-ragdemo/providers/Microsoft.OperationalInsights/workspaces/log-abcd123456789"
export storage="/subscriptions/$sub/resourceGroups/rg-ragdemo/providers/Microsoft.Storage/storageAccounts/stabcd123456789"
export storage_topic_id="/subscriptions/$sub/resourceGroups/rg-ragdemo/providers/Microsoft.EventGrid/systemTopics/stabcd123456789-11111111-2222-3333-4444-555555555555"

az() {
  [[ " $* " == *" --subscription $sub "* ]] || return 90
  case "$1 $2 ${3:-}" in
    'account show '*) printf '%s\nEnabled\n' "$sub" ;;
    'group exists '*) if [[ -f "$state/group-removed" ]]; then echo false; else echo true; fi ;;
    'group show '*) printf 'foundry-rag-demo\nragdemo\nabcd123456789\nswedencentral\n' ;;
    'resource list '*)
      if [[ "$scenario" == foreign ]]; then echo '/subscriptions/other/resourceGroups/rg-ragdemo/providers/Microsoft.Storage/storageAccounts/keep'; fi
      if [[ "$scenario" == foreign-topic-source || "$scenario" == foreign-topic-subscription || "$scenario" == retry ]]; then echo "$storage_topic_id"; fi
      if [[ ! -f "$state/deleted" ]]; then echo "$foundry"; fi
      if [[ ! -f "$state/workspace-removed" ]]; then echo "$workspace"; fi
      ;;
    'eventgrid system-topic show')
      if [[ "$scenario" == foreign-topic-source ]]; then printf '%s\n' "$storage-foreign"; else printf '%s\n' "$storage"; fi
      printf 'microsoft.storage.storageaccounts\n'
      ;;
    'eventgrid system-topic event-subscription')
      echo 'StorageAntimalwareSubscription'
      if [[ "$scenario" == foreign-topic-subscription ]]; then echo 'DoNotDelete'; fi
      ;;
    'cognitiveservices account list-deleted')
      if [[ -f "$state/deleted" && ! -f "$state/purged" ]]; then echo "$foundry"; fi
      ;;
    'rest --subscription '*)
      [[ " $* " == *"/$foundry/projects?api-version=2025-06-01"* || " $* " == *"$foundry/projects?api-version=2025-06-01"* ]] || return 94
      if [[ ! -f "$state/project-removed" ]]; then
        if [[ "$scenario" == foreign-project ]]; then echo "$foundry/projects/keep"; else echo "$project"; fi
      fi
      ;;
    'resource delete '*)
      [[ " $* " == *" --ids $project "* ]] || return 95
      touch "$state/project-removed"
      ;;
    'cognitiveservices account delete')
      [[ " $* " == *' --name aif-abcd123456789 '* ]] || return 91
      [[ -f "$state/project-removed" ]] || return 96
      touch "$state/deleted"
      ;;
    'cognitiveservices account purge')
      [[ " $* " == *' --name aif-abcd123456789 '* ]] || return 92
      if [[ "$scenario" == purge-fails ]]; then return 42; fi
      touch "$state/purged"
      ;;
    'monitor log-analytics workspace')
      [[ " $* " == *' --name log-abcd123456789 --force '* ]] || return 93
      touch "$state/workspace-removed"
      ;;
    'group delete '*) [[ -f "$state/purged" && -f "$state/workspace-removed" ]] && touch "$state/group-removed" ;;
    *) printf 'Unexpected Azure CLI call: %s\n' "$*" >&2; return 99 ;;
  esac
}
export -f az

if scenario=foreign bash "$root/cleanup.sh" --subscription "$sub" --yes; then exit 1; fi
[[ ! -f "$state/deleted" ]]
if scenario=foreign-topic-source bash "$root/cleanup.sh" --subscription "$sub" --yes; then exit 1; fi
if scenario=foreign-topic-subscription bash "$root/cleanup.sh" --subscription "$sub" --yes; then exit 1; fi
[[ ! -f "$state/deleted" ]]
if scenario=foreign-project bash "$root/cleanup.sh" --subscription "$sub" --yes; then exit 1; fi
[[ ! -f "$state/project-removed" && ! -f "$state/deleted" ]]
if scenario=purge-fails bash "$root/cleanup.sh" --subscription "$sub" --yes; then exit 1; fi
[[ -f "$state/deleted" && ! -f "$state/group-removed" && ! -f "$state/workspace-removed" ]]
scenario=retry bash "$root/cleanup.sh" --subscription "$sub" --yes
[[ -f "$state/group-removed" ]]
scenario=already-removed bash "$root/cleanup.sh" --subscription "$sub" --yes
