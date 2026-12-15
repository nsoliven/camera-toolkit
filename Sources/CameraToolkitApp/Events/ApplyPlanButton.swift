import SwiftUI

/// An Apply… button that spins while its plan is being checked. Apply…
/// opens the plan sheet only once every sorted file has been looked at;
/// until then the button shows that something is happening instead of
/// looking like the click did nothing, and it cannot start a second check.
/// The spinner takes the title's place at the title's width, so a bar laid
/// out for "Apply…" (`AdaptiveBar` measures once per width) never has to
/// make room. Its own view, so the check starting and ending redraws the
/// button and not the board around it.
struct ApplyPlanButton: View {
    /// Which plan the button asks for.
    enum Plan {
        /// Apply from a card or folder: its scan's root path.
        case under(String)
        /// Apply from an event's own board (it covers the event's family).
        case event(UUID)
    }

    let workspace: EventsWorkspace
    let title: String
    let plan: Plan
    let action: () -> Void

    var body: some View {
        let checking = switch plan {
        case .under(let root): workspace.isPreparingApply(onlyUnder: root)
        case .event(let id): workspace.isPreparingApply(forEvent: id)
        }
        Button(action: action) {
            Text(title)
                .opacity(checking ? 0 : 1)
                .overlay {
                    if checking {
                        ProgressView().controlSize(.small)
                    }
                }
        }
        .disabled(checking)
        .accessibilityLabel(checking ? "Checking where every sorted file is" : title)
    }
}
