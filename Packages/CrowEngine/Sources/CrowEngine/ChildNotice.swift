import CrowCore
import Foundation

// Child notices (crow#1831, behind the `threads.children` trial flag).
//
// A child `spawn-child` started tells its parent when its run ends, when its
// PR merges or closes, and when it opens a question or an approval, so the
// parent can act on it (merge the rollout after the Terraform PR, say)
// without a person noticing each step. A child's CI failures and review
// comments still go to the child alone, as auto-respond always sent them.
//
// The news is coalesced per parent: one notice waits at a time, one line per
// child with news since its last line, and a child's later events merge into
// its line until the parent takes the notice. One child adds at most one line
// per `defaults.childNoticeMinutes` (10). ``ChildNoticeController`` keeps the
// waiting notice and sends it through the session's input route; this file
// holds the rules.

/// What a child did that its parent hears about.
public enum ChildNoticeEvent: String, Sendable, Equatable, CaseIterable {
    /// A run completed, with no request open.
    case runEnded = "run_ended"
    /// A run failed.
    case runFailed = "run_failed"
    /// Its PR merged.
    case prMerged = "pr_merged"
    /// Its PR closed without merging.
    case prClosed = "pr_closed"
    /// It asked the operator a question.
    case question
    /// It waits on the operator's approval.
    case approval
}

/// One child's news since its last line in a notice: its events in the order
/// they last happened (each kind once), and what each one says.
public struct ChildNews: Sendable, Equatable {
    public struct Entry: Sendable, Equatable {
        public var event: ChildNoticeEvent
        /// What the line says with it: the PR's number, or the tool an
        /// approval is for.
        public var detail: String?
        /// The request a question or an approval is: once it is no longer
        /// open, the entry goes, since the child no longer waits on it.
        public var requestID: String?

        public init(event: ChildNoticeEvent, detail: String? = nil, requestID: String? = nil) {
            self.event = event
            self.detail = detail
            self.requestID = requestID
        }
    }

    public var childID: UUID
    /// The child's name when its latest event happened.
    public var childName: String
    public var entries: [Entry]
    /// When its first event since its last line happened.
    public var since: Date

    public init(childID: UUID, childName: String, entries: [Entry] = [], since: Date) {
        self.childID = childID
        self.childName = childName
        self.entries = entries
        self.since = since
    }

    /// The events, in order.
    public var events: [ChildNoticeEvent] { entries.map(\.event) }

    /// Add an event: one of a kind already here moves to the end with its
    /// new detail, so the line ends with the child's latest state.
    public mutating func add(_ entry: Entry, childName: String) {
        entries.removeAll { $0.event == entry.event }
        entries.append(entry)
        self.childName = childName
    }

    /// Merge `later` (the same child's newer news) into this one.
    public mutating func merge(_ later: ChildNews) {
        for entry in later.entries { add(entry, childName: later.childName) }
    }

    /// Drop the entries for requests that are no longer open. Returns
    /// whether any went.
    @discardableResult
    public mutating func dropRequests(where closed: (String) -> Bool) -> Bool {
        let before = entries.count
        entries.removeAll { $0.requestID.map(closed) ?? false }
        return entries.count != before
    }
}

public enum ChildNotice {
    /// Every notice line starts with this.
    public static let linePrefix = "[crow] Child"

    /// What the line says about one event.
    static func phrase(_ entry: ChildNews.Entry) -> String {
        switch entry.event {
        case .runEnded:
            return "run ended"
        case .runFailed:
            return "run failed"
        case .prMerged:
            return entry.detail.map { "PR #\($0) merged" } ?? "its PR merged"
        case .prClosed:
            return (entry.detail.map { "PR #\($0)" } ?? "its PR") + " closed without merging"
        case .question:
            return "waits on a question for the operator"
        case .approval:
            return "waits on an approval from the operator" + (entry.detail.map { " (\($0))" } ?? "")
        }
    }

    /// A name as the line quotes it: on one line, with no backtick to end
    /// the quote early.
    static func quoted(_ name: String) -> String {
        let flat = name.map { $0.isNewline || $0 == "`" ? " " : String($0) }.joined()
        return "`" + flat.trimmingCharacters(in: .whitespaces) + "`"
    }

    /// One child's line: its name and id, its events in order (the latest
    /// last), and how to read more. For example:
    ///
    ///     [crow] Child `api-retry-backoff` (<id>): PR #12 merged. `crow get-session --session <id>`
    public static func line(_ news: ChildNews) -> String {
        let id = news.childID.uuidString
        let events = news.entries.map(phrase).joined(separator: ", then ")
        return "\(linePrefix) \(quoted(news.childName)) (\(id)): \(events). `crow get-session --session \(id)`"
    }

    /// The notice: one line per child, in the order their news began, and a
    /// trailing newline, which submits it in a terminal.
    public static func text(_ news: [ChildNews]) -> String {
        news.map(line).joined(separator: "\n") + "\n"
    }

    /// The line crowd logs once per notice delivered:
    /// `[ChildNotice] parent=<id> children=<ids> events=<kinds>`, each list
    /// comma-separated, the kinds once each in the order first seen.
    public static func logLine(parent: UUID, news: [ChildNews]) -> String {
        var kinds: [String] = []
        for event in news.flatMap(\.events) where !kinds.contains(event.rawValue) { kinds.append(event.rawValue) }
        return "[ChildNotice] parent=\(parent.uuidString) children=\(news.map(\.childID.uuidString).joined(separator: ",")) "
            + "events=\(kinds.joined(separator: ","))"
    }

    /// The children whose news can go in a notice now: none of their lines
    /// went to the parent in the last `interval` seconds. The others wait.
    public static func ready(
        _ news: [ChildNews], lastLine: [UUID: Date], interval: TimeInterval, now: Date
    ) -> [ChildNews] {
        news.filter { news in
            guard let last = lastLine[news.childID] else { return true }
            return now.timeIntervalSince(last) >= interval
        }
    }

    /// What one committed batch of a child's runtime events tells its parent:
    /// a run that completed (only when no request is open after it, `requestOpen`)
    /// or failed, and each request that opened pending, with its id. A turn
    /// read back from the transcript, an interrupted or cancelled run, and a
    /// request that opened already answered say nothing.
    public static func events(from runtime: [AgentRuntimeEvent], requestOpen: Bool) -> [ChildNews.Entry] {
        var out: [ChildNews.Entry] = []
        for event in runtime {
            switch event.body {
            case .turnCompleted(let turn) where turn.imported != true:
                switch turn.status {
                case .completed where !requestOpen:
                    out.append(ChildNews.Entry(event: .runEnded))
                case .failed:
                    out.append(ChildNews.Entry(event: .runFailed))
                default:
                    break
                }
            case .requestOpened(let request) where request.status == .pending:
                if request.kind == .userInput {
                    out.append(ChildNews.Entry(event: .question, requestID: request.requestID))
                } else {
                    out.append(ChildNews.Entry(event: .approval, detail: request.toolName, requestID: request.requestID))
                }
            default:
                continue
            }
        }
        return out
    }

    /// The requests a batch closed: answered, expired or cancelled. Their
    /// questions and approvals are no longer news.
    public static func closedRequests(from runtime: [AgentRuntimeEvent]) -> [String] {
        runtime.compactMap { event in
            if case .requestResolved(let request) = event.body { return request.requestID }
            return nil
        }
    }
}
