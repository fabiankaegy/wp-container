import Foundation

/// A site repo whose linked worktrees get envs of their own.
public struct WatchedRepo: Sendable, Hashable {
    /// The repo's main checkout, the folder that holds `.git`.
    public let mainCheckout: URL
    public let siteID: UUID
    /// The repo's path relative to the site's `wordpress/` folder.
    public let repoRelPath: String

    public init(mainCheckout: URL, siteID: UUID, repoRelPath: String) {
        self.mainCheckout = mainCheckout
        self.siteID = siteID
        self.repoRelPath = repoRelPath
    }

    var gitDirectory: URL { mainCheckout.appendingPathComponent(".git", isDirectory: true) }
    var worktreesDirectory: URL { gitDirectory.appendingPathComponent("worktrees", isDirectory: true) }

    /// The repos of every site that is not archived. Only a repo with a `.git`
    /// folder counts: a `.git` file marks a submodule or a linked worktree,
    /// whose worktrees belong to another repo.
    public static func repos(of sites: [Site], git: GitService) async -> [WatchedRepo] {
        var found: [WatchedRepo] = []
        for site in sites where !site.isArchived {
            for repo in await git.repos(under: site.wordpressFolder) {
                var isDirectory: ObjCBool = false
                let dotGit = repo.absolutePath.appendingPathComponent(".git").path
                guard FileManager.default.fileExists(atPath: dotGit, isDirectory: &isDirectory),
                      isDirectory.boolValue,
                      WorktreeEnvService.isValidRepoRelPath(repo.relativePath) else { continue }
                found.append(WatchedRepo(mainCheckout: repo.absolutePath, siteID: site.id,
                                         repoRelPath: repo.relativePath))
            }
        }
        return found
    }
}

/// What to do after one look at a repo's worktrees.
public struct WorktreeSyncPlan: Sendable, Equatable {
    /// Linked worktrees with no env, to adopt.
    public var adopt: [URL] = []
    /// Active envs of the repo whose checkout is gone, to settle.
    public var settle: [WorktreeEnv] = []

    /// Compare the repo's linked worktrees with the envs in the store.
    ///
    /// - A linked worktree whose folder exists and that no env uses is adopted.
    /// - An env of this repo that is active and provisioned is settled when git
    ///   no longer lists its checkout, or the folder is gone. An env that is
    ///   still being created, or is already settled, is left alone.
    ///
    /// `linkedWorktrees` are the paths `git worktree list` gives, without the
    /// main checkout.
    public static func make(repo: WatchedRepo, linkedWorktrees: [String], envs: [WorktreeEnv],
                            fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }) -> WorktreeSyncPlan {
        var plan = WorktreeSyncPlan()
        let live = linkedWorktrees.filter(fileExists).map { URL(fileURLWithPath: $0, isDirectory: true) }
        let livePaths = Set(live.map(normalized))
        for checkout in live where WorktreeEnvService.env(forCheckoutPath: checkout, in: envs, exact: true) == nil {
            plan.adopt.append(checkout)
        }
        for env in envs where env.parentSiteID == repo.siteID && env.repoRelPath == repo.repoRelPath
            && env.provisioned && !env.isSettled && !livePaths.contains(normalized(env.worktreePath)) {
            plan.settle.append(env)
        }
        return plan
    }

    static func normalized(_ url: URL) -> String {
        url.resolvingSymlinksInPath().standardizedFileURL.path
    }
}

