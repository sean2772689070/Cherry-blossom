import Foundation

/// Machine-specific paths are kept outside the source tree. Missing or invalid
/// configuration disables migration support rather than following unknown links.
public struct LocalPaths: Decodable, Sendable {
    public var externalVolumePath: String?
    public var externalCodePath: String?
    public var storageMigrationPath: String?

    public static let configurationURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/MiniCare/local-paths.json")

    public static let current: LocalPaths = {
        let result = ConfigurationFile.load(LocalPaths.self, at: configurationURL)
        if let issue = result.issue { NSLog("%@", issue) }
        return result.value ?? LocalPaths()
    }()

    public var externalVolumeURL: URL? { Self.absoluteURL(externalVolumePath) }
    public var externalCodeURL: URL? { Self.absoluteURL(externalCodePath) }

    public func migrationURL(for relativePath: String) -> URL? {
        guard let root = Self.absoluteURL(storageMigrationPath),
              root.path != FileManager.default.homeDirectoryForCurrentUser.path,
              !["/Users", "/Volumes", "/System", "/Library", "/Applications"].contains(root.path),
              !relativePath.isEmpty, !relativePath.hasPrefix("/"),
              !relativePath.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else { return nil }
        return root.appendingPathComponent(relativePath).standardizedFileURL
    }

    private static func absoluteURL(_ path: String?) -> URL? {
        guard let path, path.hasPrefix("/"),
              !path.split(separator: "/").contains("..") else { return nil }
        let url = URL(fileURLWithPath: path).standardizedFileURL
        return url.path == "/" ? nil : url
    }
}
