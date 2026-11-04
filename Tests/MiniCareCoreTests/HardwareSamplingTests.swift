import Foundation
import Testing
import CNativeSensors
@testable import MiniCareCore

@Test func missingSMCMetadataRetriesAndConnectionResetClearsBothCaches() {
    var cache = SMCKeyMetadataCache(), lookups = 0
    var available = false
    func lookup() -> MCSMCKey? {
        lookups += 1
        return available ? MCSMCKey(key: 1, type: 1, size: 4) : nil
    }
    #expect(cache.info(for: "F0Md", now: 0, lookup: lookup) == nil)
    available = true
    #expect(cache.info(for: "F0Md", now: 59.9, lookup: lookup) == nil)
    #expect(lookups == 1)
    #expect(cache.info(for: "F0Md", now: 60, lookup: lookup)?.size == 4)
    #expect(cache.info(for: "F0Md", now: 61, lookup: lookup)?.size == 4)
    #expect(lookups == 2)
    cache.invalidate("F0Md")
    #expect(cache.info(for: "F0Md", now: 62, lookup: lookup)?.size == 4)
    #expect(lookups == 3)
    available = false
    #expect(cache.info(for: "F0Tg", now: 62, lookup: lookup) == nil)
    cache.reset(); available = true
    #expect(cache.info(for: "F0Tg", now: 63, lookup: lookup)?.size == 4)
    #expect(cache.info(for: "F0Md", now: 63, lookup: lookup)?.size == 4)
    #expect(lookups == 6)
}

@Test func fanCapabilitiesAreCachedButLiveReadingsRemainFresh() {
    var time = 0.0
    var reads: [String: Int] = [:]
    var temperature = 45.0, rpm = 1200.0
    let hardware = HardwareSensors(open: { 1 }, close: { _ in }, read: { _, key in
        reads[key, default: 0] += 1
        switch key {
        case "Tp0b": return temperature
        case "FNum": return 1
        case "F0Ac": return rpm
        case "F0Mn": return 1000
        case "F0Mx": return 5000
        case "F0Tg": return rpm
        case "F0Md": return 0
        default: return nil
        }
    }, clock: { time })
    let first = hardware.values()
    #expect(first.temperature == 45 && first.fan == 1200)
    for tick in 1..<60 {
        time = Double(tick); temperature += 0.1; rpm += 1
        let value = hardware.values()
        #expect(value.temperature == temperature && value.fan == rpm)
    }
    #expect(reads["F0Mn"] == 1 && reads["F0Mx"] == 1)
    #expect(reads["F0Tg"] == 60 && reads["F0Md"] == 60)
    time = 60; _ = hardware.values()
    #expect(reads["F0Mn"] == 2 && reads["F0Mx"] == 2)
    hardware.reset(); _ = hardware.values()
    #expect(reads["F0Mn"] == 3 && reads["F0Mx"] == 3)
}

@Test func lossOfLiveThermalReadingsForcesHardwareReconnection() {
    var time = 0.0, opens = 0
    var available = true
    let hardware = HardwareSensors(open: { opens += 1; return UInt32(opens) }, close: { _ in }, read: { _, key in
        if key == "FNum" { return 0 }
        return key == "Tp0b" && available ? 45 : nil
    }, clock: { time })
    #expect(hardware.values().temperature == 45)
    available = false; time = 1
    #expect(hardware.values().temperature == nil)
    available = true; time = 3
    #expect(hardware.values().temperature == 45)
    #expect(opens == 2)
}
