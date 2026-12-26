import Cocoa

final class FeedbackComposer {
    enum Kind: String, Encodable { case bug, enhancement }
    enum Completion { case close, showFailure, keepEditing }

    struct Draft: Equatable {
        let title: String
        let body: String
    }

    struct Submission {
        fileprivate let id = UUID()
        fileprivate let editor: UUID
        let kind: Kind
        let draft: Draft

        func request(to url: URL, debugProfile: String) throws -> URLRequest {
            struct Payload: Encodable {
                let title: String
                let body: String
                let kind: Kind
                let debugProfile: String
            }
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.httpBody = try JSONEncoder().encode(Payload(title: draft.title, body: draft.body, kind: kind, debugProfile: debugProfile))
            return request
        }
    }

    final class Editor {
        let id = UUID()
        let kind: Kind
        let title: TextArea
        let body: TextArea
        let send = NSButton(title: "", target: nil, action: nil)
        var draft: Draft { Draft(title: title.stringValue, body: body.stringValue) }
        var isComplete: Bool { !title.stringValue.isEmpty && !body.stringValue.isEmpty }

        init(_ kind: Kind, draft: Draft?) {
            self.kind = kind
            let titlePlaceholder = kind == .bug ? NSLocalizedString("Brief description of the bug", comment: "")
                : NSLocalizedString("Brief description of the change", comment: "")
            let bodyPlaceholder = kind == .bug ? NSLocalizedString("What did you expect? What happened? Steps to reproduce…", comment: "")
                : NSLocalizedString("I think the app could be improved with…", comment: "")
            title = TextArea(80, 1, titlePlaceholder, nil, 256)
            body = TextArea(80, 12, bodyPlaceholder, nil, 64 * 1024)
            if let draft {
                title.stringValue = draft.title
                body.stringValue = draft.body
            }
            send.keyEquivalent = "\r"
        }
    }

    private enum Page {
        case closed
        case picker
        case checking(UUID)
        case updateOffer(UUID)
        case editing(Editor)
    }

    private var page: Page = .closed
    private var drafts = [Kind: (editor: UUID, draft: Draft)]()
    private var pending: Submission?

    var editor: Editor? {
        guard case .editing(let editor) = page else { return nil }
        return editor
    }

    func chooseKind() {
        save()
        page = .picker
    }

    func close() {
        save()
        page = .closed
    }

    private func save() {
        precondition(Thread.isMainThread)
        if let editor { drafts[editor.kind] = (editor.id, editor.draft) }
    }

    func checkForUpdate() -> UUID? {
        guard case .picker = page else { return nil }
        let token = UUID()
        page = .checking(token)
        return token
    }

    func finishCheck(_ token: UUID, available: Bool) -> Bool {
        precondition(Thread.isMainThread)
        guard case .checking(let active) = page, active == token else { return false }
        page = available ? .updateOffer(token) : .picker
        return true
    }

    func acceptUpdateChoice(_ token: UUID) -> Bool {
        guard case .updateOffer(let active) = page, active == token else { return false }
        page = .picker
        return true
    }

    func edit(_ kind: Kind) -> Editor? {
        guard case .picker = page else { return nil }
        let editor = Editor(kind, draft: drafts.removeValue(forKey: kind)?.draft)
        page = .editing(editor)
        let changed: () -> Void = { [weak self] in self?.updateButton() }
        editor.title.callback = changed
        editor.body.callback = changed
        updateButton()
        return editor
    }

    private func updateButton() {
        guard let editor else { return }
        let busy = pending?.editor == editor.id
        let label = busy ? NSLocalizedString("Sending…", comment: "") : NSLocalizedString("Create GitHub issue", comment: "")
        if editor.send.title != label { editor.send.title = label }
        let complete = editor.isComplete
        let enabled = pending == nil && complete
        if editor.send.isEnabled != enabled { editor.send.isEnabled = enabled }
        let tip = complete ? "" : NSLocalizedString("Please fill in the form", comment: "")
        if editor.send.toolTip != tip { editor.send.toolTip = tip }
    }

    func proposal() -> Submission? {
        guard pending == nil, let editor else { return nil }
        return Submission(editor: editor.id, kind: editor.kind, draft: editor.draft)
    }

    func begin(_ proposal: Submission) -> Bool {
        guard pending == nil, let editor, editor.id == proposal.editor,
              editor.isComplete, editor.draft == proposal.draft else { return false }
        pending = proposal
        updateButton()
        return true
    }

    func finish(_ submitted: Submission, status: Int?, transportFailed: Bool) -> Completion {
        precondition(Thread.isMainThread)
        guard pending?.id == submitted.id else { return .keepEditing }
        pending = nil
        defer { updateButton() }
        let succeeded = status == 201 && !transportFailed
        guard let editor, editor.id == submitted.editor else {
            if succeeded, let saved = drafts[submitted.kind], saved.editor == submitted.editor, saved.draft == submitted.draft { drafts[submitted.kind] = nil }
            return .keepEditing
        }
        guard editor.draft == submitted.draft else { return .keepEditing }
        guard succeeded else { return .showFailure }
        page = .closed
        return .close
    }
}
