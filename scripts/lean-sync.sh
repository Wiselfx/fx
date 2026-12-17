#!/usr/bin/env bash
# Bring the fork up to date by hand. The scheduled workflow does the same work;
# this exists for when you need to look at it while it happens.
#
#   main  upstream mirror plus the fork's patch commits. Merged, never rebased.
#   LEAN  rebased delta on top of main. Contains no upstream commits of its own.
#
# Remembered conflict resolutions live in .git/rr-cache, so a conflict that
# comes back is resolved from the previous answer. Neither branch is moved
# until its step succeeds.
set -euo pipefail
cd "$(dirname "$0")/.."

upstream_repo=${UPSTREAM_REPO:-vercel-labs/fx}
push=false
[ "${1:-}" = "--push" ] && push=true

git config rerere.enabled true
git config rerere.autoupdate true

remote_upstream=$(git remote get-url upstream 2>/dev/null || true)
if [ -z "$remote_upstream" ]; then
    git remote add upstream "https://github.com/${upstream_repo}.git"
elif [ "$remote_upstream" != "https://github.com/${upstream_repo}.git" ]; then
    git remote set-url upstream "https://github.com/${upstream_repo}.git"
fi

git fetch origin main LEAN
git fetch upstream main

# 1. main takes upstream whole. Anything else means the mirror is not a mirror.
git checkout -B lean-main origin/main
if ! git merge-base --is-ancestor upstream/main HEAD; then
    if ! git merge --no-edit -m "Merge branch '${upstream_repo}:main' into main" upstream/main; then
        echo "main: upstream conflicts with the fork's patch commits:" >&2
        git diff --name-only --diff-filter=U | sort -u >&2
        echo "Resolve, commit the merge, and run this again." >&2
        exit 1
    fi
    echo "main: took upstream/main $(git rev-parse --short upstream/main)."
else
    echo "main: already current."
fi

# 2. LEAN is replayed onto main, never merged into it.
git checkout -B lean-candidate origin/LEAN
if ! git rebase lean-main; then
    echo "LEAN: rebase stopped on a conflict:" >&2
    git diff --name-only --diff-filter=U | sort -u >&2
    echo "Resolve it, run 'git rebase --continue', then run this script again." >&2
    exit 1
fi
git range-diff origin/LEAN...lean-candidate || true

if $push; then
    git push --force-with-lease=refs/heads/main:"$(git rev-parse origin/main)" origin lean-main:main
    git push --force-with-lease=refs/heads/LEAN:"$(git rev-parse origin/LEAN)" origin lean-candidate:LEAN
    echo "Pushed. LEAN at $(git rev-parse --short lean-candidate), main at $(git rev-parse --short lean-main)."
else
    echo "Dry run. Inspect lean-main (main) and lean-candidate (LEAN), then pass --push."
fi
