/+ dub.sdl:
name "benchmark-sqlite-concurrency"
dependency "dosierskanilo" path=".."
dependency "d2sqlite3" version="~>1.0.0"
+/
module benchmark_sqlite_concurrency;

/** Measure SQLite concurrent page reads during a metadata checksum write.
 *
 * Run from the repository root:
 *   dub run --single scripts/benchmark-sqlite-concurrency.d --build=release -- \
 *       [file-count] [reader-threads]
 */
import core.atomic : atomicLoad, atomicStore;
import core.thread : Thread;
import core.time : msecs;
import d2sqlite3 : Database;
import std.conv : to;
import std.datetime.stopwatch : AutoStart, StopWatch;
import std.file : exists, mkdirRecurse, rmdirRecurse, tempDir, write;
import std.path : buildPath;
import std.stdio : writeln;
import std.uuid : randomUUID;

import dosierskanilo.repository : Repository;
import dosierskanilo.repository.types : MetadataScanOptions,
    RepositoryQueryOptions, repositoryDatabaseFileName, repositoryDirectoryName;

/** Per-reader benchmark state and thread body. */
private class ReaderState
{
    /// Opened read connection used for page queries.
    Repository repository;
    /// Number of generated files in the benchmark repository.
    size_t fileCount;
    /// Shared stop flag written by the writer when its run completes.
    shared(bool)* stopReaders;
    /// Page size requested for each repository query.
    size_t pageSize;
    /// Number of completed page queries.
    size_t pages;
    /// Maximum single-page latency in microseconds.
    long maxMicros;
    /// Whether the reader observed an exception.
    bool failed;

    /// Run bounded page queries until the writer stops the readers.
    void run()
    {
        try
        {
            StopWatch watch = StopWatch(AutoStart.no);
            size_t iteration;
            while (!atomicLoad(*stopReaders))
            {
                RepositoryQueryOptions query;
                query.limit = pageSize;
                if ((iteration % 4) == 1)
                    query.text = "dir-1/";
                else
                    query.offset = (iteration * pageSize) % fileCount;
                ++iteration;
                watch.reset();
                watch.start();
                const auto page = repository.loadCatalogQueryPage(query);
                watch.stop();
                const auto micros = watch.peek.total!"usecs";
                if (micros > maxMicros)
                    maxMicros = micros;
                if (page.length > pageSize)
                    throw new Exception("repository page exceeds requested limit");
                ++pages;
            }
        }
        catch (Exception)
        {
            failed = true;
        }
    }
}

void main(string[] args)
{
    const size_t fileCount = args.length > 1 ? args[1].to!size_t : 10_000;
    const size_t readerThreads = args.length > 2 ? args[2].to!size_t : 4;
    const size_t pageSize = 250;
    const size_t directoryCount = 100;
    const root = buildPath(tempDir(), "dosier-concurrency-"
        ~ randomUUID().toString());
    mkdirRecurse(root);
    scope (exit)
        if (exists(root))
            rmdirRecurse(root);

    foreach (index; 0 .. fileCount)
    {
        const directory = buildPath(root, "dir-" ~ (index % directoryCount).to!string);
        if (!exists(directory))
            mkdirRecurse(directory);
        write(buildPath(directory, "file-" ~ index.to!string ~ ".txt"),
            "payload-" ~ index.to!string ~ "\n");
    }

    auto writer = Repository.initialize(root);
    scope (exit)
        writer.close();
    writer.scan();
    const dbPath = buildPath(root, repositoryDirectoryName,
        repositoryDatabaseFileName);

    /* Hold a read transaction open while the writer commits metadata. */
    auto snapshot = Database(dbPath);
    scope (exit)
        snapshot.close();
    snapshot.execute("BEGIN");
    const before = snapshot.execute("SELECT count(*) FROM blobs "
        ~ "WHERE md5 IS NOT NULL").oneValue!long;
    MetadataScanOptions options;
    options.calculateChecksums = true;
    options.threads = 1;
    auto snapshotWatch = StopWatch(AutoStart.yes);
    writer.updateMetadata(options);
    snapshotWatch.stop();
    const during = snapshot.execute("SELECT count(*) FROM blobs "
        ~ "WHERE md5 IS NOT NULL").oneValue!long;
    auto fresh = Database(dbPath);
    const committed = fresh.execute("SELECT count(*) FROM blobs "
        ~ "WHERE md5 IS NOT NULL").oneValue!long;
    fresh.close();
    snapshot.execute("COMMIT");
    const after = snapshot.execute("SELECT count(*) FROM blobs "
        ~ "WHERE md5 IS NOT NULL").oneValue!long;
    writeln("snapshot file_count=", fileCount,
        " writer_ms=", snapshotWatch.peek.total!"msecs",
        " before=", before,
        " during=", during,
        " committed=", committed,
        " after_commit=", after);

    /* Reset checksums so the writer has work while page readers run. */
    auto reset = Database(dbPath);
    reset.execute("UPDATE blobs SET md5 = NULL, sha1 = NULL, xxh64 = NULL");
    reset.close();

    Repository[] readerRepositories;
    ReaderState[] readerStates;
    shared bool stopReaders;
    Thread[] readers;
    foreach (_; 0 .. readerThreads)
    {
        readerRepositories ~= Repository.open(root);
        auto state = new ReaderState();
        state.repository = readerRepositories[$ - 1];
        state.fileCount = fileCount;
        state.stopReaders = &stopReaders;
        state.pageSize = pageSize;
        readerStates ~= state;
        readers ~= new Thread({ state.run(); });
    }
    foreach (reader; readers)
        reader.start();
    Thread.sleep(20.msecs);

    auto writerWatch = StopWatch(AutoStart.yes);
    writer.updateMetadata(options);
    writerWatch.stop();
    atomicStore(stopReaders, true);
    foreach (reader; readers)
        reader.join();
    foreach (repository; readerRepositories)
        repository.close();

    size_t totalPages;
    long maxMicros;
    size_t errors;
    foreach (state; readerStates)
    {
        totalPages += state.pages;
        if (state.maxMicros > maxMicros)
            maxMicros = state.maxMicros;
        if (state.failed)
            ++errors;
    }
    const auto writerMicros = writerWatch.peek.total!"usecs";
    const auto pagesPerSecond = writerMicros > 0
        ? totalPages * 1_000_000.0 / writerMicros : 0.0;
    writeln("concurrent file_count=", fileCount,
        " readers=", readerThreads,
        " page_size=", pageSize,
        " writer_ms=", writerWatch.peek.total!"msecs",
        " reader_pages=", totalPages,
        " reader_pages_per_sec=", pagesPerSecond,
        " max_read_ms=", maxMicros / 1000.0,
        " errors=", errors);

    /* Measure standalone unfiltered and filtered 250-row pages and details. */
    void measurePages(string label, RepositoryQueryOptions query, size_t rounds)
    {
        StopWatch watch = StopWatch(AutoStart.yes);
        foreach (_; 0 .. rounds)
        {
            auto page = writer.loadCatalogQueryPageWithIds(query);
            assert(page.blobs.length <= query.limit);
        }
        watch.stop();
        writeln(label, " rounds=", rounds,
            " avg_ms=", watch.peek.total!"usecs" / (1000.0 * rounds));
    }
    RepositoryQueryOptions unfiltered;
    unfiltered.limit = pageSize;
    measurePages("page_unfiltered", unfiltered, 25);
    RepositoryQueryOptions filtered;
    filtered.limit = pageSize;
    filtered.text = "dir-1/";
    measurePages("page_filtered", filtered, 25);
}
