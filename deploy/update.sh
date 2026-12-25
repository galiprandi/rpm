#!/usr/bin/env bash
# Pull latest main and redeploy if it changed. Intended for cron, e.g.:
#   */2 * * * * /home/user/rpm/deploy/update.sh >> /var/log/rpm-deploy.log 2>&1
set -euo pipefail
cd "$(dirname "$0")/.."

current_branch="$(git symbolic-ref --quiet --short HEAD || true)"
if [ "$current_branch" != "main" ]; then
  echo "error: deploy must run from a checkout of main (current: ${current_branch:-detached})" >&2
  exit 1
fi

repo="${RPM_GITHUB_REPOSITORY:-galiprandi/rpm}"
required_checks="${RPM_REQUIRED_CHECKS:-quick-check security gitleaks}"

git fetch -q origin main
target_sha="$(git rev-parse origin/main)"
if [ "$(git rev-parse HEAD)" = "$target_sha" ]; then
  exit 0
fi

echo "New main commit: $target_sha"
echo "Verifying required GitHub checks: $required_checks"

api_url="https://api.github.com/repos/${repo}/commits/${target_sha}/check-runs?per_page=100"
curl_args=(
  -fsSL
  --max-time 20
  -H "Accept: application/vnd.github+json"
  -H "X-GitHub-Api-Version: 2022-11-28"
)
token="${GITHUB_TOKEN:-${GH_TOKEN:-}}"
if [ -n "$token" ]; then
  curl_args+=(-H "Authorization: Bearer ${token}")
fi

if ! response="$(curl "${curl_args[@]}" "$api_url")"; then
  echo "error: could not query GitHub check runs; deploy aborted" >&2
  exit 1
fi

if ! CHECK_RUNS_JSON="$response" REQUIRED_CHECKS="$required_checks" python3 <<'PY'
import json
import os
import sys

try:
    payload = json.loads(os.environ.get("CHECK_RUNS_JSON", ""))
except json.JSONDecodeError as exc:
    print(f"error: invalid GitHub check-runs response: {exc}", file=sys.stderr)
    sys.exit(1)

runs = payload.get("check_runs")
if not isinstance(runs, list):
    print("error: GitHub check-runs response did not include a check_runs list", file=sys.stderr)
    sys.exit(1)

total = payload.get("total_count", len(runs))
if isinstance(total, int) and total > len(runs):
    print(f"error: GitHub returned {len(runs)} of {total} check runs; deploy aborted", file=sys.stderr)
    sys.exit(1)

required = os.environ.get("REQUIRED_CHECKS", "").split()
missing = []
not_green = []

for name in required:
    matches = [run for run in runs if run.get("name") == name]
    actions_matches = [run for run in matches if run.get("app", {}).get("slug") == "github-actions"]
    candidates = actions_matches or matches
    if not candidates:
        missing.append(name)
        continue
    latest = max(
        candidates,
        key=lambda run: run.get("completed_at") or run.get("started_at") or run.get("created_at") or "",
    )
    if latest.get("status") != "completed" or latest.get("conclusion") != "success":
        not_green.append(
            f"{name} (status={latest.get('status')}, conclusion={latest.get('conclusion')})"
        )

if missing or not_green:
    if missing:
        print("error: missing required checks: " + ", ".join(missing), file=sys.stderr)
    if not_green:
        print("error: required checks are not green: " + ", ".join(not_green), file=sys.stderr)
    sys.exit(1)

print("Required checks are green: " + ", ".join(required))
PY
then
  exit 1
fi

git merge --ff-only "$target_sha"
docker compose build app
docker compose up -d app
