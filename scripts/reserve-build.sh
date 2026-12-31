#!/bin/bash
# Print one reserved number. Never check out or modify the source branch.
# The shared counter branch is seeded once. A missing remote counter is an
# error, not permission to restart at 121. Local-only builds use a private ref.
set -euo pipefail
remote="${1:-}"
ref=refs/heads/build-counter
if [ -z "$remote" ]; then ref=refs/miniwatts/local-build; fi

# Each reservation must have a distinct commit even for concurrent rebuilds
# of the same source in the same second. Only the winning fast-forward may ship.
source_sha=$(git rev-parse HEAD)
nonce=$(uuidgen 2>/dev/null || printf '%s-%s-%s' "$$" "$RANDOM" "$RANDOM")
export GIT_AUTHOR_NAME='MiniWatts Build' GIT_COMMITTER_NAME='MiniWatts Build'
export GIT_AUTHOR_EMAIL='build@miniwatts.invalid' GIT_COMMITTER_EMAIL='build@miniwatts.invalid'
for attempt in 1 2 3 4 5; do
  if [ -n "$remote" ]; then
    git fetch --quiet --no-tags "$remote" "$ref"
    parent=$(git rev-parse --verify FETCH_HEAD)
  else
    parent=$(git rev-parse --verify --quiet "$ref" || true)
  fi
  parents=()
  if [ -n "$parent" ]; then
    last=$(git show "$parent:last-build")
    parents=(-p "$parent")
  else
    last=120
  fi
  if ! [[ "$last" =~ ^[1-9][0-9]{2,8}$ ]] || [ "$last" -lt 120 ]; then
    echo "Invalid MiniWatts build counter. Refusing to reuse a number." >&2
    exit 1
  fi
  next=$((last + 1))
  blob=$(printf '%s\n' "$next" | git hash-object -w --stdin)
  tree=$(printf '100644 blob %s\tlast-build\n' "$blob" | git mktree)
  commit=$(git commit-tree "$tree" ${parents[@]+"${parents[@]}"} -m "Reserve B$next for $source_sha" -m "Reservation $nonce")
  if [ -n "$remote" ]; then
    if git push --quiet "$remote" "$commit:$ref"; then echo "$next"; exit 0; fi
  else
    if git update-ref "$ref" "$commit" "$parent"; then echo "$next"; exit 0; fi
  fi
  sleep "$attempt"
done
echo "Could not reserve a unique MiniWatts build number." >&2
exit 1
