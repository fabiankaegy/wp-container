import XCTest
@testable import WPContainerKit

/// Concurrent callers that need the same database container must share one
/// boot: two worktree envs created at the same time both need the parent
/// site's database container.
final class DatabaseBootDedupeTests: XCTestCase {

    private var tempRoot: URL!
    private var site: Site!

    override func setUp() async throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("DatabaseBootDedupeTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        let slug = "race-\(UUID().uuidString.prefix(8).lowercased())"
        site = Site(name: slug, slug: slug, path: tempRoot.appendingPathComponent(slug, isDirectory: true),
                    port: 8881, imageTag: SiteRecipe.defaultWordPressImage)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: tempRoot)
        if let site {
            try? FileManager.default.removeItem(at: DatabaseLifecycleLock.url(forContainer: site.dbContainerName))
        }
    }

    func testConcurrentCallersRunTheDatabaseContainerOnce() async throws {
        let lifecycle = SiteLifecycle(cli: ContainerCLI(binaryPath: try fakeContainer().path),
                                      persistence: StorePersistence(fileURL: tempRoot.appendingPathComponent("sites.json")))
        let owner: Site = site
        let name = owner.dbContainerName

        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<4 {
                group.addTask { try await lifecycle.ensureDatabaseContainer(named: name, owner: owner) }
            }
            try await group.waitForAll()
        }

        let calls = try String(contentsOf: tempRoot.appendingPathComponent("calls"), encoding: .utf8)
            .split(separator: "\n").map(String.init)
        XCTAssertEqual(calls.filter { $0 == "run" }.count, 1, "calls: \(calls)")
        XCTAssertEqual(calls.filter { $0 == "delete" }.count, 0, "calls: \(calls)")
    }

    // MARK: - Helpers

    /// A `container` stand-in. `run` takes a short time, then marks the
    /// container as running. A second `run` fails as the real CLI does.
    private func fakeContainer() throws -> URL {
        let state = tempRoot.path
        let script = tempRoot.appendingPathComponent("container")
        try """
        #!/bin/sh
        case "$1" in
          inspect)
            if [ -f "\(state)/running" ]; then echo "[{\\"id\\":\\"$2\\",\\"status\\":\\"running\\"}]"; exit 0; fi
            exit 1 ;;
          run)
            echo run >> "\(state)/calls"
            if [ -f "\(state)/running" ]; then echo "Error: container already exists" >&2; exit 1; fi
            sleep 0.3
            touch "\(state)/running"
            exit 0 ;;
          delete)
            echo delete >> "\(state)/calls"
            rm -f "\(state)/running"
            exit 0 ;;
          *)
            echo '[]'
            exit 0 ;;
        esac
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        return script
    }
}
