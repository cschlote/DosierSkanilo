/** Catalog info, status, list, and duplicate output for the CLI.
 *
 * Authors: Carsten Schlote, schlote@vahanus.net
 * Copyright: Carsten Schlote, licensed under GPL-3.0-only
 * License: GPL-3.0-only
 */
module dosierskanilo_cli.queryoutput;

import core.time : Duration;
import std.algorithm.iteration;
import std.algorithm.searching : canFind;
import std.algorithm.sorting : sort;
import std.array;
import std.conv : to;
import std.datetime.systime : Clock, SysTime;
import std.exception;
import std.format : format;
import std.json : JSONValue;
import std.path : baseName, buildPath;
import std.string : empty, join, replace, startsWith;
import std.typecons;

import dosierarkivo.archive : archiveDisplayBaseName, archivePathSeparator,
    escapeArchiveVirtualPath, parseArchiveVirtualPath;
import dosierskanilo.catalogbackend;
import dosierskanilo.catalogstatus : CatalogStatus, CatalogStatusProvider;
import dosierskanilo.logging : logFLine, logLine, logLineVerbose;
import dosierskanilo.model.filespec : FileSpec;
import dosierskanilo.model.namedbinaryblob : NamedBinaryBlob;
import dosierskanilo.operations : OperationStorageMode;
import dosierskanilo.repository.types : RepositoryFileQuery,
    RepositoryFileSortOrder, RepositoryInfo, RepositoryQueryOptions,
    repositoryDatabaseFileName, repositoryDirectoryName;
import dosierskanilo.options : ArgsArray;
import dosierskanilo_cli.logging : errorLine, noticeFLine;
import dosierskanilo_cli.progressoutput : formatProgressBytes,
    formatProgressCount;

/** Print catalog metadata and current content counts.
 *
 * Params:
 *     backend = Open catalog backend to query.
 *     repositoryRoot = Repository root used to derive the database path.
 *     options = Parsed command-line options selecting table or JSON output.
 */
void executeRepositoryInfo(CatalogBackend backend, string repositoryRoot,
	ArgsArray options)
{
	auto info = backend.repositoryInfo();
	RepositoryQueryOptions query;
	query.limit = 1;
	auto page = backend.queryBlobs(query);
	CatalogFilter filter;
	filter.includeArchiveMembers = true;
	const references = backend.rootSummary(filter).fileReferenceCount;
	if (options.argOutputFormat == "json")
	{
		logFLine("{\"root\":%s,\"database\":%s,\"schemaVersion\":%d,"
			~ "\"createdAt\":%s,\"updatedAt\":%s,\"blobs\":%d,"
			~ "\"references\":%d}",
			jsonQuote(info.rootPath),
			jsonQuote(buildPath(repositoryRoot, repositoryDirectoryName,
				repositoryDatabaseFileName)),
			info.schemaVersion, jsonQuote(info.createdAt), jsonQuote(info.updatedAt),
			page.total, references);
		return;
	}
	logFLine("Catalog root: %s", info.rootPath);
	logFLine("Database: %s", buildPath(repositoryRoot, repositoryDirectoryName,
		repositoryDatabaseFileName));
	logFLine("Schema version: %d", info.schemaVersion);
	logFLine("Created: %s", info.createdAt);
	logFLine("Updated: %s", info.updatedAt);
	logFLine("Blobs: %d", page.total);
	logFLine("References: %d", references);
}

/** Report aggregate catalog status and statistics.
 *
 * The command is read-only for catalog content. It prints a compact table or a
 * single JSON object, depending on `--format`.
 *
 * Params:
 *     backend = Open catalog backend selected by the storage mode.
 *     options = Parsed command-line options carrying the output format.
 * Throws:
 *     `CatalogBackendException` with `unsupportedFeature` when the backend does
 *     not implement the optional status provider.
 */
