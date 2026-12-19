# Roadmap: Features and Optimizations

Status: living plan. Last reviewed on 2026-12-17 against `testing` at
`fec26dd` (`26.21.0`). Refactoring work is tracked separately in
[REFACTORING-PLAN.md](REFACTORING-PLAN.md). This document replaces the open
feature and optimization lists that used to live in `TODO.md`.

## Planning rules

- Keep the 26.x line backward-compatible. Major 27 is the next deliberate
  format break.
- Optimize only after a measurement or a reproduced regression. Record the
  baseline and acceptance numbers in `docs/BENCHMARKS.md`.
- Keep the storage boundary explicit: SQLite is local-only, JSON is an
  explicit interchange/standalone mode, and no command silently switches
  modes.
- The backend is authoritative for domain behavior. CLI and GUI map requests
  and presentation; they do not get their own scan, metadata, or analysis
  logic.
- A release still needs the full local gate and the checklist in
  `docs/RELEASE-CHECKLIST.md`.

## Milestone 26.21: Stabilize and close evidence gaps

Purpose: make the verification story match the released code before adding
new format or query work.

### 26.21.1 Restore a green unit gate (done)

Completed on 2026-12-16. The 2026-12-13 audit found one environment-dependent
failure: `getMediaTypeSignature` expected the audio duration `38 s 217 ms`,
while MediaInfo 26.10 reports `38 s 160 ms` for the checked-in VBR MP3.

The test now reads `getMediaInfoVersion()` and hard-compares the exact
expected value for the installed library: `38 s 160 ms` for MediaInfo 26.10
and newer, `38 s 217 ms` for older versions. A future behavior change should
still fail the test and require a deliberate update. The full gate passed with
288 tests, 90.58 % coverage, and passing CLI integration checks.

### 26.21.2 Finish the operation parity evidence (done)

Completed on 2026-12-17. The verification stamp now records the 26.21.0
release candidate, backend and GUI test results, and the explicit dated
exception for the manual visual GUI checklist.

Actions:

- Refresh the verification stamp for 26.20.0 and the audited commit.
- Add backend metadata parity evidence: checksums, file types, and media
  info counts for the synthetic corpus in JSON and SQLite. The existing
  operation parity test in `operationrunner.d` already compares these counters;
  document them explicitly and keep them covered.
- Add a rescan matrix test: shallow scan, deep scan, `--archive-limit`,
  resume after cancellation, and archive-only rescan. Archive-only rescan tests
  now cover `--only`, `--archive-limit`, shallow/deep rebuilds, and the JSON
  path; existing archive tests cover cancellation/resume.
- Run the manual GUI checklist before the next tag, or record an explicit,
  dated exception in the checklist.

Acceptance: the parity document states what was verified, when, against which
backend version, and what remains an explicit exception.

### 26.21.3 Decide the authoritative CI pipeline (done)

Completed on 2026-12-17: GitLab is the authoritative pipeline; GitHub Actions
is disabled manually and documented as inactive in the testing guide. The
older-compiler build failure was fixed in `6377c08` and verified by Debian 13
and Ubuntu 24.04 CI jobs; Alpine was also verified locally. Remaining red
pipeline jobs at that time were GitLab HTTP 429 source-fetch rate limits, not
code failures.

Actions:

- Either re-enable the GitHub workflows, or document GitLab as the only
  authoritative pipeline and mark the GitHub files as intentionally disabled.
- Keep the test and lint commands identical in both pipelines.
- Make the documentation and CI state agree before the next release.

### 26.21.4 Close the remaining review evidence gaps

