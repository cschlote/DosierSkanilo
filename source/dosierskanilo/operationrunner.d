/** Executors for frontend-neutral long-running operations.
 *
 * Authors: Carsten Schlote, schlote@vahanus.net
 * Copyright: Carsten Schlote, licensed under GPL-3.0-only
 * License: GPL-3.0-only
 */
module dosierskanilo.operationrunner;

import std.exception : enforce;

import dosierskanilo.operations;
import dosierskanilo.service.storageio : CatalogWriteException;
import dosierskanilo.model.namedbinaryblob : NamedBinaryBlobCatalog;
import dosierskanilo.repository : Repository;
import dosierskanilo.repository.types : MetadataScanOptions, RepositoryAnalysisOptions;
import dosierskanilo.operationlease : OperationTargetBusyException,
    TargetWriteLease;
import dosierskanilo.service.jsonoperations : analyzeJsonCatalog,
    commitJsonCatalog, scanJsonCatalog;

/**
 * Execute a SQLite repository or explicit JSON catalog scan.
 *
 * The request is validated with `validateOperationRequest`, the target write
 * lease is acquired, and the operation runs synchronously to a terminal result.
 *
 * Params:
 *   request = scan request with an explicit target and scan/metadata options.
 *   control = cooperative cancel/pause control; a fresh control is used when null.
 * Returns:
 *   Terminal result with scan/metadata summaries and `changesCommitted`.
 * Throws:
 *   `Exception` carrying the validation message when the request shape is
 *   invalid. Busy-target and backend failures are returned in `result`.
 */
OperationResult runOperation(ScanOperationRequest request,
    OperationControl control)
{
    auto validation = validateOperationRequest(request);
    enforce(validation.valid, validation.message);
    if (control is null)
        control = new OperationControl();

    OperationResult result;
    result.operationId = request.operationId;
    result.operation = OperationKind.scan;
    result.state = OperationState.running;
    TargetWriteLease lease;
    try
        lease = acquireOperationTargetLease(request.target);
    catch (OperationTargetBusyException ex)
        return failedOperation(request.operationId, OperationKind.scan,
            OperationErrorCode.targetBusy, ex.msg);
    catch (Exception ex)
        return failedOperation(request.operationId, OperationKind.scan,
            OperationErrorCode.backendFailure, ex.msg);
    scope (exit)
        lease.release();

    if (request.target.mode == OperationStorageMode.jsonCatalog)
    {
        auto jsonResult = runJsonScanOperation(request, control);
        lease.release();
        return jsonResult;
    }

    return runRepositoryOperation(request.operationId, OperationKind.scan,
        request.target, lease, control, OperationPhase.scanning,
        "Catalog scan completed.",
        "Catalog scan cancelled; staged changes were discarded.",
        (ref OperationResult result, Repository repository) {
            auto execution = repository.scanControlled(request.scanOptions,
                control, request.operationId, lease);
            result.scanSummary = execution.summary;
            result.changesCommitted = execution.committed;
            if (execution.cancelled)
            {
                result.state = OperationState.cancelled;
                return;
            }

            if (requestsMetadata(request.metadataOptions))
            {
                auto metadata = repository.updateMetadataControlled(
                    request.metadataOptions, control, request.operationId, lease);
                result.metadataSummary = metadata.summary;
                result.changesCommitted = result.changesCommitted
                    || metadata.committed;
                if (metadata.cancelled)
                {
                    result.state = OperationState.cancelled;
                    return;
                }
            }

            if (request.mergeDuplicates)
            {
                RepositoryAnalysisOptions analysisOptions;
                analysisOptions.mergeDuplicates = true;
                auto analysis = repository.analyzeControlled(analysisOptions,
                    control, request.operationId, lease);
                result.analysisSummary = analysis.summary;
                result.changesCommitted = result.changesCommitted
                    || analysis.committed;
                if (analysis.cancelled)
                    result.state = OperationState.cancelled;
            }
        });
}

/** Execute repository metadata extraction through the shared operation contract.
 *
 * Params:
 *     request = Metadata request describing the repository and options.
 *     control = Callback channel; when `null` a fresh control is created.
 * Returns: The operation result. Validation failures, busy targets and backend
 *     errors are returned as failed results rather than thrown.
 */
