import XCTest
@testable import WPContainerKit

final class ContainerCLIErrorTests: XCTestCase {

    func testSummaryNamesTheFatalErrorBehindDeprecations() {
        let error = ContainerCLIError(command: ["run", "wp"], exitCode: 1, stdout: "", stderr: """
        PHP Deprecated:  Example::update(): Implicitly nullable parameter in /plugin.php on line 1
        PHP Fatal error:  Example failure in /theme.php on line 2
        Error: There has been a critical error on this website.
        """)
        XCTAssertEqual(error.summary,
                       "`container run wp` failed (exit 1): PHP Fatal error:  Example failure in /theme.php on line 2")
        XCTAssertEqual(WorktreeError.firstLine(of: error), error.summary)
        XCTAssertTrue(error.description.contains("Deprecated"))
    }

    func testDecisiveLineFallsBackInOrder() {
        XCTAssertEqual(ContainerCLIError.decisiveLine(in: "Warning: a\nother\nError: b"), "Error: b")
        XCTAssertEqual(ContainerCLIError.decisiveLine(in: "Deprecated: a\nConnection refused"), "Connection refused")
        XCTAssertEqual(ContainerCLIError.decisiveLine(in: "\nWarning: only"), "Warning: only")
        XCTAssertNil(ContainerCLIError.decisiveLine(in: " \n"))
    }
}
