/** Unittests for command-line parsing and progress formatting.
 *
 * Tests exercise public parser, validation, and progress-output contracts
 * without requiring a real terminal or GTK display.
 *
 * Authors: Carsten Schlote, schlote@vahanus.net
 * Copyright: Carsten Schlote, licensed under GPL-3.0-only
 * License: GPL-3.0-only
 */
module dosierskanilo_cli.parsertests;

version (unittest)
{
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
    import std.datetime;
    import core.thread : Thread;
    import core.atomic : atomicLoad;
    import core.sync.mutex : Mutex;
    import dosierskanilo.operations : OperationPhase, OperationProgress,
        OperationState;
    import dosierskanilo_cli.parser;
    import dosierskanilo_cli.logging;
    @("explicit sqlite and json command modes")
    unittest
    {
        enum root = "./test/";
        enum catalog = "./test/json_file_test.json";

        auto sqliteScan = parseCommandLine(["programname", "scan", root,
            "--recursive"]);
        assert(sqliteScan.status == ParseStatus.run);
        assert(sqliteScan.command == CliCommand.scan);
        assert(sqliteScan.options.argRepositoryPath == root);

        auto jsonScanTopLevel = parseCommandLine(["programname", "scan", root,
            "--json", catalog, "--recursive"]);
        assert(jsonScanTopLevel.status == ParseStatus.run);
        assert(jsonScanTopLevel.command == CliCommand.scan);
        assert(jsonScanTopLevel.options.argBaseDir == root);
        assert(jsonScanTopLevel.options.argJSONFile == catalog);
        assert(jsonScanTopLevel.options.argScanFiles);

        auto jsonAnalyzeTopLevel = parseCommandLine(["programname", "analyze",
            "--json", "./test/json_file_v2.json"]);
        assert(jsonAnalyzeTopLevel.status == ParseStatus.run);
        assert(jsonAnalyzeTopLevel.command == CliCommand.analyze);
        assert(jsonAnalyzeTopLevel.options.argBaseDir == ".");
        assert(jsonAnalyzeTopLevel.options.argJSONFile == "./test/json_file_v2.json");
        assert(jsonAnalyzeTopLevel.options.argRunAnalysis);
    }

    @("parser validates command boundaries and isolates consecutive parses")
    unittest
    {
        auto init = parseCommandLine(["program", "init", "./test"]);
        assert(init.status == ParseStatus.run && init.command == CliCommand.init);

        auto metadata = parseCommandLine(["program", "metadata", "./test",
            "--checksums"]);
        assert(metadata.status == ParseStatus.run
            && metadata.command == CliCommand.metadata);
        assert(metadata.options.argDoChecksums);

        const auto verboseBeforeMetadataOptions = isVerboseOutputs();
        scope (exit)
            setVerboseOutputs(verboseBeforeMetadataOptions);
        auto allMetadataOptions = parseCommandLine(["program", "metadata", "./test",
            "--checksums", "--file-types", "--media-info", "--scan-archives",
            "--scan-torrents", "--verbose"]);
        assert(allMetadataOptions.status == ParseStatus.run);
        assert(allMetadataOptions.options.argDoChecksums);
        assert(allMetadataOptions.options.argDoFileTypes);
        assert(allMetadataOptions.options.argDoMediaSig);
        assert(allMetadataOptions.options.argScanArchives == 1);
        assert(allMetadataOptions.options.argScanArchivesOption);
        assert(allMetadataOptions.options.argScanTorrents);
        auto allShortcut = parseCommandLine(["program", "scan", "./test", "--all"]);
        assert(allShortcut.status == ParseStatus.run);
        assert(allShortcut.options.argAll);
        assert(allShortcut.options.argDoChecksums);
        assert(allShortcut.options.argDoFileTypes);
        assert(allShortcut.options.argDoMediaSig);
        assert(allShortcut.options.argScanArchives == 1);
        assert(allShortcut.options.argScanArchivesOption);
        assert(allShortcut.options.argScanTorrents);
        auto allDeepArchive = parseCommandLine(["program", "scan", "./test",
            "--all", "--scan-archives", "--scan-archives"]);
        assert(allDeepArchive.status == ParseStatus.run);
        assert(allDeepArchive.options.argScanArchives == 2);
        assert(allDeepArchive.options.argScanArchivesOption);
        assert(helpText.canFind("--all"));
        auto allInfo = parseCommandLine(["program", "info", "./test", "--all"]);
        assert(allInfo.status == ParseStatus.error);
        auto allJsonAnalyze = parseCommandLine(["program", "analyze",
            "--json", "./test/json_file_v2.json", "--all"]);
        assert(allJsonAnalyze.status == ParseStatus.run);
        assert(allJsonAnalyze.options.argDoChecksums);
        assert(allJsonAnalyze.options.argDoFileTypes);
        assert(allJsonAnalyze.options.argDoMediaSig);
        assert(allJsonAnalyze.options.argScanArchives == 1);
        assert(allJsonAnalyze.options.argScanTorrents);
        auto deepArchive = parseCommandLine(["program", "metadata", "./test",
            "--scan-archives", "--scan-archives"]);
        assert(deepArchive.status == ParseStatus.run);
        assert(deepArchive.options.argScanArchives == 2);
        assert(deepArchive.options.argScanArchivesOption);
        auto archiveLimit = parseCommandLine(["program", "metadata", "./test",
            "--scan-archives", "--scan-archives", "--archive-limit", "5"]);
        assert(archiveLimit.status == ParseStatus.run);
        assert(archiveLimit.options.argArchiveLimit == 5);
        auto invalidArchiveLimitScan = parseCommandLine(["program", "scan",
            "./test", "--archive-limit", "5"]);
        assert(invalidArchiveLimitScan.status == ParseStatus.error);
        auto invalidArchiveLimitNoScan = parseCommandLine(["program", "metadata",
            "./test", "--checksums", "--archive-limit", "5"]);
        assert(invalidArchiveLimitNoScan.status == ParseStatus.error);
        auto invalidArchiveLimitMixed = parseCommandLine(["program", "metadata",
            "./test", "--scan-archives", "--checksums", "--archive-limit", "5"]);
        assert(invalidArchiveLimitMixed.status == ParseStatus.error);
        auto onlyPath = parseCommandLine(["program", "metadata", "./test",
            "--scan-archives", "--rescan-media-info",
            "--only", "archives/sample.zip"]);
        assert(onlyPath.status == ParseStatus.run);
        assert(onlyPath.options.argOnlyPath == "archives/sample.zip");
        assert(helpText.canFind("--only"));
        auto invalidOnlyScan = parseCommandLine(["program", "scan", "./test",
            "--only", "archives/sample.zip"]);
        assert(invalidOnlyScan.status == ParseStatus.error);
        auto invalidOnlyJson = parseCommandLine(["program", "scan", "--json",
            "./test/json_file_v2.json", "--only", "archives/sample.zip"]);
        assert(invalidOnlyJson.status == ParseStatus.error);
        const auto rescanArchives = parseCommandLine(["program", "metadata", "./test",
            "--scan-archives", "--rescan-archives"]);
        assert(rescanArchives.status == ParseStatus.run);
        assert(rescanArchives.options.argRescanArchives);
        assert(!rescanArchives.options.argRescanMediaSig);
        const auto rescanArchivesJson = parseCommandLine(["program", "scan", "--json",
            "./test/json_file_v2.json", "--all", "--rescan-archives"]);
        assert(rescanArchivesJson.status == ParseStatus.run);
        const auto invalidRescanArchives = parseCommandLine(["program", "metadata", "./test",
            "--rescan-archives"]);
        assert(invalidRescanArchives.status == ParseStatus.error);
        assert(helpText.canFind("--rescan-archives"));
        auto cachedArchive = parseCommandLine(["program", "scan", "./test",
            "--scan-archives", "--archive-cache-dir", "./cache",
            "--archive-cache-size", "64"]);
        assert(cachedArchive.status == ParseStatus.run);
        assert(cachedArchive.options.argArchiveCacheDir == "./cache");
        assert(cachedArchive.options.argArchiveCacheMiB == 64);
        auto bulkArchive = parseCommandLine(["program", "scan", "./test",
            "--scan-archives", "--archive-bulk", "always",
            "--archive-staging-dir", "./staging", "--archive-staging-size", "128",
            "--archive-chunk-size", "256"]);
        assert(bulkArchive.status == ParseStatus.run);
        assert(bulkArchive.options.argArchiveBulk == "always");
        assert(bulkArchive.options.argArchiveStagingDir == "./staging");
        assert(bulkArchive.options.argArchiveStagingMiB == 128);
        assert(bulkArchive.options.argArchiveChunkMiB == 256);
        auto invalidBulkMode = parseCommandLine(["program", "scan", "./test",
            "--scan-archives", "--archive-bulk", "sometimes"]);
        assert(invalidBulkMode.status == ParseStatus.error);
        auto prettyExport = parseCommandLine(["program", "export", "./test",
            "--output=./test/export.json", "--pretty"]);
        assert(prettyExport.status == ParseStatus.run);
        assert(prettyExport.options.argPrettyJSON);
        assert(allMetadataOptions.options.argVerboseOutputs);
        assert(helpText.canFind("--checksums"));
        assert(helpText.canFind("--file-types"));
        assert(helpText.canFind("--media-info"));
        assert(helpText.canFind("--scan-archives"));
        assert(helpText.canFind("--scan-torrents"));
        assert(helpText.canFind("--archive-cache-dir"));
        assert(helpText.canFind("--archive-cache-size"));
        assert(helpText.canFind("--archive-bulk"));
        assert(helpText.canFind("--archive-staging-dir"));
        assert(helpText.canFind("--archive-staging-size"));
        assert(helpText.canFind("--archive-chunk-size"));
        assert(helpText.canFind("--pretty"));
        assert(helpText.canFind("--no-input"));
        assert(helpText.canFind("--force"));
        assert(helpText.canFind("--input"));
        assert(helpText.canFind("backup"));
        assert(helpText.canFind("restore"));
        auto backupCommand = parseCommandLine(["program", "backup", "./test",
            "--output", "./test/backup.sqlite3"]);
        assert(backupCommand.status == ParseStatus.run);
        assert(backupCommand.command == CliCommand.backup);
        assert(backupCommand.options.argExportJSON == "./test/backup.sqlite3");
        auto restoreCommand = parseCommandLine(["program", "restore", "./test",
            "--input", "./test/backup.sqlite3", "--force"]);
        assert(restoreCommand.status == ParseStatus.run);
        assert(restoreCommand.command == CliCommand.restore);
        assert(restoreCommand.options.argRestoreInput == "./test/backup.sqlite3");
        assert(restoreCommand.options.argForce);
        assert(helpText.canFind("recover"));
        assert(helpText.canFind("--verbose"));
        assert(helpText.canFind("S A M I L D R G J"));
        auto forcedInit = parseCommandLine(["program", "init", "./test",
            "--force"]);
        assert(forcedInit.status == ParseStatus.run);
        assert(forcedInit.options.argInitRepository);
        assert(forcedInit.options.argForce);
        auto invalidForce = parseCommandLine(["program", "scan", "./test",
            "--force"]);
        assert(invalidForce.status == ParseStatus.error);
        auto outdatedMetadataFlag = parseCommandLine(["program", "metadata",
            "./test", "--checksum"]);
        assert(outdatedMetadataFlag.status == ParseStatus.error);

        auto analysis = parseCommandLine(["program", "analyze", "./test",
            "--drop-missing"]);
        assert(analysis.status == ParseStatus.run
            && analysis.command == CliCommand.analyze);
        assert(analysis.options.argDropMissing);

        auto info = parseCommandLine(["program", "info", "./test", "--format=json"]);
        assert(info.status == ParseStatus.run && info.command == CliCommand.info);
        assert(info.options.argOutputFormat == "json");

        auto status = parseCommandLine(["program", "status", "./test",
            "--format=json"]);
        assert(status.status == ParseStatus.run
            && status.command == CliCommand.status);
        assert(status.options.argShowStatus);
        assert(status.options.argOutputFormat == "json");

        auto jsonStatus = parseCommandLine(["program", "status", "--json",
            "./test/json_file_v2.json", "--base-dir", "./test", "--format=json"]);
        assert(jsonStatus.status == ParseStatus.run
            && jsonStatus.command == CliCommand.status);
        assert(jsonStatus.options.argJSONFile == "./test/json_file_v2.json");
        assert(jsonStatus.options.argBaseDir == "./test");
        assert(jsonStatus.options.argShowStatus);

        auto invalidStatus = parseCommandLine(["program", "status", "./test",
            "--text=needle"]);
        assert(invalidStatus.status == ParseStatus.error);

        auto invalidPrettyList = parseCommandLine(["program", "list", "./test",
            "--pretty"]);
        assert(invalidPrettyList.status == ParseStatus.error);
        auto invalidRestoreFromScan = parseCommandLine(["program", "scan",
            "./test", "--restore-from", "./backup.json"]);
        assert(invalidRestoreFromScan.status == ParseStatus.error);

        auto list = parseCommandLine(["program", "list", "./test", "--text=needle",
            "--limit=10", "--offset=1", "--video", "--format=json"]);
        assert(list.status == ParseStatus.run && list.command == CliCommand.list);
        assert(list.options.argQueryText == "needle");
        assert(list.options.argQueryLimit == 10 && list.options.argQueryOffset == 1);
        assert(list.options.argQueryVideo && list.options.argOutputFormat == "json");

        auto duplicates = parseCommandLine(["program", "duplicates", "./test",
            "--duplicate-limit=5", "--format=json"]);
        assert(duplicates.status == ParseStatus.run
            && duplicates.command == CliCommand.duplicates);
        assert(duplicates.options.argDuplicateLimit == 5);

        auto imported = parseCommandLine(["program", "import", "./test",
            "./test/json_file_v1.json", "--replace"]);
        assert(imported.status == ParseStatus.run
            && imported.command == CliCommand.importJson);
        assert(imported.options.argRepositoryPath == "./test");
        assert(imported.options.argImportJSON == "./test/json_file_v1.json");
        assert(imported.options.argReplaceCatalog);

        auto exported = parseCommandLine(["program", "export", "./test",
            "--output=./test/export.json",
            "--path=archives/sample.zip!/payload/copy.txt"]);
        assert(exported.status == ParseStatus.run
            && exported.command == CliCommand.exportJson);
        assert(exported.options.argExportJSON == "./test/export.json");
        assert(exported.options.argExportPath
            == "archives/sample.zip!/payload/copy.txt");

        auto jsonScan = parseCommandLine(["program", "scan", "./test",
            "--json", "./test/out.json", "--recursive", "--checksums"]);
        assert(jsonScan.status == ParseStatus.run
            && jsonScan.command == CliCommand.scan);
        assert(jsonScan.options.argBaseDir == "./test");
        assert(jsonScan.options.argJSONFile == "./test/out.json");

        auto jsonScanNoInput = parseCommandLine(["program", "scan", "./test",
            "--json", "./test/out.json", "--no-input"]);
        assert(jsonScanNoInput.status == ParseStatus.run);
        assert(jsonScanNoInput.options.argNoInput);

        auto recovery = parseCommandLine(["program", "recover",
            "./test/catalog.json", "--restore-from", "./test/backup.json"]);
        assert(recovery.status == ParseStatus.run);
        assert(recovery.command == CliCommand.recover);
        assert(recovery.options.argJSONFile == "./test/catalog.json");
        assert(recovery.options.argRestoreFrom == "./test/backup.json");

        auto recoveryDryRun = parseCommandLine(["program", "recover",
            "./test/catalog.json", "--restore-from", "./test/backup.json",
            "--dry-run"]);
        assert(recoveryDryRun.status == ParseStatus.run);
        assert(recoveryDryRun.options.argDryRun);

        auto invalidRecovery = parseCommandLine(["program", "recover",
            "./test/catalog.json", "--text=needle"]);
        assert(invalidRecovery.status == ParseStatus.error);
        auto invalidRecoveryMetadata = parseCommandLine(["program", "recover",
            "./test/catalog.json", "--checksums"]);
        assert(invalidRecoveryMetadata.status == ParseStatus.error);

        auto jsonScanMergeDryRun = parseCommandLine(["program", "scan",
            "./test", "--json", "./test/out.json", "--checksums",
            "--merge-duplicates", "--dry-run"]);
        assert(jsonScanMergeDryRun.status == ParseStatus.run);
        assert(jsonScanMergeDryRun.options.argMergeDuplicates);
        assert(jsonScanMergeDryRun.options.argDryRun);
        assert(helpText.canFind("--merge-duplicates"));
        assert(helpText.canFind("--dry-run"));

        auto jsonAnalyze = parseCommandLine(["program", "analyze",
            "--json", "./test/json_file_v1.json", "--drop-missing",
            "--dry-run"]);
        assert(jsonAnalyze.status == ParseStatus.run
            && jsonAnalyze.command == CliCommand.analyze);
        assert(jsonAnalyze.options.argBaseDir == ".");
        assert(jsonAnalyze.options.argDryRun);

        auto invalidRepositoryDryRun = parseCommandLine(["program", "scan",
            "./test", "--dry-run"]);
        assert(invalidRepositoryDryRun.status == ParseStatus.error);
        auto invalidJsonAnalyzeMerge = parseCommandLine(["program", "analyze",
            "--json", "./test/json_file_v1.json", "--merge-duplicates"]);
        assert(invalidJsonAnalyzeMerge.status == ParseStatus.error);

        auto invalidSqliteOption = parseCommandLine(["program", "scan", "./test",
            "--limit=5"]);
        assert(invalidSqliteOption.status == ParseStatus.error);

        auto extraPosition = parseCommandLine(["program", "scan", "./test",
            "./test/unexpected.json"]);
        assert(extraPosition.status == ParseStatus.error);

        auto invalidFormat = parseCommandLine(["program", "list", "./test",
            "--format=xml"]);
        assert(invalidFormat.status == ParseStatus.error);

        auto invalidJsonQuery = parseCommandLine(["program", "scan", "./test",
            "--json", "./test/out.json", "--text=needle"]);
        assert(invalidJsonQuery.status == ParseStatus.error);

        auto missingJsonCatalog = parseCommandLine(["program", "scan",
            "./test", "--json"]);
        assert(missingJsonCatalog.status == ParseStatus.error);

        auto invalidJsonScanOption = parseCommandLine(["program", "scan",
            "./test", "--json", "./test/out.json", "--drop-missing"]);
        assert(invalidJsonScanOption.status == ParseStatus.error);

        auto unsupported = parseCommandLine(["program", "metadata", "./test"]);
        assert(unsupported.status == ParseStatus.error);

        auto first = parseCommandLine(["program", "scan", "./test", "--recursive",
            "--checksums"]);
        assert(first.status == ParseStatus.run);
        auto second = parseCommandLine(["program", "info", "./test"]);
        assert(second.status == ParseStatus.run);
        assert(!second.options.argRecursive);
        assert(!second.options.argDoChecksums);
        assert(second.options.argQueryText.length == 0);
        assert(second.options.argOutputFormat == "table");

        auto help = parseCommandLine(["program", "--help"]);
        assert(help.status == ParseStatus.help);
        auto helpWithTrailingArgument = parseCommandLine(["program", "--help", "scan"]);
        assert(helpWithTrailingArgument.status == ParseStatus.help);
        auto versionResult = parseCommandLine(["program", "--version"]);
        assert(versionResult.status == ParseStatus.showVersion);
    }

    @("shortenMiddle")
    unittest
    {
        auto type0 = shortenMiddle("123456", 3);
        assert(type0 == "123"d, type0.to!string);

        auto str1 = "test/dummy-text-file.txt";
        auto type1 = shortenMiddle(str1, 60);
        assert(type1 == str1.to!dstring, type1.to!string);
        assert(type1.length == str1.length, type1.to!string);

        auto str2 = "test/test2/test3/test4/very-long-dummy-very-long-audio-file.mp3";
        auto type2 = shortenMiddle(str2, 60);
        auto str2a = "test/test2/test3/test4/very-l...mmy-very-long-audio-file.mp3"d;
        assert(type2 == str2a, type2.to!string);
        assert(type2.length == 60, type2.to!string);

        auto type3 = shortenMiddle(`さいごの果実 / ミツバチと科学者`, 10);
        assert(type3 == "さいごの...科学者"d, type3.to!string);
        assert(type3.length == 10, type3.to!string);

        auto type4 = shortenMiddle("|aaaa|bbbb|cccc|dddd|eeee|ffff|gggg|hhhh", 15);
        assert(type4.length == 15, type4.to!string);
        assert(type4 == "|aaaa|...g|hhhh", type4.to!string);
    }

    unittest
    {
        dstring a = "!--- !--- !--- ";
        dstring a1 = padLeft(a, 10);
        assert(a == a1, a1.to!string);

        dstring a2 = padLeft(a, 15);
        assert(a == a2, a2.to!string);

        dstring a3 = padLeft(a, 20);
        dstring b3 = "     !--- !--- !--- "d;
        assert(b3 == a3, a3.to!string);

    }

    @("makeProgressString")
    unittest
    {
        auto s1 = makeProgressString(0, 100);
        assert(searching.startsWith(s1, "- 0.000000"), s1);
        auto s2 = makeProgressString(50, 100);
        assert(searching.startsWith(s2, "\\ 0.500000"), s2);
        auto s3 = makeProgressString(100, 100);
        assert(searching.startsWith(s3, "| 1.000000"), s3);
    }

    @("formatOperationDuration formats final operation timing")
    unittest
    {
        assert(formatOperationDuration(dur!"msecs"(123)) == "123ms");
        assert(formatOperationDuration(dur!"msecs"(1500)) == "1.5s");
        assert(formatOperationDuration(dur!"seconds"(65)) == "1m05s");
        assert(formatOperationDuration(dur!"seconds"(3665)) == "1h01m");
    }

    @("formatProgressCount groups thousands")
    unittest
    {
        assert(formatProgressCount(0) == "0");
        assert(formatProgressCount(999) == "999");
        assert(formatProgressCount(1000) == "1,000");
        assert(formatProgressCount(2600000) == "2,600,000");
    }

    @("formatOperationProgressLine reports phase, counts, timing, and path")
    unittest
    {
        OperationProgress event;
        event.phase = OperationPhase.checksums;
        event.completed = 24;
        event.total = 100;
        event.totalKnown = true;
        event.subtaskCompleted = 16 * 1024 * 1024;
        event.subtaskTotal = 32 * 1024 * 1024;
        event.subtaskTotalKnown = true;
        event.subtaskUnit = "bytes";
        event.path = "/library/films/A very long film filename.mkv";

        auto wide = formatOperationProgressLine(event, 100, false,
            dur!"seconds"(12), true);
        assert(wide.length <= 100, wide);
        assert(wide.canFind("checksums"), wide);
        assert(wide.canFind("24/100"), wide);
        assert(wide.canFind("16.0 MiB/32.0 MiB"), wide);
        assert(wide.canFind("filename.mkv"), wide);
        assert(wide.canFind("12s"), wide);
        assert(!wide.canFind("Catalog"), wide);

        auto narrow = formatOperationProgressLine(event, 60, false,
            dur!"seconds"(12));
        assert(narrow.length <= 60, narrow);
        assert(narrow.canFind("24/100"), narrow);

        auto veryNarrow = formatOperationProgressLine(event, 35, false,
            dur!"seconds"(12));
        assert(veryNarrow.length <= 35, veryNarrow);

        event.state = OperationState.cancelling;
        auto cancelled = formatOperationProgressLine(event, 100, false,
            dur!"seconds"(12), true);
        assert(cancelled.canFind("cancelling"), cancelled);
        assert(cancelled.canFind("checksums"), cancelled);
    }

    @("formatOperationProgressLine shows unknown-total progress and paths")
    unittest
    {
        OperationProgress event;
        event.phase = OperationPhase.scanning;
        event.completed = 1234567;
        event.path = "/library/films/A very long film filename.mkv";

        auto line = formatOperationProgressLine(event, 100);
        assert(line.canFind("1,234,567 items"), line);
        assert(line.canFind("filename.mkv"), line);
        assert(line.length <= 100, line);
    }

    @("printProgress")
    unittest
    {
        printProgress(0, 1000, "test/dummy-text-file.txt");
        printProgress(1, 1000, "test/dummy-text-file.txt");
        printProgress(10, 1000, "test/dummy-text-file.txt");
        printProgress(100, 1000, "test/dummy-text-file.txt");
        printProgress(1000, 1000, "test/dummy-text-file.txt");
        logLine("");
    }

    @("operation output tracks the active operation")
    unittest
    {
        clearOperationProgress();
        assert(!operationOutputActive());
        prepareOperationOutput("test operation", "target");
        assert(operationOutputActive());
        clearOperationProgress();
        assert(!operationOutputActive());
    }
}
