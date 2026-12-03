#!/usr/bin/env bash
set -euo pipefail

cd -- "$(git rev-parse --show-toplevel)"

repository=pitekusu/minecraft
workflow_api="https://api.github.com/repos/$repository/actions"
receipt=data/bluemap-cli/web/deployment.json

exec 9>"${XDG_RUNTIME_DIR:?}/minecraft-deploy.lock"
flock --nonblock 9 || exit 0

if [[ $(git branch --show-current) != main || -n $(git status --porcelain) ]]; then
  printf 'Deploy skipped: the production checkout must be clean and on main.\n'
  exit 0
fi
if [[ $(git remote get-url origin) != "https://github.com/$repository.git" ]]; then
  printf 'Unexpected production origin.\n' >&2
  exit 1
fi

export GIT_TERMINAL_PROMPT=0
remote_ref=$(git ls-remote --exit-code origin refs/heads/main)
read -r target_sha _ <<< "$remote_ref"
[[ $target_sha =~ ^[0-9a-f]{40}$ ]]
if [[ $(git rev-parse HEAD) == "$target_sha" && -f $receipt ]] &&
  jq -e --arg sha "$target_sha" '.sha == $sha' "$receipt" >/dev/null; then
  exit 0
fi

github_get() {
  curl --fail --silent --show-error --proto '=https' --max-time 20 \
    --header 'Accept: application/vnd.github+json' "$1"
}

runs=$(github_get "$workflow_api/workflows/validate.yml/runs?branch=main&event=push&status=success&head_sha=$target_sha&per_page=10")
attempt=$(jq -r --arg sha "$target_sha" --arg repository "$repository" '
  first(.workflow_runs[] | select(.head_sha == $sha and .head_branch == "main"
    and .event == "push" and .status == "completed" and .conclusion == "success"
    and .repository.full_name == $repository and .head_repository.full_name == $repository)
    | [.id, .run_attempt] | @tsv) // empty' <<< "$runs")
[[ -n $attempt ]] || exit 0
read -r run_id run_attempt <<< "$attempt"
[[ $run_id =~ ^[0-9]+$ && $run_attempt =~ ^[0-9]+$ ]]

jobs=$(github_get "$workflow_api/runs/$run_id/jobs?filter=latest&per_page=20")
if ! jq -e --argjson attempt "$run_attempt" '
  any(.jobs[]; .name == "Syntax and Quadlet" and .conclusion == "success") and
  any(.jobs[]; .name == "Request server deployment" and .run_attempt == $attempt and .conclusion == "success")' \
  <<< "$jobs" >/dev/null; then
  exit 0
fi

git fetch --no-tags origin refs/heads/main:refs/remotes/origin/main
[[ $(git rev-parse refs/remotes/origin/main) == "$target_sha" ]] || exit 0

printf 'Applying main commit %s approved by GitHub Actions run %s.\n' "$target_sha" "$run_id"
if ./scripts/deploy-server.sh "$target_sha"; then
  temporary_receipt=$(mktemp -- "${receipt}.XXXXXX")
  trap 'rm -f -- "$temporary_receipt"' EXIT
  jq -n --arg sha "$target_sha" '{sha: $sha}' > "$temporary_receipt"
  chmod 644 "$temporary_receipt"
  mv -f -- "$temporary_receipt" "$receipt"
  printf 'Deployed %s.\n' "$target_sha"
else
  deploy_status=$?
  # Minecraft stays online until the server is empty.
  if (( deploy_status != 75 )); then
    exit "$deploy_status"
  fi
fi