- [x] Add a concurrent SQLite reader/writer benchmark and a regression test
  (review 2026-11-22, F-11). Cover a long read during a metadata write and a
  write while GUI-style pages are read. See
  [BENCHMARKS.md](BENCHMARKS.md#concurrent-sqlite-reads-and-writes).
- [x] Measure one-row MediaInfo/archive/torrent detail loading; the 250-row
  unfiltered and path-filtered page paths are covered by the concurrency
  benchmark.
- [x] Add a documentation check that fails on missing module headers or broken
  internal documentation links (F-12).
- [x] State `info` root discovery explicitly in README if the current sentence
  is still easy to miss (F-10).

## Milestone 26.22: MediaInfo extractor-version migration

Status: complete. SQLite per-blob migration is implemented; JSON v5 keeps the
catalog-level version, reports stale status, and requires an explicit
`--rescan-media-info` because it cannot skip already-migrated records after a
partial save. Per-blob JSON extractor versions are deferred to a later JSON
format version.

Purpose: refresh stored MediaInfo data selectively when the installed
MediaInfo library changes, without forcing a full manual `--rescan-media-info`
run over an entire repository.

Current foundation:

- `getMediaInfoVersion()` returns the runtime library version.
- JSON v5 stores one catalog-level `mediaInfoVersion` and refreshes it on
  every catalog write.
- SQLite stores `repository.media_info_version` (currently written on JSON
  import only), and the schema already has `media_signatures.extractor_version`
  and `metadata_status.extractor_version`.
- MediaInfo writes currently leave both per-blob version columns empty, and
  `metadataCompleted()` checks only the state. Archive indexes already compare
  their extractor version in `archiveIndexCurrent()`.

Design:

- Record the current extractor version for every media-info result, including
  empty results, in `metadata_status.extractor_version` and
  `media_signatures.extractor_version`. No schema bump is required.
- Treat a blob as stale when its stored version differs from the runtime
  version or is missing. A `metadata --media-info` run selects missing and
  stale blobs; `--rescan-media-info` still forces every selected blob.
- Keep per-blob commits as the resume mechanism. A cancelled run leaves
  completed blobs stamped with the new version; the next run automatically
  selects only the remaining stale blobs. No explicit cursor is needed. Pause
  and resume reuse the existing controlled operation checkpoints.
- Update `repository.media_info_version` only when a run completes with all
  selected blobs current; keep per-blob status authoritative when a run is
  interrupted.
- Preserve the version columns when duplicate analysis merges blobs.
- On JSON import, seed `media_signatures.extractor_version` and the matching
  `metadata_status` state from the wrapper `mediaInfoVersion` when present. A
  missing version is stale.
- JSON v5 has no per-blob version, so a catalog-level mismatch cannot prove
  which records were already migrated after a partial save. Either keep JSON
  migration explicit and non-resumable until JSON v6 adds a per-blob extractor
  version, or design a sidecar progress journal. Do not claim resumability for
  JSON without that evidence.
- Report in `status` whether all media signatures match the runtime version or
  how many are stale; keep the existing version line readable.

Acceptance:

- A repository stamped with an older version re-reads only stale blobs on
  `metadata --media-info`, keeps matching blobs untouched, and updates the
  version columns for completed and empty results.
- Cancelling or pausing between blob batches and running again finishes the
  remaining stale blobs without re-reading completed ones.
- JSON and SQLite import/export tests cover the stored version and the
  migration selection; archive-member media results follow a documented rule.

## Milestone 27.0: One persisted format baseline

Purpose: remove the compatibility surface that only exists for JSON v0-v4
and SQLite schemas 1-5. This is the planned breaking release.

Work items:

- Freeze JSON v5 and a new SQLite baseline (v6 plus the deferred `is_virtual`
  storage change, expected v7).
- Make `is_virtual` materialized/`STORED`, index it for physical/virtual
  filtering, and fold the one-time schema bump into the new baseline.
- Remove JSON readers, writers, and normalization for legacy root arrays and
  versions 0-4. Reject those inputs with a clear rescan/recreate message.
- Remove SQLite schema migrations 1-5. New repositories start at the 27
  baseline; older repositories are rejected with an actionable error.
- Remove `service/scanning.d`, the deprecated
  `deserializeDataClassJsonFile` overload, compatibility DTOs, fixup
  helpers, and legacy archive-spec conversion.
- Keep the current v5 export/import path and the `backup`/`restore` commands.
  Backup remains the safety net for the migration.
- Reduce JSON and SQLite migration tests to the new baseline and add explicit
  rejection tests for every removed input version.
- Update README, ARCHITECTURE, DATABASE, JSON-FORMAT, CATALOG-DOMAIN, the
  testing guide, and the release notes for the hard cut.

Acceptance: a fresh large repository completes scan, metadata, analysis,
v5 export/import, backup, and restore; every old input fails with a clear
message; documentation no longer implies that old formats are readable.

## Milestone 27.x: Scale and performance

These items are optimizations, not format breaks. Each needs a measured
baseline before implementation.

### JSON large-catalog path

Direct JSON tabs keep the complete catalog and index in memory. A 95,001-row
fixture costs about 700 MB RSS and several seconds in the GUI. Decide between:

- a streaming reader/index that bounds memory for large catalogs, or
- an explicit size guard that recommends a repository import before opening
  a large JSON file.

Acceptance: opening a 100,000-record JSON catalog either stays under a
documented memory budget or fails with a clear, actionable guard. Add a
benchmark to `docs/BENCHMARKS.md`.

### Bounded archive-member pagination

The first archive-member page still builds the full member order for the
queried directory. Memory is proportional to the member count. Replace that
with a bounded cursor/index path or an external sort.

Acceptance: a synthetic 1,000,000-member archive lists the first page and the
next page with memory proportional to the page, not the member count.

### SQLite detail and concurrency costs

- Measure one-row media/archive/torrent detail loading.
- Re-check page statement counts after the backend refactor.
- Add a long-read versus writer measurement under WAL.
- Tune only when a profile shows a real bottleneck; keep the write lease and
  transaction boundaries unchanged.

### Multi-worker progress blocks

Evaluate the TTY-only, bitbake-style progress block already described in the
historical TODO: one stable line per active metadata or archive worker, with
phase, counts, current path, rate, and pause/cancel state. Keep redirected
output and `--verbose` on the existing newline-record format.

Acceptance: `metadata --scan-archives --scan-archives --threads 4` shows one
stable line per worker on a TTY; pseudo-TTY tests cover redraw, resize, and
cancellation; non-TTY output is unchanged.

## Milestone 28: Candidate capabilities

These are candidates, not commitments. Each needs a short design note and a
user-facing acceptance case before implementation.

### Content search

Add a storage-neutral text query to `CatalogFilter` or a sibling query type
for names, torrent paths, archive member names, and digest prefixes. Keep it
adapter-neutral: SQLite uses indexed/keyset queries, JSON uses its in-memory
index. Expose it through `list` and the GUI filter bar.

Value: the current filters cover path, size, media presence, and exact SHA-1,
but not ordinary content lookup. Risk: query semantics can diverge between
adapters, so parity tests are mandatory.

### `verify` command

Add a read-only verification operation that re-checks reference existence,
size, modification time, and selected digests, then reports drift without
mutating the catalog. A later `--repair` mode could feed the normal scan and
metadata paths.

Value: operators can detect silent media corruption without rebuilding the
catalog. Risk: large checksum passes need the existing cancellation and
progress contract.

### Torrent manifest linking

The domain model deliberately keeps torrent manifest entries separate from
filesystem references. Add an explicit matching operation that links matching
torrent entries to catalog references, reports ambiguous matches, and never
infers identity from names during scan.

Value: turns torrent metadata into a usable cross-reference without weakening
the content-identity rules.

### JSON v6 torrent round-trip

The v5 writer emits only `name`, `magnetURI`, and `totalSize`. Design a later
JSON version that also round-trips `isMultiFile`, `files`, `infoHashHex`,
`announce`, `pieceLength`, and `piecesCount`. Do not extend v5 silently.

### Archive preview prefetch

Reuse the shared member cache for optional preview prefetch of adjacent
members. The cache lease API already exists; the design must keep preview
latency from competing with scan work.

### Distribution smoke checks

Add repeatable smoke checks for Debian/Ubuntu/Alpine, Arch, Fedora, and
Flatpak packages to the release evidence. The current package builds are
manual.

## Prioritization

| Priority | Item | Milestone | Effort | Risk |
| --- | --- | --- | --- | --- |
| P0 | Green unit gate and refreshed baseline | 26.21.1 | S | Low |
| P0 | Parity stamp and metadata parity test | 26.21.2 | M | Low |
| P0 | CI authority decision | 26.21.3 | S | Low |
| P1 | Legacy format cut | 27.0 | L | High |
| P1 | MediaInfo extractor-version migration | 26.22 | M | Medium |
| P1 | JSON memory guard or streaming index | 27.x | M-L | Medium |
| P1 | Bounded archive-member pages | 27.x | M | Medium |
| P2 | Concurrent read/write measurement | 26.21.4 | S | Low |
| P2 | Multi-worker progress block | 27.x | M | Medium |
| P2 | Content search | 28 | M | Medium |
| P2 | `verify` command | 28 | M | Low |
| P3 | Torrent linking, JSON v6, prefetch | 28 | M-L | Medium |
| P3 | Distribution smoke checks | 28 | S-M | Low |

## Explicitly out of scope

- SQLite repositories on CIFS/SMB, NFS, FUSE, or other shared filesystems
  until they provide the documented locking, WAL, rename, and sync guarantees.
- A generic SQL backend or a database abstraction beyond the current SQLite
  adapter.
- Scan history in the current-state repository.
- GC parameter tuning or manual memory management without profile evidence.
- Silent conversion between JSON and SQLite storage modes.

## Definition of done for a milestone

- The user-visible behavior and acceptance cases are documented.
- Regression tests cover the new behavior and the failure modes.
- `docs/BENCHMARKS.md` records before/after numbers for every optimization.
- `CHANGELOG.md` describes the release-visible result under `Unreleased`.
- `TODO.md` links the active plan and does not present completed work as open.
- The full local gate and the release checklist pass on the target branch.
