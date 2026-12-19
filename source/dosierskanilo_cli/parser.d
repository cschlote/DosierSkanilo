/** Command-line parsing and help text for the CLI.
 *
 * Authors: Carsten Schlote, schlote@vahanus.net
 * Copyright: Carsten Schlote, licensed under GPL-3.0-only
 * License: GPL-3.0-only
 */
module dosierskanilo_cli.parser;

import std.conv;
import std.exception;
import std.getopt;
import std.file;
import std.algorithm.searching : canFind;
import searching = std.algorithm.searching;
import std.format : format;
import std.path;
import std.process;
import std.range;

import core.thread : Thread;
import core.atomic : atomicLoad;
import core.sync.mutex : Mutex;

import dosierskanilo;
import dosierskanilo_cli.logging : errorFLine, errorLine;
import dosierskanilo_cli.jsonvalidation : validateJsonOptions;
import dosierskanilo_cli.repositoryvalidation : validateRepositoryOptions;
import core.internal.lifetime;
version (Posix)
{
    import core.sys.posix.sys.ioctl : ioctl, TIOCGWINSZ, winsize;
    import core.sys.posix.unistd : STDOUT_FILENO;
}

/** Full usage text printed for `--help`, describing commands and options. */
immutable string helpText = q"EOS

Usage:
    dosierskanilo <command> [ROOT] [options]
    dosierskanilo scan [ROOT] --json CATALOG.json [--base-dir DIR] [options]
    dosierskanilo analyze [ROOT] --json CATALOG.json [--base-dir DIR] [options]

This is a small utility to scan a directory and collect all files
found within. Each file with same size and same checksums are considered
the be the same.

It also utilizes the 'file' utility to determine filetypes, and can
calculate media signatures for audio and video files.

It stores results in JSON v5 catalogs, reads older JSON v0-v4 catalogs, and
analyzes duplicate content and missing references.

The catalog mode stores the current state in a `.dosierskanilo` SQLite
catalog and keeps JSON available for import and export.

Commands:

    init       Initialize a catalog; --force reinitializes an existing database
    scan       Scan a catalog
    metadata   Extract metadata in a catalog
    analyze    Analyze a catalog
    info       Show catalog information
    status     Show aggregate catalog status and statistics
    list       List catalog content references, including virtual members
    duplicates List duplicate blob groups
    import     Import JSON v0-v5 into a catalog
    export     Export a catalog as JSON v5
    backup     Create a consistent SQLite repository backup
    restore    Restore a SQLite repository backup
    recover    List backups/recovery files and optionally restore one

Write operation phases:

    scan      Records filesystem paths and sizes. Missing files are marked
              but kept; --drop-missing removes them.
    metadata  Fills checksums, file types, media info, archive and torrent
              details for cataloged blobs. --only PATH limits it to one file.
    analyze   Merges blobs with equal size and complete checksums, optionally
              drops missing references, and runs requested metadata first.

    A typical run is: scan --recursive --all, then analyze. Direct JSON
    catalogs have no standalone metadata command.

JSON target options:

    --json CATALOG.json   Use the JSON catalog backend
    --base-dir DIR        Base directory for JSON paths (defaults to `.`)

Metadata options (at least one is required for `metadata`):

    --checksums --file-types --media-info --scan-archives --scan-torrents
    --all enables the standard set: checksums, file types, media info, one
    archive scan, and torrent scanning. Repeating --scan-archives still
    selects a deep archive scan. --archive-limit N limits an archive-only
    metadata run to N pending archives; completed archives are skipped.
    --only PATH restricts a metadata run to one repository-relative file.
    --rescan-media-info forces media metadata extraction again
    --rescan-archives rebuilds archive indexes only; it needs --scan-archives or --all

Archive member cache options (scan and metadata):

    --archive-cache-dir DIR   Root directory for extraction sessions
    --archive-cache-size MiB  Maximum cached member bytes (default: adaptive)

