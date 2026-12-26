import Cocoa

struct ShortcutAction {
    let id: String
    let perform: () -> Void
}

enum ShortcutActions {
    static let all: [ShortcutAction] = [
        ShortcutAction(id: "focusWindowShortcut", perform: { App.focusTarget() }),
        ShortcutAction(id: "previousWindowShortcut", perform: { App.previousWindowShortcutWithRepeatingKey() }),
        ShortcutAction(id: "→", perform: { App.cycleSelection(.right) }),
        ShortcutAction(id: "←", perform: { App.cycleSelection(.left) }),
        ShortcutAction(id: "↑", perform: { App.cycleSelection(.up) }),
        ShortcutAction(id: "↓", perform: { App.cycleSelection(.down) }),
        ShortcutAction(id: "vimCycleRight", perform: { App.cycleSelection(.right) }),
        ShortcutAction(id: "vimCycleLeft", perform: { App.cycleSelection(.left) }),
        ShortcutAction(id: "vimCycleUp", perform: { App.cycleSelection(.up) }),
        ShortcutAction(id: "vimCycleDown", perform: { App.cycleSelection(.down) }),
        ShortcutAction(id: "cancelShortcut", perform: {
            guard let session = SwitcherSession.current else { return }
            switch session.search.escape {
                case .exitSearch: TilesView.disableSearchMode()
                case .closeSwitcher: App.hideUi()
            }
        }),
        ShortcutAction(id: WindowCommandAction.close.rawValue, perform: { perform(.close, on: Windows.selectedWindow()) }),
        ShortcutAction(id: "minDeminWindowShortcut", perform: { onSelectedWindow { $0.minDemin() } }),
        ShortcutAction(id: "toggleFullscreenWindowShortcut", perform: { onSelectedWindow { $0.toggleFullscreen() } }),
        ShortcutAction(id: WindowCommandAction.quit.rawValue, perform: { perform(.quit, on: Windows.selectedWindow()) }),
        ShortcutAction(id: "hideShowAppShortcut", perform: { onSelectedWindow { $0.application.hideOrShow() } }),
        ShortcutAction(id: "searchShortcut", perform: {
            guard SwitcherSession.isActive else { return }
            TilesView.toggleSearchModeFromShortcut()
        }),
    ]

    private static func onSelectedWindow(_ act: (Window) -> Void) {
        guard let window = Windows.selectedWindow() else { return }
        Windows.commitToActionTarget(window, closesOneTab: false)
        act(window)
    }

    static func executeWindowCommand(_ action: WindowCommandAction, target: String, isARepeat: Bool) {
        guard let window = Windows.list.first(where: { $0.id == target }), Windows.shouldDisplay(window) else { return }
        ATShortcut.lastEventIsARepeat = isARepeat
        Logger.debug { action.rawValue }
        perform(action, on: window)
    }

    private static func perform(_ action: WindowCommandAction, on window: Window?) {
        guard let window else { return }
        Windows.commitToActionTarget(window, closesOneTab: action == .close)
        switch action {
        case .close: window.close()
        case .quit: window.application.quit()
        }
    }

    private static let byId: [String: ShortcutAction] = Dictionary(uniqueKeysWithValues: all.map { ($0.id, $0) })

    static func find(_ id: String) -> ShortcutAction? {
        byId[id]
    }

    static func execute(_ id: String, pressedAt: DispatchTime? = nil) {
        switch ShortcutRole(id) {
        case .local:
            find(id)?.perform()
        case .hold(let slot):
            guard slot == .first || ProFeature.extraShortcut(index: slot.rawValue).attemptUse() else { return }
            App.focusTarget()
        case .trigger(let slot):
            guard slot == .first || ProFeature.extraShortcut(index: slot.rawValue).attemptUse() else { return }
            App.showUiOrCycleSelection(slot.profile, false, pressedAt)
        }
    }
}
