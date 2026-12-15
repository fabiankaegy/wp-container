import Foundation

/// The cross-process lock that keeps a site still while `SiteMover` moves its
/// folder.
///
/// The mover holds `.exclusive` on `move-<site slug>.lock` from before the
/// stop until the store, the git links and the shims have the new path. Each
/// start of the site or one of its envs, and each env creation, holds
/// `.shared` for its whole duration. So a start never runs while the folder
/// moves, and a move never begins during a start. The proxy and the worktree
/// watcher check the lock and wait while a move holds it.
///
/// The kernel drops the lock when the process that holds it ends, so a crash
/// during a move does not keep the site locked.
public enum SiteMoveLock {
    /// `~/Library/Application Support/WPContainer/move-<site slug>.lock`. The
    /// key is the slug because the proxy routes know the slug, not the ID. A
    /// slug never changes.
    public static func url(forSite slug: String) -> URL {
        DatabaseLifecycleLock.folder.appendingPathComponent("move-\(sanitize(slug)).lock")
    }

    /// How long a move waits for the starts and env creations in progress.
    /// Past it, the move is refused as busy.
    public static let moveTimeout: Duration = .seconds(3)

    /// The exclusive lock for a move of the site. nil when a start, an env
    /// creation or another move holds the lock after `moveTimeout`, or when the
    /// lock file cannot be opened.
    public static func acquireForMove(siteSlug: String) async -> FileLock? {
        await FileLock.acquire(at: url(forSite: siteSlug), mode: .exclusive, timeout: moveTimeout)
    }

    /// The shared lock for a start or an env creation of the site or one of its
    /// envs. Throws `SiteMover.Failure.moving` while a move holds the lock.
    /// Returns nil when the lock file cannot be opened: the start then goes
    /// ahead without the lock, as it does without its start lock.
    public static func acquireForStart(siteSlug: String) throws -> FileLock? {
        switch FileLock.attempt(at: url(forSite: siteSlug), mode: .shared) {
        case .acquired(let lock): return lock
        case .contended: throw SiteMover.Failure.moving(siteSlug)
        case .unavailable: return nil
        }
    }

    /// Whether a move of the site is in progress.
    public static func isMoving(siteSlug: String) -> Bool {
        switch FileLock.attempt(at: url(forSite: siteSlug), mode: .shared) {
        case .acquired(let lock):
            lock.release()
            return false
        case .contended: return true
        case .unavailable: return false
        }
    }

    private static func sanitize(_ slug: String) -> String {
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
        let cleaned = String(slug.map { allowed.contains($0) ? $0 : "-" })
        return cleaned.isEmpty ? "unnamed" : cleaned
    }
}
