/** Terminal progress formatting and rendering for the CLI.
 *
 * Authors: Carsten Schlote, schlote@vahanus.net
 * Copyright: Carsten Schlote, licensed under GPL-3.0-only
 * License: GPL-3.0-only
 */
module dosierskanilo_cli.progressoutput;

import std.conv;
import std.exception;
import std.format : format;
import std.process : environment;
import std.range;
import std.datetime;
import core.thread : Thread;
import core.sync.mutex : Mutex;

import dosierskanilo.logging;
import dosierskanilo.operations : OperationControl, OperationPhase,
    OperationProgress, OperationState;

version (Posix)
{
    import core.sys.posix.sys.ioctl : ioctl, TIOCGWINSZ, winsize;
    import core.sys.posix.unistd : isatty, STDOUT_FILENO;
}

/** Shortens a string `s` to exactly `maxLen` characters.
 *
 * The result keeps the start and end intact so file names remain readable in
 * narrow terminal columns.
 *
 * Params:
 *   str = input string.
 *   maxLen = target maximum length.
 * Returns:
 *   A string shortened from the middle if needed.
 */
dstring shortenMiddle(string str, size_t maxLen)
{
    import std.utf : validate;

    enum ellipsis = "..."d;
    enum ellipsisLen = ellipsis.length;

    assertNotThrown(str.validate, str);

    // Convert to dstring to have simple and safe unicode operations.
    dstring dstr = str.to!dstring;

    // Simple cases
    if (dstr.length <= maxLen || maxLen == 0)
        return dstr;
    // If maxLen is too small to reasonably include "...",
    // just return the first maxLen characters.
    if (maxLen <= ellipsisLen)
        return dstr[0 .. maxLen];

    // Remaining characters available for prefix + suffix
    auto remain = maxLen - ellipsisLen;

    // Split between start and end parts
    auto headLen = remain / 2 + (remain % 2); // odd -> one extra in the front
    auto tailLen = remain - headLen;

    auto head = dstr[0 .. headLen];
    auto tail = dstr[$ - tailLen .. $];

    auto result = (head ~ ellipsis ~ tail);

    return result;
}


/** Pad whitespace to the left side of a string.
 *
 * This is used to keep the progress display aligned across varying file names.
 *
 * Params:
 *   s = input string
 *   padlen = target length after left-padding
 * Returns:
 *   padded string, or the original string if it is already longer than `padlen`
 */
dstring padLeft(dstring s, size_t padlen)
{
    size_t slen = s.length;
    if (slen > padlen)
        return s;

    size_t plen = padlen - slen;
    auto pad = " ".cycle.take(plen).array.to!dstring;

    // auto rv = s ~ pad;
    auto rv = pad ~ s;
    return rv;
}


/** Wrapper around a progress callback function pointer. */
struct ProgressCallBack
{
    /// Callback receiving the completed count and total count.
    void function(size_t i, size_t m) fp;
}

/** Create a spinner character plus normalized progress text.
 *
 * The spinner gives a sense of liveliness when the progress ratio is not
 * changing visibly.
 *
 * Params:
 *   i = current value
 *   m = maximum value
 * Returns:
 *   progress string in the form `<spinner> <ratio>`
 */
string makeProgressString(size_t i, size_t m)
{
    import dosierskanilo.logging;
    import std.range;

    static int q = 0;
    char[] p = ['-', '\\', '|', '/', '-', '|', '/', '-'];
    auto result = format("%c %.6f", p[q++], (i.to!float / m.to!float));
    q &= 0x7;
    return result;
}


/** Update progress output for a sub-task callback.
 *
 * This is called from background jobs and renders their progress inline with
 * the main scanner progress line.
 *
 * Params:
 *   i = current value
 *   m = maximum value
 */
void progressCallBack(size_t i, size_t m)
{
    //log(makeProgressString(i, m));
    printProgress(lastIdx, lastTotalFiles, lastFile, makeProgressString(i, m));
}

import std.datetime;

