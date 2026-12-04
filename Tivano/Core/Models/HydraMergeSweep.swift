import Foundation

/// Pure skip-decision logic for periodic Hydra recovery sweeps.
enum HydraMergeSweep {
    /// Whether a recovery sweep may skip loading a lead's history from disk.
    ///
    /// A lead with any unmerged landed head always loads. When the v2 job ledger is empty,
    /// the first sweep must load so any unmerged turn work is found; a later sweep skips
    /// only when a completed sweep memoized the same `updatedAt` with nothing pending.
    /// A non-empty ledger skips without loading only when every job in it is settled.
    static func canSkipHistoryLoad(
        memoUpdatedAt: Date?,
        currentUpdatedAt: Date,
        hasUnmergedLandedHead: Bool,
        ledgerIsEmpty: Bool,
        allJobsSettled: Bool = false
    ) -> Bool {
        guard !hasUnmergedLandedHead else { return false }
        if ledgerIsEmpty {
            guard let memoUpdatedAt else { return false }
            return memoUpdatedAt == currentUpdatedAt
        }
        return allJobsSettled
    }
}
