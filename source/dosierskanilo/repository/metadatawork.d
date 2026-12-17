/** SQLite repository metadata worker jobs and operation progress helpers.
 *
 * Per-blob metadata work items, worker execution, and progress/cancellation helpers.
 *
 * Authors: Carsten Schlote, schlote@vahanus.net
 * Copyright: Carsten Schlote, licensed under GPL-3.0-only
 * License: GPL-3.0-only
 */
module dosierskanilo.repository.metadatawork;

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

/** One per-blob metadata job executed by a worker. */
package class MetadataWorkItem
{
    /// Stable repository ID of the blob to inspect.
    long blobId;
    /// Loaded blob carrying extraction results.
    NamedBinaryBlob blob;
    /// Scan options shared by the whole run.
    MetadataScanOptions options;
    /// Operation control for reporting and cancellation, or null when uncontrolled.
    OperationControl control;
    /// Shared cancellation flag mirrored from the operation control.
    shared(bool)* cancellationFlag;
    /// Whether at least one selected job was attempted for this item.
    bool executed;
    /// Whether cancellation skipped this item before any job completed.
    bool cancelled;
    /// Whether the checksum job finished and may be persisted.
    bool checksumsDone;
    /// Whether the file-type job finished and may be persisted.
    bool fileTypeDone;
    /// Whether the media-info job finished and may be persisted.
    bool mediaInfoDone;
    /// Whether the archive job finished and may be persisted.
    bool archivesDone;
    /// Whether the persisted archive index is a resumable partial index.
    bool archivesPartial;
    /// Whether the archive scan continued an existing partial index.
    bool archivesResumed;
    /// Whether the torrent job finished and may be persisted.
    bool torrentsDone;
    /// Operation ID included in reported progress events.
    ulong operationId;
    /// Number of blobs completed before this item, used for progress.
    ulong progressCompleted;
    /// Total number of blobs in the run, used for progress.
    ulong progressTotal;
    /// Whether checksums should be calculated for this blob.
    bool doChecksums;
    /// Whether the file type should be detected for this blob.
    bool doFileType;
    /// Whether media information should be extracted for this blob.
    bool doMediaInfo;
    /// Whether the stored MediaInfo result predates the current runtime version.
    bool mediaInfoStale;
    /// MediaInfo runtime version stamped on completed media-info work.
    string mediaInfoVersion;
    /// Whether archive contents should be indexed for this blob.
    bool doArchives;
    /// Whether torrent metadata should be parsed for this blob.
    bool doTorrents;
    /// Error message per metadata kind; absent when that job succeeded.
    string[string] errors;
}

/** Report progress for one metadata work item.
 *
 * Does nothing when the item has no operation control.
 *
 * Params:
 *     item = work item whose progress counters are reported.
 *     phase = metadata phase currently running.
 *     subtaskCompleted = completed units of the optional subtask.
 *     subtaskTotal = total units of the optional subtask.
 *     subtaskTotalKnown = whether `subtaskTotal` is meaningful.
 *     subtaskUnit = unit name for the subtask, for example `bytes`.
 */
package void reportMetadataWorkProgress(MetadataWorkItem item,
    OperationPhase phase, ulong subtaskCompleted = 0,
    ulong subtaskTotal = 0, bool subtaskTotalKnown = false,
    string subtaskUnit = "")
{
    if (item.control is null)
        return;
    OperationProgress progress;
    progress.operationId = item.operationId;
    progress.operation = OperationKind.metadata;
    progress.state = OperationState.running;
    progress.phase = phase;
    progress.completed = item.progressCompleted;
    progress.total = item.progressTotal;
    progress.totalKnown = true;
    progress.subtaskCompleted = subtaskCompleted;
    progress.subtaskTotal = subtaskTotal;
    progress.subtaskTotalKnown = subtaskTotalKnown;
    progress.subtaskUnit = subtaskUnit;
    progress.path = item.blob.getFirstFileName();
    progress.message = "Processing metadata.";
    item.control.report(progress);
}

/** Run the metadata jobs selected for one work item.
 *
 * Failures are recorded in `item.errors` per metadata kind; operation callback
 * exceptions are rethrown so cancellation and pause requests propagate.
 *
 * Params:
 *     item = work item naming the blob and the selected jobs.
 */
