import Foundation

/// Generates the per-site `wp` shim, the interactive wp-cli Terminal command
/// (PLAN.md §2e), and the global `wp` smart router (§2e follow-up: plain `wp`
/// anywhere inside a site's `wordpress/` tree runs the containerized wp-cli).
///
/// All three share one containerized invocation: a one-shot `wordpress:cli`
/// container sharing the site's `wordpress/` mount + DB env, with the current
/// directory mapped to a matching `-w /var/www/html/<subpath>` workdir so
/// path-relative commands (scaffold, `plugin`, …) land where the user expects.
/// TTY is added only when stdout is a terminal; stdin is always attached so
/// piping works.
///
/// Each invocation also mounts the instance's `php/` overrides folder and passes
/// every sidecar's env vars (`SidecarAddons`), so wp-cli loads the same managed
/// runtime handlers as the wp container. A sidecar that isn't running yields an
/// empty value, which the handlers treat as "not wired".
public enum WPCLIShim {
    public static let containerBinary = ContainerCLI.defaultBinaryPath
    public static let cliPath = "/usr/local/bin/wp-container"
    /// Dedicated dir the global router lives in. Under the app's per-user data
    /// dir (`~/Library/Application Support/WPContainer/bin`) — NOT `/usr/local/bin`
    /// — so the unsandboxed GUI app, running as the user, can write it without
    /// root (writing into root-owned `/usr/local/bin` failed with EACCES). Kept
    /// as its own dir so a single PATH prepend exposes only our `wp`, never
    /// shadowing other tools.
    public static var routerDir: String {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport
            .appendingPathComponent("WPContainer", isDirectory: true)
            .appendingPathComponent("bin", isDirectory: true)
            .path
    }
    public static var routerPath: String { "\(routerDir)/wp" }

    /// Bumped whenever the shim body format changes so stale shims auto-refresh
    /// (PLAN.md scope addition). Written into the shim header. v3 bakes in the
    /// site's PHP-matched cli image (was hardcoded `wordpress:cli`); v4 bakes in
    /// the real DB CONTAINER and SCHEMA instead of deriving them from the slug,
    /// so a shared-database worktree env resolves the parent's container and its
    /// own `wpc_*` schema (issue #17); v5 mounts the `php/` overrides folder and
    /// passes the Mailpit/Elasticsearch sidecar addresses; v6 passes every
    /// registered sidecar's env vars; v7 adds Redis; v8 mounts the site's own
    /// mounts (`Site.mounts`); v9 single-quotes the folder paths, so a path
    /// with `"`, `$`, a backtick or `\` stays a plain value.
    public static let shimVersion = 9
    private static let versionMarker = "# wpc-shim-version:"

    /// Bash function shared by the shim and the router: prints a running
    /// container's IPv4, or nothing when it isn't running. `|| true` keeps a
    /// missing container from aborting a `set -euo pipefail` script.
    static let containerIPFunction = """
    container_ip() {
      "$CONTAINER_BIN" inspect "$1" 2>/dev/null \\
        | sed -n 's/.*"ipv4Address"[^"]*"\\([0-9.]*\\).*/\\1/p' | head -n1 || true
    }
    """

    // MARK: - Per-site shim

