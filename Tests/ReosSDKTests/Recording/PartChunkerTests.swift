import XCTest

@testable import ReosSDK

/// The part-chunking maths, property-style. Ported from the mobile recorder's
/// `PartChunkerTests` (the chunker is the same code); keep the two in step.
///
/// This is the piece of the uploader where a mistake is both silent and total: R2
/// only checks part lengths at `CompleteMultipartUpload`, so a single non-final
/// part of the wrong size fails the whole recording *minutes* after the mistake was
/// made, and a slicing error that keeps the sizes right but loses or duplicates
/// bytes produces a file that uploads cleanly and plays back corrupt. The web
/// client shipped exactly that bug once (the tail was flushed as one
/// oversized part and long recordings stopped finalizing).
///
/// So the three invariants are asserted over hundreds of randomised fragment-size
/// sequences rather than over a handful of chosen ones:
///
///  1. every part except the last is exactly `partSize`;
///  2. the concatenation of every part's slices equals the fragment stream, byte
///     for byte and in order;
///  3. part numbers are contiguous from 1.
final class PartChunkerTests: XCTestCase {
    /// A deterministic generator, so a failure is reproducible from the seed printed
    /// in the assertion rather than being "that flaky chunker test".
    private struct Random {
        private var state: UInt64

        init(seed: UInt64) { state = seed == 0 ? 0x9E37_79B9_7F4A_7C15 : seed }

        mutating func next(upTo limit: Int) -> Int {
            // xorshift64*, which is plenty for choosing fragment sizes and, unlike
            // SystemRandomNumberGenerator, reproduces.
            state ^= state >> 12
            state ^= state << 25
            state ^= state >> 27
            let value = state &* 0x2545_F491_4F6C_DD1D
            return limit <= 0 ? 0 : Int(value % UInt64(limit))
        }
    }

    // MARK: - Properties

    func testEveryNonFinalPartIsExactlyPartSizeAcrossRandomFragmentStreams() {
        for seed in UInt64(1) ... 200 {
            var random = Random(seed: seed)
            // Deliberately small parts and fragments: a 5 MiB part against 2 MB
            // fragments exercises far fewer boundary shapes per test than a 1 KiB part
            // against 1-3 KiB fragments does, and the arithmetic is identical.
            let partSize = 1024
            var chunker = PartChunker(partSize: partSize)
            var sizes: [Int] = []
            var parts: [PartChunker.Part] = []

            let fragmentCount = 1 + random.next(upTo: 30)
            for index in 0 ..< fragmentCount {
                let size = 1 + random.next(upTo: 3 * partSize)
                sizes.append(size)
                chunker.append(PartChunker.Fragment(name: String(format: "%06d", index), byteCount: size))
                // Drain as the writer would: whenever a whole part is available.
                while let part = chunker.nextFullPart() {
                    parts.append(part)
                    chunker.markRecorded(byteCount: part.byteCount)
                }
            }
            if let tail = chunker.finalPart() { parts.append(tail) }

            let total = sizes.reduce(0, +)
            XCTAssertFalse(parts.isEmpty, "seed \(seed): a non-empty stream must produce at least one part")
            for part in parts.dropLast() {
                XCTAssertEqual(part.byteCount, partSize, "seed \(seed): part \(part.partNumber) is not exactly one part long")
                XCTAssertFalse(part.isFinal, "seed \(seed): part \(part.partNumber) must not be flagged final")
            }
            if let last = parts.last {
                XCTAssertTrue(last.isFinal, "seed \(seed): the trailing part must be flagged final")
                XCTAssertGreaterThan(last.byteCount, 0, "seed \(seed): a zero-byte part is not a legal R2 part")
                XCTAssertLessThanOrEqual(last.byteCount, partSize, "seed \(seed): the tail must not exceed a whole part")
            }
            XCTAssertEqual(parts.map(\.byteCount).reduce(0, +), total, "seed \(seed): parts must account for every byte")
            XCTAssertEqual(parts.map(\.partNumber), Array(1 ... parts.count), "seed \(seed): part numbers must run 1…n")
        }
    }

