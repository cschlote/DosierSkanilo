/** SQLite repository metadata persistence and storage helpers.
 *
 * Metadata persistence, status queries, blob loading, and batch storage helpers.
 *
 * Authors: Carsten Schlote, schlote@vahanus.net
 * Copyright: Carsten Schlote, licensed under GPL-3.0-only
 * License: GPL-3.0-only
 */
module dosierskanilo.repository.metadatastore;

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

import dosierskanilo.repository.metadatawork;
import dosierskanilo.repository.metadataselection;
/** Snapshot of one file reference that contains archive members. */
package struct VirtualContainerReference
{
    /// Directory row ID, or null when the container sits at the root.
    Nullable!long directoryId;
    /// Stored repository-relative path of the container file.
    string relativePath;
    /// Whether the container file still exists on disk.
    bool existsOnDisk;
    /// Last-seen timestamp, or an empty string when unknown.
    string lastSeenAt;
}

/** Persist one metadata result atomically, rolling back partial writes.
 *
 * Params:
 *     db = Open repository database.
 *     work = Delegate that performs the writes inside the transaction.
 */
package void commitMetadataWork(ref Database db, scope void delegate() work)
{
    db.begin();
    try
    {
        work();
        db.commit();
    }
    catch (Exception ex)
    {
        try
            db.rollback();
        catch (Exception)
        {
        }
        throw ex;
    }
}

/**
 * Finish one metadata run.
 *
 * Archive-member link cleanup and unreachable-blob removal are destructive, so
 * they run only after a fully completed scan and inside one transaction. The
 * version bump always runs because per-blob commits may already have changed
 * the source even when a later item failed.
 *
 * Params:
 *     db = Open repository database.
 *     options = Scan options describing the enabled metadata jobs.
 *     completed = Whether the run reached its end without being cancelled.
 */
package void finalizeMetadataRun(ref Database db, MetadataScanOptions options,
    bool completed)
{
    Nullable!string completedMediaVersion;
    if (completed && options.extractMediaInfo && options.filePath.empty)
    {
        const auto currentVersion = mediaInfoRuntimeVersion();
        if (currentVersion.length > 0
            && allMediaInfoCurrent(db, currentVersion))
            completedMediaVersion = currentVersion;
    }
    void touchRepository()
    {
        if (completedMediaVersion.isNull)
            db.execute("UPDATE repository SET updated_at = ? WHERE id = 1",
                currentTimestamp());
        else
            db.execute("UPDATE repository SET updated_at = ?, "
                ~ "media_info_version = ? WHERE id = 1",
                currentTimestamp(), completedMediaVersion);
    }
    if (completed && options.scanArchives)
    {
        db.execute("BEGIN IMMEDIATE");
        try
        {
            resolveArchiveMemberBlobLinks(db);
            deleteUnreachableBlobs(db);
            touchRepository();
            db.execute("COMMIT");
        }
        catch (Exception failure)
        {
            try
                db.execute("ROLLBACK");
            catch (Exception)
            {
            }
            throw failure;
        }
        return;
    }
    /* Metadata rewrites file_refs for archive members, so cursors issued
     * before this run must become invalid even though sourceVersion only
     * reads repository.updated_at. */
    touchRepository();
}

/** Process all selected blobs in bounded parallel batches.
 *
 * Params:
 *     db = Open repository database.
 *     rootPath = Repository root used to resolve file references.
 *     options = Scan options; `threads` must be greater than one.
 * Returns: Counters for the completed metadata run.
 */
package MetadataSummary updateRepositoryMetadataParallel(ref Database db,
    string rootPath, MetadataScanOptions options)
{
    MetadataSummary summary;
    long[] batchIds;
    auto batchSize = options.threads * 4;
    if (batchSize == 0)
        batchSize = 1;

    foreach (blobId; metadataBlobIds(db, options.filePath))
    {
        batchIds ~= blobId;
        if (batchIds.length >= batchSize)
        {
            processMetadataBatch(db, rootPath, options, batchIds, summary);
            batchIds.length = 0;
        }
    }
    if (batchIds.length > 0)
        processMetadataBatch(db, rootPath, options, batchIds, summary);
    return summary;
}

/** Process and persist one batch of blob IDs.
 *
 * Work items are executed on a worker pool, then each result is committed in
 * its own transaction as soon as its worker finishes.
 *
 * Params:
 *     db = Open repository database.
 *     rootPath = Repository root used to resolve file references.
 *     options = Scan options shared by the batch.
 *     blobIds = Blob IDs in the batch.
 *     summary = Counters updated with the batch results.
 */