/// Watches the git worktrees of site repos and asks the app to adopt each new
/// linked worktree and to settle the env of each one that goes away.
///
/// Each repo is watched at `.git/worktrees/`, where git adds a folder per
/// `git worktree add` and removes it on `git worktree remove`. That folder
/// does not exist before the first worktree, so `.git/` is watched too, to see
/// it appear. A burst of events is coalesced into one look at the repo, which
/// reads `git worktree list`. Watching a repo starts with one look, so
/// worktrees made while the app was closed are found as well.
public actor WorktreeWatcher {
    /// What the watcher asks of its owner.
    public struct Actions: Sendable {
        /// The envs in the store, read fresh.
        public var envs: @Sendable () async -> [WorktreeEnv]
        /// Adopt the linked worktree at the URL. Return false when adoption
        /// failed: the watcher does not try that checkout again while git
        /// still lists it, or until the watcher starts again.
        public var adopt: @Sendable (URL) async -> Bool
        /// Settle the env, whose checkout is gone.
        public var settle: @Sendable (WorktreeEnv) async -> Void
        /// Whether looks at the repo wait, such as while its site moves: git
        /// then lists worktree paths that changed, and the store has the new
        /// ones. A look that waits is tried again after `pausedRetry`.
        public var paused: @Sendable (WatchedRepo) async -> Bool

        public init(envs: @escaping @Sendable () async -> [WorktreeEnv],
                    adopt: @escaping @Sendable (URL) async -> Bool,
                    settle: @escaping @Sendable (WorktreeEnv) async -> Void,
                    paused: @escaping @Sendable (WatchedRepo) async -> Bool = { _ in false }) {
            self.envs = envs
            self.adopt = adopt
            self.settle = settle
            self.paused = paused
        }
    }

    private final class Sources {
        var gitDirectory: DispatchSourceFileSystemObject?
        var worktreesDirectory: DispatchSourceFileSystemObject?

        func cancel() {
            gitDirectory?.cancel()
            worktreesDirectory?.cancel()
        }
    }

    private let git: GitService
    private let debounce: Duration
    private let pausedRetry: Duration
    private let actions: Actions
    private let queue = DispatchQueue(label: "wp-container.worktree-watcher")

    private var sources: [WatchedRepo: Sources] = [:]
    private var pendingLooks: [WatchedRepo: Task<Void, Never>] = [:]
    /// Checkouts with an adopt in flight: one adopt per checkout at a time.
    private var adopting: Set<String> = []
    /// Per repo, the checkouts whose adopt failed. One is tried again once git
    /// stopped listing it, and when the repo is watched anew.
    private var failed: [WatchedRepo: Set<String>] = [:]
    /// Envs with a settle in flight.
    private var settling: Set<UUID> = []

    public init(git: GitService, debounce: Duration = .seconds(1), pausedRetry: Duration = .seconds(1),
                actions: Actions) {
        self.git = git
        self.debounce = debounce
        self.pausedRetry = pausedRetry
        self.actions = actions
    }

    /// Watch exactly `repos`. A repo that was not watched before is looked at
    /// once now; a repo no longer in the list stops being watched.
    public func watch(_ repos: [WatchedRepo]) {
        let wanted = Set(repos)
        for repo in sources.keys where !wanted.contains(repo) {
            unwatch(repo)
        }
        for repo in wanted where sources[repo] == nil {
            sources[repo] = Sources()
            installSources(for: repo)
            scheduleLook(at: repo, after: .zero)
        }
    }

    /// Stop watching every repo.
    public func stop() {
        for repo in sources.keys { unwatch(repo) }
    }

    /// The repos being watched.
    public var watchedRepos: Set<WatchedRepo> { Set(sources.keys) }

    private func unwatch(_ repo: WatchedRepo) {
        sources.removeValue(forKey: repo)?.cancel()
        pendingLooks.removeValue(forKey: repo)?.cancel()
        failed.removeValue(forKey: repo)
    }

    // MARK: - File events

    /// Watch `.git/`, and `.git/worktrees/` when it exists.
    private func installSources(for repo: WatchedRepo) {
        guard let entry = sources[repo] else { return }
        if entry.gitDirectory == nil {
            entry.gitDirectory = makeSource(at: repo.gitDirectory) { [weak self] folderGone in
                Task { await self?.gitDirectoryChanged(repo, folderGone: folderGone) }
            }
        }
        if entry.worktreesDirectory == nil {
            entry.worktreesDirectory = makeSource(at: repo.worktreesDirectory) { [weak self] folderGone in
                Task { await self?.worktreesDirectoryChanged(repo, folderGone: folderGone) }
            }
        }
    }

    private func makeSource(at directory: URL,
                            onEvent: @escaping @Sendable (_ folderGone: Bool) -> Void) -> DispatchSourceFileSystemObject? {
        let fd = open(directory.path, O_EVTONLY)
        guard fd >= 0 else { return nil }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd, eventMask: [.write, .link, .rename, .delete], queue: queue)
        source.setEventHandler { [unowned source] in
            let flags = source.data
            onEvent(flags.contains(.delete) || flags.contains(.rename))
        }
        source.setCancelHandler { close(fd) }
        source.resume()
        return source
    }

    /// Any git command can write to `.git/`, so an event there only matters
    /// when it made `.git/worktrees/` appear. When `.git/` itself goes, the
    /// repo stops being watched, and the next `watch` call with it starts anew.
    private func gitDirectoryChanged(_ repo: WatchedRepo, folderGone: Bool) {
        if folderGone { return unwatch(repo) }
        guard let entry = sources[repo], entry.worktreesDirectory == nil,
              FileManager.default.fileExists(atPath: repo.worktreesDirectory.path) else { return }
        installSources(for: repo)
        scheduleLook(at: repo, after: debounce)
    }

    /// git removes `.git/worktrees/` with the last worktree. Drop that watch
    /// then; the `.git/` watch sees the folder come back.
    private func worktreesDirectoryChanged(_ repo: WatchedRepo, folderGone: Bool) {
        guard let entry = sources[repo] else { return }
        if folderGone {
            entry.worktreesDirectory?.cancel()
            entry.worktreesDirectory = nil
            installSources(for: repo)
        }
        scheduleLook(at: repo, after: debounce)
    }

    // MARK: - Looking at a repo

    private func scheduleLook(at repo: WatchedRepo, after delay: Duration) {
        pendingLooks[repo]?.cancel()
        pendingLooks[repo] = Task { [weak self] in
            if delay > .zero {
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled else { return }
            }
            await self?.look(at: repo)
        }
    }

    /// Compare the repo's worktrees with the store, then start each adopt and
    /// settle the plan asks for. A repo git cannot read is skipped, so a
    /// failing `git` never settles every env of the repo. A paused repo is
    /// looked at again later.
    func look(at repo: WatchedRepo) async {
        guard sources[repo] != nil else { return }
        if await actions.paused(repo) {
            if sources[repo] != nil { scheduleLook(at: repo, after: pausedRetry) }
            return
        }
        guard sources[repo] != nil,
              let paths = try? await git.worktreePaths(repo: repo.mainCheckout), !paths.isEmpty else { return }
        let envs = await actions.envs()
        guard sources[repo] != nil else { return }
        let linked = Array(paths.dropFirst())
        let plan = WorktreeSyncPlan.make(repo: repo, linkedWorktrees: linked, envs: envs)
        // A move that started during the reads makes the plan wrong.
        if !plan.settle.isEmpty || !plan.adopt.isEmpty, await actions.paused(repo) {
            if sources[repo] != nil { scheduleLook(at: repo, after: pausedRetry) }
            return
        }
        let listed = Set(linked.map { WorktreeSyncPlan.normalized(URL(fileURLWithPath: $0, isDirectory: true)) })
        failed[repo] = failed[repo]?.intersection(listed)

        for checkout in plan.adopt {
            let key = WorktreeSyncPlan.normalized(checkout)
            guard !adopting.contains(key), failed[repo]?.contains(key) != true else { continue }
            adopting.insert(key)
            let adopt = actions.adopt
            Task { [weak self] in
                let ok = await adopt(checkout)
                await self?.finishAdopt(key, ok: ok, repo: repo)
            }
        }
        for env in plan.settle where !settling.contains(env.id) {
            settling.insert(env.id)
            let settle = actions.settle
            Task { [weak self] in
                await settle(env)
                await self?.finishSettle(env.id)
            }
        }
    }

    private func finishAdopt(_ key: String, ok: Bool, repo: WatchedRepo) {
        adopting.remove(key)
        if !ok, sources[repo] != nil { failed[repo, default: []].insert(key) }
    }

    private func finishSettle(_ id: UUID) {
        settling.remove(id)
    }
}
