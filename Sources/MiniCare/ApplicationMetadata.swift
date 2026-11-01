import Foundation
import Security
import CoreServices

struct ApplicationMetadata: Sendable {
    let signing: String
    let lastUsed: Date?
}
actor ApplicationMetadataCache {
    static let shared = ApplicationMetadataCache()
    private struct Entry { let stamp: MaintenanceIdentity?; let date: Date; let value: ApplicationMetadata }
    private var values: [String: Entry] = [:]
    func metadata(_ url: URL) async -> ApplicationMetadata {
        let info = url.appendingPathComponent("Contents/Info.plist"), stamp = MaintenanceIdentity(info)
        if let cached = values[url.path], cached.stamp == stamp, Date().timeIntervalSince(cached.date) < 60 { return cached.value }
        let result = await Task.detached(priority: .utility) {
            var code: SecStaticCode?, dictionary: CFDictionary?
            var signing = "签名元数据不可用"
            if SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
               SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &dictionary) == errSecSuccess, let info = dictionary as? [String: Any] {
                let team = info[kSecCodeInfoTeamIdentifier as String] as? String
                let identifier = info[kSecCodeInfoIdentifier as String] as? String
                signing = team.map { "签名 Team ID：" + $0 } ?? "未提供 Team ID（可能为本地签名）"
                if let identifier { signing += " · " + identifier }
            }
            let used = MDItemCreate(kCFAllocatorDefault, url.path as CFString).flatMap { MDItemCopyAttribute($0, kMDItemLastUsedDate) as? Date }
            return ApplicationMetadata(signing: signing, lastUsed: used)
        }.value
        if values.count >= 64, let oldest = values.min(by: { $0.value.date < $1.value.date })?.key { values.removeValue(forKey: oldest) }
        values[url.path] = Entry(stamp: stamp, date: Date(), value: result)
        return result
    }
}
