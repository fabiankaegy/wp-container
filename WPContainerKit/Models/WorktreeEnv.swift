import Foundation

/// A disposable clone of a parent site bound to a git worktree of one repo
/// inside it. See PLAN.md §2b.
public struct WorktreeEnv: Identifiable, Codable, Sendable, Hashable {
    public let id: UUID
    public var parentSiteID: UUID
    /// Parent site slug (used for the `dev.wpcontainer.site` reconciliation label).
    public var parentSlug: String
    /// `<site-slug>-wt-<branch-slug>` — basis for container names and the
    /// `dev.wpcontainer.env` label.
    public var envSlug: String
    /// Repo path relative to `wordpress/`, e.g. `wp-content/plugins/my-plugin`.
    public var repoRelPath: String
    public var branch: String
    /// Git worktree checkout: `<site>/.worktrees/<branch-slug>/`, or wherever
    /// another tool put it for an adopted env (see `adoptedWorktree`).
    public var worktreePath: URL
    /// Cloned site+db root: `<site>/.envs/<branch-slug>/`.
    public var envPath: URL
    public var port: Int
    public var imageTag: String
    /// Inherited from the parent site at creation, like `imageTag`.
    public var webServer: WebServer
    /// Inherited from the parent site at creation. Selects nginx's
    /// subdirectory-multisite rewrites; Apache reads the cloned `.htaccess`.
    public var networkType: NetworkType
    public var createdAt: Date
    public var provisioned: Bool
    /// Inherited from the parent site at creation (PLAN.md §2c): the env runs its
    /// own Xdebug image / Elasticsearch sidecar when the parent has them enabled.
    public var xdebugEnabled: Bool
    public var elasticsearchEnabled: Bool
    /// Inherited from the parent site (issue #10): the env runs its own Mailpit
    /// container when the parent has it enabled, catching its mail separately.
    public var mailpitEnabled: Bool
    /// The env's own auto-allocated Mailpit web-UI port (issue #10).
    public var mailpitPort: Int?
    /// Inherited from the parent site: the env runs its own Redis container.
    public var redisEnabled: Bool
    /// Inherited per-site resource caps (issue #11); nil = `container` defaults.
    public var cpuLimit: Int?
    public var memoryLimitMB: Int?
    /// Optional per-env auto-stop-when-idle timeout in minutes (issue #16).
    /// nil = the built-in default (`IdlePolicy.defaultEnvMinutes`, 180 minutes —
    /// envs are the many-of-them case this exists for, and the proxy owns their
    /// port so every request to them is observed); 0 = explicitly off;
    /// > 0 = stop after that many idle minutes. Deliberately NOT inherited from
    /// the parent site, whose own default is off. A freshly created env that is
    /// still `nil` (on the default) is additionally exempt from idle-stop for
    /// its first `IdlePolicy.envCreationGraceMinutes`, measured from
    /// `createdAt` — an EXPLICIT value here (this field non-nil) always wins
    /// over that grace period too, see `IdlePolicy.isExemptFromIdleStop`.
    public var idleStopMinutes: Int?
    /// Last time any process observed deliberate use of this env (issue #16) —
    /// wp-cli, an MCP tool call, a magic-login link, or an explicit start. This is
    /// what makes idle tracking usable for an AGENT-driven env, whose whole
    /// workflow can happen over wp-cli and MCP without a single proxied request.
    public var lastActivityAt: Date?
    /// Public-sharing settings; nil until sharing has been configured.
    public var share: ShareSettings?
    /// Whether this env lives as an extra SCHEMA on the parent site's MariaDB
    /// container instead of running one of its own (issue #17). The default for
    /// newly created envs; `--isolated-db` opts out. Records written before
    /// issue #17 decode as `false`, so they keep their dedicated container.
    ///
    /// INVARIANT: only ever true together with a non-nil `databaseSchema` — both
    /// the memberwise init and `init(from:)` normalize it, so the derived
    /// `databaseName` can never silently fall back to the parent's `wordpress`
    /// schema (the one genuinely corrupting failure mode here).
    public private(set) var sharedDatabase: Bool
    /// The persisted `wpc_*` schema this env owns on the parent's server, or nil
    /// when the env has its own DB container. PERSISTED, never recomputed from
    /// the slug at use time (issue #17).
    public private(set) var databaseSchema: String?
    /// Whether this env's database has been migrated onto its domain URL
    /// (`domainURL`, routed by the proxy by Host) rather than its loopback port.
    /// Set by `WorktreeEnvService.create` and `worktree fix-urls` after a
    /// successful migration. Records written before env domains decode as
    /// `false`, so an existing env keeps advertising the IP URL its database
    /// actually holds until `fix-urls` moves it.
    public var usesDomainURL: Bool
    /// The scheme the env was migrated onto — the parent's `httpsEnabled` at
    /// migration time. Persisted rather than read live from the parent because
    /// it describes what is in the env's database, which doesn't change when
    /// the parent toggles HTTPS later.
    public var httpsEnabled: Bool
    /// When the env was settled: stopped and parked with its data kept, its
    /// ports released for reuse, and its routes dropped from the proxy. nil
    /// while active. Restoring clears it and re-acquires a port. See
    /// `EnvSettlement` for the suggestion and auto-purge windows.
    public var settledAt: Date?
    /// The parent site's mounts at creation (`Site.mounts`), so the env sees the
    /// same mounted plugins, themes, and folders.
    public var inheritedMounts: [Mount]
    /// True when the checkout was created by another tool (e.g. T3 Code) and
    /// handed over with `worktree adopt`. That tool owns the checkout, so
    /// wp-container never removes it: deleting the env, rolling back a failed
    /// create, and the settled-env purge all leave it on disk.
    public var adoptedWorktree: Bool

