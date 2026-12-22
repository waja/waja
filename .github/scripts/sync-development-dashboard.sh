#!/usr/bin/env bash
set -euo pipefail

: "${GH_TOKEN:?GH_TOKEN must contain a token with repo and project scopes}"

readonly OWNER="waja"
readonly PROJECT_ID="PVT_kwHOABYeYM4Bwoa6"
readonly STATUS_FIELD_ID="PVTSSF_lAHOABYeYM4Bwoa6zhuj638"
readonly DRY_RUN="${DRY_RUN:-false}"

# Retry transient GitHub secondary/primary rate limits without mixing stderr
# into successful command output.
gh_api() {
  local attempt=0
  local delay=30
  local output
  local error_file
  local error_output

  error_file="$(mktemp)"

  while true; do
    if output="$(gh api "$@" 2>"$error_file")"; then
      if [[ -s "$error_file" ]]; then
        cat "$error_file" >&2
      fi
      rm -f "$error_file"
      printf '%s\n' "$output"
      return 0
    fi

    error_output="$(cat "$error_file")"
    if [[ "$error_output" =~ (secondary[[:space:]]rate[[:space:]]limit|API[[:space:]]rate[[:space:]]limit[[:space:]]exceeded|rate[[:space:]]limit[[:space:]]exceeded|abuse[[:space:]]detection|HTTP[[:space:]]429) ]] && (( attempt < 5 )); then
      attempt=$((attempt + 1))
      echo "GitHub rate limit encountered; retrying in ${delay}s (attempt ${attempt}/5)." >&2
      sleep "$delay"
      delay=$((delay * 2))
    else
      cat "$error_file" >&2
      rm -f "$error_file"
      return 1
    fi
  done
}

echo "Reading Development Dashboard (#3) status options..."
done_option_id="$(gh_api graphql \
  -f query='query($projectId: ID!) {
    node(id: $projectId) {
      ... on ProjectV2 {
        fields(first: 100) {
          nodes {
            ... on ProjectV2SingleSelectField {
              id
              options { id name }
            }
          }
        }
      }
    }
  }' \
  -f projectId="$PROJECT_ID" \
  --jq '.data.node.fields.nodes[] | select(.id == "PVTSSF_lAHOABYeYM4Bwoa6zhuj638") | .options[] | select(.name == "Done") | .id')"

todo_option_id="$(gh_api graphql \
  -f query='query($projectId: ID!) {
    node(id: $projectId) {
      ... on ProjectV2 {
        fields(first: 100) {
          nodes {
            ... on ProjectV2SingleSelectField {
              id
              options { id name }
            }
          }
        }
      }
    }
  }' \
  -f projectId="$PROJECT_ID" \
  --jq '.data.node.fields.nodes[] | select(.id == "PVTSSF_lAHOABYeYM4Bwoa6zhuj638") | .options[] | select(.name == "Todo") | .id')"

todo_option_missing=false
if [[ -z "$todo_option_id" ]]; then
  echo "Error: no 'Todo' option found; open-item status reconciliation cannot run." >&2
  todo_option_missing=true
fi

done_option_missing=false
if [[ -z "$done_option_id" ]]; then
  echo "Error: no 'Done' option found; closed-item reconciliation cannot run." >&2
  done_option_missing=true
fi
if [[ "$DRY_RUN" == "true" ]]; then
  echo "DRY RUN: no GitHub mutations will be performed."
fi