package void processMetadataBatch(ref Database db, string rootPath,
    MetadataScanOptions options, long[] blobIds, ref MetadataSummary summary)
{
    MetadataWorkItem[] items;
    const string mediaInfoVersion = mediaInfoRuntimeVersion();
    foreach (blobId; blobIds)
    {
        auto blob = loadBlob(db, rootPath, blobId);
        if (blob is null)
            continue;

        auto item = new MetadataWorkItem();
        item.blobId = blobId;
        item.blob = blob;
        item.options = options;
        item.mediaInfoVersion = mediaInfoVersion;
        item.doChecksums = options.calculateChecksums && !blob.checkSums.hasDigests;
        item.doFileType = options.detectFileTypes && blob.fileType.length == 0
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
        if (!(item.doChecksums || item.doFileType || item.doMediaInfo
            || item.doArchives || item.doTorrents))
            continue;

        if (item.doChecksums)
            setMetadataStatus(db, blobId, "checksums", "pending", "");
        if (item.doFileType)
            setMetadataStatus(db, blobId, "file_type", "pending", "");
        if (item.doMediaInfo)
            setMediaInfoStatus(db, blobId, "pending", "");
        if (item.doArchives)
            setMetadataStatus(db, blobId, "archives", "pending", "");
        if (item.doTorrents)
            setMetadataStatus(db, blobId, "torrents", "pending", "");
        items ~= item;
    }

    TaskPool pool = new TaskPool(options.threads);
    Task!(runMetadataWork, MetadataWorkItem)*[] tasks;
    try
    {
        foreach (item; items)
        {
            auto worker = task!runMetadataWork(item);
            tasks ~= worker;
            pool.put(worker);
        }

        summary.blobsVisited += items.length;
        foreach (index, item; items)
        {
            tasks[index].workForce();
            commitMetadataWork(db, { persistMetadataWork(db, item, summary); });
        }
    }
    finally
    {
        pool.finish(true);
        pool.stop();
    }
}

/** Persist the successful and failed metadata results of one work item.
 *
 * Failure messages are taken from `item.errors`; counters in `summary` are
 * updated once per successful metadata kind.
 *
 * Params:
 *     db = Open repository database.
 *     item = Work item holding the loaded blob and its results.
 *     summary = Counters updated with the persisted results.
 */
package void persistMetadataWork(ref Database db, MetadataWorkItem item,
    ref MetadataSummary summary)
{
    void finish(string kind, bool requested, bool hasData, void delegate() persist)
    {
        if (!requested)
            return;
        if (kind in item.errors)
        {
            if (kind == "archives")
                persistArchivePassword(db, item.blobId,
                    item.blob.archivePassword);
            const errorMessage = item.errors[kind];
            if (kind == "media_info")
                setMediaInfoStatus(db, item.blobId, "failed", errorMessage);
            else
                setMetadataStatus(db, item.blobId, kind, "failed", errorMessage);
            summary.lastError = errorMessage.length > 0
                ? kind ~ ": " ~ errorMessage : kind ~ " failed";
            summary.failed++;
            return;
        }
        persist();
        /* persistArchives records the authoritative "empty"/"completed" state;
         * only a non-archive needs a status row here. */
        if (kind == "archives")
        {
            if (!hasData)
                setMetadataStatus(db, item.blobId, kind, "not_archive", "");
        }
        else if (kind == "media_info")
            setMediaInfoStatus(db, item.blobId, metadataState(hasData), "",
                item.mediaInfoVersion);
        else
            setMetadataStatus(db, item.blobId, kind, metadataState(hasData), "");
        if (hasData)
        {
            if (kind == "checksums") summary.checksumsUpdated++;
            else if (kind == "file_type") summary.fileTypesUpdated++;
            else if (kind == "media_info") summary.mediaInfoUpdated++;
            else if (kind == "archives") summary.archivesUpdated++;
            else if (kind == "torrents") summary.torrentsUpdated++;
        }
    }

    finish("checksums", item.doChecksums && item.checksumsDone,
        item.blob.checkSums.hasDigests,
        { persistChecksums(db, item.blobId, item.blob); });
    finish("file_type", item.doFileType && item.fileTypeDone,
        item.blob.fileType.length > 0,
        { db.execute("UPDATE blobs SET file_type = ? WHERE id = ?",
            item.blob.fileType, item.blobId); });
    finish("media_info", item.doMediaInfo && item.mediaInfoDone,
        item.blob.mediaInfoSig !is null && !item.blob.mediaInfoSig.empty,
        {
            persistMediaInfo(db, item.blobId, item.blob.mediaInfoSig,
                item.mediaInfoVersion);
        });
    finish("archives", item.doArchives && item.archivesDone,
        item.archivesPartial || item.blob.archiveSpecs !is null,
        {
            persistArchives(db, item.blobId, item.blob.archiveSpecs,
                item.options.deepArchiveScan, summary,
                item.archivesPartial, item.blob.archiveScanCursor,
                item.archivesResumed, item.mediaInfoVersion);
            persistArchivePassword(db, item.blobId, item.blob.archivePassword);
        });
    finish("torrents", item.doTorrents && item.torrentsDone,
        item.blob.torrentInfo !is null,
        { persistTorrentInfo(db, item.blobId, item.blob.torrentInfo); });
}

