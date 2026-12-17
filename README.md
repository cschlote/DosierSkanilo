
# DosierSkanilo

`DosierSkanilo` scans files (optionally recursive), calculates content digests,
extracts media metadata, inspects archive contents, and reads torrent metadata.
The normal working storage is a local `.dosierskanilo` SQLite repository. JSON
remains the complete interchange format for structured import and export.
The CLI exposes SQLite and direct JSON as separate explicit command groups.

The central idea is: one `NamedBinaryBlob` represents one binary payload,
while multiple file names can reference that same payload.

## Feature Overview

- Directory scan with optional recursion and hidden-file handling
- Blob-centric data model (`NamedBinaryBlob`) with multiple `FileSpec` entries
- Checksums: MD5, SHA1, XXH64
- File type detection via `file` utility
- Media stream metadata via MediaInfo
- Archive inspection (`zip`, `tar`, `rar`, `7z`) with per-entry checksums
- Torrent inspection (`.torrent`) with info-hash and magnet URI
- Duplicate detection and merge by size + digest
- JSON storage with migration/fixup for older schema variants
- Local `.dosierskanilo` SQLite repositories with JSON import/export
- Aggregate `status` reports for SQLite repositories and JSON catalogs

## Storage Modes

The CLI has two explicit storage modes. Top-level commands use a normalized
`.dosierskanilo` repository. It stores the current catalog beside the scanned
directory, similar to a `.git` directory, and avoids loading the complete
catalog for every query:

```bash
./build/bin/dosierskanilo init /data/library
./build/bin/dosierskanilo scan /data/library --recursive
./build/bin/dosierskanilo metadata /data/library --checksums --media-info
./build/bin/dosierskanilo list /data/library --video --format=json
```

Use the explicit JSON target when no SQLite repository should be created. JSON
mode reads and writes only the supplied catalog file and uses the selected base
directory for its relative paths:

```bash
./build/bin/dosierskanilo scan /data/library --json library-scan.json \
  --recursive --checksums --media-info

./build/bin/dosierskanilo analyze --json library-scan.json
```

SQLite and JSON are separate explicit storage targets. A JSON command never
discovers or creates `.dosierskanilo`; a SQLite command never silently falls
back to direct JSON storage. JSON remains the structured exchange format for
explicit SQLite import and export:

```bash
./build/bin/dosierskanilo import /data/library library-scan.json --replace
./build/bin/dosierskanilo export /data/library --output library-export.json
```

Both modes share the catalog contract and the same top-level commands; the
storage target is selected explicitly with `--json` for direct JSON work.

## Shared Catalog API

Library consumers such as the GUI or a web UI do not need to know whether a
source is JSON or SQLite. `CatalogBackend` provides typed directory and file
projections, typed filters, stable reference sorting, bounded cursors,
next/previous reference navigation, and separate archive/torrent detail pages.
`CatalogBackendFactory` opens the adapter from an explicit target, and
`CatalogDocument` adds explicit save/discard semantics for JSON documents.

