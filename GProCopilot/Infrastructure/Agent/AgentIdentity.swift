import Foundation

/// 设备端 Agent 的构建身份。
///
/// Debug 与 Release 均嵌入 `Resources/agent_release.lock` 锁定的正式 APK：
///   com.silencelee.agent : 39876
enum AgentIdentity {
    static let serviceClassName = "com.silencelee.agent.AgentService"
    static let package = "com.silencelee.agent"
    static let port: UInt16 = 39876

    static func serviceComponent(package: String) -> String {
        "\(package)/\(serviceClassName)"
    }
}
