import XCTest
@testable import GProCopilot

final class AdbProvisionerTests: XCTestCase {
    func testSerialFormatting() {
        XCTAssertEqual(AdbProvisioner.serial(forHost: "192.0.2.20"), "192.0.2.20:5555")
        XCTAssertEqual(AdbProvisioner.serial(forHost: " 192.0.2.20 \n"), "192.0.2.20:5555")
        XCTAssertEqual(AdbProvisioner.serial(forHost: "   "), "")
    }

    func testParsePackageVersionCode() {
        let dump = """
          Package [com.silencelee.gprocopilot.agent] (1234):
            versionCode=14 minSdk=26 targetSdk=34
            versionName=1.4.0
        """
        XCTAssertEqual(AdbProvisioner.parsePackageVersionCode(dump), 14)
        XCTAssertNil(AdbProvisioner.parsePackageVersionCode("no version here"))
    }

    func testPairingResultParsing() {
        let deviceId = String(repeating: "0123456789abcdef", count: 2)
        XCTAssertEqual(
            AdbProvisioner.parsePairingResult(
                "Broadcasting: Intent { act=com.silencelee.gprocopilot.agent.IMPORT_PAIRING }\n"
                + "Broadcast completed: result=1, data=\"OK:\(deviceId)\""),
            deviceId)
        // 未加引号的 result data 也接受（不同 Android 版本的输出差异）。
        XCTAssertEqual(
            AdbProvisioner.parsePairingResult("Broadcast completed: result=1, data=OK:\(deviceId)"),
            deviceId)
    }

    func testPairingFailureParsing() {
        XCTAssertNil(AdbProvisioner.parsePairingResult(
            "Broadcast completed: result=0, data=\"ERR:invalid_pairing_file\""))
        XCTAssertNil(AdbProvisioner.parsePairingResult("Broadcast completed: result=1, data=\"OK:short\""))
        XCTAssertNil(AdbProvisioner.parsePairingResult("error: device offline"))
        XCTAssertNil(AdbProvisioner.parsePairingResult(""))
    }

    func testTransportFailureDetection() {
        XCTAssertTrue(AdbTransportFailure.matches("adb: device offline"))
        XCTAssertTrue(AdbTransportFailure.matches("error: closed"))
        XCTAssertTrue(AdbTransportFailure.matches("Connection refused"))
        XCTAssertFalse(AdbTransportFailure.matches("Success"))
    }

    func testShutdownWithoutRunningAdbIsNoOp() {
        let provisioner = AdbProvisioner(adbPath: "/nonexistent/adb", serverPort: "5099")
        provisioner.shutdown()
    }

    func testPairMonitorRestartsAgentAndWaitsForListenPort() throws {
        let deviceId = String(repeating: "a1", count: 16)
        var commands: [String] = []
        var stopped = false
        var restarted = false

        let provisioner = AdbProvisioner(
            adbPath: "/nonexistent/adb", serverPort: "5099",
            commandRunner: { args, _ in
            let joined = args.joined(separator: " ")
            commands.append(joined)
            if args.contains("get-state") {
                return .init(output: "device\n", exitCode: 0)
            }
            if joined.contains("getprop ro.product.model") {
                return .init(output: "MiTV-MFFU1\n", exitCode: 0)
            }
            if joined.contains("am broadcast") {
                return .init(output: "Broadcast completed: result=1, data=\"OK:\(deviceId)\"\n", exitCode: 0)
            }
            if joined.contains("am force-stop") {
                stopped = true
                return .init(output: "", exitCode: 0)
            }
            if joined.contains("am start-foreground-service") {
                restarted = true
                return .init(output: "Starting service: ComponentInfo{...}\n", exitCode: 0)
            }
            if joined.contains("pidof ") {
                if restarted { return .init(output: "9001\n", exitCode: 0) }
                if stopped { return .init(output: "", exitCode: 0) }
                return .init(output: "4071\n", exitCode: 0)
            }
            if joined.contains("/proc/net/tcp") {
                let portHex = String(format: "%04X", Int(AgentIdentity.port))
                return .init(
                    output: "   6: 00000000000000000000000000000000:\(portHex) 00000000000000000000000000000000:0000 0A 00000000:00000000\n",
                    exitCode: 0)
            }
            return .init(output: "", exitCode: 0)
            })

        let result = provisioner.pairMonitor(host: "192.0.2.42", package: AgentIdentity.package)
        let credentials = try result.get()
        XCTAssertEqual(credentials.deviceId, deviceId)
        XCTAssertTrue(commands.contains { $0.contains("am force-stop \(AgentIdentity.package)") },
                      "配对写入磁盘后应重启 Agent 进程以刷新内存 Token 缓存")
        XCTAssertTrue(commands.contains { $0.contains("am start-foreground-service") },
                      "force-stop 后应拉起 Agent 前台服务")
        XCTAssertTrue(commands.contains { $0.contains("/proc/net/tcp") },
                      "重启后应确认 Agent TCP 监听端口就绪")
    }

