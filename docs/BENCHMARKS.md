# Storage Benchmarks

These measurements are a baseline for the JSON-to-SQLite migration. They are
not a hardware-independent performance claim. Re-run
`scripts/benchmark-storage.sh` on the target machine before making design or
release decisions.

## Method

Synthetic wrapper catalogs were generated with 1,000, 10,000 and 100,000
records. Each record contained a unique relative filename, file size and
modification timestamp. The measurements used `/usr/bin/time` and the CLI
binary built with LDC.

The measured operations were:

- JSON load without writing output
- SQLite import into a new `.dosierskanilo` repository
- Full SQLite-to-JSON export

The SQLite import and full export deliberately exercise the compatibility
boundary. They are not representative of a paginated GUI query.

## Baseline

- 1,000 records: JSON `0.01 s`/`7 MB`; SQLite import `0.03 s`/`9 MB`;
  export `0.03 s`/`16 MB`.
- 10,000 records: JSON `0.14 s`/`25 MB`; SQLite import `0.27 s`/`30 MB`;
  export `0.28 s`/`30 MB`.
- 100,000 records: JSON `1.76 s`/`219 MB`; SQLite import `2.93 s`/`240 MB`;
  export `2.43 s`/`240 MB`.

Full JSON loads and repository exports still materialize the complete domain
model; catalog writes now stream records with memory bounded by one record.
SQLite becomes advantageous for the intended GUI path because repository page
queries apply filters and `LIMIT/OFFSET` before domain objects are created.

## Catalog summary performance

`dosierskanilo info` now asks SQL for the total reference count and aggregate
size instead of walking every reference through the paged API. On a synthetic
SQLite repository with 200,000 physical references the command completed in
about `77 ms` (including process startup and the `Elapsed time` line).

## Reproduction

```bash
./scripts/benchmark-storage.sh ./test/json_file_v2.json 3
```

For large synthetic catalogs, generate wrapper JSON with the required
`dataArray`, `dataVersion`, and file reference fields, then pass its path to
the script. Benchmark files should remain outside the Git repository.

## Repository Page Queries

The catalog page path used to load details and flags per blob. `list` on a
synthetic repository with 30,000 one-line files, `--limit 1000 --format json`,
issued about `4 * N + 2` statements for a page without media or archive data
(`4,002` for 1,000 rows). It now issues 14 statements for the page regardless
of row count; pages with media and torrent rows add only a fixed number of
stream and file queries.

Wall-clock time was unchanged in this measurement: 20 CLI invocations took
`0.73 s` before and `0.74 s` after (`~37 ms` each). Process startup and
in-process SQLite statement dispatch dominate at this size, so the statement
bound matters mainly for embedded/GUI refresh paths and larger metadata rows.
Measure the GUI page refresh on production data before drawing conclusions.

## Repository Open Behavior

`Repository.open()` used to execute `PRAGMA user_version` unconditionally after
migration, which rewrote the database header and updated its mtime on every
open. The version is now written only when it differs. Twenty `info` invocations
against a 100,000-row repository left the database mtime unchanged; a unit test
reopens an initialized repository after a short delay and asserts the same.

Read-only mounts are still unsupported: the repository uses WAL, and SQLite
needs write access to create or recover `-shm`/`-wal`. Opening a read-only copy
fails with `SQLITE_READONLY` (error 8). This is a filesystem-support decision,
not a read-path performance limit.

On the same 100,000-row synthetic repository (checksums only, no media or
archive details), `list --limit 250 --format json` completed in under 10 ms and
`--limit 1000` in about 40 ms per invocation, including process startup.

## Repository Rescan

A repository with 10,000 files in 100 directories was scanned, then rescanned
with no changes. Rescanning used to take about `1.9 s`; it now takes about
`0.2 s` (first scan about `0.39 s`). The temporary missing-reference candidate
table had no index on `relative_path`, so removing each still-present file from
the candidate set scanned the whole table, making the walk quadratic in the
number of present files. The temporary table now declares `relative_path UNIQUE`.
Staging and unchanged-file updates also reuse prepared statements instead of
preparing the same SQL for every file.

The scan also checks the virtual-container set once instead of issuing a
virtual-reference range query for every ordinary file. Peak RSS stayed around
10 MB on this fixture.

Reproduce with a local directory tree; the CLI scans the repository root:

```bash
mkdir -p /tmp/scanbench/data
# populate /tmp/scanbench/data
dosierskanilo init /tmp/scanbench
dosierskanilo scan /tmp/scanbench --recursive
dosierskanilo scan /tmp/scanbench --recursive
```

## Directory Projection

Filtering 2,000 immediate directories in a JSON catalog with 200,000 files used
to take about `7.4 s`. Each directory check scanned every file row, so the cost
grew with directories times files. File rows are already sorted by path, so the
check now binary-searches the `directoryPath ~ "/"` to `directoryPath ~ "0"`
range and scans only that directory's files. The same query now takes about
`0.06 s`. The upper bound is byte-tight for every UTF-8 suffix, including
non-BMP paths, unlike a `\uFFFF` sentinel.

Reproduce with:

```bash
dub run --single scripts/benchmark-json-directories.d --build=release -- 2000 100
```

## Metadata Checksum Pass

A 10,000-file repository (one byte per file) took about `29 s` for
`metadata --checksums`. Each digest calculation asked `std.stdio.chunks` for a
16 MiB buffer, so every tiny file allocated and scanned a 16 MiB buffer. The
digest pass now reads into a reusable 64 KiB stack buffer and reports progress
per chunk. That run takes about `0.6 s`. The same change also batches the
per-group persistence transaction instead of committing each blob separately.

## JSON Archive Member Pages

`includeArchiveMembers` pages used to count duplicate member paths with a nested
scan and regenerate and sort the full member set for every page. A synthetic
catalog with one archive container and unique member paths showed the
quadratic path counting clearly: with 50,000 members the first 250-row page took
`6.5 s`. Replacing the nested count with one path-count pass reduced that to
`0.24 s`.

Member rows are now ordered once per directory and cached. Physical rows and
member rows are merged lazily for path and size order, so later pages do not
regenerate or sort the member set. On the 100,000-member catalog the first
250-row page takes about `0.22 s` in path order and allocates about `78 MB`; the
first size-ordered page adds about `86 ms` for its index, and the second page
takes about `13 ms` and allocates about `0.05 MB`. Measured on 2026-11-20 on an
AMD Ryzen 9 5950X with `GC.stats.allocatedInCurrentThread` in the benchmark.
The earlier `86 ms`/`46 MB` baseline is not reproducible with the current
benchmark and command on this machine; treat both figures as machine-specific.

The current implementation reserves the member array, computes the escaped
container path once per container instead of once per member, and builds each
size-order index only when that order is requested. The first page still builds
the full member order, so peak memory remains proportional to the number of
members in the queried directory. The benchmark process retains the parsed
catalog and member order; total memory remains dominated by the 100,000-entry
catalog itself.

Reproduce with:

```bash
dub run --single scripts/benchmark-json-members.d --build=release -- 100000
```

## Concurrent SQLite Reads and Writes

Measured on 2026-12-17 on an AMD Ryzen 9 5950X with LDC release builds. A
repository with 10,000 unique one-line files in 100 directories was scanned,
then four reader threads issued 250-row repository pages (alternating
unfiltered offsets and a `dir-1/` path filter) while the main writer refreshed
all checksums. The reader threads used independent SQLite connections.

- Committed writer time during concurrent page reads: `586 ms`
- Reader pages: `104` (`177` pages/s during the write), `0` errors
- Maximum observed reader page latency: `47.3 ms`
- Standalone 250-row pages (25 rounds): unfiltered `3.6 ms` average,
  path-filtered `13.3 ms` average
- Long-read snapshot: with an open read transaction, the writer committed all
  10,000 checksums in `531 ms`; the snapshot continued to report the old
  `0` rows and saw `10,000` rows after `COMMIT`. A fresh connection observed
  the committed data immediately.

Reproduce with:

```bash
dub run --single scripts/benchmark-sqlite-concurrency.d --build=release -- \
    10000 4
```

The regression tests cover the long-read snapshot and concurrent reader pages
during a metadata write in `source/dosierskanilo/repository/queries.d`.

## One-Row Detail Loading

Measured on 2026-12-17 on an AMD Ryzen 9 5950X with LDC release builds against
the synthetic fixture repository (warm page cache, 200 rounds per row):

- MediaInfo detail row: `0.048 ms` average, `0.665 ms` maximum
- Archive detail row (shallow index): `0.023 ms` average, `0.043 ms` maximum
- Torrent detail row: `0.029 ms` average, `0.112 ms` maximum

Reproduce with:

```bash
dub run --single scripts/benchmark-repository-details.d --build=release
```

## Follow-Up Measurements

- Compare GUI peak memory before and after page loading.
- Measure repeated JSON filter/apply/clear and directory-tree filter changes,
  including allocation/GC behavior where tooling permits; compare reuse against
  rebuilding the filtered projection/tree.
- Repeat measurements with the production media-library distribution.

## GC and performance tuning decision

The GC-friendly allocation work in WP-11.5 is complete. The measured backend
baseline remains the archive-member page: the first 250-row page of a
100,000-member directory takes about `0.22 s` in path order and allocates about
`78 MB`; the first size-ordered page adds about `86 ms`, and the next page takes
about `13 ms` and allocates about `0.05 MB`. The first page still builds the full
member order, so memory stays proportional to the member count of the queried
directory.

No GC parameter tuning is planned. Disabling or hand-tuning the D collector
would trade bounded, reproducible behavior for unbounded growth risk without
addressing these costs. The next performance work stays measurement-driven:
detail queries and scan/metadata throughput. Revisit GC tuning only when a
profile shows a two-digit share of action time in GC, visible pauses above
roughly `50 ms`, or retained memory that grows across repeated operations. The
GUI-side measurements and revisit criteria are recorded in
[the GUI performance assessment](https://github.com/cschlote/DosierSkanilo-Gui/blob/main/docs/GUI-REDESIGN.md#performance-and-gc-assessment).