/// Timestamp of the last main progress line, used for throttling.
private __gshared SysTime lastProgress;
/// Most recent completed item count passed to `printProgress`.
private __gshared size_t lastIdx;
/// Most recent total item count passed to `printProgress`.
private __gshared size_t lastTotalFiles;
/// Most recent file path passed to `printProgress`.
private __gshared string lastFile;
/// Timestamp of the last emitted operation progress event.
private __gshared SysTime lastOperationProgress;
/// Text form of the most recently reported operation phase.
private __gshared string lastOperationPhase;
/// True while a compact progress line is open on the terminal.
private __gshared bool operationProgressLineOpen;
/// Start time of the current operation, or `SysTime.init` when unknown.
private __gshared SysTime operationStartedAt;
/// Label shown in the operation header.
private __gshared string operationContextLabel;
/// Optional secondary detail shown in the operation header.
private __gshared string operationContextDetail;
/// True after the operation header has been printed.
private __gshared bool operationHeaderPrinted;
/// Mutex guarding the cross-thread operation heartbeat state.
private __gshared Mutex operationStateMutex;
/// True while the heartbeat thread should keep running.
private __gshared bool operationHeartbeatActive;
/// Generation counter that invalidates earlier heartbeat threads.
private __gshared uint operationHeartbeatGeneration;
/// Most recent operation progress event, kept for heartbeat output.
private __gshared OperationProgress lastOperationEvent;
/// True when `lastOperationEvent` holds a valid event.
private __gshared bool haveLastOperationEvent;
/// Timestamp of the last heartbeat line, used to throttle spinner output.
private __gshared SysTime lastHeartbeatOutput;

/** Operation control used by the heartbeat to surface cancellation. */
private __gshared OperationControl activeOperationControl;

/** Initialize the shared operation-state mutex. */
shared static this()
{
    operationStateMutex = new Mutex;
}


/** Return whether stdout is attached to a terminal.
 *
 * On non-POSIX targets this always returns `false`.
 *
 * Returns: `true` when stdout is an interactive terminal.
 */
private bool stdoutIsTerminal()
{
    version (Posix)
    {
        import core.sys.posix.unistd : isatty;
        return isatty(STDOUT_FILENO) != 0;
    }
    else
        return false;
}

/** Whether stdout accepts ANSI color sequences.
 *
 * Honors `NO_COLOR` and `CLICOLOR_FORCE`; the result is cached for the
 * process lifetime.
 *
 * Returns: `true` when ANSI color output should be emitted.
 */
private bool supportsColor()
{
    static int cached = -1;
    if (cached >= 0)
        return cached != 0;

    bool enabled = stdoutIsTerminal();
    const term = environment.get("TERM", "");
    if (term == "dumb" || !environment.get("NO_COLOR", "").empty)
        enabled = false;
    if (environment.get("CLICOLOR_FORCE", "") == "1")
        enabled = true;
    cached = enabled ? 1 : 0;
    return enabled;
}

/** Return the usable terminal width in columns.
 *
 * Uses `$COLUMNS` when it holds a value of at least 40, then the POSIX window
 * size, and otherwise a conservative default.
 *
 * Returns: Positive column count suitable for bounding progress lines.
 */
private size_t terminalColumns()
{
    const configured = environment.get("COLUMNS", "");
    if (!configured.empty)
    {
        try
        {
            const columns = configured.to!size_t;
            if (columns >= 40)
                return columns;
        }
        catch (Exception)
        {
        }
    }
    version (Posix)
    {
        winsize size;
        if (ioctl(STDOUT_FILENO, TIOCGWINSZ, &size) == 0 && size.ws_col > 0)
            return cast(size_t) size.ws_col;
    }
    return stdoutIsTerminal() ? 80 : 100;
}

/** Return the human-readable label for an operation phase.
 *
 * Params:
 *   phase = phase to translate.
 * Returns: Short English label used in progress output.
 */
