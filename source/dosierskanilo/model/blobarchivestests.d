/** Unittests for archive member indexing.
 *
 * Authors: Carsten Schlote, schlote@vahanus.net
 * Copyright: Carsten Schlote, licensed under GPL-3.0-only
 * License: GPL-3.0-only
 */
module dosierskanilo.model.blobarchivestests;

version (unittest)
{
    import std.algorithm;
    import std.array;
    import std.datetime.systime : SysTime;
    import std.exception : assertThrown, enforce;
    import std.string : startsWith;
    import jsonizer;
    import dosierarkivo;
    import dosierarkivo.archive : appendArchiveVirtualPath,
        archivePathOccurrenceMarker, archivePathSeparator;
    import dosierskanilo.archivebulk : ArchiveBulkMode, ArchiveBulkPlan,
        ArchiveBulkReservation, bulkExtractedMemberPath, maximumArchiveChunkBytes,
        maximumArchiveChunkMembers, minimumArchiveChunkBytes,
        planArchiveBulkExtraction, planArchiveChunk, sharedArchiveBulkStaging;
    import dosierskanilo.catalogbackend : ArchiveEntryId, ContentId, ContentLocator,
        ReferenceId;
    import dosierskanilo.logging;
    import dosierskanilo.options;
    import dosierskanilo.progress;
    import dosierskanilo.membercontentcache : MemberContentCache,
        MemberContentCacheClosedException, MemberContentCacheException,
        MemberContentCancelledException, MemberContentLease,
        sharedMemberContentCache;
    import dosierskanilo.metadata.digests;
    import dosierskanilo.metadata.mediainfosig;
    import dosierskanilo.metadata.torrentinfo;
    import dosierskanilo.model.archivespec;
    import dosierskanilo.model.checksums;
    import dosierskanilo.model.filespec;
    import dosierskanilo.model.namedbinaryblob;

    import dosierskanilo.model.blobarchives;

    @("updateArchives")
    unittest
    {
    	import std.stdio;
    	import std.file; // : exists, remove, write, mkdirRecurse, rmdirRecurse;
    	import std.process;
    	import std.conv : to;
    	import std.string : format;
    	import std.path : buildPath;
    	import dosierskanilo.testdata : ensureSyntheticTestCatalog;

    	auto fixture = ensureSyntheticTestCatalog();
    	string filename = buildPath(fixture.catalogRoot, "media", "tone.wav");
    	auto fh = File(filename);
    	auto dco = new NamedBinaryBlob(filename, fh.size, SysTime(4_237_892));
    	updateArchives(dco, true);
    	assert(dco.archiveSpecs.length == 0);

    	enum string fnMany = "updateTest-many.zip";
    	enum string stagingDir = ".test/updateArchives-many-entries";

    	/* Delete the archive with many entries, and the staging directory, if they exist.
    	*/
    	void deleteManyEntriesArchive()
    	{
    		if (fnMany.exists)
    			std.file.remove(fnMany);
    		if (stagingDir.exists)
    			rmdirRecurse(stagingDir);
    	}

    	/* Create an archive with more than 10 entries, to test the code path for that.
    	 * The code should scan all entries, not just the first 10.
    	 */
    	void createManyEntriesArchive(size_t entryCount)
    	{
    		deleteManyEntriesArchive();
    		mkdirRecurse(stagingDir);

    		foreach (idx; 0 .. entryCount)
    		{
    			auto fileName = buildPath(stagingDir, format("entry-%02d.txt", idx));
    			std.file.write(fileName, "archive entry " ~ idx.to!string);
    		}

    		auto rc = executeShell("zip -q \"%s\" %s/*".format(fnMany, stagingDir));
    		write(rc.output);
    		assert(rc.status == 0, rc.output);
    	}

    	auto archivePath = buildPath(fixture.catalogRoot, "archives", "sample.zip");
    	auto fh1 = File(archivePath);
    	auto dco1 = new NamedBinaryBlob(archivePath, fh1.size, SysTime(4_237_892));
    	updateArchives(dco1, true);
    	assert(dco1.archiveSpecs.length > 0);
    	assert(dco1.archiveSpecs.length == 7);
    	foreach (entry; dco1.archiveSpecs)
    		assert(entry.checkSums.hasDigests,
    			"deep archive scans calculate each generated entry checksum");
    	auto firstScanEntries = dco1.archiveSpecs.length;
    	updateArchives(dco1, true);
    	assert(dco1.archiveSpecs.length == firstScanEntries,
    		"rescan replaces the entry index instead of appending duplicates");

    	createManyEntriesArchive(11);
    	scope (success)
    		deleteManyEntriesArchive();

    	auto fh2 = File(fnMany);
    	auto dco2 = new NamedBinaryBlob(fnMany, fh2.size, SysTime(4_237_892));
    	updateArchives(dco2, true);
    	assert(dco2.archiveSpecs.length >= 11,
    		"Expected all archive entries to be scanned for archives with more than 10 files.\nGot %d entries.".format(
    			dco2.archiveSpecs.length));
    }

    @("updateArchives requests and retains encrypted ZIP passwords")
    unittest
    {
    	import std.file : exists, getSize, mkdirRecurse, rmdirRecurse, tempDir, write;
    	import std.path : buildPath;
    	import std.process : execute, Config;
    	import std.uuid : randomUUID;
    	import dosierarkivo.archive : ArchivePasswordCallback;
    	import dosierskanilo.membercontentcache : MemberContentCache;

    	auto root = buildPath(tempDir(), "dosierskanilo-encrypted-archive-"
    		~ randomUUID().toString());
    	mkdirRecurse(root);
    	scope (exit)
    	{
    		if (exists(root))
    			rmdirRecurse(root);
    	}

    	write(buildPath(root, "payload.txt"), "encrypted archive payload\n");
    	auto archivePath = buildPath(root, "private.zip");
    	auto create = execute(["zip", "-q", "-P", "archive-secret", "private.zip",
    		"payload.txt"], null, Config.none, size_t.max, root);
    	assert(create.status == 0, create.output);

    	auto blob = new NamedBinaryBlob(archivePath, archivePath.getSize,
    		SysTime(1_234_567));
    	size_t prompts;
    	ArchivePasswordCallback callback = (string requestedPath, string reason,
    		out string password) {
    		assert(requestedPath == archivePath);
    		assert(reason.length > 0);
    		++prompts;
    		password = "archive-secret";
    		return true;
    	};
    	auto successfulCache = new MemberContentCache(buildPath(root, "cache-success"));
    	updateArchives(blob, true, true, null, null, callback, 0, 8, "",
    		successfulCache);
    	successfulCache.close();
    	assert(prompts == 1);
    	assert(blob.archivePassword == "archive-secret");
    	assert(blob.archiveSpecs.length == 1);
    	assert(blob.archiveSpecs[0].fileName == "payload.txt");

    	import std.exception : assertThrown;
    	auto rejectedBlob = new NamedBinaryBlob(archivePath, archivePath.getSize,
    		SysTime(1_234_567));
    	size_t rejectedPrompts;
    	ArchivePasswordCallback rejectWrongPassword = (string requestedPath,
    		string reason, out string password) {
    		++rejectedPrompts;
    		if (rejectedPrompts == 1)
    		{
    			password = "wrong-password";
    			return true;
    		}
    		return false;
    	};
    	auto rejectedCache = new MemberContentCache(buildPath(root, "cache-rejected"));
    	assertThrown!ArchivePasswordCancelledException(updateArchives(rejectedBlob,
    		true, true, null, null, rejectWrongPassword, 0, 8, "", rejectedCache));
    	rejectedCache.close();
    	assert(rejectedPrompts == 2);
    	assert(rejectedBlob.archivePassword.length == 0,
    		"a cancelled wrong-password attempt must not be persisted");
    }

    @("damaged archive member keeps the rest of the index")
    unittest
    {
    	import std.algorithm.searching : countUntil;
    	import std.file : exists, getSize, mkdirRecurse, read, rmdirRecurse, tempDir, write;
    	import std.path : buildPath;
    	import std.process : Config, execute, executeShell;
    	import std.uuid : randomUUID;

    	if (executeShell("command -v rar").status != 0
    		|| executeShell("command -v unrar").status != 0)
    		return;

    	auto root = buildPath(tempDir(), "dosierskanilo-damaged-member-"
    		~ randomUUID().toString());
    	mkdirRecurse(root);
    	scope (exit)
    		if (exists(root))
    			rmdirRecurse(root);

    	enum string goodPayload = "GOODMEMBER-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA";
    	enum string brokenPayload = "BROKENMEMBER-BBBBBBBBBBBBBBBBBBBBBBBBBBBB";
    	write(buildPath(root, "good.txt"), goodPayload);
    	write(buildPath(root, "broken.txt"), brokenPayload);
    	auto archivePath = buildPath(root, "bundle.rar");
    	auto create = execute(["rar", "a", "-m0", "-idq", archivePath,
    		"good.txt", "broken.txt"], null, Config.none, size_t.max, root);
    	assert(create.status == 0, create.output);

    	/* Stored RAR members keep their bytes verbatim, so flipping one byte in
    	 * the archive makes `unrar` report a checksum error for that member. */
    	auto data = cast(ubyte[]) read(archivePath);
    	const offset = data.countUntil(cast(const(ubyte)[]) brokenPayload);
    	assert(offset >= 0);
    	data[offset + 3] ^= 0xFF;
    	write(archivePath, data);

    	auto blob = new NamedBinaryBlob(archivePath, getSize(archivePath),
    		SysTime(1_234_567));
    	auto cache = new MemberContentCache(buildPath(root, "cache"));
    	scope (exit)
    		cache.close();
    	updateArchives(blob, true, true, null, null, null, 0, 8, "", cache);

    	assert(blob.archiveSpecs.length == 2);
    	bool sawGood;
    	bool sawBroken;
    	foreach (spec; blob.archiveSpecs)
    	{
    		if (spec.fileName == "good.txt")
    		{
    			sawGood = true;
    			assert(spec.checkSums.hasDigests);
    		}
    		else if (spec.fileName == "broken.txt")
    		{
    			sawBroken = true;
    			assert(!spec.checkSums.hasDigests,
    				"a damaged member must keep index metadata without digests");
    			assert(spec.fileSize == brokenPayload.length);
    		}
    	}
    	assert(sawGood);
    	assert(sawBroken);
    }

    @("RAR directory entries are not stored as archive members")
    unittest
    {
    	import std.file : exists, getSize, mkdirRecurse, rmdirRecurse, tempDir, write;
    	import std.path : buildPath;
    	import std.process : Config, execute, executeShell;
    	import std.uuid : randomUUID;

    	if (executeShell("command -v rar").status != 0)
    		return;

    	auto root = buildPath(tempDir(), "dosierskanilo-rar-directories-"
    		~ randomUUID().toString());
    	mkdirRecurse(buildPath(root, "input", "001", "empty", "deeper"));
    	scope (exit)
    		if (exists(root))
    			rmdirRecurse(root);
    	write(buildPath(root, "input", "001", "a.txt"), "a");
    	auto archivePath = buildPath(root, "bundle.rar");
    	auto create = execute(["rar", "a", "-r", "-idq", archivePath, "001"],
    		null, Config.none, size_t.max, buildPath(root, "input"));
    	assert(create.status == 0, create.output);

    	auto blob = new NamedBinaryBlob(archivePath, getSize(archivePath),
    		SysTime(1_234_567));
    	auto cache = new MemberContentCache(buildPath(root, "cache"));
    	scope (exit)
    		cache.close();
    	updateArchives(blob, true, true, null, null, null, 0, 8, "", cache);

    	assert(blob.archiveSpecs.length == 1);
    	assert(blob.archiveSpecs[0].fileName == "001/a.txt");
    }

    @("archive scanning ignores a stale zero file size")
    unittest
    {
    	import std.file : exists, getSize, mkdirRecurse, rmdirRecurse, tempDir, write;
    	import std.path : buildPath;
    	import std.process : Config, execute;
    	import std.uuid : randomUUID;

    	auto root = buildPath(tempDir(), "dosierskanilo-zero-size-archive-"
    		~ randomUUID().toString());
    	mkdirRecurse(root);
    	scope (exit)
    		if (exists(root))
    			rmdirRecurse(root);

    	write(buildPath(root, "payload.txt"), "payload");
    	auto archivePath = buildPath(root, "payload.zip");
    	auto create = execute(["zip", "-q", "-j", archivePath,
    		buildPath(root, "payload.txt")]);
    	assert(create.status == 0, create.output);

    	/* JSON imports may leave a zero size on a reference whose file exists. */
    	auto blob = new NamedBinaryBlob(archivePath, 0, SysTime(1_234_567));
    	assert(blob.fileSize == 0);
    	auto cache = new MemberContentCache(buildPath(root, "cache"));
    	scope (exit)
    		cache.close();
    	updateArchives(blob, true, true, null, null, null, 0, 8, "", cache);

    	assert(blob.archiveSpecs.length == 1);
    	assert(blob.archiveSpecs[0].fileName == "payload.txt");
    }

    @("failed nested archive scan preserves the previous index")
    unittest
    {
        import std.file : exists, getSize, mkdirRecurse, rmdirRecurse, tempDir,
            write;
        import std.path : buildPath;
        import std.process : execute;
        import std.uuid : randomUUID;

        const root = buildPath(tempDir(), "archive-partial-index-"
            ~ randomUUID().toString());
        mkdirRecurse(root);
        scope (exit)
            if (exists(root))
                rmdirRecurse(root);
        write(buildPath(root, "good.txt"), "payload");
        write(buildPath(root, "inner.tar"), "not a tar archive");
        const archivePath = buildPath(root, "outer.tar");
        auto created = execute(["tar", "-cf", archivePath, "-C", root,
            "good.txt", "inner.tar"]);
        assert(created.status == 0, created.output);

        auto blob = new NamedBinaryBlob(archivePath,
            cast(size_t) getSize(archivePath), SysTime(1_234_567));
        auto previous = new ArchiveSpec("previous.txt", 1, "", CheckSums());
        blob.archiveSpecs = [previous];
        auto cache = new MemberContentCache(buildPath(root, "cache"));
        scope (exit)
            cache.close();
        bool failed;
        try
            updateArchives(blob, true, true, null, null, null, 0, 8, "", cache);
        catch (Exception)
            failed = true;
        assert(failed, "the corrupt nested archive must fail the scan");
        assert(blob.archiveSpecs.length == 1);
        assert(blob.archiveSpecs[0] is previous,
            "a failed scan must keep the previous complete index");
    }

    @("shallow archive scan stores member size and timestamp")
    unittest
    {
        import std.file : exists, getSize, mkdirRecurse, rmdirRecurse, tempDir,
            write;
        import std.path : buildPath;
        import std.process : execute, executeShell;
        import std.uuid : randomUUID;

        if (executeShell("command -v zip").status != 0)
            return;
        const root = buildPath(tempDir(), "shallow-member-metadata-"
            ~ randomUUID().toString());
        mkdirRecurse(root);
        scope (exit)
            if (exists(root))
                rmdirRecurse(root);
        const payload = buildPath(root, "member.txt");
        write(payload, "shallow-payload");
        const archivePath = buildPath(root, "shallow.zip");
        auto created = execute(["zip", "-q", "-j", archivePath, payload]);
        assert(created.status == 0, created.output);

        auto blob = new NamedBinaryBlob(archivePath,
            cast(size_t) getSize(archivePath), SysTime(1_234_567));
        auto cache = new MemberContentCache(buildPath(root, "cache"));
        scope (exit)
            cache.close();
        updateArchives(blob, true, false, null, null, null, 0, 8, "", cache);
        assert(blob.archiveSpecs.length == 1);
        assert(blob.archiveSpecs[0].fileSize == getSize(payload));
        assert(blob.archiveSpecs[0].timeLastModified.length >= 16,
            blob.archiveSpecs[0].timeLastModified);
        assert(!blob.archiveSpecs[0].checkSums.hasDigests,
            "a shallow scan must not fabricate checksums");
    }

    @("deep archive scan can use bulk extraction instead of the member cache")
    unittest
    {
        import std.file : DirEntry, SpanMode, dirEntries, exists, getSize,
            isFile, mkdirRecurse, rmdirRecurse, tempDir, write;
        import std.path : buildPath;
        import std.process : execute, executeShell;
        import std.uuid : randomUUID;
        import dosierskanilo.archivebulk : ArchiveBulkMode;

        if (executeShell("command -v zip").status != 0)
            return;
        const root = buildPath(tempDir(), "archive-bulk-scan-"
            ~ randomUUID().toString());
        mkdirRecurse(root);
        scope (exit)
            if (exists(root))
                rmdirRecurse(root);
        write(buildPath(root, "first.txt"), "first payload");
        write(buildPath(root, "second.txt"), "second payload");
        const archivePath = buildPath(root, "bulk.zip");
        auto created = execute(["zip", "-q", "-j", archivePath,
            buildPath(root, "first.txt"), buildPath(root, "second.txt")]);
        assert(created.status == 0, created.output);

        auto blob = new NamedBinaryBlob(archivePath,
            cast(size_t) getSize(archivePath), SysTime(1_234_567));
        auto cache = new MemberContentCache(buildPath(root, "cache"));
        scope (exit)
            cache.close();
        updateArchives(blob, true, true, null, null, null, 0, 8, "", cache,
            false, false, ArchiveBulkMode.always);
        assert(blob.archiveSpecs.length == 2);
        foreach (entry; blob.archiveSpecs)
            assert(entry.checkSums.hasDigests,
                "bulk-extracted members must receive checksums");

        size_t cachedFiles;
        if (exists(cache.rootPath))
            foreach (DirEntry entry; dirEntries(cache.rootPath, SpanMode.depth))
                if (isFile(entry.name))
                    ++cachedFiles;
        assert(cachedFiles == 0,
            "bulk extraction must not populate the per-member cache");

        auto perMemberBlob = new NamedBinaryBlob(archivePath,
            cast(size_t) getSize(archivePath), SysTime(1_234_567));
        updateArchives(perMemberBlob, true, true, null, null, null, 0, 8, "",
            cache, false, false, ArchiveBulkMode.never);
        assert(perMemberBlob.archiveSpecs.length == 2);
        foreach (entry; perMemberBlob.archiveSpecs)
            assert(entry.checkSums.hasDigests,
                "the per-member fallback must still calculate checksums");
        size_t fallbackFiles;
        if (exists(cache.rootPath))
            foreach (DirEntry entry; dirEntries(cache.rootPath, SpanMode.depth))
                if (isFile(entry.name))
                    ++fallbackFiles;
        assert(fallbackFiles == 2,
            "the never policy must use the per-member cache");
    }

    @("bulk deep scan stops promptly when cancellation is requested")
    unittest
    {
        import core.atomic : atomicStore;
        import std.conv : to;
        import std.exception : assertThrown;
        import std.file : exists, getSize, mkdirRecurse, rmdirRecurse, tempDir,
            write;
        import std.path : buildPath;
        import std.process : execute, executeShell;
        import std.uuid : randomUUID;
        import dosierskanilo.archivebulk : ArchiveBulkMode;

        if (executeShell("command -v zip").status != 0)
            return;
        const root = buildPath(tempDir(), "archive-bulk-cancel-"
            ~ randomUUID().toString());
        mkdirRecurse(root);
        scope (exit)
            if (exists(root))
                rmdirRecurse(root);
        string[] members;
        foreach (index; 0 .. 8)
        {
            const name = "member-" ~ index.to!string ~ ".txt";
            write(buildPath(root, name), "payload-" ~ index.to!string);
            members ~= name;
        }
        const archivePath = buildPath(root, "cancel.zip");
        auto created = execute(["zip", "-q", "-j", archivePath]
            ~ members.map!(name => buildPath(root, name)).array);
        assert(created.status == 0, created.output);

        auto blob = new NamedBinaryBlob(archivePath,
            cast(size_t) getSize(archivePath), SysTime(1_234_567));
        auto cache = new MemberContentCache(buildPath(root, "cache"));
        scope (exit)
            cache.close();
        shared bool cancelled;
        ProgressCallBack progress;
        progress.contextual = (size_t completed, size_t total) {
            if (completed > 0)
                atomicStore(cancelled, true);
        };
        assertThrown!(Exception)(updateArchives(blob, true, true, &cancelled,
            &progress, null, 0, 8, "", cache, false, false,
            ArchiveBulkMode.always));
        assert(blob.archiveScanCursor > 0,
            "a cancelled scan must remember where to resume");
        assert(blob.archiveSpecs !is null,
            "completed members must remain available as a partial index");
        assert(blob.archiveIndexKnown && !blob.archiveIndexDeep,
            "a partial index is known but not deeply complete");
        size_t completed;
        foreach (entry; blob.archiveSpecs)
            if (entry !is null && entry.checkSums.hasDigests)
                ++completed;
        assert(completed > 0 && completed < 8,
            "only the members completed before cancellation belong to the partial index");
    }

    @("deep archive scan chunks large member sets")
    unittest
    {
        import std.conv : to;
        import std.file : DirEntry, SpanMode, dirEntries, exists, getSize,
            isFile, mkdirRecurse, rmdirRecurse, tempDir, write;
        import std.path : buildPath;
        import std.process : execute, executeShell;
        import std.uuid : randomUUID;
        import dosierskanilo.archivebulk : ArchiveBulkMode;

        if (executeShell("command -v zip").status != 0)
            return;
        const root = buildPath(tempDir(), "archive-chunk-scan-"
            ~ randomUUID().toString());
        mkdirRecurse(root);
        scope (exit)
            if (exists(root))
                rmdirRecurse(root);
        string[] memberPaths;
        foreach (index; 0 .. 8)
        {
            const memberPath = buildPath(root,
                "member-" ~ index.to!string ~ ".bin");
            write(memberPath, new char[1024]);
            memberPaths ~= memberPath;
        }
        const archivePath = buildPath(root, "chunks.zip");
        auto created = execute(["zip", "-q", "-j", archivePath] ~ memberPaths);
        assert(created.status == 0, created.output);

        auto blob = new NamedBinaryBlob(archivePath,
            cast(size_t) getSize(archivePath), SysTime(1_234_567));
        auto cache = new MemberContentCache(buildPath(root, "cache"));
        scope (exit)
            cache.close();
        updateArchives(blob, true, true, null, null, null, 0, 8, "", cache,
            false, false, ArchiveBulkMode.always, 2048);
        assert(blob.archiveSpecs.length == 8);
        foreach (entry; blob.archiveSpecs)
            assert(entry.checkSums.hasDigests,
                "chunk-extracted members must receive checksums");

        size_t cachedFiles;
        if (exists(cache.rootPath))
            foreach (DirEntry entry; dirEntries(cache.rootPath, SpanMode.depth))
                if (isFile(entry.name))
                    ++cachedFiles;
        assert(cachedFiles == 0,
            "chunk extraction must not populate the per-member cache");
    }

    @("chunked archive scans resume after cancellation")
    unittest
    {
        import core.atomic : atomicStore;
        import std.conv : to;
        import std.exception : assertThrown;
        import std.file : exists, getSize, mkdirRecurse, rmdirRecurse, tempDir,
            write;
        import std.path : buildPath;
        import std.process : execute, executeShell;
        import std.uuid : randomUUID;
        import dosierskanilo.archivebulk : ArchiveBulkMode;

        if (executeShell("command -v zip").status != 0)
            return;
        const root = buildPath(tempDir(), "archive-chunk-resume-"
            ~ randomUUID().toString());
        mkdirRecurse(root);
        scope (exit)
            if (exists(root))
                rmdirRecurse(root);
        string[] memberPaths;
        foreach (index; 0 .. 8)
        {
            const memberPath = buildPath(root,
                "member-" ~ index.to!string ~ ".bin");
            write(memberPath, new char[1024]);
            memberPaths ~= memberPath;
        }
        const archivePath = buildPath(root, "chunks.zip");
        auto created = execute(["zip", "-q", "-j", archivePath] ~ memberPaths);
        assert(created.status == 0, created.output);

        auto blob = new NamedBinaryBlob(archivePath,
            cast(size_t) getSize(archivePath), SysTime(1_234_567));
        auto cache = new MemberContentCache(buildPath(root, "cache"));
        scope (exit)
            cache.close();
        shared bool cancelled;
        ProgressCallBack progress;
        progress.contextual = (size_t completed, size_t total) {
            if (completed >= 3)
                atomicStore(cancelled, true);
        };
        assertThrown!Exception(updateArchives(blob, true, true, &cancelled,
            &progress, null, 0, 8, "", cache, false, false,
            ArchiveBulkMode.always, 2048));
        assert(blob.archiveScanCursor > 0);
        assert(blob.archiveIndexKnown && !blob.archiveIndexDeep);
        assert(blob.archiveSpecs !is null);
        const partial = blob.archiveSpecs.length;
        assert(partial > 0 && partial < 8, partial.to!string);

        updateArchives(blob, false, true, null, null, null, 0, 8, "", cache,
            false, false, ArchiveBulkMode.always, 2048);
        assert(blob.archiveScanCursor == 0);
        assert(blob.archiveIndexKnown && blob.archiveIndexDeep);
        assert(blob.archiveSpecs.length == 8,
            blob.archiveSpecs.length.to!string);
        foreach (entry; blob.archiveSpecs)
            assert(entry.checkSums.hasDigests);
    }

    @("archive progress reports entry counts, not member byte counts")
    unittest
    {
        import std.file : exists, getSize, mkdirRecurse, rmdirRecurse, tempDir,
            write;
        import std.path : buildPath;
        import std.process : execute;
        import std.uuid : randomUUID;

        const root = buildPath(tempDir(), "archive-progress-units-"
            ~ randomUUID().toString());
        mkdirRecurse(root);
        scope (exit)
            if (exists(root))
                rmdirRecurse(root);
        write(buildPath(root, "small.txt"), "x");
        write(buildPath(root, "large.txt"), new char[4096]);
        const archivePath = buildPath(root, "progress.zip");
        auto created = execute(["zip", "-q", "-j", archivePath,
            buildPath(root, "small.txt"), buildPath(root, "large.txt")]);
        assert(created.status == 0, created.output);

        auto blob = new NamedBinaryBlob(archivePath,
            cast(size_t) getSize(archivePath), SysTime(1_234_567));
        auto cache = new MemberContentCache(buildPath(root, "cache"));
        scope (exit)
            cache.close();
        size_t[] maxima;
        ProgressCallBack progress;
        progress.contextual = (size_t completed, size_t total) {
            maxima ~= total;
        };
        updateArchives(blob, true, true, null, &progress, null, 0, 8, "", cache);
        assert(maxima.length > 0);
        foreach (maximum; maxima)
            assert(maximum == 2,
                "archive progress must stay in entry units");
    }

    @("deep archive scan rejects symbolic link members")
    unittest
    {
        import std.file : exists, getSize, mkdirRecurse, rmdirRecurse, tempDir, write;
        import std.path : buildPath;
        import std.process : execute;
        import std.uuid : randomUUID;

        const root = buildPath(tempDir(), "archive-symlink-scan-"
            ~ randomUUID().toString());
        mkdirRecurse(root);
        scope (exit)
            if (exists(root))
                rmdirRecurse(root);
        const secretPath = buildPath(root, "secret.txt");
        const linkPath = buildPath(root, "link.txt");
        const archivePath = buildPath(root, "links.tar");
        write(secretPath, "TOPSECRET-CONTENT");
        auto linked = execute(["ln", "-s", secretPath, linkPath]);
        assert(linked.status == 0, linked.output);
        auto created = execute(["tar", "-cf", archivePath, "-C", root,
            "secret.txt", "link.txt"]);
        assert(created.status == 0, created.output);

        auto blob = new NamedBinaryBlob(archivePath,
            cast(size_t) getSize(archivePath), SysTime(1_234_567));
        auto cache = new MemberContentCache(buildPath(root, "cache"));
        scope (exit)
            cache.close();
        updateArchives(blob, true, true, null, null, null, 0, 8, "", cache);

        assert(blob.archiveSpecs.length == 2);
        bool sawSecret;
        bool sawLink;
        foreach (entry; blob.archiveSpecs)
            if (entry.fileName == "secret.txt")
            {
                sawSecret = true;
                assert(entry.checkSums.hasDigests);
            }
            else if (entry.fileName == "link.txt")
            {
                sawLink = true;
                assert(!entry.checkSums.hasDigests,
                    "a symlink member must not expose its target digest");
            }
        assert(sawSecret);
        assert(sawLink);
    }

    @("deep archive scan indexes plain RAR archives")
    unittest
    {
        import std.file : exists, getSize, mkdirRecurse, rmdirRecurse, tempDir,
            write;
        import std.path : buildPath;
        import std.process : Config, execute, executeShell;
        import std.uuid : randomUUID;

        if (executeShell("command -v rar").status != 0
            || executeShell("command -v unrar").status != 0)
            return;
        const root = buildPath(tempDir(), "archive-rar-deep-scan-"
            ~ randomUUID().toString());
        mkdirRecurse(root);
        scope (exit)
            if (exists(root))
                rmdirRecurse(root);

        write(buildPath(root, "first.txt"), "first rar payload");
        write(buildPath(root, "second.txt"), "second rar payload");
        const archivePath = buildPath(root, "plain.rar");
        auto created = execute(["rar", "a", "-idq", "-ep1", archivePath,
            "first.txt", "second.txt"], null, Config.none, size_t.max, root);
        assert(created.status == 0, created.output);

        auto blob = new NamedBinaryBlob(archivePath,
            cast(size_t) getSize(archivePath), SysTime(1_234_567));
        auto cache = new MemberContentCache(buildPath(root, "cache"));
        scope (exit)
            cache.close();
        updateArchives(blob, true, true, null, null, null, 0, 8, "", cache);

        assert(blob.archiveSpecs.length == 2);
        bool sawFirst;
        foreach (entry; blob.archiveSpecs)
        {
            if (entry.fileName == "first.txt")
            {
                sawFirst = true;
                assert(entry.checkSums.hasDigests, entry.fileName);
            }
        }
        assert(sawFirst);
    }

    @("deep archive scan fingerprints selectable duplicate occurrences")
    unittest
    {
    	import std.file : exists, getSize, mkdirRecurse, rmdirRecurse, tempDir;
    	import std.path : buildPath;
    	import std.process : execute, executeShell;
    	import std.uuid : randomUUID;

    	if (executeShell("command -v python3").status != 0)
    		return;
    	const auto root = buildPath(tempDir(), "archive-cache-duplicate-scan-"
    		~ randomUUID().toString());
    	const auto archivePath = buildPath(root, "duplicate.zip");
    	mkdirRecurse(root);
    	scope (exit)
    		if (exists(root))
    			rmdirRecurse(root);
    	const auto createScript = "import sys, zipfile; z=zipfile.ZipFile(sys.argv[1], 'w'); "
    		~ "z.writestr('same.txt', 'first occurrence'); "
    		~ "z.writestr('same.txt', 'second occurrence'); z.close()";
    	const auto created = execute(["python3", "-c", createScript, archivePath]);
    	assert(created.status == 0, created.output);
    	auto blob = new NamedBinaryBlob();
    	blob.fileSize = cast(size_t) getSize(archivePath);
    	blob.fileSpecs = [new FileSpec(archivePath, "")];
    	auto cache = new MemberContentCache(buildPath(root, "cache"));
    	scope (exit)
    		cache.close();
    	updateArchives(blob, true, true, null, null, null, 0, 8, "", cache);
    	assert(blob.archiveSpecs.length == 2);
    	assert(blob.archiveSpecs[0].occurrence == 0);
    	assert(blob.archiveSpecs[1].occurrence == 1);
    	assert(blob.archiveSpecs[0].checkSums.hasDigests);
    	assert(blob.archiveSpecs[1].checkSums.hasDigests);
    }
}