/** Load one blob with its file references, digests, and stored password.
 *
 * Params:
 *     db = Open repository database.
 *     rootPath = Repository root used to resolve file references.
 *     blobId = Stable repository ID of the blob.
 * Returns: The loaded blob, or `null` when the blob has no file references.
 */
package NamedBinaryBlob loadBlob(ref Database db, string rootPath, long blobId)
{
    auto blobResult = db.execute("SELECT b.file_size, b.file_type, b.md5, "
        ~ "b.sha1, b.xxh64, p.password "
        ~ "FROM blobs b LEFT JOIN archive_passwords p ON p.blob_id = b.id "
        ~ "WHERE b.id = ?", blobId);
    if (blobResult.empty)
        return null;

    auto blobRow = blobResult.front;
    auto blob = new NamedBinaryBlob();
    blob.fileSize = cast(size_t) blobRow.peek!long(0);
    blob.fileType = blobRow.peek!(Nullable!string)(1).isNull
        ? "" : blobRow.peek!(Nullable!string)(1).get;
    auto md5 = blobRow.peek!(Nullable!Blob)(2);
    if (!md5.isNull && md5.get.length > 0)
        blob.checkSums.md5sum_b64 = Base64.encode(md5.get);
    auto sha1 = blobRow.peek!(Nullable!Blob)(3);
    if (!sha1.isNull && sha1.get.length > 0)
        blob.checkSums.sha1sum_b64 = Base64.encode(sha1.get);
    auto xxh64 = blobRow.peek!(Nullable!Blob)(4);
    if (!xxh64.isNull && xxh64.get.length > 0)
        blob.checkSums.xxh64sum_b64 = Base64.encode(xxh64.get);
    blob.archivePassword = blobRow.peek!(Nullable!string)(5).isNull
        ? "" : blobRow.peek!(Nullable!string)(5).get;

    auto refs = db.execute("SELECT relative_path, time_last_modified "
        ~ "FROM file_refs WHERE blob_id = ? AND exists_on_disk = 1 "
        ~ "ORDER BY relative_path", blobId);
    foreach (row; refs)
    {
        auto modified = row.peek!(Nullable!string)(1);
        const auto storedPath = row.peek!string(0);
        const auto parsed = parseArchiveVirtualPath(storedPath);
        auto fileName = escapeArchiveVirtualPath(buildPath(rootPath,
            parsed.physicalPath));
        foreach (entry; parsed.entries)
            fileName = appendArchiveVirtualPath(fileName, entry.relativePath,
                entry.hasOccurrence ? entry.occurrence : size_t.max);
        blob.fileSpecs ~= new FileSpec(
            fileName,
            modified.isNull ? "" : modified.get);
    }
    blob.fileSpecsUseArchiveVirtualGrammar = true;
    auto archiveStatus = db.execute("SELECT state, extractor_version "
        ~ "FROM metadata_status WHERE blob_id = ? AND metadata_kind = 'archives'",
        blobId);
    if (!archiveStatus.empty)
    {
        auto statusRow = archiveStatus.front;
        const auto state = statusRow.peek!string(0);
        if (state == "completed" || state == "empty" || state == "partial")
        {
            blob.archiveIndexKnown = true;
            const auto extractor = statusRow.peek!(Nullable!string)(1);
            if (state == "partial")
            {
                blob.archiveIndexDeep = false;
                const prefix = archiveIndexVersion ~ ":partial:";
                if (!extractor.isNull && extractor.get.startsWith(prefix))
                    try
                        blob.archiveScanCursor =
                            extractor.get[prefix.length .. $].to!size_t;
                    catch (Exception)
                        blob.archiveScanCursor = 0;
            }
            else
                blob.archiveIndexDeep = !extractor.isNull
                    && extractor.get.endsWith(":deep");
        }
    }
    return blob.fileSpecs.length == 0 ? null : blob;
}

/** Store the checksum digests of a blob.
 *
 * Missing digests are written as SQL null.
 *
 * Params:
 *     db = Open repository database.
 *     blobId = Stable repository ID of the blob.
 *     blob = Blob whose checksums are persisted.
 */
package void persistChecksums(ref Database db, long blobId, NamedBinaryBlob blob)
{
    Nullable!Blob md5;
    Nullable!Blob sha1;
    Nullable!Blob xxh64;
    md5 = cast(Blob) blob.checkSums.get_md5sum;
    sha1 = cast(Blob) blob.checkSums.get_sha1sum;
    xxh64 = cast(Blob) blob.checkSums.get_xxh64;
    db.execute("UPDATE blobs SET md5 = ?, sha1 = ?, xxh64 = ? WHERE id = ?",
        md5, sha1, xxh64, blobId);
}

/** Insert or update the status row for one metadata kind.
 *
 * Params:
 *     db = Open repository database.
 *     blobId = Stable repository ID of the blob.
 *     kind = Metadata kind, for example `checksums`.
 *     state = Status value such as `pending`, `completed`, or `failed`.
 *     errorMessage = Error text stored with the status, or an empty string.
 */
