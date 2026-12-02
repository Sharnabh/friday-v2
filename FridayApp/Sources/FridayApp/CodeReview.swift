import CryptoKit
import AppKit
import SwiftUI
import FridayCore

struct CodingPiece: Codable, Sendable {
    let kind: String
    var path: String?
    let before: String?
    let after: String?
    let command: String?
    let url: String?
}

struct CodeReviewItem: Identifiable, Codable {
    var id = UUID()
    var turnIndex = 0
    let root: URL
    let piece: CodingPiece
    var baseline: String?
    var outcome: String?
}

enum ProjectFiles {
    static func fingerprint(_ text:String?) -> String? {
        text.map { SHA256.hash(data:Data($0.utf8)).map { String(format:"%02x",$0) }.joined() }
    }

    static func relativePath(_ path: String) throws -> String {
        let components = path.split(separator: "/").filter { $0 != "." }
        guard !path.hasPrefix("/"), !path.hasSuffix("/"), path.split(separator:"/").last != ".",
              !components.isEmpty, !path.utf8.contains(0),
              components.allSatisfy({ $0 != ".." && $0.lowercased() != ".git" }) else {
            throw FridayError.message("Invalid project file path: " + (path.isEmpty ? "(empty)" : path))
        }
        return components.joined(separator: "/")
    }

    static func target(_ path: String, in root: URL) throws -> URL {
        let components = try relativePath(path).components(separatedBy: "/")
        let base = root.standardizedFileURL.resolvingSymlinksInPath()
        var url = base
        for component in components {
            url.appendPathComponent(component)
            if (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) != nil {
                throw FridayError.message("The path contains a symbolic link.")
            }
        }
        return url
    }

