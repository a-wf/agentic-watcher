import CAMCore
import SwiftUI

/// Draws an optional local-model accent over a pet sprite: a small system
/// symbol in the top-trailing corner and/or a brief 2–3 pt bob. The sprite
/// row (the factual status) is never replaced. With Reduce Motion there is
/// no bob or transition (a symbol, if any, appears statically).
struct PetExpressionAccent: ViewModifier {
    let overlay: PetExpressionOverlay?
    let reduceMotion: Bool
    /// Symbol point size (scaled to the sprite).
    let symbolSize: CGFloat
    let bobHeight: CGFloat

    @State private var lifted = false

    func body(content: Content) -> some View {
        content
            .offset(y: lifted ? -bobHeight : 0)
            .overlay(alignment: .topTrailing) {
                if let symbol = overlay?.symbolName {
                    Image(systemName: symbol)
                        .font(.system(size: symbolSize, weight: .semibold))
                        .foregroundStyle(Theme.reported)
                        .shadow(color: .black.opacity(0.35), radius: 1)
                        .transition(reduceMotion ? .identity : .opacity)
                        .accessibilityHidden(true)
                }
            }
            .animation(reduceMotion ? nil : Animation.easeOut(duration: 0.2), value: overlay?.id)
            .onChange(of: overlay?.id) { _ in bob() }
    }

    private func bob() {
        guard !reduceMotion, overlay?.bobs == true else {
            lifted = false
            return
        }
        withAnimation(.easeOut(duration: 0.15)) { lifted = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
            withAnimation(.easeIn(duration: 0.2)) { lifted = false }
        }
    }
}
