import CrowCore
import CrowEngine
import CrowIPC
import Foundation

/// The merge train's verbs (crow#1978, ADR 0047): `get-merge-train` (`crow
/// merge-train status`, and the web's Merge train page) and
/// `get-merge-train-comparison` (`crow merge-train compare`). Both read what crowd
/// last planned. The train changes nothing on GitHub, so there is nothing to
/// control yet, and `crow flag` turns it on.
func makeMergeTrainHandlers(train: MergeTrain?) -> [String: CommandRouter.Handler] {
    let handlers: [String: CommandRouter.Handler] = [
        "get-merge-train": { params in
            let repo = params["repo"]?.stringValue
            return await MainActor.run { train?.statusJSON(repo: repo).objectValue } ?? off
        },
        "get-merge-train-comparison": { params in
            let repo = params["repo"]?.stringValue
            var days = 7
            if let given = params["days"], given != .null {
                let most = Int(MergeTrainLog.keptFor / 86_400)
                guard let value = given.intValue, (1...most).contains(value) else {
                    throw RPCError.invalidParams("days must be 1 to \(most)")
                }
                days = value
            }
            return await MainActor.run { train?.comparisonJSON(repo: repo, days: days).objectValue } ?? off
        },
    ]
    return handlers
}

/// No train (a test router).
private let off: [String: JSONValue] = ["enabled": .bool(false), "shadow": .bool(true), "repos": .array([])]