private string operationPhaseLabel(OperationPhase phase)
{
    final switch (phase)
    {
    case OperationPhase.none: return "working";
    case OperationPhase.validating: return "validating";
    case OperationPhase.discovering: return "discovering";
    case OperationPhase.scanning: return "scanning";
    case OperationPhase.reconcilingMissingFiles: return "checking missing files";
    case OperationPhase.checksums: return "checksums";
    case OperationPhase.fileTypes: return "file types";
    case OperationPhase.mediaInfo: return "media info";
    case OperationPhase.archives: return "archives";
    case OperationPhase.torrents: return "torrents";
    case OperationPhase.analysisMissingFiles: return "missing files";
    case OperationPhase.analysisDuplicates: return "duplicates";
    case OperationPhase.analysisCleanup: return "analysis cleanup";
    case OperationPhase.jsonRead: return "reading JSON";
    case OperationPhase.jsonWrite: return "writing JSON";
    }
}

/** Format a byte count using binary units.
 *
 * Params:
 *   bytes = raw byte count.
 * Returns: Value with one decimal place and a unit from `B` through `TiB`.
 */
string formatProgressBytes(ulong bytes)
{
    immutable string[] units = ["B", "KiB", "MiB", "GiB", "TiB"];
    real value = bytes;
    size_t unit;
    while (value >= 1024 && unit + 1 < units.length)
    {
        value /= 1024;
        unit++;
    }
    return format("%.1f %s", value, units[unit]);
}

/** Format a count with thousands separators.
 *
 * Params:
 *   value = Count to format.
 * Returns: Decimal text with `,` between each group of three digits.
 */
string formatProgressCount(ulong value)
{
    const text = value.to!string;
    string result;
    foreach (index, character; text)
    {
        if (index > 0 && (text.length - index) % 3 == 0)
            result ~= ',';
        result ~= character;
    }
    return result;
}



/** Format an operation duration for the final shell line.
 *
 * Sub-second durations use milliseconds, short durations keep one decimal
 * place, and longer durations use the compact minute/hour form.
 *
 * Params:
 *     elapsed = Measured operation duration.
 * Returns: A compact duration string such as `123ms`, `1.5s`, or `1m05s`.
 */
string formatOperationDuration(Duration elapsed)
{
    const long milliseconds = elapsed.total!"msecs";
    if (milliseconds < 0)
        return "0ms";
    if (milliseconds < 1000)
        return format("%dms", milliseconds);
    if (milliseconds < 60_000)
        return format("%.1fs", milliseconds / 1000.0);
    return formatElapsed(elapsed);
}

/** Format an elapsed duration compactly.
 *
 * Params:
 *   elapsed = duration to format.
 * Returns: `Ns`, `NmSSs`, or `NhMMm`, depending on magnitude.
 */
private string formatElapsed(Duration elapsed)
{
    const seconds = elapsed.total!"seconds";
    if (seconds < 60)
        return format("%ds", seconds);
    if (seconds < 3600)
        return format("%dm%02ds", seconds / 60, seconds % 60);
    return format("%dh%02dm", seconds / 3600, seconds % 3600 / 60);
}

/** Format a wall-clock time as a log-line prefix.
 *
 * Params:
 *   now = time to format.
 * Returns: `[HH:MM:SS] ` including the trailing space.
 */
private string formatTimestamp(SysTime now)
{
    return format("[%02d:%02d:%02d] ", now.hour, now.minute, now.second);
}

/** Prepare operation output without writing anything yet.
 *
 * The header is printed lazily on the first progress event, so failed
 * operations that never acquire their target do not pollute stdout.
 *
 * Params:
 *   label = Primary operation label shown in the header.
 *   detail = Optional secondary context shown in the header.
 *   control = Active operation control, used to surface cancellation even
 *       when the operation emits no further progress events.
 */
