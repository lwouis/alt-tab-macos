# Pointer movement in the switcher

Opening the switcher or navigating with the keyboard or trackpad starts a new gesture. Its first delivered point establishes the origin. Movement of up to 25 points leaves the selection alone. Once the pointer travels farther, returning to the origin counts as a hover even if the drawing thread was busy for the entire trip.

The movement listener keeps the latest eligible screen point and wakes the drawing thread when work first becomes pending. The drawing thread positions the window controls from that point. A click uses the position in the click event. Pressing and releasing a shared control operates on the window it belonged to at both ends of the click. Releasing the shortcut with hover selection enabled includes a pending movement in the selection.

A reset discards pending points and ignores events timestamped before the reset. Closing the switcher disables the movement listener. These boundaries let the drawing thread skip intermediate positions without losing an excursion or replaying movement after a keyboard action.
