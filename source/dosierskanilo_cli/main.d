/** Main application module for directory scanning and metadata extraction.
 *
 * The purpose of this module is to scan a directory (or a tree) and to calculate
 * hashes on file contents. Optionally it detects media metadata, archive
 * contents, and torrent metadata.
 *
 * The information can be saved to a JSON file. On future runs
 * this information can be read again. New paths are added to existing entries.
 *
 * Note:
 *   XML file support was removed. It resulted in much larger files, was very slow
 *   to read and write. This is true for 'orange' at least. Other XML serializers
 *   might be faster, but won't solve the basic size problem compared especially
 *   when compared to the JSON output.
 *
 * Authors: Carsten Schlote, schlote@vahanus.net
 * Copyright: Carsten Schlote, licensed under GPL-3.0-only
 * License: GPL-3.0-only
 */
module dosierskanilo_cli.main;

/* ----------------------------------------------------------------------- */

import core.atomic : atomicLoad, atomicStore;
import core.stdc.signal;
import core.thread : Thread;
import core.time : msecs;

import std.algorithm.iteration;
import std.array;
import std.conv;
import std.datetime.systime;
import std.datetime.timezone;
import std.exception;
import std.file;
import std.getopt;
import std.parallelism;
import std.path;
import std.range;
import std.stdio;
import std.string;
import std.typecons;
import std.utf;

import dosierskanilo;
import dosierskanilo.archivebulk : archiveBulkModeFromOption;
import dosierskanilo.repository;
import dosierarkivo;

import dosierskanilo_cli.parser;
import dosierskanilo_cli.queryoutput;
import dosierskanilo_cli.settings : printRunSettings;
import dosierskanilo_cli.logging : errorFLine, errorLine, noticeFLine;
import dosierskanilo.operationrunner : runOperation;

version (ldc)
{
	import ldc.eh_msvc;
}

/* ----------------------------------------------------------------------- */

/* The global wrapper with all file objects and shared metadata */
/* Custom CTRL-C handler for a smooth abort of running scan operation */
shared bool gotCtrlC; /// Set in handler

/* Some constants */
/** User-facing application name used in help text and log messages. */
immutable string appName = "DosierSkanilo";
/** Build version embedded from the generated `build-version.txt` at compile time. */
immutable string appVersion = import("build/bin/build-version.txt").strip;

/** Print the final elapsed-time line for one CLI invocation.
 *
 * Machine-readable query output keeps stdout clean by sending the line to
 * stderr; human-readable commands receive it on stdout.
 *
 * Params:
 *     startedAt = Timestamp captured before command dispatch.
 *     command = Selected CLI command.
 *     options = Parsed options controlling the output format.
 *     failed = Whether the command failed; failed timing goes to stderr.
 */
private void reportOperationElapsed(SysTime startedAt, CliCommand command,
	ArgsArray options, bool failed = false)
{
	if (command == CliCommand.noCommand)
		return;
	const auto line = "Elapsed time: "
		~ formatOperationDuration(Clock.currTime - startedAt);
	const bool jsonQuery = options.argOutputFormat == "json"
		&& (command == CliCommand.info || command == CliCommand.status
			|| command == CliCommand.list || command == CliCommand.duplicates);
	if (failed || jsonQuery)
		noticeFLine("%s", line);
	else
		logFLine("%s", line);
}

/** Main Entry
 *
 * Decode command-line parameters and run the scanner workflow.
 * When unit testing, do nothing.
 *
 * Exit codes: 0 success, 1 operation failure, 2 usage error (parse
 * failure or invalid option combination).
 *
 * Params:
 *   args = command-line arguments
 * Returns:
 *   shell code: 0 success, 1 operation failure, 2 usage error
 */
