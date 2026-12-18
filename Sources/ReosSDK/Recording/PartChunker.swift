import Foundation

// The Reos recorder app's part chunker, minus its journal snapshot: the SDK
// uploads in-process and never resumes a
// recording in another process. Keep the two in step.

/// Turns a growing stream of capture fragments into R2 multipart parts.
///
/// This is the one piece of the uploader that is *hard* rather than fiddly, so it
/// is pure: no files, no network, no clock. The constraint it exists to satisfy:
///
/// > **every non-final part must be exactly 5 MiB.** Only the last part may be
/// > smaller.
///
/// R2 rejects `CompleteMultipartUpload` when a non-trailing part has a different
/// length, and it rejects it *at the end* - so getting this wrong loses a whole
/// recording, minutes after the mistake was made. The web client learned this the
/// expensive way (it dumped a whole backlog as one oversized "final"
/// part and long recordings failed to finalize), and its uploader's
/// `flushAll` is the shape this mirrors.
///
/// Fragments do not divide evenly into 5 MiB, so a part is a *list of slices*
/// across fragment boundaries rather than one file. The invariants, all asserted
/// in `PartChunkerTests`:
///
///  - every part but the last is exactly `partSize`;
///  - the in-order concatenation of every part's slices is byte-identical to the
///    in-order concatenation of the fragments;
///  - part numbers are contiguous from 1.
struct PartChunker: Equatable {
    /// One fragment as it landed on disk. Only the size matters here; the engine
    /// maps `name` back to a file.
    struct Fragment: Hashable, Codable {
        let name: String
        let byteCount: Int
    }

    /// A byte range of one retained fragment.
    struct Slice: Hashable {
        /// Index into `fragments` - the *retained* window, not the whole run.
        let fragmentIndex: Int
        let offset: Int
        let length: Int
    }

    struct Part: Hashable {
        let partNumber: Int
        let slices: [Slice]
        /// True for the trailing part, the only one allowed to be under `partSize`.
        let isFinal: Bool

        var byteCount: Int { slices.reduce(0) { $0 + $1.length } }
    }

    let partSize: Int

    /// Fragments still needed. A fragment is dropped only once every part that
    /// draws on it has been **recorded server-side** - never merely assigned - so
    /// a part that has to be retried can always be rebuilt from the same bytes.
    private(set) var fragments: [Fragment] = []
    /// Bytes in the retained window.
    private(set) var totalBytes = 0
    /// Bytes of the retained window already handed out as parts.
    private(set) var assignedBytes = 0
    /// Bytes of the retained window covered by parts the server has committed.
    private(set) var recordedBytes = 0
    private(set) var nextPartNumber = 1
    /// Set once the trailing part has been handed out. No further part may follow
    /// it: R2 has no way to insert one, and a part after the tail would silently
    /// reorder the recording.
    private(set) var isClosed = false

    init(partSize: Int = RecordingConfig.partSize) {
        self.partSize = max(1, partSize)
    }

    /// Bytes captured but not yet assigned to a part.
    var pendingBytes: Int { totalBytes - assignedBytes }

    // MARK: - Feeding

    mutating func append(_ fragment: Fragment) {
        guard fragment.byteCount > 0 else { return }
        fragments.append(fragment)
        totalBytes += fragment.byteCount
    }

    mutating func append(contentsOf newFragments: [Fragment]) {
        for fragment in newFragments { append(fragment) }
    }

    // MARK: - Draining

    /// The next part, if a whole one is available. Returns `nil` rather than a
    /// short part - a short non-final part is the failure mode this type exists to
    /// prevent.
    mutating func nextFullPart() -> Part? {
        guard !isClosed, pendingBytes >= partSize else { return nil }
        return take(partSize, isFinal: false)
    }

