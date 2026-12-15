import XCTest
@testable import GProCopilot

private final class StubLoginItemBackend: LoginItemBackend {
    var status: LoginItemStatus
    var statusAfterRegister: LoginItemStatus?
    var statusAfterUnregister: LoginItemStatus = .notRegistered
    var registerError: Error?
    var unregisterError: Error?
    private(set) var registerCalls = 0
    private(set) var unregisterCalls = 0
    private(set) var openSettingsCalls = 0

    init(status: LoginItemStatus) {
        self.status = status
    }

    func register() throws {
        registerCalls += 1
        if let registerError { throw registerError }
        if let statusAfterRegister { status = statusAfterRegister }
    }

    func unregister() throws {
        unregisterCalls += 1
        if let unregisterError { throw unregisterError }
        status = statusAfterUnregister
    }

    func openSystemSettingsLoginItems() {
        openSettingsCalls += 1
    }
}

@MainActor
final class LoginItemServiceTests: XCTestCase {
    private func makeDefaults() -> UserDefaults {
        let suite = "LoginItemServiceTests.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return defaults
    }

    private func makeLogger() throws -> AppLogger {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return AppLogger(directory: directory)
    }

    private func makeService(status: LoginItemStatus,
                             defaults: UserDefaults? = nil,
                             logger: AppLogger? = nil) throws
        -> (LoginItemService, StubLoginItemBackend, UserDefaults, AppLogger) {
        let resolvedDefaults = defaults ?? makeDefaults()
        let resolvedLogger: AppLogger
        if let logger {
            resolvedLogger = logger
        } else {
            resolvedLogger = try makeLogger()
        }
        let backend = StubLoginItemBackend(status: status)
        let service = LoginItemService(backend: backend,
                                       defaults: resolvedDefaults,
                                       logger: resolvedLogger)
        return (service, backend, resolvedDefaults, resolvedLogger)
    }

    func testFirstLaunchBackfillsDesiredWhenSystemAlreadyEnabled() throws {
        let (service, backend, defaults, _) = try makeService(status: .enabled)
        XCTAssertNil(defaults.object(forKey: AppPreferenceKey.autostartDesired))

        XCTAssertEqual(service.reconcileOnLaunch(), .enabled)
        XCTAssertEqual(backend.registerCalls, 0)
        XCTAssertEqual(backend.openSettingsCalls, 0)
        XCTAssertEqual(defaults.object(forKey: AppPreferenceKey.autostartDesired) as? Bool, true)
    }

    func testFirstLaunchDoesNotInventDesiredIntentWhenNotEnabled() throws {
        let (service, backend, defaults, _) = try makeService(status: .notRegistered)

        XCTAssertEqual(service.reconcileOnLaunch(), .notRegistered)
        XCTAssertNil(defaults.object(forKey: AppPreferenceKey.autostartDesired))
        XCTAssertEqual(backend.registerCalls, 0)
    }

    func testUserTogglePersistsDesiredAndCallsRegisterUnregister() throws {
        let (service, backend, defaults, _) = try makeService(status: .notRegistered)
        backend.statusAfterRegister = .enabled

        XCTAssertEqual(service.setEnabled(true), .enabled)
        XCTAssertEqual(backend.registerCalls, 1)
        XCTAssertEqual(backend.openSettingsCalls, 0)
        XCTAssertEqual(defaults.object(forKey: AppPreferenceKey.autostartDesired) as? Bool, true)
        XCTAssertTrue(service.isEnabled)

        XCTAssertEqual(service.setEnabled(false), .notRegistered)
        XCTAssertEqual(backend.unregisterCalls, 1)
        XCTAssertEqual(defaults.object(forKey: AppPreferenceKey.autostartDesired) as? Bool, false)
    }

    func testUserToggleRequiresApprovalOpensSystemSettings() throws {
        let (service, backend, defaults, _) = try makeService(status: .notRegistered)
        backend.statusAfterRegister = .requiresApproval

        XCTAssertEqual(service.setEnabled(true), .requiresApproval)
        XCTAssertEqual(backend.registerCalls, 1)
        XCTAssertEqual(backend.openSettingsCalls, 1)
        XCTAssertEqual(defaults.object(forKey: AppPreferenceKey.autostartDesired) as? Bool, true)
    }

    func testLaunchReconcileRegistersAfterOverwriteInstall() throws {
        for missingStatus in [LoginItemStatus.notRegistered, .notFound] {
            let (service, backend, defaults, _) = try makeService(status: missingStatus)
            defaults.set(true, forKey: AppPreferenceKey.autostartDesired)
            backend.statusAfterRegister = .enabled

            XCTAssertEqual(service.reconcileOnLaunch(), .enabled)
            XCTAssertEqual(backend.registerCalls, 1)
            XCTAssertEqual(backend.openSettingsCalls, 0)
            XCTAssertEqual(defaults.object(forKey: AppPreferenceKey.autostartDesired) as? Bool, true)
        }
    }

