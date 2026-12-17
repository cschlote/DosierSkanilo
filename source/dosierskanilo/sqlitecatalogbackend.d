/** SQLite repository adapter for the storage-neutral catalog contract.
 *
 * Authors: Carsten Schlote, schlote@vahanus.net
 * Copyright: Carsten Schlote, licensed under GPL-3.0-only
 * License: GPL-3.0-only
 */
module dosierskanilo.sqlitecatalogbackend;

import core.time : MonoTime;
import dosierskanilo.logging : logLineVerbose;
import std.algorithm.searching : canFind, startsWith;
import std.algorithm.sorting : sort;
import std.base64 : Base64;
import std.conv : to;
import std.exception : enforce;
import std.path : absolutePath, baseName, buildNormalizedPath, buildPath;
import std.string : split;
import std.uuid : randomUUID;

import dosierarkivo.archive : archiveDisplayBaseName, archivePathSeparator,
    parseArchiveVirtualPath;
import dosierskanilo.catalogbackend;
import dosierskanilo.catalogstatus : CatalogStatus, CatalogStatusProvider;
import dosierskanilo.membercontentcache : MemberContentLease;
import dosierskanilo.membercontentcache : MemberContentCancelledException;
import dosierskanilo.memberextraction : ArchiveExtractionStep,
    extractArchiveMember;
import dosierskanilo.model.checksums : CheckSums;
import dosierskanilo.model.filespec : FileSpec;
import dosierskanilo.model.namedbinaryblob : DATA_CLASS_VERSION5, NamedBinaryBlob,
    NamedBinaryBlobCatalog;
import dosierskanilo.operationrunner;
import dosierskanilo.operations : AnalysisOperationRequest,
    MetadataOperationRequest, OperationControl, OperationKind, OperationPhase,
    OperationProgress, OperationResult, OperationState, OperationStorageMode,
    OperationTarget, ScanOperationRequest;
import dosierskanilo.repository;
import dosierskanilo.repository.types : JsonExportOptions,
    RepositoryArchiveQuery, RepositoryBlobPage, RepositoryDirectoryQuery,
    RepositoryFile, RepositoryFileCursor, RepositoryFileQuery,
    RepositoryFileSortOrder, RepositoryQueryOptions, RepositoryTorrentQuery;
import dosierskanilo.jsoncatalogbackend : JsonCatalogBackendFactory;
import dosierskanilo.service.jsonoperations : commitJsonCatalog;
import dosierskanilo.sqlitebackendcore : SqliteBackendCore;
import dosierskanilo.sqlitebackendqueries : SqliteBackendQueries;
import dosierskanilo.sqlitebackendcontent : SqliteBackendContent;
import dosierskanilo.sqlitebackendarchive : SqliteBackendArchive;
import dosierskanilo.sqlitebackendtransfer : SqliteBackendTransfer;

/// Default page size used for internal repository pagination walks.
package enum size_t catalogPageSize = 250;

/** Resolved container state for an archive reference, independent of its token. */
package struct ArchiveContainerSource
{
    long contentBlobId; /// Content blob holding the container archive, or zero.
    long directoryId; /// Repository directory that contains the physical file.
    CatalogReferenceAvailability availability; /// Availability of the physical file.
    string identity; /// Compact container identity (`p<id>` plus entry chain).
}

/** SQLite-backed adapter over the public repository facade. */
final class SqliteCatalogBackend : CatalogBackend, CatalogStatusProvider
{
private:
    /// Canonical repository target this backend was opened with.
    OperationTarget backendTarget;
    /// Random per-instance token that scopes all issued identities.
    string sourceToken;
    /// Whether `close` has released this backend's repository resources.
    bool closed;
    /// Lazily opened read connection reused across calls.
    Repository cachedRepository;

public:
    mixin SqliteBackendCore;
    mixin SqliteBackendQueries;
    mixin SqliteBackendContent;
    mixin SqliteBackendArchive;
    mixin SqliteBackendTransfer;
}

/** Explicit factory for SQLite repository targets. */
final class SqliteCatalogBackendFactory : CatalogBackendFactory
{
    /** Open a SQLite backend for a repository target.
     *
     * Params:
     *     target = Repository target to open.
     * Returns: A new backend bound to the repository.
     * Throws: `CatalogBackendException` with `invalidTarget` for non-repository
     *     targets.
     */
    override CatalogBackend open(OperationTarget target)
    {
        if (target.mode != OperationStorageMode.repository)
            throw new CatalogBackendException(
                CatalogBackendErrorCode.invalidTarget,
                "SqliteCatalogBackendFactory only opens repository targets.");
        return new SqliteCatalogBackend(target);
    }
}

/** Default factory routing explicit JSON and repository targets to adapters. */
final class DefaultCatalogBackendFactory : CatalogBackendFactory
{
    /// Factory used for JSON catalog targets.
    private JsonCatalogBackendFactory jsonFactory;
    /// Factory used for SQLite repository targets.
    private SqliteCatalogBackendFactory sqliteFactory;

    /// Create the JSON and SQLite factories used for target routing.
    this()
    {
        jsonFactory = new JsonCatalogBackendFactory();
        sqliteFactory = new SqliteCatalogBackendFactory();
    }

    /** Route an explicit target to the matching JSON or SQLite factory.
     *
     * Params:
     *     target = Target whose storage mode selects the adapter.
     * Returns: The backend opened by the selected factory.
     * Throws: `CatalogBackendException` for errors from the selected factory.
     */
    override CatalogBackend open(OperationTarget target)
    {
        final switch (target.mode)
        {
        case OperationStorageMode.jsonCatalog:
            return jsonFactory.open(target);
        case OperationStorageMode.repository:
            return sqliteFactory.open(target);
        }
    }
}
