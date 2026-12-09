import Foundation

/// The Manager slash-command the board / `crow:auto` / `crow:explore` watcher
/// types to bootstrap a session (CROW-1149). `explore` selects the read-only
/// seed (`/crow-workspace --explore` / `/crow-batch-workspace --explore`);
/// otherwise the existing implement/build path. `unattended` marks a start no
/// one is watching (#1608): the skill then embeds only comments from the repo's
/// owners, members and collaborators. Flags precede URLs so a ticket URL cannot
/// be mistaken for one. Newline-terminated because `TerminalRouter.send` turns
/// newlines into Enter.
public func workspaceLaunchCommand(urls: [String], explore: Bool, unattended: Bool = false) -> String {
    let flags = (explore ? "--explore " : "") + (unattended ? "--unattended " : "")
    if urls.count == 1 {
        return "/crow-workspace \(flags)\(urls[0])\n"
    }
    return "/crow-batch-workspace \(flags)" + urls.joined(separator: " ") + "\n"
}

/// What the `crow:auto` / `crow:explore` watcher types. A label starts the
/// session with no one at the Manager, whether `/crow-backlog-brief`'s auto
/// kick-off or a person applied it, so the start is always unattended: a
/// comment posted after the label, by someone outside the repo, never reaches
/// the session's prompt.
public func autoDispatchLaunchCommand(urls: [String], explore: Bool) -> String {
    workspaceLaunchCommand(urls: urls, explore: explore, unattended: true)
}
