import Foundation

/// Why `EnvCreator.create` stopped before the creation flow ran.
public enum EnvCreationError: Error, Sendable, CustomStringConvertible {
    /// No port was free for the env.
    case noFreePort
    /// Another process reserved an env for this checkout between the caller's
    /// lookup and the reservation.
    case checkoutTaken(String)

    public var description: String {
        switch self {
        case .noFreePort: return "No free port available."
        case .checkoutTaken(let path): return "Another environment already uses the checkout at \(path)."
        }
    }
}

/// Reserves, creates and persists a worktree env, for the CLI's `worktree
/// create` and `worktree adopt` and for the app's worktree watcher.
public struct EnvCreator: Sendable {
    private let persistence: StorePersistence
    private let worktrees: WorktreeEnvService

    public init(persistence: StorePersistence, worktrees: WorktreeEnvService) {
        self.persistence = persistence
        self.worktrees = worktrees
    }

    /// Reserve a port and the env record in one locked store write, run the
    /// creation flow, and store the result. On failure the reserved record, and
    /// with it the port, is released. `adopting` is an existing checkout to use;
    /// the reservation refuses it when another env already uses that checkout.
    /// `onReserved` runs once the record is in the store, before creation starts.
    public func create(parent: Site, parentIsRunning: Bool, repoRelPath: String, branch: String,
                       from: String?, provision: Bool, isolatedDB: Bool, adopting: URL? = nil,
                       onReserved: @Sendable (WorktreeEnv) async -> Void = { _ in }) async throws -> WorktreeEnv {
        guard let (_, reservation, _) = try await persistence.allocatePort(reserve: { port, store -> WorktreeEnv? in
            if let adopting, WorktreeEnvService.env(forCheckoutPath: adopting, in: store.envs, exact: true) != nil {
                return nil
            }
            return WorktreeEnvService.reservedDescriptor(parent: parent, repoRelPath: repoRelPath, branch: branch,
                                                         port: port, adopting: adopting, into: &store)
        }) else { throw EnvCreationError.noFreePort }
        guard let reserved = reservation else {
            throw EnvCreationError.checkoutTaken(adopting?.path ?? "")
        }
        await onReserved(reserved)

        do {
            let outcome = try await worktrees.create(parent: parent, parentIsRunning: parentIsRunning,
                                                     repoRelPath: repoRelPath, branch: branch, from: from,
                                                     port: reserved.port, reserved: reserved,
                                                     provision: provision, isolatedDB: isolatedDB)
            let env = outcome.env
            let reaped = outcome.reapedSchemas
            _ = try await persistence.mutate { store in
                store.envs.removeAll { $0.id == env.id }
                store.envs.append(env)
                // Clear only the tombstones whose DROP succeeded (#17). A drop
                // that failed keeps its reminder for the next create.
                if !reaped.isEmpty, let i = store.sites.firstIndex(where: { $0.id == parent.id }) {
                    store.sites[i].pendingSchemaDrops.removeAll { reaped.contains($0) }
                }
            }
            return env
        } catch {
            _ = try? await persistence.mutate { store in
                store.envs.removeAll { $0.id == reserved.id }
            }
            throw error
        }
    }
}

/// Maps a path to the worktree env that `worktree adopt` would give it.
public enum WorktreeAdoption {
    /// What adopting a path means, given the store as it is now.
    public enum Target: Sendable {
        /// The path is not inside a git checkout.
        case notInCheckout(URL)
        /// An env already uses this checkout.
        case existing(WorktreeEnv)
        /// No site contains the checkout's main repo.
        case unmatched(mainCheckout: URL)
        /// The checkout is a repo's main checkout, not a linked worktree.
        case mainCheckout(URL)
        /// A linked worktree with no env yet: create one with these values.
        case new(parent: Site, repoRelPath: String, checkout: URL, branch: String)
    }

    /// Find the checkout that contains `path`, and what adopting it means. An
    /// env that already uses the checkout wins over every other answer. A
    /// detached checkout gets its folder name as its branch label.
    public static func target(for path: URL, in envelope: StoreEnvelope, git: GitService) async -> Target {
        guard let location = try? await git.checkoutLocation(of: path) else { return .notInCheckout(path) }
        if let existing = WorktreeEnvService.env(forCheckoutPath: location.topLevel, in: envelope.envs, exact: true) {
            return .existing(existing)
        }
        guard let (parent, repoRelPath) = WorktreeEnvService.adoptionParent(
            mainCheckout: location.mainCheckout, sites: envelope.sites) else {
            return .unmatched(mainCheckout: location.mainCheckout)
        }
        guard location.isLinkedWorktree else { return .mainCheckout(location.topLevel) }
        var branch = (try? await git.currentBranch(repo: location.topLevel)) ?? "HEAD"
        if branch == "HEAD" { branch = location.topLevel.lastPathComponent }
        return .new(parent: parent, repoRelPath: repoRelPath, checkout: location.topLevel, branch: branch)
    }
}