void prepareOperationOutput(string label, string detail = "",
    OperationControl control = null)
{
    uint generation;
    synchronized (operationStateMutex)
    {
        operationContextLabel = label;
        operationContextDetail = detail;
        activeOperationControl = control;
        operationHeaderPrinted = false;
        operationStartedAt = Clock.currTime;
        lastOperationProgress = SysTime.init;
        lastOperationPhase = "";
        operationProgressLineOpen = false;
        operationHeartbeatGeneration++;
        operationHeartbeatActive = true;
        haveLastOperationEvent = false;
        lastHeartbeatOutput = SysTime.init;
        generation = operationHeartbeatGeneration;
    }
    startOperationHeartbeat(generation);
}

/** Whether an operation currently owns the progress output.
 *
 * Returns: `true` while the heartbeat and progress line belong to an active
 *     operation.
 */
bool operationOutputActive()
{
    synchronized (operationStateMutex)
        return operationHeartbeatActive;
}

/** Start the daemon thread that emits periodic heartbeat output.
 *
 * The thread exits once the generation counter or the active flag shows that
 * its operation has been superseded.
 *
 * Params:
 *   generation = heartbeat generation identifying the current operation.
 */
private void startOperationHeartbeat(uint generation)
{
    auto thread = new Thread({
        while (true)
        {
            Thread.sleep(dur!"msecs"(200));
            bool active;
            synchronized (operationStateMutex)
                active = operationHeartbeatActive
                    && operationHeartbeatGeneration == generation;
            if (!active)
                return;
            printOperationHeartbeat(generation);
        }
    });
    thread.isDaemon = true;
    thread.start();
}

/** Emit a heartbeat when no progress callback arrived for several seconds.
 *
 * Params:
 *   generation = Heartbeat generation that must still be current.
 */
private void printOperationHeartbeat(uint generation)
{
    import dosierskanilo.logging : logF, logFLine;

    OperationProgress event;
    bool haveEvent;
    SysTime lastEventTime;
    SysTime startedAt;
    OperationControl control;
    synchronized (operationStateMutex)
    {
        if (!operationHeartbeatActive
            || operationHeartbeatGeneration != generation)
            return;
        event = lastOperationEvent;
        haveEvent = haveLastOperationEvent;
        lastEventTime = lastOperationProgress;
        startedAt = operationStartedAt;
        control = activeOperationControl;
    }
    ensureOperationHeader();

    const auto now = Clock.currTime;
    const bool tty = stdoutIsTerminal();
    const bool verbose = isVerboseOutputs();
    const bool cancelling = control !is null && control.cancellationRequested;
    const auto quietThreshold = tty ? dur!"msecs"(500) : dur!"seconds"(3);
    if (!cancelling && lastEventTime != SysTime.init
        && now - lastEventTime < quietThreshold)
        return;
    if (cancelling)
    {
        event.state = OperationState.cancelling;
        event.message = "Cancellation requested; waiting for current work to stop.";
    }

    const auto outputInterval = tty && !verbose
        ? dur!"msecs"(200) : dur!"seconds"(2);
    synchronized (operationStateMutex)
    {
        if (lastHeartbeatOutput != SysTime.init
            && now - lastHeartbeatOutput < outputInterval)
            return;
        lastHeartbeatOutput = now;
    }

    const auto elapsed = startedAt == SysTime.init
        ? Duration.zero : now - startedAt;
    string line;
    if (!haveEvent)
    {
        line = format("%swaiting for first progress update  %s",
            cancelling ? "cancelling  " : "", formatElapsed(elapsed));
    }
    else
    {
        const auto columns = terminalColumns();
        line = formatOperationProgressLine(event, columns > 3 ? columns - 3 : columns,
            tty && supportsColor(), elapsed, true);
        if (lastEventTime != SysTime.init
            && now - lastEventTime > dur!"seconds"(5))
            line = "waiting  " ~ line;
    }
    if (tty && !verbose)
    {
        line = format("%c  %s", heartbeatSpinner(now, startedAt), line);
        logF("\r\x1b[K%s", line);
        synchronized (operationStateMutex)
            operationProgressLineOpen = true;
    }
    else
        logFLine("%s%s", formatTimestamp(now), line);
}

