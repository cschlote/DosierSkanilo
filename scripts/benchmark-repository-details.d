/+ dub.sdl:
name "benchmark-repository-details"
dependency "dosierskanilo" path=".."
+/
module benchmark_repository_details;

/** Measure one-row MediaInfo, archive, and torrent detail loading.
 *
 * Run from the repository root:
 *   dub run --single scripts/benchmark-repository-details.d --build=release
 */
import std.datetime.stopwatch : AutoStart, StopWatch;
import std.file : exists, rmdirRecurse, tempDir;
import std.path : buildPath;
import std.stdio : writeln;
import std.uuid : randomUUID;

import dosierskanilo.repository : Repository;
import dosierskanilo.repository.types : MetadataScanOptions,
    RepositoryQueryOptions;
import dosierskanilo.testdata : copySyntheticCatalogForTest;

void main()
{
    const root = copySyntheticCatalogForTest(buildPath(tempDir(),
        "benchmark-details-" ~ randomUUID().toString()));
    scope (exit)
        if (exists(root))
            rmdirRecurse(root);

    auto repository = Repository.initialize(root);
    scope (exit)
        repository.close();
    repository.scan();
    MetadataScanOptions metadata;
    metadata.calculateChecksums = true;
    metadata.detectFileTypes = true;
    metadata.extractMediaInfo = true;
    metadata.scanArchives = true;
    metadata.deepArchiveScan = false;
    metadata.scanTorrents = true;
    metadata.threads = 2;
    repository.updateMetadata(metadata);

    RepositoryQueryOptions query;
    query.limit = 100;
    const auto page = repository.loadCatalogQueryPageWithIds(query);
    long mediaId;
    long archiveId;
    long torrentId;
    foreach (index, flags; page.flags)
    {
        if (mediaId == 0 && flags.hasMedia)
            mediaId = page.blobIds[index];
        if (archiveId == 0 && flags.hasArchive)
            archiveId = page.blobIds[index];
        if (torrentId == 0 && flags.hasTorrent)
            torrentId = page.blobIds[index];
    }

    void measure(string label, long blobId, size_t rounds)
    {
        if (blobId == 0)
        {
            writeln(label, " skipped=true");
            return;
        }
        StopWatch watch = StopWatch(AutoStart.no);
        long maxMicros;
        long totalMicros;
        foreach (_; 0 .. rounds)
        {
            watch.reset();
            watch.start();
            const auto blob = repository.loadBlobDetails(blobId);
            watch.stop();
            assert(blob !is null);
            const auto micros = watch.peek.total!"usecs";
            totalMicros += micros;
            if (micros > maxMicros)
                maxMicros = micros;
        }
        writeln(label,
            " rounds=", rounds,
            " avg_ms=", totalMicros / (1000.0 * rounds),
            " max_ms=", maxMicros / 1000.0);
    }

    measure("detail_media", mediaId, 200);
    measure("detail_archive", archiveId, 200);
    measure("detail_torrent", torrentId, 200);
}
