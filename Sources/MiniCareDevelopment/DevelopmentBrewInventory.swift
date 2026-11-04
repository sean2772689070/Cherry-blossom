import Foundation

enum DevelopmentBrewInventory {
    static func dependents(_ data: Data) throws -> [String: [String]] {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let formulae = root["formulae"] as? [[String: Any]] else { throw DevelopmentError("Homebrew 依赖清单格式无效。") }
        var result: [String: Set<String>] = [:]
        let installed = Set(formulae.compactMap { $0["name"] as? String })
        for formula in formulae {
            guard let name = formula["name"] as? String else { throw DevelopmentError("Homebrew 清单缺少包名。") }
            var dependencies = Set((formula["dependencies"] as? [String] ?? []) + (formula["recommended_dependencies"] as? [String] ?? []))
            for keg in formula["installed"] as? [[String: Any]] ?? [] {
                for dependency in keg["runtime_dependencies"] as? [[String: Any]] ?? [] {
                    if let name = dependency["full_name"] as? String { dependencies.insert(name) }
                }
            }
            for dependency in dependencies where installed.contains(dependency) { result[dependency, default: []].insert(name) }
        }
        for cask in root["casks"] as? [[String: Any]] ?? [] {
            guard let name = cask["token"] as? String else { continue }
            let dependencies = (cask["depends_on"] as? [String: Any])?["formula"] as? [String] ?? []
            for dependency in dependencies where installed.contains(dependency) { result[dependency, default: []].insert("cask:" + name) }
        }
        for name in installed where result[name] == nil { result[name] = [] }
        return result.mapValues { $0.sorted() }
    }
}
