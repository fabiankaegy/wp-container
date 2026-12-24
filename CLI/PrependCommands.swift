import ArgumentParser
import Foundation
import WPContainerKit

// MARK: - prepend

struct PrependCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "prepend",
        abstract: "List, add, or remove PHP files that load on every request of a site or env.",
        discussion: """
        Files are copied into the target's private php/ folder, outside the \
        project tree. They load on the next request, with no restart, and stay \
        until you remove them. A regular file loads at muplugins_loaded; an \
        early file loads before wp-config.php, so it can only use plain PHP. \
        A target that has never been started loads them after its first start.
        """,
        subcommands: [PrependList.self, PrependAdd.self, PrependRemove.self]
    )
}

struct PrependList: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "list", abstract: "List the added prepend files.")
    @Argument(help: "Site slug or env slug.") var target: String
    @OptionGroup var output: JSONOptions

    func run() async throws {
        do {
            let files = PrependFiles.list(for: try await prependInstance(target))
            if output.json {
                struct PrependListJSON: Codable { let slug: String; let files: [PrependFiles.File] }
                emitLine(CLIJSON.string(PrependListJSON(slug: target, files: files)))
            } else if files.isEmpty {
                emitLine("\(target) has no added prepend files.")
            } else {
                for file in files { emitLine(file.early ? "\(file.name)  early" : file.name) }
            }
        } catch { throw failCommand(error, json: output.json) }
    }
}

struct PrependAdd: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "add", abstract: "Copy a PHP file into a site or env.")
    @Argument(help: "Site slug or env slug.") var target: String
    @Argument(help: "PHP file to copy.") var file: String
    @Flag(name: .long, help: "Load it before wp-config.php.") var early = false
    @Flag(name: .long, help: "Replace an added file with the same name.") var force = false
    @OptionGroup var output: JSONOptions

    func run() async throws {
        do {
            let source = URL(fileURLWithPath: (file as NSString).expandingTildeInPath)
            let added = try PrependFiles.add(source, to: try await prependInstance(target), early: early, force: force)
            emitChange(added, target: target, label: "Added \(added.name) to", json: output.json)
        } catch { throw failCommand(error, json: output.json) }
    }
}

struct PrependRemove: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "remove", abstract: "Remove an added prepend file.")
    @Argument(help: "Site slug or env slug.") var target: String
    @Argument(help: "File name, as `prepend list` shows it.") var name: String
    @OptionGroup var output: JSONOptions

    func run() async throws {
        do {
            let removed = try PrependFiles.remove(name, from: try await prependInstance(target))
            emitChange(removed, target: target, label: "Removed \(removed.name) from", json: output.json)
        } catch { throw failCommand(error, json: output.json) }
    }
}

private func prependInstance(_ target: String) async throws -> any RunnableInstance {
    guard let resolved = resolveTarget(target, in: try await CLIContext().load()) else {
        throw CLIErrorJSON("not_found", detail: target)
    }
    return resolved.instance
}

private func emitChange(_ file: PrependFiles.File, target: String, label: String, json: Bool) {
    if json {
        struct PrependChangeJSON: Codable { let ok: Bool; let slug: String; let file: PrependFiles.File }
        emitLine(CLIJSON.string(PrependChangeJSON(ok: true, slug: target, file: file)))
    } else {
        emitLine("\(label) \(target).")
    }
}

extension PrependFiles.Failure {
    var cliError: CLIErrorJSON { CLIErrorJSON(code, detail: description) }
}
