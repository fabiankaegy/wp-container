import Foundation

/// PHP files that tools and users add to an instance's `php/prepend.d/`, beside
/// the managed handlers. The loader picks them up on the next request, and they
/// stay until they are removed: starts and updates only touch managed handlers.
public enum PrependFiles {
    /// Names with this prefix belong to WP Container's own handlers.
    static let reservedPrefix = "wpc-"

    public struct File: Sendable, Equatable, Codable {
        public let name: String
        /// Whether the file loads before wp-config.php, not at `muplugins_loaded`.
        public let early: Bool
        public let path: String
    }

    public enum Failure: Error, Equatable, CustomStringConvertible {
        case notAFile(String)
        case invalidName(String)
        case alreadyExists(String)
        case notFound(String)

        public var code: String {
            switch self {
            case .notAFile: return "not_a_file"
            case .invalidName: return "invalid_name"
            case .alreadyExists: return "already_exists"
            case .notFound: return "not_found"
            }
        }

        public var description: String {
            switch self {
            case .notAFile(let path): return "\(path) is not a file."
            case .invalidName(let name):
                return "\(name) can't be used as a prepend file name. Use a .php file whose name doesn't start with a dot or \(PrependFiles.reservedPrefix)."
            case .alreadyExists(let name): return "A prepend file named \(name) already exists. Remove it first, or pass --force to replace it."
            case .notFound(let name): return "No prepend file named \(name)."
            }
        }
    }

    public static func list(for inst: any RunnableInstance) -> [File] {
        [true, false].flatMap { early in
            let names = (try? FileManager.default.contentsOfDirectory(atPath: folder(for: inst, early: early).path)) ?? []
            return names.filter(isValidName).sorted().map { file($0, early: early, in: inst) }
        }
    }

    /// Copies `source` into the instance under its own file name. A name is
    /// unique across early and regular files, so `remove` needs only the name.
    @discardableResult
    public static func add(_ source: URL, to inst: any RunnableInstance, early: Bool, force: Bool = false) throws -> File {
        let name = source.lastPathComponent
        guard isValidName(name) else { throw Failure.invalidName(name) }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: source.path, isDirectory: &isDirectory), !isDirectory.boolValue else {
            throw Failure.notAFile(source.path)
        }
        let contents = try Data(contentsOf: source)
        let existing = list(for: inst).filter { $0.name == name }
        guard existing.isEmpty || force else { throw Failure.alreadyExists(name) }

        let added = file(name, early: early, in: inst)
        try FileManager.default.createDirectory(at: folder(for: inst, early: early), withIntermediateDirectories: true)
        try contents.write(to: URL(fileURLWithPath: added.path), options: .atomic)
        for old in existing where old.early != early {
            try FileManager.default.removeItem(atPath: old.path)
        }
        return added
    }

    @discardableResult
    public static func remove(_ name: String, from inst: any RunnableInstance) throws -> File {
        guard let found = list(for: inst).first(where: { $0.name == name }) else { throw Failure.notFound(name) }
        try FileManager.default.removeItem(atPath: found.path)
        return found
    }

    static func isValidName(_ name: String) -> Bool {
        name.hasSuffix(".php") && !name.hasPrefix(".") && !name.hasPrefix(reservedPrefix)
    }

    private static func folder(for inst: any RunnableInstance, early: Bool) -> URL {
        let folder = PrependService.prependDirURL(phpConfFolder: inst.phpConfFolder)
        return early ? folder.appendingPathComponent(PrependService.earlyDirName, isDirectory: true) : folder
    }

    private static func file(_ name: String, early: Bool, in inst: any RunnableInstance) -> File {
        File(name: name, early: early, path: folder(for: inst, early: early).appendingPathComponent(name).path)
    }
}
