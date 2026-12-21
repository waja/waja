#!/usr/bin/env bash
set -euo pipefail

: "${GH_TOKEN:?GH_TOKEN must contain a token with repo and project scopes}"

readonly OWNER="waja"
readonly PROJECT_ID="PVT_kwHOABYeYM4Bwoa6"
readonly STATUS_FIELD_ID="PVTSSF_lAHOABYeYM4Bwoa6zhuj638"
readonly TODO_OPTION_ID="f75ad846"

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
              name
              options { id name }
            }
          }
        }
      }
    }
  }' \
  -f projectId="$PROJECT_ID" \
  --jq ".data.node.fields.nodes[] | select(.id == \"$STATUS_FIELD_ID\") | .options[] | select(.name == \"Done\") | .id")"

if [[ -z "$done_option_id" ]]; then
  echo "The Status field has no 'Done' option; refusing to update closed items." >&2
  exit 1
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
              ... on Issue { id }
              ... on PullRequest { id }
            }
          }
          pageInfo { hasNextPage endCursor }
        }
      }
    }
  }' \
  -f projectId="$PROJECT_ID" \
  --jq '.data.node.items.nodes[] | select(.content.id != null) | [.content.id, .id, ([.fieldValues.nodes[]? | select(.field.id == "'"$STATUS_FIELD_ID"'") | .optionId][0] // ""), (.isArchived | tostring)] | @tsv')"

declare -A existing=()
declare -A existing_status=()
declare -A existing_archived=()
while IFS=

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

scanned=0
added=0
completed=0

set_status() {
  local item_id="$1"
  local option_id="$2"

  gh_api graphql \
    -f query='mutation($projectId: ID!, $itemId: ID!, $fieldId: ID!, $optionId: String!) {
      updateProjectV2ItemFieldValue(input: {
        projectId: $projectId,
        itemId: $itemId,
        fieldId: $fieldId,
        value: {singleSelectOptionId: $optionId}
      }) {
        projectV2Item { id }
      }
    }' \
    -f projectId="$PROJECT_ID" \
    -f itemId="$item_id" \
    -f fieldId="$STATUS_FIELD_ID" \
    -f optionId="$option_id" \
    --jq '.data.updateProjectV2ItemFieldValue.projectV2Item.id' >/dev/null
}

for repo in "${repositories[@]}"; do
  scanned=$((scanned + 1))
  echo "[${scanned}/${#repositories[@]}] ${repo}"

  # The issues endpoint also returns pull requests, so one paginated request
  # covers both kinds of project item.
  open_items="$(gh_api --paginate "repos/${repo}/issues?state=open&per_page=100" \
    --jq '.[] | [.node_id, .html_url] | @tsv')"

  while IFS=$'\t' read -r content_id item_url; do
    [[ -n "$content_id" ]] || continue

    if [[ -n "${existing[$content_id]+present}" ]]; then
      # Repair a previous add-success/status-failure without overwriting a
      # status that a user has deliberately selected.
      if [[ "${existing_archived[$content_id]}" != "true" && -z "${existing_status[$content_id]}" ]]; then
        echo "Repairing missing Todo status: ${item_url}"
        set_status "${existing[$content_id]}" "$TODO_OPTION_ID"
        existing_status["$content_id"]="$TODO_OPTION_ID"
      fi
      continue
    fi

    echo "Adding: ${item_url}"
    item_id="$(gh_api graphql \
      -f query='mutation($projectId: ID!, $contentId: ID!) {
        addProjectV2ItemById(input: {projectId: $projectId, contentId: $contentId}) {
          item { id }
        }
      }' \
      -f projectId="$PROJECT_ID" \
      -f contentId="$content_id" \
      --jq '.data.addProjectV2ItemById.item.id')"

    # If this update fails, the next run sees the item and retries setting Todo.
    set_status "$item_id" "$TODO_OPTION_ID"
    existing["$content_id"]="$item_id"
    existing_status["$content_id"]="$TODO_OPTION_ID"
    existing_archived["$content_id"]="false"
    added=$((added + 1))
    sleep 1
  done <<< "$open_items"

  # Closed issues and PRs are only updated when they already exist in the
  # project; closed work is not backfilled into the dashboard.
  closed_items="$(gh_api --paginate "repos/${repo}/issues?state=closed&per_page=100" \
    --jq '.[] | [.node_id, .html_url] | @tsv')"

  while IFS=$'\t' read -r content_id item_url; do
    [[ -n "$content_id" ]] || continue
    item_id="${existing[$content_id]-}"
    [[ -n "$item_id" ]] || continue
    [[ "${existing_archived[$content_id]}" != "true" ]] || continue

    if [[ "${existing_status[$content_id]}" != "$done_option_id" ]]; then
      echo "Marking Done: ${item_url}"
      set_status "$item_id" "$done_option_id"
      existing_status["$content_id"]="$done_option_id"
      completed=$((completed + 1))
    fi
    sleep 1
  done <<< "$closed_items"

  sleep 1