void executeCatalogStatus(CatalogBackend backend, ArgsArray options)
{
	import std.json : JSONValue;

	auto provider = cast(CatalogStatusProvider) backend;
	if (provider is null)
		throw new CatalogBackendException(
			CatalogBackendErrorCode.unsupportedFeature,
			"This catalog backend does not provide status statistics.");
	const auto source = backend.sourceInfo();
	const auto capabilities = backend.capabilities();
	const auto catalogInfo = backend.repositoryInfo();
	const auto status = provider.catalogStatus();
	const bool jsonOutput = options.argOutputFormat == "json";
	const bool repositoryStorage = source.storageMode
		== OperationStorageMode.repository;
	const string storage = repositoryStorage ? "repository" : "JSON";
	const string persistence = capabilities.persistence
		== CatalogPersistence.transactionalStore
		? "transactional store" : "in-memory document";

	if (jsonOutput)
	{
		JSONValue[string] document;
		document["storage"] = JSONValue(repositoryStorage
			? "repository" : "json");
		document["persistence"] = JSONValue(
			capabilities.persistence == CatalogPersistence.transactionalStore
				? "transactionalStore" : "inMemoryDocument");
		document["root"] = JSONValue(status.sourcePath);
		document["baseDirectory"] = JSONValue(repositoryStorage
			? "" : catalogInfo.rootPath);
		document["database"] = JSONValue(status.databasePath);
		document["schemaVersion"] = JSONValue(
			cast(long) status.schemaVersion);
		document["createdAt"] = JSONValue(status.createdAt);
		document["updatedAt"] = JSONValue(status.updatedAt);
		document["mediaInfoVersion"] = JSONValue(
			status.mediaInfoVersion);
		document["fileUtilityVersion"] = JSONValue(
			status.fileUtilityVersion);
		document["error"] = JSONValue(status.error);
		document["blobs"] = JSONValue(cast(long) status.blobCount);
		document["references"] = JSONValue(
			cast(long) status.referenceCount);
		document["physicalReferences"] = JSONValue(
			cast(long) status.physicalReferenceCount);
		document["archiveMembers"] = JSONValue(
			cast(long) status.archiveMemberCount);
		document["directories"] = JSONValue(
			cast(long) status.directoryCount);
		document["size"] = JSONValue(cast(long) status.aggregateSize);
		document["missingReferences"] = JSONValue(
			cast(long) status.missingReferenceCount);
		document["checksums"] = JSONValue(
			cast(long) status.checksumBlobCount);
		document["fileTypes"] = JSONValue(
			cast(long) status.fileTypeBlobCount);
		document["media"] = JSONValue(
			cast(long) status.mediaBlobCount);
		document["staleMedia"] = JSONValue(
			cast(long) status.staleMediaBlobCount);
		document["archives"] = JSONValue(
			cast(long) status.archiveBlobCount);
		document["torrents"] = JSONValue(
			cast(long) status.torrentBlobCount);
		document["duplicateGroups"] = JSONValue(
			cast(long) status.duplicateGroupCount);
		document["catalogSize"] = JSONValue(
			cast(long) status.catalogSize);
		document["walSize"] = JSONValue(cast(long) status.walSize);
		document["sharedMemorySize"] = JSONValue(
			cast(long) status.sharedMemorySize);
		document["backups"] = JSONValue(
			cast(long) status.backupCount);
		document["treeStatisticsAvailable"] = JSONValue(
			status.treeStatisticsAvailable);
		logFLine("%s", JSONValue(document).toString);
		return;
	}

	const auto schemaLabel = repositoryStorage
		? "Schema version" : "Catalog version";
	logFLine("Catalog status");
	logFLine("Storage: %s (%s)", storage, persistence);
	logFLine("%s: %s", repositoryStorage ? "Root" : "Catalog",
		status.sourcePath);
	if (!repositoryStorage && catalogInfo.rootPath != status.sourcePath)
		logFLine("Base directory: %s", catalogInfo.rootPath);
	if (status.databasePath.length > 0)
		logFLine("Database: %s", status.databasePath);
	logFLine("%s: %d", schemaLabel, status.schemaVersion);
	if (status.createdAt.length > 0)
		logFLine("Created: %s", status.createdAt);
	if (status.updatedAt.length > 0)
		logFLine("Updated: %s", status.updatedAt);
	if (status.mediaInfoVersion.length > 0)
		logFLine("MediaInfo: %s", status.mediaInfoVersion);
	if (status.fileUtilityVersion.length > 0)
		logFLine("file utility: %s", status.fileUtilityVersion);
	if (status.error.length > 0)
		logFLine("Error: %s", status.error);
	logLine("");
	logFLine("Content");
	logFLine("  Blobs: %s", formatProgressCount(status.blobCount));
	logFLine("  References: %s (physical %s, archive members %s)",
		formatProgressCount(status.referenceCount),
		formatProgressCount(status.physicalReferenceCount),
		formatProgressCount(status.archiveMemberCount));
	logFLine("  Directories: %s", formatProgressCount(status.directoryCount));
	logFLine("  Size: %s", formatProgressBytes(status.aggregateSize));
	logFLine("  Missing physical references: %s",
		status.treeStatisticsAvailable
			? formatProgressCount(status.missingReferenceCount) : "n/a");
	logLine("");
	logFLine("Metadata");
	logFLine("  Checksums: %s", formatProgressCount(status.checksumBlobCount));
	logFLine("  File types: %s", formatProgressCount(status.fileTypeBlobCount));
	logFLine("  Media info: %s", formatProgressCount(status.mediaBlobCount));
	if (status.staleMediaBlobCount > 0)
		logFLine("  Stale media info: %s",
			formatProgressCount(status.staleMediaBlobCount));
	logFLine("  Archives: %s", formatProgressCount(status.archiveBlobCount));
	logFLine("  Torrents: %s", formatProgressCount(status.torrentBlobCount));
	logFLine("  Duplicate groups: %s",
		formatProgressCount(status.duplicateGroupCount));
	logLine("");
	logFLine("Storage");
	logFLine("  Catalog size: %s", formatProgressBytes(status.catalogSize));
	if (status.databasePath.length > 0)
	{
		logFLine("  WAL size: %s", formatProgressBytes(status.walSize));
		logFLine("  SHM size: %s", formatProgressBytes(status.sharedMemorySize));
		logFLine("  Backups: %s", formatProgressCount(status.backupCount));
	}
}

