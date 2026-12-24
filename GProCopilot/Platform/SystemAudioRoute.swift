import CoreAudio
import Foundation

/// 当前系统音频输出路由信息。
struct AudioOutputRoute: Equatable, Sendable {
    let id: AudioDeviceID
    let name: String
}

/// CoreAudio 默认输出设备查询与显示器名称匹配。
enum SystemAudioRoute {
    /// 查询当前默认音频输出设备；不可用时返回 nil。
    static func defaultOutput() -> AudioOutputRoute? {
        guard let deviceID: AudioDeviceID = readProperty(
            objectID: AudioObjectID(kAudioObjectSystemObject),
            selector: kAudioHardwarePropertyDefaultOutputDevice
        ), deviceID != AudioDeviceID(kAudioObjectUnknown) else {
            return nil
        }

        guard let cfName: Unmanaged<CFString> = readProperty(
            objectID: deviceID,
            selector: kAudioObjectPropertyName
        ) else {
            return nil
        }

        return AudioOutputRoute(id: deviceID, name: cfName.takeRetainedValue() as String)
    }

    static func defaultOutputName() -> String? {
        defaultOutput()?.name
    }

    /// 判断输出设备名是否匹配目标显示器关键字集合（复用 `MonitorAutoMatch`）。
    static func matches(outputName: String?, keywords: [String]) -> Bool {
        MonitorAutoMatch.matches(outputName, keywords: keywords)
    }

    static func defaultOutputMatches(keywords: [String]) -> Bool {
        matches(outputName: defaultOutputName(), keywords: keywords)
    }

    // MARK: - 默认输出设备变更监听

    /// 监听系统默认音频输出设备变化（如切换到内建扬声器或显示器）。
    /// 返回的 token 释放或置空时自动注销监听，调用方需持有它。
    static func addDefaultOutputListener(
        queue: DispatchQueue = .main,
        handler: @escaping () -> Void
    ) -> AnyObject? {
        var address = defaultOutputAddress()
        let block: AudioObjectPropertyListenerBlock = { _, _ in handler() }
        let status = AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            queue,
            block)
        guard status == noErr else { return nil }
        return AudioDefaultOutputListenerToken(
            objectID: AudioObjectID(kAudioObjectSystemObject),
            address: address,
            queue: queue,
            block: block)
    }

    private static func defaultOutputAddress() -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
    }

    // MARK: - 泛型 CoreAudio 属性读取

    private static func readProperty<T>(
        objectID: AudioObjectID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain
    ) -> T? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: scope,
            mElement: element
        )
        var size = UInt32(MemoryLayout<T>.size)
        let buffer = UnsafeMutableRawPointer.allocate(
            byteCount: Int(size),
            alignment: MemoryLayout<T>.alignment
        )
        defer { buffer.deallocate() }
        buffer.initializeMemory(as: UInt8.self, repeating: 0, count: Int(size))

        let status = AudioObjectGetPropertyData(objectID, &address, 0, nil, &size, buffer)
        guard status == noErr else { return nil }
        return buffer.load(as: T.self)
    }
}

/// 持有 CoreAudio 监听 block 的注册信息，释放时注销属性监听。
private final class AudioDefaultOutputListenerToken {
    private let objectID: AudioObjectID
    private var address: AudioObjectPropertyAddress
    private let queue: DispatchQueue
    private let block: AudioObjectPropertyListenerBlock

    init(objectID: AudioObjectID,
         address: AudioObjectPropertyAddress,
         queue: DispatchQueue,
         block: @escaping AudioObjectPropertyListenerBlock) {
        self.objectID = objectID
        self.address = address
        self.queue = queue
        self.block = block
    }

    deinit {
        var address = address
        _ = AudioObjectRemovePropertyListenerBlock(objectID, &address, queue, block)
    }
}
