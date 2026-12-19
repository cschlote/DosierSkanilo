/** SQLite repository metadata blob selection queries.
 *
 * Blob and archive selection queries used by repository metadata runs.
 *
 * Authors: Carsten Schlote, schlote@vahanus.net
 * Copyright: Carsten Schlote, licensed under GPL-3.0-only
 * License: GPL-3.0-only
 */
module dosierskanilo.repository.metadataselection;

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

/** Return blob IDs that have at least one non-virtual file reference.
 *
 * Params:
 *     db = Open repository database.
 *     filePath = Optional repository file path; empty selects every blob.
 * Returns: Distinct blob IDs ordered by ID.
 */
package long[] metadataBlobIds(ref Database db, string filePath)
{
    long[] blobIds;
    if (filePath.empty)
    {
        foreach (row; db.execute("SELECT DISTINCT b.id FROM blobs b "
            ~ "JOIN file_refs f ON f.blob_id = b.id WHERE "
            ~ "NOT (" ~ isVirtualFileReferenceSql("f.relative_path") ~ ") "
            ~ "ORDER BY b.id"))
            blobIds ~= row.peek!long(0);
    }
    else
    {
        const auto canonical = escapeArchiveVirtualPath(nativePathToStoragePath(filePath));
        foreach (row; db.execute("SELECT DISTINCT b.id FROM blobs b "
            ~ "JOIN file_refs f ON f.blob_id = b.id "
            ~ "WHERE f.relative_path = ? AND "
            ~ "NOT (" ~ isVirtualFileReferenceSql("f.relative_path") ~ ") "
            ~ "ORDER BY b.id", canonical))
            blobIds ~= row.peek!long(0);
    }
    return blobIds;
}

/** Return archive blobs that still need archive metadata work.
 *
 * Only known archive extensions are considered, and already-current shallow or
 * deep indexes are skipped unless a rescan is requested. This keeps resumed
 * deep scans from walking every non-archive blob in a large catalog.
 *
 * Params:
 *     db = Open repository database.
 *     filePath = Optional repository file path; empty selects all archives.
 *     requireDeep = Whether only deep indexes count as current.
 *     rescan = Include archives whose index is already current.
 *     limit = Maximum number of blobs, or zero for no limit.
 * Returns: Distinct blob IDs ordered by ID.
 */
package long[] metadataArchiveBlobIds(ref Database db, string filePath,
    bool requireDeep, bool rescan, size_t limit)
{
    string sql = "SELECT DISTINCT b.id FROM blobs b "
        ~ "JOIN file_refs f ON f.blob_id = b.id "
        ~ "LEFT JOIN metadata_status ms ON ms.blob_id = b.id "
        ~ "AND ms.metadata_kind = 'archives' WHERE "
        ~ "NOT (" ~ isVirtualFileReferenceSql("f.relative_path") ~ ")";
    if (!filePath.empty)
        sql ~= " AND f.relative_path = :path";
    else
        sql ~= " AND (lower(f.relative_path) LIKE '%.zip' "
            ~ "OR lower(f.relative_path) LIKE '%.tar' "
            ~ "OR lower(f.relative_path) LIKE '%.rar' "
            ~ "OR lower(f.relative_path) LIKE '%.7z')";
    if (!rescan)
        sql ~= " AND (ms.blob_id IS NULL "
            ~ "OR ms.state NOT IN ('completed','empty','not_archive') "
            ~ "OR ((ms.state = 'completed' OR ms.state = 'empty') "
            ~ "AND (ms.extractor_version IS NULL "
            ~ "OR ms.extractor_version NOT LIKE :version_prefix)) "
            ~ "OR (:require_deep = 1 "
            ~ "AND (ms.state = 'completed' OR ms.state = 'empty') "
            ~ "AND (ms.extractor_version IS NULL "
            ~ "OR ms.extractor_version NOT LIKE :deep_suffix)))";
    sql ~= " ORDER BY b.id";
    if (limit > 0)
        sql ~= " LIMIT :limit";

    auto statement = db.prepare(sql);
    if (!filePath.empty)
        statement.bind(":path", escapeArchiveVirtualPath(
            nativePathToStoragePath(filePath)));
    if (!rescan)
    {
        statement.bind(":version_prefix", archiveIndexVersion ~ ":%");
        statement.bind(":deep_suffix", "%:deep");
        statement.bind(":require_deep", requireDeep ? 1 : 0);
    }
    if (limit > 0)
        statement.bind(":limit", cast(long) limit);
    long[] ids;
    foreach (row; statement.execute())
        ids ~= row.peek!long(0);
    return ids;
}