    func testPairMonitorFailsWhenAgentRestartFails() {
        let deviceId = String(repeating: "b2", count: 16)
        let provisioner = AdbProvisioner(
            adbPath: "/nonexistent/adb", serverPort: "5099",
            commandRunner: { args, _ in
            let joined = args.joined(separator: " ")
            if args.contains("get-state") { return .init(output: "device\n", exitCode: 0) }
            if joined.contains("getprop ro.product.model") { return .init(output: "MiTV-MFFU1\n", exitCode: 0) }
            if joined.contains("am broadcast") {
                return .init(output: "Broadcast completed: result=1, data=\"OK:\(deviceId)\"\n", exitCode: 0)
            }
            if joined.contains("am start-foreground-service") {
                return .init(output: "Error: Not found\n", exitCode: 1)
            }
            return .init(output: "", exitCode: 0)
            })

        let result = provisioner.pairMonitor(host: "192.0.2.42", package: AgentIdentity.package)
        if case .success = result {
            XCTFail("配对后重启 Agent 失败时不应返回成功")
        }
    }

    func testIsListeningParsesProcNetTcpListenState() {
        let ipv6Listen = "   6: 00000000000000000000000000000000:9BC5 00000000000000000000000000000000:0000 0A 00000000:00000000\n"
        let ipv4Established = "   2: 0100007F:9BC4 0100007F:C350 01 00000000:00000000\n"
        XCTAssertTrue(AdbProvisioner.isListening(procNetTcp: ipv6Listen, port: 39877))
        XCTAssertFalse(AdbProvisioner.isListening(procNetTcp: ipv6Listen, port: 39876))
        XCTAssertFalse(AdbProvisioner.isListening(procNetTcp: ipv4Established, port: 39876))
        XCTAssertFalse(AdbProvisioner.isListening(procNetTcp: "", port: 39877))
    }

    func testUninstallAgentStopsPackageAndCleansDeviceFiles() throws {
        var commands: [String] = []
        let provisioner = AdbProvisioner(
            adbPath: "/nonexistent/adb", serverPort: "5099",
            commandRunner: { args, _ in
            let joined = args.joined(separator: " ")
            commands.append(joined)
            if args.contains("get-state") { return .init(output: "device\n", exitCode: 0) }
            if joined.contains("getprop ro.product.model") { return .init(output: "MiTV-MFFU1\n", exitCode: 0) }
            if joined.contains("uninstall") { return .init(output: "Success\n", exitCode: 0) }
            return .init(output: "", exitCode: 0)
            })

        try provisioner.uninstallAgent(host: "192.0.2.42", package: AgentIdentity.package).get()

        XCTAssertTrue(commands.contains { $0.contains("am force-stop \(AgentIdentity.package)") },
                      "卸载前应先停止 Agent 进程")
        XCTAssertTrue(commands.contains { $0.contains("uninstall \(AgentIdentity.package)") },
                      "应通过 ADB 卸载显示器端 Agent")
        XCTAssertTrue(commands.contains { $0.contains("rm -rf /sdcard/Android/data/\(AgentIdentity.package)") },
                      "应兜底清理设备端应用目录与配对文件")
        XCTAssertTrue(commands.contains { $0.contains("disconnect 192.0.2.42:5555") },
                      "卸载收尾应显式断开专用 adb server 中的目标连接")
    }

