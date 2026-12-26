@_silgen_name("_AXUIElementGetWindow") @discardableResult
func _AXUIElementGetWindow(_ axUiElement: AXUIElement, _ wid: UnsafeMutablePointer<CGWindowID>) -> AXError

@_silgen_name("_AXUIElementCreateWithRemoteToken") @discardableResult
func _AXUIElementCreateWithRemoteToken(_ data: CFData) -> Unmanaged<AXUIElement>?

let kAXFullscreenAttribute = "AXFullScreen"

// The legacy Process Manager exports remain available outside the public Swift SDK.
@_silgen_name("GetProcessInformation") @discardableResult
func GetProcessInformation(_ psn: UnsafeMutablePointer<ProcessSerialNumber>, _ info: UnsafeMutablePointer<ProcessInfoRec>) -> OSErr

@_silgen_name("GetProcessForPID") @discardableResult
func GetProcessForPID(_ pid: pid_t, _ psn: UnsafeMutablePointer<ProcessSerialNumber>) -> OSStatus

extension ProcessSerialNumber {
    init?(pid: pid_t) {
        self.init()
        guard pid > 0, GetProcessForPID(pid, &self) == noErr else { return nil }
    }
}
