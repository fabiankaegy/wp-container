import XCTest
@testable import WPContainerKit

/// The worktree watcher: which worktrees get adopted and which envs get
/// settled, and the file events that start a look at a repo.
final class WorktreeWatcherTests: XCTestCase {

    private var tempRoot: URL!

    override func setUpWithError() throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("wpc-watcher-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        // git reports real paths (`/private/var/…`), so the test does too.
        tempRoot = URL(fileURLWithPath: try XCTUnwrap(realpath(tempRoot.path, nil).map { p in
            defer { free(p) }
            return String(cString: p)
        }), isDirectory: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempRoot)
    }

    // MARK: - Plan

    func testAdoptsLinkedWorktreeWithoutEnv() {
        let site = makeSite("blog")
        let repo = watchedRepo(site)
        let fresh = tempRoot.appendingPathComponent("wt/fresh", isDirectory: true)
        let known = tempRoot.appendingPathComponent("wt/known", isDirectory: true)
        let env = adoptedEnv(site, checkout: known, branch: "known")
        let plan = WorktreeSyncPlan.make(repo: repo, linkedWorktrees: [fresh.path, known.path],
                                         envs: [env], fileExists: { _ in true })
        XCTAssertEqual(plan.adopt, [fresh])
        XCTAssertEqual(plan.settle, [])
    }

    func testSkipsListedWorktreeWhoseFolderIsGone() {
        let site = makeSite("blog")
        let gone = tempRoot.appendingPathComponent("wt/gone", isDirectory: true)
        let plan = WorktreeSyncPlan.make(repo: watchedRepo(site), linkedWorktrees: [gone.path],
                                         envs: [], fileExists: { _ in false })
        XCTAssertEqual(plan.adopt, [])
    }

    func testSettlesEnvWhoseCheckoutIsNoLongerListed() {
        let site = makeSite("blog")
        let checkout = tempRoot.appendingPathComponent("wt/removed", isDirectory: true)
        let env = adoptedEnv(site, checkout: checkout, branch: "removed")
        let plan = WorktreeSyncPlan.make(repo: watchedRepo(site), linkedWorktrees: [],
                                         envs: [env], fileExists: { _ in true })
        XCTAssertEqual(plan.settle.map(\.id), [env.id])
    }

    func testSettlesEnvWhoseFolderIsGoneThoughGitStillListsIt() {
        let site = makeSite("blog")
        let checkout = tempRoot.appendingPathComponent("wt/deleted", isDirectory: true)
        let env = adoptedEnv(site, checkout: checkout, branch: "deleted")
        let plan = WorktreeSyncPlan.make(repo: watchedRepo(site), linkedWorktrees: [checkout.path],
                                         envs: [env], fileExists: { _ in false })
        XCTAssertEqual(plan.settle.map(\.id), [env.id])
    }

    func testLeavesEnvsItDoesNotOwnAlone() {
        let site = makeSite("blog")
        let other = makeSite("shop")
        let gone = tempRoot.appendingPathComponent("wt/gone", isDirectory: true)

        var creating = adoptedEnv(site, checkout: gone, branch: "creating")
        creating.provisioned = false
        var settled = adoptedEnv(site, checkout: gone, branch: "settled")
        settled.settledAt = Date()
        let otherRepo = provisioned(WorktreeEnvService.descriptor(parent: site, repoRelPath: "wp-content/plugins/x",
                                                                  branch: "plugin", port: 8893, adopting: gone))
        let otherSite = adoptedEnv(other, checkout: gone, branch: "elsewhere")

        let plan = WorktreeSyncPlan.make(repo: watchedRepo(site), linkedWorktrees: [],
                                         envs: [creating, settled, otherRepo, otherSite], fileExists: { _ in true })
        XCTAssertEqual(plan.settle, [])
    }

    // MARK: - Repo discovery

    func testWatchesRepoFoldersOfActiveSitesOnly() async throws {
        let site = makeSite("blog")
        var archived = makeSite("old")
        archived.archivedAt = Date()
        for s in [site, archived] {
            try makeRepo(at: s.wordpressFolder.appendingPathComponent("wp-content", isDirectory: true))
        }
        // A `.git` file marks a linked worktree or a submodule.
        let plugin = site.wordpressFolder.appendingPathComponent("wp-content/plugins/linked", isDirectory: true)
        try FileManager.default.createDirectory(at: plugin, withIntermediateDirectories: true)
        try "gitdir: /elsewhere".write(to: plugin.appendingPathComponent(".git"), atomically: true, encoding: .utf8)

        let repos = await WatchedRepo.repos(of: [site, archived], git: GitService())
        XCTAssertEqual(repos.map(\.repoRelPath), ["wp-content"])
        XCTAssertEqual(repos.first?.siteID, site.id)
    }

