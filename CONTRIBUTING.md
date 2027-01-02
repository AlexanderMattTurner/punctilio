# Contributing to `punctilio`

Thanks for your interest! This document covers the practical bits.

## Setup

You need Node.js 20+ and [pnpm](https://pnpm.io) (the version pinned in `package.json`’s `packageManager` field).

```bash
pnpm install
```

## Development commands

```bash
pnpm test        # Jest test suite
pnpm lint        # ESLint over src/ and scripts/
uvx pre-commit==4.6.0 run --all-files   # ci-truth-serum lints (.pre-commit-config.yaml), as lint.yml runs them
pnpm benchmark   # build, then run benchmark.mjs against competitor libraries
pnpm build       # tsc
pnpm mutation    # Stryker mutation testing (slow; CI runs it daily)
pnpm mutation:changed   # Stryker over only the files changed on this branch
```

## Testing

Jest enforces **100% coverage** (branches, functions, lines, statements) via `coverageThreshold` in `jest.config.js`—CI fails below that, so new branches need tests. Parametrize tests for compactness; avoid duplicative cases. Transformations must be idempotent: `transform(transform(x)) === transform(x)`.

### Property-based fuzzing

`src/tests/fuzz.test.ts` runs [fast-check](https://fast-check.dev/) properties on every test run: transform idempotence over arbitrary unicode and option combinations, multi-node `ProseView` semantics against a flat-string oracle, `definePass` template semantics against `String.replace`, and HTML/Markdown round-trips. Each run draws a fresh seed, so CI keeps exploring new inputs. A failure prints the seed and the shrunken counterexample; reproduce with `FUZZ_SEED=<seed> FUZZ_PATH=<path> pnpm test fuzz`, and soak locally with `FUZZ_RUNS=200000`. If the fuzzer finds a counterexample, fix the underlying gate (usually a later pipeline pass rewriting a character an earlier pass's rule keyed on) rather than special-casing the input.

### Mutation testing

`pnpm mutation` runs [Stryker](https://stryker-mutator.io/) over `src/` using the Jest suite (minus the regex-safety analysis gate and the randomized fuzz file — see `jest.stryker.config.js`). CI runs it daily (not on pull requests) via `mutation.yml`: a `prep` job plans the shards from `config/mutation-weights.json` — measured test executions per file, refreshed weekly by `refresh-mutation-weights.yml` — so the shard count autoscales and the split stays cost-balanced as the source grows, with no file groups to hand-tune. Each shard keeps a per-shard incremental cache (so only mutants touched since the last run re-run) and publishes its reports as an artifact. Shards run `stryker.shard.config.mjs`, which disables `thresholds.break` (Stryker applies it per process, so a shard holding a few weakly-tested files would fail on its own); a final job pools every shard's mutants and fails when the aggregate score is under `thresholds.break` in `stryker.config.json`, the single place the threshold lives. A failed scheduled run opens or comments on a `ci-failure` issue. Surviving mutants point at assertions worth strengthening; run `pnpm mutation:changed` before opening a PR so new code doesn't lower the score.

## Regex safety

This library is regex-heavy, so ReDoS prevention is taken seriously:

- `pnpm lint` runs `eslint-plugin-redos` and `eslint-plugin-regexp` to guard against unsafe patterns.
- The test suite uses [`recheck`](https://makenowjust-labs.github.io/recheck/) to statically verify regexes are free of catastrophic backtracking.

If your change adds or modifies a regex, expect both gates to weigh in.

## Changelog

Don’t edit `CHANGELOG.md`. [towncrier](https://towncrier.readthedocs.io/) builds it at release time from one file per change in `changelog.d/`, named `<issue or PR number>.<type>.md`, or `+<any-name>.<type>.md` when there is no number. The type is `added`, `changed`, `deprecated`, `removed`, `fixed`, or `security`. To add one (needs [uv](https://docs.astral.sh/uv/)):

```bash
bash scripts/towncrier.sh create --content "Describe the change for users." 323.fixed.md
```

Skip the file when users won’t notice the change. A release with no files gets a section that says “No significant changes.”

## CI

Pull requests run the test and lint workflows on Node 20, 22, and 24; the sharded mutation-testing matrix runs daily. GitHub Actions are SHA-pinned, and the lint workflow rejects unpinned `uses:` references.

To land a pull request, arm auto-merge or add the `merge-bot` label. `merge-bot.yaml` then merges it as a GitHub App, so the merge commit carries a `+0000` timestamp rather than your local UTC offset.
