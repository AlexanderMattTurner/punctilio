#!/usr/bin/env bash
# Auto version bump and publish to npm. The semver bump level is decided
# deterministically from Conventional Commits parsing of the commits since the
# last release tag; towncrier builds the changelog section from changelog.d/.
# Version is tracked via npm registry and git tags, not committed to the repo.
#
# All diagnostics are written to stderr so stdout stays clean for callers that
# pipe the output.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../.github/scripts/lib/retry.bash disable=SC1091
source "$SCRIPT_DIR/../.github/scripts/lib/retry.bash"

log() { echo "$@" >&2; }

# Self-publish guard. `private: true` marks a package that must never reach the
# registry, so skip the whole release. It fails CLOSED: anything other than a
# clean true/false from node (missing/malformed package.json, no node) aborts
# the run rather than falling through to publish.
# echo-fallback-ok: the `*)` arm below fails loud on the "error" sentinel.
IS_PRIVATE=$(node -p "require('./package.json').private === true" 2>/dev/null || echo "error")
case "$IS_PRIVATE" in
  true)
    log "package.json has \"private\": true; this repo does not publish to npm. Skipping."
    exit 0
    ;;
  false) ;;
  *)
    log "Error: could not read package.json \"private\" field (got: '$IS_PRIVATE'). Refusing to publish."
    exit 1
    ;;
esac

# npm authentication uses OIDC trusted publishing (id-token: write in the
# workflow), so no NODE_AUTH_TOKEN / NPM_TOKEN is required.

FRAGMENT_DIR="changelog.d"

# Update origin/main to the remote's main. The explicit refspec updates the
# remote-tracking ref whatever remote.origin.fetch says.
fetch_main() {
  # allow-unbounded: bounded by auto-version.yml's job timeout, as the tag push.
  git fetch --quiet origin +refs/heads/main:refs/remotes/origin/main
}

# Print the changelog fragments this release ships: those in the published commit
# that main still has. A fragment merged mid-release waits for the next release,
# and one that a release queued ahead of this one already shipped is gone from main.
released_fragments() {
  local fragment fragments
  fragments=$(git -c core.quotePath=false ls-tree -r --name-only HEAD -- "$FRAGMENT_DIR/") || return
  while IFS= read -r fragment; do
    [[ -z "$fragment" || "$fragment" == */.gitkeep ]] && continue
    if git cat-file -e "origin/main:$fragment" 2> /dev/null; then
      echo "$fragment"
    fi
  done <<< "$fragments"
}

# Run `towncrier build` for this release, with any extra arguments, over exactly
# the fragments named on stdin.
build_changelog() {
  local fragment
  rm -rf "$FRAGMENT_DIR" || return
  mkdir "$FRAGMENT_DIR" || return
  while IFS= read -r fragment; do
    [[ -z "$fragment" ]] && continue
    git show "origin/main:$fragment" > "$fragment" || return
  done
  bash "$SCRIPT_DIR/towncrier.sh" build --version "$NEW_VERSION" --date "$RELEASE_DATE" "$@" >&2
}

