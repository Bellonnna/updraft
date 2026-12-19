import XCTest
import RingBuffer

final class RingTests: XCTestCase {
    func testPCMOverrunSuffixAndWipe() {
        let ring = PCMRing(seconds: 4.0 / 16_000)
        [Int16.min, 0, 1].withUnsafeBufferPointer(ring.write)
        [Int16(-1), .max].withUnsafeBufferPointer(ring.write)
        XCTAssertEqual(ring.snapshot(), Data([0,0, 1,0, 255,255, 255,127]))
        XCTAssertEqual(ring.snapshot(lastSeconds: 1.0 / 16_000), Data([255,127]))
        [Int16(2), 3, 4, 5, 6].withUnsafeBufferPointer(ring.write)
        XCTAssertEqual(ring.snapshot(), Data([3,0, 4,0, 5,0, 6,0]))
        ring.wipe()
        XCTAssertTrue(ring.snapshot().isEmpty)
        [Int16(7)].withUnsafeBufferPointer(ring.write)
        XCTAssertEqual(ring.snapshot(), Data([7,0]))
    }

    func testSnapshotsNeverSpliceAcrossWraps() {
        let ring = PCMRing(seconds: 0.02)
        DispatchQueue.concurrentPerform(iterations: 2) { i in
            if i == 0 {
                for block in 0..<500 {
                    let samples = (0..<160).map { Int16(truncatingIfNeeded: block * 160 + $0) }
                    samples.withUnsafeBufferPointer(ring.write)
                }
            } else {
                for _ in 0..<500 {
                    ring.snapshot().withUnsafeBytes { bytes in
                        let samples = bytes.bindMemory(to: Int16.self)
                        for (a, b) in zip(samples, samples.dropFirst()) where b != a &+ 1 {
                            XCTFail("Torn sample sequence")
                            break
                        }
                    }
                }
            }
        }
        XCTAssertEqual(ring.snapshot().count, 640)
    }

    func testWindowAndChangeThreshold() {
        let ring = FrameRing<Int>(seconds: 2, threshold: 0.1)
        let start = Date()
        func add(_ i: Int, _ shade: UInt8) -> Bool {
            ring.append(i, at: start.addingTimeInterval(Double(i)), gray: Array(repeating: shade, count: 1024))
        }
        XCTAssertTrue(add(0, 0))
        XCTAssertFalse(add(1, 20))
        XCTAssertTrue(add(2, 30))
        XCTAssertFalse(add(3, 31))
        XCTAssertEqual(ring.snapshot(at: start.addingTimeInterval(3)), [1, 2, 3])
        XCTAssertEqual(ring.context(at: start.addingTimeInterval(3)), [3, 2, 0])
        for i in 4...14 { XCTAssertTrue(add(i, i.isMultiple(of: 2) ? 255 : 0)) }
        XCTAssertEqual(ring.keyframes(), Array(7...14))
        XCTAssertEqual(ring.context(at: start.addingTimeInterval(14)), Array((7...14).reversed()))
        ring.wipe()
        XCTAssertTrue(ring.context().isEmpty)
        XCTAssertTrue(ring.keyframes().isEmpty)
    }

    func testTimelineExpiresEvenWithoutFurtherInput() {
        let ring = TimelineRing<Int>()
        let now = Date()
        for i in 0...2 { ring.append(i, at: now.addingTimeInterval(Double(i))) }
        XCTAssertEqual(ring.snapshot(at: now.addingTimeInterval(61)), [1,2])
        XCTAssertTrue(ring.snapshot(at: now.addingTimeInterval(63)).isEmpty)
        ring.append(3, at: now)
        ring.wipe()
        XCTAssertTrue(ring.snapshot().isEmpty)
    }
}