The GUI keeps storage chunks internal and presents one logical filtered
sequence. JSON/SQLite parity coverage includes case-sensitive path filtering in
the directory tree and catalog view, size sorting, forward/backward paging,
archive-member pages, and shared previews. Cross-adapter evidence is recorded
in [docs/OPERATION-PARITY.md](docs/OPERATION-PARITY.md); remaining GUI-only
interaction coverage is tracked in the
[GUI TODO](https://github.com/cschlote/DosierSkanilo-Gui/blob/main/TODO.md).

The GUI exposes shared scan, metadata, and analysis requests from its Tools
menu, with background progress, cooperative cancellation, safe pause/resume, and
explicit SQLite/JSON targets. The CLI uses the same operation requests.

## Build and Test

Build:

```bash
export DC=ldc2
dub build
```

Run tests:

```bash
export DC=ldc2
dub test -b unittest-cov -- -v
```

Build and runtime dependencies for each distribution package are listed in
[`packaging/README.md`](packaging/README.md#dependencies).

Generate API docs:

```bash
./scripts/build-docs.sh
```

Benchmark JSON and SQLite storage paths:

```bash
./scripts/benchmark-storage.sh ./test/json_file_v2.json 3
```

Compiler strategy:

- CI and local helper scripts use `ldc2` as default for `build`, `test`, and `run`.
- `dub` resolves the D compiler from the `DC` environment variable,
  analogous to `CC` in C toolchains.
- If `DC` is unset, the helper scripts initialize it to `ldc2`.
- Override compiler explicitly when needed: `DC=dmd ./scripts/test.sh`.
- The project is tested primarily with `ldc2`; other compilers are best-effort.

## CI and Linting

The GitLab pipeline runs one lint job and three build jobs:

- `lint`: installs lint dependencies only (`ldc2`, `dub`, `hadolint`,
  `shellcheck`, and a Markdown linter)
- `build:debian13`, `build:ubuntu24.04`, `build:alpine`: each installs build and
  runtime dependencies, builds the project, and runs the test suite

Dependency installation is orchestrated by `.gitlab-ci.yml`. Local helper scripts
(`scripts/build.sh`, `scripts/test.sh`, `scripts/lint.sh`) assume required tools
are already present. Documentation generation runs `adrdox` with a single job,
retries it, and falls back to another available D compiler if needed.

Note on tests in Alpine CI: the `FileArchiveRar` unittest requires the
proprietary `rar` writer binary. If `rar` is not available, this specific test
is skipped while the rest of the suite continues.

Run the same stage order locally:

```bash
./scripts/build-all.sh
```

## Runtime Dependencies

- `file` utility
- MediaInfo library (`libmediainfo`)
- Archive tools used by `source/dosierarkivo/archive.d` and the
  format-specific archive modules:
  - `unzip`
  - `tar` plus the decompressor for compressed tar archives (`gzip`,
    `bzip2`, `xz`, `zstd`, `lzip`/`lzma`)
  - `unrar`
  - `7z`

## Scan, Metadata, and Analyze

The three write operations build on each other. Each one answers a different
question and touches a different layer:

| Command | Question | Input | Result |
| --- | --- | --- | --- |
| `scan` | Which files exist where? | Directory tree | File references and blobs with path, size, and modification time |
| `metadata` | What is inside the cataloged files? | Catalog blobs | Checksums, file types, MediaInfo, archive indexes, torrent details |
| `analyze` | Is the catalog consistent? | Catalog only | Merged duplicate blobs and optional missing-file cleanup |

`scan` walks the filesystem. It creates or updates a file reference and a blob
for every regular file. Subdirectories require `--recursive`, hidden entries
require `--pick-hidden`. Files that disappeared are marked as missing but stay
in the catalog; only `--drop-missing` removes them. `scan` does not read file
contents unless metadata extractors are selected, so `scan --recursive --all`
combines the inventory with a metadata run.

`metadata` never walks the directory tree. It processes the blobs that are
already cataloged and fills in the selected extractors: `--checksums` (MD5,
SHA1, XXH64), `--file-types`, `--media-info`, `--scan-archives` (repeat for a
deep scan), and `--scan-torrents`. Existing values are kept; in SQLite
repositories, MediaInfo results from an older library version are refreshed
selectively, while JSON v5 catalogs use a catalog-wide version and need
`--rescan-media-info` for a full refresh. `--rescan-media-info` also forces
MediaInfo and the archive index again. Use
`--rescan-archives` to rebuild only the archive indexes and leave MediaInfo and
other values alone; it requires `--scan-archives` or `--all`. `--only PATH`
restricts a run to one repository file, and `--archive-limit N` stops an
archive-only run after N pending archives. At least one extractor is required.

`analyze` reads only the catalog. It counts references whose file is gone and
deletes them with `--drop-missing`. It merges blobs that share the same size
and complete MD5/SHA1/XXH64 checksums; merging is enabled by default. Without
complete checksums no duplicates are merged. Metadata extractors supplied to
`analyze` run before the cleanup, so `analyze --all` means "extract everything,
then merge duplicates".

A typical repository workflow is:

```bash
./build/bin/dosierskanilo init /data/library
./build/bin/dosierskanilo scan /data/library --recursive --all
./build/bin/dosierskanilo analyze /data/library
```

Rescan one file without touching the rest of the catalog:

```bash
./build/bin/dosierskanilo metadata /data/library --rescan-media-info \
  --media-info --only "films/example.mkv"
```

Direct JSON catalogs support `scan` and `analyze`. They have no standalone
`metadata` command; metadata extractors run as part of those two operations.

## CLI Reference

The supported command forms are:

```text
dosierskanilo init [ROOT] [--force]
dosierskanilo scan [ROOT] [OPTIONS]
dosierskanilo metadata [ROOT] [OPTIONS]
dosierskanilo analyze [ROOT] [OPTIONS]
dosierskanilo info [ROOT]
dosierskanilo status [ROOT] [--format=table|json]
dosierskanilo list [ROOT] [FILTERS]
dosierskanilo duplicates [ROOT]
dosierskanilo import [ROOT] INPUT.json [--replace]
dosierskanilo export [ROOT] --output OUTPUT.json [--path VIRTUAL_PATH]
dosierskanilo backup [ROOT] [--output OUTPUT.sqlite3]
dosierskanilo restore [ROOT] --input INPUT.sqlite3 [--force]
dosierskanilo recover CATALOG.json [--restore-from FILE] [--dry-run]

dosierskanilo scan [ROOT] --json CATALOG.json [--base-dir DIR] [OPTIONS]
dosierskanilo analyze [ROOT] --json CATALOG.json [--base-dir DIR] [OPTIONS]
dosierskanilo status --json CATALOG.json [--base-dir DIR] [--format=table|json]
dosierskanilo list [ROOT] --json CATALOG.json [FILTERS]
dosierskanilo duplicates [ROOT] --json CATALOG.json
```

Common options use kebab-case: `--recursive`, `--checksums`, `--file-types`,
`--media-info`, `--scan-archives`, `--scan-torrents`, `--all`, `--drop-missing`,
`--pick-hidden`, `--threads`, `--archive-limit`, `--only`, `--rescan-media-info`,
`--rescan-archives`,
`--verbose`, `--pretty`,
`--force` (init/restore), `--output` (export/backup), `--input` (restore), and
`--format=table|json` for query and status commands. `--all` enables checksums,
file types, media info, one shallow archive scan, and torrent scanning;
repeating `--scan-archives` still
selects a deep archive scan. On `analyze`, requested metadata runs before the
duplicate and missing-file analysis. Saved JSON catalogs are compact by
default; `--pretty` indents them for human reading. Archive scans and metadata
extraction accept
`--archive-cache-dir` and `--archive-cache-size` (MiB) to control the temporary
member cache. The default cache limit adapts to free space (one eighth, with an
8 GiB ceiling). Deep scans also use a separate bulk staging area for whole
archives: `--archive-bulk=auto|always|never`, `--archive-staging-dir`, and
`--archive-staging-size` (MiB). The default staging limit is half of the free
space, capped at 16 GiB. Archives that do not fit are extracted in bounded
chunks; `--archive-chunk-size MiB` selects the target uncompressed chunk size
(adaptive default: one quarter of staging, capped at 4 GiB). Each run uses
owned session directories and removes them on exit.
`init --force` creates a `VACUUM INTO` safety snapshot (including committed WAL
rows) under `.dosierskanilo/backups/` and starts a new empty catalog; stop other
processes using the repository first. `backup` writes a consistent,
integrity-checked SQLite snapshot; without `--output` it uses a timestamped file
below `.dosierskanilo/backups/`. `restore --input FILE --force` stages and
validates the replacement before swapping it in, preserves the previous database
under `backups/`, and restores it if the reopen fails. SQLite repositories must
reside on a local filesystem; the guard follows symlinks and overmounts. Scans
prune unsupported network/FUSE/autofs mounts and never catalog the repository's
own `.dosierskanilo` directory, even with `--pick-hidden`. For catalogs on
network or FUSE mounts, keep SQLite local and `export` the catalog to JSON
locally before copying it to the other machine.
Deep archive scans can be resumed. Completed archives are recorded with a deep
archive index and are skipped on the next run. With `--archive-limit N` an
archive-only metadata run stops after N pending archives:

```bash
dosierskanilo metadata /data/library --scan-archives --scan-archives \
  --archive-limit 50 --threads 4
```

The first Ctrl-C aborts the archive currently being scanned after the member
that is currently in flight. Completed members are saved as a resumable partial
index; the next run continues at the first unprocessed member. Bulk extraction
kills its external archive tool as part of the same cancellation. A second
Ctrl-C terminates immediately without committing the active batch.

`status` reports storage mode, schema or catalog version, timestamps, blob and
reference counts (physical and archive members), directory count, physical
size, missing physical references, metadata coverage for checksums, file types,
media info, archives and torrents, stale MediaInfo count, duplicate groups, and
for SQLite the database, WAL and SHM sizes plus the backup count.
`--format=json` emits one machine-readable object for scripts and the GUI.
Help is `--help`; version is `--version`. Normal commands print
`DosierSkanilo <version>` and a compact one-line `Settings:` summary to stderr at
startup so stdout stays usable for command output and JSON formats. `--verbose`
expands the settings into command, target, storage, scope, metadata, worker,
cache, and flag details; verbose diagnostics go to stderr so JSON output remains
machine-readable. Long-running operations print the operation and
target once, followed by compact phase, count, elapsed-time, and path updates.
On a terminal the progress line is rewritten in place and colored; redirected
output emits timestamped records every few seconds, and a heartbeat marks long
gaps without progress callbacks. Each command ends with one
`Elapsed time: ...` line; for `--format=json` queries the line goes to stderr so
stdout stays valid JSON. After the first Ctrl-C the line changes to
`cancelling` and keeps showing the active phase and byte/count progress; the
final message states whether completed batches were committed. A second Ctrl-C
terminates immediately. `--verbose` prints one-second records with rates
and includes the full error trace on failure. `NO_COLOR` and `TERM=dumb` disable
color; `CLICOLOR_FORCE=1` forces it. Query commands include indexed archive
members:
`list` reports canonical `container!/member` paths and a separate display name
without occurrence suffixes. Interrupting a JSON scan with Ctrl-C saves the
records collected so far unless `--dry-run` is active; press Ctrl-C a second time
to terminate immediately.

SQLite commands may discover `ROOT` from the current directory and its parent
directories. JSON commands require an explicit catalog path and never create a
`.dosierskanilo` directory.

## Typical Usage

Initialize and scan a SQLite repository:

```bash
./build/bin/dosierskanilo init /data/library
./build/bin/dosierskanilo scan /data/library --recursive --all
# Replace an existing database but preserve it under .dosierskanilo/backups/
./build/bin/dosierskanilo init /data/library --force
./build/bin/dosierskanilo metadata /data/library --checksums --media-info
./build/bin/dosierskanilo analyze /data/library --all
./build/bin/dosierskanilo backup /data/library
./build/bin/dosierskanilo restore /data/library \
  --input /backup/library.sqlite3 --force
```

Scan and analyze a direct JSON catalog:

```bash
./build/bin/dosierskanilo scan /data/library --json library.json \
  --recursive --checksums --media-info
./build/bin/dosierskanilo analyze --json library.json
```

## Architecture

Detailed architecture and diagrams:

- `docs/ARCHITECTURE.md`
- `docs/CATALOG-DOMAIN.md` - storage-neutral catalog identity and locator model
- `docs/JSON-FORMAT.md` - current JSON import/export format and migrations
- `docs/ARCHIVE-SUPPORT.md` - archive formats, shallow/deep scans, and tools
- `docs/DATABASE.md` - normalized SQLite repository architecture
- `docs/SQLITE-IMPLEMENTATION-PLAN.md` - historical implementation record
- `docs/REFACTORING-PLAN.md` - structural cleanup and module split plan
- `docs/ROADMAP.md` - stabilization, format cut, scale, and feature roadmap
- `docs/OPERATION-API.md` - shared CLI/GTK operation request and control contract
- `docs/OPERATION-PARITY.md` - CLI/GTK operation and adapter parity evidence
- `docs/BENCHMARKS.md` - JSON/SQLite storage baseline measurements
- `docs/RELEASE-CHECKLIST.md` - backend and GUI release procedure
- `docs/development/engineering-workflow.md` - change, verification,
  versioning, and release rules
- `docs/development/testing.md` - internal, integration, and external test layers
- `docs/development/d-language-guide.md` - D style, module structure, and
  Ddoc conventions

## License

DosierSkanilo is licensed under [GPL-3.0-only](LICENSE.md).

## Source Map

- `source/dosierskanilo/catalogbackend.d`: `CatalogBackend`, `CatalogDocument`,
  and `CatalogBackendFactory` interfaces; re-exports the value types
- `source/dosierskanilo/catalogtypes.d`: identities, locators, queries, pages,
  and capability descriptors of the catalog contract
- `source/dosierskanilo/catalogcontracttests.d`: contract unittests and the
  in-memory fake backend
- `source/dosierskanilo/jsoncatalogbackend.d`: `JsonCatalogBackend` class
  (state and constructor), its factory, and shared JSON index types; the
  members are mixed in from the modules below
- `source/dosierskanilo/jsonsession.d`: session, target, operation, and import
  members
- `source/dosierskanilo/jsontree.d`: directory and file query members
- `source/dosierskanilo/jsoncontent.d`: content, archive, torrent, export, and
  member-content members
- `source/dosierskanilo/jsonindex.d`: index construction members
- `source/dosierskanilo/jsoncatalogdocument.d`: explicit save/discard session
  for one JSON catalog document
- `source/dosierskanilo/jsoncatalogbackendtests.d`: JSON adapter unittests
- `source/dosierskanilo/sqlitecatalogbackend.d`: `SqliteCatalogBackend`
  assembly, factories, and SQLite catalog adapter entrypoint
- `source/dosierskanilo/sqlitebackendcore.d`: SQLite backend lifecycle, status,
  identity, and operation members
- `source/dosierskanilo/sqlitebackendqueries.d`: directory, file, content-page,
  filter, cursor, and repository query members
- `source/dosierskanilo/sqlitebackendcontent.d`: content snapshots, references,
  media streams, torrent projections, and archive summaries
- `source/dosierskanilo/sqlitebackendarchive.d`: archive member, extraction,
  password, and locator members
- `source/dosierskanilo/sqlitebackendtransfer.d`: JSON import and subset-export
  members
- `source/dosierskanilo/sqlitecatalogbackendtests.d` and
  `source/dosierskanilo/operationrunnertests.d`: SQLite adapter and operation
  executor unittests
- `source/dosierskanilo_cli/parsertests.d`: parser and progress-output unittests
- `source/dosierskanilo/catalogstatus.d`: aggregate repository and catalog
  status snapshots
- `source/dosierskanilo/archivebulk.d` and
  `source/dosierskanilo/archivebulkpolicy.d`: bulk staging sessions and
  extraction policy
- `source/dosierskanilo/membercontentcache.d` and
  `source/dosierskanilo/memberextraction.d`: leased member cache and
  extraction helpers
- `source/dosierskanilo/diskspace.d`: free-space and staging budget probes
- `source/dosierskanilo/options.d`, `source/dosierskanilo/progress.d`, and
  `source/dosierskanilo/logging.d`: shared option, progress, and logging
  values
- `source/dosierskanilo/testdata.d`: deterministic synthetic catalog corpus
- `source/dosierskanilo_cli/main.d`: main workflow, scanner orchestration, analysis
- `source/dosierskanilo_cli/parser.d`: CLI parsing and help text; re-exports
  progress output helpers
- `source/dosierskanilo_cli/progressoutput.d`: terminal progress formatting and
  rendering
- `source/dosierskanilo_cli/settings.d`: startup settings diagnostics
- `source/dosierskanilo_cli/queryoutput.d`: catalog info, status, list, and
  duplicate output
- `source/dosierskanilo_cli/parsertests.d`: parser and progress-output unittests
- `source/dosierskanilo/service/scanning.d`: deprecated legacy JSON scanner
  entrypoints; removed in 27.0.0 (use the shared scan operation)
- `source/dosierskanilo/service/jsonoperations.d`: controlled JSON scan/analysis
  execution used by the shared operation runner
- `source/dosierskanilo/service/analyze.d`: duplicate/missing-file analysis
- `source/dosierskanilo/service/storageio.d`: JSON storage read/write and backup
- `source/dosierskanilo/operations.d`: frontend-neutral operation requests,
  progress, cancellation/pause control, validation, and results
- `source/dosierskanilo/operationrunner.d`: controlled SQLite/JSON operation
  dispatch and execution
- `source/dosierskanilo/operationlease.d`: per-target writer leases and JSON
  replacement/read coordination
- `source/dosierskanilo/repository/*`: SQLite repository, schema and JSON
  transfer API
- `source/dosierskanilo/repository/repository.d`: `Repository` class and its
  state; members are mixed in from the modules below
- `source/dosierskanilo/repository/lifecycle.d`: create, open, restore, backup,
  status, and close
- `source/dosierskanilo/repository/jsontransfer.d`: JSON import and export
  methods of the class
- `source/dosierskanilo/repository/transfer.d`: canonical JSON-v5 import and
  export implementation
- `source/dosierskanilo/repository/catalogreads.d`: blob, fingerprint, and
  catalog-page loading in bounded batches
- `source/dosierskanilo/repository/referencequeries.d`: directory, file,
  archive-entry, and torrent reads
- `source/dosierskanilo/repository/queries.d`: query methods of the class
- `source/dosierskanilo/repository/passwords.d`: archive password storage
- `source/dosierskanilo/repository/operations.d`: scan, metadata, and analysis
  wrappers
- `source/dosierskanilo/repository/scanner.d`: incremental filesystem scan
- `source/dosierskanilo/repository/metadata.d`: public repository metadata
  extraction entrypoints
- `source/dosierskanilo/repository/metadataselection.d`: blob and archive
  selection queries
- `source/dosierskanilo/repository/metadatawork.d`: per-blob metadata worker
  items, execution, and progress helpers
- `source/dosierskanilo/repository/metadatastore.d`: metadata persistence,
  status queries, blob loading, and parallel batch storage
- `source/dosierskanilo/model/blobarchives.d`: archive member indexing and
  resumable scans
- `source/dosierskanilo/model/blobarchivesupport.d`: archive cache identity,
  failure formatting, and password request helpers
- `source/dosierskanilo/model/blobarchivestests.d`: archive indexing unittests
- `source/dosierskanilo/model/namedbinaryblob.d`: core blob model and
  catalog types; re-exports the modules below for source compatibility
- `source/dosierskanilo/model/catalogjson.d`: JSON serialization, migration to
  v5, and streaming writer
- `source/dosierskanilo/model/blobupdates.d`: digest, file type, MediaInfo, and
  torrent update jobs
- `source/dosierskanilo/model/blobarchives.d`: archive member indexing, shallow
  and deep scans, and password requests
- `source/dosierskanilo/model/blobmerge.d`: duplicate merge and cleanup
- `source/dosierskanilo/metadata/digests.d`: digest calculation
- `source/dosierskanilo/metadata/mediainfosig.d`: MediaInfo mapping
- `source/dosierskanilo/metadata/fileutilsig.d`: file type extraction via `file`
- `source/dosierskanilo/metadata/torrentinfo.d`: torrent parser and metadata extraction
- `source/dosierarkivo/archive.d` and `source/dosierarkivo/*archive.d`: archive
  adapters and extraction logic
