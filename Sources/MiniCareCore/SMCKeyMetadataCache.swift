import CNativeSensors

struct SMCKeyMetadataCache {
    private var known: [String: MCSMCKey] = [:]
    private var retryAfter: [String: Double] = [:]

    mutating func info(for key: String, now: Double, lookup: () -> MCSMCKey?) -> MCSMCKey? {
        if let value = known[key] { return value }
        if let deadline = retryAfter[key], now < deadline { return nil }
        guard let value = lookup() else {
            retryAfter[key] = now + 60
            return nil
        }
        known[key] = value
        retryAfter.removeValue(forKey: key)
        return value
    }

    mutating func invalidate(_ key: String) {
        known.removeValue(forKey: key)
        retryAfter.removeValue(forKey: key)
    }

    mutating func reset() {
        known.removeAll(keepingCapacity: true)
        retryAfter.removeAll(keepingCapacity: true)
    }
}
