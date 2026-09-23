#!/usr/bin/env bash

set -euo pipefail
cd "$(dirname "$0")"

echo "==> deploying $(git rev-parse --short HEAD)"

echo "==> building image"
docker compose build

problems=()
old=$(docker compose ps -q api) # running containers only

if [ -z "$old" ]; then
  echo "==> no api running (first deploy, or it was already down), skipping the graceful shutdown check"
else
  since=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  started=$(date +%s)

  echo "==> stopping old api"
  docker compose stop api

  took=$(( $(date +%s) - started ))
  code=$(docker inspect -f '{{.State.ExitCode}}' "$old")
  logs=$(docker logs --since "$since" "$old" 2>&1)

  echo "--- old api shutdown logs (took ${took}s, exit code ${code}) ---"
  echo "$logs"
  echo "---"

  # 0 means main() returned. 137 means Docker gave up and sent SIGKILL.
  if [ "$code" != "0" ]; then
    problems+=("exit code $code (137 = killed after stop_grace_period)")
  fi
  # the last line main() logs, only reached if shutdown ran to the end
  if ! grep -q '"msg":"bye"' <<<"$logs"; then
    problems+=('never logged "bye"')
  fi
  # both of these still end in "bye", so "bye" alone is not enough
  if grep -q '"msg":"server shutdown failed"' <<<"$logs"; then
    problems+=("requests were still running when the 15s HTTP drain ran out")
  fi
  if grep -q '"msg":"worker still busy, exiting anyway"' <<<"$logs"; then
    problems+=("worker job was cut off after 15s")
  fi
fi

echo "==> starting new version"
if ! docker compose up -d --wait --wait-timeout 120; then
  echo "!! new version failed to start"
  docker compose logs --tail 50 migrate api
  exit 1
fi

# pick up Caddyfile changes without dropping connections
docker compose exec -T caddy caddy reload --config /etc/caddy/Caddyfile

# every deploy leaves the previous image behind, untagged
docker image prune -f >/dev/null

if [ ${#problems[@]} -gt 0 ]; then
  echo "!! new version is live, but the old one did NOT shut down gracefully:"
  printf '   - %s\n' "${problems[@]}"
  exit 1
fi

if [ -n "$old" ]; then
  echo "==> deployed $(git rev-parse --short HEAD), graceful shutdown verified"
else
  echo "==> deployed $(git rev-parse --short HEAD)"
fi