    func testLaunchReconcileRequiresApprovalDoesNotOpenSystemSettings() throws {
        let (service, backend, defaults, _) = try makeService(status: .requiresApproval)
        defaults.set(true, forKey: AppPreferenceKey.autostartDesired)

        XCTAssertEqual(service.reconcileOnLaunch(), .requiresApproval)
        XCTAssertEqual(backend.registerCalls, 0)
        XCTAssertEqual(backend.openSettingsCalls, 0)

        let (secondService, secondBackend, secondDefaults, _) = try makeService(status: .notRegistered)
        secondDefaults.set(true, forKey: AppPreferenceKey.autostartDesired)
        secondBackend.statusAfterRegister = .requiresApproval

        XCTAssertEqual(secondService.reconcileOnLaunch(), .requiresApproval)
        XCTAssertEqual(secondBackend.registerCalls, 1)
        XCTAssertEqual(secondBackend.openSettingsCalls, 0)
    }

    func testLaunchReconcileSkipsRegisterWhenDisabledOrAlreadyEnabled() throws {
        let (service, backend, defaults, _) = try makeService(status: .notRegistered)
        defaults.set(false, forKey: AppPreferenceKey.autostartDesired)

        XCTAssertEqual(service.reconcileOnLaunch(), .notRegistered)
        XCTAssertEqual(backend.registerCalls, 0)

        let (enabledService, enabledBackend, enabledDefaults, _) = try makeService(status: .enabled)
        enabledDefaults.set(true, forKey: AppPreferenceKey.autostartDesired)

        XCTAssertEqual(enabledService.reconcileOnLaunch(), .enabled)
        XCTAssertEqual(enabledBackend.registerCalls, 0)
    }

    func testRegistrationFailureReturnsFailedAndKeepsDesiredIntent() throws {
        let (service, backend, defaults, _) = try makeService(status: .notRegistered)
        let error = NSError(domain: "LoginItemServiceTests", code: 1,
                            userInfo: [NSLocalizedDescriptionKey: "注册失败"])
        backend.registerError = error

        let status = service.setEnabled(true)
        guard case .failed(let message) = status else {
            XCTFail("注册失败应返回 .failed")
            return
        }
        XCTAssertEqual(message, "注册失败")
        XCTAssertEqual(defaults.object(forKey: AppPreferenceKey.autostartDesired) as? Bool, true)
        XCTAssertEqual(backend.openSettingsCalls, 0)
    }

    func testUnregisterFailureReturnsFailed() throws {
        let (service, backend, defaults, _) = try makeService(status: .enabled)
        let error = NSError(domain: "LoginItemServiceTests", code: 2,
                            userInfo: [NSLocalizedDescriptionKey: "取消失败"])
        backend.unregisterError = error

        let status = service.setEnabled(false)
        guard case .failed(let message) = status else {
            XCTFail("取消失败应返回 .failed")
            return
        }
        XCTAssertEqual(message, "取消失败")
        XCTAssertEqual(defaults.object(forKey: AppPreferenceKey.autostartDesired) as? Bool, false)
    }

    func testAppStateWiresAutostartStatusAndSettingsLinks() throws {
        let defaults = makeDefaults()
        let logger = try makeLogger()
        let backend = StubLoginItemBackend(status: .requiresApproval)
        let service = LoginItemService(backend: backend, defaults: defaults, logger: logger)
        let state = AppState(session: RecordingMonitorSession(),
                             defaults: defaults,
                             logger: logger,
                             loginItemService: service)

        state.refreshAutostartStatus()
        XCTAssertEqual(state.autostartStatus, .requiresApproval)
        XCTAssertFalse(state.isAutostartEnabled)

        state.openLoginItemsSettings()
        XCTAssertEqual(backend.openSettingsCalls, 1)

        backend.status = .notRegistered
        backend.statusAfterRegister = .enabled
        state.setAutostart(true)
        XCTAssertEqual(state.autostartStatus, .enabled)
        XCTAssertTrue(state.isAutostartEnabled)
        XCTAssertEqual(defaults.object(forKey: AppPreferenceKey.autostartDesired) as? Bool, true)

        backend.status = .enabled
        backend.statusAfterRegister = .enabled
        state.reconcileAutostartOnLaunch()
        XCTAssertEqual(state.autostartStatus, .enabled)
    }
}