    func testUninstallAgentReportsFailureWhenAdbRejects() {
        var commands: [String] = []
        let provisioner = AdbProvisioner(
            adbPath: "/nonexistent/adb", serverPort: "5099",
            commandRunner: { args, _ in
            let joined = args.joined(separator: " ")
            commands.append(joined)
            if args.contains("get-state") { return .init(output: "device\n", exitCode: 0) }
            if joined.contains("getprop ro.product.model") { return .init(output: "MiTV-MFFU1\n", exitCode: 0) }
            if joined.contains("uninstall") {
                return .init(output: "Failure [DELETE_FAILED_INTERNAL_ERROR]\n", exitCode: 1)
            }
            return .init(output: "", exitCode: 0)
            })

        if case .success = provisioner.uninstallAgent(host: "192.0.2.42") {
            XCTFail("ADB 卸载失败时应返回失败结果")
        }
        XCTAssertTrue(commands.contains { $0.contains("am start-foreground-service") },
                      "卸载失败后应重启 Agent，避免设备端进程停留在 force-stop 状态")
    }

    func testUninstallAgentTreatsAlreadyRemovedPackageAsSuccess() throws {
        let provisioner = AdbProvisioner(
            adbPath: "/nonexistent/adb", serverPort: "5099",
            commandRunner: { args, _ in
            let joined = args.joined(separator: " ")
            if args.contains("get-state") { return .init(output: "device\n", exitCode: 0) }
            if joined.contains("getprop ro.product.model") { return .init(output: "MiTV-MFFU1\n", exitCode: 0) }
            if joined.contains("uninstall") {
                return .init(output: "Failure [not installed for 0]\n", exitCode: 1)
            }
            return .init(output: "", exitCode: 0)
            })

        try provisioner.uninstallAgent(host: "192.0.2.42").get()
    }

    // MARK: - 自动升级：ADB 连接重试与原地覆盖安装

    func testConnectWithRetryAbsorbsAdbdStartupRace() {
        let clock = AdbProvisionerTestClock()
        var connectAttempts = 0
        let provisioner = AdbProvisioner(
            adbPath: "/nonexistent/adb",
            serverPort: "5099",
            sleeper: { clock.sleep($0) },
            now: { clock.now() },
            commandRunner: { args, _ in
                if args.first == "connect" {
                    connectAttempts += 1
                    if connectAttempts < 3 {
                        return .init(output: "failed to connect: Connection refused\n", exitCode: 1)
                    }
                    return .init(output: "connected to 192.0.2.20:5555\n", exitCode: 0)
                }
                if args.contains("get-state") {
                    return .init(output: connectAttempts < 3 ? "unknown\n" : "device\n", exitCode: 0)
                }
                return .init(output: "", exitCode: 0)
            })

        let result = provisioner.connectWithRetry(host: "192.0.2.20")

        XCTAssertTrue(result.connected)
        XCTAssertEqual(result.attempts, 3)
        XCTAssertEqual(result.lastState, "device")
        XCTAssertEqual(connectAttempts, 3)
        XCTAssertEqual(clock.sleeps, [0.45, 0.5, 0.5],
                       "首次连接前等待约 450ms，失败后按 500ms 退避")
    }

