# AltTab windows in the switcher

The switcher lists an owned, titled, top-level window once it is shown or minimized. Settings, About and Feedback are ordinary destinations. A sheet uses its parent's identity for focus. Child windows, untitled surfaces and windows explicitly marked as switcher decorations have no tile. At elevated window levels, admission requires a main or fullscreen window.

AppKit supplies the window number, title, frame, minimized and fullscreen state, visibility and main-window status on the main thread. Global coordinates use the top-left corner of the primary display. WindowServer continues to supply Space membership and stacking. Foreign windows use their existing accessibility and WindowServer sources.

Startup includes already-presented windows. Title changes, moves and resizes for a given window share one pending read of its latest values. Closing retires the observed object and its original number immediately, even when AppKit retains it or an earlier update is waiting. A later real presentation can re-admit the same object. Hiding AltTab retains its known destinations. An ordinary order-out retires the destination and an order-in can restore it.

Focus, close, minimize and fullscreen actions address the live object bound to the selected catalogue entry. Closing a window and reopening another window of the same application cannot redirect the original action. Selecting a minimized window restores it.
