import AppKit
import LotroKit
import Observation

/// Something VoiceOver says by itself, because the bottom of the window changed.
struct Announcement: Equatable {
    let text: Message
    /// Whether it cuts off what VoiceOver is saying, instead of waiting for the end.
    let interrupts: Bool

    /// `nil` when the change isn't worth hearing about, or VoiceOver reads it anyway.
    init?(from old: Status, to new: Status) {
        let words = new.words, all = new.sentence
        let outage = new.outage?.title == old.outage?.title ? nil : new.outage?.line
        var said: [Message?], interrupts = false, wasUpdating = false
        if case .updating = old.phase { wasUpdating = true }

        switch (old.phase, new.phase) {
        case (.queued(let before), .queued(let now)): said = [now <= before / 2 ? words.detail : nil]
        case (.updating(let before), .updating(let now)) where before.isStuck == now.isStuck: return nil
        // It has been said already, and nobody asked or is waiting to play.
        case (.patchServerSilent, .checking) where new.isRetryingItself, (.checking, .patchServerSilent) where new.isRetryingItself && old.early == .idle: return nil
        // The game's own window comes to the front.
        case (.downloadingLanguage, .downloadingLanguage), (.downloadingFiles, .downloadingFiles), (.downloadingBullroarer, .downloadingBullroarer), (.checkingFiles, .checkingFiles), (.starting, .playing): return nil
        case (let before, let now) where before == now:
            if let problem = new.problem, problem != old.problem {
                (said, interrupts) = ([problem], true)
            } else if new.early == .waiting, old.early != .waiting {
                said = [all]
            } else {
                said = [Self.aboutWorld(old, new, outage)]
            }
        case (_, .ready): said = [wasUpdating || new.outage != nil ? "Game is up to date." : nil, new.outage == nil ? all : outage]
        case (_, .signingIn): said = [wasUpdating ? "Game is up to date." : nil]
        case (_, .needsSignIn(let message)):
            // The sign-in fields take the focus, so without a problem VoiceOver reads those.
            let problem = message == old.problem ? nil : message
            said = [wasUpdating ? "Game is up to date." : nil, problem ?? (wasUpdating ? words.title : nil), outage]
            interrupts = problem != nil
        case (_, .updating(let progress)): (said, interrupts) = ([all], progress.isStuck)
        case (_, .missing), (_, .updateFailed), (_, .languageFailed), (_, .offline), (_, .patchServerSilent), (_, .filesBroken), (_, .repairFailed), (_, .bullroarerFailed), (_, .error): (said, interrupts) = ([all], true)
        default: said = [all]
        }

        let parts = said.compactMap(\.self)
        guard let first = parts.first else { return nil }
        text = parts.dropFirst().reduce(first) { "\($0) \($1)" }
        self.interrupts = interrupts
    }

    /// Only where the window shows it.
    private static func aboutWorld(_ old: Status, _ new: Status, _ outage: Message?) -> Message? {
        switch new.phase {
        case .checking, .ready, .needsSignIn, .patchServerSilent:
            // A notification says it otherwise.
            if let world = new.world, world == old.world, old.outage != nil, new.outage == nil, !old.willTell { return "\(world) is back" }
            return outage
        case .offline where new.serversAreDown && !old.serversAreDown:
            return new.sentence
        default: return nil
        }
    }

    /// Posted for the whole app, because it may have no main window while it's behind others.
    @MainActor func post() async {
        // The cursor may move at the same time, and VoiceOver would name the field or button instead.
        // Cancelled if there's something newer to say by then.
        guard (try? await Task.sleep(for: .milliseconds(500))) != nil else { return }
        let priority = interrupts ? NSAccessibilityPriorityLevel.high : .medium
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested, userInfo: [.announcement: text.shown, .priority: priority.rawValue])
    }
}

/// Follows the model for as long as it's kept.
@MainActor final class StatusSpeaker {
    private let model: LauncherModel, say: (Announcement) -> Void
    /// What the next change is compared with.
    private var heard: Status

    init(model: LauncherModel, say: @escaping (Announcement) -> Void) {
        (self.model, self.say, heard) = (model, say, model.status)
        follow()
    }

    private func follow() {
        let status = withObservationTracking { model.status } onChange: { [weak self] in
            // Runs only once the model is done for now, so what it just passes through isn't said.
            Task { @MainActor in self?.follow() }
        }
        let announcement = Announcement(from: heard, to: status)
        // Places in the queue that weren't said add up until one is.
        if announcement == nil, case .queued = heard.phase, case .queued = status.phase { return }
        heard = status
        if let announcement, !model.isQuitting { say(announcement) }
    }
}
