/** Metadata extraction against repository-managed file references.
 *
 * Authors: Carsten Schlote, schlote@vahanus.net
 * Copyright: Carsten Schlote, licensed under GPL-3.0-only
 * License: GPL-3.0-only
 */
module dosierskanilo.repository.metadata;

import core.atomic : atomicLoad;

import d2sqlite3;

import std.array : join;
import std.base64 : Base64;
import std.conv : to;
import std.exception : enforce;
import std.path : buildPath;
import std.parallelism : Task, TaskPool, task;
import std.string : empty, endsWith, replace, startsWith;
import std.typecons : Nullable;

import dosierarkivo.archive : archiveIndexVersion,
    appendArchiveVirtualPath, archivePathSeparator, escapeArchiveVirtualPath,
    nativePathToStoragePath, normalizeArchiveEntryPath,
    parseArchiveVirtualPath;
import dosierskanilo.metadata.mediainfosig : MediaInfoSig,
    mediaInfoRuntimeVersion;
import dosierskanilo.metadata.torrentinfo : TorrentInfo;
import dosierskanilo.model.archivespec : ArchiveSpec;
import dosierskanilo.model.namedbinaryblob;
import dosierskanilo.operations : OperationControl, OperationKind,
    OperationCallbackException, OperationPhase, OperationProgress,
    OperationState;
import dosierskanilo.progress : ProgressCallBack;
import dosierskanilo.repository.archiveindex : deleteUnreachableBlobs,
    ensureArchiveMemberBlob, isVirtualFileReferenceSql,
    resolveArchiveMemberBlobLinks;
import dosierskanilo.repository.schema : migrate;
import dosierskanilo.repository.types;
import dosierskanilo.repository.metadataselection;
import dosierskanilo.repository.metadatastore;
import dosierskanilo.repository.metadatawork;

/** Run the selected metadata jobs with per-blob commits.
 *
 * Uses bounded parallel batches when `options.threads > 1`; otherwise processes
 * blobs sequentially. The source version is bumped when the run completes or is
 * cancelled so existing cursors are invalidated.
 *
 * Params:
 *     db = Open repository database.
 *     rootPath = Repository root used to resolve file references.
 *     options = Metadata jobs and worker settings.
 * Returns: Counters collected during the metadata run.
 */
