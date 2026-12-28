import Foundation
import Testing
@testable import CrowCore

@Test func notificationEventAllCasesCount() {
    // 5 agent/PR events + 12 automation events (CROW-768, plus autoMergeBlocked
    // in #888, autoRebaseStuck in #944, claudeOutsideReadsBlocked in CROW-1527,
    // agentExited in CROW-1540, agentRuntimeFallback in crow#1618 and
    // ciQueueDecision in crow#1787 and reviewFailed in crow#1921).
    #expect(NotificationEvent.allCases.count == 17)
}

@Test func autoMergeBlockedIsAnAutomationEvent() {
    // The daemon pushes it at the point the watcher gives up — no client can
    // derive it from polled state, because a permanent skip latches and no
    // later poll re-announces it (#888).
    #expect(NotificationEvent.autoMergeBlocked.isAutomationEvent)
    // Harsh by design: unlike its `autoMergeEnabled` sibling this one means
    // "Crow stopped and needs you", not "Crow handled it".
    #expect(NotificationEvent.autoMergeBlocked.defaultSound == "Basso")
}

@Test func notificationEventDefaultSoundsNonEmpty() {
    for event in NotificationEvent.allCases {
        #expect(!event.defaultSound.isEmpty)
    }
}

@Test func notificationEventDisplayNamesNonEmpty() {
    for event in NotificationEvent.allCases {
        #expect(!event.displayName.isEmpty)
        #expect(!event.description.isEmpty)
    }
}

// MARK: - from() mapping

@Test func fromStopMapsToTaskComplete() {
    #expect(NotificationEvent.from(eventName: "Stop") == .taskComplete)
}

@Test func fromPreToolUseAskUserQuestionMapsToAgentWaiting() {
    #expect(NotificationEvent.from(eventName: "PreToolUse", toolName: "AskUserQuestion") == .agentWaiting)
}

@Test func fromPreToolUseOtherToolReturnsNil() {
    #expect(NotificationEvent.from(eventName: "PreToolUse", toolName: "Bash") == nil)
    #expect(NotificationEvent.from(eventName: "PreToolUse") == nil)
}

@Test func fromPermissionRequestMapsToAgentWaiting() {
    #expect(NotificationEvent.from(eventName: "PermissionRequest") == .agentWaiting)
}

@Test func fromNotificationPermissionPromptMapsToAgentWaiting() {
    #expect(NotificationEvent.from(eventName: "Notification", notificationType: "permission_prompt") == .agentWaiting)
}

@Test func fromNotificationOtherTypeReturnsNil() {
    #expect(NotificationEvent.from(eventName: "Notification", notificationType: "info") == nil)
    #expect(NotificationEvent.from(eventName: "Notification") == nil)
}

@Test func fromUnknownEventReturnsNil() {
    #expect(NotificationEvent.from(eventName: "Start") == nil)
    #expect(NotificationEvent.from(eventName: "PostToolUse") == nil)
    #expect(NotificationEvent.from(eventName: "") == nil)
}

// MARK: - Codable round-trip

@Test func notificationEventCodableRoundTrip() throws {
    for event in NotificationEvent.allCases {
        let data = try JSONEncoder().encode(event)
        let decoded = try JSONDecoder().decode(NotificationEvent.self, from: data)
        #expect(decoded == event)
    }
}

// MARK: - PR transition events

@Test func changesRequestedAndChecksFailingArePresent() {
    #expect(NotificationEvent.allCases.contains(.changesRequested))
    #expect(NotificationEvent.allCases.contains(.checksFailing))
}

@Test func prTransitionEventsHaveDistinctDefaultSounds() {
    // Different default sounds so the two events are audibly distinct.
    #expect(NotificationEvent.changesRequested.defaultSound != NotificationEvent.checksFailing.defaultSound)
}

// MARK: - Automation events (CROW-768)

@Test func automationEventsArePresentAndClassified() {
    let automation: [NotificationEvent] = [
        .autoWorkspaceCreated, .autoMergeEnabled, .autoMergeBlocked, .autoRebasePushed,
        .autoRebaseConflicts, .autoRebaseStuck, .claudeOutsideReadsBlocked, .agentExited,
        .agentRuntimeFallback, .ciQueueDecision, .reviewFailed, .configReloaded,
    ]
    for event in automation {
        #expect(NotificationEvent.allCases.contains(event))
        #expect(event.isAutomationEvent)
    }
    // Everything else is derived from hooks / PR polling, not pushed.
    for event in NotificationEvent.allCases where !automation.contains(event) {
        #expect(!event.isAutomationEvent)
    }
}

@Test func automationEventsNeverArriveAsHookEvents() {
    // `from` maps raw Claude Code hook names; automation events are pushed by the
    // daemon's watchers and must not be reachable through that mapper.
    for event in NotificationEvent.allCases where event.isAutomationEvent {
        #expect(NotificationEvent.from(eventName: event.rawValue) == nil)
    }
}

@Test func rebaseConflictsSoundsDistinctFromRebaseSuccess() {
    // Acceptance criterion: an attention event must be audibly distinguishable
    // from the success event beside it.
    #expect(NotificationEvent.autoRebaseConflicts.defaultSound
            != NotificationEvent.autoRebasePushed.defaultSound)
    // Same rule for the third auto-rebase outcome (#944): "stuck" is the one
    // that needs a human, so it must not sound like "rebased".
    #expect(NotificationEvent.autoRebaseStuck.defaultSound
            != NotificationEvent.autoRebasePushed.defaultSound)
}

@Test func claudeOutsideReadsBlockedIsAnAutomationEvent() {
    // Pushed by the daemon at launch (CROW-1527); no hook or poll carries it.
    #expect(NotificationEvent.claudeOutsideReadsBlocked.isAutomationEvent)
    #expect(NotificationEvent.claudeOutsideReadsBlocked.defaultVoiceEnabled)
    #expect(NotificationEvent.from(eventName: "claudeOutsideReadsBlocked") == nil)
}

@Test func agentExitedIsAnAutomationEvent() {
    // Pushed by the daemon when auto-respond or the exit monitor finds a work
    // session's agent gone to a shell (CROW-1540). Nothing runs there until a
    // human relaunches it, so it is on by default and sounds like it.
    #expect(NotificationEvent.agentExited.isAutomationEvent)
    #expect(NotificationEvent.agentExited.defaultVoiceEnabled)
    #expect(NotificationEvent.agentExited.defaultSound == "Basso")
    #expect(NotificationEvent.from(eventName: "agentExited") == nil)
}

@Test func agentRuntimeFallbackIsAHarshAutomationEvent() {
    // crowd pushes it when it moves a crash-looping SDK session back to the
    // terminal (crow#1618); the session then waits for a human.
    #expect(NotificationEvent.agentRuntimeFallback.isAutomationEvent)
    #expect(NotificationEvent.agentRuntimeFallback.defaultSound == "Basso")
    #expect(NotificationEvent.agentRuntimeFallback.defaultVoiceEnabled)
}

@Test func ciQueueDecisionIsAnAutomationEventThatSpeaks() {
    // crow#1787: the CI queue controller pushes it when only the operator can
    // move a queue on, so it speaks and chimes like `agentWaiting`.
    #expect(NotificationEvent.ciQueueDecision.isAutomationEvent)
    #expect(NotificationEvent.ciQueueDecision.defaultSound == "Funk")
    #expect(NotificationEvent.ciQueueDecision.defaultVoiceEnabled)
}