    func testConnectWithRetryTimesOutUsingInjectedClock() {
        let clock = AdbProvisionerTestClock()
        var connectAttempts = 0
        let provisioner = AdbProvisioner(
            adbPath: "/nonexistent/adb",
            serverPort: "5099",
            sleeper: { clock.sleep($0) },
            now: { clock.now() },
            commandRunner: { args, _ in
                if args.first == "connect" {
                    connectAttempts += 1
                    return .init(output: "failed to connect: Connection refused\n", exitCode: 1)
                }
                if args.contains("get-state") {
                    return .init(output: "unknown\n", exitCode: 0)
                }
                return .init(output: "", exitCode: 0)
            })

        let result = provisioner.connectWithRetry(host: "192.0.2.20", timeout: 2.0)

        XCTAssertFalse(result.connected)
        XCTAssertGreaterThan(result.attempts, 2)
        XCTAssertEqual(result.attempts, connectAttempts)
        XCTAssertFalse(result.lastState.isEmpty)
        XCTAssertEqual(clock.sleeps.first, 0.45)
        XCTAssertGreaterThan(clock.sleeps.dropFirst().reduce(0, +), 1.5)
    }

    func testUpgradeAgentInPlaceInstallsWithRetainedCredentialsAndPermissions() throws {
        let clock = AdbProvisionerTestClock()
        var commands: [String] = []
        var installPath: String?
        let package = AgentIdentity.package
        let portHex = String(format: "%04X", Int(AgentIdentity.port))
        let provisioner = AdbProvisioner(
            adbPath: "/nonexistent/adb",
            serverPort: "5099",
            sleeper: { clock.sleep($0) },
            now: { clock.now() },
            agentApkPathProvider: { "/tmp/fake-GProCopilotAgent.apk" },
            commandRunner: { args, _ in
                let joined = args.joined(separator: " ")
                commands.append(joined)
                if args.contains("get-state") { return .init(output: "device\n", exitCode: 0) }
                if args.contains("install") {
                    if let index = args.firstIndex(of: "--no-streaming"),
                       args.indices.contains(index + 1) {
                        installPath = args[index + 1]
                    }
                    return .init(output: "Success\n", exitCode: 0)
                }
                if joined.contains("pm path") {
                    return .init(output: "package:/data/app/\(package)/base.apk\n", exitCode: 0)
                }
                if joined.contains("dumpsys package") {
                    return .init(output: """
                        Package [\(package)] (123):
                          versionCode=12
                          android.permission.WRITE_SECURE_SETTINGS: granted=true
                          android.permission.POST_NOTIFICATIONS: granted=true
                        """, exitCode: 0)
                }
                if joined.contains("deviceidle whitelist") {
                    return .init(output: "\(package)\n", exitCode: 0)
                }
                if joined.contains("am start-foreground-service") {
                    return .init(output: "Starting service: ComponentInfo{\(package)}\n", exitCode: 0)
                }
                if joined.contains("pidof ") { return .init(output: "4321\n", exitCode: 0) }
                if joined.contains("/proc/net/tcp") {
                    return .init(
                        output: "   6: 00000000000000000000000000000000:\(portHex) "
                            + "00000000000000000000000000000000:0000 0A 00000000:00000000\n",
                        exitCode: 0)
                }
                return .init(output: "", exitCode: 0)
            })

        try provisioner.upgradeAgentInPlace(host: "192.0.2.20", package: package).get()

        XCTAssertEqual(installPath, "/tmp/fake-GProCopilotAgent.apk")
        XCTAssertTrue(commands.contains { $0.contains("install -r -d --no-streaming") })
        XCTAssertTrue(commands.contains {
            $0.contains("pm grant \(package) android.permission.WRITE_SECURE_SETTINGS")
        })
        XCTAssertTrue(commands.contains {
            $0.contains("cmd appops set \(package) RUN_IN_BACKGROUND allow")
        })
        XCTAssertTrue(commands.contains {
            $0.contains("cmd appops set \(package) RUN_ANY_IN_BACKGROUND allow")
        })
        XCTAssertTrue(commands.contains { $0.contains("am start-foreground-service") })
        XCTAssertFalse(commands.contains {
            $0.contains("uninstall") || $0.contains("pm clear") || $0.contains("rm -rf")
                || $0.contains("IMPORT_PAIRING")
        }, "原地升级不得卸载、清数据或重新配对")
    }