int main(string[] args)
{
	version (unittest)
	{
		logLine("Entered main() in Unittest Mode. Do nothing.");
		return 0;
	}
	else
	{
		auto parsed = parseCommandLine(args);
		final switch (parsed.status)
		{
		case ParseStatus.help:
			return 0;
		case ParseStatus.showVersion:
			logFLine("%s %s", appName, appVersion);
			return 0;
		case ParseStatus.error:
			return 2;
		case ParseStatus.run:
			auto options = parsed.options;
			const auto commandStartedAt = Clock.currTime;
			if (!configureArchiveCache(options)
				|| !configureArchiveStaging(options))
			{
				reportOperationElapsed(commandStartedAt, parsed.command,
					options, true);
				return 1;
			}
			noticeFLine("%s %s", appName, appVersion);
			printRunSettings(options, parsed.command);
			if (options.argDoMediaSig && options.argVerboseOutputs)
			{
				auto miv = getMediaInfoVersion();
				noticeFLine("Using %s", miv);
			}
			const auto oldhandler = signal(SIGINT, &signalHandler);
			if (oldhandler == SIG_ERR)
				logLine("Warning: could not install the SIGINT handler.");
			scope (exit)
				if (oldhandler != SIG_ERR)
					signal(SIGINT, oldhandler);
			scope (exit)
			{
				import dosierskanilo.archivebulk :
					closeSharedArchiveBulkStaging;
				closeSharedArchiveBulkStaging();
			}

			bool rc;
			try
			{
				if (parsed.command == CliCommand.recover)
					rc = executeCatalogRecovery(options);
				else if (parsed.command == CliCommand.scan
					|| parsed.command == CliCommand.analyze)
					rc = executeCatalogOperation(options);
				else if (parsed.command == CliCommand.backup)
					rc = executeRepositoryBackup(options);
				else if (parsed.command == CliCommand.restore)
					rc = executeRepositoryRestore(options);
				else
					rc = executeRepositoryOperation(options);
			}
			catch (Exception ex)
			{
				clearOperationProgress();
				errorLine("Operation failed: ", ex.msg);
				if (isVerboseOutputs())
					errorLine(ex.toString());
				reportOperationElapsed(commandStartedAt, parsed.command,
					options, true);
				return 1;
			}
			reportOperationElapsed(commandStartedAt, parsed.command, options,
				!rc);
			return rc ? 0 : 1;
		}
	}
}

/** List backups/recovery files for one catalog and optionally restore one.
 *
 * Backup and recovery files are searched next to the catalog, in the XDG state
 * directory and in the system temporary directory. With `--restore-from`, the
 * current catalog is backed up before the selected file is copied into place.
 *
 * Params:
 *     options = Parsed command-line options providing the catalog path and the
 *         optional restore source.
 * Returns: `true` on success (including a listing-only invocation); `false`
 *     after logging an error when the catalog path is missing, the restore
 *     source is invalid, or the restore fails.
 */
bool executeCatalogRecovery(ArgsArray options)
{
	import dosierskanilo.model.namedbinaryblob :
		deserializeDataClassJsonWrapperFile;
	import std.algorithm.sorting : sort;
	import std.file : SpanMode, copy, dirEntries, exists, isFile, mkdirRecurse,
		remove, rename, tempDir, timeLastModified;
	import std.path : baseName, buildPath, dirName;
	import std.process : environment;
	import std.uuid : randomUUID;

	const catalog = options.argJSONFile;
	if (catalog.empty)
	{
		errorFLine("recover requires a JSON catalog path.");
		return false;
	}
	const name = baseName(catalog);
	const stem = name.length > jsonFileExtension.length
		&& name[$ - jsonFileExtension.length .. $] == jsonFileExtension
		? name[0 .. $ - jsonFileExtension.length] : name;

	string[] directories = [dirName(catalog)];
	auto stateHome = environment.get("XDG_STATE_HOME", "");
	if (stateHome.empty)
	{
		const home = environment.get("HOME", "");
		if (!home.empty)
			stateHome = buildPath(home, ".local", "state");
	}
	if (!stateHome.empty)
		directories ~= buildPath(stateHome, "dosierskanilo", "recovery");
	directories ~= tempDir();

	string[] candidates;
	foreach (directory; directories)
	{
		if (!exists(directory))
			continue;
		foreach (entry; dirEntries(directory, SpanMode.shallow))
		{
			if (!isFile(entry.name))
				continue;
			const candidateName = baseName(entry.name);
			if (candidateName.startsWith(stem ~ "-")
				|| candidateName.startsWith(stem ~ jsonFileExtension ~ ".tmp-")
				|| candidateName.startsWith(name ~ ".before-restore-"))
				candidates ~= entry.name;
		}
	}
	candidates.sort;

	noticeFLine("Catalog: %s", catalog);
	if (candidates.length == 0)
		logLine("No backups or recovery files found.");
	foreach (candidate; candidates)
	{
		bool valid;
		size_t entries;
		string errorMessage;
		try
		{
			const loaded = deserializeDataClassJsonWrapperFile(candidate);
			entries = loaded.dataArray.length;
			valid = true;
		}
		catch (Exception ex)
			errorMessage = ex.msg;
		logFLine("%s %s", valid ? "valid  " : "invalid", candidate);
		if (valid)
			logFLine("    entries: %s", entries);
		else
			logLine("    %s", errorMessage);
	}

	if (options.argRestoreFrom.empty)
		return true;

	const restoreFrom = options.argRestoreFrom;
	if (!exists(restoreFrom))
	{
		errorFLine("Recovery file does not exist: %s", restoreFrom);
		return false;
	}
	try
		deserializeDataClassJsonWrapperFile(restoreFrom);
	catch (Exception ex)
	{
		errorFLine("Recovery file is not a valid catalog: %s", ex.msg);
		return false;
	}

	if (options.argDryRun)
	{
		logFLine("Dry run: would restore '%s' from '%s'.", catalog, restoreFrom);
		return true;
	}

	if (!exists(dirName(catalog)))
		mkdirRecurse(dirName(catalog));
	if (exists(catalog))
	{
		const backup = catalog ~ ".before-restore-"
			~ Clock.currTime.toISOExtString.replace(":", "-");
		copy(catalog, backup);
		logFLine("Backed up current catalog to '%s'.", backup);
	}
	const staging = catalog ~ ".restore-" ~ randomUUID().toString();
	try
	{
		copy(restoreFrom, staging);
		version (Windows)
			if (exists(catalog))
				remove(catalog);
		rename(staging, catalog);
	}
	catch (Exception ex)
	{
		if (exists(staging))
		{
			try
				remove(staging);
			catch (Exception)
			{
			}
		}
		errorFLine("Could not restore the catalog: %s", ex.msg);
		return false;
	}
	noticeFLine("Restored '%s' from '%s'.", catalog, restoreFrom);
	return true;
}

