import CrowCore
import CrowIPC
import Foundation

/// The files attached in New before the session that gets them exists.
///
/// The box uploads each one to the artifact folder of an id it made up
/// (`POST /artifacts/<draft>`, the route a session's composer uses), then
/// sends that id and the stored names with the start as `attachments`:
/// `{"draft": "<uuid>", "names": ["drop-….png"]}`. `spawn-child` and
/// `create-manager` check the files before they create anything, and copy them
/// into the new session's own folder once it has an id. They are copied, not
/// moved: a start that is refused, or whose answer is lost, goes back in the
/// box with its files.
///
/// Never taken over MCP: a remote caller has no way to upload one.
public struct StartAttachments: Equatable, Sendable {
    public static let paramKey = "attachments"
    /// The most files one start takes.
    /// A video brings its transcript and stills along.
    public static let maxFiles = 100

    public var draft: UUID
    public var names: [String]

    public init(draft: UUID, names: [String]) {
        self.draft = draft
        self.names = names
    }

    /// Why the param can't be used.
    public struct Invalid: Error, LocalizedError, Equatable, Sendable {
        public var message: String
        public init(_ message: String) { self.message = message }
        public var errorDescription: String? { message }
    }

    /// The `attachments` param, or nil when there is none (or it names no file).
    public static func from(params: [String: JSONValue]) throws -> StartAttachments? {
        guard let raw = params[paramKey], raw != .null else { return nil }
        guard let object = raw.objectValue, let items = object["names"]?.arrayValue,
              let draft = object["draft"]?.stringValue.flatMap(UUID.init(uuidString:)) else {
            throw Invalid("attachments must be {draft: <uuid>, names: [<uploaded file name>, …]}")
        }
        let names = try items.map { item in
            guard let name = item.stringValue, !name.isEmpty else {
                throw Invalid("attachments.names must be uploaded file names")
            }
            return name
        }
        guard names.count <= maxFiles else { throw Invalid("Attach at most \(maxFiles) files to one start.") }
        return names.isEmpty ? nil : StartAttachments(draft: draft, names: names)
    }

    /// The files where they were uploaded. Throws, before anything is created,
    /// for a name outside the draft's folder or a file that is gone.
    public func uploaded(
        folder: (UUID) -> URL = { ArtifactPaths.dir(sessionID: $0) }
    ) throws -> [AgentRuntimeAttachment] {
        do {
            return try AgentAttachments.resolve(sessionID: draft, names: names, folder: folder(draft))
        } catch AgentAttachments.Problem.missing(let name) {
            throw Invalid("The attached file \(name) isn't on this machine any more. Attach it again.")
        } catch AgentAttachments.Problem.outsideFolder(let name) {
            throw Invalid("\(name) isn't an uploaded file.")
        }
    }

    /// Copies `files` into `session`'s artifact folder, so the session shows
    /// them and owns them. The session exists by now, so this doesn't fail it:
    /// a file that can't be copied is handed over where it was uploaded.
    public static func adopt(
        _ files: [AgentRuntimeAttachment], into session: UUID,
        folder: (UUID) -> URL = { ArtifactPaths.dir(sessionID: $0) }
    ) -> [AgentRuntimeAttachment] {
        guard !files.isEmpty else { return [] }
        let dir = folder(session)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch {
            CrowLog.info("[attachments] no folder for \(session.uuidString): \(error.localizedDescription)")
            return files
        }
        return files.map { file in
            let target = dir.appendingPathComponent(file.name, isDirectory: false)
            do {
                try FileManager.default.copyItem(at: URL(fileURLWithPath: file.path), to: target)
                return AgentRuntimeAttachment(path: target.path, name: file.name)
            } catch {
                CrowLog.info(
                    "[attachments] \(file.name) wasn't copied to \(session.uuidString): \(error.localizedDescription)")
                return file
            }
        }
    }

    /// `prompt` with what was said in the attached recordings after it, so the
    /// agent reads it without opening a file. The video itself is a path.
    public static func prompt(_ prompt: String, transcriptsOf files: [AgentRuntimeAttachment]) -> String {
        let texts = files.compactMap(StartTranscript.section(for:))
        return ([prompt] + texts).filter { !$0.isEmpty }.joined(separator: "\n\n")
    }

    /// `prompt` with the files listed after it, for a Manager: its brief is
    /// one text (a terminal's launch argument, an SDK Manager's first
    /// message). The list reads as the runner's own does
    /// (`attachmentContent`, bridge.mjs).
    public static func prompt(_ prompt: String?, listing files: [AgentRuntimeAttachment]) -> String? {
        guard !files.isEmpty else { return prompt }
        let prompt = Self.prompt(prompt ?? "", transcriptsOf: files)
        let list = (["Attached files:"] + files.map { "- \($0.path)" }).joined(separator: "\n")
        guard !prompt.isEmpty else { return list }
        return prompt + "\n\n" + list
    }
}