    static func contents(_ url: URL) throws -> String? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let attributes = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard attributes.isRegularFile == true, (attributes.fileSize ?? Int.max) <= 150_000 else {
            throw FridayError.message("This file is too large or is not a regular text file.")
        }
        return try String(contentsOf: url, encoding: .utf8)
    }

    static func apply(_ item: CodeReviewItem) throws -> String {
        let piece = item.piece
        let url = try target(piece.path ?? "", in: item.root)
        let current = try contents(url)
        guard fingerprint(current) == item.baseline else { throw FridayError.message("File changed since review. Request a fresh diff.") }
        guard let before = piece.before, let after = piece.after else { throw FridayError.message("Incomplete edit.") }
        let result: String
        if let current {
            guard !before.isEmpty, let range = current.range(of: before, options: .literal),
                  current[range.upperBound...].range(of: before, options: .literal) == nil else {
                throw FridayError.message("The edit needs a unique matching context.")
            }
            result = current.replacingCharacters(in: range, with: after)
        } else {
            guard before.isEmpty else { throw FridayError.message("The original file is missing.") }
            result = after
        }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if current == nil { try Data(result.utf8).write(to: url, options: .withoutOverwriting) }
        else { try result.write(to: url, atomically: true, encoding: .utf8) }
        return result
    }

    static func runCommand(_ command:String, in root:URL) throws -> String {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath:"/bin/zsh")
        process.currentDirectoryURL = root
        process.arguments = ["-lc",command]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        var output = Data()
        while let chunk = try pipe.fileHandleForReading.read(upToCount:8192), !chunk.isEmpty {
            output.append(chunk)
            if output.count > 16384 { output.removeFirst(output.count - 16384) }
        }
        process.waitUntilExit()
        return "Exit " + String(process.terminationStatus) + "\n" + String(decoding:output,as:UTF8.self)
    }

    static func plan(question: String, history: [String], root: URL, provider: String, model: String) throws -> ([CodingPiece], [String:String]) {
        let fm = FileManager.default
        let iterator = fm.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey], options: [.skipsPackageDescendants])
        var paths = [String]()
        while paths.count < 2500, let url = iterator?.nextObject() as? URL {
            if url.lastPathComponent.hasPrefix(".") && ![".gitignore",".gitattributes",".editorconfig",".github",".vscode",".env.example",".prettierrc",".dockerignore"].contains(url.lastPathComponent) {
                iterator?.skipDescendants()
                continue
            }
            if ["node_modules","build","dist","vendor","target"].contains(url.lastPathComponent) { iterator?.skipDescendants(); continue }
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey,.isSymbolicLinkKey])
            if values?.isRegularFile == true && values?.isSymbolicLink != true {
                paths.append(String(url.path.dropFirst(root.path.count + (root.path.hasSuffix("/") ? 0 : 1))))
            }
        }
        func infer<T: Decodable>(_ operation: String, _ context: [String:Any], as type: T.Type) throws -> T {
            var request = context
            request["operation"] = operation
            request["question"] = question
            request["history"] = history
            let raw: String
            do { raw = try ScreenInferenceRouter.infer(request, provider: provider, model: model) }
            catch {
                throw FridayError.message("The coding model could not return a usable project plan. Check the model connection or retry with a smaller first step. No changes were applied.")
            }
            let lines = raw.components(separatedBy: "\n")
            let json = raw.hasPrefix("```") && lines.last == "```" ? lines.dropFirst().dropLast().joined(separator: "\n") : raw
            return try JSONDecoder().decode(type, from: Data(json.utf8))
        }
        let selected = paths.isEmpty ? [] : try infer("codingFiles", ["paths":paths], as: [String].self)
        var files = [String:String]()
        var remaining = 95_000
        for selectedPath in selected.prefix(12) {
            guard let path = try? relativePath(selectedPath), paths.contains(path) else { continue }
            if let content = try? contents(target(path,in:root)), content.utf8.count <= remaining {
                files[path] = content
                remaining -= content.utf8.count
            }
        }
        var pieces = try infer("codingChanges", ["files":files,"project":root.lastPathComponent,"emptyProject":paths.isEmpty], as: [CodingPiece].self)
        for index in pieces.indices where pieces[index].kind == "edit" {
            let path = try relativePath(pieces[index].path ?? "")
            pieces[index].path = path
            guard try contents(target(path,in:root)) == files[path] else { throw FridayError.message("File changed or was outside the reviewed context. Request a fresh diff.") }
        }
        return (pieces, files)
    }
}

extension AppState {
    var codingKey: String { activeBotScope + "transcript." + currentSessionId }

    func requestCoding(_ text: String, root: URL) {
        let key = codingKey
        let settings = MultiModelRouter.effectiveProviderAndModel(for: .coding, botProvider: provider, botModel: model)
        let recentActions = (codeReviews[key] ?? []).suffix(8).compactMap { item in
            item.outcome.map { (item.piece.path ?? item.piece.command ?? item.piece.url ?? "") + "\n" + String($0.suffix(4000)) }
        }
        let history = currentTranscript.suffix(4).map { String($0.prefix(2000)) } + recentActions
        inputMessage = ""
        appendVoiceTurn(["input":text],key:key)
        let turnIndex = currentTranscript.count - 1
        isBusy = true
        statusMessage = "Preparing project changes…"
        Task {
            defer { isBusy = false }
            do {
                let (pieces, files) = try await Task.detached {
                    try ProjectFiles.plan(question:text, history:history, root:root, provider:settings.provider, model:settings.model)
                }.value
                codeReviews[key,default:[]] += pieces.map { CodeReviewItem(turnIndex:turnIndex,root:root,piece:$0,baseline:ProjectFiles.fingerprint(files[$0.path ?? ""])) }
                statusMessage = pieces.isEmpty ? "No changes proposed." : "Ready for review"
            } catch { statusMessage = error.localizedDescription }
        }
    }