OperationResult runOperation(MetadataOperationRequest request,
    OperationControl control)
{
    auto validation = validateOperationRequest(request);
    enforce(validation.valid, validation.message);
    enforce(request.target.mode == OperationStorageMode.repository,
        "The metadata executor requires a repository target.");
    if (control is null)
        control = new OperationControl();

    OperationResult result;
    result.operationId = request.operationId;
    result.operation = OperationKind.metadata;
    result.state = OperationState.running;
    TargetWriteLease lease;
    try
        lease = acquireOperationTargetLease(request.target);
    catch (OperationTargetBusyException ex)
        return failedOperation(request.operationId, OperationKind.metadata,
            OperationErrorCode.targetBusy, ex.msg);
    catch (Exception ex)
        return failedOperation(request.operationId, OperationKind.metadata,
            OperationErrorCode.backendFailure, ex.msg);
    scope (exit)
        lease.release();

    return runRepositoryOperation(request.operationId, OperationKind.metadata,
        request.target, lease, control, metadataFinalPhase(request.options),
        "Catalog metadata operation completed.",
        "Catalog metadata operation cancelled.",
        (ref OperationResult result, Repository repository) {
            auto execution = repository.updateMetadataControlled(request.options,
                control, request.operationId, lease);
            result.metadataSummary = execution.summary;
            result.changesCommitted = execution.committed;
            result.state = execution.cancelled ? OperationState.cancelled
                : OperationState.completed;
        });
}

/** Execute repository analysis through the shared operation contract.
 *
 * Params:
 *     request = Analysis request describing the repository and options.
 *     control = Callback channel; when `null` a fresh control is created.
 * Returns: The operation result. Validation failures, busy targets and backend
 *     errors are returned as failed results rather than thrown.
 */
OperationResult runOperation(AnalysisOperationRequest request,
    OperationControl control)
{
    auto validation = validateOperationRequest(request);
    enforce(validation.valid, validation.message);
    if (control is null)
        control = new OperationControl();

    OperationResult result;
    result.operationId = request.operationId;
    result.operation = OperationKind.analyze;
    result.state = OperationState.running;
    TargetWriteLease lease;
    try
        lease = acquireOperationTargetLease(request.target);
    catch (OperationTargetBusyException ex)
        return failedOperation(request.operationId, OperationKind.analyze,
            OperationErrorCode.targetBusy, ex.msg);
    catch (Exception ex)
        return failedOperation(request.operationId, OperationKind.analyze,
            OperationErrorCode.backendFailure, ex.msg);
    scope (exit)
        lease.release();

    if (request.target.mode == OperationStorageMode.jsonCatalog)
    {
        auto jsonResult = runJsonAnalysisOperation(request, control);
        lease.release();
        return jsonResult;
    }

    return runRepositoryOperation(request.operationId, OperationKind.analyze,
        request.target, lease, control, OperationPhase.analysisCleanup,
        "Catalog analysis completed.",
        "Catalog analysis cancelled; staged changes were discarded.",
        (ref OperationResult result, Repository repository) {
            if (requestsMetadata(request.metadataOptions))
            {
                auto metadata = repository.updateMetadataControlled(
                    request.metadataOptions, control, request.operationId, lease);
                result.metadataSummary = metadata.summary;
                result.changesCommitted = metadata.committed;
                if (metadata.cancelled)
                {
                    result.state = OperationState.cancelled;
                    return;
                }
            }
            auto execution = repository.analyzeControlled(request.options,
                control, request.operationId, lease);
            result.analysisSummary = execution.summary;
            result.changesCommitted = result.changesCommitted
                || execution.committed;
            result.state = execution.cancelled ? OperationState.cancelled
                : OperationState.completed;
        });
}

/** Run a repository-backed operation with uniform progress and error mapping.
 *
 * The repository is opened from `target.repositoryRoot`, the supplied delegate
 * performs the actual work, and common failures are converted into a failed
 * `OperationResult` instead of escaping. The caller is responsible for holding
 * and releasing `lease` for the duration of this call.
 *
 * Params:
 *     operationId = Identifier reported in progress and result objects.
 *     operation = Kind of operation being executed.
 *     target = Storage target whose repository root is opened.
 *     lease = Write lease held by the caller while the operation runs.
 *     control = Callback channel used for progress, pause and cancellation.
 *     successPhase = Phase reported in the final completed progress message.
 *     completedMessage = Message attached to a completed result.
 *     cancelledMessage = Message attached to a cancelled result.
 *     execute = Delegate that performs the operation on the open repository.
 * Returns: The operation result. Failures are captured in `state`, `errorCode`
 *     and `error` rather than thrown.
 */