done

echo
printf 'Repositories scanned: %s\n' "$scanned"
printf 'Existing project items: %s\n' "${#existing[@]}"
printf 'New open items added: %s\n' "$added"
printf 'Closed existing items marked Done: %s\n' "$completed"
\t' read -r content_id item_id status_option_id is_archived; do
  [[ -n "$content_id" && -n "$item_id" ]] || continue
  existing["$content_id"]="$item_id"
  existing_status["$content_id"]="$status_option_id"
  existing_archived["$content_id"]="$is_archived"
done <<< "$existing_data"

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

scanned=0
added=0
completed=0

set_status() {
  local item_id="$1"
  local option_id="$2"

  gh_api graphql \
    -f query='mutation($projectId: ID!, $itemId: ID!, $fieldId: ID!, $optionId: String!) {
      updateProjectV2ItemFieldValue(input: {
        projectId: $projectId,
        itemId: $itemId,
        fieldId: $fieldId,
        value: {singleSelectOptionId: $optionId}
      }) {
        projectV2Item { id }
      }
    }' \
    -f projectId="$PROJECT_ID" \
    -f itemId="$item_id" \
    -f fieldId="$STATUS_FIELD_ID" \
    -f optionId="$option_id" \
    --jq '.data.updateProjectV2ItemFieldValue.projectV2Item.id' >/dev/null
}

for repo in "${repositories[@]}"; do
  scanned=$((scanned + 1))
  echo "[${scanned}/${#repositories[@]}] ${repo}"

  # The issues endpoint also returns pull requests, so one paginated request
  # covers both kinds of project item.
  open_items="$(gh_api --paginate "repos/${repo}/issues?state=open&per_page=100" \
    --jq '.[] | [.node_id, .html_url] | @tsv')"

  while IFS=$'\t' read -r content_id item_url; do
    [[ -n "$content_id" ]] || continue
    [[ -n "${existing[$content_id]+present}" ]] && continue

    echo "Adding: ${item_url}"
    item_id="$(gh_api graphql \
      -f query='mutation($projectId: ID!, $contentId: ID!) {
        addProjectV2ItemById(input: {projectId: $projectId, contentId: $contentId}) {
          item { id }
        }
      }' \
      -f projectId="$PROJECT_ID" \
      -f contentId="$content_id" \
      --jq '.data.addProjectV2ItemById.item.id')"

    # If this update fails, the next run sees the item and retries setting Todo.
    set_status "$item_id" "$TODO_OPTION_ID"
    existing["$content_id"]="$item_id"
    added=$((added + 1))
    sleep 1
  done <<< "$open_items"

  # Closed issues and PRs are only updated when they already exist in the
  # project; closed work is not backfilled into the dashboard.
  closed_items="$(gh_api --paginate "repos/${repo}/issues?state=closed&per_page=100" \
    --jq '.[] | [.node_id, .html_url] | @tsv')"

  while IFS=$'\t' read -r content_id item_url; do
    [[ -n "$content_id" ]] || continue
    item_id="${existing[$content_id]-}"
    [[ -n "$item_id" ]] || continue

    echo "Marking Done: ${item_url}"
    set_status "$item_id" "$done_option_id"
    completed=$((completed + 1))
    sleep 1
  done <<< "$closed_items"

  sleep 1
done

echo
printf 'Repositories scanned: %s\n' "$scanned"
printf 'Existing project items: %s\n' "${#existing[@]}"
printf 'New open items added: %s\n' "$added"
printf 'Closed existing items marked Done: %s\n' "$completed"