    func testAppOpsFailureLogsWarnAndDoesNotBlockUpgrade() throws {
        var logs: [(LogLevel, String)] = []
        let package = AgentIdentity.package
        let portHex = String(format: "%04X", Int(AgentIdentity.port))
        let provisioner = AdbProvisioner(
            adbPath: "/nonexistent/adb",
            serverPort: "5099",
            sleeper: { _ in },
            now: { Date(timeIntervalSince1970: 0) },
            agentApkPathProvider: { "/tmp/fake-GProCopilotAgent.apk" },
            onLog: { level, message in logs.append((level, message)) },
            commandRunner: { args, _ in
                let joined = args.joined(separator: " ")
                if args.contains("get-state") { return .init(output: "device\n", exitCode: 0) }
                if args.contains("install") { return .init(output: "Success\n", exitCode: 0) }
                if joined.contains("pm path") {
                    return .init(output: "package:/data/app/\(package)/base.apk\n", exitCode: 0)
                }
                if joined.contains("dumpsys package") {
                    return .init(output: """
                        Package [\(package)] (123):
                          versionCode=12
                          android.permission.WRITE_SECURE_SETTINGS: granted=true
                          android.permission.POST_NOTIFICATIONS: granted=true
                        """, exitCode: 0)
                }
                if joined.contains("deviceidle whitelist") {
                    return .init(output: "\(package)\n", exitCode: 0)
                }
                if joined.contains("cmd appops set") {
                    return .init(output: "Error: Unknown operation string\n", exitCode: 1)
                }
                if joined.contains("am start-foreground-service") {
                    return .init(output: "Starting service: ComponentInfo{\(package)}\n", exitCode: 0)
                }
                if joined.contains("pidof ") { return .init(output: "4321\n", exitCode: 0) }
                if joined.contains("/proc/net/tcp") {
                    return .init(
                        output: "   6: 00000000000000000000000000000000:\(portHex) "
                            + "00000000000000000000000000000000:0000 0A 00000000:00000000\n",
                        exitCode: 0)
                }
                return .init(output: "", exitCode: 0)
            })

        try provisioner.upgradeAgentInPlace(host: "192.0.2.20", package: package).get()
        XCTAssertTrue(logs.contains { $0.0 == .warn && $0.1.contains("ADB 命令失败") },
                      "AppOps 返回非零时应仅记录 warn 日志，不阻断升级流程")
    }

    func testSetAdbEnabledViaShellWritesGlobalSetting() {
        var commands: [String] = []
        let provisioner = AdbProvisioner(
            adbPath: "/nonexistent/adb",
            serverPort: "5099",
            commandRunner: { args, _ in
                commands.append(args.joined(separator: " "))
                return .init(output: "", exitCode: 0)
            })

        XCTAssertTrue(provisioner.setAdbEnabledViaShell(host: "192.0.2.20", enabled: false))
        XCTAssertTrue(commands.contains {
            $0.contains("shell settings put global adb_enabled 0")
        })
        XCTAssertTrue(commands.contains {
            $0.contains("disconnect 192.0.2.20:5555")
        }, "恢复完成后应显式 adb disconnect")
    }

    func testSetAdbEnabledViaShellToleratesAdbdDropAndReconnects() {
        var commands: [String] = []
        let provisioner = AdbProvisioner(
            adbPath: "/nonexistent/adb",
            serverPort: "5099",
            commandRunner: { args, _ in
                let joined = args.joined(separator: " ")
                commands.append(joined)
                if args.contains("get-state") { return .init(output: "device\n", exitCode: 0) }
                if joined.contains("settings put global adb_enabled 0") {
                    return .init(output: "error: closed\n", exitCode: 1)
                }
                return .init(output: "", exitCode: 0)
            })

        XCTAssertTrue(provisioner.setAdbEnabledViaShell(host: "192.0.2.20", enabled: false),
                      "关闭 adb_enabled 触发的 adbd 断连应视为预期成功")
        XCTAssertTrue(commands.contains { $0.contains("disconnect 192.0.2.20:5555") })
    }

