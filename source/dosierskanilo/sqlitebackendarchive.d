/** SQLite catalog backend archive member and extraction members.
 *
 * Members are mixed into `SqliteCatalogBackend`; see sqlitecatalogbackend.d.
 *
 * Authors: Carsten Schlote, schlote@vahanus.net
 * Copyright: Carsten Schlote, licensed under GPL-3.0-only
 * License: GPL-3.0-only
 */
module dosierskanilo.sqlitebackendarchive;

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

/** SQLite catalog backend archive member and extraction members. */
mixin template SqliteBackendArchive()
{
        /** Store or clear the archive password for one reference path.
         *
         * Params:
         *     relativePath = Exact path or unique basename of the reference.
         *     password = Password to store; empty clears the stored value.
         * Throws: `CatalogBackendException` with `invalidIdentifier` when the
         *     path cannot be stored, or `closed`/`backendFailure`.
         */
        override void setArchivePassword(string relativePath, string password)
        {
            return withRepository((Repository repository) {
                try
                    repository.setArchivePasswordForPath(relativePath, password);
                catch (RepositoryException failure)
                    throw new CatalogBackendException(
                        CatalogBackendErrorCode.invalidIdentifier,
                        "Cannot store the archive password: " ~ failure.msg);
            });
        }

        /** Page through the current archive index for one content record.
         *
         * Params:
         *     contentId = Content identity of an indexed archive.
         *     page = Requested limit and optional continuation cursor.
         * Returns: The bounded archive-entry page.
         * Throws: `CatalogBackendException` with `invalidIdentifier`,
         *     `invalidCursor`, `closed`, or `backendFailure`.
         */
        override CatalogArchiveEntryPage listArchiveEntries(ContentId contentId,
            CatalogPageRequest page = CatalogPageRequest.init)
        {
            return withRepository((Repository repository) {
                validatePageRequest(page);
                const auto blobId = parseIdentity(contentId.adapterToken, "content");
                requireKnownContent(repository, blobId);
                const auto queryToken = detailQueryToken(repository, "archive", blobId);
                const auto offset = cursorOffset(page, queryToken);
                RepositoryArchiveQuery query;
                query.blobId = blobId;
                query.offset = offset;
                query.limit = page.limit + 1;
                auto rows = repository.listArchiveEntries(query);
                if (rows.length == 0 && offset > 0)
                {
                    query.offset = offset - 1;
                    query.limit = 1;
                    if (repository.listArchiveEntries(query).length == 0)
                        throw invalidCursor("Archive member cursor is outside the result sequence.");
                }
                CatalogArchiveEntryPage result;
                const auto count = rows.length < page.limit ? rows.length : page.limit;
                foreach (row; rows[0 .. count])
                {
                    CatalogArchiveEntry entry;
                    entry.id = ArchiveEntryId(archiveEntryToken(blobId, row.id));
                    entry.name = row.name;
                    entry.relativePath = row.relativePath;
                    entry.index = row.entryIndex;
                    entry.occurrence = row.occurrence;
                    entry.isDirectory = row.isDirectory;
                    entry.hasSafePath = row.hasSafePath;
                    entry.size = row.size;
                    entry.modifiedAt = row.modifiedAt;
                    entry.fingerprint = fingerprintFor(row.size, row.checkSums);
                    if (row.contentBlobId > 0)
                        entry.contentId = this.contentId(row.contentBlobId);
                    result.entries ~= entry;
                }
                result.hasMore = rows.length > page.limit;
                if (result.hasMore)
                    result.nextCursor = CatalogPageCursor(offset + count,
                        page.limit, queryToken);
                return result;
            });
        }

        /** List bounded member references for one selected container reference.
         *
         * Direct members are collected from bounded keyset pages and sorted by
         * relative path before the requested window is sliced out.
         *
         * Params:
         *     containerReferenceId = Reference identity of an indexed container.
         *     page = Requested limit and optional continuation cursor.
         * Returns: The bounded member page.
         * Throws: `CatalogBackendException` with `invalidIdentifier`,
         *     `invalidCursor`, `closed`, or `backendFailure`.
         */
        override CatalogArchiveMemberPage listArchiveMembers(
            ReferenceId containerReferenceId, CatalogPageRequest page = CatalogPageRequest.init)
        {
            return withRepository((Repository repository) {
                validatePageRequest(page);
                const auto container = resolveArchiveContainer(repository,
                    containerReferenceId);
                if (container.contentBlobId == 0
                    || !repository.hasArchiveIndex(container.contentBlobId))
                    throw new CatalogBackendException(
                        CatalogBackendErrorCode.invalidIdentifier,
                        "Reference is not an indexed SQLite archive container.");
                const auto queryToken = detailQueryToken(repository,
                    "archive-members", container.contentBlobId) ~ "\0"
                    ~ containerReferenceId.adapterToken;
                RepositoryFileQuery query;
                query.directoryId = container.directoryId;
                query.includeArchiveMembers = true;
                query.limit = catalogPageSize;
                RepositoryFile[] directMembers;
                /* Walk the directory in bounded keyset pages instead of loading it
                 * with an unbounded query. */
                RepositoryFilePage chunk = repository.listFilesPage(query);
                while (true)
                {
                    foreach (file; chunk.files)
                        if (file.archiveMember
                            && file.archiveContainerIdentity == container.identity)
                            directMembers ~= file;
                    if (!chunk.hasMore || chunk.files.length == 0)
                        break;
                    chunk = repository.nextFilesPage(query, chunk.nextCursor);
                }
                directMembers.sort!((left, right) =>
                    left.relativePath < right.relativePath);
                const auto offset = cursorOffset(page, queryToken);
                if (offset > directMembers.length)
                    throw invalidCursor("Archive member cursor is outside the result sequence.");
                CatalogArchiveMemberPage result;
                const auto end = offset + page.limit < directMembers.length
                    ? offset + page.limit : directMembers.length;
                foreach (file; directMembers[offset .. end])
                {
                    CatalogArchiveMember member;
                    member.referenceId = archiveMemberReferenceId(
                        container.identity, file.id);
                    member.contentId = contentId(file.blobId);
                    member.locator = ContentLocator.entry(containerReferenceId,
                        ArchiveEntryId(archiveEntryToken(container.contentBlobId,
                            file.id)));
                    const auto parsed = parseArchiveVirtualPath(file.relativePath);
                    const auto layer = parsed.entries[$ - 1];
                    member.name = layer.relativePath;
                    member.relativePath = layer.relativePath;
                    member.size = file.size;
                    member.modifiedAt = file.modifiedAt;
                    member.availability = file.present
                        ? CatalogReferenceAvailability.available
                        : CatalogReferenceAvailability.unavailable;
                    auto content = repository.loadBlobFingerprint(file.blobId);
                    if (content !is null)
                        member.fingerprint = fingerprintFor(cast(size_t) content.fileSize,
                            content.checkSums);
                    result.members ~= member;
                }
                result.hasMore = end < directMembers.length;
                if (result.hasMore)
                    result.nextCursor = CatalogPageCursor(end, page.limit, queryToken);
                return result;
            });
        }

        /** Resolve a reference identity to its archive container state.
         *
         * Physical references use the `:reference:` token prefix; archive members
         * carry a `p<physical-id>:<entry>:...` chain that is walked through the
         * repository to the innermost container.
         *
         * Params:
         *     repository = Open repository used for lookups.
         *     referenceId = Container reference identity issued by this backend.
         *     depth = Current recursion depth; at most 32 levels are accepted.
         * Returns: The resolved container blob, directory, availability, and identity.
         * Throws: `CatalogBackendException` with `invalidIdentifier` for an
         *     unknown, foreign, malformed, or too-deep reference chain.
         */
        ArchiveContainerSource resolveArchiveContainer(Repository repository,
            ReferenceId referenceId, size_t depth = 0) const
        {
            if (depth >= 32)
                throw new CatalogBackendException(
                    CatalogBackendErrorCode.invalidIdentifier,
                    "Archive container reference chain exceeds the maximum depth.");
            const auto physicalPrefix = sourceToken ~ ":reference:";
            if (referenceId.adapterToken.startsWith(physicalPrefix))
            {
                const auto fileId = parseIdentity(referenceId.adapterToken,
                    "reference");
                auto file = repository.fileReference(fileId);
                if (file.id == 0)
                    throw new CatalogBackendException(
                        CatalogBackendErrorCode.invalidIdentifier,
                        "Unknown archive container file reference.");
                return ArchiveContainerSource(file.blobId, file.directoryId,
                    file.present ? CatalogReferenceAvailability.available
                        : CatalogReferenceAvailability.unavailable,
                    "p" ~ fileId.to!string);
            }

            const auto archivePrefix = sourceToken ~ ":archive-reference:";
            if (referenceId.adapterToken.startsWith(archivePrefix))
            {
                const auto identity = referenceId.adapterToken[archivePrefix.length .. $];
                auto components = identity.split(":");
                if (components.length < 2 || !components[0].startsWith("p"))
                    throw new CatalogBackendException(
                        CatalogBackendErrorCode.invalidIdentifier,
                        "Malformed archive-member reference identity.");
                long physicalId;
                try
                    physicalId = to!long(components[0][1 .. $]);
                catch (Exception)
                    throw new CatalogBackendException(
                        CatalogBackendErrorCode.invalidIdentifier,
                        "Malformed physical archive-reference identity.");
                if (physicalId <= 0)
                    throw new CatalogBackendException(
                        CatalogBackendErrorCode.invalidIdentifier,
                        "Malformed physical archive-reference identity.");
                auto root = repository.fileReference(physicalId);
                if (root.id == 0)
                    throw new CatalogBackendException(
                        CatalogBackendErrorCode.invalidIdentifier,
                        "Unknown physical archive container reference.");
                auto currentBlobId = root.blobId;
                foreach (component; components[1 .. $])
                {
                    long entryId;
                    try
                        entryId = to!long(component);
                    catch (Exception)
                        throw new CatalogBackendException(
                            CatalogBackendErrorCode.invalidIdentifier,
                            "Malformed nested archive entry identity.");
                    auto entry = repository.archiveEntry(entryId);
                    if (entry.id == 0 || entry.containerBlobId != currentBlobId
                        || entry.contentBlobId <= 0)
                        throw new CatalogBackendException(
                            CatalogBackendErrorCode.invalidIdentifier,
                            "Archive member is not a resolvable nested container.");
                    currentBlobId = entry.contentBlobId;
                }
                return ArchiveContainerSource(currentBlobId, root.directoryId,
                    root.present ? CatalogReferenceAvailability.available
                        : CatalogReferenceAvailability.unavailable, identity);
            }

            throw new CatalogBackendException(CatalogBackendErrorCode.invalidIdentifier,
                "Reference is not an archive container.");
        }

        /** Extract one archive member through the process-wide leased cache.
         *
         * The container chain is walked to the physical archive, stored passwords
         * are attached to each extraction step, and cancellation is forwarded.
         *
         * Params:
         *     memberReferenceId = Reference identity of an available archive member.
         *     cancellation = Optional cooperative cancellation flag.
         * Returns: A lease the caller must release.
         * Throws: `CatalogBackendException` with `invalidIdentifier` for a
         *     non-member or unavailable container, `cancelled` when extraction is
         *     cancelled, or `closed`/`backendFailure`.
         */
        override MemberContentLease acquireMemberContent(
            ReferenceId memberReferenceId, shared(bool)* cancellation = null)
        {
            return withRepository((Repository repository) {
                auto member = catalogFileForReference(repository, memberReferenceId);
                if (member.locator.kind != ContentLocator.Kind.archiveEntry)
                    throw new CatalogBackendException(
                        CatalogBackendErrorCode.invalidIdentifier,
                        "Reference is not an SQLite archive member.");
                if (member.availability != CatalogReferenceAvailability.available)
                    throw new CatalogBackendException(
                        CatalogBackendErrorCode.invalidIdentifier,
                        "The archive container is not available on disk.");
                auto file = repository.fileReference(
                    referenceFileId(memberReferenceId));
                ArchiveExtractionStep[] steps;
                string physicalContainer;
                while (true)
                {
                    auto container = repository.fileReference(
                        file.containerReferenceId);
                    if (container.id == 0)
                        throw new CatalogBackendException(
                            CatalogBackendErrorCode.invalidIdentifier,
                            "The archive container chain is incomplete.");
                    const auto parsed = parseArchiveVirtualPath(file.relativePath);
                    if (!parsed.isVirtual)
                        throw new CatalogBackendException(
                            CatalogBackendErrorCode.invalidIdentifier,
                            "Archive member path is not a virtual reference.");
                    const auto layer = parsed.entries[$ - 1];
                    const auto row = catalogFile(file);
                    ArchiveExtractionStep step;
                    step.memberPath = layer.relativePath;
                    step.occurrence = layer.hasOccurrence ? layer.occurrence : 0;
                    step.locator = row.locator;
                    step.password = repository.loadBlobDetails(
                        container.blobId).archivePassword;
                    step.knownSize = row.size;
                    steps = step ~ steps;
                    if (!container.archiveMember)
                    {
                        physicalContainer = parseArchiveVirtualPath(
                            container.relativePath).physicalPath;
                        break;
                    }
                    file = container;
                }
                try
                    return extractArchiveMember(repository.rootPath,
                        physicalContainer, steps, cancellation);
                catch (MemberContentCancelledException failure)
                    throw new CatalogBackendException(
                        CatalogBackendErrorCode.cancelled, failure.msg);
            });
        }

        /** Build the source-scoped token for one archive entry.
         *
         * Params:
         *     blobId = Container content blob id.
         *     entryId = Archive entry row id.
         * Returns: The opaque archive-entry token.
         */
        string archiveEntryToken(long blobId, long entryId) const
        {
            return sourceToken ~ ":archive-entry:" ~ blobId.to!string ~ ":"
                ~ entryId.to!string;
        }

        /** Convert a compact container identity into a reference identity.
         *
         * Params:
         *     identity = `p<physical-id>` for a physical container, or a
         *         colon-joined entry chain.
         * Returns: The corresponding source-scoped container reference identity.
         */
        ReferenceId archiveContainerReference(string identity) const
        {
            if (identity.length > 1 && identity[0] == 'p'
                && !identity.canFind(':'))
                return ReferenceId(identityToken("reference",
                    to!long(identity[1 .. $])));
            return ReferenceId(sourceToken ~ ":archive-reference:" ~ identity);
        }

        /** Build the source-scoped identity of one archive member occurrence.
         *
         * Params:
         *     containerIdentity = Compact container identity owning the member.
         *     entryId = Repository file row id of the member.
         * Returns: The opaque member reference identity.
         */
        ReferenceId archiveMemberReferenceId(string containerIdentity,
            long entryId) const
        {
            return ReferenceId(sourceToken ~ ":archive-reference:"
                ~ containerIdentity ~ ":" ~ entryId.to!string);
        }

        /** Extract the physical root reference id from a container identity.
         *
         * Params:
         *     containerIdentity = Compact `p<id>:<entry>:...` container identity.
         * Returns: The positive physical reference id.
         * Throws: `CatalogBackendException` with `invalidIdentifier` when the root
         *     component is missing or malformed.
         */
        long archiveRootReferenceId(string containerIdentity) const
        {
            auto root = containerIdentity.split(":")[0];
            if (root.length < 2 || root[0] != 'p')
                throw new CatalogBackendException(
                    CatalogBackendErrorCode.invalidIdentifier,
                    "Archive member locator has no physical container root.");
            try
                return to!long(root[1 .. $]);
            catch (Exception)
                throw new CatalogBackendException(
                    CatalogBackendErrorCode.invalidIdentifier,
                    "Malformed physical container ID in archive member locator.");
        }
}
