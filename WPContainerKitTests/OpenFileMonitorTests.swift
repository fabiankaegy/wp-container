import XCTest
@testable import WPContainerKit

/// Mapping VM process files to containers, summing per instance, and the
/// open file table warning threshold.
final class OpenFileMonitorTests: XCTestCase {

    private let root = "/Users/example/Library/Application Support/com.apple.container/containers"

    func testContainerNameFromBundleFiles() {
        for file in ["kernel.bin", "initfs.ext4", "rootfs.ext4", "vminitd.log"] {
            XCTAssertEqual(VMOpenFiles.containerName(fromVMFilePath: "\(root)/wpc-example-site-wp/\(file)"), "wpc-example-site-wp")
        }
    }

    func testContainerNameAcceptsAnyContainersRoot() {
        XCTAssertEqual(VMOpenFiles.containerName(fromVMFilePath: "/Volumes/Data/containers/wpc-example-db/rootfs.ext4"),
                       "wpc-example-db")
    }

    func testSharedSiteFilesAreNotContainerBundles() {
        XCTAssertNil(VMOpenFiles.containerName(fromVMFilePath: "/Users/example/Sites/example-site/wordpress/index.php"))
        XCTAssertNil(VMOpenFiles.containerName(fromVMFilePath: "/Users/example/Sites/example-site/wordpress"))
        XCTAssertNil(VMOpenFiles.containerName(fromVMFilePath: "\(root)/wpc-example-site-wp/config.json"))
        XCTAssertNil(VMOpenFiles.containerName(fromVMFilePath: "/other/wpc-example-site-wp/kernel.bin"))
        XCTAssertNil(VMOpenFiles.containerName(fromVMFilePath: "kernel.bin"))
        XCTAssertNil(VMOpenFiles.containerName(fromVMFilePath: ""))
    }

    func testTotalSumsTheInstanceContainers() {
        let counts = ["wpc-example-site-wp": 9_000, "wpc-example-site-db": 40, "wpc-other-wp": 70_000]
        XCTAssertEqual(VMOpenFiles.total(containers: ["wpc-example-site-wp", "wpc-example-site-db", "wpc-example-site-mail"],
                                         counts: counts), 9_040)
    }

    func testTotalIsNilWithoutARunningVM() {
        XCTAssertNil(VMOpenFiles.total(containers: ["wpc-example-site-wp"], counts: ["wpc-other-wp": 12]))
        XCTAssertNil(VMOpenFiles.total(containers: [], counts: [:]))
    }

    func testSampleCarriesOpenFiles() throws {
        let stat = ContainerStat(id: "wpc-example-site-wp", cpuUsageUsec: 0, memoryUsageBytes: 1, memoryLimitBytes: 1,
                                 networkRxBytes: 0, networkTxBytes: 0)
        let sample = try XCTUnwrap(InstanceMetricsSampler.sample(containers: ["wpc-example-site-wp"], previous: [:],
                                                                  current: ["wpc-example-site-wp": stat], interval: 1,
                                                                  at: Date(), openFiles: ["wpc-example-site-wp": 321]))
        XCTAssertEqual(sample.openFiles, 321)
        let withoutCounts = try XCTUnwrap(InstanceMetricsSampler.sample(containers: ["wpc-example-site-wp"], previous: [:],
                                                                         current: ["wpc-example-site-wp": stat],
                                                                         interval: 1, at: Date()))
        XCTAssertNil(withoutCounts.openFiles)
    }

    func testWarningStartsAtEightyPercent() throws {
        XCTAssertFalse(SystemOpenFiles(open: 79_999, max: 100_000).isNearLimit)
        XCTAssertNil(SystemOpenFiles(open: 79_999, max: 100_000).warning)
        XCTAssertTrue(SystemOpenFiles(open: 80_000, max: 100_000).isNearLimit)
        let warning = try XCTUnwrap(SystemOpenFiles(open: 95_000, max: 100_000).warning)
        XCTAssertTrue(warning.contains("95000 of 100000"))
        XCTAssertTrue(warning.contains("95%"))
    }

    func testZeroMaximumNeverWarns() {
        XCTAssertFalse(SystemOpenFiles(open: 10, max: 0).isNearLimit)
        XCTAssertEqual(SystemOpenFiles(open: 10, max: 0).fraction, 0)
    }

    func testListJSONCarriesSystemCounters() throws {
        let json = CLIJSON.string(ListJSON(sites: [], envs: [], system: SystemOpenFiles(open: 90, max: 100),
                                           warnings: ["example warning"]))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        XCTAssertEqual(object["systemOpenFiles"] as? Int, 90)
        XCTAssertEqual(object["systemMaxFiles"] as? Int, 100)
        XCTAssertEqual(object["warnings"] as? [String], ["example warning"])
    }

    /// Reads the live counters: both are positive on any Mac, and no process
    /// or container is needed.
    func testCurrentReadsTheKernelCounters() throws {
        let current = try XCTUnwrap(SystemOpenFiles.current())
        XCTAssertGreaterThan(current.open, 0)
        XCTAssertGreaterThan(current.max, 0)
    }
}
