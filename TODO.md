# TODO

Current engineering plan for the backend library, CLI, JSON transfer, and
SQLite repository. Active forward-looking work lives in
[`docs/ROADMAP.md`](docs/ROADMAP.md); structural work lives in
[`docs/REFACTORING-PLAN.md`](docs/REFACTORING-PLAN.md). User-visible changes
are listed in [`CHANGELOG.md`](CHANGELOG.md). Historical implementation
records remain in [`docs/SQLITE-IMPLEMENTATION-PLAN.md`](docs/SQLITE-IMPLEMENTATION-PLAN.md)
and [`docs/reviews/`](docs/reviews/).

## Current status (2026-12-17)

- Released version `26.21.0`; `v26.21.0` pairs with unchanged GUI `0.15.1`.
- `testing` after the release adds selective per-blob MediaInfo
  extractor-version migration for SQLite repositories, JSON-import version
  seeding, stale MediaInfo reporting in `status`, a concurrent
  SQLite read/write benchmark with a long-read snapshot regression test, and
  the R-01/R-02/R-04/R-05 test extraction, backend/CLI/metadata module splits,
  and archive indexing support split.
- Unit suite: 294 tests, all passing, including the version-aware MediaInfo
  MP3 duration check, the expanded archive-only rescan matrix, the MediaInfo
  migration/resume tests, and the snapshot reader test.
- Coverage: 88.43 %; `scripts/test.sh` and `scripts/test-cli.sh` passed on
  2026-12-17.
- `scripts/lint.sh` and `scripts/build-docs.sh` pass; GUI unit tests (80),
  coverage 36.66 %, and the Xvfb display suite pass with the backend.
- The older-compiler build failure in CI was fixed in `6377c08`; GitLab
  Debian 13 and Ubuntu 24.04 jobs passed, while remaining pipeline failures
  were GitLab HTTP 429 source-fetch rate limits. The Alpine build and full
  gate passed in a local `alpine:3.23` container with the serial test runner.
- The catalog contract, SQLite repository, JSON backend, operation API,
  archive support, and release automation described in the architecture docs
  are implemented. The open work is evidence, cleanup, scale, and optional
  new capability.

## Active plans

