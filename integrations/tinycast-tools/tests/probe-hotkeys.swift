import AppKit
import Carbon.HIToolbox
import Foundation

struct Candidate: Decodable {
    let action: String
    let chord: String
    let carbonKeyCode: UInt32
    let carbonModifiers: UInt32
}
_ = NSApplication.shared
let candidates = try JSONDecoder().decode([Candidate].self, from: Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1])))
var refs: [EventHotKeyRef] = []
var failures = 0
for (index, candidate) in candidates.enumerated() {
    var ref: EventHotKeyRef?
    let status = RegisterEventHotKey(candidate.carbonKeyCode, candidate.carbonModifiers,
        EventHotKeyID(signature: 0x5443494E, id: UInt32(index + 1)), GetEventDispatcherTarget(),
        UInt32(kEventHotKeyExclusive), &ref)
    if status == noErr, let ref { refs.append(ref) }
    else { failures += 1; print("CONFLICT \(candidate.chord): \(status)") }
}
for ref in refs { UnregisterEventHotKey(ref) }
print("registered=\(refs.count) conflicts=\(failures)")
exit(failures == 0 ? 0 : 1)