MetadataSummary updateRepositoryMetadata(ref Database db, string rootPath,
    MetadataScanOptions options)
{
    bool completed;
    scope (exit)
        finalizeMetadataRun(db, options, completed);
    if (options.threads > 1)
    {
        auto summary = updateRepositoryMetadataParallel(db, rootPath, options);
        completed = true;
        return summary;
    }

    MetadataSummary summary;
    const string mediaInfoVersion = mediaInfoRuntimeVersion();
    foreach (blobId; metadataBlobIds(db, options.filePath))
    {
        auto blob = loadBlob(db, rootPath, blobId);
        if (blob is null)
            continue;
        summary.blobsVisited++;

        if (options.calculateChecksums && !blob.checkSums.hasDigests)
        {
            setMetadataStatus(db, blobId, "checksums", "pending", "");
            try
            {
                updateDigests(blob);
                commitMetadataWork(db, {
                    persistChecksums(db, blobId, blob);
                    setMetadataStatus(db, blobId, "checksums",
                        metadataState(blob.checkSums.hasDigests), "");
                });
                summary.checksumsUpdated++;
            }
            catch (Exception ex)
            {
                setMetadataStatus(db, blobId, "checksums", "failed", ex.msg);
                summary.failed++;
            }
        }

        if (options.detectFileTypes && blob.fileType.length == 0
            && !metadataCompleted(db, blobId, "file_type"))
        {
            setMetadataStatus(db, blobId, "file_type", "pending", "");
            try
            {
                updateFileType(blob);
                commitMetadataWork(db, {
                    db.execute("UPDATE blobs SET file_type = ? WHERE id = ?",
                        blob.fileType, blobId);
                    setMetadataStatus(db, blobId, "file_type",
                        metadataState(blob.fileType.length > 0), "");
                });
                summary.fileTypesUpdated++;
            }
            catch (Exception ex)
            {
                setMetadataStatus(db, blobId, "file_type", "failed", ex.msg);
                summary.failed++;
            }
        }

        if (options.extractMediaInfo && (options.rescan
            || !mediaInfoCurrent(db, blobId, mediaInfoVersion)))
        {
            const bool mediaInfoStale = !mediaInfoCurrent(db, blobId,
                mediaInfoVersion);
            setMediaInfoStatus(db, blobId, "pending", "");
            try
            {
                updateMediaInfo(blob, options.rescan || mediaInfoStale);
                commitMetadataWork(db, {
                    persistMediaInfo(db, blobId, blob.mediaInfoSig,
                        mediaInfoVersion);
                    setMediaInfoStatus(db, blobId, metadataState(
                        blob.mediaInfoSig !is null && !blob.mediaInfoSig.empty),
                        "", mediaInfoVersion);
                });
                if (blob.mediaInfoSig !is null && !blob.mediaInfoSig.empty)
                    summary.mediaInfoUpdated++;
            }
            catch (Exception ex)
            {
                setMediaInfoStatus(db, blobId, "failed", ex.msg);
                summary.failed++;
            }
        }

        if (options.scanArchives && (options.archiveRescan()
            || !metadataCompleted(db, blobId, "archives")
            || !archiveIndexCurrent(db, blobId, options.deepArchiveScan)))
        {
            setMetadataStatus(db, blobId, "archives", "pending", "");
            try
            {
                updateArchives(blob, options.archiveRescan(), options.deepArchiveScan,
                    null, null, options.archivePasswordCallback, 0, 8, "", null,
                    options.detectFileTypes, options.extractMediaInfo,
                    options.archiveBulkMode, options.archiveChunkBytes);
                commitMetadataWork(db, {
                    persistArchives(db, blobId, blob.archiveSpecs,
                        options.deepArchiveScan, summary,
                        false, 0, false, mediaInfoVersion);
                    persistArchivePassword(db, blobId, blob.archivePassword);
                    /* persistArchives already stores "empty"/"completed". */
                    if (blob.archiveSpecs is null)
                        setMetadataStatus(db, blobId, "archives",
                            "not_archive", "");
                });
                if (blob.archiveSpecs !is null)
                    summary.archivesUpdated++;
            }
            catch (Exception ex)
            {
                persistArchivePassword(db, blobId, blob.archivePassword);
                setMetadataStatus(db, blobId, "archives", "failed", ex.msg);
                summary.lastError = ex.msg.length > 0
                    ? "archives: " ~ ex.msg : "archives failed";
                summary.failed++;
            }
        }

        if (options.scanTorrents && (options.rescan
            || !metadataCompleted(db, blobId, "torrents")))
        {
            setMetadataStatus(db, blobId, "torrents", "pending", "");
            try
            {
                updateTorrentInfo(blob, options.rescan);
                commitMetadataWork(db, {
                    persistTorrentInfo(db, blobId, blob.torrentInfo);
                    setMetadataStatus(db, blobId, "torrents",
                        metadataState(blob.torrentInfo !is null), "");
                });
                if (blob.torrentInfo !is null)
                    summary.torrentsUpdated++;
            }
            catch (Exception ex)
            {
                setMetadataStatus(db, blobId, "torrents", "failed", ex.msg);
                summary.failed++;
            }
        }
    }
    completed = true;
    return summary;
}

/**
 * Run metadata extraction in bounded worker batches with one atomic persistence
 * transaction per blob. Pause is acknowledged only after every worker in the
 * active batch has finished and all complete blob results have been committed.
 *
 * Params:
 *     db = Open repository database.
 *     rootPath = Repository root used to resolve file references.
 *     options = Metadata jobs and worker settings.
 *     control = Operation control for progress and cancellation, or null.
 *     operationId = ID included in reported progress events.
 * Returns: Metadata counters plus cancellation and commit flags.
 */
