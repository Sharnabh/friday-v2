import XCTest
@testable import FridayApp

final class ProjectReviewTests: XCTestCase {
    func testLiveEmptyProjectScaffold() throws {
        guard ProcessInfo.processInfo.environment["FRIDAY_TEST_LIVE_PROJECT"] == "1" else {
            throw XCTSkip("Requires a configured coding model")
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:root) }
        let (pieces, files) = try ProjectFiles.plan(question:"Initialize a Python project here. Create main.py that prints hello and README.md with run instructions, and a .gitignore for Python.", history:[],root:root,provider:"",model:"")
        XCTAssertTrue(files.isEmpty)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath:root.path), [])
        for piece in pieces where piece.kind == "edit" {
            _ = try ProjectFiles.apply(CodeReviewItem(root:root,piece:piece,baseline:nil))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath:root.appendingPathComponent("README.md").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath:root.appendingPathComponent(".gitignore").path))
        let result = try ProjectFiles.runCommand("/usr/bin/python3 main.py",in:root)
        XCTAssertTrue(result.hasPrefix("Exit 0"))
        XCTAssertTrue(result.lowercased().contains("hello"))
    }

    func testScaffoldPaths() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        for path in ["./.gitignore", "./.github/workflows/ci.yml", "./src//main.py"] {
            let item = CodeReviewItem(root:root,piece:CodingPiece(kind:"edit",path:path,before:"",after:"content",command:nil,url:nil),baseline:nil)
            _ = try ProjectFiles.apply(item)
            XCTAssertEqual(try ProjectFiles.contents(ProjectFiles.target(path,in:root)), "content")
        }
        for path in [".", "/outside", "../outside", ".git/config", "folder/"] {
            XCTAssertThrowsError(try ProjectFiles.target(path,in:root))
        }
    }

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