    /// Body of the executable `wp` shim. `wordpressFolder` is baked in as an
    /// ABSOLUTE path so the shim works from any placement root and any cwd.
    /// `cliImage` is the PHP-matched one-shot wp-cli image for the site.
    ///
    /// `dbContainer` and `databaseName` are baked in rather than derived from the
    /// slug (issue #17): they differ for a shared-database env, which talks to its
    /// PARENT's container and its own schema. Both default to the classic
    /// per-site values.
    ///
    /// `sidecars` and `phpConfFolder` default to the classic per-site container
    /// names and the `php/` folder beside `wordpressFolder`. `mounts` are
    /// mounted after `wordpressFolder` so they shadow it.
    public static func shimScript(slug: String, wordpressFolder: URL, cliImage: String,
                                  dbContainer: String? = nil,
                                  databaseName: String = SiteRecipe.dbName,
                                  sidecars: [SidecarRef]? = nil,
                                  phpConfFolder: URL? = nil,
                                  mounts: [Mount] = []) -> String {
        let phpDir = phpConfFolder ?? PrependService.phpFolder(forWordpress: wordpressFolder)
        let refs = sidecars ?? SidecarAddons.refs(slug: slug)
        let lookups = sidecarLookups(refs) { "\"$(container_ip \(shellQuote($0)))\"" }
            .joined(separator: "\n")
        let envFlags = sidecarEnvFlags(refs).map { "  \($0) \\\n" }.joined()
        let mountFlags = mounts.map { "  -v \(shellQuote("\($0.hostPath):\($0.containerPath)")) \\\n" }.joined()
        return """
        #!/bin/bash
        \(versionMarker) \(shimVersion)
        # WP Container wp-cli shim for site "\(slug)". Auto-generated — do not edit.
        # Runs any wp-cli command against this site via a one-shot \(cliImage)
        # container. Tip: `wp` from Homebrew (/opt/homebrew/bin/wp) will shadow this
        # on PATH — call it as ./wp from the site root, or install the global router
        # with `wp-container setup wp`.
        set -euo pipefail

        CONTAINER_BIN="\(containerBinary)"
        SITE_SLUG="\(slug)"
        DB_CONTAINER="\(dbContainer ?? "wpc-\(slug)-db")"
        WP_DIR=\(shellQuote(wordpressFolder.path))
        PHP_DIR=\(shellQuote(phpDir.path))

        if [ ! -x "$CONTAINER_BIN" ]; then
          echo "wp: Apple container CLI not found at $CONTAINER_BIN" >&2
          exit 1
        fi

        \(containerIPFunction)

        # Map the current directory to a container workdir when inside wordpress/.
        WORKDIR="/var/www/html"
        CUR="$(pwd -P)"
        WP_REAL="$(cd "$WP_DIR" 2>/dev/null && pwd -P || echo "$WP_DIR")"
        if [ "$CUR" = "$WP_REAL" ]; then
          WORKDIR="/var/www/html"
        elif [ "${CUR#"$WP_REAL"/}" != "$CUR" ]; then
          WORKDIR="/var/www/html/${CUR#"$WP_REAL"/}"
        fi

        DB_IP="$(container_ip "$DB_CONTAINER")"
        if [ -z "$DB_IP" ]; then
          echo "wp: database container '$DB_CONTAINER' is not running." >&2
          echo "    Start the site first (e.g. wp-container start $SITE_SLUG)." >&2
          exit 1
        fi
        \(lookups)

        # Managed runtime handlers load via the php/ overrides folder once it exists.
        PHP_ARGS=()
        if [ -d "$PHP_DIR" ]; then
          PHP_ARGS=(-v "$PHP_DIR:\(SiteRecipe.phpConfContainerPath)" \\
            -e "PHP_INI_SCAN_DIR=\(SiteRecipe.phpDefaultConfDir):\(SiteRecipe.phpConfContainerPath)")
        fi

        TTY=""
        [ -t 1 ] && TTY="-t"
        exec "$CONTAINER_BIN" run --rm -i $TTY -w "$WORKDIR" \\
          -v "$WP_DIR:/var/www/html" \\
        \(mountFlags)  ${PHP_ARGS[@]+"${PHP_ARGS[@]}"} \\
          -e "WORDPRESS_DB_HOST=$DB_IP" \\
          -e "WORDPRESS_DB_USER=\(SiteRecipe.dbUser)" \\
          -e "WORDPRESS_DB_PASSWORD=\(SiteRecipe.dbPassword)" \\
          -e "WORDPRESS_DB_NAME=\(databaseName)" \\
        \(envFlags)  "\(cliImage)" wp "$@"
        """
    }

