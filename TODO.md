# TODO

Current engineering plan for the backend library, CLI, JSON transfer, and
SQLite repository. Active forward-looking work lives in
[`docs/ROADMAP.md`](docs/ROADMAP.md); structural work lives in
[`docs/REFACTORING-PLAN.md`](docs/REFACTORING-PLAN.md). User-visible changes
are listed in [`CHANGELOG.md`](CHANGELOG.md). Historical implementation
records remain in [`docs/SQLITE-IMPLEMENTATION-PLAN.md`](docs/SQLITE-IMPLEMENTATION-PLAN.md)
and [`docs/reviews/`](docs/reviews/).

## Current status (2026-12-13)

- Version `26.20.0`; branch `testing` at `de790fe` (`26.20.0-7-gde790fe`).
- Unit suite: 288 tests, 287 passing and 1 failing. The failure is
  environment-dependent: `getMediaTypeSignature` expects the audio duration
  `38 s 217 ms`, while the installed MediaInfo library reports `38 s 160 ms`
  for the checked-in fixture.
- Coverage: 90.20 % from `dub test -b unittest-cov`; `scripts/test.sh` keeps
  its 85.00 % gate.
- CLI integration: `./scripts/test-cli.sh` passed on 2026-12-13.
- The full `scripts/test.sh` gate currently stops at the failing unit test
  before it reaches the CLI and coverage checks.
- `scripts/lint.sh` and `scripts/build-docs.sh` were not part of the
  2026-12-13 audit.
- The catalog contract, SQLite repository, JSON backend, operation API,
  archive support, and release automation described in the architecture docs
  are implemented. The open work is evidence, cleanup, scale, and optional
  new capability.

## Active plans

- **26.21 stabilization:** green unit gate, refreshed verification evidence,
  CI authority decision, metadata parity, rescan matrix, and read/write
  measurements. See [`docs/ROADMAP.md`](docs/ROADMAP.md#milestone-2621-stabilize-and-close-evidence-gaps).
- **27.0 format cut:** one JSON baseline, one SQLite baseline, removal of
  legacy migrations and deprecated entry points. See
  [`docs/ROADMAP.md`](docs/ROADMAP.md#milestone-270-one-persisted-format-baseline).
- **Refactoring:** extract adapter tests, split `SqliteCatalogBackend`, split
  the operation runner, decompose the CLI, and split the remaining repository
  pipelines. See [`docs/REFACTORING-PLAN.md`](docs/REFACTORING-PLAN.md).

## Consistency audit (2026-12-13)

| Finding | Evidence | Action |
| --- | --- | --- |
| Unit baseline was stale | `testing.md` said 274 tests / 89.3 %; TODO said 287 / 90.5 % | Recorded 288 tests, 287 pass, 1 fail, 90.20 % |
| Coverage gate undocumented | `scripts/test.sh` enforces 85.00 % | Added to the testing baseline |
| One test is environment-dependent | MediaInfo duration differs from the hardcoded value | Fix in 26.21.1 |
| TODO lagged releases | 26.19.0 and 26.20.0 are released but TODO stopped at 26.18.0 | Rebased TODO on 26.20.0 |
| Parity stamp was stale | `OPERATION-PARITY.md` names 26.18.0 and 280 tests | Refresh stamp and checklist in 26.21.2 |
| GitHub CI is disabled | `gh workflow list` reports `disabled_manually` | Decide authority in 26.21.3 |
| Testing guide overstates GitHub CI | It says GitHub Actions runs jobs | Align with the CI decision |
| Architecture still describes WP-13 as in progress | `ARCHITECTURE.md` says the interface is being introduced | Updated to the implemented state |
| README source map omitted the SQLite adapter | `sqlitecatalogbackend.d` was not listed | Added the current adapter and support modules |
| Review 2026-11-22 is partly obsolete | F-02 partly open; F-03, F-04, F-07, F-08, F-09, F-10 fixed | Remaining items are carried into the roadmap |

The review findings that remain open are F-01 (persistence entry-point
overlap), F-02 (remaining large modules), F-05 (manual parity evidence),
F-06 (CI authority), F-11 (concurrency measurement), and F-12 (documentation
check). F-02 is handled by the refactoring plan; F-01, F-05, F-06, F-11, and
F-12 are handled by the 26.21 and 28 milestones.

## Near-term checklist (26.21)

- [ ] Fix the MediaInfo duration assertion and restore a green unit gate.
- [ ] Re-run the full gate and record the unit count, coverage, CLI result,
      lint result, and Ddoc result.
- [ ] Add JSON/SQLite metadata parity checks for the synthetic corpus.
- [ ] Add the rescan matrix: shallow, deep, limit, resume, archive-only.
- [ ] Refresh the `OPERATION-PARITY.md` stamp and execute or explicitly
      except the manual GUI checklist.
- [ ] Decide whether GitHub Actions is re-enabled or GitLab is documented as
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
