import CrowCore
import CrowIPC
import Foundation

/// The schedules a runner's Claude Code holds inside its own process
/// (crow#1818): a dynamic loop's next wakeup (`ScheduleWakeup`) and the crons
/// it armed (`CronCreate`, until `CronDelete`). The runner reports no such
/// state; crowd folds it from the session's tool calls. A session-only
/// schedule dies with the `claude` process, so parking the runner while one is
/// armed would drop it, and a durable one wouldn't fire until the next input
/// woke the session. ``AgentRuntimeSupervisor`` parks no runner while
/// ``isArmed(at:)``.
///
/// What a call says it armed is read from its input and its answer. When the
/// answer can't be read, the fold keeps the runner up longer, never shorter:
/// a wakeup for its asked delay, a cron for ``cronCap``.
struct AgentArmedSchedules: Equatable, Sendable {
    /// One finished tool call to a scheduling tool.
    struct Call: Equatable, Sendable {
        var itemID: String
        var toolName: String
        var completedAt: Date
        /// `ScheduleWakeup`: `stop: true` cancels the loop's pending wakeup.
        var stop = false
        var delaySeconds: Double?
        /// `CronCreate`.
        var cron: String?
        var recurring: Bool?
        var durable: Bool?
        /// `CronDelete`: the id of the job it deletes.
        var id: String?
        var output: String = ""
    }

    /// The tools whose calls arm or cancel a schedule.
    static let toolNames = ["ScheduleWakeup", "CronCreate", "CronDelete"]
    /// How long after its due time a wakeup or one-shot cron still holds the
    /// runner: the turn it starts may be a moment late.
    static let grace: TimeInterval = 2 * 60
    /// How long a cron holds the runner when its end can't be worked out: a
    /// recurring one, which Claude Code expires after a week, or a one-shot
    /// whose next run isn't a plain time.
    static let cronCap: TimeInterval = 7 * 24 * 60 * 60

    /// When the loop's pending wakeup is due, plus ``grace``.
    private(set) var wakeupUntil: Date?
    /// Each armed cron by its job id, and until when it holds the runner.
    private(set) var crons: [String: Date] = [:]
    /// The durable crons (`durable: true`), which outlive the process.
    private(set) var durable: Set<String> = []

    /// Whether a schedule is still armed at `now`.
    func isArmed(at now: Date) -> Bool {
        if let wakeupUntil, wakeupUntil > now { return true }
        return crons.values.contains { $0 > now }
    }

    /// The `claude` process ended: its session-only schedules went with it.
    /// Durable crons stay, as Claude Code keeps them on disk.
    mutating func processEnded() {
        wakeupUntil = nil
        crons = crons.filter { durable.contains($0.key) }
    }

    /// Fold one finished call in. `timeZone`: where Claude Code reads a cron's
    /// fields, the machine's own.
    mutating func apply(_ call: Call, timeZone: TimeZone = .current) {
        switch call.toolName {
        case "ScheduleWakeup":
            if call.stop {
                wakeupUntil = nil
            } else if let delay = Self.wakeupDelay(call) {
                // One pending wakeup per loop: a new one replaces it.
                wakeupUntil = call.completedAt.addingTimeInterval(delay + Self.grace)
            }
        case "CronCreate":
            let id = Self.jobID(in: call.output) ?? call.itemID
            crons[id] = Self.cronUntil(call, timeZone: timeZone)
            if call.durable == true { durable.insert(id) } else { durable.remove(id) }
        case "CronDelete":
            if let id = call.id {
                crons[id] = nil
                durable.remove(id)
            }
        default:
            break
        }
    }

    /// Whether `call` speaks for the process that started at `processStart`:
    /// made since, or a durable cron, which Claude Code keeps on disk, or a
    /// delete, which only ever removes. A call read back from a transcript
    /// (crow#1686) ran in an earlier process.
    static func counts(_ call: Call, forProcessSince processStart: Date) -> Bool {
        call.completedAt >= processStart || call.durable == true || call.toolName == "CronDelete"
    }

    /// The calls in order, keeping those that ``counts(_:forProcessSince:)``.
    static func folding(_ calls: [Call], since processStart: Date, timeZone: TimeZone = .current) -> Self {
        var out = Self()
        for call in calls where counts(call, forProcessSince: processStart) {
            out.apply(call, timeZone: timeZone)
        }
        return out
    }

    // MARK: - Reading a call

