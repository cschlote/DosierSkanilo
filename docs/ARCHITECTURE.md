# Architecture and Data Model

This document describes the current `DosierSkanilo` architecture, the
storage-neutral catalog API, and the blob-centric data model. It separates the
implemented catalog contract from compatibility facades and remaining
follow-up work.

## 1. High-Level Workflow

```mermaid
flowchart TD
    CLI[CLI HMI] --> O[Shared operation API]
    GTK[GTK HMI] --> O
    O --> F{Current target dispatch}
    F -->|JSON| J[JSON operation service]
    F -->|SQLite| R[Repository API]
    J --> JM[NamedBinaryBlob catalog in memory]
    R --> S[Normalized SQLite tables]
    JM --> W[JSON serialization / backup]
    S --> W
    O -. storage-neutral catalog interface .-> C[CatalogBackend]
    C -.-> J
    C -.-> R
```

## 1.1 Current API Boundary

The domain vocabulary is content-centric: one `NamedBinaryBlob` describes one
binary payload; one or more `FileSpec` values identify filesystem paths that
refer to that payload. `CheckSums`, `MediaInfoSig`, `ArchiveSpec`, and
`TorrentInfo` are metadata attached to that payload.

 The implemented storage APIs now share one polymorphic catalog interface, but
 the older `Repository` facade still remains as the SQLite compatibility layer:

- `CatalogBackend` in `catalogbackend.d` is the storage-neutral read/query
  contract. `JsonCatalogBackend` and `SqliteCatalogBackend` implement it. The
  backend instance exposes `close()` as lifecycle cleanup, while
  `CatalogBackendFactory` stays the creation boundary for target selection.
- `Repository` in `repository/repository.d` remains the concrete SQLite
  compatibility API. Its members are grouped into mixin templates in
  `repository/lifecycle.d`, `jsontransfer.d`, `queries.d`, `passwords.d`, and
  `operations.d`, so the public class API stays unchanged. Mixins are used
  instead of free functions because they keep virtual and override semantics on
  the class. `d2sqlite3` remains internal.
- JSON persistence is implemented by the wrapper serializer in
  `model/catalogjson.d` and JSON services in `service/`. The blob type and
  catalog wrapper live in `model/namedbinaryblob.d`, which re-exports the
  model modules for source compatibility.
  `runOperation()` selects the JSON or repository executor from an explicit
  `OperationTarget`; it remains the operation facade rather than the query/read
  backend itself.
- The GUI's `CatalogDirectorySource` adapts `CatalogBackend` directory/file
  queries for both JSON and repository tabs. It is GUI-owned, while the
  `CatalogBackend` contract remains the backend public API.

Long-running operations should use the same backend selection rather than
branching in each HMI. The implemented contract and its adapter semantics are
documented in [CATALOG-DOMAIN.md](CATALOG-DOMAIN.md); the interface itself
lives in `source/dosierskanilo/catalogbackend.d` and the SQLite adapter in
`source/dosierskanilo/sqlitecatalogbackend.d`.

### Persistence models

Two persistence models share the same catalog object model and operation
executors:

- **In-memory document (JSON).** Opening a catalog loads it into memory.
  Operations modify that document buffer, and an explicit store step writes it
  back. A document is *modified* while its buffer differs from the last loaded
  or saved state. Closing, reloading, or quitting a modified document offers
  save/discard/cancel. Saving uses the streaming/recovery writer and checks a
  load-time file fingerprint so external edits are not overwritten silently.
- **Transactional store (SQLite).** Operations execute and commit directly in
  the database. There is no persistent document buffer and therefore no
  modified marker; a marker would only be meaningful if long-lived user
  transactions are introduced later, in which case it reports an open
  transaction rather than unsaved data.

`CatalogBackend.capabilities()` reports which model applies, and both models
are driven through the same polymorphic operation executors.
`runOperation()` stays a batch facade: for JSON it is load, apply, and store;
for SQLite it applies transactional changes and returns.