    /// Everything left, as the trailing part. May be any size, including under
    /// `partSize`. Returns `nil` when nothing is pending - a zero-byte part is not
    /// a legal R2 part.
    ///
    /// Callers must drain `nextFullPart()` to exhaustion first. An oversized tail is
    /// tolerated by R2 (only *non-trailing* parts must match in length) but it is
    /// still a caller bug, so it trips an assertion in debug rather than being
    /// quietly shipped.
    mutating func finalPart() -> Part? {
        guard !isClosed else { return nil }
        let remaining = pendingBytes
        guard remaining > 0 else {
            // Nothing left to send, but the stream is over - close so a late
            // fragment cannot open a part after the tail.
            isClosed = true
            return nil
        }
        assert(remaining < partSize, "finalPart with a whole part still pending - drain nextFullPart first")
        let part = take(remaining, isFinal: true)
        isClosed = true
        return part
    }

    /// The pending bytes (captured, not yet in a part) as slices, without
    /// assigning them: what a tail checkpoint uploads. (SDK addition; the
    /// mobile chunker has no checkpoints.)
    func pendingSlices() -> [Slice] {
        slices(from: assignedBytes, count: pendingBytes).slices
    }

    private mutating func take(_ byteCount: Int, isFinal: Bool) -> Part {
        let (slices, cursor) = self.slices(from: assignedBytes, count: byteCount)
        assignedBytes = cursor
        let part = Part(partNumber: nextPartNumber, slices: slices, isFinal: isFinal)
        nextPartNumber += 1
        return part
    }

    private func slices(from start: Int, count byteCount: Int) -> (slices: [Slice], end: Int) {
        var slices: [Slice] = []
        var cursor = start
        var remaining = byteCount
        var fragmentStart = 0

        for (index, fragment) in fragments.enumerated() {
            let fragmentEnd = fragmentStart + fragment.byteCount
            defer { fragmentStart = fragmentEnd }
            guard remaining > 0 else { break }
            guard cursor < fragmentEnd else { continue }
            let offsetInFragment = max(0, cursor - fragmentStart)
            let available = fragment.byteCount - offsetInFragment
            let length = min(available, remaining)
            guard length > 0 else { continue }
            slices.append(Slice(fragmentIndex: index, offset: offsetInFragment, length: length))
            cursor += length
            remaining -= length
        }
        return (slices, cursor)
    }

    // MARK: - Commit and reclaim

    /// The server accepted a part. Only now may its fragments be deleted.
    mutating func markRecorded(byteCount: Int) {
        recordedBytes = min(assignedBytes, recordedBytes + max(0, byteCount))
    }

    /// How many leading fragments are wholly covered by recorded parts, and so are
    /// safe to delete from disk.
    func reclaimableFragmentCount() -> Int {
        var covered = 0
        var offset = 0
        for fragment in fragments {
            let end = offset + fragment.byteCount
            guard end <= recordedBytes else { break }
            covered += 1
            offset = end
        }
        return covered
    }

    /// Forget the leading `count` fragments. Every offset shifts down with them, so
    /// the retained window stays self-consistent and `Slice.fragmentIndex` keeps
    /// indexing `fragments` directly.
    mutating func dropLeadingFragments(_ count: Int) {
        guard count > 0 else { return }
        let clamped = min(count, fragments.count)
        let bytes = fragments.prefix(clamped).reduce(0) { $0 + $1.byteCount }
        guard bytes <= recordedBytes else { return }
        fragments.removeFirst(clamped)
        totalBytes -= bytes
        assignedBytes -= bytes
        recordedBytes -= bytes
    }

    /// Trust the server's part sequence over ours.
    ///
    /// `initiate` on a resumed upload returns `nextPartNumber` derived from the
    /// parts that actually landed. If a `record_part` reply was lost we believe a
    /// part committed when it did not, and continuing from our own number would
    /// leave a hole in the sequence - which completes the upload as a truncated,
    /// usually undecodable file. Rewinding re-sends those bytes instead.
    ///
    /// Only ever rewinds. A server number *ahead* of ours would mean parts we never
    /// sent, which cannot happen for a single writer, and honouring it would skip
    /// real bytes.
    mutating func rewind(toPartNumber partNumber: Int) {
        guard partNumber >= 1, partNumber < nextPartNumber, !isClosed else { return }
        let target = (partNumber - 1) * partSize
        guard target >= recordedBytes, target <= assignedBytes else { return }
        assignedBytes = target
        nextPartNumber = partNumber
    }
}
