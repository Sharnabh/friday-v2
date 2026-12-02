import XCTest
@testable import FridayApp

final class ProjectReviewTests: XCTestCase {
    func testCommandReturnsOutputAndExitStatus() throws {
        let root = FileManager.default.temporaryDirectory
        let result = try ProjectFiles.runCommand("echo compiler-message >&2; exit 3",in:root)
        XCTAssertTrue(result.contains("Exit 3"))
        XCTAssertTrue(result.contains("compiler-message"))
    }

    func testHunkCreationStaleFileAndLink() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        func edit(_ before:String, _ after:String, _ baseline:String?) -> CodeReviewItem {
            CodeReviewItem(root:root,piece:CodingPiece(kind:"edit",path:"src/main.py",before:before,after:after,command:nil,url:nil),baseline:ProjectFiles.fingerprint(baseline))
        }
        let original = "first\nsecond\n"
        XCTAssertEqual(try ProjectFiles.apply(edit("",original,nil)),original)
        let url = root.appendingPathComponent("src/main.py")
        XCTAssertEqual(try ProjectFiles.apply(edit("first","hello",original)),"hello\nsecond\n")
        XCTAssertThrowsError(try ProjectFiles.apply(edit("second","third",original)))
        XCTAssertEqual(try String(contentsOf:url,encoding:.utf8),"hello\nsecond\n")
        XCTAssertThrowsError(try ProjectFiles.target("../outside",in:root))
        try FileManager.default.createSymbolicLink(at:root.appendingPathComponent("link"),withDestinationURL:root)
        XCTAssertThrowsError(try ProjectFiles.target("link/src/main.py",in:root))
    }
}
