import ApplicationServices
import AVFoundation
import Capture
import Darwin
import Foundation
import UpdraftCore

@MainActor
enum PreRollDemo {
    static func run(_ args: [String]) async {
        let screen = CGPreflightScreenCaptureAccess()
        let microphone = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        guard screen && microphone else {
            let missing = [screen ? nil : "屏幕与系统音频录制", microphone ? nil : "麦克风"]
                .compactMap { $0 }.joined(separator: "、")
            print("请在「系统设置 → 隐私与安全性 → \(missing)」允许当前终端或 updraft-demo，重启后再运行 preroll。")
            return
        }
        if !AXIsProcessTrusted() {
            print("未开启辅助功能权限，时间线可能缺少窗口标题。")
        }
        let recorder = PreRollRecorder()
        do {
            try await recorder.start(mode: .standby)
            print("待机采集中，15 秒后将把最后 10 秒的音频、画面与时间线保存到 /tmp/updraft-preroll/。")
            try await Task.sleep(for: .seconds(15))
            let pack = await recorder.contextPack(wakeSource: .hotkey)
            guard recorder.mode == .standby else {
                print("采集已中断，跳过导出。")
                await recorder.stop()
                return
            }
            let start = pack.wokeAt.addingTimeInterval(-10)
            let frames = recorder.recentFrames().map(\.frame).filter {
                $0.capturedAt >= start && $0.capturedAt <= pack.wokeAt
            }
            let events = pack.timeline.filter { $0.at >= start && $0.at <= pack.wokeAt }
            await recorder.stop()
            try Task.checkCancellation()
            guard let audio = pack.preRollAudio, !audio.isEmpty, !frames.isEmpty else {
                print("未取得音频或屏幕帧，跳过导出。请检查采集权限与设备。")
                return
            }
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let directory = try ExportDirectory()
            try directory.write(wav(Data(audio.suffix(320_000))), name: "audio.wav")
            try directory.write(encoder.encode(events), name: "timeline.json")
            for (index, frame) in frames.enumerated() {
                try directory.write(frame.jpeg, name: String(format: "frame-%03d.jpg", index))
            }
            print("已导出音频、\(frames.count) 帧和 \(events.count) 条事件到 \(directory.path)/")
        } catch {
            await recorder.stop()
            print("preroll 失败：\(error)")
        }
    }

    private static func wav(_ pcm: Data) -> Data {
        var data = Data()
        func append<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }
        data.append(contentsOf: "RIFF".utf8)
        append(UInt32(36 + pcm.count))
        data.append(contentsOf: "WAVEfmt ".utf8)
        append(UInt32(16))
        append(UInt16(1)) // PCM
        append(UInt16(1)) // mono
        append(UInt32(16_000))
        append(UInt32(32_000))
        append(UInt16(2))
        append(UInt16(16))
        data.append(contentsOf: "data".utf8)
        append(UInt32(pcm.count))
        data.append(pcm)
        return data
    }
}

/// Keep all writes relative to a private, verified directory descriptor.
private final class ExportDirectory {
    let path: String
    private let fd: Int32

    init() throws {
        let base = "/tmp/updraft-preroll"
        guard mkdir(base, 0o700) == 0 || errno == EEXIST else { throw Self.failure() }
        let flags = O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC | O_RDONLY
        let root = open(base, flags)
        guard root >= 0 else { throw Self.failure() }
        defer { Darwin.close(root) }
        var info = stat()
        guard fstat(root, &info) == 0 else { throw Self.failure() }
        guard info.st_uid == geteuid(), info.st_mode & 0o077 == 0 else {
            throw POSIXError(.EACCES)
        }
        let name = UUID().uuidString
        guard mkdirat(root, name, 0o700) == 0 else { throw Self.failure() }
        let folder = openat(root, name, flags)
        guard folder >= 0 else { throw Self.failure() }
        fd = folder
        path = "\(base)/\(name)"
    }

    deinit { Darwin.close(fd) }

    func write(_ data: Data, name: String) throws {
        let file = openat(fd, name, O_CREAT | O_WRONLY | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard file >= 0 else { throw Self.failure() }
        let handle = FileHandle(fileDescriptor: file, closeOnDealloc: true)
        try handle.write(contentsOf: data)
        try handle.close()
    }

    private static func failure() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
