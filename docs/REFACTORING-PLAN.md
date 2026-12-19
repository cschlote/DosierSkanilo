# Refactoring Plan

Status: implemented through R-05; R-06 remains for Major 27. Audited on
2026-12-19 for `26.22.0`. This plan changes structure, not behavior or public API.

## Goal

Reduce the remaining review and maintenance risk from large modules and
overlapping compatibility seams. The refactoring keeps the existing storage
behavior, JSON v5 format, SQLite schema v6, CLI output, and public import paths
unchanged unless a work package explicitly says otherwise.

The plan continues the module splits that already landed for the catalog
contract, the blob model, `Repository`, the repository transfer, and the JSON
catalog backend. It does not reopen completed work.

## Baseline

The backend contains about 50,600 lines in 73 D source files, including
unittests and the synthetic fixture generator. The largest remaining modules
are:

| Module | Lines | Observation |
| --- | ---: | --- |
| `source/dosierskanilo/sqlitecatalogbackend.d` | 3,554 | Class plus factories plus about 1,060 lines of unittests |
| `source/dosierskanilo_cli/main.d` | 2,091 | Command dispatch and handlers in one module |
| `source/dosierskanilo_cli/parser.d` | 1,955 | Options, validation, help, and parser tests |
| `source/dosierskanilo/operationrunner.d` | 1,897 | Public entry points plus about 1,240 lines of unittests |
| `source/dosierskanilo/repository/metadata.d` | 1,865 | Selection, worker batches, extraction, persistence, tests |
| `source/dosierskanilo/catalogcontracttests.d` | 1,561 | Test-only contract fake and suites |
| `source/dosierskanilo/jsoncontent.d` | 1,551 | JSON content, archive, torrent, export members |
| `source/dosierskanilo/model/blobarchives.d` | 1,525 | Archive indexing plus tests |
| `source/dosierskanilo/jsoncatalogbackendtests.d` | 1,204 | Test-only JSON adapter suites |
| `source/dosierskanilo/testdata.d` | 1,204 | Synthetic corpus generator plus tests |

Completed splits that this plan builds on:

- `model/namedbinaryblob.d` into model, JSON catalog, update, archive, and
  merge modules.
- `repository/repository.d` into lifecycle, transfer, query, password, and
  operation mixins.
- `repository/transfer.d` into import/export, catalog reads, and reference
  queries.
- `catalogbackend.d` into value types, interfaces, and contract tests.
- `jsoncatalogbackend.d` into session, tree, content, index, document, and
  test modules.

## Principles

- The 26.21.1 unit failure is fixed. Every package starts and finishes on a
  passing suite at or above 90.00 % coverage.
- One work package per `refactor/...` branch and one thematic commit series.
- Move code before changing it. Do not combine a split with a behavior fix,
  performance change, or schema change.
- Keep public symbols, import paths, Ddoc contracts, and runtime behavior
  unchanged. A moved module stays private unless it already was public.
- Use mixin templates only where class state, virtual dispatch, or override
  semantics require them, as the existing `Repository` and JSON backend
  splits do.
- Move tests into child modules only when they use public or package
  interfaces. Do not widen visibility just to relocate a test.
- Start and finish every work package with the complete local gate:
  `DC=ldc2 ./scripts/test.sh` and `./scripts/lint.sh`.
- Coverage must not fall below the recorded baseline of 90.20 %. The
  `scripts/test.sh` gate remains at 85.00 %.
- Update `TODO.md` and module headers after each package. Internal refactors
  normally need no `CHANGELOG.md` entry.

## Work packages

Completed on 2026-12-17: R-01 moved the SQLite adapter, operation runner, and
parser/progress unittests into child test modules; R-02 split
`SqliteCatalogBackend` into five focused mixin modules while keeping the
`sqlitecatalogbackend.d` assembly and factories; R-03 was satisfied by the
test extraction (`operationrunner.d` is about 650 lines); R-04 split CLI
progress output, settings diagnostics, and query output into dedicated
modules; R-05 split metadata selection, worker execution, and persistence
modules and moved archive indexing helpers and tests out of `blobarchives.d`.

### R-01: Extract adapter test modules (done)

Move the unittests that already exercise public interfaces out of the two
largest production modules:

- `sqlitecatalogbackend.d` to `sqlitecatalogbackendtests.d`
- `operationrunner.d` to `operationrunnertests.d`
- `parser.d` to `parsertests.d`

Acceptance:

- Production modules shrink by the moved test code; no test is deleted.
- The unit count stays at 288 and every moved test still runs.
- No public or package symbol is added just for the move.
- `sqlitecatalogbackend.d` falls below 2,600 lines.

### R-02: Split the SQLite catalog backend (done)

Split `SqliteCatalogBackend` into focused mixin modules while keeping
`sqlitecatalogbackend.d` as the assembly and factory module:

- backend state, constructor, lifecycle, target validation, and identity
  tokens,
- directory, file, content, cursor, and page queries,
- content details, media, torrent, and archive projections,
- archive member resolution, extraction leases, and password access,
- import, export, and subset transfer,
- `runOperation` wrappers and repository status.

Acceptance:

- No resulting module exceeds about 900 lines.
- `SqliteCatalogBackend` keeps its existing public class name and method set.
- JSON/SQLite parity tests, archive tests, and export cancellation tests pass
  unchanged.
- `dub lint dosierskanilo --config=cli --report` adds no public symbol.

### R-03: Split the operation runner (done via R-01)

Separate the public `runOperation` overloads from shared result/lease helpers
and from the repository and JSON execution paths:

- public dispatch and validation,
- target lease, failure mapping, and progress helpers,
- repository scan/metadata/analysis execution,
- JSON scan/analysis execution and safe-point persistence.

Acceptance:

- `runOperation` signatures and terminal-result semantics are unchanged.
- Cancellation, pause/resume, partial commit, and lease tests pass unchanged.
- The public module remains `dosierskanilo.operationrunner`.

The R-01 test extraction reduced `operationrunner.d` to roughly 650 lines, so
no further split is needed before R-04.

### R-04: Decompose the CLI (done)

Split `main.d` by command family and move parser tests out of `parser.d`:

- init/scan/metadata/analyze handlers,
- query and status handlers,
- import/export/backup/restore/recover handlers,
- shared command dispatch and error mapping,
- parser option tables, validation, and help rendering.

Acceptance:

- `scripts/test-cli.sh` passes without assertion changes.
- `--help`, exit codes, stdout/stderr separation, and progress formatting stay
  byte-compatible for the covered cases.
- `main.d` and `parser.d` each fall below about 1,200 lines.

The implementation split `progressoutput.d`, `settings.d`, and `queryoutput.d`
out of the CLI modules; `main.d` is about 1,150 lines and `parser.d` about 600
lines.

### R-05: Split the remaining repository pipelines (done)

Split the metadata and archive indexing pipelines along their data flow:

- blob/archive selection queries,
- worker batching and cancellation/pause checkpoints,
- per-job extraction and persistence,
- archive shallow/deep/nested indexing.

Acceptance:

- Metadata and archive tests pass unchanged.
- No new public API; helper visibility is package-private at most.
- The split does not change the metadata commit unit or rescan rules.

### R-06: Remove legacy seams in 27.0 (large, breaking)

This package belongs to the Major 27 format break, not to a 26.x release.
It removes code that only exists for old formats and deprecated entry points:

- `service/scanning.d` and the deprecated `deserializeDataClassJsonFile`
  overload,
- JSON readers and normalization for root arrays and versions 0-4,
- SQLite schema migrations 1-5 and their fixtures,
- the `NamedBinaryBlobWrapper` alias and compatibility-only DTOs,
- redundant `Repository` convenience wrappers that no frontend uses.

Acceptance:

- Every remaining catalog is JSON v5 or the 27 SQLite baseline.
- Legacy inputs fail with an actionable rescan/recreate message.
- The full gate, release checklist, and a fresh large-catalog round-trip pass.

### R-07: Documentation and source-map hygiene (small)

- Keep the README source map aligned with the split modules.
- Keep `ARCHITECTURE.md` and `DATABASE.md` free of in-progress WP wording.
- Link active plans from `TODO.md`, not from historical plan documents.
- Update line-count and test-baseline evidence when a split lands.

Acceptance:

- No maintained document points at a removed module or an open work package
  that is already complete.
- Markdown lint passes for the new and changed documents.

## Sequence and effort

| Order | Package | Depends on | Estimate |
| --- | --- | --- | --- |
| 1 | R-01 test extraction | none | 0.5 day |
| 2 | R-02 SQLite backend split | R-01 | 1-2 days |
| 3 | R-03 operation runner split | R-01 | 0.5-1 day |
| 4 | R-04 CLI decomposition | R-01 | 2-3 days |
| 5 | R-05 repository pipelines | R-02 | 1-2 days |
| 6 | R-07 documentation hygiene | each package | 0.5 day |
| 7 | R-06 legacy removal | Major 27 go-ahead | 3-5 days |

Stop after R-02 and R-03 for a full gate and a release-quality checkpoint. The
CLI split is the largest review surface and should not be bundled with the
backend splits.

## Non-goals

- No behavior change, schema change, JSON format change, or new dependency.
- No GC tuning or manual allocator work.
- No network-filesystem support and no generic SQL backend abstraction.
- No scan-history model.
- No file moves that break documented import paths; compatibility aliases
  follow the versioning policy in `docs/development/engineering-workflow.md`.