    /// Runtime-derived; NOT persisted.
    public var status: SiteStatus = .stopped

    private enum CodingKeys: String, CodingKey {
        case id, parentSiteID, parentSlug, envSlug, repoRelPath, branch,
             worktreePath, envPath, port, imageTag, webServer, networkType, createdAt, provisioned,
             xdebugEnabled, elasticsearchEnabled, cpuLimit, memoryLimitMB,
             idleStopMinutes, lastActivityAt,
             mailpitEnabled, mailpitPort, redisEnabled, sharedDatabase, databaseSchema,
             usesDomainURL, httpsEnabled, settledAt, inheritedMounts, adoptedWorktree, share
    }

    public init(
        id: UUID = UUID(),
        parentSiteID: UUID,
        parentSlug: String,
        envSlug: String,
        repoRelPath: String,
        branch: String,
        worktreePath: URL,
        envPath: URL,
        port: Int,
        imageTag: String,
        webServer: WebServer = .apache,
        networkType: NetworkType = .none,
        createdAt: Date = Date(),
        provisioned: Bool = false,
        xdebugEnabled: Bool = false,
        elasticsearchEnabled: Bool = false,
        mailpitEnabled: Bool = false,
        mailpitPort: Int? = nil,
        redisEnabled: Bool = false,
        cpuLimit: Int? = nil,
        memoryLimitMB: Int? = nil,
        idleStopMinutes: Int? = nil,
        lastActivityAt: Date? = nil,
        sharedDatabase: Bool = false,
        databaseSchema: String? = nil,
        usesDomainURL: Bool = false,
        httpsEnabled: Bool = false,
        settledAt: Date? = nil,
        inheritedMounts: [Mount] = [],
        adoptedWorktree: Bool = false,
        share: ShareSettings? = nil,
        status: SiteStatus = .stopped
    ) {
        self.id = id
        self.parentSiteID = parentSiteID
        self.parentSlug = parentSlug
        self.envSlug = envSlug
        self.repoRelPath = repoRelPath
        self.branch = branch
        self.worktreePath = worktreePath
        self.envPath = envPath
        self.port = port
        self.imageTag = imageTag
        self.webServer = webServer
        self.networkType = networkType
        self.createdAt = createdAt
        self.provisioned = provisioned
        self.xdebugEnabled = xdebugEnabled
        self.elasticsearchEnabled = elasticsearchEnabled
        self.mailpitEnabled = mailpitEnabled
        self.mailpitPort = mailpitPort
        self.redisEnabled = redisEnabled
        self.cpuLimit = cpuLimit
        self.memoryLimitMB = memoryLimitMB
        self.idleStopMinutes = idleStopMinutes
        self.lastActivityAt = lastActivityAt
        // Enforce the shared-DB invariant at the only two entry points.
        self.databaseSchema = databaseSchema
        self.sharedDatabase = sharedDatabase && databaseSchema != nil
        self.usesDomainURL = usesDomainURL
        self.httpsEnabled = httpsEnabled
        self.inheritedMounts = inheritedMounts
        self.adoptedWorktree = adoptedWorktree
        self.settledAt = settledAt
        self.share = share
        self.status = status
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(UUID.self, forKey: .id)
        self.parentSiteID = try c.decode(UUID.self, forKey: .parentSiteID)
        self.parentSlug = try c.decode(String.self, forKey: .parentSlug)
        self.envSlug = try c.decode(String.self, forKey: .envSlug)
        self.repoRelPath = try c.decode(String.self, forKey: .repoRelPath)
        self.branch = try c.decode(String.self, forKey: .branch)
        self.worktreePath = try c.decode(URL.self, forKey: .worktreePath)
        self.envPath = try c.decode(URL.self, forKey: .envPath)
        self.port = try c.decode(Int.self, forKey: .port)
        self.imageTag = try c.decode(String.self, forKey: .imageTag)
        // Absent in envs written before the web server choice: those envs run Apache.
        self.webServer = (try? c.decodeIfPresent(WebServer.self, forKey: .webServer)) ?? .apache
        self.networkType = (try? c.decodeIfPresent(NetworkType.self, forKey: .networkType)) ?? .none
        self.createdAt = try c.decode(Date.self, forKey: .createdAt)
        self.provisioned = (try? c.decode(Bool.self, forKey: .provisioned)) ?? false
        // Absent in envs written before §2c.
        self.xdebugEnabled = (try? c.decode(Bool.self, forKey: .xdebugEnabled)) ?? false
        self.elasticsearchEnabled = (try? c.decode(Bool.self, forKey: .elasticsearchEnabled)) ?? false
        // Absent in envs written before issue #10.
        self.mailpitEnabled = (try? c.decode(Bool.self, forKey: .mailpitEnabled)) ?? false
        self.mailpitPort = try? c.decodeIfPresent(Int.self, forKey: .mailpitPort)
        self.redisEnabled = (try? c.decode(Bool.self, forKey: .redisEnabled)) ?? false
        // Absent in envs written before issue #11.
        self.cpuLimit = try? c.decodeIfPresent(Int.self, forKey: .cpuLimit)
        self.memoryLimitMB = try? c.decodeIfPresent(Int.self, forKey: .memoryLimitMB)
        // Absent in envs written before issue #16 — nil means "use the default",
        // which for an env is 180 minutes (see `IdlePolicy`). Safe for an existing
        // record: an env's advertised URL now runs through the proxy, so the idle
        // clock sees browser traffic to it, and the next request wakes it.
        self.idleStopMinutes = try? c.decodeIfPresent(Int.self, forKey: .idleStopMinutes)
        self.lastActivityAt = try? c.decodeIfPresent(Date.self, forKey: .lastActivityAt)
        // Absent in envs written before site sharing.
        self.share = try? c.decodeIfPresent(ShareSettings.self, forKey: .share)
        // Absent in envs written before issue #17 — they keep their own DB
        // container, so the default MUST be false/nil.
        let schema = try? c.decodeIfPresent(String.self, forKey: .databaseSchema)
        self.databaseSchema = schema
        self.sharedDatabase = ((try? c.decode(Bool.self, forKey: .sharedDatabase)) ?? false) && schema != nil
        // Absent in envs written before env domains — their database still
        // holds `127.0.0.1:<port>`, so they must keep advertising it.
        self.usesDomainURL = (try? c.decode(Bool.self, forKey: .usesDomainURL)) ?? false
        self.httpsEnabled = (try? c.decode(Bool.self, forKey: .httpsEnabled)) ?? false
        // Absent in envs written before site mounts.
        self.inheritedMounts = ((try? c.decodeIfPresent([Mount].self, forKey: .inheritedMounts)) ?? []) ?? []
        // Absent in envs written before settling: they are active.
        self.settledAt = try? c.decodeIfPresent(Date.self, forKey: .settledAt)
        // Absent in envs written before `worktree adopt`: wp-container made their checkout.
        self.adoptedWorktree = (try? c.decode(Bool.self, forKey: .adoptedWorktree)) ?? false
    }