    /// The delay the wakeup's answer reports ("… (in 1240s)"), else the one
    /// it asked for, within the tool's 60 s to 1 h.
    static func wakeupDelay(_ call: Call) -> TimeInterval? {
        if let range = call.output.range(of: #"\(in (\d+)s\)"#, options: .regularExpression) {
            let digits = call.output[range].dropFirst(4).dropLast(2)
            if let seconds = Double(digits) { return seconds }
        }
        return call.delaySeconds.map { min(max($0, 60), 3600) }
    }

    /// The job id in `CronCreate`'s answer ("Scheduled one-shot task 49eb2683 (…)").
    static func jobID(in output: String) -> String? {
        guard let range = output.range(of: #"\b(task|job) [0-9A-Za-z_-]{4,}\b"#, options: .regularExpression) else {
            return nil
        }
        return output[range].split(separator: " ").last.map(String.init)
    }

    /// Until when a cron holds the runner: a one-shot until just after it
    /// fires, when its fields name a plain next time; else ``cronCap``.
    static func cronUntil(_ call: Call, timeZone: TimeZone) -> Date {
        let capped = call.completedAt.addingTimeInterval(cronCap)
        guard call.recurring == false, let cron = call.cron,
              let next = nextRun(cron, after: call.completedAt, timeZone: timeZone) else { return capped }
        return min(next.addingTimeInterval(grace), capped)
    }

    /// The next time a five-field cron fires after `date`, when its minute and
    /// hour are plain numbers and its other fields plain numbers or `*`. Nil
    /// for ranges, lists and steps.
    static func nextRun(_ cron: String, after date: Date, timeZone: TimeZone) -> Date? {
        let fields = cron.split(whereSeparator: \.isWhitespace).map(String.init)
        guard fields.count == 5 else { return nil }
        // Each field as a number, nil for `*`; a range, list or step fails.
        var values: [Int?] = []
        for field in fields {
            if field == "*" {
                values.append(nil)
            } else if let value = Int(field) {
                values.append(value)
            } else {
                return nil
            }
        }
        guard let minute = values[0], let hour = values[1] else { return nil }
        var parts = DateComponents(hour: hour, minute: minute)
        parts.day = values[2]
        parts.month = values[3]
        // Cron counts Sunday as 0 (or 7); Calendar as 1.
        if let weekday = values[4] { parts.weekday = weekday % 7 + 1 }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar.nextDate(after: date, matching: parts, matchingPolicy: .strict)
    }
}

extension AgentArmedSchedules.Call {
    /// A runner's `item.upserted` payload, when it is a finished call to a
    /// scheduling tool that didn't fail.
    init?(event payload: [String: JSONValue]) {
        guard payload["kind"]?.stringValue == "tool_call", payload["status"]?.stringValue == "completed",
              payload["is_error"]?.boolValue != true,
              let tool = payload["tool_name"]?.stringValue, AgentArmedSchedules.toolNames.contains(tool),
              let at = payload["completed_at"]?.stringValue.flatMap(RuntimeSessionStatus.parseTimestamp)
        else { return nil }
        let input = payload["input"]?.objectValue ?? [:]
        self.init(
            itemID: payload["item_id"]?.stringValue ?? "", toolName: tool, completedAt: at,
            stop: input["stop"]?.boolValue == true,
            delaySeconds: input["delaySeconds"]?.doubleValue ?? input["delaySeconds"]?.intValue.map(Double.init),
            cron: input["cron"]?.stringValue, recurring: input["recurring"]?.boolValue,
            durable: input["durable"]?.boolValue, id: input["id"]?.stringValue,
            output: payload["output_text"]?.stringValue ?? "")
    }

    /// A stored item, read back after a crowd restart.
    init?(item: AgentRuntimeItem) {
        guard item.kind == .toolCall, item.status == .completed, item.isError != true,
              let tool = item.toolName, AgentArmedSchedules.toolNames.contains(tool),
              let at = item.completedAt.flatMap(RuntimeSessionStatus.parseTimestamp)
        else { return nil }
        func bool(_ key: String) -> Bool? {
            if case .bool(let value)? = item.input?[key] { return value }
            return nil
        }
        var delay: Double?
        if case .number(let value)? = item.input?["delaySeconds"] { delay = value }
        self.init(
            itemID: item.itemID, toolName: tool, completedAt: at, stop: bool("stop") == true,
            delaySeconds: delay, cron: item.input?["cron"]?.stringValue, recurring: bool("recurring"),
            durable: bool("durable"), id: item.input?["id"]?.stringValue, output: item.outputText ?? "")
    }
}