    /// Write the shim to `<root>/wp` (0755). `wordpressFolder` defaults to
    /// `<root>/wordpress` for the classic per-site placement. `cliImage` is the
    /// site's PHP-matched wp-cli image (default: base cli for latest/plain).
    /// Idempotent.
    @discardableResult
    public static func writeShim(slug: String, siteRoot: URL, wordpressFolder: URL? = nil,
                                 cliImage: String = WordPressImageCatalog.baseCLIImage,
                                 dbContainer: String? = nil,
                                 databaseName: String = SiteRecipe.dbName,
                                 sidecars: [SidecarRef]? = nil,
                                 phpConfFolder: URL? = nil,
                                 mounts: [Mount] = []) throws -> URL {
        let url = siteRoot.appendingPathComponent("wp")
        let wp = wordpressFolder ?? siteRoot.appendingPathComponent("wordpress", isDirectory: true)
        try FileManager.default.createDirectory(at: siteRoot, withIntermediateDirectories: true)
        try shimScript(slug: slug, wordpressFolder: wp, cliImage: cliImage,
                       dbContainer: dbContainer, databaseName: databaseName,
                       sidecars: sidecars, phpConfFolder: phpConfFolder, mounts: mounts)
            .write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    /// Write the shim for a runnable instance — the overload to prefer, since it
    /// can't get the DB container or schema wrong (issue #17). Sites place it at
    /// their root; a shared-database env's shim resolves the PARENT's container
    /// and the env's own schema.
    @discardableResult
    public static func writeShim(for inst: any RunnableInstance, siteRoot: URL,
                                 slug: String, wordpressFolder: URL? = nil) throws -> URL {
        try writeShim(slug: slug, siteRoot: siteRoot,
                      wordpressFolder: wordpressFolder ?? inst.wordpressFolder,
                      cliImage: SiteRecipe.cliImage(for: inst),
                      dbContainer: inst.dbContainerName,
                      databaseName: inst.databaseName,
                      sidecars: SidecarAddons.refs(for: inst),
                      phpConfFolder: inst.phpConfFolder,
                      mounts: inst.extraMounts)
    }

    /// Whether the shim at `<siteRoot>/wp` is missing or older than the current
    /// format version (so the app can auto-refresh it on launch).
    public static func shimNeedsRefresh(siteRoot: URL) -> Bool {
        let url = siteRoot.appendingPathComponent("wp")
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return true }
        guard let line = text.split(separator: "\n").first(where: { $0.contains(versionMarker) }),
              let v = Int(line.replacingOccurrences(of: versionMarker, with: "").trimmingCharacters(in: .whitespaces))
        else { return true }
        return v < shimVersion
    }

    // MARK: - Global router (§2e follow-up)

    /// Body of the `\(routerPath)` global router. Invoked as `wp`: if the cwd is
    /// inside a WP Container site's `wordpress/` tree it runs the containerized
    /// wp-cli (cwd mapped to a workdir); otherwise it transparently execs the
    /// user's real `wp` (the next one on PATH), so Homebrew workflows are
    /// unaffected.
    /// Bumped whenever the ROUTER body changes, so a stale one auto-refreshes
    /// (the app does it on launch, and `resolve-site` — which the router itself
    /// calls on every invocation — does it for CLI-only users). v2 passes the
    /// resolved schema through as `WORDPRESS_DB_NAME`, which a shared-database
    /// worktree env needs to avoid operating on its PARENT's data (issue #17).
    /// v3 mounts the resolved `php/` overrides folder and passes the
    /// Mailpit/Elasticsearch sidecar addresses. v4 mounts a worktree env's
    /// checkout over its `wordpress/` copy, so wp-cli loads the branch's code.
    /// v5 passes every sidecar `resolve-site` reports.
    public static let routerVersion = 5
    private static let routerVersionMarker = "# wpc-router-version:"
    /// The flag the router announces its own body version with. `resolve-site`
    /// REFUSES to resolve a shared-database env for a router too old to honor
    /// `dbName` (issue #17) — a self-heal alone can't help the already-running
    /// old body, which would silently run wp-cli against the PARENT's schema.
    public static let routerVersionFlag = "--router-version"