package void setMetadataStatus(ref Database db, long blobId, string kind,
    string state, string errorMessage)
{
    db.execute("INSERT INTO metadata_status "
        ~ "(blob_id, metadata_kind, state, scanned_at, error_message) "
        ~ "VALUES (?, ?, ?, ?, ?) ON CONFLICT(blob_id, metadata_kind) DO UPDATE "
        ~ "SET state = excluded.state, scanned_at = excluded.scanned_at, "
        ~ "error_message = excluded.error_message", blobId, kind, state,
        currentTimestamp(), errorMessage);
}

/** Insert or update a MediaInfo status row with its extractor version.
 *
 * An empty version keeps the previously stored extractor version, so pending
 * and failed retries do not erase a valid stamp.
 *
 * Params:
 *     db = Open repository database.
 *     blobId = Stable repository ID of the blob.
 *     state = Status value such as `pending`, `completed`, or `empty`.
 *     errorMessage = Error text stored with the status, or an empty string.
 *     extractorVersion = MediaInfo runtime version, or empty to preserve it.
 */
package void setMediaInfoStatus(ref Database db, long blobId, string state,
    string errorMessage, string extractorVersion = "")
{
    Nullable!string extractorVersionValue;
    if (extractorVersion.length > 0)
        extractorVersionValue = extractorVersion;
    db.execute("INSERT INTO metadata_status "
        ~ "(blob_id, metadata_kind, state, extractor_version, scanned_at, "
        ~ "error_message) VALUES (?, 'media_info', ?, ?, ?, ?) "
        ~ "ON CONFLICT(blob_id, metadata_kind) DO UPDATE SET "
        ~ "state = excluded.state, "
        ~ "extractor_version = COALESCE(excluded.extractor_version, "
        ~ "metadata_status.extractor_version), "
        ~ "scanned_at = excluded.scanned_at, "
        ~ "error_message = excluded.error_message", blobId, state, extractorVersionValue,
        currentTimestamp(), errorMessage);
}

/** Return whether a metadata kind is already complete for a blob.
 *
 * States `completed` and `empty` count as complete; for archives the
 * `not_archive` state also counts as complete.
 *
 * Params:
 *     db = Open repository database.
 *     blobId = Stable repository ID of the blob.
 *     kind = Metadata kind such as `file_type` or `archives`.
 * Returns: `true` when the stored state counts as complete.
 */
package bool metadataCompleted(ref Database db, long blobId, string kind)
{
    auto result = db.execute("SELECT state FROM metadata_status "
        ~ "WHERE blob_id = ? AND metadata_kind = ?", blobId, kind);
    if (result.empty)
        return false;
    auto state = result.front.peek!string(0);
    return state == "completed" || state == "empty"
        || (kind == "archives" && state == "not_archive");
}

/** Return whether stored MediaInfo data matches the runtime library version.
 *
 * A completed or empty media-info status is current only when its stored
 * extractor version equals `currentVersion`. When the runtime version cannot
 * be queried (`currentVersion` empty), fall back to the state check so an
 * unavailable library does not invalidate the whole catalog.
 *
 * Params:
 *     db = Open repository database.
 *     blobId = Stable repository ID of the blob.
 *     currentVersion = Runtime MediaInfo version, or an empty string.
 * Returns: `true` when no MediaInfo extraction is needed for the version.
 */
package bool mediaInfoCurrent(ref Database db, long blobId,
    string currentVersion)
{
    auto result = db.execute("SELECT state, extractor_version FROM metadata_status "
        ~ "WHERE blob_id = ? AND metadata_kind = 'media_info'", blobId);
    if (result.empty)
        return false;
    auto row = result.front;
    const state = row.peek!string(0);
    if (state != "completed" && state != "empty")
        return false;
    if (currentVersion.length == 0)
        return true;
    const stored = row.peek!(Nullable!string)(1);
    return !stored.isNull && stored.get == currentVersion;
}

/** Return whether every physical blob has current MediaInfo status.
 *
 * Params:
 *     db = Open repository database.
 *     currentVersion = Runtime MediaInfo version; must not be empty.
 * Returns: `true` when no physical blob lacks a matching media-info status.
 */
package bool allMediaInfoCurrent(ref Database db, string currentVersion)
{
    if (currentVersion.length == 0)
        return false;
    auto result = db.execute("SELECT count(*) FROM blobs b WHERE "
        ~ "EXISTS (SELECT 1 FROM file_refs f WHERE f.blob_id = b.id "
        ~ "AND NOT (" ~ isVirtualFileReferenceSql("f.relative_path") ~ ")) "
        ~ "AND NOT EXISTS (SELECT 1 FROM metadata_status ms WHERE "
        ~ "ms.blob_id = b.id AND ms.metadata_kind = 'media_info' "
        ~ "AND ms.state IN ('completed', 'empty') "
        ~ "AND ms.extractor_version = ?)", currentVersion);
    return result.empty || result.front.peek!long(0) == 0;
}

