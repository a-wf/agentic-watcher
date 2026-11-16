import Foundation

/// Panel tab shown below the header.
enum PanelTab: String, CaseIterable {
    case agents
    case tokens
}

/// View selected in the Tokens tab's sub-tabs.
enum TokensView: String, CaseIterable {
    case home
    case models
    case sessions
    case tools
}