# Build the release-docs commit (README rev pin + CHANGELOG section) on top of a
# fresh fetch of main and push it. Rebuilding on each attempt means a merge that
# lands mid-release, another release's docs commit included, is built upon
# rather than conflicted with. A scratch index assembles the commit, so HEAD and
# the dirty package.json stay untouched.
push_release_docs() {
  local doc docs_commit docs_index docs_tree fragment fragments
  fetch_main || return
  # A push whose acknowledgment was lost has already landed; building again
  # would add a second section for this version.
  if [ -n "$(git log --fixed-strings --grep="docs: release $NEW_VERSION [skip ci]" --format=%H "v$NEW_VERSION..origin/main")" ]; then
    return 0
  fi
  docs_index="$(git rev-parse --absolute-git-dir)/release-docs.index"
  GIT_INDEX_FILE="$docs_index" git read-tree origin/main || return
  for doc in CHANGELOG.md README.md; do
    if [ -f "$doc" ]; then
      git show "origin/main:$doc" > "$doc" || return
    fi
  done
  if [ -f README.md ]; then
    NEW_VERSION="$NEW_VERSION" pnpm exec tsx "$SCRIPT_DIR/pin-readme-rev.ts" || return
  fi
  if [ -f CHANGELOG.md ]; then
    fragments=$(released_fragments) || return
    # towncrier only warns when its own `git rm` fails, so the fragments are
    # kept here and dropped from the docs commit below.
    GIT_INDEX_FILE="$docs_index" build_changelog --keep <<< "$fragments" || return
    while IFS= read -r fragment; do
      [[ -z "$fragment" ]] && continue
      GIT_INDEX_FILE="$docs_index" git rm --cached --quiet -- "$fragment" || return
    done <<< "$fragments"
  fi
  for doc in CHANGELOG.md README.md; do
    if [ -f "$doc" ]; then
      GIT_INDEX_FILE="$docs_index" git add -- "$doc" || return
    fi
  done
  docs_tree=$(GIT_INDEX_FILE="$docs_index" git write-tree) || return
  if [[ "$docs_tree" == "$(git rev-parse 'origin/main^{tree}')" ]]; then
    log "No release-docs changes to commit."
    return 0
  fi
  docs_commit=$(git commit-tree "$docs_tree" -p origin/main -m "docs: release $NEW_VERSION [skip ci]") || return
  # main-push-ok: the release workflow's ruleset-bypass PAT pushes this [skip ci] docs commit straight to main, after the release is tagged.
  # allow-unbounded: bounded by auto-version.yml's job timeout, as the tag push.
  git push origin "$docs_commit:refs/heads/main"
}

# Print the semver bump level. $1: commit subject lines (`%s`, one per
# line) — only these are checked for type prefixes, so prose in a commit
# body that happens to start with `feat:` can't inflate the bump. $2: full
# messages (`%B`), scanned only for BREAKING CHANGE footers. Rules, per
# Conventional Commits:
# - any `type!:` / `type(scope)!:` subject or `BREAKING CHANGE:` footer -> minor
#   (capped, not major). An automated push to main must never jump a major
#   version; a real major release is a deliberate, manual act (bump
#   package.json + tag/publish by hand). The breaking change still ships as a
#   minor.
# - else any `feat:` / `feat(scope):` subject -> minor
# - else (including commits with no conventional prefix at all) -> patch
determine_bump() {
  local subjects="$1" full_messages="$2"
  if grep -Eq '^[a-zA-Z]+(\([^)]*\))?!:' <<< "$subjects" \
    || grep -Eq '^BREAKING[- ]CHANGE:' <<< "$full_messages"; then
    log "Breaking-change marker detected, but automated MAJOR bumps are disabled — capping at 'minor'. Cut a major release by hand if one is intended."
    echo "minor"
  elif grep -Eq '^feat(\([^)]*\))?:' <<< "$subjects"; then
    echo "minor"
  else
    if ! grep -Eq '^[a-zA-Z]+(\([^)]*\))?:' <<< "$subjects"; then
      log "No Conventional Commits prefixes found; defaulting to patch."
    fi
    echo "patch"
  fi
}

# Get the latest published version from npm (source of truth). Only npm's 404
# for a never-published package means "first release"; any other failure
# (network blip, registry auth, rate limit) aborts, so a transient outage can
# never restart the version line at 0.0.1. stderr is captured separately so an
# npm notice on the success path can't contaminate CURRENT_VERSION.
PACKAGE_NAME=$(node -p "require('./package.json').name")
NPM_VIEW_ERR="$(mktemp)"
trap 'rm -f "$NPM_VIEW_ERR"' EXIT
if CURRENT_VERSION=$(npm view "$PACKAGE_NAME" version 2>"$NPM_VIEW_ERR"); then
  :
elif grep -q "E404" "$NPM_VIEW_ERR"; then
  CURRENT_VERSION="0.0.0"
else
  log "Error: npm view failed for '$PACKAGE_NAME' (not a 404 for an unpublished package):"
  cat "$NPM_VIEW_ERR" >&2
  exit 1
