import SwiftUI

/// A small spinner/checkmark + status text, placeable anywhere (form footers, a
/// status bar, etc.) — e.g. "Checking mail…", "Connected ✓". Drive it with a
/// `StatusInfo`; nil renders nothing.
struct StatusInfo: Equatable {
    enum Kind { case running, success, failure }
    var kind: Kind
    var message: String

    static func running(_ m: String) -> StatusInfo { .init(kind: .running, message: m) }
    static func success(_ m: String) -> StatusInfo { .init(kind: .success, message: m) }
    static func failure(_ m: String) -> StatusInfo { .init(kind: .failure, message: m) }
}

struct StatusIndicator: View {
    let status: StatusInfo?

    var body: some View {
        if let status {
            HStack(spacing: 7) {
                switch status.kind {
                case .running:
                    ProgressView().controlSize(.small).scaleEffect(0.8)
                case .success:
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                case .failure:
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                }
                Text(status.message)
                    .font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
        }
    }
}