MetadataExecutionResult updateRepositoryMetadataControlled(ref Database db,
    string rootPath, MetadataScanOptions options, OperationControl control,
    ulong operationId)
{
    bool completed;
    scope (exit)
        finalizeMetadataRun(db, options, completed);
    MetadataExecutionResult execution;
    shared(bool) cancellationFlag;
    if (control !is null)
        control.bindCancellationMirror(&cancellationFlag);
    scope (exit)
        if (control !is null)
            control.unbindCancellationMirror();
    const bool archivesOnly = options.scanArchives
        && !options.calculateChecksums && !options.detectFileTypes
        && !options.extractMediaInfo && !options.scanTorrents;
    auto blobIds = archivesOnly
        ? metadataArchiveBlobIds(db, options.filePath,
            options.deepArchiveScan, options.archiveRescan(), options.archiveLimit)
        : metadataBlobIds(db, options.filePath);
    auto batchSize = options.threads > 0 ? options.threads * 4 : 1;
    if (batchSize == 0)
        batchSize = 1;
    auto phases = metadataPhases(options);
    const string mediaInfoVersion = mediaInfoRuntimeVersion();
    size_t nextIndex;

    while (nextIndex < blobIds.length)
    {
        if (!reportMetadataProgress(control, operationId,
            OperationPhase.discovering, execution.summary.blobsVisited,
            blobIds.length, "Preparing metadata work."))
        {
            execution.cancelled = true;
            return execution;
        }

        MetadataWorkItem[] items;
        while (nextIndex < blobIds.length && items.length < batchSize)
        {
            if (control !is null && control.cancellationRequested)
                break;
            auto blobId = blobIds[nextIndex++];
            auto blob = loadBlob(db, rootPath, blobId);
            if (blob is null)
                continue;

            auto item = new MetadataWorkItem();
            item.blobId = blobId;
            item.blob = blob;
            item.options = options;
            item.control = control;
            item.cancellationFlag = control is null ? null : &cancellationFlag;
            item.operationId = operationId;
            item.progressCompleted = cast(ulong) nextIndex;
            item.progressTotal = cast(ulong) blobIds.length;
            item.mediaInfoVersion = mediaInfoVersion;
            item.doChecksums = options.calculateChecksums
                && !blob.checkSums.hasDigests;
            item.doFileType = options.detectFileTypes
                && blob.fileType.length == 0
                && !metadataCompleted(db, blobId, "file_type");
            item.mediaInfoStale = options.extractMediaInfo
                && !mediaInfoCurrent(db, blobId, mediaInfoVersion);
            item.doMediaInfo = options.extractMediaInfo
                && (options.rescan || item.mediaInfoStale);
            item.doArchives = options.scanArchives
                && (options.archiveRescan() || !metadataCompleted(db, blobId, "archives")
                    || !archiveIndexCurrent(db, blobId,
                        options.deepArchiveScan));
            item.doTorrents = options.scanTorrents
                && (options.rescan || !metadataCompleted(db, blobId, "torrents"));
            items ~= item;
        }

        if (control !is null && control.cancellationRequested)
        {
            execution.cancelled = true;
            return execution;
        }
        if (items.length == 0)
        {
            continue;
        }

        runControlledMetadataBatch(items, options.threads);
        // All worker calls are joined before any result is persisted or pause is
        // acknowledged. One transaction covers the batch; a persistence failure
        // rolls the batch back as a unit.
        bool transactionOpen;
        bool persistedWork;
        try
        {
            db.begin();
            transactionOpen = true;
            foreach (item; items)
            {
                if (hasFinishedMetadataWork(item))
                {
                    persistMetadataWork(db, item, execution.summary);
                    persistedWork = true;
                }
                execution.summary.blobsVisited++;
            }
            db.commit();
            transactionOpen = false;
        }
        catch (Exception ex)
        {
            if (transactionOpen)
            {
                try
                    db.rollback();
                catch (Exception)
                {
                }
            }
            throw ex;
        }
        if (persistedWork)
            execution.committed = true;

        const auto checkpointPhase = phases.length > 0
            ? phases[$ - 1] : OperationPhase.discovering;
        const auto checkpointPath = items.length > 0
            ? items[$ - 1].blob.getFirstFileName() : "";
        if (!checkpointMetadataProgress(control, operationId, checkpointPhase,
            execution.summary.blobsVisited, blobIds.length, checkpointPath))
        {
            execution.cancelled = true;
            return execution;
        }
    }
    completed = true;
    return execution;
}