/** Return one spinner frame for a stalled operation heartbeat.
 *
 * Params:
 *     now = Current wall-clock time.
 *     startedAt = Operation start time, or `SysTime.init` when unknown.
 * Returns: One of `-`, `\`, `|`, or `/`.
 */
private char heartbeatSpinner(SysTime now, SysTime startedAt) @safe
{
    enum frames = "-\\|/";
    const auto elapsed = startedAt == SysTime.init
        ? Duration.zero : now - startedAt;
    const auto frame = cast(size_t)(elapsed.total!"msecs" / 200)
        % frames.length;
    return frames[frame];
}

@("heartbeat spinner cycles through its frames")
unittest
{
    const auto start = Clock.currTime;
    assert(heartbeatSpinner(start, start) == '-');
    assert(heartbeatSpinner(start + dur!"msecs"(200), start) == '\\');
    assert(heartbeatSpinner(start + dur!"msecs"(400), start) == '|');
    assert(heartbeatSpinner(start + dur!"msecs"(600), start) == '/');
}

/** Print the operation header at most once for the current operation.
 *
 * The first caller prints `operationContextLabel` and
 * `operationContextDetail`; later callers do nothing.
 */
private void ensureOperationHeader()
{
    synchronized (operationStateMutex)
    {
        if (operationHeaderPrinted)
            return;
        operationHeaderPrinted = true;
    }
    printOperationStart(operationContextLabel, operationContextDetail);
}

/** Print the one-line operation header.
 *
 * The header names the operation and its target once. Progress lines that
 * follow intentionally do not repeat that context.
 *
 * Params:
 *   label = Primary operation label.
 *   detail = Optional secondary context appended to the label.
 */
void printOperationStart(string label, string detail = "")
{
    import dosierskanilo.logging : logFLine;

    if (operationStartedAt == SysTime.init)
        operationStartedAt = Clock.currTime;
    lastOperationProgress = SysTime.init;
    lastOperationPhase = "";
    operationProgressLineOpen = false;

    if (supportsColor())
    {
        auto line = "\x1b[1m" ~ label ~ "\x1b[0m";
        if (!detail.empty)
            line ~= "  \x1b[2m" ~ detail ~ "\x1b[0m";
        logFLine("%s", line);
    }
    else
    {
        auto line = label;
        if (!detail.empty)
            line ~= "  " ~ detail;
        logFLine("%s", line);
    }
}

/** Format one compact, width-bounded progress line.
 *
 * The operation label is intentionally absent: it was already printed by
 * `printOperationStart`. The remaining fields are phase, counts, elapsed time,
 * optional rate/subtask details, and the current path.
 *
 * Params:
 *   event = Operation progress event to render.
 *   columns = Maximum line width; zero selects 80 columns.
 *   colorize = Whether to wrap fields in ANSI color sequences.
 *   elapsed = Elapsed operation time, or zero to omit timing.
 *   detailed = Whether to include the completion rate in detailed mode.
 * Returns: A progress line no longer than `columns` characters.
 */