    func testSlicesReconstructTheStreamByteForByte() {
        for seed in UInt64(500) ... 560 {
            var random = Random(seed: seed)
            let partSize = 97
            var chunker = PartChunker(partSize: partSize)
            // Model the stream as a byte value per fragment so a misplaced or repeated
            // slice is visible in the reconstruction rather than only in a total.
            var fragments: [[UInt8]] = []
            var parts: [PartChunker.Part] = []

            for index in 0 ..< (1 + random.next(upTo: 20)) {
                let size = 1 + random.next(upTo: 200)
                let bytes = (0 ..< size).map { UInt8(truncatingIfNeeded: index * 31 + $0) }
                fragments.append(bytes)
                chunker.append(PartChunker.Fragment(name: "f\(index)", byteCount: size))
                while let part = chunker.nextFullPart() {
                    parts.append(part)
                    chunker.markRecorded(byteCount: part.byteCount)
                }
            }
            if let tail = chunker.finalPart() { parts.append(tail) }

            var rebuilt: [UInt8] = []
            for part in parts {
                for slice in part.slices {
                    // Fragments are never reclaimed in this test, so indices still line up
                    // with the array above - which is exactly the guarantee the engine
                    // relies on when it maps a slice back to a file.
                    let fragment = fragments[slice.fragmentIndex]
                    rebuilt.append(contentsOf: fragment[slice.offset ..< (slice.offset + slice.length)])
                }
            }
            XCTAssertEqual(rebuilt, fragments.flatMap { $0 }, "seed \(seed): the parts do not reconstruct the stream")
        }
    }

    // MARK: - Specific shapes

    func testAFragmentLargerThanAPartIsSplitAcrossParts() {
        var chunker = PartChunker(partSize: 100)
        chunker.append(PartChunker.Fragment(name: "big", byteCount: 250))
        let first = chunker.nextFullPart()
        let second = chunker.nextFullPart()
        XCTAssertEqual(first?.byteCount, 100)
        XCTAssertEqual(second?.byteCount, 100)
        XCTAssertEqual(second?.slices.first?.offset, 100, "the second part must continue where the first stopped")
        XCTAssertNil(chunker.nextFullPart(), "50 bytes is not a whole part")
        XCTAssertEqual(chunker.finalPart()?.byteCount, 50)
    }

    func testAPartSpansFragmentBoundaries() {
        var chunker = PartChunker(partSize: 100)
        for index in 0 ..< 4 {
            chunker.append(PartChunker.Fragment(name: "f\(index)", byteCount: 30))
        }
        let part = chunker.nextFullPart()
        XCTAssertEqual(part?.slices.count, 4, "100 bytes of 30-byte fragments needs four slices")
        XCTAssertEqual(part?.slices.last?.length, 10, "the last slice takes only what is needed")
        XCTAssertEqual(chunker.pendingBytes, 20)
    }

    func testNoWholePartMeansNoPart() {
        var chunker = PartChunker(partSize: 1000)
        chunker.append(PartChunker.Fragment(name: "f", byteCount: 999))
        XCTAssertNil(chunker.nextFullPart(), "a short part is the one thing R2 refuses")
    }

    func testAnEmptyStreamProducesNoTail() {
        var chunker = PartChunker(partSize: 1000)
        XCTAssertNil(chunker.finalPart(), "a zero-byte part is not a legal R2 part")
        XCTAssertTrue(chunker.isClosed)
    }

    func testNothingIsAssignedAfterTheTail() {
        var chunker = PartChunker(partSize: 100)
        chunker.append(PartChunker.Fragment(name: "f", byteCount: 50))
        XCTAssertNotNil(chunker.finalPart())
        // A fragment that lands after the stream closed cannot be sent: R2 has no way
        // to insert a part, and appending past the tail would silently reorder the
        // recording.
        chunker.append(PartChunker.Fragment(name: "late", byteCount: 500))
        XCTAssertNil(chunker.nextFullPart())
        XCTAssertNil(chunker.finalPart())
    }

    // MARK: - Reclaiming

