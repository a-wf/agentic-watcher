import CAMCore
import SwiftUI

/// Pets page entry for the experimental 3D pet: a session-only species and Show/Hide
/// toggle (off at every launch), the current state and, after a failure,
/// the reason and a Try Again button. Separate from the 2D pet settings.
struct Pet3DSection: View {
    @ObservedObject var coordinator: Pet3DCoordinator

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(L("3D pet (experimental)"))
                .font(.system(size: 11, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            Picker(L("3D pet species"), selection: Binding(
                get: { coordinator.species },
                set: { coordinator.selectSpecies($0) }
            )) {
                ForEach(Pet3DSpecies.allCases, id: \.self) { species in
                    Text(verbatim: L(species.label)).tag(species)
                }
            }
            .pickerStyle(.menu)
            .controlSize(.small)
            .font(.system(size: 11))
            .accessibilityHint(L("Chooses the 3D pet for this session."))
            Toggle(L("Show 3D pet"), isOn: Binding(
                get: { coordinator.state.isRequested },
                set: { coordinator.setShown($0) }
            ))
            .toggleStyle(.checkbox)
            .font(.system(size: 11))
            .help(L("Shows the selected 3D pet in its own window for this session. It starts hidden each time the app opens."))
            .accessibilityHint(L("Shows or hides the experimental 3D pet, separately from the desktop pet."))
            if let reactions = coordinator.reactions {
                Pet3DKeyboardActivityToggle(reactions: reactions)
            }
            switch coordinator.state {
            case .hidden:
                note(L("Off. Separate from the desktop pet above and not saved: it starts hidden each time the app opens."))
            case .loading:
                note(L("Loading the 3D pet…"))
            case .shown:
                note(L("Drag the pet to reposition its window, or click it to make it hop. With Reduce Motion, it stays still and lights up when clicked."))
                note(L("It briefly reacts to verified Copilot activity (the same facts and settings as the desktop pet) and greets the desktop pet when they meet. Hide it to turn this off."))
            case .failed(let failure):
                Label {
                    Text(verbatim: L(failure.message)).fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "exclamationmark.triangle")
                }
                .font(.system(size: 10.5))
                .foregroundStyle(Theme.warning)
                HStack(spacing: 8) {
                    Button(L("Try Again")) { coordinator.retry() }
                        .buttonStyle(.borderless)
                        .font(.system(size: 11))
                        .accessibilityHint(L("Tries once more to show the selected 3D pet. Nothing retries automatically."))
                    Text(L("Only the 3D pet is affected; the other pets keep working."))
                        .font(.system(size: 10.5))
                        .foregroundStyle(Theme.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func note(_ text: String) -> some View {
        Text(verbatim: text)
            .font(.system(size: 10.5))
            .foregroundStyle(Theme.textTertiary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// Session-only, off-by-default coarse keyboard activity option and its
/// status (see `Pet3DKeyboardActivity.swift`).
private struct Pet3DKeyboardActivityToggle: View {
    @ObservedObject var reactions: Pet3DReactionDirector

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Toggle(L("React to keyboard activity"), isOn: Binding(
                get: { reactions.keyboardEnabled },
                set: { reactions.setKeyboardEnabled($0) }
            ))
            .toggleStyle(.checkbox)
            .font(.system(size: 11))
            .help(L("Lets the 3D pet notice that some key was pressed, for this session only. Which keys and any text are never read, kept or sent. Each reaction gives the 3D pet's own page only its remaining life and expiry time (which shows roughly when a key press was noticed), kept in memory and never saved or sent anywhere else."))
            .accessibilityHint(L("Optional and off at every launch. Uses only whether any key was pressed, at most once every 5 seconds."))
            Text(verbatim: L(reactions.keyboardStatus.message))
                .font(.system(size: 10.5))
                .foregroundStyle(reactions.keyboardStatus == .unavailable ? Theme.warning : Theme.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// Passed from the app delegate through the status popover to the Pets
/// page. Optional: without it the section is simply omitted (never traps).
private struct Pet3DCoordinatorKey: EnvironmentKey {
    static let defaultValue: Pet3DCoordinator? = nil
}

extension EnvironmentValues {
    var pet3DCoordinator: Pet3DCoordinator? {
        get { self[Pet3DCoordinatorKey.self] }
        set { self[Pet3DCoordinatorKey.self] = newValue }
    }
}
