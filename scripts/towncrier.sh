#!/usr/bin/env bash
# Run the pinned towncrier, which builds CHANGELOG.md from changelog.d/.
set -euo pipefail
exec uvx towncrier==26.9.0 "$@"