/** Return whether a stored archive index matches the current extractor version.
 *
 * Params:
 *     db = Open repository database.
 *     blobId = Stable repository ID of the container blob.
 *     requireDeep = Whether the index must come from a deep scan.
 * Returns: `true` when no re-index is needed for the requested depth.
 */
package bool archiveIndexCurrent(ref Database db, long blobId, bool requireDeep)
{
    auto result = db.execute("SELECT state, extractor_version FROM metadata_status "
        ~ "WHERE blob_id = ? AND metadata_kind = 'archives'", blobId);
    if (result.empty)
        return false;
    auto row = result.front;
    const auto state = row.peek!string(0);
    if (state == "not_archive")
        return true;
    if (state != "completed" && state != "empty")
        return false;
    const auto extractor = row.peek!(Nullable!string)(1);
    if (extractor.isNull
        || !extractor.get.startsWith(archiveIndexVersion ~ ":"))
        return false;
    return !requireDeep || extractor.get.endsWith(":deep");
}

/** Map whether extracted data exists to its metadata status value.
 *
 * Params:
 *     hasData = Whether the extractor produced any data.
 * Returns: `completed` when data exists, otherwise `empty`.
 */
package string metadataState(bool hasData)
{
    return hasData ? "completed" : "empty";
}

/** Replace the stored media streams and signature of a blob.
 *
 * Existing rows for the blob are deleted first. A null or empty signature only
 * clears the rows.
 *
 * Params:
 *     db = Open repository database.
 *     blobId = Stable repository ID of the blob.
 *     info = Extracted media information, or null.
 */
package void persistMediaInfo(ref Database db, long blobId, MediaInfoSig info,
    string extractorVersion = "")
{
    db.execute("DELETE FROM media_image_streams WHERE blob_id = ?", blobId);
    db.execute("DELETE FROM media_video_streams WHERE blob_id = ?", blobId);
    db.execute("DELETE FROM media_audio_streams WHERE blob_id = ?", blobId);
    db.execute("DELETE FROM media_text_streams WHERE blob_id = ?", blobId);
    db.execute("DELETE FROM media_signatures WHERE blob_id = ?", blobId);
    if (info is null || info.empty)
        return;

    Nullable!string extractorVersionValue;
    if (extractorVersion.length > 0)
        extractorVersionValue = extractorVersion;
    db.execute("INSERT INTO media_signatures "
        ~ "(blob_id, extractor_version, scanned_at) VALUES (?, ?, ?)",
        blobId, extractorVersionValue, currentTimestamp());
    foreach (stream; info.imageStreams)
        db.execute("INSERT INTO media_image_streams "
            ~ "(blob_id, stream_index, format, width, height) "
            ~ "VALUES (?, ?, ?, ?, ?)", blobId, stream.index, stream.format,
            cast(long) stream.width, cast(long) stream.height);
    foreach (stream; info.videoStreams)
        db.execute("INSERT INTO media_video_streams "
            ~ "(blob_id, stream_index, language, format, width, height, "
            ~ "frame_rate, bit_rate, duration) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)",
            blobId, stream.index, stream.language, stream.format,
            cast(long) stream.width, cast(long) stream.height, stream.frameRate,
            cast(long) stream.bitRate, stream.duration);
    foreach (stream; info.audioStreams)
        db.execute("INSERT INTO media_audio_streams "
            ~ "(blob_id, stream_index, language, format, channels, bit_rate, "
            ~ "duration) VALUES (?, ?, ?, ?, ?, ?, ?)", blobId, stream.index,
            stream.language, stream.format, cast(long) stream.channels,
            cast(long) stream.bitRate, stream.duration);
    foreach (stream; info.textStreams)
        db.execute("INSERT INTO media_text_streams "
            ~ "(blob_id, stream_index, language, format, frame_rate, bit_rate, "
            ~ "duration) VALUES (?, ?, ?, ?, ?, ?, ?)", blobId, stream.index,
            stream.language, stream.format, stream.frameRate,
            cast(long) stream.bitRate, stream.duration);
}

/** Rewrite the archive member references and index status of a container blob.
 *
 * A null `entries` slice removes all member references for the container and
 * deletes its archive status. Otherwise member blobs and file references are
 * created or updated, stale descendants are removed, and the archive metadata
 * status records the extractor version and scan depth.
 *
 * Params:
 *     db = Open repository database.
 *     blobId = Stable repository ID of the container blob.
 *     entries = Extracted archive entries, or null when not an archive.
 *     deepScanned = Whether entry checksums were calculated by a deep scan.
 *     summary = Counters updated for member metadata.
 *     partial = Mark the index as resumable instead of complete.
 *     resumeCursor = Next descriptor index for a partial index.
 *     preserveExisting = Keep previously stored members that are not in
 *         `entries`; used when a resumed scan only reports new members.
 *     mediaInfoVersion = MediaInfo runtime version stamped on member media
 *         results; empty derives it from the runtime.
 * Throws: `Exception` when nested archive indexing exceeds the depth limit.
 */