JSON backends expose `CatalogDocument` with `applyScan`, `applyAnalysis`,
`save`, `discard`, `modified`, and a load fingerprint; SQLite backends reject
`document()` and remain transactional. The GUI uses the document session for
JSON tabs with explicit save semantics, while the CLI keeps batch behavior and
the same operation executors.

### Product responsibilities

- **Catalog/domain layer:** index filesystem references, identify content by
  complete digests, attach metadata, find duplicates, and return filtered logical
  subsets without depending on either HMI.
- **Storage layer:** keep JSON compatibility and SQLite repository state behind
  adapters. SQLite is the current scale-oriented working store; JSON is a
  supported standalone catalog and interchange format.
- **CLI HMI:** expose useful scriptable commands, stable plain/JSON output, and
  clear stdout/stderr/exit behavior. It must not contain an independent scan or
  analysis algorithm. The CLI now routes scan, analysis, metadata, info, list,
  duplicates, import, and export through the polymorphic backend facade, using
  `Repository` only to open or initialize a SQLite source when that source is
  selected.
- **GTK HMI:** browse the same logical catalog, visualize and preview files,
  navigate virtual archive members, and invoke the same operations. It must not
  query SQLite or mutate serialized records directly.

### Implemented class responsibilities

- `NamedBinaryBlob`: JSON-compatible record for a payload,
  checksum/metadata, and one or more `FileSpec`s. JSON v5 uses it for
  archive-member content records too.
- `FileSpec`: physical filesystem or canonical virtual archive path and its
  observed timestamp. Typed locators remain the operation identity.
- `ArchiveSpec`: legacy JSON v0-v4 archive member metadata, including
  recursive v4 `nestedEntries`. Read/import compatibility only; v5 stores
  scraped members as normal blobs.
- `TorrentInfo` / `TorrentFileEntry`: torrent-level facts and torrent member
  paths. Torrent members are also nested metadata, not ordinary catalog
  references.
- `Repository`: concrete SQLite lifecycle, query, transfer, and synchronous
  convenience API. SQLite-backed concrete class; still needed for compatibility
  and source initialization, but backend-facing CLI paths now use the shared
  `CatalogBackend` facade.
- `RepositoryDirectory` / `RepositoryFile` / page DTOs: typed bounded SQLite
  read results. Stable cursor IDs are repository identities; GUI JSON
  projections are separately built.
- `OperationTarget` / operation requests: explicit storage mode and
  scan/metadata/analyze options. `runOperation()` currently dispatches to
  storage-specific services.
- `CatalogBackendFactory` / `CatalogBackend`: explicit backend creation and
  storage-neutral instance lifecycle. The factory selects the implementation,
  the instance serves query and operation methods, and `close()` ends the
  backend session.
- GUI `CatalogDirectorySource`: backend-neutral tree-query adapter used by GTK.
  Defined in the GUI repository, not the backend public catalog API.

### Desired content/reference model

The content/reference model separates content identity from where content is addressable:

```text
Catalog -> ContentBlob (size, digest set, extracted metadata)
        -> ContentReference (filesystem source or archive-entry source)
```

Several references can point to one content blob. A filesystem reference carries
the physical path and observed timestamp. An archive reference carries a
container reference plus a structured entry locator; it must not be represented
by concatenating an archive filename and an inner path into an ordinary
filesystem string. The displayed virtual path is a presentation of that locator,
not its identity. Nested archives can extend the locator with a parent-entry
chain.

Duplicate-name occurrences are encoded in virtual paths with `!~N`; literal
exclamation marks are escaped as `!!`. Complete fingerprints may deduplicate
content, but each occurrence keeps a distinct virtual reference. Cache keys use
content identity when known and otherwise the structured container/entry chain.