Deep archive bulk extraction options (scan and metadata):

    --archive-bulk MODE       Bulk extraction for deep scans: auto, always,
                              or never (default: auto)
    --archive-staging-dir DIR
                              Root directory for bulk extraction sessions
    --archive-staging-size MiB
                              Bulk staging limit (default: half of free space,
                              capped at 16 GiB)
    --archive-chunk-size MiB  Target uncompressed bytes per chunk when the
                              whole archive does not fit (0 = adaptive)

JSON output:

    --pretty                  Indent saved JSON catalogs for human reading
                              (scan, analyze, and export only)

Global options:

    --no-input                Suppress interactive prompts and read no input

Repository maintenance options:

    --force                   Reinitialize an existing repository (init) or
                              replace it during restore
    --output FILE             Output file for JSON export or SQLite backup
    --input FILE              SQLite backup file for restore

Recovery options:

    --restore-from FILE       Copy FILE over the catalog after validation

Option scope keys use the fixed columns `S A M I L D R G J` (`-` means not
available for that scope):

    S Scan (repository or JSON)      A Analyze (repository or JSON)
    M Metadata extraction            I Catalog info/status
    L List catalog content           D Duplicate groups
    R Init/import/export/backup/restore  G Global options
    J JSON catalog workflows

For example, `SA-------` applies to scan and analysis; `---ILD---` applies to
info, list, and duplicate queries.

`analyze --json CATALOG.json` finds and merges duplicate records with complete
checksums. Add `--merge-duplicates` to a JSON scan to analyze and merge directly;
`--dry-run` reports the result without writing the JSON catalog.

Examples:

    dosierskanilo metadata /data/library --checksums --file-types
    dosierskanilo metadata /data/library --all
    dosierskanilo metadata --checksums --file-types --media-info --scan-archives --scan-torrents --verbose
    dosierskanilo scan /data/library --recursive --all
    dosierskanilo analyze /data/library --all
    dosierskanilo scan --json CATALOG.json --checksums --merge-duplicates --dry-run
    dosierskanilo analyze --json CATALOG.json --dry-run
    dosierskanilo status /data/library --format=json
    dosierskanilo status --json CATALOG.json --base-dir /data/library

EOS";

/** Top-level action selected by the command-line parser. */
enum CliCommand
{
    /// No command was recognized; the parser falls back to help output.
    noCommand,
    /// Initialize or open a `.dosierskanilo` repository.
    init,
    /// Scan a repository or JSON catalog for files.
    scan,
    /// Extract checksums, file types, media info, archive and torrent metadata.
    metadata,
    /// Analyze missing file references and duplicate blobs.
    analyze,
    /// Show repository or catalog information.
    info,
    /// Show aggregate catalog status and statistics.
    status,
    /// List catalog content references, including archive and torrent members.
    list,
    /// List groups of blobs with duplicate content.
    duplicates,
    /// Import a JSON catalog into the repository.
    importJson,
    /// Export a repository catalog as JSON.
    exportJson,
    /// Create a consistent SQLite repository backup.
    backup,
    /// Restore a SQLite repository backup.
    restore,
    /// List recovery backups and optionally restore one.
    recover
}

/** Result state of command-line parsing. */
enum ParseStatus
{
    /// Parsing succeeded; the selected command should run.
    run,
    /// Help text should be printed instead of running a command.
    help,
    /// Version information should be printed instead of running a command.
    showVersion,
    /// Parsing failed; diagnostics have already been reported.
    error
}

/** Parsed command-line state passed from the CLI entry point to its handlers. */
struct ParsedCommandLine
{
    /// Outcome of parsing, indicating whether a command may run.
    ParseStatus status;
    /// Selected top-level action.
    CliCommand command;
    /// Parsed option values for the selected command.
    ArgsArray options;
}