/** Build the shared catalog filter from query command-line options.
 *
 * Params:
 *     options = Parsed command-line options carrying text and media filters.
 * Returns: A filter with all supplied criteria set and archive members
 *     included.
 */
private CatalogFilter catalogFilterFromCli(ArgsArray options)
{
	CatalogFilter filter;
	filter.pathText = options.argQueryText;
	filter.video = options.argQueryVideo;
	filter.audio = options.argQueryAudio;
	filter.image = options.argQueryImage;
	filter.text = options.argQueryTextStream;
	filter.fileType = options.argQueryFileType;
	filter.archive = options.argQueryArchive;
	filter.torrent = options.argQueryTorrent;
	filter.includeArchiveMembers = true;
	return filter;
}

/** Collect all matching file references, including indexed archive members.
 *
 * Params:
 *     backend = Open catalog backend to walk.
 *     filter = Filter applied to directory and file queries.
 * Returns: All matching files sorted by relative path; empty when nothing
 *     matches.
 */
private CatalogFile[] collectCatalogFiles(CatalogBackend backend,
	CatalogFilter filter)
{
	import std.algorithm.sorting : sort;

	CatalogFile[] files;

	void collectDirectory(DirectoryId parentId)
	{
		CatalogDirectoryQuery directoryQuery;
		directoryQuery.parentId = parentId;
		directoryQuery.filter = filter;
		CatalogPageRequest directoryPageRequest;
		while (true)
		{
			auto page = backend.listDirectories(directoryQuery, directoryPageRequest);
			foreach (directory; page.directories)
				collectDirectory(directory.id);
			if (!page.hasMore)
				break;
			directoryPageRequest.cursor = page.nextCursor;
		}

		CatalogFileQuery fileQuery;
		fileQuery.directoryId = parentId;
		fileQuery.filter = filter;
		fileQuery.sortOrder = CatalogSortOrder.pathAscending;
		CatalogPageRequest filePageRequest;
		while (true)
		{
			auto page = backend.listFiles(fileQuery, filePageRequest);
			files ~= page.files;
			if (!page.hasMore)
				break;
			filePageRequest.cursor = page.nextCursor;
		}
	}

	collectDirectory(DirectoryId.init);
	files.sort!((left, right) => left.relativePath < right.relativePath);
	return files;
}