    func testSetAdbEnabledViaShellConnectsWhenNeededBeforeWrite() {
        var commands: [String] = []
        var connected = false
        let provisioner = AdbProvisioner(
            adbPath: "/nonexistent/adb",
            serverPort: "5099",
            commandRunner: { args, _ in
                let joined = args.joined(separator: " ")
                commands.append(joined)
                if args.first == "connect" {
                    connected = true
                    return .init(output: "connected to 192.0.2.20:5555\n", exitCode: 0)
                }
                if args.contains("get-state") {
                    return .init(output: connected ? "device\n" : "unknown\n", exitCode: 0)
                }
                if joined.contains("settings put global adb_enabled 0") {
                    return .init(output: "error: closed\n", exitCode: 1)
                }
                return .init(output: "", exitCode: 0)
            })

        XCTAssertTrue(provisioner.setAdbEnabledViaShell(host: "192.0.2.20", enabled: false))
        XCTAssertTrue(commands.contains { $0.contains("connect 192.0.2.20:5555") })
        XCTAssertTrue(commands.contains { $0.contains("disconnect 192.0.2.20:5555") })
    }

    func testSetAdbEnabledViaShellRejectsNonShutdownFailures() {
        struct Case {
            let name: String
            let initiallyConnected: Bool
            let shellOutput: String
            let exitCode: Int32
        }
        let cases = [
            Case(name: "device not found", initiallyConnected: false,
                 shellOutput: "error: device not found\n", exitCode: 1),
            Case(name: "device offline", initiallyConnected: false,
                 shellOutput: "error: device offline\n", exitCode: 1),
            Case(name: "cannot connect", initiallyConnected: false,
                 shellOutput: "cannot connect to 192.0.2.20:5555\n", exitCode: 1),
            Case(name: "connection refused", initiallyConnected: false,
                 shellOutput: "failed to connect: Connection refused\n", exitCode: 1),
            Case(name: "closed while disconnected", initiallyConnected: false,
                 shellOutput: "error: closed\n", exitCode: 1),
            Case(name: "unauthorized", initiallyConnected: true,
                 shellOutput: "error: device unauthorized\n", exitCode: 1),
            Case(name: "permission denial", initiallyConnected: true,
                 shellOutput: "SecurityException: Permission Denial: writing settings\n", exitCode: 1),
            Case(name: "security exception", initiallyConnected: true,
                 shellOutput: "java.lang.SecurityException: denied\n", exitCode: 1),
            Case(name: "unknown command", initiallyConnected: true,
                 shellOutput: "error: unknown command 'settings'\n", exitCode: 1),
            Case(name: "nonzero empty output", initiallyConnected: true,
                 shellOutput: "", exitCode: 1),
        ]
        for testCase in cases {
            let provisioner = AdbProvisioner(
                adbPath: "/nonexistent/adb",
                serverPort: "5099",
                commandRunner: { args, _ in
                    let joined = args.joined(separator: " ")
                    if joined.contains("settings put global adb_enabled 0") {
                        return .init(output: testCase.shellOutput, exitCode: testCase.exitCode)
                    }
                    if args.contains("get-state") {
                        return .init(output: testCase.initiallyConnected ? "device\n" : "offline\n",
                                     exitCode: testCase.initiallyConnected ? 0 : 1)
                    }
                    if args.first == "connect" {
                        return .init(output: "cannot connect\n", exitCode: 1)
                    }
                    return .init(output: "", exitCode: 0)
                })
            XCTAssertFalse(provisioner.setAdbEnabledViaShell(host: "192.0.2.20", enabled: false),
                           "不应把 \(testCase.name) 误判为关闭成功")
        }
    }

    func testUpgradeAgentInPlaceFailsWithoutAdbDevice() {
        let provisioner = AdbProvisioner(
            adbPath: "/nonexistent/adb",
            serverPort: "5099",
            agentApkPathProvider: { "/tmp/fake-GProCopilotAgent.apk" },
            commandRunner: { args, _ in
                if args.contains("get-state") { return .init(output: "offline\n", exitCode: 0) }
                return .init(output: "", exitCode: 0)
            })

        if case .success = provisioner.upgradeAgentInPlace(host: "192.0.2.20") {
            XCTFail("ADB 未就绪时不应执行安装")
        }
    }

