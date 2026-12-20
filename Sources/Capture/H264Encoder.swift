import Foundation
import Synchronization
import VideoToolbox

public protocol H264Encoding: AnyObject, Sendable {
    var packets: AsyncThrowingStream<H264Packet, Error> { get }
    func encode(_ buffer: CVPixelBuffer, at timestamp: CMTime, forceKeyFrame: Bool) throws
    func finish() throws
}

public enum H264EncoderError: Error, Equatable {
    case invalidConfiguration, invalidFrame, closed, malformedSample, consumerTooSlow
    case videoToolbox(OSStatus)
}

public struct H264Packet: Sendable {
    public let annexB: Data
    public let timestamp: CMTime
    public let isKeyFrame: Bool

    public init(annexB: Data, timestamp: CMTime, isKeyFrame: Bool) {
        self.annexB = annexB
        self.timestamp = timestamp
        self.isKeyFrame = isKeyFrame
    }

    // An AVCC access unit can contain several length-prefixed NALs. Preserve
    // all of them, including SEI, and prefix each sync sample with SPS/PPS.
    init(avcc: Data, lengthBytes: Int, parameterSets: [Data], timestamp: CMTime,
         isKeyFrame: Bool, requireIDR: Bool = false) throws {
        guard [1, 2, 4].contains(lengthBytes), !avcc.isEmpty else {
            throw H264EncoderError.malformedSample
        }
        let startCode: [UInt8] = [0, 0, 0, 1]
        var output = Data(capacity: avcc.count + 64)
        if isKeyFrame {
            let types = parameterSets.compactMap { $0.first.map { $0 & 0x1f } }
            guard types.count == parameterSets.count, types.contains(7), types.contains(8) else {
                throw H264EncoderError.malformedSample
            }
            for parameter in parameterSets {
                output.append(contentsOf: startCode)
                output.append(parameter)
            }
        }
        var offset = avcc.startIndex
        var hasIDR = false
        while offset < avcc.endIndex {
            guard avcc.endIndex - offset >= lengthBytes else { throw H264EncoderError.malformedSample }
            var size = 0
            for _ in 0..<lengthBytes {
                size = (size << 8) | Int(avcc[offset])
                offset += 1
            }
            guard size > 0, size <= avcc.endIndex - offset else { throw H264EncoderError.malformedSample }
            if avcc[offset] & 0x1f == 5 { hasIDR = true }
            output.append(contentsOf: startCode)
            output.append(avcc[offset..<(offset + size)])
            offset += size
        }
        guard !requireIDR || (isKeyFrame && hasIDR) else { throw H264EncoderError.malformedSample }
        self.init(annexB: output, timestamp: timestamp, isKeyFrame: isKeyFrame)
    }
}

/// One encoder per stream size. The caller supplies strictly increasing presentation times.
/// Session access is serialized. VideoToolbox callbacks retain only the stream continuation.
public final class H264Encoder: H264Encoding, @unchecked Sendable {
    public let packets: AsyncThrowingStream<H264Packet, Error>
    private let output: AsyncThrowingStream<H264Packet, Error>.Continuation
    private let lock = NSLock()
    private var session: VTCompressionSession?
    private var lastTime: CMTime?
    private let width: Int
    private let height: Int

    public init(width: Int, height: Int, fps: Int = 5, bitRate: Int = 1_500_000) throws {
        guard let w = Int32(exactly: width), let h = Int32(exactly: height),
              w > 0, h > 0, w.isMultiple(of: 2), h.isMultiple(of: 2),
              (1...240).contains(fps), bitRate > 0 else { throw H264EncoderError.invalidConfiguration }
        self.width = width
        self.height = height
        (packets, output) = AsyncThrowingStream.makeStream(bufferingPolicy: .bufferingOldest(8))
        var created: VTCompressionSession?
        try Self.check(VTCompressionSessionCreate(
            allocator: nil, width: w, height: h, codecType: kCMVideoCodecType_H264,
            encoderSpecification: nil, imageBufferAttributes: nil, compressedDataAllocator: nil,
            outputCallback: nil, refcon: nil, compressionSessionOut: &created))
        guard let created else { throw H264EncoderError.invalidConfiguration }
        let settings: [CFString: Any] = [
            kVTCompressionPropertyKey_RealTime: true,
            kVTCompressionPropertyKey_AllowFrameReordering: false,
            kVTCompressionPropertyKey_ProfileLevel: kVTProfileLevel_H264_Baseline_AutoLevel,
            kVTCompressionPropertyKey_ExpectedFrameRate: fps,
            kVTCompressionPropertyKey_AverageBitRate: bitRate,
            kVTCompressionPropertyKey_MaxKeyFrameInterval: fps * 2
        ]
        do {
            try Self.check(VTSessionSetProperties(created, propertyDictionary: settings as CFDictionary))
            try Self.check(VTCompressionSessionPrepareToEncodeFrames(created))
            session = created
        } catch {
            VTCompressionSessionInvalidate(created)
            throw error
        }
    }