/** Configure the shared archive member cache from CLI options.
 *
 * Does nothing when neither a cache directory nor a size limit was requested.
 * A requested size limit is converted from MiB to bytes; zero keeps the default
 * byte limit.
 *
 * Params:
 *     options = Parsed command-line options.
 * Returns: `true` when the cache is configured or no cache was requested;
 *     `false` after logging an error when configuration fails.
 */
private bool configureArchiveCache(ArgsArray options)
{
	import dosierskanilo.membercontentcache :
		configureSharedMemberContentCache;

	if (options.argArchiveCacheDir.empty && options.argArchiveCacheMiB == 0)
		return true;
	ulong byteLimit;
	if (options.argArchiveCacheMiB > 0)
		byteLimit = cast(ulong) options.argArchiveCacheMiB * 1_048_576UL;
	try
	{
		configureSharedMemberContentCache(options.argArchiveCacheDir, byteLimit);
		return true;
	}
	catch (Exception ex)
	{
		errorFLine("Cannot configure archive cache: %s", ex.msg);
		return false;
	}
}

/** Configure the shared bulk archive staging session from CLI options.
 *
 * Does nothing when neither a staging directory nor a size limit was
 * requested. A zero size limit selects the adaptive free-space default.
 *
 * Params:
 *     options = Parsed command-line options.
 * Returns: `true` when staging is configured or no staging option was
 *     requested; `false` after logging an error when configuration fails.
 */
private bool configureArchiveStaging(ArgsArray options)
{
	import dosierskanilo.archivebulk : configureSharedArchiveBulkStaging;

	if (options.argArchiveStagingDir.empty && options.argArchiveStagingMiB == 0)
		return true;
	ulong byteLimit;
	if (options.argArchiveStagingMiB > 0)
		byteLimit = cast(ulong) options.argArchiveStagingMiB * 1_048_576UL;
	try
	{
		configureSharedArchiveBulkStaging(options.argArchiveStagingDir,
			byteLimit);
		return true;
	}
	catch (Exception ex)
	{
		errorFLine("Cannot configure archive staging: %s", ex.msg);
		return false;
	}
}

/** Execute a SQLite repository operation selected by the CLI options.
 *
 * Opens either the repository or a JSON-backed catalog and then dispatches to
 * info, list, duplicates, import, metadata and export steps as requested.
 *
 * Params:
 *     options = Parsed command-line options.
 * Returns: `true` when every requested step succeeded; `false` after logging
 *     an error when a step fails.
 */
bool executeRepositoryOperation(ArgsArray options)
{
	Repository repository;
	CatalogBackend backend;
	string sourceRoot;
	scope (exit)
	{
		if (backend !is null)
			backend.close();
		if (repository !is null)
			repository.close();
	}
	try
	{
		if (options.argJSONFile.empty || !options.argImportJSON.empty)
		{
			auto repositoryPath = options.argRepositoryPath;
			if (repositoryPath.empty)
				repositoryPath = options.argScanPath;

			if (options.argInitRepository)
			{
				auto databaseAlreadyExists = exists(buildPath(repositoryPath,
					repositoryDirectoryName, repositoryDatabaseFileName));
				repository = Repository.initialize(repositoryPath,
					RepositoryOptions(), options.argForce);
				if (options.argForce && databaseAlreadyExists)
					logFLine("Reinitialized repository at '%s'.", repository.rootPath);
				else if (databaseAlreadyExists)
					logFLine("Opened existing repository at '%s'.", repository.rootPath);
				else
					logFLine("Initialized new repository at '%s'.", repository.rootPath);
			}
			else
				repository = Repository.open(repositoryPath);
			repository.appendLog("repository.open", repositoryPath);
			auto backendFactory = new DefaultCatalogBackendFactory;
			backend = backendFactory.open(OperationTarget.repositoryTarget(repository.rootPath));
			sourceRoot = repository.rootPath;
		}
		else
		{
			auto backendFactory = new DefaultCatalogBackendFactory;
			backend = backendFactory.open(OperationTarget.jsonTarget(options.argJSONFile,
				options.argBaseDir));
			sourceRoot = backend.repositoryInfo().rootPath;
		}
		if (options.argShowInfo)
		{
			executeRepositoryInfo(backend, sourceRoot, options);
			return true;
		}
		if (options.argShowStatus)
		{
			executeCatalogStatus(backend, options);
			return true;
		}
		if (options.argList)
		{
			executeRepositoryList(backend, sourceRoot, options);
			return true;
		}
		if (options.argDuplicates)
		{
			executeRepositoryDuplicates(backend, sourceRoot, options);
			return true;
		}

		if (!options.argImportJSON.empty
			&& !executeRepositoryImport(backend, sourceRoot, options))
			return false;

		if (options.argRunMetadata || options.argDoChecksums
			|| options.argDoFileTypes || options.argDoMediaSig
			|| options.argScanArchives || options.argScanTorrents)
		{
			const bool metadataRequested = options.argDoChecksums
				|| options.argDoFileTypes || options.argDoMediaSig
				|| options.argScanArchives || options.argScanTorrents;
			if ((!options.argScanFiles || !metadataRequested)
				&& !executeRepositoryMetadata(backend, sourceRoot, options))
			{
				return false;
			}
		}

		if (!executeRepositoryExport(backend, sourceRoot, options))
			return false;
		return true;
	}
	catch (Exception ex)
	{
		errorLine("Catalog operation failed: ", ex.msg);
		return false;
	}
}

