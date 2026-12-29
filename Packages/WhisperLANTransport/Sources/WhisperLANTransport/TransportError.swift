import Foundation

public enum TransportError: Error, LocalizedError, Sendable {
    case invalidMessage, invalidEndpoint, discoveryUnavailable, authenticationFailed, pairingExpired, notReady, busy, timeout, keychain(Int32), certificate, disconnected
    public var errorDescription: String? {
        switch self {
        case .invalidMessage: "对端消息格式不受支持。"
        case .invalidEndpoint: "请输入 Mac 主机名或 IP 地址（不含网址前缀、路径或端口），端口范围为 1–65535。"
        case .discoveryUnavailable: "无法解析此 Mac 的地址；请确认服务仍在运行，重新搜索或手动填写地址。"
        case .authenticationFailed: "设备认证失败，请重新配对。"
        case .pairingExpired: "配对已过期或已使用，请在 Mac 重新生成。"
        case .notReady: "连接尚未就绪。"
        case .busy: "当前已有连接或操作。"
        case .timeout: "连接或认证超时。"
        case .keychain(let status): "无法访问本机钥匙串（\(status)）。"
        case .certificate: "证书身份验证失败。"
        case .disconnected: "连接已断开。"
        }
    }
}