string formatOperationProgressLine(OperationProgress event, size_t columns,
    bool colorize = false, Duration elapsed = Duration.zero,
    bool detailed = false)
{
    if (columns == 0)
        columns = 80;

    auto phase = operationPhaseLabel(event.phase);
    if (columns < 60 && phase.length > 14)
        phase = shortenMiddle(phase, 14).to!string;

    string progress;
    if (event.totalKnown && event.total > 0)
    {
        const boundedCompleted = event.completed < event.total
            ? event.completed : event.total;
        const percent = cast(size_t)(cast(real) boundedCompleted * 100
            / event.total);
        if (columns >= 72)
        {
            const barWidth = columns >= 110 ? 16 : 10;
            const filled = percent * barWidth / 100;
            string bar = "[";
            foreach (index; 0 .. barWidth)
                bar ~= index < filled ? '=' : ' ';
            bar ~= "]";
            progress = format("%s %3d%% %s/%s", bar, percent,
                formatProgressCount(boundedCompleted),
                formatProgressCount(event.total));
        }
        else
            progress = format("%s/%s %3d%%",
                formatProgressCount(boundedCompleted),
                formatProgressCount(event.total), percent);
    }
    else if (event.completed > 0)
        progress = format("%s items", formatProgressCount(event.completed));

    if (event.subtaskTotalKnown && columns >= 72)
    {
        const subtask = event.subtaskUnit == "bytes"
            ? format("%s/%s", formatProgressBytes(event.subtaskCompleted),
                formatProgressBytes(event.subtaskTotal))
            : format("%s/%s %s",
                formatProgressCount(event.subtaskCompleted),
                formatProgressCount(event.subtaskTotal), event.subtaskUnit);
        progress ~= "  " ~ subtask;
    }

    string timing;
    if (elapsed > Duration.zero)
    {
        timing = formatElapsed(elapsed);
        if (detailed && elapsed.total!"seconds" > 0 && event.completed > 0)
        {
            const real rate = event.completed
                / cast(real) elapsed.total!"seconds";
            timing ~= rate >= 10.0
                ? format("  %s/s", formatProgressCount(cast(ulong) rate))
                : format("  %.1f/s", rate);
        }
    }

    string prefix = progress.empty ? phase : phase ~ "  " ~ progress;
    if (event.state == OperationState.cancelling)
        prefix = "cancelling  " ~ prefix;
    else if (event.state == OperationState.paused)
        prefix = "paused  " ~ prefix;
    if (!timing.empty)
        prefix ~= "  " ~ timing;

    const detail = event.path.length > 0 ? event.path : event.message;
    const available = columns > prefix.length + 1
        ? columns - prefix.length - 1 : 0;
    string visibleDetail = detail;
    if (visibleDetail.length > available)
        visibleDetail = available > 0
            ? shortenMiddle(visibleDetail, available).to!string : "";

    const plain = visibleDetail.empty ? prefix : prefix ~ " " ~ visibleDetail;
    if (plain.length > columns)
        return shortenMiddle(plain, columns).to!string;
    if (!colorize)
        return plain;

    auto colored = "\x1b[36m" ~ phase ~ "\x1b[0m";
    if (!progress.empty)
        colored ~= "  \x1b[32m" ~ progress ~ "\x1b[0m";
    if (!timing.empty)
        colored ~= "  \x1b[2m" ~ timing ~ "\x1b[0m";
    if (!visibleDetail.empty)
        colored ~= "  \x1b[2m" ~ visibleDetail ~ "\x1b[0m";
    return colored;
}

/** Render compact shared-operation progress on one throttled terminal line.
 *
 * On a terminal this is a single rewritten line. When stdout is redirected,
 * emit periodic newline records instead so logs remain readable.
 *
 * Params:
 *   label = Ignored operation label; the header already printed it.
 *   event = Operation progress event to render.
 */
void printOperationProgress(string label, OperationProgress event)
{
    import dosierskanilo.logging : logF, logFLine;

    ensureOperationHeader();
    const auto phase = event.phase.to!string;
    const auto now = Clock.currTime;
    const bool tty = stdoutIsTerminal();
    bool phaseChanged;
    SysTime previous;
    SysTime startedAt;
    synchronized (operationStateMutex)
    {
        phaseChanged = phase != lastOperationPhase;
        previous = lastOperationProgress;
        startedAt = operationStartedAt;
    }

    if (!phaseChanged && previous != SysTime.init)
    {
        const auto interval = tty ? dur!"msecs"(100) : dur!"seconds"(5);
        if (now - previous < interval)
            return;
    }

    const auto elapsed = startedAt == SysTime.init
        ? Duration.zero : now - startedAt;
    auto line = formatOperationProgressLine(event, terminalColumns(),
        tty && supportsColor(), elapsed, false);
    if (tty)
        logF("\r\x1b[K%s", line);
    else
        logFLine("%s%s", formatTimestamp(now), line);

    synchronized (operationStateMutex)
    {
        operationProgressLineOpen = tty;
        lastOperationPhase = phase;
        lastOperationProgress = now;
        lastOperationEvent = event;
        haveLastOperationEvent = true;
    }
}