echo "Reading existing items from Development Dashboard (#3)..."
existing_data="$(gh_api graphql --paginate \
  -f query='query($projectId: ID!, $endCursor: String) {
    node(id: $projectId) {
      ... on ProjectV2 {
        items(first: 100, after: $endCursor, archivedStates: [ARCHIVED, NOT_ARCHIVED]) {
          nodes {
            id
            isArchived
            fieldValues(first: 100) {
              nodes {
                ... on ProjectV2ItemFieldSingleSelectValue {
                  optionId
                  field {
                    ... on ProjectV2SingleSelectField { id }
                  }
                }
              }
            }
            content {
              ... on Issue { id state }
              ... on PullRequest { id state }
            }
          }
          pageInfo { hasNextPage endCursor }
        }
      }
    }
  }' \
  -f projectId="$PROJECT_ID" \
  --jq '.data.node.items.nodes[] | select(.content.id != null) | [.content.id, .id, ([.fieldValues.nodes[]? | select(.field.id == "PVTSSF_lAHOABYeYM4Bwoa6zhuj638") | .optionId][0] // "__NO_STATUS__"), (.isArchived | tostring), (.content.state // "")] | @tsv')"

declare -A existing=()
declare -A existing_status=()
declare -A existing_archived=()
declare -A existing_state=()
while IFS=$'\t' read -r content_id item_id status_option_id is_archived content_state; do
  [[ -n "$content_id" && -n "$item_id" ]] || continue
  existing["$content_id"]="$item_id"
  [[ "$status_option_id" != "__NO_STATUS__" ]] || status_option_id=""
  existing_status["$content_id"]="$status_option_id"
  existing_archived["$content_id"]="$is_archived"
  existing_state["$content_id"]="$content_state"
done <<< "$existing_data"

scanned=0
added=0
repaired=0
completed=0
reopened=0
failed=0
if [[ "$done_option_missing" == "true" || "$todo_option_missing" == "true" ]]; then
  failed=$((failed + 1))
fi

set_status() {
  local item_id="$1"
  local option_id="$2"

  if [[ "$DRY_RUN" == "true" ]]; then
    echo "DRY RUN: would set item $item_id to option $option_id"
    return 0
  fi
  gh_api graphql \
    -f query='mutation($projectId: ID!, $itemId: ID!, $fieldId: ID!, $optionId: String!) {
      updateProjectV2ItemFieldValue(input: {
        projectId: $projectId, itemId: $itemId, fieldId: $fieldId,
        value: {singleSelectOptionId: $optionId}
      }) { projectV2Item { id } }
    }' \
    -f projectId="$PROJECT_ID" \
    -f itemId="$item_id" \
    -f fieldId="$STATUS_FIELD_ID" \
    -f optionId="$option_id" \
    --jq '.data.updateProjectV2ItemFieldValue.projectV2Item.id' >/dev/null
}

# Done is derived from GitHub state: an open item manually set to Done
# is reset to Todo on the next sync; other manually selected statuses remain.
# Reconcile existing, non-archived cards before repository discovery.
# Missing Todo statuses are repaired here for all existing open cards,
# including cards in repositories that are not part of discovery.
# GitHub Projects has no compare-and-set, so concurrent manual edits can race.
for content_id in "${!existing[@]}"; do
  [[ "${existing_archived[$content_id]}" != "true" ]] || continue
  item_id="${existing[$content_id]}"
  current_status="${existing_status[$content_id]}"
  content_state="${existing_state[$content_id]}"
  target_status=""
  if [[ "$content_state" == "CLOSED" || "$content_state" == "MERGED" ]]; then
    [[ -n "$done_option_id" && "$current_status" != "$done_option_id" ]] && target_status="$done_option_id"
  elif [[ "$content_state" == "OPEN" ]]; then
    if [[ -z "$current_status" ]]; then
      target_status="$todo_option_id"
      echo "Repairing missing Todo status: $content_id"
    elif [[ -n "$done_option_id" && "$current_status" == "$done_option_id" ]]; then
      target_status="$todo_option_id"
      echo "Resetting reopened dashboard item to Todo: $content_id"
    fi
  fi
  [[ -n "$target_status" ]] || continue
  if set_status "$item_id" "$target_status"; then
    existing_status["$content_id"]="$target_status"
    if [[ -n "$done_option_id" && "$target_status" == "$todo_option_id" && "$current_status" == "$done_option_id" ]]; then
      reopened=$((reopened + 1))
    elif [[ "$target_status" == "$todo_option_id" ]]; then
      repaired=$((repaired + 1))
    else
      completed=$((completed + 1))
    fi
    sleep 1
  else
    echo "Warning: failed to update status for $content_id; continuing." >&2
    failed=$((failed + 1))
  fi
done
echo "Finding non-archived repositories owned by ${OWNER}..."
repo_data="$(gh_api --paginate "/user/repos?affiliation=owner&per_page=100" \
  --jq '.[] | select(.owner.login == "waja" and .archived == false) | .full_name')"

if [[ -z "$repo_data" ]]; then
  echo "No non-archived repositories found for ${OWNER}." >&2
  exit 1
fi

mapfile -t repositories <<< "$repo_data"
printf 'Repositories to scan: %s\n' "${#repositories[@]}"
printf 'Existing project items: %s\n' "${#existing[@]}"

for repo in "${repositories[@]}"; do
  scanned=$((scanned + 1))
  echo "[${scanned}/${#repositories[@]}] ${repo}"

  # The Issues endpoint also returns pull requests, so one listing covers both.
  open_items="$(gh_api --paginate "repos/${repo}/issues?state=open&per_page=100" \
    --jq '.[] | [.node_id, .html_url] | @tsv')"

  while IFS=$'\t' read -r content_id item_url; do
    [[ -n "$content_id" ]] || continue

    if [[ -n "${existing[$content_id]+present}" ]]; then
      continue
    fi

    if [[ "$DRY_RUN" == "true" ]]; then
      echo "DRY RUN: would add ${item_url} with Todo status"
      added=$((added + 1))
      continue
    fi

    echo "Adding: ${item_url}"
    if ! item_id="$(gh_api graphql \
      -f query='mutation($projectId: ID!, $contentId: ID!) {
        addProjectV2ItemById(input: {projectId: $projectId, contentId: $contentId}) {
          item { id }
        }
      }' \
      -f projectId="$PROJECT_ID" \
      -f contentId="$content_id" \
      --jq '.data.addProjectV2ItemById.item.id')"; then
      echo "Warning: failed to add item: ${item_url}; continuing." >&2
      failed=$((failed + 1))
      continue
    fi

    added=$((added + 1))
    if set_status "$item_id" "$todo_option_id"; then
      existing["$content_id"]="$item_id"
      existing_status["$content_id"]="$todo_option_id"
      existing_archived["$content_id"]="false"
    else
      echo "Warning: item added but Todo assignment failed: ${item_url}" >&2
      existing["$content_id"]="$item_id"
      existing_status["$content_id"]=""
      existing_archived["$content_id"]="false"
      failed=$((failed + 1))
    fi
    sleep 1
  done <<< "$open_items"

  sleep 1
done

echo
printf 'Repositories scanned: %s\n' "$scanned"
printf 'Existing project items: %s\n' "${#existing[@]}"
printf 'New open items added: %s\n' "$added"
printf 'Existing open items repaired to Todo: %s\n' "$repaired"
printf 'Closed existing items marked Done: %s\n' "$completed"
printf 'Reopened existing items reset to Todo: %s\n' "$reopened"

printf "Status updates failed: %s\n" "$failed"
if (( failed > 0 )); then exit 1; fi