@("metadataCompleted and archiveIndexCurrent")
unittest
{
    auto db = Database(":memory:");
    db.execute("CREATE TABLE metadata_status (blob_id INTEGER NOT NULL, "
        ~ "metadata_kind TEXT NOT NULL, state TEXT NOT NULL, "
        ~ "extractor_version TEXT, scanned_at TEXT, error_message TEXT, "
        ~ "PRIMARY KEY (blob_id, metadata_kind))");

    assert(!metadataCompleted(db, 1, "file_type"));
    db.execute("INSERT INTO metadata_status (blob_id, metadata_kind, state, "
        ~ "scanned_at, error_message) VALUES (1, 'file_type', 'completed', ?, '')",
        "2026-01-01T00:00:00");
    assert(metadataCompleted(db, 1, "file_type"));

    db.execute("INSERT INTO metadata_status (blob_id, metadata_kind, state, "
        ~ "extractor_version, scanned_at, error_message) VALUES "
        ~ "(1, 'archives', 'completed', ?, ?, '')",
        archiveIndexVersion ~ ":123:deep", "2026-01-01T00:00:00");
    assert(archiveIndexCurrent(db, 1, true));
    assert(archiveIndexCurrent(db, 1, false));

    db.execute("UPDATE metadata_status SET extractor_version = ? WHERE blob_id = 1 "
        ~ "AND metadata_kind = 'archives'", archiveIndexVersion ~ ":123:shallow");
    assert(!archiveIndexCurrent(db, 1, true));

    db.execute("INSERT INTO metadata_status (blob_id, metadata_kind, state, "
        ~ "scanned_at, error_message) VALUES (2, 'archives', 'not_archive', ?, '')",
        "2026-01-01T00:00:00");
    assert(archiveIndexCurrent(db, 2, true));
}

@("updateRepositoryMetadata")
unittest
{
    import std.file : getSize;
    import dosierskanilo.testdata : ensureSyntheticTestCatalog;

    auto fixture = ensureSyntheticTestCatalog();
    const auto rootPath = fixture.catalogRoot;
    const auto filePath = buildPath(rootPath, "media", "tone.wav");

    auto db = Database(":memory:");
    migrate(db, "2026-01-01T00:00:00");
    db.execute("INSERT INTO blobs (id, file_size) VALUES (1, ?)",
        cast(long) getSize(filePath));
    db.execute("INSERT INTO file_refs (id, blob_id, directory_id, relative_path, "
        ~ "time_last_modified, exists_on_disk, last_seen_at) VALUES "
        ~ "(1, 1, NULL, 'media/tone.wav', '2026-01-01T00:00:00', 1, ?)",
        "2026-01-01T00:00:00");

    auto summary = updateRepositoryMetadata(db, rootPath,
        MetadataScanOptions(1, true, true, false, false, true, false, false));

    assert(summary.blobsVisited == 1);
    assert(summary.checksumsUpdated == 1);
    assert(summary.fileTypesUpdated == 1);
    assert(summary.mediaInfoUpdated == 0);
    assert(summary.archivesUpdated == 0);
    assert(summary.torrentsUpdated == 0);
    assert(summary.failed == 0);
    assert(db.execute("SELECT md5, sha1, xxh64 FROM blobs WHERE id = 1")
        .oneValue!Blob.length > 0);
    assert(db.execute("SELECT file_type FROM blobs WHERE id = 1")
        .oneValue!string.length > 0);
    assert(metadataCompleted(db, 1, "checksums"));
    assert(metadataCompleted(db, 1, "file_type"));
}