fi
# Empty output (never published) means first release; anything other than
# strict X.Y.Z (e.g. a prerelease) fails loudly rather than misfiring the bump.
CURRENT_VERSION="${CURRENT_VERSION%%$'\n'*}"
[[ -z "$CURRENT_VERSION" ]] && CURRENT_VERSION="0.0.0"
if ! [[ "$CURRENT_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  log "Error: npm returned a non-semver current version: '$CURRENT_VERSION'. Refusing to guess a bump."
  exit 1
fi
log "Current npm version: $CURRENT_VERSION"

# Find the latest version tag to determine which commits to analyze
# echo-fallback-ok: git describe exits non-zero when no v* tag exists, and the empty tag selects the first-release path below.
LAST_TAG=$(git describe --tags --match "v*" --abbrev=0 HEAD 2>/dev/null || echo "")

# npm's registry view can lag a publish by minutes, so a run queued behind a
# release may read the old version. The tag lands only after a successful
# publish, so the latest reachable release tag is a floor on what npm holds.
TAG_VERSION="${LAST_TAG#v}"
if [[ "$TAG_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  TAG_IS_NEWER=0
  "$SCRIPT_DIR/../node_modules/.bin/semver" --range ">$CURRENT_VERSION" "$TAG_VERSION" > /dev/null || TAG_IS_NEWER=$?
  case "$TAG_IS_NEWER" in
    0)
      log "npm reports $CURRENT_VERSION, but $LAST_TAG is already released; bumping from $TAG_VERSION."
      CURRENT_VERSION="$TAG_VERSION"
      ;;
    1) ;;
    *)
      log "Error: semver failed (exit $TAG_IS_NEWER) comparing $LAST_TAG with npm's $CURRENT_VERSION."
      exit 1
      ;;
  esac
fi

if [ -n "$LAST_TAG" ]; then
  # Skip if HEAD is already tagged (no new commits since last release)
  LAST_TAG_SHA=$(git rev-list -1 "$LAST_TAG")
  HEAD_SHA=$(git rev-parse HEAD)
  if [ "$LAST_TAG_SHA" = "$HEAD_SHA" ]; then
    log "No new commits since $LAST_TAG. Skipping."
    exit 0
  fi

  COMMITS=$(git log "$LAST_TAG"..HEAD --pretty=format:"- %s" --no-merges)
  COMMIT_SUBJECTS=$(git log "$LAST_TAG"..HEAD --pretty=format:%s --no-merges)
  COMMIT_MESSAGES=$(git log "$LAST_TAG"..HEAD --pretty=format:%B --no-merges)
else
  # No version tags found — analyze recent commits
  COMMITS=$(git log --pretty=format:"- %s" --no-merges -20)
  COMMIT_SUBJECTS=$(git log --pretty=format:%s --no-merges -20)
  COMMIT_MESSAGES=$(git log --pretty=format:%B --no-merges -20)
fi

if [ -z "$COMMITS" ]; then
  log "No commits to analyze. Skipping."
  exit 0
fi

# Skip when every commit since the tag is this script's own release-docs commit
# ("docs: release X.Y.Z [skip ci]"). The tag marks the published commit and the
# docs commit lands after it, so a re-dispatch with no real work must not read
# that docs commit as releasable and cut a spurious patch.
if ! grep -Evq '^docs: release [0-9]+\.[0-9]+\.[0-9]+ \[skip ci\]$' <<< "$COMMIT_SUBJECTS"; then
  log "Only release-docs commits since $LAST_TAG. Skipping."
  exit 0
fi

log "Commits to analyze:"
log "$COMMITS"

BUMP=$(determine_bump "$COMMIT_SUBJECTS" "$COMMIT_MESSAGES")
log "Conventional Commits bump level: $BUMP"

# Parse version components
IFS='.' read -r MAJOR MINOR PATCH_NUM <<< "$CURRENT_VERSION"

# Calculate new version. determine_bump never returns "major" (automated major
# bumps are disabled), so there is no major arm; the `*)` default fails loud
# rather than leaving NEW_VERSION unset on an unexpected bump level.
case $BUMP in
  minor)
    NEW_VERSION="${MAJOR}.$((MINOR + 1)).0"
    ;;
  patch)
    NEW_VERSION="${MAJOR}.${MINOR}.$((PATCH_NUM + 1))"
    ;;
  *)
    log "Error: unexpected bump level '$BUMP' (expected 'minor' or 'patch'). Refusing to guess a version."
    exit 1
    ;;
