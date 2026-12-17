/** Support helpers for archive member indexing.
 *
 * Authors: Carsten Schlote, schlote@vahanus.net
 * Copyright: Carsten Schlote, licensed under GPL-3.0-only
 * License: GPL-3.0-only
 */
module dosierskanilo.model.blobarchivesupport;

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


/** Build the cache identity for one archive container.
 *
 * Params:
 *     blob = Blob describing the archive container.
 *     physicalPath = Path to the archive on disk.
 *     displayPath = Preferred stable display path when no digests are known.
 * Returns: A fingerprint-based key when complete digests exist, otherwise a
 *     path-and-size-based key.
 */
package string archiveCacheIdentity(NamedBinaryBlob blob,
	string physicalPath, string displayPath)
{
	import std.conv : to;

	if (blob.checkSums.hasDigests)
		return "fingerprint:" ~ blob.fileSize.to!string ~ ":"
			~ blob.checkSums.md5sum_b64 ~ ":" ~ blob.checkSums.sha1sum_b64
			~ ":" ~ blob.checkSums.xxh64sum_b64;
	return "path:" ~ (displayPath.length > 0 ? displayPath : physicalPath)
		~ "\0" ~ blob.fileSize.to!string ~ "\0" ~ blob.getFirstFileModDate;
}

/** Collapse multi-line archive tool output to its most useful line.
 *
 * Params:
 *     message = Raw tool error text.
 * Returns: The last non-empty trimmed line, or `"archive tool failed"` when no
 *     non-empty line exists.
 */
package string oneLineFailure(string message)
{
	import std.string : splitLines, strip;

	string result = "archive tool failed";
	foreach (line; message.splitLines)
	{
		const trimmed = line.strip;
		if (trimmed.length > 0)
			result = trimmed;
	}
	return result;
}

/** Ask the callback for an archive password and store it.
 *
 * Params:
 *     reason = Why the password is required, passed to the callback.
 *     archivePath = Archive path passed to the callback.
 *     callback = Password callback; must not be `null`.
 *     password = Receives the supplied password on success.
 * Throws: `ArchivePasswordRequiredException` when no callback is available, or
 *     `ArchivePasswordCancelledException` when the callback declines.
 */
package void requestPassword(string reason, string archivePath,
	ArchivePasswordCallback callback, ref string password)
{
	if (callback is null)
		throw new ArchivePasswordRequiredException(
			"Archive password is required for '" ~ archivePath ~ "': " ~ reason);
	string suppliedPassword;
	if (!callback(archivePath, reason, suppliedPassword))
		throw new ArchivePasswordCancelledException(
			"Archive password request was cancelled for '" ~ archivePath ~ "'.");
	password = suppliedPassword;
}