    // MARK: - Settling

    public var isSettled: Bool { settledAt != nil }

    /// The last time the env was used: its latest activity stamp (wp-cli, MCP,
    /// magic login, explicit starts, and browser traffic the proxy saw), or its
    /// creation when it has none.
    public var lastUsedAt: Date {
        guard let lastActivityAt, lastActivityAt > createdAt else { return createdAt }
        return lastActivityAt
    }

    public var wordpressFolder: URL { envPath.appendingPathComponent("wordpress", isDirectory: true) }
    /// Where an ISOLATED env's mariadb data directory lives. A shared-database
    /// env never materializes this folder (issue #17) — `SiteFolders.ensure`
    /// skips it, and `SiteRecipe.runDatabaseArgs` is never called for the env.
    public var databaseFolder: URL { envPath.appendingPathComponent("database", isDirectory: true) }

    // MARK: - URLs

    /// The env's proxy hostname. Everything that names the env by host — proxy
    /// routes, cert SANs, `loopbackHosts`, `domainURL` — derives from this.
    public var domainHost: String { SiteURL.envHost(envSlug: envSlug) }
    /// `http(s)://<domainHost>`, whether or not the env has been migrated onto it.
    public var domainURL: URL { SiteURL.env(host: domainHost, https: httpsEnabled) }
    /// The URL the env is advertised at (app, CLI, MCP, magic login): its domain
    /// once migrated, else the loopback-port URL its database still holds.
    /// `localURL` stays the `http://127.0.0.1:<port>` form either way.
    public var url: URL { usesDomainURL ? domainURL : localURL }
    /// WP Admin on `url`. Shadows `RunnableInstance.adminURL` (the loopback-port
    /// form) for concrete `WorktreeEnv` values.
    public var adminURL: URL { url.appendingPathComponent("wp-admin") }