    /// A private session makes the image independently decodable, without disturbing
    /// the timestamp sequence or reference frames of an ongoing video stream.
    public static func encodeStill(_ buffer: CVPixelBuffer) throws -> Data {
        let encoder = try H264Encoder(width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer),
                                      fps: 1, bitRate: 4_000_000)
        guard let session = encoder.session else { throw H264EncoderError.closed }
        let result = Mutex<Result<Data, Error>?>(nil)
        try check(VTCompressionSessionEncodeFrame(
            session, imageBuffer: buffer, presentationTimeStamp: .zero, duration: .invalid,
            frameProperties: [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary, infoFlagsOut: nil
        ) { status, flags, sample in
            let output = Result<Data, Error> {
                try check(status)
                guard let sample, !flags.contains(.frameDropped) else { throw H264EncoderError.malformedSample }
                return try packet(from: sample, requireIDR: true).annexB
            }
            result.withLock { $0 = output }
        })
        // CompleteFrames synchronously drains callbacks, including delayed output.
        try encoder.finish()
        guard let data = result.withLock({ $0 }) else { throw H264EncoderError.malformedSample }
        return try data.get()
    }

    public func encode(_ buffer: CVPixelBuffer, at timestamp: CMTime, forceKeyFrame: Bool = false) throws {
        try lock.withLock {
            guard let session else { throw H264EncoderError.closed }
            guard CVPixelBufferGetWidth(buffer) == width, CVPixelBufferGetHeight(buffer) == height,
                  timestamp.isNumeric, lastTime.map({ timestamp > $0 }) ?? true
            else { throw H264EncoderError.invalidFrame }
            let options = forceKeyFrame ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
            let status = VTCompressionSessionEncodeFrame(
                session, imageBuffer: buffer, presentationTimeStamp: timestamp, duration: .invalid,
                frameProperties: options, infoFlagsOut: nil
            ) { [output] status, flags, sample in
                do {
                    try Self.check(status)
                    if flags.contains(.frameDropped) { return }
                    guard let sample else { throw H264EncoderError.malformedSample }
                    // Dropping individual P frames breaks the prediction chain.
                    if case .dropped = output.yield(try Self.packet(from: sample)) {
                        output.finish(throwing: H264EncoderError.consumerTooSlow)
                    }
                } catch { output.finish(throwing: error) }
            }
            try Self.check(status)
            lastTime = timestamp
        }
    }

    /// Drain pending frames before terminating the output stream.
    public func finish() throws {
        try lock.withLock {
            guard let session else { return }
            let status = VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
            VTCompressionSessionInvalidate(session)
            self.session = nil
            if status == noErr { output.finish() }
            else { output.finish(throwing: H264EncoderError.videoToolbox(status)) }
            try Self.check(status)
        }
    }

    deinit {
        if let session { VTCompressionSessionInvalidate(session) }
        output.finish()
    }

    private static func check(_ status: OSStatus) throws {
        if status != noErr { throw H264EncoderError.videoToolbox(status) }
    }

    private static func packet(from sample: CMSampleBuffer, requireIDR: Bool = false) throws -> H264Packet {
        guard let format = CMSampleBufferGetFormatDescription(sample),
              let block = CMSampleBufferGetDataBuffer(sample) else { throw H264EncoderError.malformedSample }
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
            as? [[String: Any]]
        let key = attachments?.first?[kCMSampleAttachmentKey_NotSync as String] as? Bool != true
        var count = 0
        var headerSize: Int32 = 0
        try check(CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
            format, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil,
            parameterSetCountOut: &count, nalUnitHeaderLengthOut: &headerSize))
        var parameters = [Data]()
        if key {
            for index in 0..<count {
                var pointer: UnsafePointer<UInt8>?
                var length = 0
                try check(CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                    format, parameterSetIndex: index, parameterSetPointerOut: &pointer,
                    parameterSetSizeOut: &length, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil))
                guard let pointer else { throw H264EncoderError.malformedSample }
                parameters.append(Data(bytes: pointer, count: length))
            }
        }
        // A CMBlockBuffer need not be contiguous.
        let length = CMBlockBufferGetDataLength(block)
        var data = Data(count: length)
        try data.withUnsafeMutableBytes { bytes in
            guard let address = bytes.baseAddress else { throw H264EncoderError.malformedSample }
            try check(CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: address))
        }
        return try H264Packet(avcc: data, lengthBytes: Int(headerSize), parameterSets: parameters,
                              timestamp: CMSampleBufferGetPresentationTimeStamp(sample), isKeyFrame: key,
                              requireIDR: requireIDR)
    }
}