    func testUpgradePushFailureAbortsBeforePmInstallAndCleansUniqueRemotePath() throws {
        let clock = AdbProvisionerTestClock()
        var commands: [String] = []
        var remotePath: String?
        let provisioner = AdbProvisioner(
            adbPath: "/nonexistent/adb",
            serverPort: "5099",
            sleeper: { clock.sleep($0) },
            now: { clock.now() },
            agentApkPathProvider: { "/tmp/fake-GProCopilotAgent.apk" },
            commandRunner: { args, _ in
                let joined = args.joined(separator: " ")
                commands.append(joined)
                if args.contains("get-state") { return .init(output: "device\n", exitCode: 0) }
                if args.contains("install") {
                    return .init(output: "Failure [INSTALL_FAILED_UPDATE_INCOMPATIBLE]\n", exitCode: 1)
                }
                if args.contains("push") {
                    remotePath = args.last
                    return .init(output: "adb: error: failed to copy\n", exitCode: 1)
                }
                return .init(output: "", exitCode: 0)
            })

        let result = provisioner.upgradeAgentInPlace(host: "192.0.2.20", package: AgentIdentity.package)
        if case .success = result {
            XCTFail("push 失败时升级必须返回错误")
        }
        XCTAssertFalse(commands.contains { $0.contains("pm install") },
                       "push 失败后严禁继续执行 pm install：\(commands)")
        let remote = try XCTUnwrap(remotePath)
        XCTAssertNotNil(remote.range(
            of: #"^/data/local/tmp/GProCopilotAgent-[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12}\.apk$"#,
            options: .regularExpression), "远端临时路径必须唯一：\(remote)")
        XCTAssertTrue(commands.contains { $0.contains("shell rm -f \(remote)") },
                      "push 失败也必须清理远端临时 APK：\(commands)")
    }

