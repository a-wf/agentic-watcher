import CAMCore
import Foundation

/// CAMCore-dependent eligibility for `ReadFailureIdentity` (declared in the
/// Foundation-only `PresentationPreferences.swift`): only a settled failed or
/// unmatched-failed invocation outside the active area, with a nonempty
/// session key and invocation ID, can be marked as read.
extension ReadFailureIdentity {
    init?(sessionKey: String, invocation: InvocationSnapshot) {
        guard !sessionKey.isEmpty, !invocation.id.isEmpty,
              !invocation.isInActiveArea,
              invocation.state == .failed || invocation.state == .unmatchedFailed else { return nil }
        self.sessionKey = sessionKey
        invocationID = invocation.id
    }
}