/** Parse command-line arguments into a typed command result.
 *
 * This validates the scan path and JSON output file before the rest of the
 * application starts.
 *
 * Params:
 *   args = raw command-line arguments
 * Returns:
 *   Parsed command state and validation status.
 */
ParsedCommandLine parseCommandLine(string[] args)
{
    string command;
    size_t commandIndex;
    ArgsArray argsarray;
    if (args.length > 1)
    {
        switch (args[1])
        {
            case "init", "scan", "metadata", "analyze", "info", "status",
                "list", "duplicates", "import", "export", "backup", "restore",
                "recover":
                command = args[1];
                commandIndex = 1;
                break;
            default:
                break;
        }
    }
    if (args.length <= 1)
        args ~= "--help"; // Show help, if no args given.

    string rootArgument;
    string catalogArgument;
    size_t positionalCount;
    auto positionalStart = commandIndex + 1;
    if (!command.empty && args.length > positionalStart
        && !searching.startsWith(args[positionalStart], "-"))
    {
        if (command == "export")
        {
            rootArgument = args[positionalStart];
            positionalCount = 1;
        }
        else if (command == "import")
        {
            catalogArgument = args[positionalStart];
            positionalCount = 1;
            if (args.length > positionalStart + 1
                && !searching.startsWith(args[positionalStart + 1], "-"))
            {
                rootArgument = catalogArgument;
                catalogArgument = args[positionalStart + 1];
                positionalCount = 2;
            }
        }
        else
        {
            rootArgument = args[positionalStart];
            positionalCount = 1;
        }
    }
    if (!command.empty)
        args = args[0 .. 1] ~ args[commandIndex + 1 + positionalCount .. $];
    if (!catalogArgument.empty)
        argsarray.argJSONFile = catalogArgument;

    /* Parse the commandline with std.getopt */
    GetoptResult helpInformation;
    try
    {
        helpInformation = getopt(args, /* std.getopt.config.required, */

            "output", "------R-- Output JSON file for export or SQLite backup", &argsarray.argExportJSON,
            "input", "------R-- SQLite backup file for restore", &argsarray.argRestoreInput,
            "path", "------R-- Export only the selected path prefix", &argsarray.argExportPath,
            "json", "SA-IL-D-J JSON catalog to read/write", &argsarray.argJSONFile,
            "base-dir", "SA-IL-D-J Base directory for JSON paths", &argsarray.argBaseDir,
            "recursive", "S-------- Recursively scan directories", &argsarray.argRecursive,
            "checksums", "SAM------ Calculate the checksums", &argsarray.argDoChecksums,
            "file-types", "SAM------ Query file type with 'file' utility", &argsarray.argDoFileTypes,
            "media-info", "SAM------ Calculate the media signature", &argsarray.argDoMediaSig,
            "rescan-media-info", "SAM------ Rescan all files for media signature", &argsarray.argRescanMediaSig,
            "rescan-archives", "SAM------ Rebuild archive indexes without other metadata", &argsarray.argRescanArchives,
            "scan-archives+", "SAM------ Get the contents of archives (repeat for deep scanning)", &argsarray.argScanArchives,
            "archive-limit", "--M------ Maximum pending archive blobs per metadata run", &argsarray.argArchiveLimit,
            "only", "--M------ Restrict metadata work to one repository file", &argsarray.argOnlyPath,
            "scan-torrents", "SAM------ Get the contents of torrent files", &argsarray.argScanTorrents,
            "all", "SAM------ Enable checksums, file types, media info, and shallow archive/torrent scans", &argsarray.argAll,
            "archive-cache-dir", "S-M------ Root directory for archive member extraction", &argsarray.argArchiveCacheDir,
            "archive-cache-size", "S-M------ Archive member cache size in MiB", &argsarray.argArchiveCacheMiB,
            "archive-bulk", "S-M------ Deep archive bulk extraction mode: auto, always, or never", &argsarray.argArchiveBulk,
            "archive-staging-dir", "S-M------ Root directory for bulk archive extraction", &argsarray.argArchiveStagingDir,
            "archive-staging-size", "S-M------ Bulk archive staging size in MiB (0 = adaptive)", &argsarray.argArchiveStagingMiB,
            "archive-chunk-size", "S-M------ Target archive chunk size in MiB (0 = adaptive)", &argsarray.argArchiveChunkMiB,
            "drop-missing", "SA------- Drop missing files from database", &argsarray.argDropMissing,
            "threads", "SAM------ Number of worker threads", &argsarray.argNumberOfThreads,
            "replace", "S-----R-- Replace existing data (JSON scan or import)", &argsarray.argReplaceCatalog,
            "force", "------R-- Reinitialize an existing repository (init) or replace it (restore)", &argsarray.argForce,
            "pick-hidden", "S-------- Pick hidden files and directories too", &argsarray.argPickHidden,
            "dry-run", "--------J Compute JSON results without writing the catalog", &argsarray.argDryRun,
            "no-input", "-------G- Suppress interactive prompts and input", &argsarray.argNoInput,
            "restore-from", "------R-- Copy this recovery file over the catalog", &argsarray.argRestoreFrom,
            "merge-duplicates", "--------J Analyze and merge duplicates after scan", &argsarray.argMergeDuplicates,
            "pretty", "-------G- Indent saved JSON catalogs for human reading (scan, analyze, and export only)", &argsarray.argPrettyJSON,
            "verbose", "-------G- Be verbose", &argsarray.argVerboseOutputs,
            "text", "----L---- Filter listed catalog paths or SHA1 values", &argsarray.argQueryText,
            "limit", "----L---- Maximum number of listed catalog blobs", &argsarray.argQueryLimit,
            "offset", "----L---- Number of matching catalog blobs to skip", &argsarray.argQueryOffset,
            "video", "----L---- Require video metadata", &argsarray.argQueryVideo,
            "audio", "----L---- Require audio metadata", &argsarray.argQueryAudio,
            "image", "----L---- Require image metadata", &argsarray.argQueryImage,
            "text-stream", "----L---- Require text or subtitle metadata", &argsarray.argQueryTextStream,
            "file-type", "----L---- Require file type metadata", &argsarray.argQueryFileType,
            "archive", "----L---- Require a known archive index", &argsarray.argQueryArchive,
            "torrent", "----L---- Require torrent metadata", &argsarray.argQueryTorrent,
            "duplicate-limit", "-----D--- Maximum number of duplicate groups", &argsarray.argDuplicateLimit,
            "format", "---ILD--- Catalog query/status output format: table or json", &argsarray.argOutputFormat,
            "version", "-------G- Show the application version", &argsarray.argVersion);
    }
    catch (GetOptException ex)
    {
        errorLine("Invalid command-line arguments: ", ex.msg);
        errorLine("Use --help to see the available options.");
        return ParsedCommandLine(ParseStatus.error, CliCommand.noCommand, argsarray);
    }

    switch (command)
    {
    case "init":
        argsarray.argInitRepository = true;
        break;
    case "scan":
        argsarray.argScanFiles = true;
        break;
    case "metadata":
        argsarray.argRunMetadata = true;
        break;
    case "info":
        argsarray.argShowInfo = true;
        break;
    case "status":
        argsarray.argShowStatus = true;
        break;
    case "list":
        argsarray.argList = true;
        break;
    case "duplicates":
        argsarray.argDuplicates = true;
        break;
    case "analyze":
        argsarray.argRunAnalysis = true;
        break;
    case "import":
        argsarray.argImportJSON = argsarray.argJSONFile;
        break;
    case "export":
        if (argsarray.argExportJSON.empty)
            argsarray.argExportJSON = argsarray.argJSONFile;
        break;
    default:
        break;
    }
    if (argsarray.argAll)
    {
        /* --all is a convenience shortcut for the standard extractor set.
         * Explicitly repeated --scan-archives still selects deep scanning. */
        argsarray.argDoChecksums = true;
        argsarray.argDoFileTypes = true;
        argsarray.argDoMediaSig = true;
        if (argsarray.argScanArchives == 0)
            argsarray.argScanArchives = 1;
        argsarray.argScanTorrents = true;
    }
	argsarray.argScanArchivesOption = argsarray.argScanArchives > 0;

    if (helpInformation.helpWanted)
    {
        log(helpText);
        version (unittest)
        {
        }
        else
        {
            defaultGetoptPrinter("A file scanner and metadata scraper", helpInformation.options);
        }
        return ParsedCommandLine(ParseStatus.help, CliCommand.noCommand, argsarray);
    }
    if (argsarray.argVersion)
        return ParsedCommandLine(ParseStatus.showVersion, CliCommand.noCommand, argsarray);

    if (argsarray.argForce && command != "init" && command != "restore")
    {
        errorLine("--force is available only with init or restore.");
        return ParsedCommandLine(ParseStatus.error, CliCommand.noCommand, argsarray);
    }
    if (!argsarray.argRestoreInput.empty && command != "restore")
    {
        errorLine("--input is available only with restore.");
        return ParsedCommandLine(ParseStatus.error, CliCommand.noCommand, argsarray);
    }
    if (!argsarray.argRestoreFrom.empty && command != "recover")
    {
        errorLine("--restore-from is available only with recover.");
        return ParsedCommandLine(ParseStatus.error, CliCommand.noCommand, argsarray);
    }
    if (!argsarray.argExportJSON.empty && command != "export"
        && command != "backup")
    {
        errorLine("--output is available only with export or backup.");
        return ParsedCommandLine(ParseStatus.error, CliCommand.noCommand, argsarray);
    }

    if (command == "recover")
    {
        if (!rootArgument.empty)
            argsarray.argJSONFile = rootArgument;
        if (argsarray.argJSONFile.empty)
        {
            errorLine("recover requires a JSON catalog path.");
            return ParsedCommandLine(ParseStatus.error, CliCommand.noCommand, argsarray);
        }
        if (!validateRecoveryOptions(argsarray))
            return ParsedCommandLine(ParseStatus.error, CliCommand.noCommand, argsarray);
        setVerboseOutputs(argsarray.argVerboseOutputs);
        setVerboseStderr(argsarray.argVerboseOutputs);
        return ParsedCommandLine(ParseStatus.run, CliCommand.recover, argsarray);
    }

    const bool jsonMode = (command == "scan" || command == "analyze"
        || command == "list" || command == "duplicates"
        || command == "status")
        && !argsarray.argJSONFile.empty;
    if (jsonMode)
    {
        if (argsarray.argBaseDir.empty)
            argsarray.argBaseDir = rootArgument.empty ? "." : rootArgument;
        if (argsarray.argJSONFile.empty)
            argsarray.argJSONFile = catalogArgument;
    }
    else if (!rootArgument.empty)
        argsarray.argRepositoryPath = rootArgument;

    if (args.length > 1)
    {
        errorLine("Unexpected positional argument: ", args[1]);
        return ParsedCommandLine(ParseStatus.error, CliCommand.noCommand, argsarray);
    }

    setVerboseOutputs(argsarray.argVerboseOutputs);
    setVerboseStderr(argsarray.argVerboseOutputs);
    if (command.empty)
    {
        errorLine("Choose a command. Use --help to see available commands.");
        return ParsedCommandLine(ParseStatus.error, CliCommand.noCommand, argsarray);
    }
    if (argsarray.argAll && command != "scan" && command != "metadata"
        && command != "analyze")
    {
        errorLine("--all is available only with scan, metadata, or analyze.");
        return ParsedCommandLine(ParseStatus.error, CliCommand.noCommand, argsarray);
    }

    if (argsarray.argRescanArchives && argsarray.argScanArchives == 0
        && !argsarray.argAll)
    {
        errorLine("--rescan-archives requires --scan-archives or --all.");
        return ParsedCommandLine(ParseStatus.error, CliCommand.noCommand, argsarray);
    }

    if (jsonMode)
    {
        if (!validateJsonOptions(command, argsarray))
            return ParsedCommandLine(ParseStatus.error, CliCommand.noCommand, argsarray);
        return ParsedCommandLine(ParseStatus.run, commandToCliCommand(command), argsarray);
    }

    if (!validateRepositoryOptions(command, argsarray))
        return ParsedCommandLine(ParseStatus.error, CliCommand.noCommand, argsarray);
    return ParsedCommandLine(ParseStatus.run, commandToCliCommand(command), argsarray);
}