private OperationResult runRepositoryOperation(ulong operationId,
    OperationKind operation, OperationTarget target, TargetWriteLease lease,
    OperationControl control,
    OperationPhase successPhase, string completedMessage,
    string cancelledMessage,
    void delegate(ref OperationResult result, Repository repository) execute)
{
    OperationResult result;
    result.operationId = operationId;
    result.operation = operation;
    result.state = OperationState.running;
    control.setPauseAvailable(false);

    Repository repository;
    try
    {
        reportOperation(control, operationId, operation,
            OperationPhase.validating, OperationState.running,
            "Opening repository.");
        if (control.cancellationRequested)
            result.state = OperationState.cancelled;
        else
        {
            repository = Repository.open(target.repositoryRoot);
            execute(result, repository);
            if (result.state == OperationState.running)
                result.state = OperationState.completed;
        }
    }
    catch (OperationCallbackException ex)
    {
        result.state = OperationState.failed;
        result.errorCode = OperationErrorCode.callbackFailure;
        result.error = ex.msg;
    }
    catch (CatalogWriteException ex)
    {
        result.state = OperationState.failed;
        result.errorCode = OperationErrorCode.backendFailure;
        result.error = ex.msg;
        applyCatalogWriteFailure(result, ex);
    }
    catch (Exception ex)
    {
        result.state = OperationState.failed;
        result.errorCode = OperationErrorCode.backendFailure;
        result.error = ex.msg;
    }
    finally
    {
        if (repository !is null)
            repository.close();
    }

    if (result.state == OperationState.completed
        || result.state == OperationState.cancelled)
        result.errorCode = OperationErrorCode.none;
    auto message = result.state == OperationState.completed
        ? completedMessage
        : result.state == OperationState.cancelled
            ? cancelledMessage
            : result.error;
    try
        reportOperation(control, operationId, operation, successPhase,
            result.state, message,
            operation == OperationKind.scan
                ? result.scanSummary.filesFound
                : result.operation == OperationKind.metadata
                    ? result.metadataSummary.blobsVisited
                    : result.analysisSummary.mergedBlobs,
            false);
    catch (OperationCallbackException ex)
    {
        result.state = OperationState.failed;
        result.errorCode = OperationErrorCode.callbackFailure;
        result.error = ex.msg;
    }
    return result;
}

/** Choose the phase reported after a metadata update.
 *
 * Torrent handling takes precedence over archive scanning, then media info,
 * file-type detection and checksums.
 *
 * Params:
 *     options = Metadata options that were requested.
 * Returns: The most specific enabled phase, or `OperationPhase.discovering`
 *     when no metadata option is enabled.
 */
private OperationPhase metadataFinalPhase(MetadataScanOptions options)
{
    if (options.scanTorrents) return OperationPhase.torrents;
    if (options.scanArchives) return OperationPhase.archives;
    if (options.extractMediaInfo) return OperationPhase.mediaInfo;
    if (options.detectFileTypes) return OperationPhase.fileTypes;
    if (options.calculateChecksums) return OperationPhase.checksums;
    return OperationPhase.discovering;
}

/** Run a scan against a JSON catalog, including optional partial save.
 *
 * When cancellation happens during scanning, the collected catalog is saved
 * only if `request.savePartialOnCancel` is set and the request is not a dry
 * run.
 *
 * Params:
 *     request = Scan request describing target, options and save policy.
 *     control = Callback channel used for progress, pause and cancellation.
 * Returns: The operation result. Failures are captured in `state`, `errorCode`
 *     and `error` rather than thrown.
 */