    // MARK: - Watcher

    func testAdoptsWorktreesThatExistWhenWatchingStarts() async throws {
        let (repo, main) = try makeWatchedRepo()
        let existing = tempRoot.appendingPathComponent("wt/before", isDirectory: true)
        try git(["worktree", "add", "-q", "-b", "before", existing.path], in: main)

        let recorder = Recorder()
        let watcher = makeWatcher(recorder)
        await watcher.watch([repo])
        try await waitFor { await recorder.adopted == [existing.path] }
        await watcher.stop()
    }

    func testAdoptsWorktreeAddedWhileWatching() async throws {
        let (repo, main) = try makeWatchedRepo()
        let recorder = Recorder()
        let watcher = makeWatcher(recorder)
        await watcher.watch([repo])
        // The first worktree also creates `.git/worktrees/`.
        let first = tempRoot.appendingPathComponent("wt/first", isDirectory: true)
        try git(["worktree", "add", "-q", "-b", "first", first.path], in: main)
        try await waitFor { await recorder.adopted == [first.path] }

        await recorder.addEnv(adoptedEnv(makeSite("blog", id: repo.siteID), checkout: first, branch: "first"))
        let second = tempRoot.appendingPathComponent("wt/second", isDirectory: true)
        try git(["worktree", "add", "-q", "--detach", second.path], in: main)
        try await waitFor { await recorder.adopted == [first.path, second.path] }
        await watcher.stop()
    }

    func testSettlesEnvWhenItsWorktreeIsRemoved() async throws {
        let (repo, main) = try makeWatchedRepo()
        let checkout = tempRoot.appendingPathComponent("wt/feature", isDirectory: true)
        try git(["worktree", "add", "-q", "-b", "feature", checkout.path], in: main)
        let env = adoptedEnv(makeSite("blog", id: repo.siteID), checkout: checkout, branch: "feature")

        let recorder = Recorder()
        await recorder.addEnv(env)
        let watcher = makeWatcher(recorder)
        await watcher.watch([repo])
        // The last worktree going also removes `.git/worktrees/`.
        try git(["worktree", "remove", checkout.path], in: main)
        try await waitFor { await recorder.settled == [env.id] }
        let adopted = await recorder.adopted
        XCTAssertEqual(adopted, [])

        // The folder comes back with the next worktree, and is watched again.
        let next = tempRoot.appendingPathComponent("wt/next", isDirectory: true)
        try git(["worktree", "add", "-q", "-b", "next", next.path], in: main)
        try await waitFor { await recorder.adopted == [next.path] }
        await watcher.stop()
    }

    func testWaitsWhileTheRepoIsPaused() async throws {
        let (repo, main) = try makeWatchedRepo()
        let checkout = tempRoot.appendingPathComponent("wt/feature", isDirectory: true)
        try git(["worktree", "add", "-q", "-b", "feature", checkout.path], in: main)
        let env = adoptedEnv(makeSite("blog", id: repo.siteID), checkout: checkout, branch: "feature")

        let recorder = Recorder()
        await recorder.addEnv(env)
        await recorder.setPaused(true)
        let watcher = makeWatcher(recorder)
        await watcher.watch([repo])
        try git(["worktree", "remove", checkout.path], in: main)
        try await Task.sleep(for: .milliseconds(500))
        let settledWhilePaused = await recorder.settled
        XCTAssertEqual(settledWhilePaused, [])

        await recorder.setPaused(false)
        try await waitFor { await recorder.settled == [env.id] }
        await watcher.stop()
    }