/** Create a consistent SQLite backup of a repository.
 *
 * Params:
 *     options = Parsed command-line options providing the repository path and
 *         optional output file.
 * Returns: `true` when the backup was written and validated.
 */
bool executeRepositoryBackup(ArgsArray options)
{
	auto repository = Repository.open(options.argRepositoryPath);
	scope (exit)
		repository.close();
	auto output = options.argExportJSON;
	if (output.empty)
	{
		auto stamp = Clock.currTime.toISOExtString.replace(":", "-");
		auto backupDirectory = buildPath(repository.rootPath,
			repositoryDirectoryName, "backups");
		mkdirRecurse(backupDirectory);
		output = buildPath(backupDirectory,
			"catalog-" ~ stamp ~ ".sqlite3");
	}
	repository.backupTo(output);
	logFLine("Backup written to '%s'.", output);
	return true;
}

/** Restore a repository database from a validated SQLite backup.
 *
 * Params:
 *     options = Parsed command-line options providing the repository path,
 *         backup input file, and replace flag.
 * Returns: `true` when the repository was restored and reopened.
 */
bool executeRepositoryRestore(ArgsArray options)
{
	auto rootPath = options.argRepositoryPath.empty
		? "." : options.argRepositoryPath;
	/* SQLite commands discover the nearest repository from the current
	 * directory. Restore must use the same root instead of creating a nested
	 * repository below the caller's working directory. */
	const discoveredRoot = Repository.findRoot(rootPath);
	if (discoveredRoot.length > 0)
		rootPath = discoveredRoot;
	auto repository = Repository.restore(rootPath, options.argRestoreInput,
		options.argForce);
	scope (exit)
		repository.close();
	logFLine("Restored repository at '%s' from '%s'.", repository.rootPath,
		options.argRestoreInput);
	return true;
}

/** Import a JSON catalog into a repository.
 *
 * Params:
 *     backend = Open catalog backend that receives the import.
 *     repositoryRoot = Repository root used for log output.
 *     options = Parsed command-line options providing the import path and
 *         replace flag.
 * Returns: `true` on success; `false` when the import is cancelled or fails.
 */
bool executeRepositoryImport(CatalogBackend backend, string repositoryRoot,
	ArgsArray options)
{
	logLine("Catalog phase: import JSON.");
	logLineVerbose("Importing into catalog root: ", repositoryRoot);
	JsonImportOptions importOptions;
	importOptions.force = options.argReplaceCatalog;
	auto control = cliOperationControl("Catalog import", repositoryRoot);
	const bool imported = backend.importJsonControlled(
		options.argImportJSON, importOptions, control, 6);
	clearOperationProgress();
	if (!imported)
	{
		errorLine("Catalog import cancelled; the previous catalog was kept.");
		return false;
	}
	logFLine("Imported JSON catalog '%s'.", options.argImportJSON);
	return true;
}

/** Execute a scan or analysis through the shared backend contract.
 *
 * Params:
 *     options = Parsed command-line options; a JSON catalog path selects the
 *         direct JSON operation path and a repository path selects the backend.
 * Returns: The result reported by `reportCatalogOperationResult`; `true` when
 *     the operation completed or a recovery copy was saved.
 */
