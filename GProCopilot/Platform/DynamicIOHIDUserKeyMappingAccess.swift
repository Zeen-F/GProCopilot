import CoreFoundation
import Foundation
import IOKit

/// 通过 `dlopen`/`dlsym` 动态加载私有 `IOHIDEventSystemClient` 符号并读写 `UserKeyMapping`。
final class DynamicIOHIDUserKeyMappingAccess: HIDUserKeyMappingAccess {
    private typealias CreateSimpleClientFn = @convention(c) (CFAllocator?) -> OpaquePointer?
    private typealias CopyPropertyFn = @convention(c) (OpaquePointer, CFString) -> UnsafeMutableRawPointer?
    private typealias SetPropertyFn = @convention(c) (OpaquePointer, CFString, UnsafeMutableRawPointer?) -> UInt8
    private typealias CopyServicesFn = @convention(c) (OpaquePointer) -> UnsafeMutableRawPointer?
    private typealias ServiceCopyPropertyFn = @convention(c) (OpaquePointer, CFString) -> UnsafeMutableRawPointer?
    private typealias ServiceSetPropertyFn =
        @convention(c) (OpaquePointer, CFString, UnsafeMutableRawPointer?) -> UInt8
    private typealias DeviceMatchingCallback = @convention(c) (UnsafeMutableRawPointer?, OpaquePointer?) -> Void
    private typealias RegisterDeviceMatchingFn = @convention(c) (
        OpaquePointer,
        DeviceMatchingCallback,
        UnsafeMutableRawPointer?,
        CFDictionary?
    ) -> Void
    private typealias UnregisterDeviceMatchingFn = @convention(c) (
        OpaquePointer,
        DeviceMatchingCallback,
        UnsafeMutableRawPointer?
    ) -> Void

    private struct Symbols {
        let createSimpleClient: CreateSimpleClientFn
        let copyProperty: CopyPropertyFn
        let setProperty: SetPropertyFn
        let copyServices: CopyServicesFn
        let serviceCopyProperty: ServiceCopyPropertyFn
        let serviceSetProperty: ServiceSetPropertyFn
        let registerDeviceMatchingCallback: RegisterDeviceMatchingFn
        let unregisterDeviceMatchingCallback: UnregisterDeviceMatchingFn
    }

    private static let userKeyMappingKey = "UserKeyMapping" as CFString
    private static let sourceKey = "HIDKeyboardModifierMappingSrc"
    private static let destinationKey = "HIDKeyboardModifierMappingDst"
    private static let primaryUsagePageKey = "PrimaryUsagePage" as CFString
    private static let primaryUsageKey = "PrimaryUsage" as CFString

    private var handle: UnsafeMutableRawPointer?
    private var symbols: Symbols?
    private var client: OpaquePointer?
    private var deviceArrivalHandler: (() -> Void)?
    private var isDeviceCallbackRegistered = false

    init() {
        guard let loaded = Self.loadSymbols() else { return }
        handle = loaded.handle
        symbols = loaded.symbols
        client = loaded.symbols.createSimpleClient(kCFAllocatorDefault)
    }

    deinit {
        stopObservingDeviceArrival()
        if let client {
            Unmanaged<CFTypeRef>.fromOpaque(UnsafeRawPointer(client)).release()
        }
        if let handle {
            dlclose(handle)
        }
    }

    var isAvailable: Bool {
        symbols != nil && client != nil
    }

    func readUserKeyMapping() -> [HIDKeyMappingEntry]? {
        guard let symbols, let client else { return nil }
        guard let property = symbols.copyProperty(client, Self.userKeyMappingKey) else {
            return []
        }
        let value = Unmanaged<CFTypeRef>.fromOpaque(UnsafeRawPointer(property)).takeRetainedValue()
        return Self.parse(value)
    }

    func writeUserKeyMapping(_ entries: [HIDKeyMappingEntry]) -> Bool {
        guard let symbols, let client else { return false }
        let array = Self.makeNSArray(entries)
        let raw = Unmanaged.passUnretained(array).toOpaque()
        let ok = symbols.setProperty(client, Self.userKeyMappingKey, raw) != 0
        guard ok else { return false }
        writeToKeyboardServices(raw: raw, symbols: symbols)
        return true
    }

    func startObservingDeviceArrival(_ handler: @escaping () -> Void) {
        deviceArrivalHandler = handler
        guard !isDeviceCallbackRegistered, let symbols, let client else { return }
        symbols.registerDeviceMatchingCallback(
            client,
            Self.deviceCallback,
            Unmanaged.passUnretained(self).toOpaque(),
            nil)
        isDeviceCallbackRegistered = true
    }

    func stopObservingDeviceArrival() {
        deviceArrivalHandler = nil
        guard isDeviceCallbackRegistered, let symbols, let client else { return }
        symbols.unregisterDeviceMatchingCallback(
            client,
            Self.deviceCallback,
            Unmanaged.passUnretained(self).toOpaque())
        isDeviceCallbackRegistered = false
    }

    // MARK: - 设备匹配回调