@("updateRepositoryMetadata restricts work to one file path")
unittest
{
    import std.file : getSize;
    import dosierskanilo.testdata : ensureSyntheticTestCatalog;

    auto fixture = ensureSyntheticTestCatalog();
    const auto rootPath = fixture.catalogRoot;
    auto db = Database(":memory:");
    migrate(db, "2026-01-01T00:00:00");
    const string[] relativePaths = ["media/tone.wav", "alpha/original.txt"];
    foreach (index, relativePath; relativePaths)
    {
        const long id = cast(long) index + 1;
        db.execute("INSERT INTO blobs (id, file_size) VALUES (?, ?)",
            id, cast(long) getSize(buildPath(rootPath, relativePath)));
        db.execute("INSERT INTO file_refs (id, blob_id, directory_id, "
            ~ "relative_path, time_last_modified, exists_on_disk, last_seen_at) "
            ~ "VALUES (?, ?, NULL, ?, '2026-01-01T00:00:00', 1, ?)",
            id, id, relativePath, "2026-01-01T00:00:00");
    }

    MetadataScanOptions options;
    options.calculateChecksums = true;
    options.detectFileTypes = true;
    options.filePath = "media/tone.wav";
    auto summary = updateRepositoryMetadata(db, rootPath, options);

    assert(summary.blobsVisited == 1);
    assert(summary.checksumsUpdated == 1);
    assert(summary.fileTypesUpdated == 1);
    assert(db.execute("SELECT file_type FROM blobs WHERE id = 1")
        .oneValue!string.length > 0);
    assert(db.execute("SELECT file_type FROM blobs WHERE id = 2")
        .oneValue!string.length == 0);
}

@("updateRepositoryMetadataControlled")
unittest
{
    import std.file : getSize;
    import dosierskanilo.testdata : ensureSyntheticTestCatalog;

    auto fixture = ensureSyntheticTestCatalog();
    const auto rootPath = fixture.catalogRoot;
    const auto filePath = buildPath(rootPath, "media", "tone.wav");

    auto db = Database(":memory:");
    migrate(db, "2026-01-01T00:00:00");
    db.execute("INSERT INTO blobs (id, file_size) VALUES (1, ?)",
        cast(long) getSize(filePath));
    db.execute("INSERT INTO file_refs (id, blob_id, directory_id, relative_path, "
        ~ "time_last_modified, exists_on_disk, last_seen_at) VALUES "
        ~ "(1, 1, NULL, 'media/tone.wav', '2026-01-01T00:00:00', 1, ?)",
        "2026-01-01T00:00:00");

    auto execution = updateRepositoryMetadataControlled(db, rootPath,
        MetadataScanOptions(1, true, true, false, false, true, false, false),
        new OperationControl(), 77);

    assert(!execution.cancelled);
    assert(execution.committed);
    assert(execution.summary.blobsVisited == 1);
    assert(execution.summary.checksumsUpdated == 1);
    assert(execution.summary.fileTypesUpdated == 1);
    assert(execution.summary.mediaInfoUpdated == 0);
    assert(execution.summary.archivesUpdated == 0);
    assert(execution.summary.torrentsUpdated == 0);
}

