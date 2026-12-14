import XCTest
@testable import WPContainerKit

/// `WorktreeEnv.makeSlug`: every container name built from the env slug must
/// be a valid `container` ID, which is at most 63 characters.
final class WorktreeEnvSlugTests: XCTestCase {

    /// The ID pattern `container` 1.5 accepts for `--name`.
    private static let containerIDPattern = #"^[a-z0-9](?:[a-z0-9._-]{0,61}[a-z0-9])?$"#

    private func containerNames(envSlug: String) -> [String] {
        let env = WorktreeEnv(parentSiteID: UUID(), parentSlug: "my-site", envSlug: envSlug,
                              repoRelPath: "wp-content", branch: "branch",
                              worktreePath: URL(fileURLWithPath: "/tmp/wt"),
                              envPath: URL(fileURLWithPath: "/tmp/env"),
                              port: 8901, imageTag: "wordpress:6.8")
        return [env.wpContainerName, "wpc-\(envSlug)-db"]
            + SidecarAddons.all.map { $0.containerName(for: env) }
    }

    private func assertValidContainerIDs(_ names: [String], file: StaticString = #filePath, line: UInt = #line) {
        for name in names {
            XCTAssertNotNil(name.range(of: Self.containerIDPattern, options: .regularExpression),
                            "\(name) (\(name.count) chars) is not a valid container ID", file: file, line: line)
        }
    }

    func testShortSlugIsUnchanged() {
        XCTAssertEqual(WorktreeEnv.makeSlug(parentSlug: "my-site", branch: "feature/authors"),
                       "my-site-wt-feature-authors")
    }

    func testLongBranchStillGivesValidContainerNames() {
        let slug = WorktreeEnv.makeSlug(
            parentSlug: "weddingpro",
            branch: "argus-review-659-show-request-an-upgrade-in-the-mobile-me-f78271ce")
        XCTAssertLessThanOrEqual(slug.count, WorktreeEnv.maxEnvSlugLength)
        assertValidContainerIDs(containerNames(envSlug: slug))
    }

    func testLongSlugIsStable() {
        let branch = String(repeating: "long-branch-name-", count: 6)
        XCTAssertEqual(WorktreeEnv.makeSlug(parentSlug: "my-site", branch: branch),
                       WorktreeEnv.makeSlug(parentSlug: "my-site", branch: branch))
    }

    func testLongBranchesSharingAPrefixDoNotCollide() {
        let prefix = String(repeating: "shared-prefix-", count: 6)
        XCTAssertNotEqual(WorktreeEnv.makeSlug(parentSlug: "my-site", branch: prefix + "one"),
                          WorktreeEnv.makeSlug(parentSlug: "my-site", branch: prefix + "two"))
    }

    func testTruncationNeverLeavesADoubledHyphen() {
        // Put a hyphen exactly at the cut point.
        let parent = String(repeating: "a", count: WorktreeEnv.maxEnvSlugLength - 7 - "-wt-".count)
        let slug = WorktreeEnv.makeSlug(parentSlug: parent, branch: "b-" + String(repeating: "c", count: 40))
        XCTAssertFalse(slug.contains("--"), slug)
        assertValidContainerIDs(containerNames(envSlug: slug))
    }
}
