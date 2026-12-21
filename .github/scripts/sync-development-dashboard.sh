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

echo "Reading existing items from Development Dashboard (#3)..."
existing_ids="$(gh_api graphql --paginate \
  -f query='query($projectId: ID!, $endCursor: String) {
    node(id: $projectId) {
      ... on ProjectV2 {
        items(first: 100, after: $endCursor, archivedStates: [ARCHIVED, NOT_ARCHIVED]) {
          nodes {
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
  --jq '.data.node.items.nodes[].content.id // empty')"

declare -A existing=()
while IFS= read -r content_id; do
  [[ -n "$content_id" ]] && existing["$content_id"]=1
done <<< "$existing_ids"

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

for repo in "${repositories[@]}"; do
  scanned=$((scanned + 1))
  echo "[${scanned}/${#repositories[@]}] ${repo}"

  # The issues endpoint also returns pull requests, so one paginated request
  # covers both kinds of project item.
  issue_data="$(gh_api --paginate "repos/${repo}/issues?state=open&per_page=100" \
    --jq '.[] | [.node_id, .html_url] | @tsv')"

  if [[ -z "$issue_data" ]]; then
    sleep 1
    continue
  fi

  while IFS=$'\t' read -r content_id item_url; do
    [[ -n "$content_id" ]] || continue

    if [[ -n "${existing[$content_id]+present}" ]]; then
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
      -f optionId="$TODO_OPTION_ID" \
      --jq '.data.updateProjectV2ItemFieldValue.projectV2Item.id' >/dev/null

    existing["$content_id"]=1
    added=$((added + 1))
    sleep 1
  done <<< "$issue_data"

  sleep 1
done

echo
printf 'Repositories scanned: %s\n' "$scanned"
printf 'Existing project items: %s\n' "${#existing[@]}"
printf 'New items added: %s\n' "$added"