- **26.21 stabilization:** refreshed verification evidence, CI authority
  decision, metadata parity, rescan matrix, and read/write measurements. See
  [`docs/ROADMAP.md`](docs/ROADMAP.md#milestone-2621-stabilize-and-close-evidence-gaps).
- **26.22 MediaInfo migration:** selective per-blob refresh after a MediaInfo
  library version change, resumable at blob granularity. SQLite migration and
  JSON import/status detection are complete; JSON v5 uses an explicit full
  rescan and per-blob JSON resumability is deferred to a later JSON version.
  See
  [`docs/ROADMAP.md`](docs/ROADMAP.md#milestone-2622-mediainfo-extractor-version-migration).
- **27.0 format cut:** one JSON baseline, one SQLite baseline, removal of
  legacy migrations and deprecated entry points. See
  [`docs/ROADMAP.md`](docs/ROADMAP.md#milestone-270-one-persisted-format-baseline).
- **Refactoring:** extract adapter tests, split `SqliteCatalogBackend`, split
  the operation runner, decompose the CLI, and split the remaining repository
  pipelines. See [`docs/REFACTORING-PLAN.md`](docs/REFACTORING-PLAN.md).

## Consistency audit (2026-12-13, updated 2026-12-16)

| Finding | Evidence | Action |
| --- | --- | --- |
| Unit baseline was stale | `testing.md` said 274 tests / 89.3 %; TODO said 287 / 90.5 % | Recorded 288 tests and 90.58 % coverage on 2026-12-16 |
| Coverage gate undocumented | `scripts/test.sh` enforces 85.00 % | Added to the testing baseline |
| One test was environment-dependent | MediaInfo duration differed from the hardcoded value | Fixed: version-aware exact expectation and green full gate |
| TODO lagged releases | 26.19.0 and 26.20.0 are released but TODO stopped at 26.18.0 | Rebased TODO on 26.20.0 |
| Parity stamp was stale | `OPERATION-PARITY.md` names 26.18.0 and 280 tests | Refresh stamp and checklist in 26.21.2 |
| GitHub CI is disabled | `gh workflow list` reports `disabled_manually` | Decide authority in 26.21.3 |
| Testing guide overstates GitHub CI | It says GitHub Actions runs jobs | Align with the CI decision |
| Architecture still describes WP-13 as in progress | `ARCHITECTURE.md` says the interface is being introduced | Updated to the implemented state |
| README source map omitted the SQLite adapter | `sqlitecatalogbackend.d` was not listed | Added the current adapter and support modules |
| MediaInfo version detection is absent | Per-blob version columns exist but stay empty; only archive indexes compare versions | Planned as milestone 26.22 |
| GitLab build jobs failed | Older D compilers rejected wildcard-imported `isAbsolute` in `main.d` | Fixed in `6377c08` with `isRooted`; Debian/Ubuntu CI passed |
| Archive-only rescan evidence was thin | Only one unit and CLI smoke test | Added `--only`, `--archive-limit`, shallow/deep, JSON and CLI coverage |
| GUI verification was stale | 26.19/26.20 shipped without the manual checklist | 2026-12-17 exception recorded; GUI unit and display suites passed |
| Review 2026-11-22 is partly obsolete | F-02 partly open; F-03, F-04, F-07, F-08, F-09, F-10 fixed | Remaining items are carried into the roadmap |

The review findings that remain open are F-01 (persistence entry-point
overlap), F-02 (remaining large modules), F-05 (manual parity evidence),
F-06 (CI authority), F-11 (concurrency measurement), and F-12 (documentation
check). F-02 is handled by the refactoring plan; F-01, F-05, F-06, F-11, and
F-12 are handled by the 26.21 and 28 milestones.

## Near-term checklist (26.21)

- [x] Fix the MediaInfo duration assertion and restore a green unit gate.
- [x] Re-run the full gate and record the unit count, coverage, and CLI result
      (288 passed, 90.58 %, CLI passed on 2026-12-16).
- [x] Add JSON/SQLite metadata parity checks for the synthetic corpus.
- [x] Add the rescan matrix: shallow, deep, limit, resume, archive-only.
- [x] Refresh the `OPERATION-PARITY.md` stamp and execute or explicitly
      except the manual GUI checklist.
- [x] Decide whether GitHub Actions is re-enabled or GitLab is documented as
      the only authoritative pipeline.
- [ ] Add the concurrent read/write benchmark and record it in
      `docs/BENCHMARKS.md`.
- [ ] Complete the remaining page and detail measurements listed in
      `docs/BENCHMARKS.md`.
- [ ] Add the documentation check for module headers and internal links.

## Major 27 checklist

The detailed work items and acceptance criteria are in the roadmap. The
short version:

- [ ] Freeze JSON v5 and the new SQLite baseline (v6 plus stored/indexed
      `is_virtual`, expected v7).
- [ ] Reject JSON v0-v4 and SQLite schemas 1-5 with actionable errors.
- [ ] Remove legacy readers, migrations, compatibility DTOs, and
      `service/scanning.d`.
- [ ] Keep `backup`/`restore` and the v5 export/import path.
- [ ] Verify a fresh large repository end to end and update all format docs.
- [ ] Release `27.0.0` with a clear rebuild/rescan note.

## Completed milestones (compact)

- **26.21.0:** `--rescan-archives` archive-only index rebuilds, legacy scanner
  and `verbose` deprecations, version-aware MediaInfo test, older-compiler
  build fix, serial full-gate test runner, rescan-matrix coverage, refreshed
  parity/roadmap documentation, and aligned packaging metadata.
- **26.20.0:** RAR duplicate-member metadata, `isSymlink` descriptor flag,
  module splits for the blob model, `Repository`, transfer, catalog backend,
  and JSON backend; legacy fixture and migration tests.
- **26.19.0:** narrowed public package facade, 85 % coverage gate, parser fuzz
  tests, legacy JSON round-trip test, completed operation parity checklist.
- **26.18.0 and earlier:** SQLite schema v6, JSON v5, shared catalog backend,
  controlled operation API, archive deep-scan resume, bulk extraction,
  `--only` single-file metadata, recovery/backup/restore hardening, and the
  P0 review remediation. Details are in `CHANGELOG.md` and the review reports.

## Historical records

- Release-by-release changes: [`CHANGELOG.md`](CHANGELOG.md).
- SQLite rollout and work packages: [`docs/SQLITE-IMPLEMENTATION-PLAN.md`](docs/SQLITE-IMPLEMENTATION-PLAN.md).
- Review findings and remediation: [`docs/reviews/`](docs/reviews/).
- Verification commands and test layers: [`docs/development/testing.md`](docs/development/testing.md).
- Change, branch, versioning, and release rules: [`AGENTS.md`](AGENTS.md) and
  [`docs/development/engineering-workflow.md`](docs/development/engineering-workflow.md).
