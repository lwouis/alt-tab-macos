import Cocoa

final class PermissionIllustrationView: NSView {
    init(_ step: PermissionFlow.Step) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let artwork = LocalizedIllustrationView(step == .accessibility ? "permission-accessibility" : "permission-recording")
        addSubview(artwork)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 378),
            heightAnchor.constraint(equalToConstant: 110),
            artwork.leadingAnchor.constraint(equalTo: leadingAnchor),
            artwork.trailingAnchor.constraint(equalTo: trailingAnchor),
            artwork.topAnchor.constraint(equalTo: topAnchor),
            artwork.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }
}
