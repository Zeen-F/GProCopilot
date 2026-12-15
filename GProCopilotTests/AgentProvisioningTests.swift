#if canImport(Cocoa)
import XCTest
@testable import GProCopilot

/// Agent 启动前置：已在线 → 什么都不做；未安装 → 安装；已安装未运行 → 拉起；
/// 只有 ADB 和 APK 都不可用时才放弃。日常重连不使用 ADB。
final class AgentProvisioningTests: XCTestCase {
    func testIdentityUsesLockedReleasePackageAndPort() {
        XCTAssertEqual(AgentIdentity.package, "com.silencelee.agent")
        XCTAssertEqual(AgentIdentity.port, 39876)
        XCTAssertEqual(AgentProvisioning.package, "com.silencelee.agent")
    }

    func testReadyAgentDoesNothing() {
        XCTAssertEqual(
            AgentProvisioning.plan(adbConnected: true, tcpReady: true,
                                   packageInstalled: true, processRunning: true,
                                   apkAvailable: true),
            .none)
    }

    func testMissingAdbIsBlocked() {
        XCTAssertEqual(
            AgentProvisioning.plan(adbConnected: false, tcpReady: false,
                                   packageInstalled: false, processRunning: false,
                                   apkAvailable: true),
            .blocked("ADB 未连接"))
    }

    func testNotInstalledWithApkInstallsAndStarts() {
        XCTAssertEqual(
            AgentProvisioning.plan(adbConnected: true, tcpReady: false,
                                   packageInstalled: false, processRunning: false,
                                   apkAvailable: true),
            .installAndStart)
    }

    func testNotInstalledWithoutApkIsBlocked() {
        XCTAssertEqual(
            AgentProvisioning.plan(adbConnected: true, tcpReady: false,
                                   packageInstalled: false, processRunning: false,
                                   apkAvailable: false),
            .blocked("找不到 Agent APK"))
    }

    func testInstalledButNotRunningStartsService() {
        XCTAssertEqual(
            AgentProvisioning.plan(adbConnected: true, tcpReady: false,
                                   packageInstalled: true, processRunning: false,
                                   apkAvailable: true),
            .startService)
    }

    func testInstalledAndRunningJustConnects() {
        XCTAssertEqual(
            AgentProvisioning.plan(adbConnected: true, tcpReady: false,
                                   packageInstalled: true, processRunning: true,
                                   apkAvailable: true),
            .connect)
    }

    // MARK: - Version upgrade

    func testOldInstalledVersionUpdatesEvenIfTcpIsReady() {
        XCTAssertEqual(
            AgentProvisioning.plan(adbConnected: true, tcpReady: true,
                                   packageInstalled: true, processRunning: true,
                                   apkAvailable: true,
                                   installedVersionCode: 1, bundledVersionCode: 2),
            .updateAndStart)
    }

    func testCurrentVersionWithTcpReadyDoesNothing() {
        XCTAssertEqual(
            AgentProvisioning.plan(adbConnected: true, tcpReady: true,
                                   packageInstalled: true, processRunning: true,
                                   apkAvailable: true,
                                   installedVersionCode: 2, bundledVersionCode: 2),
            .none)
    }

    func testOldVersionWithoutAdbIsBlocked() {
        XCTAssertEqual(
            AgentProvisioning.plan(adbConnected: false, tcpReady: false,
                                   packageInstalled: true, processRunning: true,
                                   apkAvailable: true,
                                   installedVersionCode: 1, bundledVersionCode: 2),
            .blocked("ADB 未连接，无法升级 Agent"))
    }

    func testOldVersionWithoutApkIsBlocked() {
        XCTAssertEqual(
            AgentProvisioning.plan(adbConnected: true, tcpReady: true,
                                   packageInstalled: true, processRunning: true,
                                   apkAvailable: false,
                                   installedVersionCode: 1, bundledVersionCode: 2),
            .blocked("找不到 Agent APK"))
    }

    func testNewerInstalledVersionIsNeverDowngraded() {
        XCTAssertEqual(
            AgentProvisioning.plan(adbConnected: true, tcpReady: false,
                                   packageInstalled: true, processRunning: true,
                                   apkAvailable: true,
                                   installedVersionCode: 3, bundledVersionCode: 2),
            .connect)
    }

    func testUnknownVersionsKeepLegacyBehavior() {
        XCTAssertEqual(
            AgentProvisioning.plan(adbConnected: true, tcpReady: true,
                                   packageInstalled: true, processRunning: true,
                                   apkAvailable: true,
                                   installedVersionCode: nil, bundledVersionCode: 2),
            .none)
    }

    // MARK: - Permissions

    func testPermissionsSatisfiedWhenAllGranted() {
        XCTAssertTrue(AgentProvisioning.permissionsSatisfied(
            "WRITE_SECURE_SETTINGS=OK, POST_NOTIFICATIONS=OK, Doze=OK"))
    }

    func testPermissionsMissingIsRejected() {
        XCTAssertFalse(AgentProvisioning.permissionsSatisfied(
            "WRITE_SECURE_SETTINGS=MISSING, POST_NOTIFICATIONS=OK, Doze=OK"))
        XCTAssertFalse(AgentProvisioning.permissionsSatisfied(
            "WRITE_SECURE_SETTINGS=OK, POST_NOTIFICATIONS=OK, Doze=MISSING"))
    }

    func testPermissionQueryFailureIsRejected() {
        XCTAssertFalse(AgentProvisioning.permissionsSatisfied("查询失败（ADB 抖动）"))
    }

}
#endif
