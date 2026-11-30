//
//  ProjectArtifactPolicy.swift
//  AxoCleaner
//
//  Pure decision rules for project build folders. Every check can come back
//  protected, fine, or unknown; unknown is never treated as safe.
//

import Foundation

enum ProjectArtifactVerdict: Equatable, Sendable {
    case deletable
    case protected(String)
    /// A check couldn't finish. Treated as protected, but shown as unverified.
    case unknown(String)

    var isDeletable: Bool { self == .deletable }

    var statusName: String {
        switch self {
        case .deletable: return "deletable"
        case .protected: return "protected"
        case .unknown: return "unknown"
        }
    }

    var reason: String? {
        switch self {
        case .deletable: return nil
        case .protected(let reason), .unknown(let reason): return reason
        }
    }
}

/// Everything the scanner learned about one candidate.
struct ProjectArtifactFacts: Equatable, Sendable {
    /// Refused by the deletion safety net (Locations.isProtectedFromDeletion / DeletionSafetyPolicy).
    var protectedLocation = false
    var markersSatisfied = true
    /// Nil when the folder isn't inside a git repository.
    var git: ProjectGitVerdict?
    var inspectionComplete = true
    var hasNestedRepository = false
    var secretFiles: [String] = []
    var inUseBy: String?
    var launchAgent: String?
    /// Only for node_modules.
    var nodeModules: NodeModulesVerdict?
}

enum ProjectArtifactPolicy {
    static func evaluate(_ facts: ProjectArtifactFacts) -> ProjectArtifactVerdict {
        if facts.protectedLocation { return .protected("protected location") }
        guard facts.markersSatisfied else { return .protected("missing its project file") }

        switch facts.git {
        case .tracked?: return .protected("tracked by git")
        case .notIgnored?: return .protected("not ignored by git")
        default: break
        }
        if facts.hasNestedRepository { return .protected("contains a git repository") }
        if let first = facts.secretFiles.first {
            let more = facts.secretFiles.count > 1 ? " and \(facts.secretFiles.count - 1) more" : ""
            return .protected("contains key files (\(first)\(more))")
        }
        if let process = facts.inUseBy { return .protected("in use by \(process)") }
        if let label = facts.launchAgent { return .protected("used by LaunchAgent \(label)") }
        if case .notReproducible(let reason)? = facts.nodeModules {
            return .protected("can't be reinstalled exactly: \(reason)")
        }

        if case .unknown(let reason)? = facts.git { return .unknown("unverified: \(reason)") }
        if !facts.inspectionComplete { return .unknown("unverified: couldn't finish checking its contents") }
        if case .unknown(let reason)? = facts.nodeModules { return .unknown("unverified: \(reason)") }
        return .deletable
    }

    /// Whether the folder changed inside the activity window. Nil when the
    /// last activity couldn't be determined.
    static func isRecent(lastActivity: Date?, now: Date, activityDays: Int) -> Bool? {
        guard let lastActivity else { return nil }
        return lastActivity > now.addingTimeInterval(-Double(max(0, activityDays)) * 86_400)
    }

    /// Ticked when the list opens, and eligible for unattended `--yes` runs.
    static func isPreselected(verdict: ProjectArtifactVerdict, isRecent: Bool?, isCloud: Bool) -> Bool {
        verdict.isDeletable && isRecent == false && !isCloud
    }
}