bool executeCatalogOperation(ArgsArray options)
{
	OperationTarget target;
	if (options.argJSONFile.empty)
	{
		auto repositoryPath = options.argRepositoryPath;
		if (repositoryPath.empty)
			repositoryPath = options.argScanPath;
		if (repositoryPath.empty)
			repositoryPath = ".";
		target = OperationTarget.repositoryTarget(repositoryPath);
	}
	else
	{
		target = OperationTarget.jsonTarget(options.argJSONFile,
			options.argBaseDir);
		return executeJsonCatalogOperation(options, target);
	}

	auto backendFactory = new DefaultCatalogBackendFactory;
	auto backend = backendFactory.open(target);
	scope (exit)
		backend.close();
	auto backendTarget = backend.target();
	const auto operationLabel = options.argScanFiles
		? "Catalog scan" : "Catalog analysis";
	const auto operationDetail = options.argJSONFile.empty
		? options.argRepositoryPath.empty ? options.argScanPath
			: options.argRepositoryPath
		: options.argJSONFile;
	auto control = cliOperationControl(operationLabel, operationDetail);
	OperationResult result;
	if (options.argScanFiles)
		result = backend.runOperation(scanRequestFromCli(options, backendTarget),
			control);
	else
		result = backend.runOperation(analysisRequestFromCli(options, backendTarget),
			control);
	clearOperationProgress();
	return reportCatalogOperationResult("Catalog", options, result);
}

/** Run a one-shot JSON operation without the query backend.
 *
 * The operation runner owns the single catalog load and committed replacement.
 * Avoiding the query backend here also avoids rebuilding its read index for a
 * process that exits immediately after the operation.
 *
 * Params:
 *     options = Parsed command-line options selecting scan or analysis.
 *     target = JSON storage target to operate on.
 * Returns: The result reported by `reportCatalogOperationResult`; `true` when
 *     the operation completed or a recovery copy was saved.
 */
private bool executeJsonCatalogOperation(ArgsArray options, OperationTarget target)
{
	const auto operationLabel = options.argScanFiles
		? "Catalog scan" : "Catalog analysis";
	auto control = cliOperationControl(operationLabel, options.argJSONFile);
	OperationResult result;
	if (options.argScanFiles)
		result = runOperation(scanRequestFromCli(options, target), control);
	else
		result = runOperation(analysisRequestFromCli(options, target), control);
	clearOperationProgress();
	return reportCatalogOperationResult("Catalog", options, result);
}

/** Build a scan request from parsed command-line options.
 *
 * Params:
 *     options = Parsed command-line options.
 *     target = Storage target selected by the caller.
 * Returns: The populated request; `operationId` is fixed at 4 for CLI scans.
 */
private ScanOperationRequest scanRequestFromCli(ArgsArray options,
	OperationTarget target)
{
	ScanOperationRequest request;
	request.operationId = 4;
	request.target = target;
	request.scanOptions.recursive = options.argRecursive;
	request.scanOptions.pickHidden = options.argPickHidden;
	request.forceJsonOverwrite = options.argReplaceCatalog;
	request.mergeDuplicates = options.argMergeDuplicates;
	request.savePartialOnCancel = !options.argJSONFile.empty
		&& !options.argDryRun;
	request.dryRun = options.argDryRun;
	request.prettyJson = options.argPrettyJSON;
	request.metadataOptions = metadataOptionsFromCli(options);
	return request;
}

/** Build an analysis request from parsed command-line options.
 *
 * Params:
 *     options = Parsed command-line options.
 *     target = Storage target selected by the caller.
 * Returns: The populated request; `operationId` is fixed at 5 for CLI
 *     analyses.
 */
private AnalysisOperationRequest analysisRequestFromCli(ArgsArray options,
	OperationTarget target)
{
	AnalysisOperationRequest request;
	request.operationId = 5;
	request.target = target;
	request.options.dropMissing = options.argDropMissing;
	request.metadataOptions = metadataOptionsFromCli(options);
	request.forceJsonOverwrite = options.argReplaceCatalog;
	request.dryRun = options.argDryRun;
	request.prettyJson = options.argPrettyJSON;
	return request;
}

/** Whether standard input is attached to a terminal.
 *
 * Returns: `true` on POSIX when `isatty(0)` reports a terminal; always `false`
 *     on other platforms.
 */
private bool stdinIsInteractive()
{
	version (Posix)
	{
		import core.sys.posix.unistd : isatty;
		return isatty(0) != 0;
	}
	else
		return false;
}

/** Copy a recovery catalog to a destination through a temporary staging file.
 *
 * The copy is written to a randomly named sibling of `destination` and renamed
 * into place, so an interrupted copy does not truncate an existing catalog.
 *
 * Params:
 *     source = Existing recovery catalog path.
 *     destination = Final catalog path chosen by the user.
 * Returns: `true` on success; `false` after logging an error and removing the
 *     staging file when the copy fails.
 */