    func testDoesNotRetryFailedAdoptWhileGitListsIt() async throws {
        let (repo, main) = try makeWatchedRepo()
        let broken = tempRoot.appendingPathComponent("wt/broken", isDirectory: true)
        try git(["worktree", "add", "-q", "-b", "broken", broken.path], in: main)

        let recorder = Recorder(adoptSucceeds: false)
        let watcher = makeWatcher(recorder)
        await watcher.watch([repo])
        try await waitFor { await recorder.adopted == [broken.path] }

        let other = tempRoot.appendingPathComponent("wt/other", isDirectory: true)
        try git(["worktree", "add", "-q", "-b", "other", other.path], in: main)
        try await waitFor { await recorder.adopted == [broken.path, other.path] }
        await watcher.stop()
    }

    func testStopsWatchingRepoDroppedFromTheList() async throws {
        let (repo, main) = try makeWatchedRepo()
        let recorder = Recorder()
        let watcher = makeWatcher(recorder)
        await watcher.watch([repo])
        await watcher.watch([])
        let watched = await watcher.watchedRepos
        XCTAssertTrue(watched.isEmpty)

        try git(["worktree", "add", "-q", "-b", "late", tempRoot.appendingPathComponent("wt/late").path], in: main)
        try await Task.sleep(for: .milliseconds(500))
        let adopted = await recorder.adopted
        XCTAssertEqual(adopted, [])
    }

    // MARK: - Helpers

    private actor Recorder {
        private(set) var adopted: [String] = []
        private(set) var settled: [UUID] = []
        private var envs: [WorktreeEnv] = []
        private var paused = false
        private let adoptSucceeds: Bool

        init(adoptSucceeds: Bool = true) { self.adoptSucceeds = adoptSucceeds }

        func addEnv(_ env: WorktreeEnv) { envs.append(env) }
        func currentEnvs() -> [WorktreeEnv] { envs }
        func adopt(_ url: URL) -> Bool {
            adopted.append(url.path)
            return adoptSucceeds
        }
        func settle(_ env: WorktreeEnv) { settled.append(env.id) }
        func setPaused(_ value: Bool) { paused = value }
        func isPaused() -> Bool { paused }
    }

    private func makeWatcher(_ recorder: Recorder) -> WorktreeWatcher {
        WorktreeWatcher(git: GitService(), debounce: .milliseconds(100), pausedRetry: .milliseconds(100), actions: .init(
            envs: { await recorder.currentEnvs() },
            adopt: { await recorder.adopt($0) },
            settle: { await recorder.settle($0) },
            paused: { _ in await recorder.isPaused() }))
    }

    private func waitFor(timeout: Duration = .seconds(5), _ condition: () async -> Bool,
                         file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTFail("condition not met in time", file: file, line: line)
    }

    private func makeSite(_ slug: String, id: UUID = UUID()) -> Site {
        Site(id: id, name: slug, slug: slug, path: tempRoot.appendingPathComponent(slug, isDirectory: true),
             port: 8881, imageTag: SiteRecipe.defaultWordPressImage)
    }

    private func watchedRepo(_ site: Site) -> WatchedRepo {
        WatchedRepo(mainCheckout: site.wordpressFolder.appendingPathComponent("wp-content", isDirectory: true),
                    siteID: site.id, repoRelPath: "wp-content")
    }

    private func adoptedEnv(_ site: Site, checkout: URL, branch: String) -> WorktreeEnv {
        provisioned(WorktreeEnvService.descriptor(parent: site, repoRelPath: "wp-content", branch: branch,
                                                  port: 8890, adopting: checkout))
    }

    private func provisioned(_ env: WorktreeEnv) -> WorktreeEnv {
        var env = env
        env.provisioned = true
        return env
    }

    private func makeWatchedRepo() throws -> (WatchedRepo, URL) {
        let site = makeSite("blog")
        let repo = watchedRepo(site)
        try makeRepo(at: repo.mainCheckout)
        return (repo, repo.mainCheckout)
    }

    private func makeRepo(at dir: URL) throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try "x".write(to: dir.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try git(["init", "-q", "-b", "main"], in: dir)
        try git(["-c", "user.email=t@t", "-c", "user.name=t", "add", "-A"], in: dir)
        try git(["-c", "user.email=t@t", "-c", "user.name=t", "commit", "-qm", "init"], in: dir)
    }

    private func git(_ args: [String], in dir: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", dir.path] + args
        let stderr = Pipe()
        process.standardError = stderr
        try process.run()
        process.waitUntilExit()
        let message = String(decoding: stderr.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        XCTAssertEqual(process.terminationStatus, 0, message)
    }
}