    /// `container` accepts IDs (container names) of at most 63 characters.
    public static let maxContainerNameLength = 63

    /// The longest env slug that still fits in `wpc-<envSlug>-<suffix>` for
    /// the longest container suffix (wp, db, and each sidecar).
    public static var maxEnvSlugLength: Int {
        let suffixes = ["wp", "db"] + SidecarAddons.all.map(\.containerSuffix)
        let longest = suffixes.map(\.count).max() ?? 0
        return maxContainerNameLength - "wpc-".count - "-".count - longest
    }

    /// Compose the env slug from a parent slug + branch slug. A slug longer
    /// than `maxEnvSlugLength` is truncated and suffixed with `-<6-hex>`, a
    /// STABLE hash of the full slug, so two long slugs sharing a prefix can't
    /// collide.
    public static func makeSlug(parentSlug: String, branch: String) -> String {
        let full = "\(parentSlug)-wt-\(Slug.make(branch))"
        guard full.count > maxEnvSlugLength else { return full }
        let hash = shortHash(full)
        var head = String(full.prefix(maxEnvSlugLength - hash.count - 1)) // "-" + hash
        // Avoid a doubled "--" before the hash.
        while head.hasSuffix("-") { head.removeLast() }
        return head + "-" + hash
    }

    /// Bind this env to `schema` on its parent site's DB server (issue #17), the
    /// only way to flip `sharedDatabase` on. Called once by
    /// `WorktreeEnvService.create` BEFORE the containers start, so the record the
    /// caller persists already carries the chosen schema. Refuses a name that
    /// isn't one of ours, keeping the invariant unbreakable from the outside.
    public mutating func adoptSharedDatabase(schema: String) {
        guard Self.isManagedSchemaName(schema) else { return }
        databaseSchema = schema
        sharedDatabase = true
    }

    // MARK: - Shared-database schema naming (issue #17)

    /// MySQL's identifier length cap.
    public static let maxSchemaNameLength = 64
    /// Prefix every managed env schema carries. The `DROP DATABASE` guard keys
    /// off it, so it must never be empty.
    public static let schemaPrefix = "wpc_"

