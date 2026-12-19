import CoreMedia
import XCTest
@testable import Capture

final class H264EncoderTests: XCTestCase {
    private let parameters = [Data([0x67, 0x42]), Data([0x68, 0xc8])]
    private let time = CMTime(value: 3, timescale: 5)

    func testSyncSampleIncludesParameterSetsAndEveryNAL() throws {
        let avcc = Data([0, 0, 0, 2, 6, 7, 0, 0, 0, 3, 0x65, 8, 9])
        let packet = try H264Packet(avcc: avcc, lengthBytes: 4, parameterSets: parameters,
                                    timestamp: time, isKeyFrame: true)
        XCTAssertEqual(packet.annexB, Data([0, 0, 0, 1, 0x67, 0x42, 0, 0, 0, 1, 0x68, 0xc8,
                                           0, 0, 0, 1, 6, 7, 0, 0, 0, 1, 0x65, 8, 9]))
        XCTAssertTrue(packet.isKeyFrame)
        XCTAssertEqual(packet.timestamp, time)
    }

    func testDeltaSampleRespectsLengthPrefixAndSliceOffset() throws {
        for width in [1, 2, 4] {
            let input = Data([0xff] + Array(repeating: UInt8(0), count: width - 1) + [2, 0x41, 8])
            let packet = try H264Packet(avcc: input.dropFirst(), lengthBytes: width, parameterSets: parameters,
                                        timestamp: time, isKeyFrame: false)
            XCTAssertEqual(packet.annexB, Data([0, 0, 0, 1, 0x41, 8]))
        }
    }

    func testRejectMalformedLengthsAndMissingPPS() {
        for avcc in [Data(), Data([0]), Data([0, 0]), Data([0xff, 0xff, 1]), Data([0, 1, 5, 0])] {
            XCTAssertThrowsError(try H264Packet(avcc: avcc, lengthBytes: 2, parameterSets: [],
                                                timestamp: time, isKeyFrame: false))
        }
        XCTAssertThrowsError(try H264Packet(avcc: Data([1, 0x65]), lengthBytes: 1,
                                            parameterSets: [parameters[0]], timestamp: time, isKeyFrame: true))
    }

    func testInvalidSettingsRejectedBeforeSessionCreation() {
        XCTAssertThrowsError(try H264Encoder(width: 1280, height: 0))
        XCTAssertThrowsError(try H264Encoder(width: 1280, height: 720, fps: 0))
    }
}