`dosierarkivo.FileArchive` returns typed entry descriptors and extracts entries
to a destination path. ZIP and TAR can select exact duplicate occurrences when
their runtime tools support it; RAR and 7z cannot, so those occurrences remain
without deep fingerprints. Deep scans bulk-extract one archive through
`extractAllTo()` into a bounded staging session and hash members directly from
that tree. Archives larger than the staging budget use named-subset chunk
extraction, so one tool invocation covers up to 512 members at a time. The
shared bounded member cache remains the per-member fallback and the only path
used by scraping, MediaInfo, and preview. Cache and staging paths
are never persisted as source references. Listing remains lazy and
selected-entry extraction remains on demand.

## Layer Order for API Refinement

The intended dependency order is:

1. **Domain values:** content identity, checksums, metadata state, physical and
   virtual references, and stable IDs independent of JSON, SQLite, or GTK.
2. **Storage adapters:** `JsonCatalogBackend` and `SqliteCatalogBackend` implement
   the same transaction, import/export, cursor, and query contracts. SQLite is
   the only implemented SQL engine; an interface does not imply another SQL
   engine is already supported.
3. **Catalog API:** a factory opens a backend from an explicit target and
   returns source-neutral query projections and operation services.
4. **Operation API:** scan, metadata, analysis, archive indexing, progress,
   cancellation, pause/resume, and committed-change results operate on the
   catalog contract, not storage-specific types.
5. **HMI adapters:** CLI formatting/options and GTK dialogs/views map to those
   public values; neither frontend owns persistence or duplicate/archive logic.

WP-13 in the implementation plan was the bottom-up migration sequence and is
complete. The current `Repository` and JSON APIs remain supported as
compatibility facades; new backend work targets the `CatalogBackend`
implementations and the shared operation API. Structural cleanup and remaining
large-module splits are tracked in [REFACTORING-PLAN.md](REFACTORING-PLAN.md);
forward-looking behavior work is tracked in [ROADMAP.md](ROADMAP.md).

## 2. Core Domain Model (UML)

```mermaid
classDiagram
    class NamedBinaryBlob {
      +size_t fileSize
      +CheckSums checkSums
      +FileSpec[] fileSpecs
      +string fileType
      +MediaInfoSig mediaInfoSig
      +ArchiveSpec[] archiveSpecs
      +TorrentInfo torrentInfo
      +bool hasFileName(string)
      +FileSpec getFileSpec(string)
      +FileSpec addFileSpec(string,string)
      +FileSpec deleteFileSpec(string)
    }

    class FileSpec {
      +string fileName
      +string timeLastModified
      +bool exists()
    }

    class CheckSums {
      +string md5sum_b64
      +string sha1sum_b64
      +string xxh64sum_b64
      +bool hasDigests()
    }

    class ArchiveSpec {
      +string fileName
      +size_t fileSize
      +string timeLastModified
      +CheckSums checkSums
    }

    class TorrentInfo {
      +string name
      +string magnetURI
      +ulong totalSize
      +bool isMultiFile
      +string infoHashHex
      +TorrentFileEntry[] files
    }

    class MediaInfoSig {
      +MediaInfoImage[] imageStreams
      +MediaInfoVideo[] videoStreams
      +MediaInfoAudio[] audioStreams
      +MediaInfoText[] textStreams
      +bool empty()
    }

    NamedBinaryBlob --> "1..*" FileSpec : references
    NamedBinaryBlob --> "1" CheckSums : has
    NamedBinaryBlob --> "0..*" ArchiveSpec : contains
    NamedBinaryBlob --> "0..1" TorrentInfo : contains
    NamedBinaryBlob --> "0..1" MediaInfoSig : contains
    ArchiveSpec --> "1" CheckSums : has
```

## 3. Job Execution Model

`runScannerJobs()` in `source/dosierskanilo/service/scanning.d` (deprecated,
removed in 27.0.0) supports:

- Single-thread mode
- Multi-thread mode via `std.parallelism.TaskPool`

Each blob can queue independent jobs:

- `updateDigests`
- `updateFileType`
- `updateMediaInfo`
- `updateArchives`
- `updateTorrentInfo`

The legacy JSON `runScannerJobs()` function retains its CLI-oriented options
shape. Current CLI and GTK operations use `runOperation()`, which executes
controlled SQLite scan/metadata/analysis and explicit JSON scan/analyze requests.
Synchronous `Repository.scan()`, `updateMetadata()`, and `analyze()` are
convenience wrappers over the controlled services.

### Write operation phases

The CLI and GUI expose the same three write operations, and each one works on a
different layer:

- `scan` walks the selected filesystem root and records file references and
  blobs with path, size, and modification time. References whose file is gone
  are marked as missing and only removed when `dropMissing` is set. Content jobs
  run only for extractors that the request selects, so a scan request can
  include a metadata phase.
- `metadata` does not scan directories. It runs the selected content jobs for
  cataloged blobs and skips values that already exist. MediaInfo results from
  an older library version are refreshed selectively and resume at blob
  granularity after cancellation; `rescanMediaInfo` forces MediaInfo and
  archive indexes again; `filePath` restricts the run to one repository file.
- `analyze` reads only the catalog. It merges blobs with equal size and complete
  checksums (enabled by default) and removes missing references only with
  `dropMissing`. Requested metadata jobs run before the analysis.

Direct JSON has no standalone metadata operation; metadata options on JSON scan
or analyze run as a phase of that operation.

WP-09.1 and WP-09.1b define frontend-neutral request, progress, cancellation,
and cooperative pause/resume contracts. Controlled SQLite/JSON executors,
cross-process target leases, and initial CLI/GTK adapters are implemented. A
paused operation holds no active SQLite transaction or statement; it retains
the per-target write lease until it resumes or is cancelled. Parity evidence is
recorded in [OPERATION-PARITY.md](OPERATION-PARITY.md); new interactive dialog
cases remain tracked in the backend plan.

Scheduling policy details:

- Most jobs are queued only when target metadata is missing.
- Media rescan semantics are consistent across execution modes:
  - `--media-info --rescan-media-info` forces refresh in single-thread and
    multi-thread mode

## 4. Duplicate Detection Strategy

Duplicates are identified by complete checksums grouped by payload size and SHA1.
The legacy JSON helper and the controlled JSON executor share the same merge
helpers; the SQLite adapter performs the equivalent work relationally.

1. Filter to blobs with complete digests.
2. Group by `fileSize`.
3. Within each size group, group by SHA1.
4. Merge equal blobs (`mergeDataClassObjects`) by combining file specs.
5. Remove only records invalidated by a successful merge. Remove missing source
   references only when the request explicitly enables `dropMissing`.

Repository analysis enables duplicate merging by default. JSON analysis always
merges, while JSON scan merges only with `--merge-duplicates`.

This keeps the model content-oriented while preserving all known file names.

## 5. Serialization and Migration

The current interchange format is JSON using `NamedBinaryBlobCatalog`. The
current writer emits the version-5 wrapper, which contains:

- `dataVersion`
- `dataArray`
- optional `mediaInfoVersion`
- optional `fileUtilityVersion`

The complete field inventory, legacy formats and output compatibility rules
are documented in [JSON-FORMAT.md](JSON-FORMAT.md).

On load, legacy fields are migrated in `fixupDataClassArrayIn()`. On save,
outbound normalization happens in `fixupDataClassArrayOutV5()`. Every record is
written with `fileSpecs`, including a single reference; the legacy single-path
fields (`fileName` and `timeLastModified`) are input-only and are cleared before
serialization.

Relevant code:

- `deserializeDataClassJsonString`
- `deserializeDataClassJsonFile`
- `serializeDataClassWrapperFile`

The normalized SQLite repository is described in
[DATABASE.md](DATABASE.md). JSON remains the import/export boundary rather than
the query store for large repositories.

### Shared Read API