private bool copyRecoveryCatalog(string source, string destination)
{
	import std.file : copy, exists, remove, rename;
	import std.path : dirName;
	import std.uuid : randomUUID;

	const staging = destination ~ ".tmp-" ~ randomUUID().toString();
	try
	{
		copy(source, staging);
		version (Windows)
			if (exists(destination))
				remove(destination);
		rename(staging, destination);
		return true;
	}
	catch (Exception ex)
	{
		if (exists(staging))
		{
			try
				remove(staging);
			catch (Exception)
			{
			}
		}
		errorLine("Could not save the recovery catalog to '%s': %s",
			destination, ex.msg);
		return false;
	}
}

/** Offer to copy a recovery catalog to a user-chosen path.
 *
 * Params:
 *     options = Parsed command-line options providing the default destination
 *         and the no-input flag.
 *     result = Failed operation result carrying the recovery path.
 * Returns: `true` when the user supplied a destination and the copy succeeded;
 *     `false` when there is no recovery file, input is not interactive, the
 *     user cancels, or all copy attempts fail.
 */
private bool offerCatalogRecovery(ArgsArray options, OperationResult result)
{
	import std.file : exists;
	import std.stdio : stdin, stdout;
	import std.string : strip;

	if (result.recoveryPath.empty)
		return false;
	if (!exists(result.recoveryPath))
	{
		errorLine("The reported recovery file '%s' no longer exists.",
			result.recoveryPath);
		return false;
	}
	if (options.argNoInput || !stdinIsInteractive())
	{
		errorLine("Catalog data is available at '%s'.", result.recoveryPath);
		errorLine("Copy it manually or re-run in a terminal without --no-input.");
		return false;
	}

	const defaultTarget = options.argJSONFile;
	foreach (attempt; 0 .. 3)
	{
		stdout.write("Copy recovery catalog to [%s] (empty cancels): ",
			defaultTarget.empty ? "path" : defaultTarget);
		stdout.flush();
		auto destination = strip(stdin.readln());
		if (destination.empty)
		{
			errorLine("Recovery catalog kept at '%s'.", result.recoveryPath);
			return false;
		}
		if (copyRecoveryCatalog(result.recoveryPath, destination))
		{
			noticeFLine("Saved catalog to '%s'.", destination);
			return true;
		}
	}
	return false;
}

/** Log the outcome of a JSON-catalog operation and offer recovery on failure.
 *
 * Params:
 *     backendName = Label used in log messages, for example `"Catalog"`.
 *     options = Parsed command-line options that control the summary detail.
 *     result = Operation result to report.
 * Returns: `true` when the operation completed, or when a failed operation's
 *     recovery catalog was successfully copied; `false` otherwise.
 */
private bool reportCatalogOperationResult(string backendName, ArgsArray options,
	OperationResult result)
{
	const bool cancelledWithSavedData = result.state == OperationState.cancelled
		&& result.changesCommitted;
	if (result.state != OperationState.completed && !cancelledWithSavedData)
	{
		if (result.state == OperationState.cancelled)
			errorLine(backendName ~ " operation cancelled; no changes were written.");
		else
		{
			errorLine(backendName ~ " operation failed: ", result.error);
			if (offerCatalogRecovery(options, result))
				return true;
		}
		return false;
	}
	if (cancelledWithSavedData)
		errorLine(backendName ~ " operation cancelled; collected data was saved.");
	if (result.operation == OperationKind.scan)
	{
		logFLine("%s scan: %d files, %d added, %d changed.", backendName,
			result.scanSummary.filesFound, result.scanSummary.filesAdded,
			result.scanSummary.filesChanged);
		logFLine("%s metadata: %d blobs, %d checksum, %d file type, "
			~ "%d media, %d archive, %d torrent updates, %d failures.",
			backendName, result.metadataSummary.blobsVisited,
			result.metadataSummary.checksumsUpdated,
			result.metadataSummary.fileTypesUpdated,
			result.metadataSummary.mediaInfoUpdated,
			result.metadataSummary.archivesUpdated,
			result.metadataSummary.torrentsUpdated,
			result.metadataSummary.failed);
		if (options.argMergeDuplicates)
			logFLine("%s duplicate analysis: %d groups, %d merged blobs.",
				backendName, result.analysisSummary.duplicateGroups,
				result.analysisSummary.mergedBlobs);
	}
	else
	{
		const bool ranMetadata = options.argDoChecksums
			|| options.argDoFileTypes || options.argDoMediaSig
			|| options.argScanArchives != 0 || options.argScanTorrents;
		if (ranMetadata)
			logFLine("%s metadata: %d blobs, %d checksum, %d file type, "
				~ "%d media, %d archive, %d torrent updates, %d failures.",
				backendName, result.metadataSummary.blobsVisited,
				result.metadataSummary.checksumsUpdated,
				result.metadataSummary.fileTypesUpdated,
				result.metadataSummary.mediaInfoUpdated,
				result.metadataSummary.archivesUpdated,
				result.metadataSummary.torrentsUpdated,
				result.metadataSummary.failed);
		logFLine("%s analysis: %d missing, %d dropped, %d duplicate groups, "
			~ "%d merged blobs, %d orphaned blobs.", backendName,
			result.analysisSummary.missingFiles,
			result.analysisSummary.droppedFiles,
			result.analysisSummary.duplicateGroups,
			result.analysisSummary.mergedBlobs,
			result.analysisSummary.orphanedBlobs);
	}
	if (options.argDryRun)
		logLine("Dry run: " ~ backendName ~ " catalog was not written.");
	else if (result.state == OperationState.completed)
		logLine(backendName ~ " operation complete.");
	return result.state == OperationState.completed;
}

