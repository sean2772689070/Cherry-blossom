import Foundation
import Security

struct Configuration: Decodable {
    var connectionID: String
    var values: [String: JSONValue]
    var dataValues: [String: JSONValue]
}

enum JSONValue: Decodable {
    case object([String: JSONValue]), array([JSONValue]), string(String), number(Double), bool(Bool), null
    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let v = try? c.decode(Bool.self) { self = .bool(v) }
        else if let v = try? c.decode(String.self) { self = .string(v) }
        else if let v = try? c.decode(Double.self) { self = .number(v) }
        else if let v = try? c.decode([String: JSONValue].self) { self = .object(v) }
        else { self = .array(try c.decode([JSONValue].self)) }
    }
    var value: Any {
        switch self {
        case .object(let v): v.mapValues(\.value)
        case .array(let v): v.map(\.value)
        case .string(let v): v
        case .number(let v): v
        case .bool(let v): v
        case .null: NSNull()
        }
    }
}

let input = try JSONDecoder().decode(Configuration.self, from: FileHandle.standardInput.readDataToEndOfFile())
let secretURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
    "Library/Application Support/com.tinycast.app/integrations/opencode-bridge/auth-token")
let secret = try Data(contentsOf: secretURL)
let query: [String: Any] = [
    kSecClass as String: kSecClassGenericPassword,
    kSecAttrService as String: "com.tinycast.app.ai-api-keys",
    kSecAttrAccount as String: input.connectionID
]
let status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: secret] as CFDictionary)
if status == errSecItemNotFound {
    var trusted: SecTrustedApplication?
    let trustedStatus = SecTrustedApplicationCreateFromPath("/Applications/Tinycast.app", &trusted)
    guard trustedStatus == errSecSuccess, let trusted else { fatalError("Cannot trust installed Tinycast: \(trustedStatus)") }
    var access: SecAccess?
    let accessStatus = SecAccessCreate("Tinycast 本机 OpenCode 适配服务" as CFString, [trusted] as CFArray, &access)
    guard accessStatus == errSecSuccess, let access else { fatalError("Cannot create Keychain access: \(accessStatus)") }
    var addition = query
    addition[kSecValueData as String] = secret
    addition[kSecAttrAccess as String] = access
    let added = SecItemAdd(addition as CFDictionary, nil)
    guard added == errSecSuccess else { fatalError("Cannot save Tinycast credential: \(added)") }
} else if status != errSecSuccess { fatalError("Cannot update Tinycast credential: \(status)") }

let defaults = UserDefaults(suiteName: "com.tinycast.app")!
for (key, value) in input.values { defaults.set(value.value, forKey: key) }
for (key, value) in input.dataValues {
    defaults.set(try JSONSerialization.data(withJSONObject: value.value, options: [.sortedKeys]), forKey: key)
}
guard defaults.synchronize() else { fatalError("Cannot synchronize Tinycast preferences") }
print("Tinycast AI connection, quick actions and shortcuts saved; local credential stored in Keychain.")
