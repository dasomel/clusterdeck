import Foundation

/// Pure VoiceOver strings for state that is otherwise shown by color, icon or column position.
enum AccessibilityText {
    private static func word(_ state: RailStepState) -> String {
        switch state {
        case .idle: "not checked"
        case .running: "in progress"
        case .ok: "OK"
        case .warn: "warning"
        case .fail: "failed"
        case .skipped: "skipped"
        }
    }

    /// "SSH: 2 of 3 hosts reachable", "Verify: OK, v1.31.0", "Bootstrap: skipped".
    static func railStep(_ step: RailStep) -> String {
        if step.id == .ssh, let counts = step.detail?.split(separator: "/").compactMap({ Int($0) }), counts.count == 2 {
            return "\(step.label): \(counts[0]) of \(counts[1]) \(counts[1] == 1 ? "host" : "hosts") reachable"
        }
        let state = word(step.state)
        guard let detail = step.detail, detail != state, detail != step.state.rawValue else { return "\(step.label): \(state)" }
        return "\(step.label): \(state), \(detail)"
    }

    static func rail(_ steps: [RailStep]) -> String { "Workflow. " + steps.map(railStep).joined(separator: ". ") }

    static func progressState(_ state: ProgressState) -> String {
        switch state {
        case .running: word(.running)
        case .ok: word(.ok)
        case .warn: word(.warn)
        case .failed: word(.fail)
        }
    }

    static func meter(value: Double, max: Double, over: Bool) -> String {
        "\(Int(value)) of \(Int(max))\(over ? ", over limit" : "")"
    }

    static func attentionCount(_ count: Int) -> String {
        count == 1 ? "1 item needs attention" : "\(count) items need attention"
    }

    static func banner(_ kind: StatusMessage.Kind, _ title: String) -> String {
        let prefix = switch kind {
        case .success: "Success"
        case .warning: "Warning"
        case .error: "Error"
        }
        return "\(prefix): \(title)"
    }

    /// A table cell whose column header is hidden from VoiceOver.
    static func field(_ name: String, _ value: String) -> String {
        "\(name): \(value == Format.dash ? "not available" : value)"
    }
}