    public static func routerScript() -> String {
        """
        #!/bin/bash
        \(routerVersionMarker) \(routerVersion)
        # WP Container global `wp` router. Auto-generated by `wp-container setup wp`.
        # Inside a WP Container site's wordpress/ tree → containerized wp-cli;
        # everywhere else → your normal wp-cli. Remove with `wp-container setup wp --remove`.
        set -euo pipefail

        SELF="$(cd "$(dirname "$0")" 2>/dev/null && pwd -P)/$(basename "$0")"
        CLI="\(cliPath)"
        CONTAINER_BIN="\(containerBinary)"

        \(containerIPFunction)

        RESOLVED=""
        if [ -x "$CLI" ]; then
          RESOLVED="$("$CLI" resolve-site --path "$PWD" \(routerVersionFlag) \(routerVersion) --json 2>/dev/null || true)"
        fi

        if printf '%s' "$RESOLVED" | grep -q '"matched"[[:space:]]*:[[:space:]]*true'; then
          eval "$(printf '%s' "$RESOLVED" | /usr/bin/env python3 -c '
        import json, sys, shlex
        d = json.load(sys.stdin)
        print("WPC_WP=" + shlex.quote(d["wordpressPath"]))
        print("WPC_DB=" + shlex.quote(d["dbContainer"]))
        print("WPC_SUB=" + shlex.quote(d.get("subpath", "")))
        print("WPC_CLI=" + shlex.quote(d.get("cliImage", "wordpress:cli")))
        print("WPC_DBNAME=" + shlex.quote(d.get("dbName", "\(SiteRecipe.dbName)")))
        print("WPC_PHP=" + shlex.quote(d.get("phpConfPath", "")))
        print("WPC_MOUNTS=(" + " ".join("-v " + shlex.quote(m) for m in d.get("mounts", [])) + ")")
        sc = []
        for s in d.get("sidecars", []):
            for e in s.get("environment", []):
                sc += [s["container"], e["key"], e.get("prefix", ""), e.get("suffix", "")]
        print("WPC_SIDECARS=(" + " ".join(shlex.quote(x) for x in sc) + ")")
        ')"
          DB_IP="$(container_ip "$WPC_DB")"
          if [ -z "$DB_IP" ]; then
            echo "wp: this WP Container site is not running (start it first)." >&2
            exit 1
          fi
          # WPC_SIDECARS holds (container, key, prefix, suffix) per env var; a
          # sidecar that isn't running passes an empty value.
          SIDECAR_ARGS=()
          LAST_SIDECAR=""
          SIDECAR_IP=""
          i=0
          while [ "$i" -lt "${#WPC_SIDECARS[@]}" ]; do
            if [ "${WPC_SIDECARS[$i]}" != "$LAST_SIDECAR" ]; then
              LAST_SIDECAR="${WPC_SIDECARS[$i]}"
              SIDECAR_IP="$(container_ip "$LAST_SIDECAR")"
            fi
            SIDECAR_ARGS+=(-e "${WPC_SIDECARS[$((i + 1))]}=${SIDECAR_IP:+${WPC_SIDECARS[$((i + 2))]}$SIDECAR_IP${WPC_SIDECARS[$((i + 3))]}}")
            i=$((i + 4))
          done
          # Managed runtime handlers load via the php/ overrides folder once it exists.
          PHP_ARGS=()
          if [ -n "$WPC_PHP" ] && [ -d "$WPC_PHP" ]; then
            PHP_ARGS=(-v "$WPC_PHP:\(SiteRecipe.phpConfContainerPath)" \\
              -e "PHP_INI_SCAN_DIR=\(SiteRecipe.phpDefaultConfDir):\(SiteRecipe.phpConfContainerPath)")
          fi
          WORKDIR="/var/www/html"
          [ -n "$WPC_SUB" ] && WORKDIR="/var/www/html/$WPC_SUB"
          TTY=""
          [ -t 1 ] && TTY="-t"
          exec "$CONTAINER_BIN" run --rm -i $TTY -w "$WORKDIR" \\
            -v "$WPC_WP:/var/www/html" \\
            ${WPC_MOUNTS[@]+"${WPC_MOUNTS[@]}"} \\
            ${PHP_ARGS[@]+"${PHP_ARGS[@]}"} \\
            -e "WORDPRESS_DB_HOST=$DB_IP" \\
            -e "WORDPRESS_DB_USER=\(SiteRecipe.dbUser)" \\
            -e "WORDPRESS_DB_PASSWORD=\(SiteRecipe.dbPassword)" \\
            -e "WORDPRESS_DB_NAME=${WPC_DBNAME:-\(SiteRecipe.dbName)}" \\
            ${SIDECAR_ARGS[@]+"${SIDECAR_ARGS[@]}"} \\
            "${WPC_CLI:-\(WordPressImageCatalog.baseCLIImage)}" wp "$@"
        fi

        # Not inside a WP Container site → transparently exec the real wp-cli.
        while IFS= read -r cand; do
          [ -z "$cand" ] && continue
          cr="$(realpath "$cand" 2>/dev/null || echo "$cand")"
          [ "$cr" = "$SELF" ] && continue
          exec "$cand" "$@"
        done < <(which -a wp 2>/dev/null)

        echo "wp: no wp-cli found on PATH, and not inside a WP Container site." >&2
        exit 127
        """
    }

