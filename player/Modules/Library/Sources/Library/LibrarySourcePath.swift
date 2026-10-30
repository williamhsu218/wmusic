import Foundation
import Persistence

/// Matches source paths after normalising symlinked parent directories, even
/// when the leaf was removed or its network volume is currently unmounted.
enum LibrarySourcePath {
    /// Bookmarks already cache the resolved path, including symlink targets.
    /// Reading that value avoids stat/realpath calls on unrelated NAS roots.
    static func contains(filePath: String, root: LibraryRoot) -> Bool {
        let cached = URL.resourceValues(forKeys: [.pathKey], fromBookmarkData: root.bookmark)?.path
        return [root.path, cached].compactMap(\.self).contains {
            self.contains(filePath: self.lexical(filePath), rootPath: self.lexical($0))
        }
    }

    /// Pure path matching for saved source grants. Never touches a mount.
    static func lexical(_ path: String) -> String {
        let path = URL(fileURLWithPath: path).standardizedFileURL.path.precomposedStringWithCanonicalMapping
        for alias in ["/var", "/tmp", "/etc"] where path == alias || path.hasPrefix(alias + "/") {
            return "/private" + path
        }
        return path
    }

    static func canonical(_ path: String) -> String {
        var ancestor = URL(fileURLWithPath: path).standardizedFileURL
        var missingComponents: [String] = []
        while !FileManager.default.fileExists(atPath: ancestor.path), ancestor.path != "/" {
            missingComponents.append(ancestor.lastPathComponent)
            ancestor.deleteLastPathComponent()
        }
        let resolvedAncestor: URL
        if let pointer = realpath(ancestor.path, nil) {
            resolvedAncestor = URL(fileURLWithPath: String(cString: pointer))
            free(pointer)
        } else {
            resolvedAncestor = ancestor
        }
        var resolved = resolvedAncestor
        for component in missingComponents.reversed() {
            resolved.appendPathComponent(component)
        }
        return resolved.path
    }

    static func contains(filePath: String, rootPath: String) -> Bool {
        let file = filePath.precomposedStringWithCanonicalMapping
        var root = rootPath.precomposedStringWithCanonicalMapping
        while root.hasSuffix("/"), root != "/" {
            root.removeLast()
        }
        return file == root || file.hasPrefix(root == "/" ? "/" : root + "/")
    }
}