/** Validate options accepted by the JSON recovery command.
 *
 * Recovery is a narrow operation: it lists recovery files and optionally
 * replaces the catalog with one selected source. Open/scan/query/metadata
 * options must not be silently ignored.
 *
 * Params:
 *     options = Parsed command-line options for `recover`.
 * Returns: `true` when the option combination is valid, `false` after logging
 *     a usage error.
 */
private bool validateRecoveryOptions(ArgsArray options)
{
    if (options.argAll || !options.argExportJSON.empty
        || !options.argRestoreInput.empty || !options.argExportPath.empty
        || !options.argBaseDir.empty || options.argInitRepository
        || options.argScanFiles || options.argRunMetadata
        || options.argRunAnalysis || options.argShowInfo
        || options.argShowStatus || options.argList || options.argDuplicates
        || options.argForce || options.argRecursive || options.argPickHidden
        || options.argDoChecksums || options.argDoFileTypes
        || options.argDoMediaSig || options.argRescanMediaSig || options.argRescanArchives
        || options.argScanArchives != 0 || options.argScanTorrents
        || !options.argArchiveCacheDir.empty || options.argArchiveCacheMiB != 0
        || options.argArchiveBulk != "auto"
        || !options.argArchiveStagingDir.empty
        || options.argArchiveStagingMiB != 0
        || options.argArchiveChunkMiB != 0
        || options.argNumberOfThreads != 1 || options.argReplaceCatalog
        || options.argPrettyJSON || options.argMergeDuplicates
        || !options.argQueryText.empty || options.argQueryLimit != 50
        || options.argQueryOffset != 0 || options.argQueryVideo
        || options.argQueryAudio || options.argQueryImage
        || options.argQueryTextStream || options.argQueryFileType
        || options.argQueryArchive || options.argQueryTorrent
        || options.argDuplicateLimit != 100
        || options.argOutputFormat != "table")
    {
        errorLine("recover supports only --restore-from, --dry-run, "
            ~ "--no-input, and --verbose.");
        return false;
    }
    return true;
}

/** Map a recognized command token to its typed action.
 *
 * Params:
 *   command = Command token accepted by the parser.
 * Returns: The matching `CliCommand`; `noCommand` for an empty token.
 */
private CliCommand commandToCliCommand(string command)
{
    final switch (command)
    {
    case "init":
        return CliCommand.init;
    case "scan":
        return CliCommand.scan;
    case "metadata":
        return CliCommand.metadata;
    case "info":
        return CliCommand.info;
    case "status":
        return CliCommand.status;
    case "list":
        return CliCommand.list;
    case "duplicates":
        return CliCommand.duplicates;
    case "analyze":
        return CliCommand.analyze;
    case "import":
        return CliCommand.importJson;
    case "export":
        return CliCommand.exportJson;
    case "backup":
        return CliCommand.backup;
    case "restore":
        return CliCommand.restore;
    case "recover":
        return CliCommand.recover;
    case "":
        return CliCommand.noCommand;
    }
}

public import dosierskanilo_cli.progressoutput;
