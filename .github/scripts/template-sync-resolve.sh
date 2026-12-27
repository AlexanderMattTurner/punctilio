#!/usr/bin/env bash
# Resolve the conflict markers template-sync.sh wrote, in the sync run itself,
# so the sync PR arrives ready to read instead of carrying raw markers and a
# request for someone else to clean up later.
#
# This is a DRIVER, not a second resolver. Tier 2 is the resolver's own
# auto-resolve/run-ladder.py — the same per-block bounded model runs, over the
# same login ladder, that the merge-conflict resolver uses. A sync conflict is a
# marker-bearing file, which is exactly the ladder's input, so nothing here
# re-implements resolution or the retry rules between logins.
#
# Two tiers, cheapest first:
#   1. STRUCTURAL — mergiraf re-merges from the markers, syntax-aware. Free, and
#      the result is reproducible from the inputs by anyone.
#   2. MODEL — the ladder resolves whatever is left, one bounded run per file.
#
# Which tier resolved which file is the output that matters, because the
# workflow's auto-merge predicate only accepts a sync whose every resolution was
# deterministic. A model resolution is exactly the class the merge-delta reviewer
# exists to catch, so it must not also be the class that merges unattended.
#
# Env:
#   CONFLICT_FILES           whitespace-separated marker-bearing paths (required)
#   PR_NUMBER                the sync PR, for the per-file prompt (required)
#   RUNNER_TEMP              where the ladder keeps its scratch files (required
#                            when tier 2 runs)
#   CLAUDE_CODE_OAUTH_TOKEN[_FALLBACK…]
#                            the logins lib/claude-oauth-ladder.bash names. With
#                            none set, tier 2 is skipped and its files are
#                            reported unresolved, for a human to resolve
#   MERGIRAF_BIN             test override for the structural tier
#   GITHUB_OUTPUT            appended with:
#                              deterministic=<paths mergiraf solved>
#                              by_model=<paths the model resolved>
#                              unresolved=<paths still carrying markers>
#                              all_deterministic=true|false
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=.github/scripts/lib/merge-conflict.bash
source "$(cd "${SCRIPT_DIR}/lib" && pwd)/merge-conflict.bash"
# shellcheck source=.github/scripts/lib/claude-oauth-ladder.bash
source "$(cd "${SCRIPT_DIR}/lib" && pwd)/claude-oauth-ladder.bash"

has_login=false
[[ -z "$(claude_oauth_ladder)" ]] || has_login=true

# Tier 2 runs the resolver's run-ladder.py, and the resolver is its own repository
# now — so the caller must stage it and say where. Required, not derived: an
# empty default would silently skip the model tier and report every conflict
# unresolved, which reads as "the model found nothing" rather than as a missing
# checkout.
: "${RESOLVER_DIR:?RESOLVER_DIR required — clone the resolver repository and point this at its .github/resolver}"

: "${PR_NUMBER:?PR_NUMBER required}"
out="${GITHUB_OUTPUT:?GITHUB_OUTPUT required}"

read -ra conflicts <<<"${CONFLICT_FILES:?CONFLICT_FILES required}"

# install_sidecar_resolutions FILE — copy each scratch resolution over its path.
# FILE is the ladder's JSON map of path to scratch file, null where a shard
# delivered none. A path with nothing to install keeps its markers.
install_sidecar_resolutions() {
  local path source delivered
  [[ -s "$1" ]] || return 0
  delivered="$(jq -r 'to_entries[] | select(.value) | [.key, .value] | @tsv' "$1")" || {
    echo "::warning::template-sync-resolve: could not read the scratch resolutions in $1; those files keep their markers."
    return 0
  }
  while IFS=$'\t' read -r path source; do
    # A symlink would copy whatever it points at into the repository.
    [[ -s "$source" && ! -L "$source" ]] || continue
    cat "$source" >"$path"
  done <<<"$delivered"
}

deterministic=()
remaining=()

# Tier 1: structural. Unlike the auto-resolver's pre-pass, a MISSING binary here
# is not fatal — it degrades to tier 2, which still resolves the file. The
# auto-resolver refuses because there the alternative is spending on the paid
# pass silently; here the tiers are reported per file either way, and the
# auto-merge predicate reads that report, so a degraded run cannot merge itself.
mergiraf_bin="${MERGIRAF_BIN:-mergiraf}"
if command -v "$mergiraf_bin" >/dev/null; then
  scratch="$(mktemp -d)"
  trap 'rm -rf "$scratch"' EXIT
  for f in "${conflicts[@]}"; do
    # Non-empty is required: mergiraf exits 0 printing NOTHING when it cannot
    # generate a solution, so testing the exit status and the absence of markers
    # alone would accept an empty result and blank the file.
    if timeout --kill-after=10 60 "$mergiraf_bin" solve -p "./${f}" >"$scratch/solved" 2>"$scratch/log" &&
      [[ -s "$scratch/solved" ]] &&
      ! grep -qE "$CONFLICT_MARKER_RE" "$scratch/solved"; then
      cat "$scratch/solved" >"$f"
      deterministic+=("$f")
    else
      remaining+=("$f")
    fi
  done
