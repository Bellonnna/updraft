import CoreAudio
import XCTest
@testable import Capture

final class MicrophoneChoiceTests: XCTestCase {
    typealias D = MicrophoneChoice.Device
    let headset = D(id: 1, name: "OpenFit Air", transport: kAudioDeviceTransportTypeBluetooth, inputs: 1)
    let builtIn = D(id: 2, name: "MacBook Air麦克风", transport: kAudioDeviceTransportTypeBuiltIn, inputs: 1)
    let usb = D(id: 3, name: "MateView", transport: kAudioDeviceTransportTypeUSB, inputs: 2)
    let speaker = D(id: 4, name: "扬声器", transport: kAudioDeviceTransportTypeBuiltIn, inputs: 0)
    let virtual = D(id: 5, name: "虚拟声卡", transport: kAudioDeviceTransportTypeVirtual, inputs: 2)

    func testBluetoothHeadsetRecordsWithTheMacMicrophone() {
        let all = [headset, usb, speaker, virtual, builtIn]
        XCTAssertEqual(MicrophoneChoice.pick(default: headset, among: all, avoidBluetooth: true), builtIn)
        XCTAssertEqual(MicrophoneChoice.pick(default: headset, among: [headset, usb, virtual], avoidBluetooth: true), usb)
    }

    func testOtherRoutesKeepTheDefault() {
        let all = [headset, usb, builtIn]
        XCTAssertNil(MicrophoneChoice.pick(default: builtIn, among: all, avoidBluetooth: true))
        XCTAssertNil(MicrophoneChoice.pick(default: usb, among: all, avoidBluetooth: true))
        XCTAssertNil(MicrophoneChoice.pick(default: headset, among: all, avoidBluetooth: false), "switch off: use the headset")
        XCTAssertNil(MicrophoneChoice.pick(default: headset, among: [headset, virtual], avoidBluetooth: true), "nothing else to use")
        let le = D(id: 6, name: "AirPods", transport: kAudioDeviceTransportTypeBluetoothLE, inputs: 1)
        XCTAssertEqual(MicrophoneChoice.pick(default: le, among: [le, builtIn], avoidBluetooth: true), builtIn)
    }
}