    func testFragmentsAreOnlyReclaimedOnceTheirPartsAreRecorded() {
        var chunker = PartChunker(partSize: 100)
        chunker.append(PartChunker.Fragment(name: "a", byteCount: 60))
        chunker.append(PartChunker.Fragment(name: "b", byteCount: 60))
        guard let part = chunker.nextFullPart() else { return XCTFail("expected a whole part") }

        // Assigned is not committed. Deleting here would make a retry impossible,
        // because the same bytes could no longer be rebuilt.
        XCTAssertEqual(chunker.reclaimableFragmentCount(), 0)
        chunker.markRecorded(byteCount: part.byteCount)
        XCTAssertEqual(chunker.reclaimableFragmentCount(), 1, "only 'a' is wholly covered by the recorded part")

        chunker.dropLeadingFragments(1)
        XCTAssertEqual(chunker.fragments.map(\.name), ["b"])
        XCTAssertEqual(chunker.pendingBytes, 20, "offsets must shift down with the fragments")
    }

    func testReclaimingKeepsSliceIndicesValid() {
        var chunker = PartChunker(partSize: 100)
        chunker.append(PartChunker.Fragment(name: "a", byteCount: 100))
        guard let first = chunker.nextFullPart() else { return XCTFail("expected a whole part") }
        chunker.markRecorded(byteCount: first.byteCount)
        chunker.dropLeadingFragments(chunker.reclaimableFragmentCount())

        chunker.append(PartChunker.Fragment(name: "b", byteCount: 100))
        guard let second = chunker.nextFullPart() else { return XCTFail("expected a second part") }
        XCTAssertEqual(second.partNumber, 2)
        XCTAssertEqual(second.slices.first?.fragmentIndex, 0, "indices address the retained window, not the whole run")
        XCTAssertEqual(chunker.fragments[0].name, "b")
    }

    // MARK: - Rewind

    func testRewindResendsFromTheServersPartNumber() {
        var chunker = PartChunker(partSize: 100)
        chunker.append(PartChunker.Fragment(name: "a", byteCount: 300))
        let parts = [chunker.nextFullPart(), chunker.nextFullPart(), chunker.nextFullPart()].compactMap { $0 }
        XCTAssertEqual(parts.count, 3)
        // Only part 1 was acknowledged; a lost `record_part` reply left us believing
        // 2 and 3 landed. The server says otherwise, and the server is right.
        chunker.markRecorded(byteCount: 100)

        chunker.rewind(toPartNumber: 2)
        XCTAssertEqual(chunker.nextPartNumber, 2)
        let resent = chunker.nextFullPart()
        XCTAssertEqual(resent?.partNumber, 2)
        XCTAssertEqual(resent?.slices.first?.offset, 100, "the resent part must carry the same bytes it did the first time")
    }

    func testRewindRefusesToGoBehindWhatTheServerAcknowledged() {
        var chunker = PartChunker(partSize: 100)
        chunker.append(PartChunker.Fragment(name: "a", byteCount: 300))
        _ = chunker.nextFullPart()
        _ = chunker.nextFullPart()
        chunker.markRecorded(byteCount: 200)
        // Those bytes are gone from disk - fragments are reclaimed once a part is
        // acknowledged - so pretending we can resend them would produce a hole.
        chunker.rewind(toPartNumber: 1)
        XCTAssertEqual(chunker.nextPartNumber, 3, "a rewind behind the acknowledged watermark must be refused")
    }

    func testRewindNeverSkipsForward() {
        var chunker = PartChunker(partSize: 100)
        chunker.append(PartChunker.Fragment(name: "a", byteCount: 100))
        _ = chunker.nextFullPart()
        chunker.rewind(toPartNumber: 9)
        XCTAssertEqual(chunker.nextPartNumber, 2, "skipping forward would silently drop real bytes")
    }

    // MARK: - The real part size

    func testTheRealPartSizeIsTheOneR2Demands() {
        // The uploader DO adopts this size at `initiate`; getting it wrong only
        // shows up minutes into a recording.
        XCTAssertEqual(RecordingConfig.partSize, 5 * 1024 * 1024)
        var chunker = PartChunker()
        chunker.append(PartChunker.Fragment(name: "a", byteCount: 12 * 1024 * 1024))
        XCTAssertEqual(chunker.nextFullPart()?.byteCount, 5 * 1024 * 1024)
        XCTAssertEqual(chunker.nextFullPart()?.byteCount, 5 * 1024 * 1024)
        XCTAssertNil(chunker.nextFullPart())
        XCTAssertEqual(chunker.finalPart()?.byteCount, 2 * 1024 * 1024)
    }
}
