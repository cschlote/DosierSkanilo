/** Unittests for the SQLite catalog adapter.
 *
 * Tests exercise the adapter through the storage-neutral catalog contract,
 * synthetic fixtures, and temporary repositories.
 *
 * Authors: Carsten Schlote, schlote@vahanus.net
 * Copyright: Carsten Schlote, licensed under GPL-3.0-only
 * License: GPL-3.0-only
 */
module dosierskanilo.sqlitecatalogbackendtests;

version (unittest)
{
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
    import dosierskanilo.sqlitecatalogbackend;

    @("SQLite backend export cancellation writes no output")
    unittest
    {
        import std.datetime.systime : Clock;
        import std.file : exists, mkdirRecurse, remove, rmdirRecurse, tempDir;
        import dosierskanilo.model.namedbinaryblob : DATA_CLASS_VERSION5,
            NamedBinaryBlobCatalog, serializeDataClassWrapperFile;
        import dosierskanilo.operations : OperationProgress;

        const token = randomUUID().toString();
        const root = buildPath(tempDir(), "sqlite-export-cancel-" ~ token);
        const sourcePath = buildPath(tempDir(), "sqlite-export-cancel-"
            ~ token ~ ".json");
        const outputPath = buildPath(tempDir(), "sqlite-export-cancel-output-"
            ~ token ~ ".json");
        mkdirRecurse(root);
        scope (exit)
        {
            if (exists(sourcePath))
                remove(sourcePath);
            if (exists(outputPath))
                remove(outputPath);
            if (exists(root))
                rmdirRecurse(root);
        }

        NamedBinaryBlobCatalog catalog;
        catalog.dataVersion = DATA_CLASS_VERSION5;
        foreach (index; 0 .. 600)
            catalog.dataArray ~= new NamedBinaryBlob("item" ~ index.to!string, 1,
                Clock.currTime());
        serializeDataClassWrapperFile(sourcePath, catalog);
        {
            auto repository = Repository.initialize(root);
            scope (exit)
                repository.close();
            repository.importJson(sourcePath);
            assert(repository.blobCount == 600);
        }

        auto backend = new DefaultCatalogBackendFactory().open(
            OperationTarget.repositoryTarget(root));
        scope (exit)
            backend.close();

        OperationControl control;
        control = new OperationControl((OperationProgress event) {
            if (event.operation == OperationKind.catalogExport
                && event.completed > 0)
                control.requestCancellation();
        });
        CatalogSubsetQuery query;
        CatalogExportOptions options;
        options.format = CatalogExportFormat.jsonV5;
        options.outputPath = outputPath;
        const auto result = backend.exportSubsetControlled(query, options, control, 7);
        assert(!result.committed);
        assert(!exists(outputPath), "Cancelled export must not publish a catalog.");
        assert(backend.repositoryInfo().schemaVersion > 0);
    }

        import std.file : DirEntry, SpanMode, dirEntries, exists, getcwd, getSize,
            mkdirRecurse, remove, rmdirRecurse, tempDir;
        import std.path : baseName, buildPath;
        import std.uuid : randomUUID;

        import dosierskanilo.model.namedbinaryblob :
            deserializeDataClassJsonWrapperFile;
        import dosierskanilo.operations : OperationState;
        import dosierskanilo.testdata : copySyntheticCatalogForTest;

        @("SQLite backend routes repositories and matches JSON catalog queries")
        unittest
        {
            const token = randomUUID().toString();
            const jsonRoot = copySyntheticCatalogForTest(buildPath(tempDir(),
                "sqlite-backend-json-" ~ token));
            const sqliteRoot = copySyntheticCatalogForTest(buildPath(tempDir(),
                "sqlite-backend-db-" ~ token));
            const catalogPath = buildPath(tempDir(), "sqlite-backend-source-"
                ~ token ~ ".json");
            const exportPath = buildPath(tempDir(), "sqlite-backend-export-"
                ~ token ~ ".json");
            const memberExportPath = buildPath(tempDir(), "sqlite-backend-member-export-"
                ~ token ~ ".json");
            const jsonMemberExportPath = buildPath(tempDir(),
                "sqlite-backend-json-member-export-" ~ token ~ ".json");
            const nestedMemberExportPath = buildPath(tempDir(),
                "sqlite-backend-nested-member-export-" ~ token ~ ".json");
            const nestedImportRoot = buildPath(tempDir(),
                "sqlite-backend-nested-import-" ~ token);
            const jsonNestedMemberExportPath = buildPath(tempDir(),
                "sqlite-backend-json-nested-member-export-" ~ token ~ ".json");
            const backupPrefix = baseName(catalogPath)[0 .. $ - ".json".length] ~ "-";
            auto repository = Repository.initialize(sqliteRoot);
            repository.close();
            CatalogBackend jsonBackend;
            CatalogBackend sqliteBackend;
            CatalogBackend nestedImportBackend;
            scope (exit)
            {
                if (nestedImportBackend !is null)
                    nestedImportBackend.close();
                if (jsonBackend !is null)
                    jsonBackend.close();
                if (sqliteBackend !is null)
                    sqliteBackend.close();
                if (exists(catalogPath))
                    remove(catalogPath);
                if (exists(exportPath))
                    remove(exportPath);
                if (exists(memberExportPath))
                    remove(memberExportPath);
                if (exists(jsonMemberExportPath))
                    remove(jsonMemberExportPath);
                if (exists(nestedMemberExportPath))
                    remove(nestedMemberExportPath);
                if (exists(jsonNestedMemberExportPath))
                    remove(jsonNestedMemberExportPath);
                foreach (DirEntry entry; dirEntries(getcwd(), SpanMode.shallow))
                    if (entry.name.baseName.startsWith(backupPrefix)
                        && exists(entry.name))
                        remove(entry.name);
                if (exists(jsonRoot))
                    rmdirRecurse(jsonRoot);
                if (exists(sqliteRoot))
                    rmdirRecurse(sqliteRoot);
                if (exists(nestedImportRoot))
                    rmdirRecurse(nestedImportRoot);
            }

            auto factory = new DefaultCatalogBackendFactory();
            jsonBackend = factory.open(OperationTarget.jsonTarget(catalogPath, jsonRoot));
            sqliteBackend = factory.open(OperationTarget.repositoryTarget(sqliteRoot));
            assert(jsonBackend.sourceInfo().storageMode == OperationStorageMode.jsonCatalog);
            assert(sqliteBackend.sourceInfo().storageMode == OperationStorageMode.repository);
            assert(sqliteBackend.capabilities().supportsReadsDuringMutation);
            assert(sqliteBackend.target().repositoryRoot == Repository.findRoot(sqliteRoot));

            ScanOperationRequest scan;
            scan.operationId = 1;
            scan.scanOptions.recursive = true;
            scan.metadataOptions.calculateChecksums = true;
            scan.metadataOptions.detectFileTypes = true;
            scan.metadataOptions.extractMediaInfo = true;
            scan.metadataOptions.scanArchives = true;
            scan.metadataOptions.deepArchiveScan = true;
            scan.metadataOptions.scanTorrents = true;
            scan.metadataOptions.threads = 2;
            scan.target = jsonBackend.target();
            const auto jsonScan = jsonBackend.runOperation(scan, new OperationControl());
            assert(jsonScan.state == OperationState.completed, jsonScan.error);
            scan.operationId = 2;
            scan.target = sqliteBackend.target();
            const auto sqliteScan = sqliteBackend.runOperation(scan, new OperationControl());
            assert(sqliteScan.state == OperationState.completed, sqliteScan.error);
            assert(sqliteScan.scanSummary.filesFound == jsonScan.scanSummary.filesFound);
            assert(sqliteBackend.rootSummary().fileReferenceCount == 12);
            assert(sqliteBackend.rootSummary().aggregateSize
                == jsonBackend.rootSummary().aggregateSize,
                sqliteBackend.rootSummary().aggregateSize.to!string ~ " != "
                ~ jsonBackend.rootSummary().aggregateSize.to!string);

            CatalogDirectoryQuery directoryQuery;
            CatalogPageRequest directoryRequest;
            directoryRequest.limit = 1;
            auto firstDirectory = sqliteBackend.listDirectories(directoryQuery,
                directoryRequest);
            assert(firstDirectory.directories.length == 1);
            assert(firstDirectory.hasMore);
            directoryRequest.cursor = firstDirectory.nextCursor;
            auto secondDirectory = sqliteBackend.listDirectories(directoryQuery,
                directoryRequest);
            assert(secondDirectory.directories.length == 1);
            assert(secondDirectory.hasPrevious);
            auto previousDirectory = sqliteBackend.listDirectories(directoryQuery,
                CatalogPageRequest(1, secondDirectory.previousCursor));
            assert(previousDirectory.directories[0].id
                == firstDirectory.directories[0].id);

            DirectoryId archiveDirectory;
            DirectoryId mediaDirectory;
            DirectoryId torrentDirectory;
            directoryRequest = CatalogPageRequest.init;
            directoryRequest.limit = 32;
            foreach (directory; sqliteBackend.listDirectories(directoryQuery,
                directoryRequest).directories)
            {
                if (directory.relativePath == "archives")
                    archiveDirectory = directory.id;
                else if (directory.relativePath == "media")
                    mediaDirectory = directory.id;
                else if (directory.relativePath == "torrent")
                    torrentDirectory = directory.id;
            }
            assert(archiveDirectory.isValid && mediaDirectory.isValid
                && torrentDirectory.isValid);

            CatalogFileQuery archiveQuery;
            archiveQuery.directoryId = archiveDirectory;
            archiveQuery.filter.archive = true;
            auto archivePage = sqliteBackend.listFiles(archiveQuery);
            assert(archivePage.files.length == 3);
            CatalogFileQuery archiveMemberQuery;
            archiveMemberQuery.directoryId = archiveDirectory;
            archiveMemberQuery.filter.includeArchiveMembers = true;
            archiveMemberQuery.filter.pathText = "sample.zip!/";
            auto archiveMemberFiles = sqliteBackend.listFiles(archiveMemberQuery);
            assert(archiveMemberFiles.files.length == 8);
            foreach (member; archiveMemberFiles.files)
                assert(member.locator.kind == ContentLocator.Kind.archiveEntry);
            auto nestedArchiveMemberQuery = archiveMemberQuery;
            nestedArchiveMemberQuery.filter.pathText =
                "sample.zip!/nested.zip!/deep/readme.txt";
            auto nestedArchiveMemberFiles = sqliteBackend.listFiles(
                nestedArchiveMemberQuery);
            assert(nestedArchiveMemberFiles.files.length == 1);
            assert(nestedArchiveMemberFiles.files[0].locator.kind
                == ContentLocator.Kind.archiveEntry);
            assert(!nestedArchiveMemberFiles.files[0].hasArchive);
            bool nestedArchiveMemberHasIndex;
            foreach (member; archiveMemberFiles.files)
                if (member.relativePath == "archives/sample.zip!/nested.zip")
                    nestedArchiveMemberHasIndex = member.hasArchive;
            assert(nestedArchiveMemberHasIndex);
            CatalogPageRequest archiveMemberFileRequest;
            archiveMemberFileRequest.limit = 2;
            auto firstArchiveMemberPage = sqliteBackend.listFiles(
                archiveMemberQuery, archiveMemberFileRequest);
            assert(firstArchiveMemberPage.hasMore);
            auto secondArchiveMemberPage = sqliteBackend.nextFilesPage(
                archiveMemberQuery, firstArchiveMemberPage.nextCursor);
            assert(secondArchiveMemberPage.files.length == 2);
            auto priorArchiveMemberPage = sqliteBackend.previousFilesPage(
                archiveMemberQuery, secondArchiveMemberPage.previousCursor);
            assert(priorArchiveMemberPage.files[0].referenceId
                == firstArchiveMemberPage.files[0].referenceId);
            CatalogDirectoryQuery memberDirectoryQuery;
            memberDirectoryQuery.parentId = archiveDirectory;
            memberDirectoryQuery.filter = archiveMemberQuery.filter;
            auto visibleMemberDirectories = sqliteBackend.listDirectories(
                memberDirectoryQuery).directories;
            assert(visibleMemberDirectories.length == 0);
            memberDirectoryQuery.parentId = DirectoryId.init;
            visibleMemberDirectories = sqliteBackend.listDirectories(
                memberDirectoryQuery).directories;
            assert(visibleMemberDirectories.length == 1);
            assert(visibleMemberDirectories[0].relativePath == "archives");
            CatalogPageRequest fileRequest;
            fileRequest.limit = 1;
            auto firstFilePage = sqliteBackend.listFiles(archiveQuery, fileRequest);
            assert(firstFilePage.files.length == 1 && firstFilePage.hasMore);
            auto secondFilePage = sqliteBackend.nextFilesPage(archiveQuery,
                firstFilePage.nextCursor);
            assert(secondFilePage.files.length == 1 && secondFilePage.hasPrevious);
            auto priorFilePage = sqliteBackend.previousFilesPage(archiveQuery,
                secondFilePage.previousCursor);
            assert(priorFilePage.files.length == 1);
            assert(priorFilePage.files[0].referenceId
                == firstFilePage.files[0].referenceId);

            auto sizeQuery = archiveQuery;
            sizeQuery.sortOrder = CatalogSortOrder.sizeAscending;
            auto sizePage = sqliteBackend.listFiles(sizeQuery);
            assert(sizePage.files.length == 3);
            assert(sizePage.files[0].size <= sizePage.files[1].size);
            assert(sizePage.files[1].size <= sizePage.files[2].size);
            auto firstSizePage = sqliteBackend.listFiles(sizeQuery, fileRequest);
            auto secondSizePage = sqliteBackend.nextFilesPage(sizeQuery,
                firstSizePage.nextCursor);
            auto priorSizePage = sqliteBackend.previousFilesPage(sizeQuery,
                secondSizePage.previousCursor);
            assert(priorSizePage.files[0].referenceId
                == firstSizePage.files[0].referenceId);

            auto afterFirstSize = sqliteBackend.listFilesFrom(sizeQuery,
                sizePage.files[0].relativePath, true, 1);
            assert(afterFirstSize.files.length == 1);
            assert(afterFirstSize.files[0].referenceId
                == sizePage.files[1].referenceId);
            auto beforeSecondSize = sqliteBackend.listFilesFrom(sizeQuery,
                sizePage.files[1].relativePath, false, 1);
            assert(beforeSecondSize.files.length == 1);
            assert(beforeSecondSize.files[0].referenceId
                == sizePage.files[0].referenceId);
            assert(sqliteBackend.listFilesFrom(sizeQuery,
                sizePage.files[0].relativePath, false, 1).files.length == 0);
            assert(sqliteBackend.listFilesFrom(sizeQuery,
                sizePage.files[$ - 1].relativePath, true, 1).files.length == 0);
            assert(sqliteBackend.listFilesFrom(sizeQuery, "missing.bin", true, 1)
                .files.length == 0);
            const auto sizeFromEmpty = sqliteBackend.listFilesFrom(sizeQuery, "",
                true, 2);
            assert(sizeFromEmpty.files.length == 2 && sizeFromEmpty.hasMore);
            assert(sizeFromEmpty.files[0].referenceId
                == sizePage.files[0].referenceId);

            const auto sqliteContents = sqliteBackend.listContents(
                CatalogContentQuery.init);
            const auto jsonContents = jsonBackend.listContents(
                CatalogContentQuery.init);
            /* JSON merges identical payloads by content hash, while the SQLite
             * fixture keeps unmerged duplicate blobs until analysis runs, so the
             * SQLite row set is a superset of the JSON row set here. */
            assert(jsonContents.total > 0);
            assert(sqliteContents.total >= jsonContents.total);
            foreach (row; jsonContents.rows)
            {
                bool found;
                foreach (candidate; sqliteContents.rows)
                    if (candidate.displayPath == row.displayPath)
                    {
                        found = true;
                        assert(candidate.size == row.size);
                        break;
                    }
                assert(found, row.displayPath);
            }
            CatalogPageRequest contentRequest;
            contentRequest.limit = 1;
            const auto sqliteFirstContent = sqliteBackend.listContents(
                CatalogContentQuery.init, contentRequest);
            assert(sqliteFirstContent.hasMore);
            const auto sqliteNextContent = sqliteBackend.listContents(
                CatalogContentQuery.init,
                CatalogPageRequest(1, sqliteFirstContent.nextCursor));
            assert(sqliteNextContent.rows.length == 1);
            assert(sqliteNextContent.rows[0].id
                == sqliteContents.rows[1].id);

            /* Archive passwords are stored through the neutral path method. */
            const auto passwordTarget = sqliteBackend.loadReference(
                sqliteBackend.resolveReference("archives/sample.zip"));
            sqliteBackend.setArchivePassword("archives/sample.zip", "catalog-secret");
            {
                auto storedRepository = Repository.open(sqliteRoot);
                scope (exit)
                    storedRepository.close();
                const auto storedReference = storedRepository.fileReferenceByRelativePath(
                    "archives/sample.zip");
                assert(storedReference.id > 0);
                assert(storedRepository.loadBlobDetails(storedReference.blobId)
                    .archivePassword == "catalog-secret");
            }
            sqliteBackend.setArchivePassword("archives/sample.zip", "");
            {
                auto storedRepository = Repository.open(sqliteRoot);
                scope (exit)
                    storedRepository.close();
                const auto storedReference = storedRepository.fileReferenceByRelativePath(
                    "archives/sample.zip");
                assert(storedReference.id > 0);
                assert(storedRepository.loadBlobDetails(storedReference.blobId)
                    .archivePassword.length == 0);
            }

            /* A base64 SHA-1 is accepted as an exact content filter. */
            string sha1Text;
            foreach (digest; sqliteContents.rows[0].fingerprint.digests)
                if (digest.algorithm == "sha1")
                    sha1Text = Base64.encode(digest.value);
            if (sha1Text.length > 0)
            {
                CatalogContentQuery digestQuery;
                digestQuery.filter.pathText = sha1Text;
                const auto digestContents = sqliteBackend.listContents(digestQuery);
                assert(digestContents.rows.length >= 1);
                bool containsFirst;
                foreach (row; digestContents.rows)
                    if (row.id == sqliteContents.rows[0].id)
                        containsFirst = true;
                assert(containsFirst);
                assert(jsonBackend.listContents(digestQuery).rows.length >= 1);
            }

            auto wildcardTextQuery = archiveQuery;
            wildcardTextQuery.filter.pathText = "%";
            assert(sqliteBackend.listFiles(wildcardTextQuery).files.length == 0);

            CatalogFile sampleArchive;
            foreach (file; archivePage.files)
                if (file.name == "sample.zip")
                    sampleArchive = file;
            assert(sampleArchive.contentId.isValid);
            CatalogPageRequest archiveRequest;
            archiveRequest.limit = 2;
            const auto archiveEntries = sqliteBackend.listArchiveEntries(
                sampleArchive.contentId, archiveRequest);
            assert(archiveEntries.entries.length == 2 && archiveEntries.hasMore);
            assert(archiveEntries.entries[0].hasSafePath);
            assert(archiveEntries.entries[0].contentId.isValid);
            CatalogDetailMask memberDetails;
            memberDetails.fingerprint = true;
            auto archiveMember = sqliteBackend.loadContent(
                archiveEntries.entries[0].contentId, memberDetails);
            assert(archiveMember.fingerprint.complete);
            CatalogPageRequest archiveMemberRequest;
            archiveMemberRequest.limit = 1;
            auto archiveMembers = sqliteBackend.listArchiveMembers(
                sampleArchive.referenceId, archiveMemberRequest);
            assert(archiveMembers.members.length == 1 && archiveMembers.hasMore);
            assert(archiveMembers.members[0].locator.kind
                == ContentLocator.Kind.archiveEntry);
            assert(archiveMembers.members[0].contentId.isValid);
            CatalogPageRequest allArchiveMemberRequest;
            allArchiveMemberRequest.limit = 32;
            CatalogArchiveMember nestedZipMember;
            foreach (member; sqliteBackend.listArchiveMembers(
                sampleArchive.referenceId, allArchiveMemberRequest).members)
                if (member.name == "nested.zip")
                    nestedZipMember = member;
            assert(nestedZipMember.referenceId.isValid);
            const auto nestedArchiveMembers = sqliteBackend.listArchiveMembers(
                nestedZipMember.referenceId, allArchiveMemberRequest);
            assert(nestedArchiveMembers.members.length == 1);
            assert(nestedArchiveMembers.members[0].relativePath == "deep/readme.txt");
            assert(nestedArchiveMembers.members[0].locator.archiveEntry.containerReferenceId
                == nestedZipMember.referenceId);
            DirectoryId jsonArchiveDirectory;
            DirectoryId jsonTorrentDirectory;
            foreach (directory; jsonBackend.listDirectories(directoryQuery,
                directoryRequest).directories)
                if (directory.relativePath == "archives")
                    jsonArchiveDirectory = directory.id;
                else if (directory.relativePath == "torrent")
                    jsonTorrentDirectory = directory.id;
            assert(jsonTorrentDirectory.isValid);
            CatalogFile jsonContainer;
            CatalogFile jsonNestedArchiveFile;
            CatalogFileQuery jsonArchiveQuery;
            jsonArchiveQuery.directoryId = jsonArchiveDirectory;
            jsonArchiveQuery.filter.archive = true;
            foreach (file; jsonBackend.listFiles(jsonArchiveQuery).files)
            {
                if (file.name == "sample.zip")
                    jsonContainer = file;
                else if (file.name == "nested.zip")
                    jsonNestedArchiveFile = file;
            }
            const auto jsonArchiveMembers = jsonBackend.listArchiveMembers(
                jsonContainer.referenceId, archiveMemberRequest);
            assert(jsonArchiveMembers.members.length == archiveMembers.members.length);
            bool sharesArchiveMemberPath;
            foreach (member; jsonBackend.listArchiveMembers(jsonContainer.referenceId,
                allArchiveMemberRequest).members)
                sharesArchiveMemberPath = sharesArchiveMemberPath
                    || member.relativePath == archiveMembers.members[0].relativePath;
            assert(sharesArchiveMemberPath);
            assert(jsonArchiveMembers.members[0].fingerprint.complete);
            CatalogArchiveMember jsonNestedZipMember;
            foreach (member; jsonBackend.listArchiveMembers(jsonContainer.referenceId,
                allArchiveMemberRequest).members)
                if (member.name == "nested.zip")
                    jsonNestedZipMember = member;
            assert(jsonNestedZipMember.referenceId.isValid);
            assert(jsonNestedZipMember.contentId.isValid);
            assert(jsonNestedZipMember.contentId == jsonNestedArchiveFile.contentId);
            assert(jsonBackend.listArchiveEntries(jsonNestedArchiveFile.contentId)
                .entries.length == 1);
            const auto jsonNestedEntryPage = jsonBackend.listArchiveEntries(
                jsonNestedZipMember.contentId);
            assert(jsonNestedEntryPage.entries.length == 1);
            const auto jsonNestedArchiveMembers = jsonBackend.listArchiveMembers(
                jsonNestedZipMember.referenceId, allArchiveMemberRequest);
            assert(jsonNestedArchiveMembers.members.length
                == nestedArchiveMembers.members.length);
            assert(jsonNestedArchiveMembers.members[0].relativePath
                == nestedArchiveMembers.members[0].relativePath);

            /* Handles, path restoration, and nested extraction agree across backends. */
            assert(sqliteBackend.uiHandle(sampleArchive.referenceId)
                .startsWith("ref:"));
            assert(sqliteBackend.uiHandle(archiveDirectory).startsWith("dir:"));
            assert(sqliteBackend.uiHandle(sampleArchive.contentId)
                .startsWith("content:"));
            assert(sqliteBackend.uiHandle(sampleArchive.referenceId)
                != sqliteBackend.uiHandle(sampleArchive.contentId));
            assert(jsonBackend.uiHandle(jsonContainer.referenceId)
                .startsWith("ref:"));
            assert(sqliteBackend.resolveDirectory("archives") == archiveDirectory);
            assert(jsonBackend.resolveDirectory("archives") == jsonArchiveDirectory);
            assert(!sqliteBackend.resolveDirectory("").isValid);
            assert(sqliteBackend.resolveReference(sampleArchive.relativePath)
                == sampleArchive.referenceId);
            assert(jsonBackend.resolveReference(jsonContainer.relativePath)
                == jsonContainer.referenceId);
            assert(sqliteBackend.loadReference(sampleArchive.referenceId)
                .relativePath == sampleArchive.relativePath);
            assert(jsonBackend.loadReference(jsonContainer.referenceId)
                .relativePath == jsonContainer.relativePath);
            assert(!sqliteBackend.resolveReference(
                "archives/missing.zip").isValid);
            const auto nestedMemberPath =
                "archives/sample.zip!/nested.zip!/deep/readme.txt";
            assert(sqliteBackend.resolveReference(nestedMemberPath).isValid);
            assert(jsonBackend.resolveReference(nestedMemberPath).isValid);
            auto sqliteNestedLease = sqliteBackend.acquireMemberContent(
                nestedArchiveMembers.members[0].referenceId);
            assert(exists(sqliteNestedLease.path));
            assert(getSize(sqliteNestedLease.path)
                == nestedArchiveMembers.members[0].size);
            sqliteNestedLease.release();
            auto jsonNestedLease = jsonBackend.acquireMemberContent(
                jsonNestedArchiveMembers.members[0].referenceId);
            assert(exists(jsonNestedLease.path));
            assert(getSize(jsonNestedLease.path)
                == jsonNestedArchiveMembers.members[0].size);
            jsonNestedLease.release();

            shared bool cancelledLease;
            cancelledLease = true;
            bool jsonCancelled;
            bool sqliteCancelled;
            try
                jsonBackend.acquireMemberContent(
                    jsonNestedArchiveMembers.members[0].referenceId,
                    &cancelledLease);
            catch (CatalogBackendException failure)
                jsonCancelled = failure.code == CatalogBackendErrorCode.cancelled;
            try
                sqliteBackend.acquireMemberContent(
                    nestedArchiveMembers.members[0].referenceId, &cancelledLease);
            catch (CatalogBackendException failure)
                sqliteCancelled = failure.code == CatalogBackendErrorCode.cancelled;
            assert(jsonCancelled && sqliteCancelled,
                "both adapters must honor member-extraction cancellation");

            /* Detail snapshots and extractor statuses must agree across backends. */
            CatalogDetailMask archiveDetails;
            archiveDetails.archiveSummary = true;
            const auto sqliteArchiveSnapshot = sqliteBackend.loadContent(
                sampleArchive.contentId, archiveDetails);
            const auto jsonArchiveSnapshot = jsonBackend.loadContent(
                jsonContainer.contentId, archiveDetails);
            assert(sqliteArchiveSnapshot.hasArchive == jsonArchiveSnapshot.hasArchive);
            assert(sqliteArchiveSnapshot.archiveSummary.indexKnown
                == jsonArchiveSnapshot.archiveSummary.indexKnown);
            assert(sqliteArchiveSnapshot.archiveSummary.entryCount
                == jsonArchiveSnapshot.archiveSummary.entryCount);
            assert(sqliteArchiveSnapshot.archiveSummary.entriesWithCompleteFingerprints
                == jsonArchiveSnapshot.archiveSummary.entriesWithCompleteFingerprints);
            assert(sqliteArchiveSnapshot.extractors.length
                == jsonArchiveSnapshot.extractors.length);
            foreach (index, status; sqliteArchiveSnapshot.extractors)
            {
                assert(status.extractor == jsonArchiveSnapshot.extractors[index].extractor);
                assert(status.state == jsonArchiveSnapshot.extractors[index].state,
                    status.extractor ~ ": sqlite=" ~ status.state.to!string
                    ~ " json=" ~ jsonArchiveSnapshot.extractors[index].state.to!string);
            }

            auto jsonArchiveMemberQuery = archiveMemberQuery;
            jsonArchiveMemberQuery.directoryId = jsonArchiveDirectory;
            const auto jsonArchiveMemberFiles = jsonBackend.listFiles(
                jsonArchiveMemberQuery).files;
            assert(jsonArchiveMemberFiles.length == archiveMemberFiles.files.length,
                "JSON member rows=" ~ jsonArchiveMemberFiles.length.to!string
                ~ ", SQLite member rows=" ~ archiveMemberFiles.files.length.to!string);
            foreach (index, member; archiveMemberFiles.files)
            {
                assert(jsonArchiveMemberFiles[index].relativePath == member.relativePath);
                assert(jsonArchiveMemberFiles[index].size == member.size);
                assert(jsonArchiveMemberFiles[index].locator.kind
                    == ContentLocator.Kind.archiveEntry);
            }
            auto jsonNestedMemberQuery = jsonArchiveMemberQuery;
            jsonNestedMemberQuery.filter.pathText =
                "sample.zip!/nested.zip!/deep/readme.txt";
            const auto jsonNestedMemberFiles = jsonBackend.listFiles(
                jsonNestedMemberQuery);
            assert(jsonNestedMemberFiles.files.length
                == nestedArchiveMemberFiles.files.length);
            assert(!jsonNestedMemberFiles.files[0].hasArchive);
            bool jsonNestedArchiveMemberHasIndex;
            foreach (member; jsonArchiveMemberFiles)
                if (member.relativePath == "archives/sample.zip!/nested.zip")
                    jsonNestedArchiveMemberHasIndex = member.hasArchive;
            assert(jsonNestedArchiveMemberHasIndex);
            assert(jsonNestedMemberFiles.files[0].relativePath
                == nestedArchiveMemberFiles.files[0].relativePath);
            archiveRequest.cursor = archiveEntries.nextCursor;
            auto nextArchiveEntries = sqliteBackend.listArchiveEntries(
                sampleArchive.contentId, archiveRequest);
            assert(nextArchiveEntries.entries.length == 2);
            assert(nextArchiveEntries.entries[0].fingerprint.complete);

            import std.exception : assertThrown;
            CatalogPageRequest pastArchiveRequest = archiveRequest;
            pastArchiveRequest.cursor = CatalogPageCursor(999, pastArchiveRequest.limit,
                archiveEntries.nextCursor.queryToken);
            assertThrown!CatalogBackendException(
                sqliteBackend.listArchiveEntries(sampleArchive.contentId,
                    pastArchiveRequest));

            CatalogFileQuery mediaQuery;
            mediaQuery.directoryId = mediaDirectory;
            mediaQuery.filter.audio = true;
            auto mediaPage = sqliteBackend.listFiles(mediaQuery);
            assert(mediaPage.files.length == 1);
            CatalogDetailMask mediaDetails;
            mediaDetails.fingerprint = true;
            mediaDetails.media = true;
            auto media = sqliteBackend.loadContent(mediaPage.files[0].contentId,
                mediaDetails);
            assert(media.fingerprint.complete);
            assert(media.mediaStreams.length == 1);
            assert(media.mediaStreams[0].kind == CatalogMediaKind.audio);

            CatalogFileQuery torrentQuery;
            torrentQuery.directoryId = torrentDirectory;
            torrentQuery.filter.torrent = true;
            auto torrentPage = sqliteBackend.listFiles(torrentQuery);
            assert(torrentPage.files.length == 2);
            CatalogFile singleTorrent;
            foreach (file; torrentPage.files)
                if (file.name == "single-file.torrent")
                    singleTorrent = file;
            CatalogDetailMask torrentDetails;
            torrentDetails.torrentSummary = true;
            auto torrent = sqliteBackend.loadContent(singleTorrent.contentId,
                torrentDetails);
            assert(torrent.torrentSummary.name == "tone.wav");
            assert(torrent.torrentSummary.fileListAvailable);
            /* A known content without an archive index is an empty page, not an error. */
            assert(sqliteBackend.listArchiveEntries(singleTorrent.contentId)
                .entries.length == 0);
            CatalogFileQuery jsonTorrentQuery;
            jsonTorrentQuery.directoryId = jsonTorrentDirectory;
            jsonTorrentQuery.filter.torrent = true;
            CatalogFile jsonSingleTorrent;
            foreach (file; jsonBackend.listFiles(jsonTorrentQuery).files)
                if (file.name == "single-file.torrent")
                    jsonSingleTorrent = file;
            assert(jsonSingleTorrent.contentId.isValid);
            assert(jsonBackend.listArchiveEntries(jsonSingleTorrent.contentId)
                .entries.length == 0);

            const auto sqliteTorrentSnapshot = sqliteBackend.loadContent(
                singleTorrent.contentId, torrentDetails);
            const auto jsonTorrentSnapshot = jsonBackend.loadContent(
                jsonSingleTorrent.contentId, torrentDetails);
            assert(sqliteTorrentSnapshot.hasTorrent == jsonTorrentSnapshot.hasTorrent);
            assert(sqliteTorrentSnapshot.torrentSummary.name
                == jsonTorrentSnapshot.torrentSummary.name);
            /* The SQLite repository always stores the manifest; a JSON source may
             * legitimately omit torrent files, which its capabilities report. */
            assert(sqliteTorrentSnapshot.torrentSummary.fileListAvailable);
            assert(sqliteTorrentSnapshot.extractors.length
                == jsonTorrentSnapshot.extractors.length);
            foreach (index, status; sqliteTorrentSnapshot.extractors)
            {
                assert(status.extractor == jsonTorrentSnapshot.extractors[index].extractor);
                assert(status.state == jsonTorrentSnapshot.extractors[index].state);
            }

            CatalogExportOptions exportOptions;
            exportOptions.format = CatalogExportFormat.jsonV5;
            exportOptions.outputPath = exportPath;
            CatalogSubsetQuery subset;
            subset.pathPrefix = "archives";
            const auto exported = sqliteBackend.exportSubset(subset, exportOptions);
            assert(exported.committed);
            assert(exported.referencesExported > 3);
            const auto rootSubsetCatalog = deserializeDataClassJsonWrapperFile(exportPath);
            assert(rootSubsetCatalog.dataVersion == DATA_CLASS_VERSION5);
            assert(rootSubsetCatalog.dataArray.length > 3);

            CatalogFilter archiveNameFilter;
            archiveNameFilter.pathText = "sample.zip";
            assert(sqliteBackend.rootSummary(archiveNameFilter).fileReferenceCount == 1);
            assert(sqliteBackend.rootSummary(archiveNameFilter).fileReferenceCount
                == jsonBackend.rootSummary(archiveNameFilter).fileReferenceCount);
            CatalogFilter typeUnionFilter;
            typeUnionFilter.archive = true;
            typeUnionFilter.torrent = true;
            assert(sqliteBackend.rootSummary(typeUnionFilter).fileReferenceCount == 5,
                sqliteBackend.rootSummary(typeUnionFilter).fileReferenceCount.to!string);
            assert(sqliteBackend.rootSummary(typeUnionFilter).fileReferenceCount
                == jsonBackend.rootSummary(typeUnionFilter).fileReferenceCount);

            CatalogFilter membersFilter;
            membersFilter.includeArchiveMembers = true;
            const sqliteMembers = sqliteBackend.rootSummary(membersFilter);
            const jsonMembers = jsonBackend.rootSummary(membersFilter);
            assert(sqliteMembers.fileReferenceCount == jsonMembers.fileReferenceCount,
                sqliteMembers.fileReferenceCount.to!string ~ " != "
                ~ jsonMembers.fileReferenceCount.to!string);
            assert(sqliteMembers.aggregateSize == jsonMembers.aggregateSize,
                sqliteMembers.aggregateSize.to!string ~ " != "
                ~ jsonMembers.aggregateSize.to!string);

            CatalogSubsetQuery memberSubset;
            memberSubset.pathPrefix = "archives/sample.zip!/payload/copy.txt";
            memberSubset.filter.includeArchiveMembers = true;
            auto memberExportOptions = CatalogExportOptions.init;
            memberExportOptions.format = CatalogExportFormat.jsonV5;
            memberExportOptions.outputPath = memberExportPath;
            const auto sqliteMemberExport = sqliteBackend.exportSubset(memberSubset,
                memberExportOptions);
            assert(sqliteMemberExport.committed);
            assert(sqliteMemberExport.referencesExported == 2);
            const auto sqliteMemberCatalog = deserializeDataClassJsonWrapperFile(
                memberExportPath);
            assert(sqliteMemberCatalog.dataVersion == DATA_CLASS_VERSION5);
            bool exportedCopy;
            foreach (blob; sqliteMemberCatalog.dataArray)
                foreach (spec; blob.fileSpecs)
                    exportedCopy = exportedCopy
                        || spec.fileName == "archives/sample.zip!/payload/copy.txt";
            assert(exportedCopy);
            memberExportOptions.outputPath = jsonMemberExportPath;
            const auto jsonMemberExport = jsonBackend.exportSubset(memberSubset,
                memberExportOptions);
            assert(jsonMemberExport.committed);
            assert(jsonMemberExport.referencesExported
                == sqliteMemberExport.referencesExported);

            memberSubset.pathPrefix = "archives/sample.zip!/nested.zip";
            memberExportOptions.format = CatalogExportFormat.jsonV5;
            memberExportOptions.outputPath = nestedMemberExportPath;
            const auto sqliteNestedExport = sqliteBackend.exportSubset(memberSubset,
                memberExportOptions);
            assert(sqliteNestedExport.committed);
            const auto sqliteNestedCatalog = deserializeDataClassJsonWrapperFile(
                nestedMemberExportPath);
            assert(sqliteNestedCatalog.dataVersion == DATA_CLASS_VERSION5);
            bool exportedNestedContainer;
            bool exportedDeepMember;
            foreach (blob; sqliteNestedCatalog.dataArray)
                foreach (spec; blob.fileSpecs)
                {
                    exportedNestedContainer = exportedNestedContainer
                        || spec.fileName == "archives/sample.zip";
                    exportedDeepMember = exportedDeepMember
                        || spec.fileName == "archives/sample.zip!/nested.zip!/deep/readme.txt";
                }
            assert(exportedNestedContainer && exportedDeepMember);
            memberExportOptions.outputPath = jsonNestedMemberExportPath;
            const auto jsonNestedExport = jsonBackend.exportSubset(memberSubset,
                memberExportOptions);
            assert(jsonNestedExport.committed);
            const auto jsonNestedCatalog = deserializeDataClassJsonWrapperFile(
                jsonNestedMemberExportPath);
            assert(jsonNestedCatalog.dataVersion == DATA_CLASS_VERSION5);
            bool jsonExportedDeepMember;
            foreach (blob; jsonNestedCatalog.dataArray)
                foreach (spec; blob.fileSpecs)
                    jsonExportedDeepMember = jsonExportedDeepMember
                        || spec.fileName == "archives/sample.zip!/nested.zip!/deep/readme.txt";
            assert(jsonExportedDeepMember);

            mkdirRecurse(nestedImportRoot);
            auto nestedImportRepository = Repository.initialize(nestedImportRoot);
            nestedImportRepository.importJson(nestedMemberExportPath);
            RepositoryQueryOptions importedCountQuery;
            assert(nestedImportRepository.countCatalogQuery(importedCountQuery) == 3);
            nestedImportRepository.close();
            nestedImportBackend = factory.open(
                OperationTarget.repositoryTarget(nestedImportRoot));
            DirectoryId importedArchiveDirectoryId;
            foreach (directory; nestedImportBackend.listDirectories(
                CatalogDirectoryQuery.init).directories)
                if (directory.relativePath == "archives")
                    importedArchiveDirectoryId = directory.id;
            assert(importedArchiveDirectoryId.isValid);
            CatalogFileQuery importedAllQuery;
            importedAllQuery.directoryId = importedArchiveDirectoryId;
            const auto importedPhysicalFiles = nestedImportBackend.listFiles(
                importedAllQuery).files;
            assert(importedPhysicalFiles.length == 1,
                importedPhysicalFiles.length.to!string);
            assert(importedPhysicalFiles[0].name == "sample.zip",
                importedPhysicalFiles[0].relativePath);
            CatalogFileQuery importedArchiveQuery;
            importedArchiveQuery.directoryId = importedArchiveDirectoryId;
            importedArchiveQuery.filter.archive = true;
            CatalogFile importedSampleArchive;
            foreach (file; nestedImportBackend.listFiles(importedArchiveQuery).files)
                if (file.name == "sample.zip")
                    importedSampleArchive = file;
            assert(importedSampleArchive.referenceId.isValid);
            auto importedOuterMembers = nestedImportBackend.listArchiveMembers(
                importedSampleArchive.referenceId);
            assert(importedOuterMembers.members.length == 1);
            auto importedInnerMembers = nestedImportBackend.listArchiveMembers(
                importedOuterMembers.members[0].referenceId);
            assert(importedInnerMembers.members.length == 1);
            assert(importedInnerMembers.members[0].name == "deep/readme.txt",
                importedInnerMembers.members[0].relativePath);
            CatalogFileQuery importedNestedQuery;
            importedNestedQuery.directoryId = importedArchiveDirectoryId;
            importedNestedQuery.filter.includeArchiveMembers = true;
            const auto importedNestedMembers = nestedImportBackend.listFiles(
                importedNestedQuery);
            bool importedDeepReadme;
            foreach (member; importedNestedMembers.files)
                if (member.relativePath
                    == "archives/sample.zip!/nested.zip!/deep/readme.txt")
                    importedDeepReadme = true;
            assert(importedDeepReadme);

            auto missingRelativePath = buildPath("same-size", "different.txt");
            remove(buildPath(jsonRoot, missingRelativePath));
            remove(buildPath(sqliteRoot, missingRelativePath));
            ScanOperationRequest refreshMissingState;
            refreshMissingState.operationId = 3;
            refreshMissingState.target = sqliteBackend.target();
            refreshMissingState.scanOptions.recursive = true;
            const auto refreshed = sqliteBackend.runOperation(refreshMissingState,
                new OperationControl());
            assert(refreshed.state == OperationState.completed, refreshed.error);

            CatalogDirectoryQuery staleCursorQuery;
            CatalogPageRequest staleCursorPage;
            staleCursorPage.limit = 1;
            const auto staleCursorSource = sqliteBackend.listDirectories(
                staleCursorQuery, staleCursorPage);
            assert(staleCursorSource.hasMore);
            const auto staleCursor = staleCursorSource.nextCursor;

            AnalysisOperationRequest analysis;
            analysis.operationId = 4;
            analysis.target = jsonBackend.target();
            const auto jsonAnalysis = jsonBackend.runOperation(analysis,
                new OperationControl());
            assert(jsonAnalysis.state == OperationState.completed, jsonAnalysis.error);
            analysis.operationId = 5;
            analysis.target = sqliteBackend.target();
            const auto sqliteAnalysis = sqliteBackend.runOperation(analysis,
                new OperationControl());
            assert(sqliteAnalysis.state == OperationState.completed, sqliteAnalysis.error);
            assert(sqliteAnalysis.analysisSummary.missingFiles
                == jsonAnalysis.analysisSummary.missingFiles);
            bool staleCursorRejected;
            CatalogPageRequest staleFollowUp = staleCursorPage;
            staleFollowUp.cursor = staleCursor;
            try
                sqliteBackend.listDirectories(staleCursorQuery, staleFollowUp);
            catch (CatalogBackendException failure)
                staleCursorRejected = failure.code == CatalogBackendErrorCode.invalidCursor;
            assert(staleCursorRejected,
                "Analysis must invalidate cursors issued before the change.");
            CatalogFilter availableOnly;
            availableOnly.availableOnly = true;
            assert(sqliteBackend.rootSummary(availableOnly).fileReferenceCount == 11);
            assert(sqliteBackend.rootSummary(availableOnly).fileReferenceCount
                == jsonBackend.rootSummary(availableOnly).fileReferenceCount);

            bool rejectedJsonTarget;
            try
                new SqliteCatalogBackend(OperationTarget.jsonTarget(catalogPath));
            catch (CatalogBackendException failure)
                rejectedJsonTarget = failure.code == CatalogBackendErrorCode.invalidTarget;
            assert(rejectedJsonTarget);
        }

    @("SQLite duplicate analysis invalidates cursors issued before the merge")
    unittest
    {
        import std.file : exists, mkdirRecurse, rmdirRecurse, tempDir, write;
        import std.path : buildPath;
        import std.uuid : randomUUID;

        const auto root = buildPath(tempDir(), "sqlite-analysis-cursor-"
            ~ randomUUID().toString());
        mkdirRecurse(root);
        write(buildPath(root, "first.txt"), "identical payload");
        write(buildPath(root, "second.txt"), "identical payload");
        write(buildPath(root, "third.txt"), "different payload");
        scope (exit)
            if (exists(root))
                rmdirRecurse(root);

        auto repository = Repository.initialize(root);
        repository.close();

        auto factory = new DefaultCatalogBackendFactory();
        auto backend = factory.open(OperationTarget.repositoryTarget(root));
        scope (exit)
            backend.close();

        ScanOperationRequest scan;
        scan.operationId = 1;
        scan.target = backend.target();
        scan.scanOptions.recursive = true;
        scan.metadataOptions.calculateChecksums = true;
        const auto scanResult = backend.runOperation(scan, new OperationControl());
        assert(scanResult.state == OperationState.completed, scanResult.error);

        CatalogFileQuery fileQuery;
        CatalogPageRequest page;
        page.limit = 1;
        const auto firstPage = backend.listFiles(fileQuery, page);
        assert(firstPage.hasMore);
        const auto staleCursor = firstPage.nextCursor;

        AnalysisOperationRequest analysis;
        analysis.operationId = 2;
        analysis.target = backend.target();
        const auto analysisResult = backend.runOperation(analysis,
            new OperationControl());
        assert(analysisResult.state == OperationState.completed,
            analysisResult.error);
        assert(analysisResult.analysisSummary.mergedBlobs == 1);

        bool rejected;
        try
            backend.nextFilesPage(fileQuery, staleCursor);
        catch (CatalogBackendException failure)
            rejected = failure.code == CatalogBackendErrorCode.invalidCursor;
        assert(rejected, "The merged duplicate set must invalidate the old cursor.");
    }

    @("JSON and SQLite backends agree on duplicate groups and filtered reads")
    unittest
    {
        import std.file : exists, mkdirRecurse, rmdirRecurse, tempDir, write;
        import std.path : buildPath;
        import std.uuid : randomUUID;

        const token = randomUUID().toString();
        const root = buildPath(tempDir(), "backend-parity-reads-" ~ token);
        const catalogPath = buildPath(tempDir(), "backend-parity-reads-"
            ~ token ~ ".json");
        mkdirRecurse(root);
        scope (exit)
        {
            if (exists(root))
                rmdirRecurse(root);
            if (exists(catalogPath))
                remove(catalogPath);
        }
        write(buildPath(root, "first.txt"), "identical payload");
        write(buildPath(root, "second.txt"), "identical payload");
        write(buildPath(root, "third.txt"), "different payload");

        auto repository = Repository.initialize(root);
        repository.close();

        auto factory = new DefaultCatalogBackendFactory();
        auto sqliteBackend = factory.open(OperationTarget.repositoryTarget(root));
        auto jsonBackend = factory.open(OperationTarget.jsonTarget(catalogPath, root));
        scope (exit)
        {
            if (sqliteBackend !is null)
                sqliteBackend.close();
            if (jsonBackend !is null)
                jsonBackend.close();
        }

        foreach (index, backend; [sqliteBackend, jsonBackend])
        {
            ScanOperationRequest scan;
            scan.operationId = cast(ulong) index + 1;
            scan.target = backend.target();
            scan.scanOptions.recursive = true;
            scan.metadataOptions.calculateChecksums = true;
            const result = backend.runOperation(scan, new OperationControl());
            assert(result.state == OperationState.completed, result.error);
        }

        const sqliteGroups = sqliteBackend.queryDuplicateGroups();
        const jsonGroups = jsonBackend.queryDuplicateGroups();
        assert(sqliteGroups.length == 1);
        assert(jsonGroups.length == sqliteGroups.length);
        assert(sqliteGroups[0].fileSize == jsonGroups[0].fileSize);
        assert(sqliteGroups[0].blobIds.length == 2);
        assert(jsonGroups[0].blobIds.length == sqliteGroups[0].blobIds.length);

        CatalogFileQuery filteredQuery;
        filteredQuery.filter.pathText = "first";
        const sqliteFiles = sqliteBackend.listFiles(filteredQuery).files;
        const jsonFiles = jsonBackend.listFiles(filteredQuery).files;
        assert(sqliteFiles.length == 1);
        assert(jsonFiles.length == sqliteFiles.length);
        assert(sqliteFiles[0].relativePath == "first.txt");
        assert(jsonFiles[0].relativePath == sqliteFiles[0].relativePath);
        assert(sqliteFiles[0].size == jsonFiles[0].size);
    }

    @("SQLite backends are transactional stores without document sessions")
    unittest
    {
        import std.exception : assertThrown;
        import std.file : exists, mkdirRecurse, rmdirRecurse, tempDir;
        import std.path : buildPath;
        import std.uuid : randomUUID;

        const root = buildPath(tempDir(), "sqlite-document-" ~ randomUUID().toString());
        mkdirRecurse(root);
        auto repository = Repository.initialize(root);
        repository.close();
        scope (exit)
            if (exists(root))
                rmdirRecurse(root);

        auto backend = new SqliteCatalogBackend(OperationTarget.repositoryTarget(root));
        scope (exit)
            backend.close();
        assert(backend.capabilities().persistence
            == CatalogPersistence.transactionalStore);
        assertThrown!CatalogBackendException(backend.document());
    }
}
