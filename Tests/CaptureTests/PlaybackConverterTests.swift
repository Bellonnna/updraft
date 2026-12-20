import AVFAudio
import Foundation
import XCTest
@testable import Capture

final class PlaybackConverterTests: XCTestCase {
    private func pcm(_ value: Int16, frames: Int) -> Data {
        [Int16](repeating: value.littleEndian, count: frames).withUnsafeBytes { Data($0) }
    }

    func testUnalignedLittleEndianSamples() {
        let data = Data([0x42, 0, 0x80, 0, 0, 0, 0x40, 0xff, 0x7f]).dropFirst()
        var samples = [Float]()
        PlaybackConverter().convert(data, sampleRate: 48_000) { buffer in
            XCTAssertEqual(buffer.format.channelCount, 1)
            XCTAssertEqual(buffer.format.commonFormat, .pcmFormatFloat32)
            XCTAssertFalse(buffer.format.isInterleaved)
            samples += UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength))
            return true
        }
        XCTAssertEqual(samples.count, 4)
        let expectedSamples: [Float] = [-1, 0, 0.5, 32767.0 / 32768.0]
        for (actual, expected) in zip(samples, expectedSamples) {
            XCTAssertEqual(actual, expected, accuracy: 0.0001)
        }
    }

    func testRateChangesPreserveDurationAndOrder() {
        let converter = PlaybackConverter()
        var samples = [Float]()
        let rates = [16_000, 24_000, 44_100, 48_000]
        for (i, rate) in rates.enumerated() {
            let bytes = pcm(Int16((i + 1) * 4096), frames: rate / 5)
            converter.convert(bytes, sampleRate: rate) { buffer in
                XCTAssertEqual(buffer.format.sampleRate, 48_000)
                XCTAssertTrue((1...960).contains(buffer.frameLength))
                samples += UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength))
                return true
            }
        }
        XCTAssertEqual(samples.count, 4 * 9600, accuracy: 64)
        for i in rates.indices {
            let middle = i * 9600 + 4800
            guard samples.indices.contains(middle) else { return XCTFail("Missing converted audio") }
            XCTAssertEqual(samples[middle], Float(i + 1) / 8, accuracy: 0.01)
        }
    }

    func testFractionalSampleCountsDoNotDriftAcrossPackets() {
        let converter = PlaybackConverter()
        let bytes = pcm(1024, frames: 300)
        var frames = 0
        for _ in 0..<147 {
            converter.convert(bytes, sampleRate: 44_100) {
                frames += Int($0.frameLength)
                return true
            }
        }
        XCTAssertEqual(frames, 48_000, accuracy: 32)
    }

    func testInvalidInputIgnoredAndLongPayloadInterruptible() {
        let converter = PlaybackConverter()
        for (data, rate) in [(Data(), 16_000), (Data([0]), 16_000), (Data([0, 1]), 0),
                             (Data([0, 1]), Int.max)] {
            converter.convert(data, sampleRate: rate) { _ in XCTFail("Unexpected audio"); return false }
        }
        var count = 0
        converter.convert(pcm(8192, frames: 96_000), sampleRate: 24_000) {
            count += 1
            XCTAssertLessThanOrEqual($0.frameLength, 960)
            return false
        }
        XCTAssertEqual(count, 1)
    }
}