/** Report whether one canonical path or descendant prefix has references.
 *
 * Params:
 *     backend = Open catalog backend to search.
 *     prefix = Canonical path or virtual archive path prefix.
 * Returns: `true` when an exact reference or any descendant matches.
 */
bool catalogHasPath(CatalogBackend backend, string prefix)
{
	CatalogFilter filter;
	filter.pathText = prefix;
	filter.caseSensitive = true;
	filter.includeArchiveMembers = true;

	static bool isMatch(string path, string prefix)
	{
		return path == prefix || path.startsWith(prefix ~ "/")
			|| path.startsWith(prefix ~ archivePathSeparator());
	}

	/* Walk only directories that are ancestors of the prefix or below it and
	 * stop at the first matching file instead of materializing the catalog. */
	bool walk(DirectoryId parentId)
	{
		CatalogFileQuery fileQuery;
		fileQuery.directoryId = parentId;
		fileQuery.filter = filter;
		CatalogPageRequest fileRequest;
		while (true)
		{
			auto page = backend.listFiles(fileQuery, fileRequest);
			foreach (file; page.files)
				if (isMatch(file.relativePath, prefix))
					return true;
			if (!page.hasMore)
				break;
			fileRequest.cursor = page.nextCursor;
		}

		CatalogDirectoryQuery directoryQuery;
		directoryQuery.parentId = parentId;
		CatalogPageRequest directoryRequest;
		while (true)
		{
			auto page = backend.listDirectories(directoryQuery, directoryRequest);
			foreach (directory; page.directories)
			{
				const path = directory.relativePath;
				const bool ancestor = prefix == path
					|| prefix.startsWith(path ~ "/");
				const bool descendant = path.startsWith(prefix ~ "/");
				if ((ancestor || descendant) && walk(directory.id))
					return true;
			}
			if (!page.hasMore)
				break;
			directoryRequest.cursor = page.nextCursor;
		}
		return false;
	}

	return walk(DirectoryId.init);
}

/** Original member name without the canonical occurrence suffix.
 *
 * Params:
 *     path = Canonical path, with or without archive layers.
 * Returns: The final name of the deepest layer, or the raw path's base name
 *     when the path does not follow the canonical grammar.
 */
private string displayNameForPath(string path)
{
	try
	{
		const auto parsed = parseArchiveVirtualPath(path);
		if (parsed.entries.length > 0)
			return baseName(parsed.entries[$ - 1].relativePath);
		return baseName(parsed.physicalPath);
	}
	catch (Exception)
		return baseName(path);
}

/** Print a blob page for JSON catalogs without a bound filesystem root.
 *
 * Params:
 *     backend = Open catalog backend to query.
 *     options = Parsed command-line options providing filters, paging and
 *         output format.
 */
private void executeRepositoryListLegacy(CatalogBackend backend,
	ArgsArray options)
{
	RepositoryQueryOptions query;
	query.offset = options.argQueryOffset;
	query.limit = options.argQueryLimit;
	query.text = options.argQueryText;
	query.video = options.argQueryVideo;
	query.audio = options.argQueryAudio;
	query.image = options.argQueryImage;
	query.textStream = options.argQueryTextStream;
	query.fileType = options.argQueryFileType;
	query.archive = options.argQueryArchive;
	query.torrent = options.argQueryTorrent;

	auto page = backend.queryBlobs(query);
	if (options.argOutputFormat == "json")
	{
		string output = format("{\"total\":%d,\"offset\":%d,\"items\":[",
			page.total, query.offset);
		foreach (index, blob; page.blobs)
		{
			if (index > 0)
				output ~= ",";
			const path = blob.getFirstFileName();
			output ~= format("{\"id\":%d,\"size\":%d,\"name\":%s,\"path\":%s}",
				page.blobIds[index], blob.fileSize,
				jsonQuote(displayNameForPath(path)), jsonQuote(path));
		}
		logLine(output ~ "]}");
		return;
	}
	logFLine("Showing %d of %d matching blobs (offset %d).", page.blobs.length,
		page.total, query.offset);
	logLine("ID\tSize\tName\tPath");
	foreach (index, blob; page.blobs)
	{
		const path = blob.getFirstFileName();
		logFLine("%d\t%d\t%s\t%s", page.blobIds[index], blob.fileSize,
			displayNameForPath(path), path);
	}
}

