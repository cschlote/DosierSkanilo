#!/bin/sh
set -eu

echo "Running D lint"
if ! command -v ldc2 >/dev/null 2>&1; then
	echo "ERROR: ldc2 is not installed." >&2
	exit 1
fi
if ! command -v dub >/dev/null 2>&1; then
	echo "ERROR: dub is not installed." >&2
	exit 1
fi
# Lint the CLI configuration that the test suite also builds, not the
# default configuration.
dub lint dosierskanilo --config=cli --report

echo "Running hadolint"
if ! command -v hadolint >/dev/null 2>&1; then
	echo "ERROR: hadolint is not installed." >&2
	exit 1
fi
if [ -f Dockerfile ]; then
	hadolint Dockerfile
else
	echo "No Dockerfile found, skipping hadolint."
fi

echo "Running shellcheck"
if ! command -v shellcheck >/dev/null 2>&1; then
	echo "ERROR: shellcheck is not installed." >&2
	exit 1
fi

find scripts -type f -name '*.sh' | while IFS= read -r script_file; do
	shellcheck "$script_file"
done

echo "Running markdown lint"
# Keep the maintained documentation list in one place. Glob patterns expand
# when the linters run.
markdown_files="README.md AGENTS.md docs/ARCHITECTURE.md docs/ARCHIVE-SUPPORT.md docs/BENCHMARKS.md docs/JSON-FORMAT.md docs/DATABASE.md docs/OPERATION-API.md docs/OPERATION-PARITY.md docs/CATALOG-DOMAIN.md docs/REFACTORING-PLAN.md docs/ROADMAP.md docs/SQLITE-IMPLEMENTATION-PLAN.md $(find docs/reviews -name '*.md' | sort | tr '\n' ' ') CHANGELOG.md TODO.md"
if command -v markdownlint-cli2 >/dev/null 2>&1; then
	# shellcheck disable=SC2086 # the glob and word splitting are intentional
	markdownlint-cli2 $markdown_files
elif command -v markdownlint >/dev/null 2>&1; then
	# shellcheck disable=SC2086
	markdownlint $markdown_files
elif command -v mdl >/dev/null 2>&1; then
	# shellcheck disable=SC2086
	mdl $markdown_files
else
	echo "ERROR: markdownlint-cli2, markdownlint, or mdl is not installed." >&2
	exit 1
fi

echo "Running documentation consistency checks"
./scripts/check-docs.sh

echo "Linting finished successfully."
