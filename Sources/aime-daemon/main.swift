import AimeASR
import AimeLocalLLM
import AimePinyin
import AimeXPC
import Foundation
import MLX

/// 版本号读宿主 app bundle 的 Info.plist（发布时由 release.sh 注入；daemon 自己的
/// __info_plist 在链接期嵌入、不经版本注入，不可作数）。裸跑（非 bundle 内）时标 dev。
let daemonVersion: String = {
    let appURL = Bundle.main.bundleURL // Contents/MacOS
        .deletingLastPathComponent()   // Contents
        .deletingLastPathComponent()   // Aime.app
    guard appURL.pathExtension == "app",
          let info = Bundle(url: appURL)?.infoDictionary,
          let short = info["CFBundleShortVersionString"] as? String,
          let build = info["CFBundleVersion"] as? String
    else { return "dev" }
    return "\(short)(\(build))"
}()

/// 取本进程的代码签名 Team ID（未签名/ad-hoc 返回 nil）。
func ownCodeSigningTeamID() -> String? {
    var code: SecCode?
    guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return nil }
    var staticCode: SecStaticCode?
    guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else {
        return nil
    }
    var info: CFDictionary?
    guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
          let dict = info as? [String: Any]
    else { return nil }
    return dict[kSecCodeInfoTeamIdentifier as String] as? String
}

extension NSXPCConnection {
    /// 连接方 audit token。NSXPCConnection 未公开此属性，经 KVC 读取（直接分发无审核限制，
    /// Objective-See/Sparkle 等同用此法）；取不到时返回 nil，调用方须拒绝连接。
    var peerAuditToken: audit_token_t? {
        guard let value = self.value(forKey: "auditToken") as? NSValue else { return nil }
        var token = audit_token_t()
        value.getValue(&token)
        return token
    }
}

/// 校验连接方满足签名要求：签名有效 + Apple 锚 + 与本进程相同 Team ID。
/// 用 audit token 定位进程（pid 有复用竞态），SecCodeCheckValidity 做动态校验。
func peerSatisfiesTeamRequirement(_ connection: NSXPCConnection, teamID: String) -> Bool {
    guard let token = connection.peerAuditToken else {
        NSLog("aime-daemon: 无法获取连接方 audit token")
        ErrorLog.log("拒绝连接：无法获取连接方 audit token")
        return false
    }
    let tokenData = withUnsafeBytes(of: token) { Data($0) } as CFData
    let attributes = [kSecGuestAttributeAudit: tokenData] as CFDictionary
    var code: SecCode?
    guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) == errSecSuccess, let code else {
        return false
    }
    let requirementString = "anchor apple generic and certificate leaf[subject.OU] = \"\(teamID)\""
    var requirement: SecRequirement?
    guard SecRequirementCreateWithString(requirementString as CFString, [], &requirement) == errSecSuccess else {
        return false
    }
    return SecCodeCheckValidity(code, [], requirement) == errSecSuccess
}

let ownTeamID = ownCodeSigningTeamID()

final class ListenerDelegate: NSObject, NSXPCListenerDelegate {
    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection newConnection: NSXPCConnection) -> Bool {
        // 签名校验：连接方须签名有效且 Team ID 与本进程一致（aime.app / aime-ime 同证书）。
        // 本进程未签名（开发 ad-hoc）时降级为同 UID 放行（launchd MachService 天然限同会话）。
        if let ownTeamID {
            guard peerSatisfiesTeamRequirement(newConnection, teamID: ownTeamID) else {
                let message = "拒绝连接：pid=\(newConnection.processIdentifier) 未通过 Team ID \(ownTeamID) 签名校验"
                NSLog("aime-daemon %@", message)
                ErrorLog.log(message)
                return false
            }
        }
        let service = DaemonService()
        service.connection = newConnection
        newConnection.exportedInterface = NSXPCInterface(with: AimeDaemonXPC.self)
        newConnection.exportedObject = service
        newConnection.remoteObjectInterface = NSXPCInterface(with: AimeDaemonClientXPC.self)
        newConnection.invalidationHandler = { [service] in service.disconnect() }
        newConnection.interruptionHandler = { [service] in service.disconnect() }
        newConnection.resume()
        return true
    }
}

let delegate = ListenerDelegate()
let listener = NSXPCListener(machServiceName: aimeDaemonMachServiceName)
listener.delegate = delegate
listener.resume()
RunLoop.main.run()
