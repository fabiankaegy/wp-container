import XCTest
@testable import WPContainerKit

final class PrependFilesTests: XCTestCase {

    private var tempRoot: URL!
    private var site: Site!

    override func setUpWithError() throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("wpc-prepend-files-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        site = Site(name: "Example", slug: "example",
                    path: tempRoot.appendingPathComponent("example", isDirectory: true),
                    port: 8881, imageTag: "wordpress:php8.4-apache")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempRoot)
    }

    func testAddListAndRemove() throws {
        let early = try PrependFiles.add(source("recorder.php"), to: site, early: true)
        try PrependFiles.add(source("late.php"), to: site, early: false)
        XCTAssertTrue(early.path.hasSuffix("php/prepend.d/early/recorder.php"))
        XCTAssertEqual(PrependFiles.list(for: site).map(\.name), ["recorder.php", "late.php"])

        try PrependFiles.remove("recorder.php", from: site)
        XCTAssertEqual(PrependFiles.list(for: site).map(\.name), ["late.php"])
        XCTAssertThrowsError(try PrependFiles.remove("recorder.php", from: site)) {
            XCTAssertEqual($0 as? PrependFiles.Failure, .notFound("recorder.php"))
        }
    }

    func testAddReplacesOnlyWithForce() throws {
        try PrependFiles.add(source("recorder.php", "<?php // 1"), to: site, early: true)
        let second = try source("recorder.php", "<?php // 2")
        XCTAssertThrowsError(try PrependFiles.add(second, to: site, early: false))

        let added = try PrependFiles.add(second, to: site, early: false, force: true)
        XCTAssertEqual(PrependFiles.list(for: site), [added])
        XCTAssertEqual(try String(contentsOfFile: added.path, encoding: .utf8), "<?php // 2")
    }

    func testManagedHandlersAreHiddenAndProtected() throws {
        try RedisService.handler.write(phpConfFolder: site.phpConfFolder)
        XCTAssertTrue(PrependFiles.list(for: site).isEmpty)
        XCTAssertThrowsError(try PrependFiles.remove(RedisService.handlerFileName, from: site))
        for name in ["wpc-mine.php", ".hidden.php", "notes.txt"] {
            XCTAssertThrowsError(try PrependFiles.add(source(name), to: site, early: true)) {
                XCTAssertEqual($0 as? PrependFiles.Failure, .invalidName(name))
            }
        }
        XCTAssertTrue(RedisService.handler.isPresent(phpConfFolder: site.phpConfFolder))
    }

    func testAddedFilesSurviveAStart() throws {
        let added = try PrependFiles.add(source("recorder.php"), to: site, early: true)
        try PrependService.ensure(for: site)
        XCTAssertEqual(PrependFiles.list(for: site), [added])
    }

    private func source(_ name: String, _ contents: String = "<?php") throws -> URL {
        let url = tempRoot.appendingPathComponent(name)
        try contents.write(to: url, atomically: true, encoding: .utf8)
        return url
    }
}