    private static let deviceCallback: DeviceMatchingCallback = { context, _ in
        guard let context else { return }
        let access = Unmanaged<DynamicIOHIDUserKeyMappingAccess>.fromOpaque(context).takeUnretainedValue()
        if Thread.isMainThread {
            access.deviceArrivalHandler?()
        } else {
            DispatchQueue.main.async { [weak access] in
                access?.deviceArrivalHandler?()
            }
        }
    }

    // MARK: - 键盘 / Consumer Control 服务同步

    private func writeToKeyboardServices(raw: UnsafeMutableRawPointer,
                                         symbols: Symbols) {
        guard let client,
              let servicesPointer = symbols.copyServices(client) else { return }
        let servicesValue = Unmanaged<CFTypeRef>
            .fromOpaque(UnsafeRawPointer(servicesPointer)).takeRetainedValue()
        guard CFGetTypeID(servicesValue) == CFArrayGetTypeID() else { return }
        let cfArray = unsafeBitCast(servicesValue, to: CFArray.self)
        let count = CFArrayGetCount(cfArray)
        guard count > 0 else { return }
        for index in 0..<count {
            guard let element = CFArrayGetValueAtIndex(cfArray, index) else { continue }
            let service = OpaquePointer(element)
            guard isKeyboardOrConsumerService(service, symbols: symbols) else { continue }
            _ = symbols.serviceSetProperty(service, Self.userKeyMappingKey, raw)
        }
    }

    private func isKeyboardOrConsumerService(_ service: OpaquePointer, symbols: Symbols) -> Bool {
        let page = serviceIntegerProperty(service, key: Self.primaryUsagePageKey, symbols: symbols)
        let usage = serviceIntegerProperty(service, key: Self.primaryUsageKey, symbols: symbols)
        guard let page, let usage else { return false }
        return (page == 0x01 && usage == 0x06) || (page == 0x0C && usage == 0x01)
    }

    private func serviceIntegerProperty(_ service: OpaquePointer,
                                        key: CFString,
                                        symbols: Symbols) -> Int? {
        guard let property = symbols.serviceCopyProperty(service, key) else { return nil }
        let value = Unmanaged<CFTypeRef>.fromOpaque(UnsafeRawPointer(property)).takeRetainedValue()
        return (value as? NSNumber)?.intValue
    }

    // MARK: - CF 转换与符号加载

    private static func makeNSArray(_ entries: [HIDKeyMappingEntry]) -> NSArray {
        let dictionaries: [NSDictionary] = entries.map { entry in
            [
                sourceKey: NSNumber(value: entry.src),
                destinationKey: NSNumber(value: entry.dst),
            ] as NSDictionary
        }
        return dictionaries as NSArray
    }

    private static func parse(_ value: CFTypeRef) -> [HIDKeyMappingEntry]? {
        // 属性存在但格式无法解析时返回 nil（视为读取失败），避免误把未知内容当空表覆盖。
        guard let array = value as? NSArray else { return nil }
        var entries: [HIDKeyMappingEntry] = []
        entries.reserveCapacity(array.count)
        for element in array {
            guard let dictionary = element as? NSDictionary,
                  let src = (dictionary[sourceKey] as? NSNumber)?.uint64Value,
                  let dst = (dictionary[destinationKey] as? NSNumber)?.uint64Value else {
                return nil
            }
            entries.append(HIDKeyMappingEntry(src: src, dst: dst))
        }
        return entries
    }

    private static func loadSymbols()
        -> (handle: UnsafeMutableRawPointer, symbols: Symbols)? {
        guard let handle = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW) else {
            return nil
        }
        func symbol<T>(_ name: String, as type: T.Type) -> T? {
            guard let pointer = dlsym(handle, name) else { return nil }
            return unsafeBitCast(pointer, to: type)
        }
        guard let create = symbol("IOHIDEventSystemClientCreateSimpleClient", as: CreateSimpleClientFn.self),
              let copyProperty = symbol("IOHIDEventSystemClientCopyProperty", as: CopyPropertyFn.self),
              let setProperty = symbol("IOHIDEventSystemClientSetProperty", as: SetPropertyFn.self),
              let copyServices = symbol("IOHIDEventSystemClientCopyServices", as: CopyServicesFn.self),
              let serviceCopyProperty = symbol("IOHIDServiceClientCopyProperty", as: ServiceCopyPropertyFn.self),
              let serviceSetProperty = symbol("IOHIDServiceClientSetProperty", as: ServiceSetPropertyFn.self),
              let registerDevice = symbol("IOHIDEventSystemClientRegisterDeviceMatchingCallback",
                                          as: RegisterDeviceMatchingFn.self),
              let unregisterDevice = symbol("IOHIDEventSystemClientUnregisterDeviceMatchingCallback",
                                            as: UnregisterDeviceMatchingFn.self) else {
            dlclose(handle)
            return nil
        }
        return (handle, Symbols(
            createSimpleClient: create,
            copyProperty: copyProperty,
            setProperty: setProperty,
            copyServices: copyServices,
            serviceCopyProperty: serviceCopyProperty,
            serviceSetProperty: serviceSetProperty,
            registerDeviceMatchingCallback: registerDevice,
            unregisterDeviceMatchingCallback: unregisterDevice))
    }
}