package void runMetadataWork(MetadataWorkItem item)
{
    bool cancelled()
    {
        return item.cancellationFlag !is null
            && atomicLoad(*item.cancellationFlag);
    }

    if (cancelled())
    {
        item.cancelled = true;
        return;
    }

    void attempt(string kind, void delegate() action)
    {
        try
            action();
        catch (OperationCallbackException ex)
            throw ex;
        catch (Exception ex)
        {
            if (cancelled())
            {
                item.cancelled = true;
                return;
            }
            item.errors[kind] = ex.msg;
        }
    }

    if (item.doChecksums)
    {
        reportMetadataWorkProgress(item, OperationPhase.checksums);
        if (cancelled())
        {
            item.cancelled = true;
            return;
        }
        item.executed = true;
        ProgressCallBack checksumProgress;
        if (item.control !is null)
        {
            checksumProgress.contextual = (size_t completed, size_t total) {
                reportMetadataWorkProgress(item, OperationPhase.checksums,
                    completed, total, true, "bytes");
            };
        }
        attempt("checksums", {
            if (item.control is null)
                updateDigests(item.blob);
            else
                updateDigests(item.blob, null, &checksumProgress);
        });
        item.checksumsDone = !item.cancelled;
    }
    if (cancelled())
        return;
    if (item.doFileType)
    {
        reportMetadataWorkProgress(item, OperationPhase.fileTypes);
        if (cancelled())
            return;
        item.executed = true;
        attempt("file_type", { updateFileType(item.blob); });
        item.fileTypeDone = !item.cancelled;
    }
    if (cancelled())
        return;
    if (item.doMediaInfo)
    {
        reportMetadataWorkProgress(item, OperationPhase.mediaInfo);
        if (cancelled())
            return;
        item.executed = true;
        attempt("media_info", {
            updateMediaInfo(item.blob,
                item.options.rescan || item.mediaInfoStale);
        });
        item.mediaInfoDone = !item.cancelled;
    }
    if (cancelled())
        return;
    if (item.doArchives)
    {
        reportMetadataWorkProgress(item, OperationPhase.archives);
        if (cancelled())
        {
            if (!item.executed)
                item.cancelled = true;
            return;
        }
        item.executed = true;
        ProgressCallBack archiveProgress;
        if (item.control !is null)
        {
            archiveProgress.contextual = (size_t completed, size_t total) {
                reportMetadataWorkProgress(item, OperationPhase.archives,
                    completed, total, true, "entries");
            };
        }
        try
        {
            updateArchives(item.blob, item.options.archiveRescan(),
                item.options.deepArchiveScan, item.cancellationFlag,
                item.control is null ? null : &archiveProgress,
                item.options.archivePasswordCallback, 0, 8, "", null,
                item.options.detectFileTypes, item.options.extractMediaInfo,
                item.options.archiveBulkMode,
                item.options.archiveChunkBytes);
            item.archivesResumed = item.blob.archiveScanResumed;
            item.archivesDone = true;
        }
        catch (ArchiveScanCancelledException)
        {
            /* Completed members are a resumable partial index. A cancellation
             * before the first member leaves the archive pending instead. */
            item.archivesResumed = item.blob.archiveScanResumed;
            item.archivesPartial = item.blob.archiveScanCursor > 0;
            item.archivesDone = item.archivesPartial;
            item.cancelled = true;
        }
        catch (OperationCallbackException ex)
            throw ex;
        catch (Exception ex)
        {
            if (cancelled())
            {
                item.cancelled = true;
                item.archivesDone = false;
            }
            else
            {
                item.errors["archives"] = ex.msg;
                item.archivesDone = true;
            }
        }
    }
    if (cancelled())
        return;
    if (item.doTorrents)
    {
        reportMetadataWorkProgress(item, OperationPhase.torrents);
        if (cancelled())
            return;
        item.executed = true;
        attempt("torrents", { updateTorrentInfo(item.blob, item.options.rescan); });
        item.torrentsDone = !item.cancelled;
    }
}

/** Return whether the work item has at least one finished metadata job.
 *
 * Jobs skipped by cancellation are not persisted.
 *
 * Params:
 *     item = work item to inspect.
 * Returns: `true` when any metadata kind finished for the blob.
 */
