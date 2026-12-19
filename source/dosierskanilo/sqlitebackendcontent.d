/** SQLite catalog backend content, reference, torrent, and projection members.
 *
 * Members are mixed into `SqliteCatalogBackend`; see sqlitecatalogbackend.d.
 *
 * Authors: Carsten Schlote, schlote@vahanus.net
 * Copyright: Carsten Schlote, licensed under GPL-3.0-only
 * License: GPL-3.0-only
 */
module dosierskanilo.sqlitebackendcontent;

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

/** SQLite catalog backend content, reference, torrent, and projection members. */
mixin template SqliteBackendContent()
{
        /** List deduplicated content rows for table-oriented projections.
         *
         * Params:
         *     query = Content filters applied by the repository query.
         *     page = Requested limit and optional continuation cursor.
         * Returns: The bounded content page with total row count.
         * Throws: `CatalogBackendException` with `closed`, `invalidCursor`, or
         *     `backendFailure`.
         */
        override CatalogContentPage listContents(CatalogContentQuery query,
            CatalogPageRequest page = CatalogPageRequest.init)
        {
            return withRepository((Repository repository) {
                validatePageRequest(page);
                const auto queryToken = contentQueryToken(repository, query);
                const auto offset = cursorOffset(page, queryToken);
                RepositoryQueryOptions options;
                options.offset = offset;
                options.limit = page.limit + 1;
                options.text = query.filter.pathText;
                options.caseSensitive = query.filter.caseSensitive;
                options.video = query.filter.video;
                options.audio = query.filter.audio;
                options.image = query.filter.image;
                options.textStream = query.filter.text;
                options.mediaNegated = query.filter.mediaNegated;
                options.fileType = query.filter.fileType;
                options.archive = query.filter.archive;
                options.torrent = query.filter.torrent;
                options.referencedOnly = true;
                JsonExportOptions exportOptions;
                exportOptions.absolutePaths = false;
                exportOptions.includeDetails = false;
                auto source = repository.loadCatalogQueryPageWithIds(options,
                    exportOptions);

                CatalogContentPage result;
                result.total = source.total;
                const auto count = source.blobs.length < page.limit
                    ? source.blobs.length : page.limit;
                foreach (index; 0 .. count)
                {
                    const blob = source.blobs[index];
                    CatalogContentRow row;
                    row.id = contentId(source.blobIds[index]);
                    foreach (spec; blob.fileSpecs)
                        if (row.displayPath.length == 0
                            || spec.fileName < row.displayPath)
                            row.displayPath = spec.fileName;
                    if (row.displayPath.length > 0)
                        row.displayName = archiveDisplayBaseName(row.displayPath);
                    row.size = blob.fileSize;
                    row.referenceCount = blob.fileSpecs.length;
                    row.fingerprint = fingerprintFor(blob.fileSize, blob.checkSums);
                    const auto flags = source.flags[index];
                    row.hasFileType = flags.hasFileType;
                    row.hasMedia = flags.hasMedia;
                    row.hasVideo = flags.hasVideo;
                    row.hasAudio = flags.hasAudio;
                    row.hasImage = flags.hasImage;
                    row.hasText = flags.hasText;
                    row.hasArchive = flags.hasArchive;
                    row.hasTorrent = flags.hasTorrent;
                    result.rows ~= row;
                }
                result.hasPrevious = offset > 0;
                if (result.hasPrevious)
                    result.previousCursor = CatalogPageCursor(offset > page.limit
                        ? offset - page.limit : 0, page.limit, queryToken);
                result.hasMore = source.blobs.length > page.limit;
                if (result.hasMore)
                    result.nextCursor = CatalogPageCursor(offset + result.rows.length,
                        page.limit, queryToken);
                return result;
            });
        }

        /** Build the source/version/query binding token for content cursors.
         *
         * Params:
         *     repository = Open repository supplying the source version.
         *     query = Content query whose filter is encoded.
         * Returns: A token that changes when the source or filter changes.
         */
        string contentQueryToken(Repository repository,
            CatalogContentQuery query) const
        {
            return sourceToken ~ "\0" ~ sourceVersion(repository) ~ "\0contents\0"
                ~ filterToken(query.filter);
        }

        /** Load one detached content snapshot, including only requested details.
         *
         * The full blob is loaded and then masked so extractor statuses match the
         * JSON backend even for masked requests.
         *
         * Params:
         *     contentId = Content identity issued by this backend.
         *     details = Detail families to include in the snapshot.
         * Returns: The requested content snapshot.
         * Throws: `CatalogBackendException` with `invalidIdentifier` for an
         *     unknown identity, or `closed`/`backendFailure`.
         */
        override CatalogContentSnapshot loadContent(ContentId contentId,
            CatalogDetailMask details = CatalogDetailMask.init)
        {
            return withRepository((Repository repository) {
                auto blobId = parseIdentity(contentId.adapterToken, "content");
                /* Load the full snapshot and mask it afterwards, matching the
                 * JSON backend's extractor statuses even for masked requests. */
                JsonExportOptions options;
                options.absolutePaths = false;
                options.includeDetails = true;
                options.includeArchiveEntries = true;
                options.includeTorrentFiles = true;
                options.allowUnreferencedContent = true;
                auto blob = repository.loadBlobDetails(blobId, options);
                if (blob is null)
                    throw new CatalogBackendException(
                        CatalogBackendErrorCode.invalidIdentifier,
                        "Unknown SQLite content identity.");
                auto snapshot = snapshotFor(blob, contentId, details);
                populateArchiveSummary(repository, blobId,
                    blob.archiveIndexKnown || blob.archiveSpecs !is null, snapshot);
                if (!details.archiveSummary)
                {
                    snapshot.hasArchive = false;
                    snapshot.archiveSummary = CatalogArchiveSummary.init;
                }
                return snapshot;
            });
        }

        /** Resolve a root-relative directory path to its identity.
         *
         * Params:
         *     relativePath = Normalized path; empty or "." denotes the root.
         * Returns: The matching identity, or an invalid ID when unresolved.
         * Throws: `CatalogBackendException` with `closed` or `backendFailure`.
         */
        override DirectoryId resolveDirectory(string relativePath)
        {
            return withRepository((Repository repository) {
                if (relativePath.length == 0 || relativePath == ".")
                    return DirectoryId.init;
                const auto id = repository.directoryIdByRelativePath(relativePath);
                return id == 0 ? DirectoryId.init : directoryId(id);
            });
        }

        /** Resolve a root-relative reference or virtual member path.
         *
         * Params:
         *     relativePath = Normalized reference path.
         * Returns: The matching identity, or an invalid ID when unresolved.
         * Throws: `CatalogBackendException` with `closed` or `backendFailure`.
         */
        override ReferenceId resolveReference(string relativePath)
        {
            return withRepository((Repository repository) {
                auto file = repository.fileReferenceByRelativePath(relativePath);
                return file.id == 0 ? ReferenceId.init : catalogFile(file).referenceId;
            });
        }

        /** Load one reference row by typed identity.
         *
         * Params:
         *     referenceId = Reference identity issued by this backend.
         * Returns: The matching detached reference row.
         * Throws: `CatalogBackendException` with `invalidIdentifier` for an
         *     unknown or foreign identity, or `closed`/`backendFailure`.
         */
        override CatalogFile loadReference(ReferenceId referenceId)
        {
            return withRepository((Repository repository) {
                return catalogFileForReference(repository, referenceId);
            });
        }

        /** Extract the repository file id embedded in a reference identity.
         *
         * Archive-member identities encode the referenced row id after the last
         * colon; their negative value distinguishes them from physical references.
         *
         * Params:
         *     referenceId = Physical or archive-member reference identity.
         * Returns: The positive physical file id, or the negated member id for
         *     archive-member identities.
         * Throws: `CatalogBackendException` with `invalidIdentifier` for a foreign
         *     or malformed identity.
         */
        long referenceFileId(ReferenceId referenceId) const
        {
            const auto token = referenceId.adapterToken;
            const auto physicalPrefix = sourceToken ~ ":reference:";
            if (token.startsWith(physicalPrefix))
                return parseIdentity(token, "reference");
            const auto archivePrefix = sourceToken ~ ":archive-reference:";
            if (!token.startsWith(archivePrefix))
                throw new CatalogBackendException(
                    CatalogBackendErrorCode.invalidIdentifier,
                    "Identifier belongs to a different SQLite catalog source.");
            const auto identity = token[archivePrefix.length .. $];
            const auto components = identity.split(":");
            if (components.length < 2)
                throw new CatalogBackendException(
                    CatalogBackendErrorCode.invalidIdentifier,
                    "Malformed archive-member reference identity.");
            long fileId;
            try
                fileId = to!long(components[$ - 1]);
            catch (Exception)
                throw new CatalogBackendException(
                    CatalogBackendErrorCode.invalidIdentifier,
                    "Malformed archive-member reference identity.");
            if (fileId <= 0)
                throw new CatalogBackendException(
                    CatalogBackendErrorCode.invalidIdentifier,
                    "Malformed archive-member reference identity.");
            return fileId;
        }

        /** Load and validate the file row behind a reference identity.
         *
         * Params:
         *     repository = Open repository used for lookups.
         *     referenceId = Reference identity issued by this backend.
         * Returns: The detached reference row.
         * Throws: `CatalogBackendException` with `invalidIdentifier` when the row
         *     is missing or its stored path no longer matches the identity.
         */
        CatalogFile catalogFileForReference(Repository repository,
            ReferenceId referenceId) const
        {
            auto file = repository.fileReference(referenceFileId(referenceId));
            if (file.id == 0)
                throw new CatalogBackendException(
                    CatalogBackendErrorCode.invalidIdentifier,
                    "Unknown SQLite reference identity.");
            auto result = catalogFile(file);
            if (result.referenceId != referenceId)
                throw new CatalogBackendException(
                    CatalogBackendErrorCode.invalidIdentifier,
                    "Reference identity does not match its stored path.");
            return result;
        }

        /** Page through torrent manifest descriptors for one content record.
         *
         * Params:
         *     contentId = Content identity of an indexed torrent.
         *     page = Requested limit and optional continuation cursor.
         * Returns: The bounded torrent-entry page.
         * Throws: `CatalogBackendException` with `invalidIdentifier`,
         *     `invalidCursor`, `closed`, or `backendFailure`.
         */
        override CatalogTorrentEntryPage listTorrentEntries(ContentId contentId,
            CatalogPageRequest page = CatalogPageRequest.init)
        {
            return withRepository((Repository repository) {
                validatePageRequest(page);
                const auto blobId = parseIdentity(contentId.adapterToken, "content");
                requireKnownContent(repository, blobId);
                const auto queryToken = detailQueryToken(repository, "torrent", blobId);
                const auto offset = cursorOffset(page, queryToken);
                RepositoryTorrentQuery query;
                query.blobId = blobId;
                query.offset = offset;
                query.limit = page.limit + 1;
                auto rows = repository.listTorrentFiles(query);
                if (rows.length == 0 && offset > 0)
                {
                    query.offset = offset - 1;
                    query.limit = 1;
                    if (repository.listTorrentFiles(query).length == 0)
                        throw invalidCursor("Torrent entry cursor is outside the result sequence.");
                }
                CatalogTorrentEntryPage result;
                const auto count = rows.length < page.limit ? rows.length : page.limit;
                foreach (row; rows[0 .. count])
                    result.entries ~= CatalogTorrentManifestEntry(
                        row.relativePath.split("/"), row.size);
                result.hasMore = rows.length > page.limit;
                if (result.hasMore)
                    result.nextCursor = CatalogPageCursor(offset + count,
                        page.limit, queryToken);
                return result;
            });
        }

        /** Require that a content blob exists in the repository.
         *
         * Params:
         *     repository = Open repository to inspect.
         *     blobId = Content blob id.
         * Throws: `CatalogBackendException` with `invalidIdentifier` when the
         *     fingerprint lookup returns nothing.
         */
        void requireKnownContent(Repository repository, long blobId) const
        {
            if (repository.loadBlobFingerprint(blobId) is null)
                throw new CatalogBackendException(
                    CatalogBackendErrorCode.invalidIdentifier,
                    "Unknown SQLite content identity.");
        }

        /** Wrap a positive content blob id as a source-scoped content identity.
         *
         * Params:
         *     id = Positive content blob id.
         * Returns: The source-scoped content identity.
         * Throws: `CatalogBackendException` with `invalidIdentifier` when `id` is
         *     not positive.
         */
        ContentId contentId(long id) const
        {
            return ContentId(identityToken("content", id));
        }

        /** Wrap a positive directory row id as a source-scoped directory identity.
         *
         * Params:
         *     id = Positive directory row id.
         * Returns: The source-scoped directory identity.
         * Throws: `CatalogBackendException` with `invalidIdentifier` when `id` is
         *     not positive.
         */
        DirectoryId directoryId(long id) const
        {
            return DirectoryId(identityToken("directory", id));
        }

        /** Decode a directory identity to its database row id.
         *
         * Params:
         *     id = Directory identity.
         * Returns: The row id, or zero for an invalid identity.
         * Throws: `CatalogBackendException` with `invalidIdentifier` for a foreign
         *     or malformed token.
         */
        long directoryDatabaseId(DirectoryId id) const
        {
            return id.isValid ? parseIdentity(id.adapterToken, "directory") : 0;
        }

        /** Project one repository file row into the storage-neutral file model.
         *
         * Archive members receive archive-entry identities and locators; physical
         * rows receive file identities and root-relative physical locators.
         *
         * Params:
         *     file = Repository file row to convert.
         * Returns: The detached catalog file row.
         * Throws: `CatalogBackendException` with `backendFailure` when a physical
         *     row contains an invalid relative path.
         */
        CatalogFile catalogFile(RepositoryFile file) const
        {
            CatalogFile result;
            if (file.archiveMember)
            {
                const auto containerReferenceId = archiveContainerReference(
                    file.archiveContainerIdentity);
                result.referenceId = archiveMemberReferenceId(
                    file.archiveContainerIdentity, file.archiveEntryId);
                result.locator = ContentLocator.entry(
                    containerReferenceId,
                    ArchiveEntryId(archiveEntryToken(file.archiveContainerBlobId,
                        file.archiveEntryId)));
            }
            else
            {
                result.referenceId = ReferenceId(identityToken("reference", file.id));
                try
                    result.locator = ContentLocator.file(
                        parseArchiveVirtualPath(file.relativePath).physicalPath);
                catch (CatalogBackendException failure)
                    throw new CatalogBackendException(CatalogBackendErrorCode.backendFailure,
                        "Repository contains an invalid relative path: " ~ failure.msg);
            }
            result.contentId = contentId(file.blobId);
            if (file.directoryId > 0)
                result.directoryId = directoryId(file.directoryId);
            result.name = file.name;
            result.relativePath = file.relativePath;
            result.size = file.size;
            result.modifiedAt = file.modifiedAt;
            result.availability = file.present ? CatalogReferenceAvailability.available
                : CatalogReferenceAvailability.unavailable;
            result.hasFileType = file.hasFileType;
            result.hasMedia = file.hasMedia;
            result.hasVideo = file.hasVideo;
            result.hasAudio = file.hasAudio;
            result.hasImage = file.hasImage;
            result.hasText = file.hasText;
            result.hasArchive = file.hasArchive;
            result.hasTorrent = file.hasTorrent;
            return result;
        }

        /** Build a masked content snapshot from a fully loaded blob.
         *
         * Params:
         *     blob = Fully loaded blob details.
         *     id = Content identity to store in the snapshot.
         *     details = Detail families to include.
         * Returns: The content snapshot with extractor statuses.
         */
        CatalogContentSnapshot snapshotFor(NamedBinaryBlob blob, ContentId id,
            CatalogDetailMask details) const
        {
            CatalogContentSnapshot result;
            result.id = id;
            if (details.fingerprint)
                result.fingerprint = fingerprintFor(blob.fileSize, blob.checkSums);
            if (details.fileType)
                result.fileType = blob.fileType;
            if (details.media)
                result.mediaStreams = mediaStreamsFor(blob);
            if (details.archiveSummary)
            {
                result.hasArchive = blob.archiveIndexKnown
                    || blob.archiveSpecs !is null;
                result.archiveSummary.indexKnown = result.hasArchive;
            }
            if (details.torrentSummary && blob.torrentInfo !is null)
            {
                result.hasTorrent = true;
                result.torrentSummary.name = blob.torrentInfo.name;
                result.torrentSummary.magnetUri = blob.torrentInfo.magnetURI;
                result.torrentSummary.totalSize = blob.torrentInfo.totalSize;
                result.torrentSummary.isMultiFile = blob.torrentInfo.isMultiFile;
                result.torrentSummary.infoHashHex = blob.torrentInfo.infoHashHex;
                result.torrentSummary.announce = blob.torrentInfo.announce;
                result.torrentSummary.pieceLength = blob.torrentInfo.pieceLength;
                result.torrentSummary.piecesCount = blob.torrentInfo.piecesCount;
                result.torrentSummary.fileListAvailable = blob.torrentInfo.files !is null;
            }

            CatalogExtractorStatus checksumStatus;
            checksumStatus.extractor = "checksums";
            checksumStatus.state = blob.checkSums.hasDigests
                ? (fingerprintFor(blob.fileSize, blob.checkSums).complete
                    ? CatalogExtractorState.completed : CatalogExtractorState.failed)
                : CatalogExtractorState.notRequested;
            result.extractors ~= checksumStatus;
            CatalogExtractorStatus fileTypeStatus;
            fileTypeStatus.extractor = "fileType";
            fileTypeStatus.state = blob.fileType.length > 0
                ? CatalogExtractorState.completed : CatalogExtractorState.notRequested;
            result.extractors ~= fileTypeStatus;
            CatalogExtractorStatus mediaStatus;
            mediaStatus.extractor = "mediaInfo";
            mediaStatus.state = blob.mediaInfoSig is null
                ? CatalogExtractorState.notRequested
                : (blob.mediaInfoSig.empty ? CatalogExtractorState.empty
                    : CatalogExtractorState.completed);
            result.extractors ~= mediaStatus;
            CatalogExtractorStatus archiveStatus;
            archiveStatus.extractor = "archives";
            if (!blob.archiveIndexKnown && blob.archiveSpecs is null)
                archiveStatus.state = CatalogExtractorState.notRequested;
            else if (blob.archiveSpecs !is null && blob.archiveSpecs.length > 0)
                archiveStatus.state = CatalogExtractorState.completed;
            else
                archiveStatus.state = CatalogExtractorState.empty;
            result.extractors ~= archiveStatus;
            CatalogExtractorStatus torrentStatus;
            torrentStatus.extractor = "torrents";
            torrentStatus.state = blob.torrentInfo is null
                ? CatalogExtractorState.notRequested : CatalogExtractorState.completed;
            result.extractors ~= torrentStatus;
            return result;
        }

        /** Build known digests and completeness state from repository checksums.
         *
         * Only digests with the expected MD5/SHA-1/XXH64 lengths contribute to a
         * complete fingerprint.
         *
         * Params:
         *     size = Content length in bytes.
         *     checksums = Stored checksums for the content.
         * Returns: The fingerprint with available digests.
         */
        CatalogContentFingerprint fingerprintFor(size_t size,
            CheckSums checksums) const
        {
            CatalogContentFingerprint result;
            result.size = size;
            bool valid = true;
            try
            {
                auto md5 = checksums.get_md5sum;
                auto sha1 = checksums.get_sha1sum;
                auto xxh64 = checksums.get_xxh64;
                if (md5.length > 0)
                    result.digests ~= CatalogDigest("md5", md5.dup);
                if (sha1.length > 0)
                    result.digests ~= CatalogDigest("sha1", sha1.dup);
                if (xxh64.length > 0)
                    result.digests ~= CatalogDigest("xxh64", xxh64.dup);
                valid = md5.length == 16 && sha1.length == 20 && xxh64.length == 8;
            }
            catch (Exception)
                valid = false;
            result.complete = checksums.hasDigests && valid;
            return result;
        }

        /** Convert stored media info into the storage-neutral stream list.
         *
         * Params:
         *     blob = Blob whose media signature is converted.
         * Returns: Image, video, audio, and text streams; empty when no media info
         *     is stored.
         */
        CatalogMediaStream[] mediaStreamsFor(NamedBinaryBlob blob) const
        {
            CatalogMediaStream[] result;
            if (blob.mediaInfoSig is null)
                return result;
            foreach (stream; blob.mediaInfoSig.imageStreams)
            {
                CatalogMediaStream item;
                item.kind = CatalogMediaKind.image;
                item.index = stream.index;
                item.format = stream.format;
                item.width = stream.width;
                item.height = stream.height;
                result ~= item;
            }
            foreach (stream; blob.mediaInfoSig.videoStreams)
            {
                CatalogMediaStream item;
                item.kind = CatalogMediaKind.video;
                item.index = stream.index;
                item.language = stream.language;
                item.format = stream.format;
                item.width = stream.width;
                item.height = stream.height;
                item.frameRate = stream.frameRate;
                item.bitRate = stream.bitRate;
                item.duration = stream.duration;
                result ~= item;
            }
            foreach (stream; blob.mediaInfoSig.audioStreams)
            {
                CatalogMediaStream item;
                item.kind = CatalogMediaKind.audio;
                item.index = stream.index;
                item.language = stream.language;
                item.format = stream.format;
                item.channels = cast(uint) stream.channels;
                item.bitRate = stream.bitRate;
                item.duration = stream.duration;
                result ~= item;
            }
            foreach (stream; blob.mediaInfoSig.textStreams)
            {
                CatalogMediaStream item;
                item.kind = CatalogMediaKind.text;
                item.index = stream.index;
                item.language = stream.language;
                item.format = stream.format;
                item.frameRate = stream.frameRate;
                item.bitRate = stream.bitRate;
                item.duration = stream.duration;
                result ~= item;
            }
            return result;
        }

        /** Fill archive entry counts and extractor state into a snapshot.
         *
         * Params:
         *     repository = Open repository to query.
         *     blobId = Content blob id whose archive index is counted.
         *     indexKnown = Whether the caller already knows an index exists.
         *     snapshot = Snapshot updated in place, including its archive extractor
         *         status.
         * Throws: `CatalogBackendException` with `backendFailure` when a page
         *     query fails.
         */
        void populateArchiveSummary(Repository repository, long blobId,
            bool indexKnown, ref CatalogContentSnapshot snapshot) const
        {
            snapshot.archiveSummary.indexKnown = indexKnown;
            snapshot.hasArchive = indexKnown;
            /* Non-archive content has no member index to summarize. Skipping the
             * query keeps the per-selection detail load independent of the
             * catalog size. */
            if (indexKnown)
            {
                auto summaryStarted = MonoTime.currTime;
                /* One grouped query replaces paging through the complete member
                 * index; large archives otherwise dominated the per-selection
                 * detail load. The summary is optional: a query failure must not
                 * break the detail preview. */
                try
                {
                    const auto summary = repository.archiveEntrySummary(blobId);
                    logLineVerbose("[details] summary blob=", blobId, " elapsedMs=",
                        cast(long) (MonoTime.currTime - summaryStarted).total!"msecs");
                    if (summary.entryCount > 0)
                    {
                        snapshot.archiveSummary.indexKnown = true;
                        snapshot.hasArchive = true;
                    }
                    snapshot.archiveSummary.entryCount = summary.entryCount;
                    snapshot.archiveSummary.entriesWithCompleteFingerprints =
                        summary.completeFingerprints;
                }
                catch (Exception error)
                {
                    logLineVerbose("[details] summary failed for blob=", blobId,
                        ": ", error.msg);
                }
            }
            foreach (ref status; snapshot.extractors)
                if (status.extractor == "archives")
                    status.state = !snapshot.archiveSummary.indexKnown
                        ? CatalogExtractorState.notRequested
                        : (snapshot.archiveSummary.entryCount == 0
                            ? CatalogExtractorState.empty
                            : CatalogExtractorState.completed);
        }
}
