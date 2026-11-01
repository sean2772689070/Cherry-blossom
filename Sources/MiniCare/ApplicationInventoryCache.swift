import Foundation

/// Presentation-only cache. Removal authorization always performs fresh discovery.
actor ApplicationInventoryCache {
    static let shared = ApplicationInventoryCache()
    private var cached: ApplicationInventory?
    private var key = ""
    private var sampled = Date.distantPast
    func load(force: Bool = false) async -> ApplicationInventory {
        let roots = FileServices.applicationRoots()
        let current = roots.map { root -> String in
            let stamp = MaintenanceIdentity(root)
            return "\(root.path)|\(stamp?.inode ?? 0)|\(stamp?.seconds ?? 0)|\(stamp?.nanos ?? 0)"
        }.joined(separator: "\n")
        if !force, key == current, Date().timeIntervalSince(sampled) < 15, let cached { return cached }
        let worker = Task.detached(priority: .utility) { FileServices.discoverApplications() }
        let inventory = await withTaskCancellationHandler(operation: { await worker.value }, onCancel: { worker.cancel() })
        guard !Task.isCancelled, !inventory.cancelled else { return inventory }
        cached = inventory; key = current; sampled = Date(); return inventory
    }
}