package void persistArchives(ref Database db, long blobId, ArchiveSpec[] entries,
    bool deepScanned, ref MetadataSummary summary, bool partial = false,
    size_t resumeCursor = 0, bool preserveExisting = false,
    string mediaInfoVersion = "")
{
    if (mediaInfoVersion.length == 0)
        mediaInfoVersion = mediaInfoRuntimeVersion();
    if (entries is null)
    {
        string[] containerPaths;
        foreach (row; db.execute("SELECT relative_path FROM file_refs "
            ~ "WHERE blob_id = ?", blobId))
            containerPaths ~= row.peek!string(0).idup;
        foreach (path; containerPaths)
        {
            const auto prefix = path ~ archivePathSeparator();
            long[] staleIds;
            foreach (row; db.execute("SELECT id FROM file_refs WHERE "
                ~ "substr(relative_path, 1, ?) = ?",
                cast(long) prefix.length, prefix))
                staleIds ~= row.peek!long(0);
            foreach (staleId; staleIds)
                db.execute("DELETE FROM file_refs WHERE id = ?", staleId);
        }
        db.execute("DELETE FROM metadata_status WHERE blob_id = ? "
            ~ "AND metadata_kind = 'archives'", blobId);
        return;
    }

    VirtualContainerReference[] containers;
    foreach (row; db.execute("SELECT directory_id, relative_path, exists_on_disk, "
        ~ "last_seen_at FROM file_refs WHERE blob_id = ? ORDER BY relative_path",
        blobId))
    {
        VirtualContainerReference container;
        container.directoryId = row.peek!(Nullable!long)(0);
        container.relativePath = row.peek!string(1).idup;
        container.existsOnDisk = row.peek!long(2) != 0;
        const auto lastSeen = row.peek!(Nullable!string)(3);
        container.lastSeenAt = lastSeen.isNull ? "" : lastSeen.get.idup;
        containers ~= container;
    }
    if (containers.length == 0)
        return;

    const bool preserveDeep = !partial && !deepScanned
        && archiveIndexCurrent(db, blobId, true);
    bool[string] desiredPaths;
    bool[long] persistedMemberFileTypes;
    bool[long] persistedMemberMedia;

    long memberBlobIdFor(ArchiveSpec entry, string memberPath,
        bool preserveMember)
    {
        auto existing = db.execute("SELECT f.blob_id, b.file_size, b.md5, "
            ~ "b.sha1, b.xxh64 FROM file_refs f JOIN blobs b ON b.id = f.blob_id "
            ~ "WHERE f.relative_path = ?", memberPath);
        auto md5 = checksumBlob(entry.checkSums.md5sum_b64);
        auto sha1 = checksumBlob(entry.checkSums.sha1sum_b64);
        auto xxh64 = checksumBlob(entry.checkSums.xxh64sum_b64);
        /* Corrupt or truncated digests must not be trusted, otherwise the
         * content row lookup fails and a blob_id of 0 would be written. */
        if (hasValidDigests(md5, sha1, xxh64))
        {
            const auto existingId = ensureArchiveMemberBlob(db,
                cast(long) entry.fileSize, md5, sha1, xxh64);
            if (existingId != 0)
                return existingId;
        }
        if (!existing.empty)
        {
            auto row = existing.front;
            const auto oldMd5 = row.peek!(Nullable!Blob)(2);
            const auto oldSha1 = row.peek!(Nullable!Blob)(3);
            const auto oldXxh64 = row.peek!(Nullable!Blob)(4);
            if (row.peek!long(1) == cast(long) entry.fileSize
                && (preserveMember || (!oldMd5.isNull && !oldSha1.isNull
                    && !oldXxh64.isNull)))
                return row.peek!long(0);
        }
        db.execute("INSERT INTO blobs (file_size, md5, sha1, xxh64) "
            ~ "VALUES (?, ?, ?, ?)", cast(long) entry.fileSize,
            md5, sha1, xxh64);
        return db.lastInsertRowid;
    }

    void writeMember(string memberPath, long memberBlobId,
        VirtualContainerReference container, string modifiedAt)
    {
        Nullable!string modified;
        if (modifiedAt.length > 0)
            modified = Nullable!string(modifiedAt);
        Nullable!string lastSeen;
        if (container.lastSeenAt.length > 0)
            lastSeen = Nullable!string(container.lastSeenAt);
        db.execute("INSERT INTO file_refs (blob_id, directory_id, relative_path, "
            ~ "time_last_modified, exists_on_disk, last_seen_at) "
            ~ "VALUES (?, ?, ?, ?, ?, ?) ON CONFLICT(relative_path) DO UPDATE SET "
            ~ "blob_id = excluded.blob_id, directory_id = excluded.directory_id, "
            ~ "time_last_modified = excluded.time_last_modified, "
            ~ "exists_on_disk = excluded.exists_on_disk, "
            ~ "last_seen_at = excluded.last_seen_at", memberBlobId,
            container.directoryId, memberPath, modified,
            container.existsOnDisk ? 1 : 0, lastSeen);
        desiredPaths[memberPath] = true;
    }

    void writeEntries(VirtualContainerReference parent, ArchiveSpec[] children,
        size_t depth, bool preserveContainerDeep)
    {
        enforce(depth < 32, "Nested archive indexing exceeds the maximum depth.");
        size_t[string] pathCounts;
        foreach (entry; children)
        {
            if (entry is null)
                continue;
            bool safe;
            bool isDirectory;
            const auto path = normalizeArchiveEntryPath(entry.fileName, safe,
                isDirectory);
            if (safe && !isDirectory)
                pathCounts[path] = pathCounts.get(path, 0) + 1;
        }

        size_t[string] occurrences;
        foreach (entryIndex, entry; children)
        {
            if (entry is null)
                continue;
            bool safe;
            bool isDirectory;
            const auto path = normalizeArchiveEntryPath(entry.fileName, safe,
                isDirectory);
            if (!safe || isDirectory)
                continue;
            auto occurrence = entry.hasIndexIdentity ? entry.occurrence
                : occurrences.get(path, 0);
            occurrences[path] = occurrence + 1;
            entry.entryIndex = entryIndex;
            entry.occurrence = occurrence;
            entry.hasIndexIdentity = true;
            const auto memberPath = appendArchiveVirtualPath(parent.relativePath,
                path, pathCounts.get(path, 0) > 1 || occurrence > 0
                    ? occurrence : size_t.max);
            entry.fileName = path;
            bool preserveMemberDeep;
            if (!deepScanned)
            {
                auto existingMember = db.execute("SELECT blob_id FROM file_refs "
                    ~ "WHERE relative_path = ?", memberPath);
                if (!existingMember.empty)
                    preserveMemberDeep = archiveIndexCurrent(db,
                        existingMember.front.peek!long(0), true);
            }
            auto memberBlobId = memberBlobIdFor(entry, memberPath,
                preserveContainerDeep || preserveMemberDeep);
            entry.contentBlobId = memberBlobId;
            entry.contentIdentity = "";
            writeMember(memberPath, memberBlobId, parent,
                entry.timeLastModified);
            if (entry.fileType.length > 0)
            {
                db.execute("UPDATE blobs SET file_type = ? WHERE id = ?",
                    entry.fileType, memberBlobId);
                setMetadataStatus(db, memberBlobId, "file_type", "completed", "");
                if (memberBlobId !in persistedMemberFileTypes)
                {
                    persistedMemberFileTypes[memberBlobId] = true;
                    ++summary.fileTypesUpdated;
                }
            }
            if (entry.mediaInfoSig !is null)
            {
                persistMediaInfo(db, memberBlobId, entry.mediaInfoSig,
                    mediaInfoVersion);
                setMediaInfoStatus(db, memberBlobId,
                    metadataState(!entry.mediaInfoSig.empty), "",
                    mediaInfoVersion);
                if (!entry.mediaInfoSig.empty && memberBlobId !in persistedMemberMedia)
                {
                    persistedMemberMedia[memberBlobId] = true;
                    ++summary.mediaInfoUpdated;
                }
            }
            if (entry.archivePassword.length > 0)
                persistArchivePassword(db, memberBlobId, entry.archivePassword);

            if (entry.nestedEntries !is null)
            {
                VirtualContainerReference nested;
                nested.directoryId = parent.directoryId;
                nested.relativePath = memberPath;
                nested.existsOnDisk = parent.existsOnDisk;
                nested.lastSeenAt = parent.lastSeenAt;
                writeEntries(nested, entry.nestedEntries,
                    depth + 1, !deepScanned
                        && archiveIndexCurrent(db, memberBlobId, true));
            }
            else if (preserveContainerDeep || preserveMemberDeep)
            {
                const auto descendantPrefix = memberPath
                    ~ archivePathSeparator();
                foreach (row; db.execute("SELECT relative_path FROM file_refs "
                    ~ "WHERE substr(relative_path, 1, ?) = ?",
                    cast(long) descendantPrefix.length, descendantPrefix))
                    desiredPaths[row.peek!string(0)] = true;
            }
        }
    }

    foreach (container; containers)
        writeEntries(container, entries, 0, preserveDeep);

    if (!partial && !preserveExisting)
        foreach (container; containers)
        {
            const auto descendantPrefix = container.relativePath
                ~ archivePathSeparator();
            long[] staleIds;
            foreach (row; db.execute("SELECT id, relative_path FROM file_refs "
                ~ "WHERE substr(relative_path, 1, ?) = ?",
                cast(long) descendantPrefix.length, descendantPrefix))
                if (row.peek!string(1) !in desiredPaths)
                    staleIds ~= row.peek!long(0);
            foreach (staleId; staleIds)
                db.execute("DELETE FROM file_refs WHERE id = ?", staleId);
        }

    string extractorVersion;
    string state;
    if (partial)
    {
        extractorVersion = archiveIndexVersion ~ ":partial:"
            ~ resumeCursor.to!string;
        state = "partial";
    }
    else
    {
        extractorVersion = archiveIndexVersion
            ~ (deepScanned || preserveDeep ? ":deep" : ":shallow");
        state = entries.length == 0 ? "empty" : "completed";
    }
    db.execute("INSERT INTO metadata_status (blob_id, metadata_kind, state, "
        ~ "extractor_version, scanned_at, error_message) VALUES (?, 'archives', "
        ~ "?, ?, ?, NULL) ON CONFLICT(blob_id, metadata_kind) DO UPDATE SET "
        ~ "state = excluded.state, extractor_version = excluded.extractor_version, "
        ~ "scanned_at = excluded.scanned_at, error_message = NULL", blobId, state,
        extractorVersion, currentTimestamp());
}