/** Print verbose operation progress as throttled newline records.
 *
 * Verbose mode keeps a scrollable history instead of rewriting one line. It
 * adds rate information and is printed at most once per second, on phase
 * changes, and whenever the caller explicitly reports an event.
 *
 * Params:
 *   label = Ignored operation label; the header already printed it.
 *   event = Operation progress event to render.
 *   lastProgress = Timestamp of the previous verbose line; updated on output.
 *   haveProgress = Whether `lastProgress` holds a previous timestamp.
 */
void printVerboseOperationProgress(string label, OperationProgress event,
    ref SysTime lastProgress, ref bool haveProgress)
{
    import dosierskanilo.logging : logF, logFLine;

    ensureOperationHeader();
    const auto phase = event.phase.to!string;
    const auto now = Clock.currTime;
    bool phaseChanged;
    bool lineOpen;
    SysTime startedAt;
    synchronized (operationStateMutex)
    {
        phaseChanged = phase != lastOperationPhase;
        lineOpen = operationProgressLineOpen;
        startedAt = operationStartedAt;
    }
    if (haveProgress && !phaseChanged
        && now - lastProgress <= dur!"seconds"(1))
        return;

    if (lineOpen)
    {
        logF("\r\x1b[K");
        synchronized (operationStateMutex)
            operationProgressLineOpen = false;
    }

    const auto elapsed = startedAt == SysTime.init
        ? Duration.zero : now - startedAt;
    auto line = formatOperationProgressLine(event, terminalColumns(),
        supportsColor(), elapsed, true);
    logFLine("%s%s", formatTimestamp(now), line);
    lastProgress = now;
    haveProgress = true;
    synchronized (operationStateMutex)
    {
        lastOperationPhase = phase;
        lastOperationProgress = now;
        lastOperationEvent = event;
        haveLastOperationEvent = true;
    }
}

/** Clear the compact progress line before printing an operation summary. */
void clearOperationProgress()
{
    import dosierskanilo.logging : logF;

    bool lineOpen;
    synchronized (operationStateMutex)
    {
        lineOpen = operationProgressLineOpen;
        operationProgressLineOpen = false;
        lastOperationPhase = "";
        lastHeartbeatOutput = SysTime.init;
        activeOperationControl = null;
        operationHeartbeatActive = false;
    }
    if (lineOpen)
        logF("\r\x1b[K");
}



/** Print scan progress on a single console line.
 *
 * This is the terminal renderer used by both the scanner and nested work
 * units.
 *
 * Params:
 *   idx = current position
 *   totalfiles = max position
 *   file = file we operate on or null
 *   subJob = optional subjob description
 */
void printProgress(size_t idx, size_t totalfiles, string file, string subJob = null)
{
    import dosierskanilo.logging : logF, logFLine;

    lastIdx = idx;
    lastTotalFiles = totalfiles;
    lastFile = file;

    const auto now = Clock.currTime;
    const bool tty = stdoutIsTerminal();
    if (lastProgress != SysTime.init)
    {
        const auto interval = tty ? dur!"seconds"(1) : dur!"seconds"(5);
        if (idx != 0 && now - lastProgress < interval)
            return;
    }

    const auto columns = terminalColumns();
    auto line = format("%s/%s", formatProgressCount(idx),
        formatProgressCount(totalfiles));
    if (!subJob.empty)
        line ~= "  " ~ subJob;
    if (!file.empty)
    {
        const available = columns > line.length + 1
            ? columns - line.length - 1 : 0;
        if (available > 0)
        {
            auto visible = file;
            if (visible.length > available)
                visible = shortenMiddle(visible, available).to!string;
            line ~= " " ~ visible;
        }
    }
    if (tty)
        logF("\r\x1b[K%s", line);
    else
        logFLine("%s%s", formatTimestamp(now), line);
    lastProgress = now;
}