@("MediaInfo extractor version migrates stale blobs and resumes")
unittest
{
    import std.file : copy, exists, getSize, mkdirRecurse, rmdirRecurse,
        tempDir, write;
    import std.uuid : randomUUID;
    import dosierskanilo.testdata : ensureSyntheticTestCatalog;

    const currentVersion = mediaInfoRuntimeVersion();
    assert(currentVersion.length > 0,
        "MediaInfo library version must be available for the migration test");
    auto fixture = ensureSyntheticTestCatalog();
    const sourceAudio = buildPath(fixture.catalogRoot, "media", "tone.wav");
    const root = buildPath(tempDir(), "metadataversion-"
        ~ randomUUID().toString());
    mkdirRecurse(root);
    scope (exit)
        if (exists(root))
            rmdirRecurse(root);

    auto db = Database(":memory:");
    migrate(db, "2026-01-01T00:00:00");
    db.execute("INSERT INTO repository (id, root_path, schema_version, "
        ~ "created_at, updated_at) VALUES (1, ?, ?, ?, ?)",
        root, cast(long) currentRepositorySchemaVersion,
        "2026-01-01T00:00:00", "2026-01-01T00:00:00");
    string[] relativePaths;
    foreach (index; 0 .. 6)
    {
        const name = "track-" ~ index.to!string ~ ".wav";
        copy(sourceAudio, buildPath(root, name));
        relativePaths ~= name;
    }
    foreach (index; 0 .. 2)
    {
        const name = "notes-" ~ index.to!string ~ ".txt";
        write(buildPath(root, name), "plain text");
        relativePaths ~= name;
    }
    foreach (index, relativePath; relativePaths)
    {
        const long id = cast(long) index + 1;
        db.execute("INSERT INTO blobs (id, file_size) VALUES (?, ?)",
            id, cast(long) getSize(buildPath(root, relativePath)));
        db.execute("INSERT INTO file_refs (id, blob_id, directory_id, "
            ~ "relative_path, time_last_modified, exists_on_disk, last_seen_at) "
            ~ "VALUES (?, ?, NULL, ?, '2026-01-01T00:00:00', 1, ?)",
            id, id, relativePath, "2026-01-01T00:00:00");
    }

    MetadataScanOptions options;
    options.extractMediaInfo = true;
    options.threads = 1;
    auto first = updateRepositoryMetadataControlled(db, root, options,
        new OperationControl(), 10);
    assert(!first.cancelled);
    assert(first.summary.mediaInfoUpdated == 6);
    assert(first.summary.failed == 0);
    assert(db.execute("SELECT COALESCE(media_info_version, '') FROM repository "
        ~ "WHERE id = 1").oneValue!string == currentVersion);

    auto statusCount = (string storedVersion) {
        return db.execute("SELECT count(*) FROM metadata_status "
            ~ "WHERE metadata_kind = 'media_info' AND state IN "
            ~ "('completed','empty') AND extractor_version = ?", storedVersion)
            .oneValue!long;
    };
    assert(statusCount(currentVersion) == 8);
    assert(db.execute("SELECT count(*) FROM media_signatures "
        ~ "WHERE extractor_version = ?", currentVersion).oneValue!long == 6);
    assert(db.execute("SELECT state FROM metadata_status WHERE blob_id = 7 "
        ~ "AND metadata_kind = 'media_info'").oneValue!string == "empty");

    /* Mark every result stale and cancel after the first committed batch. */
    db.execute("UPDATE metadata_status SET extractor_version = 'old-version' "
        ~ "WHERE metadata_kind = 'media_info'");
    db.execute("UPDATE repository SET media_info_version = NULL WHERE id = 1");
    OperationControl control;
    control = new OperationControl((OperationProgress event) {
        if (event.phase == OperationPhase.discovering
            && event.completed == 4)
            control.requestCancellation();
    });
    auto partial = updateRepositoryMetadataControlled(db, root, options,
        control, 11);
    assert(partial.cancelled);
    assert(partial.committed);
    assert(partial.summary.mediaInfoUpdated == 4,
        partial.summary.mediaInfoUpdated.to!string);
    assert(statusCount(currentVersion) == 4);
    assert(statusCount("old-version") == 4);
    assert(db.execute("SELECT COALESCE(media_info_version, '') FROM repository "
        ~ "WHERE id = 1").oneValue!string == "");

    /* The next run processes only the remaining stale blobs. */
    auto resumed = updateRepositoryMetadataControlled(db, root, options,
        new OperationControl(), 12);
    assert(!resumed.cancelled);
    assert(resumed.summary.mediaInfoUpdated == 2,
        resumed.summary.mediaInfoUpdated.to!string);
    assert(statusCount(currentVersion) == 8);
    assert(db.execute("SELECT COALESCE(media_info_version, '') FROM repository "
        ~ "WHERE id = 1").oneValue!string == currentVersion);

    auto unchanged = updateRepositoryMetadataControlled(db, root, options,
        new OperationControl(), 13);
    assert(unchanged.summary.mediaInfoUpdated == 0);

    /* One stale blob is refreshed without touching current blobs. */
    db.execute("UPDATE metadata_status SET extractor_version = 'old-version' "
        ~ "WHERE metadata_kind = 'media_info' AND blob_id = 1");
    auto selective = updateRepositoryMetadataControlled(db, root, options,
        new OperationControl(), 14);
    assert(selective.summary.mediaInfoUpdated == 1);
    assert(statusCount(currentVersion) == 8);

    /* An explicit media-info rescan still refreshes current results. */
    options.rescan = true;
    auto forced = updateRepositoryMetadataControlled(db, root, options,
        new OperationControl(), 15);
    assert(forced.summary.mediaInfoUpdated == 6);
}