    /// Write the router binary to `\(routerPath)` (0755), creating its dir.
    @discardableResult
    public static func writeRouter() throws -> URL {
        let dir = URL(fileURLWithPath: routerDir, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("wp")
        try routerScript().write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    /// Remove the router binary + its dir (best effort).
    public static func removeRouter() {
        try? FileManager.default.removeItem(at: URL(fileURLWithPath: routerDir))
    }

    public static var routerInstalled: Bool {
        FileManager.default.isExecutableFile(atPath: routerPath)
    }

    /// Whether an INSTALLED router predates the current body format. False when
    /// no router is installed (there is nothing to refresh).
    public static var routerNeedsRefresh: Bool {
        guard routerInstalled else { return false }
        guard let text = try? String(contentsOfFile: routerPath, encoding: .utf8) else { return true }
        guard let line = text.split(separator: "\n").first(where: { $0.contains(routerVersionMarker) }),
              let v = Int(line.replacingOccurrences(of: routerVersionMarker, with: "").trimmingCharacters(in: .whitespaces))
        else { return true }
        return v < routerVersion
    }

    /// Rewrite the installed router if its format is stale. Cheap enough to call
    /// from `resolve-site`, which the router invokes on every `wp` — so a router
    /// installed by an older build heals itself on first use.
    public static func refreshRouterIfStale() {
        guard routerNeedsRefresh else { return }
        _ = try? writeRouter()
    }

    // MARK: - Interactive Terminal command (§2e)

    /// A single shell command (for `Terminal.app`) that opens an interactive
    /// wp-cli shell inside a `wordpress:cli` container cd'd to /var/www/html.
    ///
    /// `dbContainer`/`databaseName` are passed in rather than derived from the
    /// slug (issue #17) so an interactive shell for a shared-database env lands
    /// in the env's schema on the parent's server. Prefer
    /// `interactiveTerminalCommand(for:)`.
    ///
    /// Runs in the user's login shell (zsh or bash), so it sticks to syntax both
    /// accept. The `php/` overrides folder exists from the first start onward,
    /// which the running-DB check already implies, so it is mounted as-is.
    public static func interactiveTerminalCommand(slug: String, wordpressFolder: URL,
                                                  cliImage: String = WordPressImageCatalog.baseCLIImage,
                                                  dbContainer: String? = nil,
                                                  databaseName: String = SiteRecipe.dbName,
                                                  sidecars: [SidecarRef]? = nil,
                                                  phpConfFolder: URL? = nil,
                                                  mounts: [Mount] = []) -> String {
        let wp = wordpressFolder.path
        let mountFlags = mounts.map { "-v \(shellQuote("\($0.hostPath):\($0.containerPath)")) " }.joined()
        let php = (phpConfFolder ?? PrependService.phpFolder(forWordpress: wordpressFolder)).path
        let db = dbContainer ?? "wpc-\(slug)-db"
        let refs = sidecars ?? SidecarAddons.refs(slug: slug)
        let lookups = sidecarLookups(refs) { terminalIPLookup($0) }.map { $0 + "; " }.joined()
        let envFlags = sidecarEnvFlags(refs).joined(separator: " ")
        return """
        DB_IP=\(terminalIPLookup(db)); \(lookups)\
        if [ -z "$DB_IP" ]; then echo 'Site \(slug) is not running — start it first.'; \
        elif [ ! -d \(shellQuote(php)) ]; then echo 'Site \(slug) has not finished its first start yet.'; else \
        \(containerBinary) run -it --rm -w /var/www/html -v \(shellQuote(wp)):/var/www/html \(mountFlags)\
        -v \(shellQuote(php)):\(SiteRecipe.phpConfContainerPath) \
        -e PHP_INI_SCAN_DIR=\(SiteRecipe.phpDefaultConfDir):\(SiteRecipe.phpConfContainerPath) \
        -e WORDPRESS_DB_HOST=$DB_IP -e WORDPRESS_DB_USER=\(SiteRecipe.dbUser) \
        -e WORDPRESS_DB_PASSWORD=\(SiteRecipe.dbPassword) -e WORDPRESS_DB_NAME=\(databaseName) \
        \(envFlags) \
        \(cliImage) bash; fi
        """
    }

    /// The interactive Terminal command for a runnable instance — can't get the
    /// DB container or schema wrong (issue #17).
    public static func interactiveTerminalCommand(for inst: any RunnableInstance, slug: String) -> String {
        interactiveTerminalCommand(slug: slug, wordpressFolder: inst.wordpressFolder,
                                   cliImage: SiteRecipe.cliImage(for: inst),
                                   dbContainer: inst.dbContainerName,
                                   databaseName: inst.databaseName,
                                   sidecars: SidecarAddons.refs(for: inst),
                                   phpConfFolder: inst.phpConfFolder,
                                   mounts: inst.extraMounts)
    }

    /// Command substitution printing a container's IPv4, or nothing when it
    /// isn't running.
    private static func terminalIPLookup(_ container: String) -> String {
        "$(\(containerBinary) inspect \(shellQuote(container)) 2>/dev/null | sed -n 's/.*\"ipv4Address\"[^\"]*\"\\([0-9.]*\\).*/\\1/p' | head -n1)"
    }

    // MARK: - Sidecar env

    /// `SIDECAR_IP_<n>=<lookup>` for each sidecar, numbered from 1.
    private static func sidecarLookups(_ sidecars: [SidecarRef], lookup: (String) -> String) -> [String] {
        sidecars.enumerated().map { "SIDECAR_IP_\($0.offset + 1)=\(lookup($0.element.container))" }
    }

    /// `-e "KEY=${SIDECAR_IP_<n>:+prefix${SIDECAR_IP_<n>}suffix}"` per env var:
    /// empty when the sidecar isn't running. Valid in bash and zsh.
    static func sidecarEnvFlags(_ sidecars: [SidecarRef]) -> [String] {
        sidecars.enumerated().flatMap { index, sidecar -> [String] in
            let ip = "SIDECAR_IP_\(index + 1)"
            return sidecar.environment.map { env in
                "-e \"\(env.key)=${\(ip):+\(doubleQuoteEscape(env.prefix))${\(ip)}\(doubleQuoteEscape(env.suffix))}\""
            }
        }
    }

    /// Escapes `s` for use inside a double-quoted shell string.
    private static func doubleQuoteEscape(_ s: String) -> String {
        var out = ""
        for ch in s {
            switch ch {
            case "\\", "\"", "$", "`": out += "\\\(ch)"
            default: out.append(ch)
            }
        }
        return out
    }

    private static func shellQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
