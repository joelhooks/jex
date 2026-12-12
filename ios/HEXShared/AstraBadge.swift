import SwiftUI
import UIKit

/// A separate hit target. Asking where a dictation ran must never stop
/// recording, change the provider, or undo an insertion.
@MainActor
final class AstraBadgeButton: UIButton {
    var status: AstraStatus? {
        didSet {
            guard status != oldValue else { return }
            let image = status.flatMap { UIImage(systemName: $0.symbol,
                withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .medium)) }
            setImage(image, for: .normal)
            accessibilityLabel = status?.label
            menu = status.map { route in
                UIMenu(title: route.label, children: [UIAction(title: String(localized: "OK")) { _ in }])
            }
            showsMenuAsPrimaryAction = status != nil
        }
    }
}

struct AstraBadge: UIViewRepresentable {
    let status: AstraStatus
    let tint: Color

    func makeUIView(context: Context) -> AstraBadgeButton {
        AstraBadgeButton(type: .system)
    }

    func updateUIView(_ button: AstraBadgeButton, context: Context) {
        button.status = status
        button.tintColor = UIColor(tint)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: AstraBadgeButton, context: Context) -> CGSize? {
        CGSize(width: 38, height: 36)
    }
}