/** Store or remove the archive password of a blob.
 *
 * An empty password deletes the stored password.
 *
 * Params:
 *     db = Open repository database.
 *     blobId = Stable repository ID of the blob.
 *     password = Password to store, or an empty string to remove it.
 */
package void persistArchivePassword(ref Database db, long blobId, string password)
{
    if (password.length == 0)
    {
        db.execute("DELETE FROM archive_passwords WHERE blob_id = ?", blobId);
        return;
    }
    db.execute("INSERT INTO archive_passwords (blob_id, password) VALUES (?, ?) "
        ~ "ON CONFLICT(blob_id) DO UPDATE SET password = excluded.password",
        blobId, password);
}

/** Replace the stored torrent metadata of a blob.
 *
 * Existing torrent rows are deleted first. A null or empty value only clears
 * the rows.
 *
 * Params:
 *     db = Open repository database.
 *     blobId = Stable repository ID of the torrent blob.
 *     info = Parsed torrent information, or null.
 */
package void persistTorrentInfo(ref Database db, long blobId, TorrentInfo info)
{
    db.execute("DELETE FROM torrent_files WHERE torrent_blob_id = ?", blobId);
    db.execute("DELETE FROM torrent_info WHERE blob_id = ?", blobId);
    if (info is null || info.empty)
        return;

    db.execute("INSERT INTO torrent_info "
        ~ "(blob_id, name, magnet_uri, total_size, is_multi_file, "
        ~ "info_hash_hex, announce, piece_length, pieces_count) "
        ~ "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)", blobId, info.name,
        info.magnetURI, cast(long) info.totalSize, info.isMultiFile ? 1 : 0,
        info.infoHashHex, info.announce, cast(long) info.pieceLength,
        cast(long) info.piecesCount);
    foreach (index, entry; info.files)
    {
        if (entry is null)
            continue;
        db.execute("INSERT INTO torrent_files "
            ~ "(torrent_blob_id, file_index, relative_path, file_size) "
            ~ "VALUES (?, ?, ?, ?)", blobId, cast(long) index,
            entry.path.join("/"), cast(long) entry.length);
    }
}