else
  echo "template-sync-resolve: no mergiraf on PATH — every conflict goes to the model tier."
  remaining=("${conflicts[@]}")
fi

if [[ ${#deterministic[@]} -gt 0 ]]; then
  echo "Structurally resolved ${#deterministic[@]} file(s): ${deterministic[*]}"
fi

# Tier 2: the model, over whatever structure could not settle.
by_model=()
if [[ ${#remaining[@]} -gt 0 ]]; then
  if [[ "$has_login" == false ]]; then
    echo "template-sync-resolve: no Claude login is set — leaving ${#remaining[@]} conflict(s) for a human."
  else
    echo "Handing ${#remaining[@]} conflict(s) to the model: ${remaining[*]}"
    # The ladder shells out to `claude`. Installing it here, only once this tier
    # is reached, means a registry failure costs this tier alone: the structural
    # results above still reach the branch. The resolver's own installer, so the
    # CLI is the version its ladder installs and each rung finds it in place.
    if bash "${RESOLVER_DIR}/install-claude-cli.sh"; then
      # The ladder owns which failure moves to the next login; fanout, which it
      # runs, owns the per-file prompt, the concurrency bound and the actor gate.
      # A file the model failed on must be reported unresolved rather than
      # collapsing the whole sync.
      # A login's rung number is its place in the list, so the ladder's log names
      # the right secret. The ladder steps over an empty rung.
      # The ladder's outputs go to a scratch file: this step's own are below.
      # 1200 seconds is shared by every rung and leaves the job's 30 minutes room
      # for the steps around it.
      fanout_dir="${RUNNER_TEMP}/conflict-fanout"
      # echo-fallback-ok: the marker sweep below is the real verdict, not this exit status
      (
        for i in "${!CLAUDE_OAUTH_LADDER_VARS[@]}"; do
          login_var="${CLAUDE_OAUTH_LADDER_VARS[i]}"
          export "RUNG_$((i + 1))_TOKEN=${!login_var:-}"
        done
        # The claude CLI refuses Edit and Write on some paths, such as .claude/.
        # The resolver names them, and its shards deliver those to scratch files.
        # shellcheck source=/dev/null
        sidecar="$(source "${RESOLVER_DIR}/auto-resolve/lib.sh" && harness_unwritable_matches "${remaining[@]}")" || exit 1
        CONFLICT_LIST="${remaining[*]}" \
          MODIFY_DELETE_PATHS="" \
          SIDECAR_PATHS="$sidecar" \
          FANOUT_DIR="$fanout_dir" \
          PR_NUMBER="$PR_NUMBER" \
          FANOUT_BUDGET_SECONDS=1200 \
          AUTO_RESOLVE_DEAD_CREDENTIALS="${RUNNER_TEMP}/template-sync-dead-credentials.jsonl" \
          GITHUB_OUTPUT="${RUNNER_TEMP}/template-sync-ladder-output" \
          python3 "${RESOLVER_DIR}/auto-resolve/run-ladder.py"
      ) ||
        echo "template-sync-resolve: the model tier exited non-zero; the marker sweep below decides." >&2
      install_sidecar_resolutions "${fanout_dir}/sidecar-resolutions.json"
    else
      echo "template-sync-resolve: installing the claude CLI failed; the marker sweep below decides." >&2
    fi
    by_model=("${remaining[@]}")
  fi
fi

# The verdict is the FILE, not either tier's exit status. A tier that claimed
# success while leaving a marker behind would otherwise hand a broken file to
# the auto-merge predicate as a clean resolution.
unresolved=()
still_deterministic=()
for f in "${deterministic[@]}"; do
  if grep -qE "$CONFLICT_MARKER_RE" "$f" 2>/dev/null; then
    unresolved+=("$f")
  else
    still_deterministic+=("$f")
  fi
done
resolved_by_model=()
for f in "${by_model[@]}"; do
  if grep -qE "$CONFLICT_MARKER_RE" "$f" 2>/dev/null; then
    unresolved+=("$f")
  else
    resolved_by_model+=("$f")
  fi
done
if [[ "$has_login" == false && ${#remaining[@]} -gt 0 ]]; then
  unresolved+=("${remaining[@]}")
fi

# all_deterministic gates the workflow's auto-merge. It requires that something
# was resolved AND that nothing needed a model AND that nothing is still
# conflicted — so an empty run, a model-assisted run and a partial run all
# refuse the same way.
all_deterministic=false
if [[ ${#unresolved[@]} -eq 0 && ${#resolved_by_model[@]} -eq 0 && ${#still_deterministic[@]} -gt 0 ]]; then
  all_deterministic=true
fi

{
  echo "deterministic=${still_deterministic[*]:-}"
  echo "by_model=${resolved_by_model[*]:-}"
  echo "unresolved=${unresolved[*]:-}"
  echo "all_deterministic=${all_deterministic}"
} >>"$out"

if [[ ${#unresolved[@]} -gt 0 ]]; then
  echo "::warning::template-sync-resolve: ${#unresolved[@]} file(s) still carry conflict markers: ${unresolved[*]}"
fi
