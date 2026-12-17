/** SQLite catalog backend JSON import and export members.
 *
 * Members are mixed into `SqliteCatalogBackend`; see sqlitecatalogbackend.d.
 *
 * Authors: Carsten Schlote, schlote@vahanus.net
 * Copyright: Carsten Schlote, licensed under GPL-3.0-only
 * License: GPL-3.0-only
 */
module dosierskanilo.sqlitebackendtransfer;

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

/** SQLite catalog backend JSON import and export members. */
mixin template SqliteBackendTransfer()
{
        /** Export a filtered subset without cooperative cancellation.
         *
         * Params:
         *     query = Selected path prefix and filters.
         *     options = Output format, destination, and detail flags.
         * Returns: Counts and publication state of the export.
         * Throws: `CatalogBackendException` on unsupported formats, missing
         *     output paths, or backend failures.
         */
        override CatalogExportResult exportSubset(CatalogSubsetQuery query,
            CatalogExportOptions options)
        {
            return exportSubsetControlled(query, options, null, 0);
        }

        /** Export a filtered relationship-closed subset with cancellation.
         *
         * Only JSON version 5 output is supported. Cancellation is checked at
         * selection, load, and publication checkpoints; a cancelled export leaves
         * `committed` false and publishes no file.
         *
         * Params:
         *     query = Selected path prefix and filters.
         *     options = Output format, destination, and detail flags.
         *     control = Cooperative control used for progress and cancellation.
         *     operationId = Identifier reported with progress events.
         * Returns: Counts and publication state; `committed` is true only after
         *     the output file was published.
         * Throws: `CatalogBackendException` with `unsupportedFeature`,
         *     `invalidTarget`, or `backendFailure`.
         */
        override CatalogExportResult exportSubsetControlled(CatalogSubsetQuery query,
            CatalogExportOptions options, OperationControl control,
            ulong operationId)
        {
            return withRepository((Repository repository) {
                if (options.format != CatalogExportFormat.jsonV5)
                    throw new CatalogBackendException(
                        CatalogBackendErrorCode.unsupportedFeature,
                        "SQLite subset exports use JSON version 5.");
                enforce(options.outputPath.length > 0, new CatalogBackendException(
                    CatalogBackendErrorCode.invalidTarget,
                    "A subset export requires an explicit output path."));
                if (query.pathPrefix.length > 0)
                    ContentLocator.file(query.pathPrefix);

                CatalogExportResult result;
                result.referencesExported = 0;
                bool cancelled;
                void checkCancelled()
                {
                    if (control !is null && control.cancellationRequested)
                        cancelled = true;
                }
                void reportProgress(size_t completed, size_t total, string message)
                {
                    if (control is null)
                        return;
                    OperationProgress progress;
                    progress.operationId = operationId;
                    progress.operation = OperationKind.catalogExport;
                    progress.state = OperationState.running;
                    progress.phase = OperationPhase.jsonWrite;
                    progress.completed = completed;
                    progress.total = total;
                    progress.totalKnown = true;
                    progress.message = message;
                    control.report(progress);
                }
                reportProgress(0, 0, "Selecting export content.");
                checkCancelled();
                if (cancelled)
                    return result;

                RepositoryFile[][long] selectedReferences;
                long[] selectedBlobIds;
                bool[long][long] selectedReferenceIds;
                RepositoryFile[] archiveContainersToExpand;
                bool[long] expandedArchiveContainers;
                bool selectedMemberReference;
                void addReference(RepositoryFile reference)
                {
                    checkCancelled();
                    if (cancelled)
                        return;
                    if (reference.blobId !in selectedReferences)
                        selectedBlobIds ~= reference.blobId;
                    if (auto selectedIds = reference.blobId in selectedReferenceIds)
                        if (reference.id in *selectedIds)
                            return;
                    selectedReferenceIds[reference.blobId][reference.id] = true;
                    selectedReferences[reference.blobId] ~= reference;
                }
                void addArchiveContainer(RepositoryFile container)
                {
                    if (container.hasArchive && container.id > 0
                        && container.id !in expandedArchiveContainers)
                    {
                        expandedArchiveContainers[container.id] = true;
                        archiveContainersToExpand ~= container;
                    }
                }
                void retainArchiveMemberChain(RepositoryFile member)
                {
                    const auto rootReferenceId = archiveRootReferenceId(
                        member.archiveContainerIdentity);
                    auto rootContainer = repository.fileReference(rootReferenceId);
                    if (rootContainer.id == 0)
                        throw new CatalogBackendException(
                            CatalogBackendErrorCode.backendFailure,
                            "An archive member's physical root disappeared during export.");
                    addReference(rootContainer);
                    auto identities = member.archiveContainerIdentity.split(":");
                    auto currentBlobId = rootContainer.blobId;
                    foreach (component; identities[1 .. $])
                    {
                        const auto entryId = to!long(component);
                        auto ancestorEntry = repository.archiveEntry(entryId);
                        if (ancestorEntry.id == 0
                            || ancestorEntry.containerBlobId != currentBlobId
                            || ancestorEntry.contentBlobId <= 0)
                            throw new CatalogBackendException(
                                CatalogBackendErrorCode.backendFailure,
                                "An archive member's parent entry disappeared during export.");
                        auto parentReference = repository.fileReference(entryId);
                        if (parentReference.id == 0)
                            throw new CatalogBackendException(
                                CatalogBackendErrorCode.backendFailure,
                                "An archive member's parent reference disappeared during export.");
                        addReference(parentReference);
                        addArchiveContainer(parentReference);
                        currentBlobId = ancestorEntry.contentBlobId;
                    }
                    if (currentBlobId != member.archiveContainerBlobId)
                        throw new CatalogBackendException(
                            CatalogBackendErrorCode.backendFailure,
                            "Archive member container identity does not match its SQL row.");
                    addReference(member);
                    addArchiveContainer(member);
                    selectedMemberReference = true;
                }

                walkMatchingFiles(repository, query.filter, query.pathPrefix,
                    (RepositoryFile file) {
                        if (!file.archiveMember)
                        {
                            addReference(file);
                            if (file.hasArchive)
                                addArchiveContainer(file);
                        }
                        else
                            retainArchiveMemberChain(file);
                    });
                checkCancelled();
                if (cancelled)
                    return result;
                if (selectedMemberReference
                    && (!options.includeContentDetails || !options.includeArchiveEntries))
                    throw new CatalogBackendException(
                        CatalogBackendErrorCode.unsupportedFeature,
                        "Archive-member subset export requires archive content details.");

                if (options.includeContentDetails && options.includeArchiveEntries)
                    foreach (container; archiveContainersToExpand)
                    {
                        checkCancelled();
                        if (cancelled)
                            return result;
                        RepositoryFileQuery memberQuery;
                        memberQuery.directoryId = container.directoryId;
                        memberQuery.includeArchiveMembers = true;
                        memberQuery.limit = size_t.max;
                        memberQuery.caseSensitive = true;
                        const auto memberPrefix = container.relativePath
                            ~ archivePathSeparator();
                        memberQuery.text = memberPrefix;
                        foreach (member; repository.listFiles(memberQuery))
                            if (member.archiveMember
                                && member.relativePath.startsWith(memberPrefix))
                            {
                                addReference(member);
                                addArchiveContainer(member);
                            }
                    }

                NamedBinaryBlob[] exportedBlobs;
                const auto exportTotal = selectedBlobIds.length;
                size_t processed;
                foreach (blobId; selectedBlobIds)
                {
                    checkCancelled();
                    if (cancelled)
                        return result;
                    JsonExportOptions loadOptions;
                    loadOptions.absolutePaths = false;
                    loadOptions.includeDetails = options.includeContentDetails;
                    loadOptions.includeArchiveEntries = options.includeArchiveEntries;
                    loadOptions.includeTorrentFiles = options.includeTorrentEntries;
                    auto blob = repository.loadBlobDetails(blobId, loadOptions);
                    if (blob is null)
                        throw new CatalogBackendException(
                            CatalogBackendErrorCode.backendFailure,
                            "A selected SQLite reference has no content record.");
                    blob.fileSpecs = [];
                    foreach (reference; selectedReferences[blobId])
                        blob.fileSpecs ~= new FileSpec(reference.relativePath,
                            reference.modifiedAt);
                    result.referencesExported += blob.fileSpecs.length;
                    if (!options.includeContentDetails)
                    {
                        blob.checkSums = CheckSums.init;
                        blob.fileType = "";
                        blob.mediaInfoSig = null;
                        blob.archiveSpecs = null;
                        blob.archiveIndexKnown = false;
                        blob.archiveIndexDeep = false;
                        blob.archivePassword = "";
                        blob.torrentInfo = null;
                    }
                    else if (!options.includeArchiveEntries)
                    {
                        blob.archiveSpecs = null;
                        blob.archiveIndexKnown = false;
                        blob.archiveIndexDeep = false;
                    }
                    exportedBlobs ~= blob;
                    if (control !is null && ++processed % 512 == 0)
                        reportProgress(processed, exportTotal,
                            "Writing JSON catalog.");
                }

                reportProgress(exportTotal, exportTotal, "Writing JSON catalog.");
                checkCancelled();
                if (cancelled)
                    return result;
                auto catalog = NamedBinaryBlobCatalog(DATA_CLASS_VERSION5,
                    exportedBlobs);
                const bool committed = commitJsonCatalog(options.outputPath, catalog,
                    () {
                        reportProgress(exportTotal, exportTotal,
                            "Writing JSON catalog.");
                        return control !is null && control.cancellationRequested;
                    }, options.prettyJson);
                if (!committed)
                {
                    if (control !is null && control.cancellationRequested)
                        return result;
                    throw new CatalogBackendException(
                        CatalogBackendErrorCode.backendFailure,
                        "Could not publish the SQLite subset export.");
                }
                result.contentsExported = exportedBlobs.length;
                result.outputPath = canonicalPath(options.outputPath);
                result.committed = true;
                return result;
            });
        }

        /** Import a JSON catalog into the bound repository source.
         *
         * Params:
         *     jsonPath = Path of the JSON catalog to import.
         *     options = Import options controlling merge behavior.
         * Throws: `CatalogBackendException` with `closed`, `invalidIdentifier`, or
         *     `backendFailure`.
         */
        override void importJson(string jsonPath, JsonImportOptions options = JsonImportOptions.init)
        {
            importJsonControlled(jsonPath, options, null, 0);
        }

        /** Import a JSON catalog with cooperative cancellation.
         *
         * Params:
         *     jsonPath = Path of the JSON catalog to import.
         *     options = Import options controlling merge behavior.
         *     control = Cooperative control used for progress and cancellation.
         *     operationId = Identifier reported with progress events.
         * Returns: `true` when the import committed, or `false` when it was
         *     cancelled before commit.
         * Throws: `CatalogBackendException` with `closed`, `invalidIdentifier`, or
         *     `backendFailure`.
         */
        override bool importJsonControlled(string jsonPath, JsonImportOptions options,
            OperationControl control, ulong operationId)
        {
            return withRepository((Repository repository) {
                return repository.importJsonControlled(jsonPath, options, control,
                    operationId);
            });
        }
}