/** Print one bounded, catalog-side filtered page of file references.
 *
 * Params:
 *     backend = Open catalog backend to query.
 *     repositoryRoot = Repository root used for verbose log output.
 *     options = Parsed command-line options providing filters, paging and
 *         output format.
 */
void executeRepositoryList(CatalogBackend backend, string repositoryRoot,
	ArgsArray options)
{
	logLineVerbose("Listing catalog root: ", repositoryRoot);
	if (!backend.capabilities().supportsTreeQueries)
	{
		executeRepositoryListLegacy(backend, options);
		return;
	}
	const auto filter = catalogFilterFromCli(options);
	const auto files = collectCatalogFiles(backend, filter);
	const auto total = files.length;
	const auto start = options.argQueryOffset < total
		? options.argQueryOffset : total;
	const auto remaining = total - start;
	const auto count = options.argQueryLimit < remaining
		? options.argQueryLimit : remaining;
	const auto visible = files[start .. start + count];

	if (options.argOutputFormat == "json")
	{
		string output = format("{\"total\":%d,\"offset\":%d,\"items\":[",
			total, options.argQueryOffset);
		foreach (index, file; visible)
		{
			if (index > 0)
				output ~= ",";
			output ~= format("{\"id\":%d,\"size\":%d,\"name\":%s,\"path\":%s}",
				file.referenceId.toHash, file.size,
				jsonQuote(file.name), jsonQuote(file.relativePath));
		}
		logLine(output ~ "]}");
		return;
	}
	logFLine("Showing %d of %d matching references (offset %d).", visible.length,
		total, options.argQueryOffset);
	logLine("ID\tSize\tName\tPath");
	foreach (file; visible)
		logFLine("%d\t%d\t%s\t%s", file.referenceId.toHash, file.size,
			file.name, file.relativePath);
}

/** Print duplicate groups for JSON catalogs without a bound root.
 *
 * Params:
 *     backend = Open catalog backend to query.
 *     options = Parsed command-line options providing the duplicate limit and
 *         output format.
 */
private void executeRepositoryDuplicatesLegacy(CatalogBackend backend,
	ArgsArray options)
{
	auto groups = backend.queryDuplicateGroups(options.argDuplicateLimit);
	long[] neededIds;
	bool[long] seenId;
	foreach (group; groups)
		foreach (blobId; group.blobIds)
			if (blobId !in seenId)
			{
				seenId[blobId] = true;
				neededIds ~= blobId;
			}
	RepositoryQueryOptions lookupQuery;
	lookupQuery.blobIds = neededIds;
	lookupQuery.limit = neededIds.length > 0 ? neededIds.length : 1;
	auto blobs = backend.queryBlobs(lookupQuery);
	string[long] pathByBlobId;
	foreach (index, blob; blobs.blobs)
		pathByBlobId[blobs.blobIds[index]] = blob.getFirstFileName();
	if (options.argOutputFormat == "json")
	{
		string output = "{\"groups\":[";
		foreach (groupIndex, group; groups)
		{
			if (groupIndex > 0)
				output ~= ",";
			output ~= format("{\"size\":%d,\"blobs\":[", group.fileSize);
			foreach (blobIndex, blobId; group.blobIds)
			{
				if (blobIndex > 0)
					output ~= ",";
				const path = pathByBlobId.get(blobId, "");
				output ~= format("{\"id\":%d,\"name\":%s,\"path\":%s}",
					blobId, jsonQuote(displayNameForPath(path)),
					jsonQuote(path));
			}
			output ~= "]}";
		}
		logLine(output ~ "]}");
		return;
	}
	logFLine("Found %d duplicate groups.", groups.length);
	foreach (groupIndex, group; groups)
	{
		logFLine("Group %d: %d bytes, %d blobs", groupIndex + 1,
			group.fileSize, group.blobIds.length);
		foreach (blobId; group.blobIds)
		{
			const path = pathByBlobId.get(blobId, "");
			logFLine("  %d\t%s\t%s", blobId, displayNameForPath(path), path);
		}
	}
}