    func testProcessRunnerTimesOutWhenPipesCloseEarlyAndReleasesSubsequentCommands() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("GProCopilot-adb-timeout-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let marker = directory.appendingPathComponent("started")
        let script = directory.appendingPathComponent("fake-adb")
        try """
        #!/bin/bash
        if [ -f "\(marker.path)" ]; then
            printf 'device\\n'
            exit 0
        fi
        /usr/bin/touch "\(marker.path)"
        exec 1>&-
        exec 2>&-
        trap '' TERM
        exec /bin/sleep 30
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

        let provisioner = AdbProvisioner(adbPath: script.path, serverPort: "5099",
                                         deviceStateTimeout: 0.5)
        let start = Date()
        let first = provisioner.deviceState(host: "192.0.2.20")
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertNotEqual(first, "device")
        XCTAssertGreaterThanOrEqual(elapsed, 0.4, "应在 deviceState 的短超时窗口后返回")
        XCTAssertLessThan(elapsed, 2.0, "管道提前关闭后不能在进程退出等待上悬挂")

        let secondStart = Date()
        let second = provisioner.deviceState(host: "192.0.2.20")
        XCTAssertEqual(second, "device", "超时回收后必须释放 channelLock，后续命令可继续执行")
        XCTAssertLessThan(Date().timeIntervalSince(secondStart), 2.0)
    }

    func testCommandFailureLogsRedactedStderrSummaryAndMetadata() {
        let token = String(repeating: "ab", count: 32)
        let stderr = "adb: failed token=\(token) path=/Users/alice/Library\nsecond line"
        var logs: [String] = []
        let provisioner = AdbProvisioner(
            adbPath: "/nonexistent/adb",
            serverPort: "5099",
            onLog: { _, message in logs.append(message) },
            commandRunner: { _, _ in
                AdbProvisioner.ProcessResult(output: "stdout", exitCode: 7, stderr: stderr,
                              timedOut: false, elapsed: 0.123)
            })
        _ = provisioner.deviceState(host: "192.0.2.20")
        let joined = logs.joined(separator: "\n")
        XCTAssertTrue(joined.contains("ADB 命令失败"), joined)
        XCTAssertTrue(joined.contains("command=get-state"), joined)
        XCTAssertTrue(joined.contains("exitCode=7"), joined)
        XCTAssertTrue(joined.contains("elapsedMs=123"), joined)
        XCTAssertTrue(joined.contains("stderr="), joined)
        XCTAssertTrue(joined.contains("<redacted>"), joined)
        XCTAssertFalse(joined.contains(token), joined)
        XCTAssertFalse(joined.contains("/Users/alice"), joined)
    }

    func testTimeoutLogIncludesTimedOutFlag() {
        var logs: [String] = []
        let provisioner = AdbProvisioner(
            adbPath: "/nonexistent/adb",
            serverPort: "5099",
            onLog: { _, message in logs.append(message) },
            commandRunner: { _, _ in
                AdbProvisioner.ProcessResult(output: "", exitCode: -1, stderr: "hang", timedOut: true, elapsed: 1.5)
            })
        _ = provisioner.deviceState(host: "192.0.2.20")
        XCTAssertTrue(logs.joined(separator: "\n").contains("timedOut=true"))
    }

    func testPairingFailureMessageRedactsRawADBOutput() {
        let token = String(repeating: "cd", count: 32)
        let provisioner = AdbProvisioner(
            adbPath: "/nonexistent/adb",
            serverPort: "5099",
            commandRunner: { args, _ in
                if args.contains("get-state") { return .init(output: "device\n", exitCode: 0) }
                if args.joined(separator: " ").contains("getprop ro.product.model") {
                    return .init(output: "MiTV-MFFU1\n", exitCode: 0)
                }
                if args.joined(separator: " ").contains("am broadcast") {
                    return .init(
                        output: "Broadcast completed: result=0, data=\"ERR:token=\(token) /Users/alice/pairing \(String(repeating: "x", count: 300))\"\n",
                        exitCode: 0)
                }
                return .init(output: "", exitCode: 0)
            })
        let result = provisioner.pairMonitor(host: "192.0.2.20")
        guard case .failure(let error) = result else {
            XCTFail("配对应失败")
            return
        }
        let message = error.localizedDescription
        XCTAssertTrue(message.contains("<redacted>"), message)
        XCTAssertFalse(message.contains(token), message)
        XCTAssertFalse(message.contains("/Users/alice"), message)
        XCTAssertLessThanOrEqual(message.count, 240)
    }

    func testUninstallFailureMessageRedactsRawADBOutput() {
        let token = String(repeating: "ef", count: 32)
        let provisioner = AdbProvisioner(
            adbPath: "/nonexistent/adb",
            serverPort: "5099",
            commandRunner: { args, _ in
                let joined = args.joined(separator: " ")
                if args.contains("get-state") { return .init(output: "device\n", exitCode: 0) }
                if joined.contains("getprop ro.product.model") {
                    return .init(output: "MiTV-MFFU1\n", exitCode: 0)
                }
                if joined.contains("uninstall") {
                    return .init(output: "Failure [token=\(token) /Users/alice/uninstall]\n", exitCode: 1)
                }
                return .init(output: "", exitCode: 0)
            })
        let result = provisioner.uninstallAgent(host: "192.0.2.20")
        guard case .failure(let error) = result else {
            XCTFail("卸载应失败")
            return
        }
        let message = error.localizedDescription
        XCTAssertTrue(message.contains("<redacted>"), message)
        XCTAssertFalse(message.contains(token), message)
        XCTAssertFalse(message.contains("/Users/alice"), message)
    }
}

private final class AdbProvisionerTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = Date(timeIntervalSince1970: 2_000_000)
    private var recordedSleeps: [TimeInterval] = []

    func now() -> Date {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    func sleep(_ interval: TimeInterval) {
        lock.lock()
        recordedSleeps.append(interval)
        current = current.addingTimeInterval(interval)
        lock.unlock()
    }

    var sleeps: [TimeInterval] {
        lock.lock()
        defer { lock.unlock() }
        return recordedSleeps
    }
}
