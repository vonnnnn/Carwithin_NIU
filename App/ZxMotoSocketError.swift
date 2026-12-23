import Foundation

enum ZxMotoSocketError: LocalizedError {
    case protocolFailure(String)
    case timeout(String)
    case closed
    case system(String, Int32)
    case channel(String, Error)

    var errorDescription: String? {
        switch self {
        case .protocolFailure(let text): return CWL("ZxMoto 协议：{1}", [String(describing: (text))])
        case .timeout(let text): return CWL("ZxMoto 等待超时：{1}", [String(describing: (text))])
        case .closed: return CWL("ZxMoto 会话已关闭")
        case .channel(let name, let error): return "\(name)：\(error.localizedDescription)"
        case .system(let text, let code): return CWL("{1}失败（{2}）", [String(describing: (text)), String(describing: (code))])
        }
    }
}