package bool hasFinishedMetadataWork(MetadataWorkItem item)
{
    return (item.doChecksums && item.checksumsDone)
        || (item.doFileType && item.fileTypeDone)
        || (item.doMediaInfo && item.mediaInfoDone)
        || (item.doArchives && item.archivesDone)
        || (item.doTorrents && item.torrentsDone);
}

/** Run one metadata batch sequentially or on a bounded worker pool.
 *
 * Params:
 *     items = work items to execute.
 *     threads = worker count; values of one or less run serially.
 */
package void runControlledMetadataBatch(MetadataWorkItem[] items, size_t threads)
{
    if (threads <= 1)
    {
        foreach (item; items)
            runMetadataWork(item);
        return;
    }

    TaskPool pool = new TaskPool(threads);
    Task!(runMetadataWork, MetadataWorkItem)*[] tasks;
    try
    {
        foreach (item; items)
        {
            auto worker = task!runMetadataWork(item);
            tasks ~= worker;
            pool.put(worker);
        }
        foreach (worker; tasks)
            worker.workForce();
    }
    finally
    {
        pool.finish(true);
        pool.stop();
    }
}

/** Return the metadata phases selected by the scan options, in run order.
 *
 * Params:
 *     options = scan options describing the selected metadata jobs.
 * Returns: Selected phases; empty when no metadata job is enabled.
 */
package OperationPhase[] metadataPhases(MetadataScanOptions options)
{
    OperationPhase[] phases;
    if (options.calculateChecksums) phases ~= OperationPhase.checksums;
    if (options.detectFileTypes) phases ~= OperationPhase.fileTypes;
    if (options.extractMediaInfo) phases ~= OperationPhase.mediaInfo;
    if (options.scanArchives) phases ~= OperationPhase.archives;
    if (options.scanTorrents) phases ~= OperationPhase.torrents;
    return phases;
}

/** Report metadata progress and honor cancellation and pause requests.
 *
 * Params:
 *     control = operation control, or null for an uncontrolled run.
 *     operationId = ID included in the progress event.
 *     phase = metadata phase being reported.
 *     completed = number of blobs completed so far.
 *     total = total number of blobs.
 *     path = path shown as the current progress context.
 * Returns: `false` when the run should stop, otherwise `true`.
 */
package bool reportMetadataProgress(OperationControl control, ulong operationId,
    OperationPhase phase, size_t completed, size_t total, string path)
{
    if (control is null)
        return true;
    if (control.cancellationRequested)
        return false;
    control.setPauseAvailable(true);
    OperationProgress progress;
    progress.operationId = operationId;
    progress.operation = OperationKind.metadata;
    progress.state = OperationState.running;
    progress.phase = phase;
    progress.completed = completed;
    progress.total = total;
    progress.totalKnown = true;
    progress.path = path;
    progress.message = phase == OperationPhase.discovering
        ? "Preparing metadata work." : "Metadata results committed for completed blobs.";
    control.report(progress);
    if (control.cancellationRequested)
        return false;
    if (!control.pauseAtCheckpoint(progress))
        return false;
    return !control.cancellationRequested;
}

/** Report progress after a batch has drained, before honoring pause or cancel.
 *
 * Params:
 *     control = operation control, or null for an uncontrolled run.
 *     operationId = ID included in the progress event.
 *     phase = phase to report at the checkpoint.
 *     completed = number of blobs completed so far.
 *     total = total number of blobs.
 *     path = path shown as the current progress context.
 * Returns: `false` when cancellation was requested, otherwise `true`.
 */
package bool checkpointMetadataProgress(OperationControl control,
    ulong operationId, OperationPhase phase, size_t completed, size_t total,
    string path)
{
    if (control is null)
        return true;
    if (control.cancellationRequested)
        return false;
    control.setPauseAvailable(true);
    OperationProgress progress;
    progress.operationId = operationId;
    progress.operation = OperationKind.metadata;
    progress.state = OperationState.running;
    progress.phase = phase;
    progress.completed = completed;
    progress.total = total;
    progress.totalKnown = true;
    progress.path = path;
    progress.message = "Metadata results committed for completed blobs.";
    return control.pauseAtCheckpoint(progress) && !control.cancellationRequested;
}