    func decide(_ item: CodeReviewItem, accept: Bool) {
        let key = codingKey
        guard let index = codeReviews[key]?.firstIndex(where: { $0.id == item.id && $0.outcome == nil }) else {return}
        do {
            if accept {
                switch item.piece.kind {
                case "edit":
                    let updated = try ProjectFiles.apply(item)
                    for n in codeReviews[key]!.indices {
                        let sibling = codeReviews[key]![n]
                        if sibling.root == item.root && sibling.piece.path == item.piece.path && sibling.baseline == item.baseline {
                            codeReviews[key]![n].baseline = ProjectFiles.fingerprint(updated)
                        }
                    }
                case "terminal":
                    guard let command = item.piece.command, !command.isEmpty else {throw FridayError.message("Missing terminal command.")}
                    codeReviews[key]![index].outcome = "Running…"
                    Task {
                        do {
                            let output = try await Task.detached { try ProjectFiles.runCommand(command, in:item.root) }.value
                            if let slot = codeReviews[key]?.firstIndex(where: { $0.id == item.id }) {
                                codeReviews[key]![slot].outcome = output
                            }
                        } catch {
                            if let slot = codeReviews[key]?.firstIndex(where: { $0.id == item.id }) {
                                codeReviews[key]![slot].outcome = error.localizedDescription
                            }
                        }
                    }
                    return
                case "interactiveTerminal":
                    guard let command = item.piece.command, !command.isEmpty else {throw FridayError.message("Missing terminal command.")}
                    let script = "on run argv\ntell application \"Terminal\"\nactivate\ndo script \"cd -- \" & quoted form of (item 1 of argv) & \" && \" & (item 2 of argv)\nend tell\nend run"
                    _ = try ProcessRunner.run("/usr/bin/osascript",["-e",script,item.root.path,command])
                case "browser":
                    guard let url = URL(string:item.piece.url ?? ""), ["http","https"].contains(url.scheme?.lowercased() ?? ""), url.host != nil else {throw FridayError.message("Expected an HTTP or HTTPS address.")}
                    let browser = ["org.chromium.Chromium","com.google.Chrome"].first { NSWorkspace.shared.urlForApplication(withBundleIdentifier:$0) != nil }
                    guard let browser else {throw FridayError.message("Install Chromium or Google Chrome to open this preview.")}
                    _ = try ProcessRunner.run("/usr/bin/open",["-b",browser,url.absoluteString])
                default: throw FridayError.message("Unknown project action.")
                }
            }
            codeReviews[key]![index].outcome = accept ? "Accepted" : "Declined"
        } catch { statusMessage = error.localizedDescription }
    }
}

struct CodeReviewCard: View {
    let item: CodeReviewItem
    let decide: (Bool) -> Void
    var body: some View {
        VStack(alignment:.leading, spacing:8) {
            Text(item.piece.path ?? (item.piece.kind == "browser" ? "Chromium" : "Terminal")).font(.headline)
            ScrollView(.horizontal) {
                VStack(alignment:.leading,spacing:2) {
                    if item.piece.kind == "edit" {
                        lines(item.piece.before, prefix:"− ", color:.red)
                        lines(item.piece.after, prefix:"+ ", color:.green)
                    } else { Text(item.piece.command ?? item.piece.url ?? "") }
                }.font(.system(.body, design:.monospaced)).textSelection(.enabled)
            }
            if let outcome = item.outcome { Text(verbatim:outcome).font(.system(.caption, design:.monospaced)).textSelection(.enabled) }
            else { HStack { Button("Accept"){decide(true)}; Button("Decline"){decide(false)} } }
        }.padding(12).frame(maxWidth:.infinity,alignment:.leading).background(.quaternary,in:RoundedRectangle(cornerRadius:10))
    }
    @ViewBuilder func lines(_ value:String?, prefix:String, color:Color) -> some View {
        if let value, !value.isEmpty {
            Text(verbatim:value.components(separatedBy:"\n").map{prefix + $0}.joined(separator:"\n")).foregroundStyle(color)
        }
    }
}
