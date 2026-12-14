import Foundation

/// Groups the many raw audit `action` verbs (review, review-req, nudge, merge, ban,
/// poll-failed, …) into the handful of activity *types* the panel lets you filter by
/// with toggle chips. Pure + in the shared core so the mapping is unit-tested and can
/// be reused verbatim by the Linux front-end. UI concerns (chip tint) stay in the view
/// layer; this only owns the taxonomy, a display title, and an SF Symbol name.
public enum AuditCategory: String, CaseIterable, Sendable {
    /// Reviewing PRs — a manual Review-PRs spawn or an auto review-request pickup.
    case review
    /// Responding to review comments left on my own PRs (the review-reply agent), and to my
    /// own `!Diplomat` comments on a PR.
    case reply
    /// Resolve-conflicts agents (manual wizard or the my-PR conflict reconciler).
    case conflicts
    /// Fix-CI agents (the my-PR CI reconciler).
    case ci
    /// Full E2E repo audits.
    case audit
    /// Fix-issues agents working the repo's open issues, and my `!Diplomat` comments on one.
    case issues
    /// The API-error watcher nudging a stalled agent back to work.
    case apiRestart
    /// Out-of-quota stall handling. The auto-resume itself is currently disabled (a
    /// quota-limited agent can't progress until its window resets, so it's left alone),
    /// but its historical `quota-stall` entries — and any future re-enablement — get
    /// their own type rather than being lumped in with System.
    case quota
    /// Merging a PR (and merge failures).
    case merge
    /// Prompt-injection bans / un-bans.
    case bans
    /// The Slack watcher: pings, triage outcomes, investigations, poll health.
    case comms
    /// The Diplomacy Network: offers and their outcomes, pools joined and left, the daemon.
    case network
    /// Everything else: device kills/repairs, allocator install, poll + spawn health.
    case system

    /// Chip label shown to the user.
    public var title: String {
        switch self {
        case .review:     return "Reviews"
        case .reply:      return "Replies"
        case .conflicts:  return "Conflicts"
        case .ci:         return "CI fixes"
        case .audit:      return "Audit"
        case .issues:     return "Issues"
        case .apiRestart: return "API restart"
        case .quota:      return "Out of quota"
        case .merge:      return "Merges"
        case .bans:       return "Bans"
        case .comms:      return "Comms"
        case .network:    return "Network"
        case .system:     return "System"
        }
    }

    /// SF Symbol name for the chip (plain string — Core stays SwiftUI-free).
    public var symbol: String {
        switch self {
        case .review:     return "checklist"
        case .reply:      return "arrowshape.turn.up.left.fill"
        case .conflicts:  return "arrow.triangle.merge"
        case .ci:         return "hammer.fill"
        case .audit:      return "ladybug.fill"
        case .issues:     return "wrench.and.screwdriver.fill"
        case .apiRestart: return "bolt.fill"
        case .quota:      return "hourglass"
        case .merge:      return "checkmark.seal.fill"
        case .bans:       return "hand.raised.fill"
        case .comms:      return "bubble.left.and.bubble.right.fill"
        case .network:    return "globe"
        case .system:     return "gearshape.fill"
        }
    }

    /// Stable left-to-right order for the filter chips (declaration order).
    public static var displayOrder: [AuditCategory] { allCases }

    /// Map one audit `action` verb to its filter category. Unknown/new verbs fall
    /// through to `.system` so a chip still covers them rather than the row vanishing.
    public static func of(action: String) -> AuditCategory {
        switch action {
        case "review", "review-req", "pipeline-review", "pipeline-rate":
            return .review
        case "review-reply", CommandConfig.prKind:
            return .reply
        case "conflicts":
            return .conflicts
        case "ci", "ci-shared":
            return .ci
        case "audit":
            return .audit
        case "issues", "community-issue", "pipeline-fix", "pipeline-fracture", CommandConfig.issueKind:
            return .issues
        case "nudge":
            return .apiRestart
        case "quota-stall", "quota-resume":
            return .quota
        case "merge", "merge-failed", "pipeline-merge":
            return .merge
        case "ban", "unban", "comms-ban":
            return .bans
        case NetworkAudit.offer, NetworkAudit.claimed, NetworkAudit.done,
             NetworkAudit.failed, NetworkAudit.withdraw, NetworkAudit.unavailable,
             NetworkAudit.join, NetworkAudit.invite, NetworkAudit.leave,
             NetworkAudit.start, NetworkAudit.stop:
            return .network
        case "comms-ping", "comms-review", "comms-fix", "comms-bump", "comms-investigate",
             "investigate", "comms-error", "comms-recovered", "comms-notice", SlackAsk.kind:
            return .comms
        default:
            return .system
        }
    }
}