JSON and SQLite are implementations behind one read-only `CatalogBackend` API.
The common API returns directory/file projection DTOs and accepts the same
filter and sort state. It exposes an internal cursor with `nextCursor` and
`hasMore`, but consumers see one logical result sequence rather than
storage-specific pages. Stable identifiers support `next` and `previous`
navigation within the active filtered/sorted sequence.

JSON keeps its complete index in memory. SQLite uses bounded keyset or cursor
queries so large repositories do not materialize their complete catalog.

The implementation sequence is tracked in
[SQLITE-IMPLEMENTATION-PLAN.md](SQLITE-IMPLEMENTATION-PLAN.md).

## 6. Archive Handling

`source/dosierarkivo/archive.d` provides:

- Factory `fileArchive()` to pick implementation by extension
- Backends: `zip`, `tar`, `rar`, `7z`
- `getEntries()` for names and `getEntryDescriptors()` for normalized
  descriptors with shallow size/timestamp metadata
- `extractEntry()` for on-demand member extraction
- `extractAllTo()` for one-shot bulk extraction in deep scans

Shallow descriptors use the archive tool's names-only listing plus a verbose
listing for size and timestamp columns. ZIP and TAR fall back to names-only
descriptors when the two listings cannot be paired. RAR and 7z expose duplicate
names but cannot select a specific duplicate occurrence for deep extraction.
Deep scans use the shared, budgeted staging session in
`dosierskanilo/archivebulk.d`; duplicate, symlink, and missing members fall back
to the per-member cache. See [`ARCHIVE-SUPPORT.md`](ARCHIVE-SUPPORT.md) for the
format and tool matrix.

`FileArchive` returns typed entry descriptors and can extract members to a
destination directory. Deep `updateArchives()` recursively indexes nested
archives. JSON v5 and current SQLite schema v6 represent safe members as ordinary
virtual file references linked to normal content blobs. ZIP and TAR adapters can
select precise duplicate occurrences when their tools support it; RAR and 7z
leave duplicate entries without deep fingerprints.

The backend deep scraper uses a shared leased extraction cache for checksums,
file type, MediaInfo, and nested indexing. GTK archive previews use the same
cache through the catalog backend. The canonical spelling
uses `!/` for container transitions, `!!` for a literal exclamation mark, and
`!~N` for duplicate occurrences; structured locators remain the identity. Cache
paths are scratch inputs only, never durable file references; cache cleanup waits
until active leases are released.

## 7. Torrent Handling

`source/dosierskanilo/metadata/torrentinfo.d` includes:

- Internal bencode parser
- SHA1 info-hash computation over bencoded `info` dictionary
- Magnet URI creation
- Single-file and multi-file torrent support

Output is stored in `TorrentInfo` per blob.

## 8. Module Dependencies

```mermaid
flowchart LR
  cli --> operationrunner
  gtk --> operationrunner
  operationrunner --> operations
  operationrunner --> repository
  operationrunner --> jsonoperations
  repository --> schema
  repository --> transfer
  repository --> scanner
  repository --> metadata
  repository --> analysis
  jsonoperations --> namedbinaryblob
  jsonoperations --> storageio
  namedbinaryblob --> digests
  namedbinaryblob --> fileutilsig
  namedbinaryblob --> mediainfosig
  namedbinaryblob --> torrentinfo
  namedbinaryblob --> dosierarkivo
```

The `CatalogBackend` interface sits between `operationrunner` and the
storage-specific `repository` / JSON implementations. It does not expose SQLite
types or JSON serializer types.

## 9. Practical Implications

- The scanner can represent renamed or duplicated files cleanly via `fileSpecs`.
- Metadata extraction is modular and can be expanded with additional tools.
- Archive and torrent support allows deeper content intelligence than plain file
  tree scans.
- JSON persistence plus fixups protects compatibility across schema evolution.
- SQLite is the normalized current-state store for repository-scale scans and
  GUI queries; direct JSON is an explicit standalone mode and interchange path.
