import Cocoa

class SheetWindow: NSWindow {
    override var canBecomeKey: Bool { true }

    class WindowContentView: NSStackView {
        let separator: NSView

        init(_ separator: NSView) {
            self.separator = separator
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { nil }

        override func draw(_ dirtyRect: NSRect) {
            super.draw(dirtyRect)
            separator.layer?.backgroundColor = NSColor.tableSeparatorColor.cgColor
        }
    }

    static let width = CGFloat(500)
    private(set) lazy var search = SettingsWindow.sheetSearchContent(in: contentView)

    convenience init() {
        self.init(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: false)
        setupView()
    }

    private func setupView() {
        let separator = NSView()
        let doneButton = makeDoneButton()
        let contentView = makeContentView()
        let view = WindowContentView(separator)
        view.orientation = .vertical
        view.alignment = .centerX
        view.spacing = TableGroupSetView.spacing
        view.addArrangedSubview(contentView)
        contentView.topAnchor.constraint(equalTo: view.topAnchor, constant: TableGroupSetView.padding).isActive = true
        contentView.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -TableGroupSetView.padding).isActive = true
        contentView.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: TableGroupSetView.padding).isActive = true
        separator.translatesAutoresizingMaskIntoConstraints = false
        separator.wantsLayer = true
        separator.layer?.backgroundColor = NSColor.tableSeparatorColor.cgColor
        view.addArrangedSubview(separator)
        separator.widthAnchor.constraint(equalToConstant: SheetWindow.width + TableGroupSetView.leftRightPadding).isActive = true
        separator.heightAnchor.constraint(equalToConstant: 1).isActive = true
        separator.topAnchor.constraint(equalTo: contentView.bottomAnchor, constant: TableGroupSetView.padding).isActive = true
        view.addArrangedSubview(doneButton)
        doneButton.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -TableGroupSetView.padding).isActive = true
        doneButton.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -TableGroupSetView.padding).isActive = true
        self.contentView = view
    }

    func makeContentView() -> NSView {
        return NSView()
    }

    private func makeDoneButton() -> NSButton {
        let doneButton = NSButton(title: NSLocalizedString("Done", comment: ""), target: self, action: #selector(cancel))
        doneButton.keyEquivalent = "\r"
        doneButton.translatesAutoresizingMaskIntoConstraints = false
        doneButton.widthAnchor.constraint(equalToConstant: 70).isActive = true
        doneButton.bezelColor = NSColor.controlAccentColor
        return doneButton
    }

    // periphery:ignore:parameters sender - responder-chain signature (Esc closes the sheet)
    @objc func cancel(_ sender: Any?) {
        sheetParent?.endSheet(self)
    }
}

extension NSAlert {
    func present(attachedTo window: NSWindow?, _ completion: @escaping (NSApplication.ModalResponse) -> Void) {
        guard let parent = Self.sheetParent(window) else { return completion(runModal()) }
        #if DEBUG
        QaSurfaces.prepareAlert(self)
        #endif
        beginSheetModal(for: parent, completionHandler: completion)
    }

    // abortModal() can end the loop without selecting a button.
    func runAttached(to window: NSWindow?) -> NSApplication.ModalResponse {
        guard let parent = Self.sheetParent(window) else { return runModal() }
        #if DEBUG
        QaSurfaces.prepareAlert(self)
        #endif
        beginSheetModal(for: parent) { [weak self] response in
            guard NSApp.modalWindow === self?.window else { return }
            NSApp.stopModal(withCode: response)
        }
        return NSApp.runModal(for: self.window)
    }

    private static func sheetParent(_ window: NSWindow?) -> NSWindow? {
        guard var parent = window, parent.isVisible else { return nil }
        while let sheet = parent.attachedSheet { parent = sheet }
        return parent
    }
}