private OperationResult runJsonScanOperation(ScanOperationRequest request,
    OperationControl control)
{
    OperationResult result;
    result.operationId = request.operationId;
    result.operation = OperationKind.scan;
    result.state = OperationState.running;
    control.setPauseAvailable(false);
    try
    {
        reportOperation(control, request.operationId, OperationKind.scan,
            OperationPhase.jsonRead, OperationState.running,
            "Reading JSON catalog.");
        if (control.cancellationRequested)
            result.state = OperationState.cancelled;
        else
        {
            auto execution = scanJsonCatalog(request.target.catalogPath,
                request.target.filesystemRoot, request.forceJsonOverwrite,
                request.scanOptions, request.metadataOptions,
                request.mergeDuplicates, control,
                request.operationId);
            result.scanSummary = execution.scanSummary;
            result.metadataSummary = execution.metadataSummary;
            result.analysisSummary = execution.analysisSummary;
            if (execution.cancelled)
            {
                result.state = OperationState.cancelled;
                if (request.savePartialOnCancel && !request.dryRun)
                {
                    enforce(commitJsonCatalog(request.target.catalogPath,
                        execution.catalog, request.prettyJson),
                        "Failed to save collected JSON data after cancellation.");
                    result.changesCommitted = true;
                }
            }
            else if (!commitJsonAtSafePoint(request.target.catalogPath,
                execution.catalog, control, request.operationId,
                OperationKind.scan, request.dryRun,
                request.savePartialOnCancel, request.prettyJson))
                result.state = OperationState.cancelled;
            else
            {
                result.changesCommitted = !request.dryRun;
                result.state = request.savePartialOnCancel
                    && control.cancellationRequested
                    ? OperationState.cancelled : OperationState.completed;
            }
        }
    }
    catch (OperationCallbackException ex)
    {
        result.state = OperationState.failed;
        result.errorCode = OperationErrorCode.callbackFailure;
        result.error = ex.msg;
    }
    catch (CatalogWriteException ex)
    {
        result.state = OperationState.failed;
        result.errorCode = OperationErrorCode.backendFailure;
        result.error = ex.msg;
        applyCatalogWriteFailure(result, ex);
    }
    catch (Exception ex)
    {
        result.state = OperationState.failed;
        result.errorCode = OperationErrorCode.backendFailure;
        result.error = ex.msg;
    }
    if (result.state == OperationState.completed
        || result.state == OperationState.cancelled)
        result.errorCode = OperationErrorCode.none;
    return result;
}

/** Run an analysis against a JSON catalog.
 *
 * Analysis results are committed through a pause/cancel safe point; a dry run
 * never writes the catalog.
 *
 * Params:
 *     request = Analysis request describing target, options and save policy.
 *     control = Callback channel used for progress, pause and cancellation.
 * Returns: The operation result. Failures are captured in `state`, `errorCode`
 *     and `error` rather than thrown.
 */
private OperationResult runJsonAnalysisOperation(AnalysisOperationRequest request,
    OperationControl control)
{
    OperationResult result;
    result.operationId = request.operationId;
    result.operation = OperationKind.analyze;
    result.state = OperationState.running;
    control.setPauseAvailable(false);
    try
    {
        reportOperation(control, request.operationId, OperationKind.analyze,
            OperationPhase.jsonRead, OperationState.running,
            "Reading JSON catalog.");
        if (control.cancellationRequested)
            result.state = OperationState.cancelled;
        else
        {
            auto execution = analyzeJsonCatalog(request.target.catalogPath,
                request.target.filesystemRoot, request.forceJsonOverwrite,
                request.metadataOptions, request.options, control,
                request.operationId);
            result.metadataSummary = execution.metadataSummary;
            result.analysisSummary = execution.analysisSummary;
            if (execution.cancelled)
                result.state = OperationState.cancelled;
            else if (!commitJsonAtSafePoint(request.target.catalogPath,
                execution.catalog, control, request.operationId,
                OperationKind.analyze, request.dryRun, false,
                request.prettyJson))
                result.state = OperationState.cancelled;
            else
            {
                result.changesCommitted = !request.dryRun;
                result.state = OperationState.completed;
            }
        }
    }
    catch (OperationCallbackException ex)
    {
        result.state = OperationState.failed;
        result.errorCode = OperationErrorCode.callbackFailure;
        result.error = ex.msg;
    }
    catch (CatalogWriteException ex)
    {
        result.state = OperationState.failed;
        result.errorCode = OperationErrorCode.backendFailure;
        result.error = ex.msg;
        applyCatalogWriteFailure(result, ex);
    }
    catch (Exception ex)
    {
        result.state = OperationState.failed;
        result.errorCode = OperationErrorCode.backendFailure;
        result.error = ex.msg;
    }
    if (result.state == OperationState.completed
        || result.state == OperationState.cancelled)
        result.errorCode = OperationErrorCode.none;
    return result;
}

/** Commit a JSON catalog after an optional pause/cancel checkpoint.
 *
 * In dry-run mode nothing is written and only the cancellation state is
 * reported. Otherwise the caller may be paused before the existing catalog is
 * replaced atomically; when `saveOnCancel` is set, pending data is stored even
 * if cancellation was requested.
 *
 * Params:
 *     catalogPath = Destination JSON catalog path.
 *     catalog = Catalog content to serialize.
 *     control = Callback channel used for progress, pause and cancellation.
 *     operationId = Identifier reported in progress objects.
 *     operation = Kind of operation that produced the catalog.
 *     dryRun = When true, skip writing entirely.
 *     saveOnCancel = When true, write even when cancellation was requested.
 *     prettyJson = When true, serialize with indentation.
 * Returns: `false` when the write was skipped because of pause or cancellation,
 *     `true` when the catalog was written (or when a dry run stayed uncancelled).
 * Throws: `Exception` when the catalog cannot be written; the existing catalog
 *     is left untouched in that case.
 */