    /// The schema name for a shared-database env: `wpc_` + the env slug with
    /// dashes turned into underscores. When that exceeds MySQL's 64-char
    /// identifier cap it is truncated and suffixed with `_<6-hex>`, a STABLE
    /// hash of the full env slug, so two long slugs sharing a prefix can't
    /// collide. Result is always ≤ 64 chars.
    ///
    /// Call this ONCE, at creation, and persist the result (`databaseSchema`) —
    /// never recompute it from the slug at use time.
    public static func schemaName(forEnvSlug slug: String) -> String {
        let sanitized = String(slug.map { ch in
            (ch.isASCII && (ch.isLetter || ch.isNumber)) ? ch : Character("_")
        })
        let full = schemaPrefix + sanitized
        guard full.count > maxSchemaNameLength else { return full }
        let hash = shortHash(slug)
        let keep = maxSchemaNameLength - hash.count - 1 // "_" + hash
        return String(full.prefix(keep)) + "_" + hash
    }

    /// Whether a name is one of OUR managed env schemas — the blast-radius guard
    /// in front of every `DROP DATABASE` (never `wordpress`, never a sibling
    /// site's anything). Prefix + charset + length, all three.
    public static func isManagedSchemaName(_ name: String) -> Bool {
        guard name.hasPrefix(schemaPrefix), name.count > schemaPrefix.count,
              name.count <= maxSchemaNameLength else { return false }
        return name.allSatisfy { ($0.isASCII && ($0.isLetter || $0.isNumber)) || $0 == "_" }
    }

    /// Six lowercase hex digits of `stableHash`, zero-padded — the suffix that
    /// keeps truncated names (schemas, DNS labels) unique.
    static func shortHash(_ s: String) -> String {
        // Built by hand rather than `String(format: "%06x", …)`: `%x` reads only
        // 32 bits off the vararg list, so feeding it a UInt64 is a trap.
        let digits = String(stableHash(s) & 0xFF_FFFF, radix: 16)
        return String(repeating: "0", count: max(0, 6 - digits.count)) + digits
    }

    /// FNV-1a (64-bit). Deterministic across processes and releases — Swift's
    /// `Hasher` is per-process seeded and therefore unusable for a name that
    /// gets written to disk.
    static func stableHash(_ s: String) -> UInt64 {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in s.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return hash
    }
}

extension WorktreeEnv: RunnableInstance {
    public var instanceID: UUID { id }
    public var containerSlug: String { envSlug }
    public var siteSlug: String { parentSlug }
    public var envLabel: String? { envSlug }
    public var displayName: String { branch }
    public var isProvisioned: Bool { provisioned }
    /// A shared-database env talks to the PARENT site's DB container (issue #17).
    public var dbContainerName: String {
        sharedDatabase ? "wpc-\(parentSlug)-db" : "wpc-\(envSlug)-db"
    }
    /// The env's own schema on the shared server, or the plain `wordpress`
    /// schema on its own server. The `sharedDatabase`/`databaseSchema` invariant
    /// makes the `??` unreachable.
    public var databaseName: String {
        sharedDatabase ? (databaseSchema ?? SiteRecipe.dbName) : SiteRecipe.dbName
    }
    /// A shared-database env must never create, stop or delete the container it
    /// borrows from its parent.
    public var ownsDatabaseContainer: Bool { !sharedDatabase }
    /// The worktree checkout shadows the primary checkout inside the env container.
    /// Mount construction is isolated in `SiteRecipe` so integration can adjust it.
    /// The parent's mounts first, then the checkout, which shadows its repo path.
    public var extraMounts: [Mount] {
        inheritedMounts + [SiteRecipe.shadowMount(worktreePath: worktreePath, repoRelPath: repoRelPath)]
    }
    /// The env's proxy hostname, so WordPress loopback requests (wp-cron, Site
    /// Health, REST self-calls) to its domain URL reach the host proxy.
    public var loopbackHosts: [String] { [domainHost] }
    /// An env's wp container does NOT publish a host port (issue #16
    /// follow-through). The reverse proxy binds `127.0.0.1:<port>` for it and
    /// relays to the container's vmnet IP; the env's domain URL reaches the same
    /// container through the proxy's 443/80 listeners, routed by Host. Either
    /// way every request is proxied, which is what makes the env idle-trackable
    /// and wakeable. See `publishesPort`.
    public var publishesPort: Bool { false }
}