esac

log "New version: $NEW_VERSION"

# Validate version format (strict semver: X.Y.Z where X, Y, Z are non-negative integers)
if ! [[ "$NEW_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  log "Error: Invalid version format: $NEW_VERSION"
  exit 1
fi

# Check if version already exists on npm (safety net for retries)
if npm view "$PACKAGE_NAME@$NEW_VERSION" version &>/dev/null; then
  log "Version $NEW_VERSION already exists on npm. Skipping."
  exit 0
fi

# Build the changelog section before publishing, so a fragment towncrier rejects
# stops the release while nothing has shipped.
RELEASE_DATE=$(date -u +%Y-%m-%d)
if [ -f CHANGELOG.md ]; then
  if ! retry_cmd 4 2 fetch_main; then
    log "Error: failed to fetch main to read its changelog fragments."
    exit 1
  fi
  RELEASED_FRAGMENTS=$(released_fragments)
  if ! build_changelog --draft <<< "$RELEASED_FRAGMENTS"; then
    log "Error: towncrier could not build the changelog section for v$NEW_VERSION."
    exit 1
  fi
fi

# Update package.json in working directory only (not committed to git)
# allow-inline-program: a short package.json version stamp that reads only NEW_VERSION from the environment.
NEW_VERSION="$NEW_VERSION" node -e '
const fs = require("fs");
const pkg = JSON.parse(fs.readFileSync("package.json", "utf8"));
pkg.version = process.env.NEW_VERSION;
fs.writeFileSync("package.json", JSON.stringify(pkg, null, 2) + "\n");
'
log "Set package.json to $NEW_VERSION (working directory only)"

# Build and publish to npm
# Handle "already published" (exit code 1, HTTP 400/409) as success — can happen
# when npm registry caching causes the earlier safety check to miss an existing version
if ! PUBLISH_OUTPUT=$(pnpm publish --provenance --access public --no-git-checks 2>&1); then
  if [[ "$PUBLISH_OUTPUT" == *"Cannot publish over previously published version"* ||
    "$PUBLISH_OUTPUT" == *"Cannot publish over previously staged version"* ]]; then
    log "Version $NEW_VERSION already published (detected at publish time). Skipping."
    exit 0
  fi
  log "$PUBLISH_OUTPUT"
  exit 1
fi
log "$PUBLISH_OUTPUT"
log "✅ Published $PACKAGE_NAME@$NEW_VERSION"

# Tag the published commit immediately, before any docs work. The tag is the
# dedup guard that stops the next run from re-analyzing these commits, so it
# must land even if the docs push below fails; otherwise the next run would
# re-read the climbing npm version and bump again.
git tag "v$NEW_VERSION"
# allow-unbounded: auto-version.yml's job timeout-minutes bounds the release; `timeout` is absent on the macOS runners that run version-bump.test.mjs.
if ! retry_cmd 4 2 git push origin "v$NEW_VERSION"; then
  log "Error: failed to push tag v$NEW_VERSION after retries. The release is published;"
  log "       push the tag manually so the next run does not re-analyze these commits."
  exit 1
fi
log "Pushed tag v$NEW_VERSION"

# Commit the release docs (README rev pin + CHANGELOG entry) back to main so
# users see the release notes and an up-to-date pre-commit pin. A bot identity
# and `[skip ci]` keep the push from spawning another workflow run. A push that
# still fails after the retries fails the run loudly, but the tag above has
# already landed, so only the release docs need pushing by hand.
git config user.name "github-actions[bot]"
git config user.email "41898282+github-actions[bot]@users.noreply.github.com"
if ! retry_cmd 4 2 push_release_docs; then
  log "Error: failed to push the release-docs update for v$NEW_VERSION."
  log "       The release is published and tagged; push the release docs manually."
  exit 1
fi
