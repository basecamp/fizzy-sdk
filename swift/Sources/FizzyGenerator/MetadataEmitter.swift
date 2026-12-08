import Foundation

// MARK: - Metadata Emitter

/// Emits `Metadata.swift` with per-operation retry configurations and the
/// operations the behavior model marks idempotent.
func emitMetadata(configs: [BehaviorRetryConfig]) -> String {
    var lines: [String] = []

    lines.append("// @generated from behavior-model.json \u{2014} do not edit directly")
    lines.append("import Foundation")
    lines.append("")
    lines.append("package enum Metadata {")
    lines.append("    private static let configs: [String: RetryConfig] = [")

    for config in configs {
        let retryOnStr = config.retryOn.sorted().map(String.init).joined(separator: ", ")
        lines.append("        \"\(config.operationId)\": RetryConfig(maxAttempts: \(config.maxAttempts), baseDelayMs: \(config.baseDelayMs), backoff: .\(config.backoff), retryOn: [\(retryOnStr)]),")
    }

    lines.append("    ]")
    lines.append("")
    lines.append("    package static func retryConfig(for operationId: String) -> RetryConfig? {")
    lines.append("        configs[operationId]")
    lines.append("    }")
    lines.append("")
    lines.append("    private static let idempotentOperations: Set<String> = [")
    for config in configs where config.idempotent {
        lines.append("        \"\(config.operationId)\",")
    }
    lines.append("    ]")
    lines.append("")
    lines.append("    /// Whether the behavior model marks the operation idempotent, so a")
    lines.append("    /// resend after a lost answer is safe whatever its method.")
    lines.append("    package static func isIdempotent(for operationId: String) -> Bool {")
    lines.append("        idempotentOperations.contains(operationId)")
    lines.append("    }")
    lines.append("}")
    lines.append("")
    return lines.joined(separator: "\n")
}