/** Decode a base64 checksum digest, treating malformed input as missing.
 *
 * Params:
 *     value = Base64-encoded digest, or an empty string.
 * Returns: The decoded digest, or a null `Nullable!Blob` when the input is
 *     empty or not valid base64.
 */
package Nullable!Blob checksumBlob(string value)
{
    Nullable!Blob result;
    if (value.length > 0)
    {
        import std.base64 : Base64, Base64Exception;
        try
            result = cast(Blob) Base64.decode(value);
        catch (Base64Exception)
        {
            /* Treat malformed base64 like a missing digest. */
        }
    }
    return result;
}

/** Return whether all three digests are present and have their expected length.
 *
 * Params:
 *     md5 = Optional MD5 digest; must be 16 bytes.
 *     sha1 = Optional SHA1 digest; must be 20 bytes.
 *     xxh64 = Optional XXH64 digest; must be 8 bytes.
 * Returns: `true` only when every digest is present and correctly sized.
 */
package bool hasValidDigests(Nullable!Blob md5, Nullable!Blob sha1,
    Nullable!Blob xxh64)
{
    return !md5.isNull && !sha1.isNull && !xxh64.isNull
        && md5.get.length == 16 && sha1.get.length == 20
        && xxh64.get.length == 8;
}

/** Return the current local time in ISO extended format for database columns.
 *
 * Returns: Timestamp formatted with `std.datetime`'s ISO extended string form.
 */
package string currentTimestamp()
{
    import std.datetime.systime : Clock;
    return Clock.currTime.toISOExtString;
}