/** Export the repository catalog when requested.
 *
 * Params:
 *     backend = Open catalog backend to export from.
 *     repositoryRoot = Repository root used for log output.
 *     options = Parsed command-line options providing the export path, subset
 *         prefix and JSON formatting.
 * Returns: `true` when no export was requested or the export was committed;
 *     `false` when the prefix matches nothing or the export is cancelled.
 */
bool executeRepositoryExport(CatalogBackend backend, string repositoryRoot,
	ArgsArray options)
{
	auto exportPath = options.argExportJSON;
	if (exportPath.empty && options.argWriteJSON)
		exportPath = options.argJSONFile;
	if (exportPath.empty)
		return true;
	logLine("Catalog phase: export JSON.");
	logLineVerbose("Exporting catalog root: ", repositoryRoot);
	if (!options.argExportPath.empty)
	{
		logLineVerbose("Export path prefix: ", options.argExportPath);
		if (!catalogHasPath(backend, options.argExportPath))
		{
			errorFLine("No catalog references match path '%s'.",
				options.argExportPath);
			return false;
		}
	}
	CatalogExportOptions exportOptions;
	exportOptions.outputPath = exportPath;
	exportOptions.format = CatalogExportFormat.jsonV5;
	exportOptions.prettyJson = options.argPrettyJSON;
	auto control = cliOperationControl("Catalog export", exportPath);
	CatalogSubsetQuery subset;
	subset.pathPrefix = options.argExportPath;
	subset.filter.includeArchiveMembers = true;
	auto result = backend.exportSubsetControlled(
		subset, exportOptions, control, 7);
	clearOperationProgress();
	if (!result.committed)
	{
		errorLine("Catalog export cancelled; no catalog was written.");
		return false;
	}
	logFLine("Exported repository JSON to '%s'.", result.outputPath);
	return true;
}

/** Execute the selected metadata extractors against a repository.
 *
 * Params:
 *     backend = Open catalog backend that runs the metadata operation.
 *     repositoryRoot = Repository root used as the operation target and log
 *         label.
 *     options = Parsed command-line options selecting extractors and thread
 *         count.
 * Returns: `true` when the operation completed; `false` after logging the
 *     cancellation or failure.
 */
bool executeRepositoryMetadata(CatalogBackend backend, string repositoryRoot,
	ArgsArray options)
{
	MetadataScanOptions metadataOptions;
	metadataOptions.calculateChecksums = options.argDoChecksums;
	metadataOptions.detectFileTypes = options.argDoFileTypes;
	metadataOptions.extractMediaInfo = options.argDoMediaSig;
	metadataOptions.scanArchives = options.argScanArchives != 0;
	metadataOptions.deepArchiveScan = options.argScanArchives > 1;
	metadataOptions.scanTorrents = options.argScanTorrents;
	metadataOptions.rescan = options.argRescanMediaSig;
	metadataOptions.rescanArchives = options.argRescanArchives;
	if (!options.argOnlyPath.empty)
	{
		metadataOptions.filePath = options.argOnlyPath;
		if (isRooted(metadataOptions.filePath))
			metadataOptions.filePath = relativePath(
				absolutePath(metadataOptions.filePath),
				absolutePath(repositoryRoot));
		if (metadataOptions.filePath == "."
			|| (metadataOptions.filePath.length >= 2
				&& metadataOptions.filePath[0 .. 2] == ".."))
		{
			errorLine("--only must name a file inside the repository.");
			return false;
		}
	}
	metadataOptions.archiveLimit = options.argArchiveLimit;
	metadataOptions.archiveBulkMode = archiveBulkModeFromOption(
		options.argArchiveBulk);
	if (options.argArchiveChunkMiB > 0)
		metadataOptions.archiveChunkBytes =
			cast(ulong) options.argArchiveChunkMiB * 1_048_576UL;
	metadataOptions.threads = options.argNumberOfThreads > 1
		? cast(size_t) options.argNumberOfThreads : 1;
	MetadataOperationRequest request;
	request.operationId = 2;
	request.target = OperationTarget.repositoryTarget(repositoryRoot);
	request.options = metadataOptions;
	auto control = cliOperationControl("Catalog metadata", repositoryRoot);
	auto result = backend.runOperation(request, control);
	clearOperationProgress();
	if (result.state != OperationState.completed)
	{
		if (result.state == OperationState.cancelled)
		{
			if (result.changesCommitted)
				errorLine("Catalog metadata operation cancelled; completed "
					~ "batch(es) were committed.");
			else
				errorLine("Catalog metadata operation cancelled; no changes "
					~ "were committed.");
		}
		else
			errorLine("Catalog metadata operation failed: ", result.error);
		return false;
	}
	auto summary = result.metadataSummary;
	logFLine("Metadata update: %d blobs, %d checksum, %d file type, "
		~ "%d media, %d archive, %d torrent updates, %d failures.",
		summary.blobsVisited, summary.checksumsUpdated,
		summary.fileTypesUpdated, summary.mediaInfoUpdated,
		summary.archivesUpdated, summary.torrentsUpdated, summary.failed);
	return true;
}

