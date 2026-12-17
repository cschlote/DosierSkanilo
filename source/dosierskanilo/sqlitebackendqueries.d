/** SQLite catalog backend directory, file, and paging query members.
 *
 * Members are mixed into `SqliteCatalogBackend`; see sqlitecatalogbackend.d.
 *
 * Authors: Carsten Schlote, schlote@vahanus.net
 * Copyright: Carsten Schlote, licensed under GPL-3.0-only
 * License: GPL-3.0-only
 */
module dosierskanilo.sqlitebackendqueries;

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

/** SQLite catalog backend directory, file, and paging query members. */
mixin template SqliteBackendQueries()
{
        /** Return bounded root aggregates under the shared filter.
         *
         * Without an active filter the repository's normalized summary and
         * physical reference count are used directly; otherwise the tree is
         * walked in bounded pages.
         *
         * Params:
         *     filter = Source-neutral filters applied to the totals.
         * Returns: Directory, reference, and aggregate-size totals.
         * Throws: `CatalogBackendException` with `closed` or `backendFailure`.
         */
        override CatalogRootSummary rootSummary(CatalogFilter filter = CatalogFilter.init)
        {
            return withRepository((Repository repository) {
                CatalogRootSummary result;
                /* `includeArchiveMembers` alone must not force a page-by-page walk
                 * over every physical reference. Large repositories spend minutes
                 * in that path; SQL can count all references and their sizes. */
                const bool membersOnly = filter.includeArchiveMembers
                    && filter.pathText.length == 0 && !filter.video
                    && !filter.audio && !filter.image && !filter.text
                    && !filter.fileType && !filter.archive && !filter.torrent
                    && !filter.availableOnly;
                if (!hasActiveFilter(filter) || membersOnly)
                {
                    auto summary = repository.rootSummary();
                    result.childDirectoryCount = summary.childDirectoryCount;
                    if (membersOnly)
                    {
                        result.fileReferenceCount =
                            repository.fileReferenceCount();
                        result.aggregateSize = repository.referenceAggregateSize();
                    }
                    else
                    {
                        result.fileReferenceCount =
                            repository.physicalFileReferenceCount();
                        result.aggregateSize = summary.aggregateSize;
                    }
                    return result;
                }

                result.childDirectoryCount = countDirectories(repository,
                    CatalogDirectoryQuery.init, filter);
                walkMatchingFiles(repository, filter, "", (RepositoryFile file) {
                    ++result.fileReferenceCount;
                    result.aggregateSize += file.size;
                });
                return result;
            });
        }

        /** List immediate child directories under the requested parent.
         *
         * Params:
         *     query = Parent directory and source-neutral filters.
         *     page = Requested limit and optional continuation cursor.
         * Returns: The bounded directory page with continuation state.
         * Throws: `CatalogBackendException` with `closed`, `invalidCursor`, or
         *     `backendFailure`.
         */
        override CatalogDirectoryPage listDirectories(CatalogDirectoryQuery query,
            CatalogPageRequest page = CatalogPageRequest.init)
        {
            return withRepository((Repository repository) {
                validatePageRequest(page);
                const auto queryToken = directoryQueryToken(repository, query);
                const auto offset = cursorOffset(page, queryToken);
                if (page.cursor.isValid && offset > countDirectories(repository,
                    query, query.filter))
                    throw invalidCursor("Directory cursor is outside the result sequence.");
                auto request = repositoryDirectoryQuery(query);
                request.offset = offset;
                request.limit = page.limit + 1;
                auto rows = repository.listDirectories(request);

                CatalogDirectoryPage result;
                auto count = rows.length < page.limit ? rows.length : page.limit;
                foreach (row; rows[0 .. count])
                {
                    CatalogDirectory directory;
                    directory.id = directoryId(row.id);
                    if (row.parentId > 0)
                        directory.parentId = directoryId(row.parentId);
                    directory.name = row.name;
                    directory.relativePath = row.relativePath;
                    directory.childDirectoryCount = row.childDirectoryCount;
                    directory.fileCount = row.fileCount;
                    directory.aggregateSize = row.aggregateSize;
                    result.directories ~= directory;
                }
                result.hasPrevious = offset > 0;
                result.hasMore = rows.length > page.limit;
                if (result.hasMore)
                    result.nextCursor = CatalogPageCursor(offset + count,
                        page.limit, queryToken);
                if (result.hasPrevious)
                    result.previousCursor = CatalogPageCursor(
                        offset > page.limit ? offset - page.limit : 0,
                        page.limit, queryToken);
                return result;
            });
        }

        /** List matching immediate file references in the selected stable order.
         *
         * Params:
         *     query = Directory scope, filters, and sort order.
         *     page = Requested limit and optional continuation cursor.
         * Returns: The requested file page.
         * Throws: `CatalogBackendException` with `closed`, `invalidCursor`, or
         *     `backendFailure`.
         */
        override CatalogFilePage listFiles(CatalogFileQuery query,
            CatalogPageRequest page = CatalogPageRequest.init)
        {
            return withRepository((Repository repository) {
                validatePageRequest(page);
                const auto queryToken = fileQueryToken(repository, query);
                if (!page.cursor.isValid)
                    return loadForwardFilePage(repository, query, page.limit,
                        RepositoryFileCursor.init, false, queryToken);
                auto cursor = parseFileCursor(page.cursor, page.limit, queryToken);
                return loadForwardFilePage(repository, query, page.limit,
                    cursor, true, queryToken);
            });
        }

        /** Continue forward using a cursor issued for this source and query.
         *
         * Params:
         *     query = Directory scope, filters, and sort order.
         *     cursor = Forward continuation cursor returned for the same query.
         * Returns: The next file page.
         * Throws: `CatalogBackendException` with `closed` or `invalidCursor`.
         */
        override CatalogFilePage nextFilesPage(CatalogFileQuery query,
            CatalogPageCursor cursor)
        {
            return withRepository((Repository repository) {
                if (!cursor.isValid)
                    throw invalidCursor("A next-page request requires a cursor.");
                const auto queryToken = fileQueryToken(repository, query);
                auto pivot = parseFileCursor(cursor, cursor.adapterPageSize, queryToken);
                return loadForwardFilePage(repository, query, cursor.adapterPageSize,
                    pivot, true, queryToken);
            });
        }

        /** Continue backward and return rows in the query's display order.
         *
         * Params:
         *     query = Directory scope, filters, and sort order.
         *     cursor = Backward continuation cursor returned for the same query.
         * Returns: The preceding file page.
         * Throws: `CatalogBackendException` with `closed` or `invalidCursor`.
         */
        override CatalogFilePage previousFilesPage(CatalogFileQuery query,
            CatalogPageCursor cursor)
        {
            return withRepository((Repository repository) {
                if (!cursor.isValid)
                    throw invalidCursor("A previous-page request requires a cursor.");
                const auto queryToken = fileQueryToken(repository, query);
                auto pivot = parseFileCursor(cursor, cursor.adapterPageSize, queryToken);
                auto request = repositoryFileQuery(query);
                request.limit = cursor.adapterPageSize;
                auto page = repository.previousFilesPage(request, pivot);
                CatalogFilePage result;
                foreach (file; page.files)
                    result.files ~= catalogFile(file);
                result.hasPrevious = page.hasMore;
                result.hasMore = result.files.length > 0;
                if (result.files.length > 0)
                {
                    if (result.hasPrevious)
                        result.previousCursor = filePageCursor(queryToken,
                            result.files[0], cursor.adapterPageSize);
                    if (result.hasMore)
                        result.nextCursor = filePageCursor(queryToken,
                            result.files[$ - 1], cursor.adapterPageSize);
                }
                return result;
            });
        }

        /** Return a bounded page adjacent to an anchor reference path.
         *
         * Params:
         *     query = Directory scope, filters, and sort order.
         *     anchorRelativePath = Anchor path; empty starts at the first file for
         *         forward requests.
         *     forward = Select rows strictly after the anchor instead of before it.
         *     limit = Maximum rows to return; must be greater than zero.
         * Returns: The adjacent page, or an empty page for an unknown anchor.
         * Throws: `CatalogBackendException` with `invalidCursor` for a zero limit,
         *     or `closed`/`backendFailure`.
         */
        override CatalogFilePage listFilesFrom(CatalogFileQuery query,
            string anchorRelativePath, bool forward, size_t limit = 250)
        {
            return withRepository((Repository repository) {
                if (limit == 0)
                    throw invalidCursor("Catalog page limit must be greater than zero.");
                const auto queryToken = fileQueryToken(repository, query);
                if (anchorRelativePath.length == 0)
                    return forward
                        ? loadForwardFilePage(repository, query, limit,
                            RepositoryFileCursor.init, false, queryToken)
                        : CatalogFilePage.init;

                const auto anchor = repository.fileReferenceByRelativePath(
                    anchorRelativePath);
                if (anchor.id == 0)
                    return CatalogFilePage.init;
                auto pivot = RepositoryFileCursor(anchor.relativePath, anchor.id,
                    anchor.size);
                if (forward)
                    return loadForwardFilePage(repository, query, limit, pivot, true,
                        queryToken);

                auto request = repositoryFileQuery(query);
                request.limit = limit;
                const auto sourcePage = repository.previousFilesPage(request, pivot);
                CatalogFilePage result;
                foreach (file; sourcePage.files)
                    result.files ~= catalogFile(file);
                result.hasPrevious = sourcePage.hasMore;
                result.hasMore = result.files.length > 0;
                if (result.hasMore)
                    result.nextCursor = filePageCursor(queryToken,
                        result.files[$ - 1], limit);
                if (result.hasPrevious)
                    result.previousCursor = filePageCursor(queryToken,
                        result.files[0], limit);
                return result;
            });
        }

        /** Page through repository-style blob query results.
         *
         * Params:
         *     options = Query offsets, limits, filters, and sort options.
         * Returns: The repository blob page with ids and flags.
         * Throws: `CatalogBackendException` with `closed` or `backendFailure`.
         */
        override RepositoryBlobPage queryBlobs(RepositoryQueryOptions options)
        {
            return withRepository((Repository repository) {
                return repository.loadCatalogQueryPageWithIds(options);
            });
        }

        /** Return duplicate groups without mutating the source.
         *
         * Params:
         *     limit = Maximum groups requested; must be greater than zero.
         * Returns: The repository's duplicate groups.
         * Throws: `CatalogBackendException` with `invalidIdentifier` for a zero
         *     limit, or `closed`/`backendFailure`.
         */
        override RepositoryDuplicateGroup[] queryDuplicateGroups(size_t limit = 100)
        {
            return withRepository((Repository repository) {
                enforce(limit > 0, new CatalogBackendException(
                    CatalogBackendErrorCode.invalidIdentifier,
                    "Duplicate query limit must be greater than zero."));
                return repository.queryDuplicates(limit);
            });
        }

        /** Load one forward file page from a keyset cursor or the first page.
         *
         * Params:
         *     repository = Open repository to query.
         *     query = Directory scope, filters, and sort order.
         *     limit = Maximum rows to return; must be greater than zero.
         *     pivot = Keyset position to start after.
         *     hasPivot = Whether `pivot` should be used.
         *     queryToken = Cursor binding token stored in emitted cursors.
         * Returns: The requested file page with continuation state.
         * Throws: `CatalogBackendException` with `invalidCursor` for a zero limit.
         */
        CatalogFilePage loadForwardFilePage(Repository repository,
            CatalogFileQuery query, size_t limit, RepositoryFileCursor pivot,
            bool hasPivot, string queryToken) const
        {
            if (limit == 0)
                throw invalidCursor("Catalog page limit must be greater than zero.");
            auto request = repositoryFileQuery(query);
            request.limit = limit;
            RepositoryFilePage sourcePage;
            if (hasPivot)
                sourcePage = repository.nextFilesPage(request, pivot);
            else
                sourcePage = repository.listFilesPage(request);

            CatalogFilePage result;
            foreach (file; sourcePage.files)
                result.files ~= catalogFile(file);
            result.hasMore = sourcePage.hasMore;
            result.hasPrevious = hasPivot && result.files.length > 0;
            if (result.hasMore && result.files.length > 0)
                result.nextCursor = filePageCursor(queryToken,
                    result.files[$ - 1], limit);
            if (result.hasPrevious && result.files.length > 0)
                result.previousCursor = filePageCursor(queryToken,
                    result.files[0], limit);
            return result;
        }

        /** Build a keyset file cursor encoded as an opaque catalog cursor.
         *
         * Params:
         *     queryToken = Binding token for the source/query/sort.
         *     pivot = Row the cursor is anchored at.
         *     limit = Page size the cursor is bound to.
         * Returns: An opaque cursor whose index field is zero.
         */
        CatalogPageCursor filePageCursor(string queryToken, CatalogFile pivot,
            size_t limit) const
        {
            const auto id = repositoryFileCursorId(pivot.referenceId);
            const auto path64 = Base64.encode(cast(const(ubyte)[]) pivot.relativePath);
            auto token = cast(string) (queryToken ~ "\0cursor\0" ~ id.to!string
                ~ "\0" ~ pivot.size.to!string ~ "\0" ~ path64);
            return CatalogPageCursor(cast(size_t) 0, limit, token);
        }

        /** Decode the repository row id encoded in a file cursor position.
         *
         * Physical references yield their positive row id; archive-member
         * references yield the negated member id.
         *
         * Params:
         *     referenceId = Reference identity anchored by the cursor.
         * Returns: The positive physical id or negated archive-member id.
         * Throws: `CatalogBackendException` with `invalidIdentifier` for a
         *     malformed or foreign identity.
         */
        long repositoryFileCursorId(ReferenceId referenceId) const
        {
            const auto archivePrefix = sourceToken ~ ":archive-reference:";
            if (referenceId.adapterToken.startsWith(archivePrefix))
            {
                const auto identity = referenceId.adapterToken[archivePrefix.length .. $];
                size_t separator = size_t.max;
                foreach_reverse (index, character; identity)
                    if (character == ':')
                    {
                        separator = index;
                        break;
                    }
                if (separator != size_t.max && separator + 1 < identity.length)
                {
                    try
                    {
                        const auto parentToken = identity[0 .. separator];
                        auto entryId = to!long(identity[separator + 1 .. $]);
                        auto parentParts = parentToken.split(":");
                        bool validParent = parentParts.length > 0
                            && parentParts[0].startsWith("p")
                            && to!long(parentParts[0][1 .. $]) > 0;
                        if (validParent && parentParts.length > 1)
                            foreach (part; parentParts[1 .. $])
                                validParent = validParent && to!long(part) > 0;
                        if (validParent && entryId > 0)
                            return -entryId;
                    }
                    catch (Exception)
                    {
                    }
                }
                throw new CatalogBackendException(
                    CatalogBackendErrorCode.invalidIdentifier,
                    "Malformed archive-member reference identity.");
            }
            return parseIdentity(referenceId.adapterToken, "reference");
        }

        /** Decode and validate an opaque catalog cursor for file paging.
         *
         * Params:
         *     cursor = Cursor returned by this backend.
         *     limit = Expected page size.
         *     queryToken = Expected source/query/sort binding token.
         * Returns: The keyset position encoded in the cursor.
         * Throws: `CatalogBackendException` with `invalidCursor` when the cursor,
         *     page size, binding token, or payload is invalid.
         */
        RepositoryFileCursor parseFileCursor(CatalogPageCursor cursor,
            size_t limit, string queryToken) const
        {
            if (!cursor.isValid || cursor.adapterPageSize != limit)
                throw invalidCursor("Catalog cursor does not match this page size.");
            const auto prefix = queryToken ~ "\0cursor\0";
            auto token = cursor.adapterQueryToken;
            if (!token.startsWith(prefix))
                throw invalidCursor("Catalog cursor does not match this source or query.");
            auto parts = token[prefix.length .. $].split("\0");
            if (parts.length != 3)
                throw invalidCursor("Malformed SQLite file cursor.");
            try
            {
                RepositoryFileCursor result;
                result.id = to!long(parts[0]);
                result.size = to!ulong(parts[1]);
                result.relativePath = cast(string) Base64.decode(parts[2]);
                if (result.id != 0)
                    return result;
            }
            catch (Exception)
            {
            }
            throw invalidCursor("Malformed SQLite file cursor.");
        }

        /** Build a repository directory query using an explicit filter.
         *
         * Params:
         *     query = Catalog directory query supplying the parent.
         *     filter = Filters that override the query's own filter.
         * Returns: The repository query with filters applied.
         */
        RepositoryDirectoryQuery repositoryDirectoryQuery(
            CatalogDirectoryQuery query, CatalogFilter filter) const
        {
            auto result = repositoryDirectoryQuery(query);
            applyFilter(result, filter);
            return result;
        }

        /** Build a repository directory query from a catalog directory query.
         *
         * Params:
         *     query = Parent directory and filters to translate.
         * Returns: The repository query with filters applied.
         */
        RepositoryDirectoryQuery repositoryDirectoryQuery(
            CatalogDirectoryQuery query) const
        {
            RepositoryDirectoryQuery result;
            result.parentId = directoryDatabaseId(query.parentId);
            applyFilter(result, query.filter);
            return result;
        }

        /** Build a repository file query from a catalog file query.
         *
         * Params:
         *     query = Directory scope, filters, and sort order to translate.
         * Returns: The repository query with filters and sort order applied.
         */
        RepositoryFileQuery repositoryFileQuery(CatalogFileQuery query) const
        {
            RepositoryFileQuery result;
            result.directoryId = directoryDatabaseId(query.directoryId);
            applyFilter(result, query.filter);
            final switch (query.sortOrder)
            {
            case CatalogSortOrder.pathAscending:
                result.sortOrder = RepositoryFileSortOrder.pathAscending;
                break;
            case CatalogSortOrder.pathDescending:
                result.sortOrder = RepositoryFileSortOrder.pathDescending;
                break;
            case CatalogSortOrder.sizeAscending:
                result.sortOrder = RepositoryFileSortOrder.sizeAscending;
                break;
            case CatalogSortOrder.sizeDescending:
                result.sortOrder = RepositoryFileSortOrder.sizeDescending;
                break;
            }
            return result;
        }

        /** Copy catalog filters into a repository directory query.
         *
         * Params:
         *     query = Repository query updated in place.
         *     filter = Source-neutral filters to copy.
         */
        void applyFilter(ref RepositoryDirectoryQuery query, CatalogFilter filter) const
        {
            query.text = filter.pathText;
            query.caseSensitive = filter.caseSensitive;
            query.video = filter.video;
            query.audio = filter.audio;
            query.image = filter.image;
            query.textStream = filter.text;
            query.mediaNegated = filter.mediaNegated;
            query.fileType = filter.fileType;
            query.archive = filter.archive;
            query.torrent = filter.torrent;
            query.availableOnly = filter.availableOnly;
            query.includeArchiveMembers = filter.includeArchiveMembers;
        }

        /** Copy catalog filters into a repository file query.
         *
         * Params:
         *     query = Repository query updated in place.
         *     filter = Source-neutral filters to copy.
         */
        void applyFilter(ref RepositoryFileQuery query, CatalogFilter filter) const
        {
            query.text = filter.pathText;
            query.caseSensitive = filter.caseSensitive;
            query.video = filter.video;
            query.audio = filter.audio;
            query.image = filter.image;
            query.textStream = filter.text;
            query.mediaNegated = filter.mediaNegated;
            query.fileType = filter.fileType;
            query.archive = filter.archive;
            query.torrent = filter.torrent;
            query.availableOnly = filter.availableOnly;
            query.includeArchiveMembers = filter.includeArchiveMembers;
        }

        /** Build the source/version/query binding token for directory cursors.
         *
         * Params:
         *     repository = Open repository supplying the source version.
         *     query = Directory query whose parent and filter are encoded.
         * Returns: A token that changes when the source or query changes.
         */
        string directoryQueryToken(Repository repository,
            CatalogDirectoryQuery query) const
        {
            return sourceToken ~ "\0" ~ sourceVersion(repository) ~ "\0dirs\0"
                ~ query.parentId.adapterToken ~ "\0" ~ filterToken(query.filter);
        }

        /** Build the source/version/query binding token for file cursors.
         *
         * Params:
         *     repository = Open repository supplying the source version.
         *     query = File query whose directory, filter, and sort are encoded.
         * Returns: A token that changes when the source or query changes.
         */
        string fileQueryToken(Repository repository, CatalogFileQuery query) const
        {
            return sourceToken ~ "\0" ~ sourceVersion(repository) ~ "\0files\0"
                ~ query.directoryId.adapterToken ~ "\0" ~ filterToken(query.filter)
                ~ "\0" ~ (cast(int) query.sortOrder).to!string;
        }

        /** Build the source/version/family binding token for detail cursors.
         *
         * Params:
         *     repository = Open repository supplying the source version.
         *     family = Detail family key (`archive`, `torrent`, ...).
         *     blobId = Content blob id the detail page belongs to.
         * Returns: A token that changes when the source or detail family changes.
         */
        string detailQueryToken(Repository repository, string family,
            long blobId) const
        {
            return sourceToken ~ "\0" ~ sourceVersion(repository) ~ "\0"
                ~ family ~ "\0" ~ blobId.to!string;
        }

        /** Serialize filter flags into a stable cursor-binding token.
         *
         * Params:
         *     filter = Filters to encode.
         * Returns: A delimiter-joined token that changes with every flag.
         */
        string filterToken(CatalogFilter filter) const
        {
            return filter.pathText ~ "\0" ~ (filter.caseSensitive ? "1" : "0")
                ~ (filter.video ? "1" : "0") ~ (filter.audio ? "1" : "0")
                ~ (filter.image ? "1" : "0") ~ (filter.text ? "1" : "0")
                ~ (filter.mediaNegated ? "1" : "0") ~ (filter.fileType ? "1" : "0")
                ~ (filter.archive ? "1" : "0") ~ (filter.torrent ? "1" : "0")
                ~ (filter.availableOnly ? "1" : "0")
                ~ (filter.includeArchiveMembers ? "1" : "0");
        }

        /** Validate a page request and return its row offset.
         *
         * Params:
         *     request = Requested limit and optional cursor.
         *     queryToken = Expected source/query binding token.
         * Returns: Zero for the first page, otherwise the cursor's row offset.
         * Throws: `CatalogBackendException` with `invalidCursor` for a bad limit,
         *     a mismatched cursor, or an out-of-range offset.
         */
        size_t cursorOffset(CatalogPageRequest request, string queryToken) const
        {
            if (request.limit == 0 || request.limit >= cast(size_t) long.max)
                throw invalidCursor("Catalog page limit is invalid.");
            if (!request.cursor.isValid)
                return 0;
            if (request.cursor.adapterPageSize != request.limit
                || request.cursor.adapterQueryToken != queryToken)
                throw invalidCursor("Catalog cursor does not match this source or query.");
            if (request.cursor.adapterIndex > cast(size_t) long.max)
                throw invalidCursor("Catalog cursor offset is out of range.");
            return request.cursor.adapterIndex;
        }

        /** Validate that a page limit is positive and representable as `long`.
         *
         * Params:
         *     request = Page request whose limit is checked.
         * Throws: `CatalogBackendException` with `invalidCursor` when the limit is
         *     zero or too large.
         */
        void validatePageRequest(CatalogPageRequest request) const
        {
            if (request.limit == 0 || request.limit >= cast(size_t) long.max)
                throw invalidCursor("Catalog page limit is invalid.");
        }

        /** Create a typed invalid-cursor exception.
         *
         * Params:
         *     message = Diagnostic message for the failure.
         * Returns: A new `CatalogBackendException` with `invalidCursor`.
         */
        CatalogBackendException invalidCursor(string message) const
        {
            return new CatalogBackendException(CatalogBackendErrorCode.invalidCursor,
                message);
        }

        /** Count matching child directories by walking bounded query pages.
         *
         * Params:
         *     repository = Open repository to query.
         *     parent = Parent directory scope.
         *     filter = Filters applied to the count.
         * Returns: The number of matching child directories.
         * Throws: `CatalogBackendException` with `backendFailure` when a page query
         *     fails.
         */
        size_t countDirectories(Repository repository, CatalogDirectoryQuery parent,
            CatalogFilter filter) const
        {
            size_t result;
            size_t offset;
            while (true)
            {
                auto query = repositoryDirectoryQuery(parent, filter);
                query.offset = offset;
                query.limit = catalogPageSize;
                const auto rows = repository.listDirectories(query);
                result += rows.length;
                if (rows.length < catalogPageSize)
                    break;
                offset += rows.length;
            }
            return result;
        }

        /** Visit every file below the source root that matches a filter.
         *
         * Root-level files are visited first, then child directories are walked
         * recursively in bounded pages.
         *
         * Params:
         *     repository = Open repository to query.
         *     filter = Filters applied to file and directory pages.
         *     pathPrefix = Optional path prefix used to prune directories.
         *     visit = Callback invoked for each matching file.
         * Throws: `CatalogBackendException` with `backendFailure` when a page query
         *     fails.
         */
        void walkMatchingFiles(Repository repository, CatalogFilter filter,
            string pathPrefix, void delegate(RepositoryFile) visit) const
        {
            RepositoryFileQuery rootFiles;
            applyFilter(rootFiles, filter);
            visitFilePages(repository, rootFiles, pathPrefix, visit);
            walkDirectoryChildren(repository, CatalogDirectoryQuery.init, filter,
                pathPrefix, visit);
        }

        /** Recursively visit files under one directory in bounded pages.
         *
         * Params:
         *     repository = Open repository to query.
         *     parent = Directory whose children are walked.
         *     filter = Filters applied to file and directory pages.
         *     pathPrefix = Optional path prefix used to prune directories.
         *     visit = Callback invoked for each matching file.
         * Throws: `CatalogBackendException` with `backendFailure` when a page query
         *     fails.
         */
        void walkDirectoryChildren(Repository repository,
            CatalogDirectoryQuery parent, CatalogFilter filter, string pathPrefix,
            void delegate(RepositoryFile) visit) const
        {
            size_t offset;
            while (true)
            {
                auto query = repositoryDirectoryQuery(parent, filter);
                query.offset = offset;
                query.limit = catalogPageSize;
                auto directories = repository.listDirectories(query);
                foreach (directory; directories)
                {
                    if (!directoryCanContainPrefix(directory.relativePath, pathPrefix))
                        continue;
                    CatalogFileQuery filesQuery;
                    filesQuery.directoryId = directoryId(directory.id);
                    filesQuery.filter = filter;
                    visitFilePages(repository, repositoryFileQuery(filesQuery),
                        pathPrefix, visit);
                    CatalogDirectoryQuery child;
                    child.parentId = directoryId(directory.id);
                    walkDirectoryChildren(repository, child, filter, pathPrefix, visit);
                }
                if (directories.length < catalogPageSize)
                    break;
                offset += directories.length;
            }
        }

        /** Visit all files matching a query, following keyset pages.
         *
         * Params:
         *     repository = Open repository to query.
         *     query = File query; its limit is overwritten with the internal page
         *         size.
         *     pathPrefix = Optional path prefix used to filter visited files.
         *     visit = Callback invoked for each file within the prefix.
         * Throws: `CatalogBackendException` with `backendFailure` when a page query
         *     fails.
         */
        void visitFilePages(Repository repository, RepositoryFileQuery query,
            string pathPrefix, void delegate(RepositoryFile) visit) const
        {
            query.limit = catalogPageSize;
            auto page = repository.listFilesPage(query);
            while (true)
            {
                foreach (file; page.files)
                    if (withinPathPrefix(file.relativePath, pathPrefix))
                        visit(file);
                if (!page.hasMore)
                    break;
                page = repository.nextFilesPage(query, page.nextCursor);
            }
        }

        /** Return whether a directory subtree can contain the path prefix.
         *
         * Params:
         *     directory = Normalized directory path.
         *     prefix = Normalized path prefix; empty matches every directory.
         * Returns: `true` when the prefix is inside or above the directory.
         */
        bool directoryCanContainPrefix(string directory, string prefix) const
        {
            if (prefix.length == 0)
                return true;
            return directory == prefix || directory.startsWith(prefix ~ "/")
                || prefix.startsWith(directory ~ "/");
        }

        /** Return whether a path is equal to or below a prefix.
         *
         * Both the physical path separator and the archive virtual-path separator
         * are accepted.
         *
         * Params:
         *     path = Normalized reference path.
         *     prefix = Normalized path prefix; empty matches every path.
         * Returns: `true` when the path is the prefix or lies below it.
         */
        bool withinPathPrefix(string path, string prefix) const
        {
            return prefix.length == 0 || path == prefix
                || path.startsWith(prefix ~ "/")
                || path.startsWith(prefix ~ archivePathSeparator());
        }

        /** Return whether a filter changes any query-visible condition.
         *
         * Params:
         *     filter = Source-neutral filter to inspect.
         * Returns: `true` when at least one filter field is active.
         */
        bool hasActiveFilter(CatalogFilter filter) const
        {
            return filter.pathText.length > 0 || filter.video || filter.audio
                || filter.image || filter.text || filter.fileType || filter.archive
                || filter.torrent || filter.availableOnly || filter.includeArchiveMembers;
        }
}
