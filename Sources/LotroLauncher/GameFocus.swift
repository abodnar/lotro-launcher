import AppKit

/// Windows of CrossOver programs open behind the app that started them, so the front has to be handed over.
/// Returns true once there's nothing left to do: the program is in front, or the person has moved on to something else.
@MainActor func handFront(toProgram prefix: String) -> Bool {
    // Until its first window opens, the program isn't a regular app yet.
    let program = NSWorkspace.shared.runningApplications.first {
        $0.activationPolicy == .regular && $0.localizedName?.lowercased().hasPrefix(prefix) == true
    }
    guard let program else { return false }
    guard NSApp.isActive, !program.isActive else { return true }
    NSApp.yieldActivation(to: program)
    program.activate(from: .current)
    // The next look tells whether it worked.
    return false
}