/** Render shared operation progress and translate SIGINT into cooperative cancellation.
 *
 * Params:
 *     label = Operation label shown in progress output.
 *     detail = Optional detail such as the target path.
 * Returns: A control object whose progress callback writes to the CLI.
 */
OperationControl cliOperationControl(string label, string detail = "")
{
	OperationControl control;
	SysTime lastVerboseProgress;
	bool haveVerboseProgress;
	size_t lastReported;
	ulong lastSubtaskReported;
	string lastReportedPath;
	control = new OperationControl((OperationProgress event) {
		// Signal handlers only set a flag; mutex/condition work happens here.
		if (atomicLoad(gotCtrlC) && !control.cancellationRequested)
			control.requestCancellation();
		if (isVerboseOutputs())
		{
			if (event.state == OperationState.running
				|| event.state == OperationState.cancelling
				|| event.state == OperationState.paused)
				printVerboseOperationProgress(label, event,
					lastVerboseProgress, haveVerboseProgress);
		}
		else if (event.state == OperationState.running
			|| event.state == OperationState.cancelling
			|| event.state == OperationState.paused)
			printOperationProgress(label, event);
	});
	auto cancellationWatcher = new Thread({
		while (!control.cancellationRequested)
		{
			if (!operationOutputActive())
				return;
			if (atomicLoad(gotCtrlC))
			{
				control.requestCancellation();
				return;
			}
			Thread.sleep(100.msecs);
		}
	});
	prepareOperationOutput(label, detail, control);
	cancellationWatcher.isDaemon = true;
	cancellationWatcher.start();
	return control;
}

/** A handler for OS signals
 *
 * Checksumming files can take some time. The handler allows to catch
 * a Control-C event and signal threads to exit.
 * Data can then be written to disk instead of immediately breaking the
 * program.
 *
 * Params:
 *   sig = signal number to process
 */
extern (C) nothrow @nogc @system void signalHandler(int sig)
{
	import core.stdc.stdlib : abort;
	import core.sys.posix.unistd : STDERR_FILENO, _exit, write;

	bool do_abort = false;
	debug (all)
	{
		enum message = "Got signal\n";
		write(STDERR_FILENO, message.ptr, message.length);
	}
	switch (sig)
	{
	case SIGINT:
		if (atomicLoad(gotCtrlC))
		{
			enum hardStop = "Second Ctrl-C received. Terminating immediately.\n";
			write(STDERR_FILENO, hardStop.ptr, hardStop.length);
			_exit(1);
		}
		else
		{
			enum waitMessage = "Ctrl-C received. Waiting for the application to finish before exiting. Press Ctrl-C again to terminate immediately.\n";
			write(STDERR_FILENO, waitMessage.ptr, waitMessage.length);
			atomicStore(gotCtrlC, true);
		}
		break;
	case SIGTERM:
		do_abort = true;
		break;
	default:
		break;
	}
	if (do_abort)
		abort();
}

/** Map shared scanner CLI flags to frontend-neutral library options.
 *
 * Params:
 *     options = Parsed command-line options.
 * Returns: Metadata options mirroring the enabled scanner flags.
 */
MetadataScanOptions metadataOptionsFromCli(ArgsArray options)
{
	MetadataScanOptions metadata;
	metadata.calculateChecksums = options.argDoChecksums;
	metadata.detectFileTypes = options.argDoFileTypes;
	metadata.extractMediaInfo = options.argDoMediaSig;
	metadata.scanArchives = options.argScanArchives != 0;
	metadata.deepArchiveScan = options.argScanArchives > 1;
	metadata.scanTorrents = options.argScanTorrents;
	metadata.rescan = options.argRescanMediaSig;
	metadata.rescanArchives = options.argRescanArchives;
	metadata.archiveBulkMode = archiveBulkModeFromOption(options.argArchiveBulk);
	if (options.argArchiveChunkMiB > 0)
		metadata.archiveChunkBytes =
			cast(ulong) options.argArchiveChunkMiB * 1_048_576UL;
	metadata.threads = options.argNumberOfThreads > 1
		? cast(size_t) options.argNumberOfThreads : 1;
	return metadata;
}