/** Print duplicate groups without modifying catalog contents.
 *
 * Params:
 *     backend = Open catalog backend to query.
 *     repositoryRoot = Repository root used for verbose log output.
 *     options = Parsed command-line options providing the duplicate limit and
 *         output format.
 * Throws: `CatalogBackendException` when the duplicate limit is zero.
 */
void executeRepositoryDuplicates(CatalogBackend backend, string repositoryRoot,
	ArgsArray options)
{
	import std.algorithm.sorting : sort;
	import std.array : appender;

	logLineVerbose("Querying duplicate groups in catalog root: ", repositoryRoot);
	if (options.argDuplicateLimit == 0)
		throw new CatalogBackendException(
			CatalogBackendErrorCode.invalidIdentifier,
			"Duplicate query limit must be greater than zero.");
	if (!backend.capabilities().supportsTreeQueries)
	{
		executeRepositoryDuplicatesLegacy(backend, options);
		return;
	}
	CatalogFilter filter;
	filter.includeArchiveMembers = true;
	const auto files = collectCatalogFiles(backend, filter);

	struct Group
	{
		ulong size;
		CatalogFile[] references;
	}

	CatalogFile[][ContentId] byContent;
	foreach (file; files)
		byContent[file.contentId] ~= file;

	auto groups = appender!(Group[])();
	foreach (contentId, references; byContent)
		if (references.length > 1)
			groups.put(Group(references[0].size, references));
	auto result = groups.data;
	result.sort!((left, right) => left.size != right.size
		? left.size < right.size
		: left.references[0].relativePath < right.references[0].relativePath);
	const auto groupCount = options.argDuplicateLimit < result.length
		? options.argDuplicateLimit : result.length;
	const auto visible = result[0 .. groupCount];

	if (options.argOutputFormat == "json")
	{
		string output = "{\"groups\":[";
		foreach (groupIndex, group; visible)
		{
			if (groupIndex > 0)
				output ~= ",";
			output ~= format("{\"size\":%d,\"blobs\":[", group.size);
			foreach (referenceIndex, file; group.references)
			{
				if (referenceIndex > 0)
					output ~= ",";
				output ~= format("{\"id\":%d,\"name\":%s,\"path\":%s}",
					file.referenceId.toHash, jsonQuote(file.name),
					jsonQuote(file.relativePath));
			}
			output ~= "]}";
		}
		logLine(output ~ "]}");
		return;
	}
	logFLine("Found %d duplicate groups.", visible.length);
	foreach (groupIndex, group; visible)
	{
		logFLine("Group %d: %d bytes, %d references", groupIndex + 1,
			group.size, group.references.length);
		foreach (file; group.references)
			logFLine("  %d\t%s\t%s", file.referenceId.toHash, file.name,
				file.relativePath);
	}
}

/** Quote a string for the small, stable CLI JSON result objects.
 *
 * Params:
 *     value = Raw string to encode.
 * Returns: The string enclosed in double quotes with control characters and
 *     quotes escaped.
 */
string jsonQuote(string value)
{
	import std.format : format;

	string result = "\"";
	foreach (c; value)
	{
		switch (c)
		{
		case '"':
			result ~= "\\\"";
			break;
		case '\\':
			result ~= "\\\\";
			break;
		case '\n':
			result ~= "\\n";
			break;
		case '\r':
			result ~= "\\r";
			break;
		case '\t':
			result ~= "\\t";
			break;
		default:
			if (c < 0x20)
				result ~= format("\\u%04x", cast(uint) c);
			else
				result ~= c;
			break;
		}
	}
	return result ~ "\"";
}
