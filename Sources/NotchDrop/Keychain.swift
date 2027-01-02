import Foundation
import Security

/// Generic-password store, service io.lovsld.notchdrop. Keys never hit disk or logs.
enum Keychain {
    static let service = "io.lovsld.notchdrop"

    /// S4 A3 / 测试安全：服务名必须可注入——测试用独立测试服务名，
    /// 绝不读写 io.lovsld.notchdrop。
    static var injectedService: String?
    static var serviceName: String { injectedService ?? service }

    /// S4 review 第 1 轮 应改 6 / 测试安全：置 true 时 get() 一律报「读不出」
    /// （nil），模拟拒绝授权、钥匙串上锁——不用真锁钥匙串。
    static var injectedGetFailure: Bool = false

    /// S4 A3：先更新、不存在才新增，不再先删后加——更新或新增失败时
    /// 旧值原样保留，不会把用户的密钥删丢。返回钥匙串是否报告成功。
    @discardableResult
    static func set(_ value: String, account: String) -> Bool {
        let data = value.data(using: .utf8)!
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: account,
        ]
        let attrs: [String: Any] = [kSecValueData as String: data]
        switch SecItemUpdate(q as CFDictionary, attrs as CFDictionary) {
        case errSecSuccess: return true
        case errSecItemNotFound:
            return SecItemAdd(q.merging(attrs) { $1 } as CFDictionary, nil) == errSecSuccess
        default: return false
        }
    }

    /// S4 A3：清除密钥。删除不存在的条目不是错误（幂等）。
    @discardableResult
    static func delete(_ account: String) -> Bool {
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: account,
        ]
        let st = SecItemDelete(q as CFDictionary)
        return st == errSecSuccess || st == errSecItemNotFound
    }

    /// S4 A3：空值 = 清除。旧接线「字段非空才 set」意味着用户清空
    /// 密钥字段后旧密钥仍然留在钥匙串里。
    @discardableResult
    static func setOrClear(_ value: String, account: String) -> Bool {
        value.isEmpty ? delete(account) : set(value, account: account)
    }

    static func get(_ account: String) -> String? {
        if injectedGetFailure { return nil }
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess,
              let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
}