private bool commitJsonAtSafePoint(string catalogPath,
    ref NamedBinaryBlobCatalog catalog, OperationControl control, ulong operationId,
    OperationKind operation, bool dryRun, bool saveOnCancel = false,
    bool prettyJson = false)
{
    if (dryRun)
    {
        control.setPauseAvailable(false);
        return !control.cancellationRequested;
    }

    if (!control.cancellationRequested)
        control.setPauseAvailable(true);
    OperationProgress progress;
    progress.operationId = operationId;
    progress.operation = operation;
    progress.state = OperationState.running;
    progress.phase = OperationPhase.jsonWrite;
    progress.message = saveOnCancel && control.cancellationRequested
        ? "Saving collected JSON data before exiting."
        : "Ready to replace JSON catalog.";
    control.report(progress);
    if (!control.cancellationRequested)
    {
        if (!control.pauseAtCheckpoint(progress) && !saveOnCancel)
            return false;
    }
    else if (!saveOnCancel)
        return false;
    if (!saveOnCancel && control.cancellationRequested)
        return false;
    control.setPauseAvailable(false);
    enforce(commitJsonCatalog(catalogPath, catalog, prettyJson),
        "Failed to write JSON catalog without replacing the existing data.");
    return true;
}

/** Send one progress snapshot through the operation control channel.
 *
 * Params:
 *     control = Callback channel; must not be `null`.
 *     operationId = Identifier of the running operation.
 *     operation = Kind of operation being executed.
 *     phase = Current operation phase.
 *     state = Current operation state.
 *     message = Human-readable progress message.
 *     completed = Number of work items completed so far.
 *     totalKnown = Whether `completed` is measured against a known total.
 */
private void reportOperation(OperationControl control, ulong operationId,
    OperationKind operation, OperationPhase phase, OperationState state,
    string message, size_t completed = 0, bool totalKnown = false)
{
    OperationProgress progress;
    progress.operationId = operationId;
    progress.operation = operation;
    progress.state = state;
    progress.phase = phase;
    progress.completed = completed;
    progress.totalKnown = totalKnown;
    progress.message = message;
    control.report(progress);
}

/** Copy recovery and write-attempt details from a failed catalog write.
 *
 * Params:
 *     result = Operation result that receives the details.
 *     failure = Exception raised by the catalog writer.
 */
private void applyCatalogWriteFailure(ref OperationResult result,
    CatalogWriteException failure)
{
    result.recoveryPath = failure.writeResult.writtenPath;
    result.writeAttempts = failure.writeResult.attempts.dup;
    result.failedStagingPath = failure.writeResult.failedStagingPath;
}

/** Build a result for an operation that failed before doing any work.
 *
 * Params:
 *     operationId = Identifier of the failed operation.
 *     operation = Kind of operation that was attempted.
 *     errorCode = Failure category to report.
 *     message = Human-readable failure message.
 * Returns: A result with `state` set to `failed`.
 */
private OperationResult failedOperation(ulong operationId, OperationKind operation,
    OperationErrorCode errorCode, string message)
{
    OperationResult result;
    result.operationId = operationId;
    result.operation = operation;
    result.state = OperationState.failed;
    result.errorCode = errorCode;
    result.error = message;
    return result;
}

/** Acquire the write lease for an operation target.
 *
 * For repository storage the repository root is resolved first so a nested
 * working directory still locks the actual repository.
 *
 * Params:
 *     target = Storage target to lock; its repository root may be updated.
 * Returns: The acquired write lease.
 */
private TargetWriteLease acquireOperationTargetLease(OperationTarget target)
{
    if (target.mode == OperationStorageMode.repository)
    {
        auto repositoryRoot = Repository.findRoot(target.repositoryRoot);
        if (repositoryRoot.length > 0)
            target.repositoryRoot = repositoryRoot;
    }
    return TargetWriteLease.acquire(target);
}

/** Whether any metadata enrichment option is enabled.
 *
 * Params:
 *     options = Metadata options to inspect.
 * Returns: `true` when checksums, file types, media info, archives or torrents
 *     were requested.
 */
private bool requestsMetadata(MetadataScanOptions options)
{
    return options.calculateChecksums || options.detectFileTypes
        || options.extractMediaInfo || options.scanArchives || options.scanTorrents;
}