@("updateRepositoryMetadata archives and torrents")
unittest
{
    import std.file : getSize;
    import dosierskanilo.testdata : ensureSyntheticTestCatalog;

    auto fixture = ensureSyntheticTestCatalog();
    const auto archivePath = buildPath(fixture.catalogRoot, "archives", "sample.zip");
    const auto torrentPath = buildPath(fixture.catalogRoot, "torrent", "single-file.torrent");

    auto db = Database(":memory:");
    migrate(db, "2026-01-01T00:00:00");
    db.execute("INSERT INTO blobs (id, file_size) VALUES (1, ?)",
        cast(long) getSize(archivePath));
    db.execute("INSERT INTO file_refs (id, blob_id, directory_id, relative_path, "
        ~ "time_last_modified, exists_on_disk, last_seen_at) VALUES "
        ~ "(1, 1, NULL, 'archives/sample.zip', '2026-01-01T00:00:00', 1, ?)",
        "2026-01-01T00:00:00");
    db.execute("INSERT INTO blobs (id, file_size) VALUES (2, ?)",
        cast(long) getSize(torrentPath));
    db.execute("INSERT INTO file_refs (id, blob_id, directory_id, relative_path, "
        ~ "time_last_modified, exists_on_disk, last_seen_at) VALUES "
        ~ "(2, 2, NULL, 'torrent/single-file.torrent', '2026-01-01T00:00:00', 1, ?)",
        "2026-01-01T00:00:00");

    auto summary = updateRepositoryMetadata(db, fixture.catalogRoot,
        MetadataScanOptions(1, false, false, false, true, false, true, false));

    assert(summary.blobsVisited == 2);
    assert(summary.archivesUpdated == 1);
    assert(summary.torrentsUpdated == 1);
    assert(summary.failed == 0);
    assert(metadataCompleted(db, 1, "archives"));
    assert(metadataCompleted(db, 2, "torrents"));
    assert(archiveIndexCurrent(db, 1, false));
    assert(db.execute("SELECT COUNT(*) FROM file_refs WHERE relative_path LIKE ?",
        "archives/sample.zip!/%").oneValue!long > 0);
    assert(db.execute("SELECT COUNT(*) FROM torrent_info WHERE blob_id = 2")
        .oneValue!long == 1);
    assert(db.execute("SELECT COUNT(*) FROM torrent_files WHERE torrent_blob_id = 2")
        .oneValue!long > 0);
}

