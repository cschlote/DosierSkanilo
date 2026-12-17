/** SQLite catalog backend core, lifecycle, status, and operation members.
 *
 * Members are mixed into `SqliteCatalogBackend`; see sqlitecatalogbackend.d.
 *
 * Authors: Carsten Schlote, schlote@vahanus.net
 * Copyright: Carsten Schlote, licensed under GPL-3.0-only
 * License: GPL-3.0-only
 */
module dosierskanilo.sqlitebackendcore;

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

import dosierskanilo.sqlitecatalogbackend : ArchiveContainerSource,
    catalogPageSize;

/** SQLite catalog backend core, lifecycle, status, and operation members. */
mixin template SqliteBackendCore()
{
        /** Open exactly one initialized SQLite repository target. */
        this(OperationTarget target)
        {
            validateTargetShape(target);
            string root;
            try
                root = Repository.findRoot(target.repositoryRoot);
            catch (Exception failure)
                throw new CatalogBackendException(CatalogBackendErrorCode.invalidTarget,
                    "Could not resolve SQLite repository target: " ~ failure.msg);
            if (root.length == 0)
                throw new CatalogBackendException(CatalogBackendErrorCode.invalidTarget,
                    "No DosierSkanilo repository found from: " ~ target.repositoryRoot);
            backendTarget = OperationTarget.repositoryTarget(canonicalPath(root));
            sourceToken = randomUUID().toString();
            try
                cachedRepository = Repository.open(backendTarget.repositoryRoot);
            catch (Exception failure)
                throw new CatalogBackendException(CatalogBackendErrorCode.backendFailure,
                    "Could not open SQLite repository: " ~ failure.msg);
        }

        /** Reject the document view; SQLite backends are transactional stores.
         *
         * Returns: Never returns; this adapter always throws.
         * Throws: `CatalogBackendException` with `unsupportedFeature`.
         */
        override CatalogDocument document()
        {
            throw new CatalogBackendException(
                CatalogBackendErrorCode.unsupportedFeature,
                "SQLite repositories have no in-memory document view.");
        }

        /** Return the canonical repository target selected at open time.
         *
         * Returns: The target stored for this backend instance.
         * Throws: `CatalogBackendException` with `closed`.
         */
        override OperationTarget target()
        {
            requireOpen();
            return backendTarget;
        }

        /** Return the repository source label and storage mode.
         *
         * Returns: Repository storage mode and the repository directory basename.
         * Throws: `CatalogBackendException` with `closed`.
         */
        override CatalogSourceInfo sourceInfo()
        {
            requireOpen();
            CatalogSourceInfo result;
            result.storageMode = OperationStorageMode.repository;
            result.displayName = baseName(backendTarget.repositoryRoot);
            return result;
        }

        /** Return repository-style metadata for CLI info output.
         *
         * Returns: The opened repository's info record.
         * Throws: `CatalogBackendException` with `closed` or `backendFailure`.
         */
        override RepositoryInfo repositoryInfo()
        {
            return withRepository((Repository repository) {
                return repository.info;
            });
        }

        /** Return aggregate counters for the SQLite repository.
         *
         * Returns: The repository status produced by one aggregate read.
         * Throws: `CatalogBackendException` with `closed` or `backendFailure`.
         */
        override CatalogStatus catalogStatus()
        {
            return withRepository((Repository repository) {
                return repository.catalogStatus();
            });
        }

        /** Return the capabilities advertised by the SQLite adapter.
         *
         * Returns: All supported operations and tree/detail/export features.
         * Throws: `CatalogBackendException` with `closed`.
         */
        override CatalogBackendCapabilities capabilities()
        {
            requireOpen();
            CatalogBackendCapabilities result;
            result.operations = [OperationKind.scan, OperationKind.metadata,
                OperationKind.analyze];
            result.supportsTreeQueries = true;
            result.supportsConcurrentReads = true;
            result.supportsReadsDuringMutation = true;
            result.supportsFilteredExport = true;
            result.supportsArchiveEntryQueries = true;
            result.supportsTorrentEntryQueries = true;
            result.supportsFirstClassArchiveReferences = true;
            result.persistence = CatalogPersistence.transactionalStore;
            return result;
        }

        /** Run a scan synchronously when its target matches this source.
         *
         * Params:
         *     request = Scan request including target and scan options.
         *     control = Cooperative operation control handle.
         * Returns: The operation result.
         * Throws: `CatalogBackendException` with `closed` or `invalidTarget`.
         */
        override OperationResult runOperation(ScanOperationRequest request,
            OperationControl control)
        {
            requireMatchingTarget(request.target);
            return dosierskanilo.operationrunner.runOperation(request, control);
        }

        /** Run metadata extraction synchronously when its target matches.
         *
         * Params:
         *     request = Metadata request including target and options.
         *     control = Cooperative operation control handle.
         * Returns: The operation result.
         * Throws: `CatalogBackendException` with `closed` or `invalidTarget`.
         */
        override OperationResult runOperation(MetadataOperationRequest request,
            OperationControl control)
        {
            requireMatchingTarget(request.target);
            return dosierskanilo.operationrunner.runOperation(request, control);
        }

        /** Run analysis synchronously when its target matches this source.
         *
         * Params:
         *     request = Analysis request including target and options.
         *     control = Cooperative operation control handle.
         * Returns: The operation result.
         * Throws: `CatalogBackendException` with `closed` or `invalidTarget`.
         */
        override OperationResult runOperation(AnalysisOperationRequest request,
            OperationControl control)
        {
            requireMatchingTarget(request.target);
            return dosierskanilo.operationrunner.runOperation(request, control);
        }

        /** Release the cached repository connection; repeated calls are harmless. */
        override void close()
        {
            if (closed)
                return;
            closed = true;
            if (cachedRepository !is null)
            {
                cachedRepository.close();
                cachedRepository = null;
            }
        }

        /** Reject calls made after this backend was closed.
         *
         * Throws: `CatalogBackendException` with `closed` when already closed.
         */
        void requireOpen() const
        {
            if (closed)
                throw new CatalogBackendException(CatalogBackendErrorCode.closed,
                    "SQLite catalog backend is closed.");
        }

        /** Require an operation target that names this repository.
         *
         * Params:
         *     request = Target supplied by the operation request.
         * Throws: `CatalogBackendException` with `closed` or `invalidTarget` when
         *     the shape or canonical root differs from the opened repository.
         */
        void requireMatchingTarget(OperationTarget request) const
        {
            requireOpen();
            if (request.mode != OperationStorageMode.repository
                || request.repositoryRoot.length == 0 || request.catalogPath.length > 0
                || request.filesystemRoot.length > 0)
                throw new CatalogBackendException(CatalogBackendErrorCode.invalidTarget,
                    "Operation target does not match the opened SQLite repository.");
            string root;
            try
                root = Repository.findRoot(request.repositoryRoot);
            catch (Exception)
            {
            }
            if (root.length == 0 || canonicalPath(root) != backendTarget.repositoryRoot)
                throw new CatalogBackendException(
                    CatalogBackendErrorCode.invalidTarget,
                    "Operation target does not match the opened SQLite repository.");
        }

        /** Run an action against the lazily opened, reused repository connection.
         *
         * The call is synchronized on this backend and rethrows typed backend
         * failures unchanged; other exceptions become `backendFailure`.
         *
         * Params:
         *     action = Callable receiving the open repository.
         * Returns: The action's return value.
         * Throws: `CatalogBackendException` with `closed` or `backendFailure`.
         */
        auto withRepository(F)(F action)
        {
            requireOpen();
            /* Reuse one read connection for the backend lifetime; paging through a
             * large catalog no longer reopens the database per page. */
            synchronized (this)
            {
                try
                {
                    if (cachedRepository is null)
                        cachedRepository = Repository.open(
                            backendTarget.repositoryRoot);
                    return action(cachedRepository);
                }
                catch (CatalogBackendException failure)
                    throw failure;
                catch (Exception failure)
                {
                    logLineVerbose("[backend] query failed: ", failure.msg);
                    throw new CatalogBackendException(
                        CatalogBackendErrorCode.backendFailure,
                        "SQLite catalog query failed: " ~ failure.msg);
                }
            }
        }

        /** Return an absolute normalized form of `path`.
         *
         * Params:
         *     path = Path to make absolute and normalize.
         * Returns: The absolute normalized path.
         */
        string canonicalPath(string path) const
        {
            return buildNormalizedPath(absolutePath(path));
        }

        /** Return the repository's last-update stamp used to bind cursors.
         *
         * Params:
         *     repository = Open repository to inspect.
         * Returns: The repository update timestamp.
         */
        string sourceVersion(Repository repository) const
        {
            return repository.info().updatedAt;
        }

        /** Build a source-scoped identity token for a positive database id.
         *
         * Params:
         *     kind = Identity kind (`content`, `directory`, or `reference`).
         *     id = Positive database row id.
         * Returns: The opaque identity token.
         * Throws: `CatalogBackendException` with `invalidIdentifier` when `id` is
         *     not positive.
         */
        string identityToken(string kind, long id) const
        {
            enforce(id > 0, new CatalogBackendException(
                CatalogBackendErrorCode.invalidIdentifier,
                "SQLite catalog identity must be positive."));
            return sourceToken ~ ":" ~ kind ~ ":" ~ id.to!string;
        }

        /** Parse a positive database id from a source-scoped identity token.
         *
         * Params:
         *     token = Opaque identity token.
         *     kind = Expected identity kind.
         * Returns: The decoded positive row id.
         * Throws: `CatalogBackendException` with `invalidIdentifier` when the
         *     token has another source/kind or is malformed.
         */
        long parseIdentity(string token, string kind) const
        {
            const auto prefix = sourceToken ~ ":" ~ kind ~ ":";
            if (!token.startsWith(prefix))
                throw new CatalogBackendException(
                    CatalogBackendErrorCode.invalidIdentifier,
                    "Identifier belongs to a different SQLite catalog source.");
            try
            {
                auto id = to!long(token[prefix.length .. $]);
                if (id > 0)
                    return id;
            }
            catch (Exception)
            {
            }
            throw new CatalogBackendException(CatalogBackendErrorCode.invalidIdentifier,
                "Malformed SQLite catalog identifier.");
        }

        /** Validate that a target has the pure repository shape this adapter opens.
         *
         * Params:
         *     target = Target to validate.
         * Throws: `CatalogBackendException` with `invalidTarget` when the mode,
         *     repository root, catalog path, or filesystem root is wrong.
         */
        static void validateTargetShape(OperationTarget target)
        {
            if (target.mode != OperationStorageMode.repository
                || target.repositoryRoot.length == 0 || target.catalogPath.length > 0
                || target.filesystemRoot.length > 0)
                throw new CatalogBackendException(CatalogBackendErrorCode.invalidTarget,
                    "SQLite backend requires an explicit repository target.");
        }
}
