import CoreGraphics
import Foundation
import UtterCore

/// A session-wide keyboard event tap running on its own thread.
///
/// Every keystroke on the Mac waits for this callback before it reaches any
/// app. So the tap never runs on the main thread, where window drawing,
/// permission checks or settings reloads could make it wait: a delayed tap shows
/// up as dropped letters and runs of repeated keys in whatever app you type in.
///
/// Every event is passed on unchanged except the key events of a chord hotkey
/// (so ctrl+option+space does not also type a space). Esc and modifier keys are
/// only observed, so they still reach the app you are typing in.
final class EventTap: @unchecked Sendable {
    /// Set on events Utter posts itself (Cmd-V, typed text) so the tap ignores them.
    static let syntheticMarker: Int64 = 0x5574_7465_72 // "Utter"

    /// Called on the tap thread. Returns true to swallow the event. Must be fast
    /// and must never wait for the main thread.
    typealias Handler = @Sendable (RawKeyEvent) -> Bool

    private let lock = NSLock()
    private var _handler: Handler?
    private var port: CFMachPort?
    private var runLoop: CFRunLoop?
    private var listenOnly = false

    var handler: Handler? {
        get { lock.lock(); defer { lock.unlock() }; return _handler }
        set { lock.lock(); _handler = newValue; lock.unlock() }
    }

    var isRunning: Bool { lock.lock(); defer { lock.unlock() }; return port != nil }
    var isListenOnly: Bool { lock.lock(); defer { lock.unlock() }; return listenOnly }

    /// Fails until the app has been granted Accessibility (or at least Input Monitoring).
    @discardableResult
    func start() -> Bool {
        if isRunning { return true }
        let mask = (1 << CGEventType.keyDown.rawValue)
            | (1 << CGEventType.keyUp.rawValue)
            | (1 << CGEventType.flagsChanged.rawValue)
        let refcon = Unmanaged.passUnretained(self).toOpaque()

        // An active tap can swallow a chord's key and needs Accessibility. If only
        // Input Monitoring is granted, a listen-only tap still works for fn and
        // modifier hotkeys.
        for options in [CGEventTapOptions.defaultTap, .listenOnly] {
            guard let port = CGEvent.tapCreate(
                tap: .cgSessionEventTap,
                place: .headInsertEventTap,
                options: options,
                eventsOfInterest: CGEventMask(mask),
                callback: eventTapCallback,
                userInfo: refcon
            ) else { continue }

            guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0) else {
                CFMachPortInvalidate(port)
                continue
            }

            // Run the tap on a dedicated thread and wait until its run loop is up.
            let ready = DispatchSemaphore(value: 0)
            let thread = Thread { [weak self] in
                let loop: CFRunLoop = CFRunLoopGetCurrent()
                CFRunLoopAddSource(loop, source, .commonModes)
                CGEvent.tapEnable(tap: port, enable: true)
                self?.setRunLoop(loop)
                ready.signal()
                CFRunLoopRun()
                // Stopped by stop(): tidy up on this thread.
                CFRunLoopRemoveSource(loop, source, .commonModes)
            }
            thread.name = "Utter event tap"
            thread.qualityOfService = .userInteractive

            lock.lock()
            self.port = port
            listenOnly = options == .listenOnly
            lock.unlock()

            thread.start()
            ready.wait()
            log.info("event tap started (\(options == .listenOnly ? "listen-only" : "active", privacy: .public)) on its own thread")
            return true
        }
        return false
    }

    func stop() {
        lock.lock()
        let port = self.port
        let loop = runLoop
        self.port = nil
        runLoop = nil
        listenOnly = false
        lock.unlock()

        if let port {
            CGEvent.tapEnable(tap: port, enable: false)
            CFMachPortInvalidate(port)
        }
        if let loop { CFRunLoopStop(loop) }
    }

    private func setRunLoop(_ loop: CFRunLoop) {
        lock.lock(); runLoop = loop; lock.unlock()
    }

    fileprivate func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        let pass = Unmanaged.passUnretained(event)

        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            // macOS disables a tap whose callback was slow; turn it back on.
            lock.lock(); let port = self.port; lock.unlock()
            if let port { CGEvent.tapEnable(tap: port, enable: true) }
            log.error("event tap was disabled by macOS (\(type == .tapDisabledByTimeout ? "timeout" : "user input", privacy: .public)); re-enabled")
            return pass
        case .keyDown, .keyUp, .flagsChanged:
            break
        default:
            return pass
        }

        if event.getIntegerValueField(.eventSourceUserData) == Self.syntheticMarker { return pass }

        lock.lock()
        let handler = _handler
        let listenOnly = self.listenOnly
        lock.unlock()
        guard let handler else { return pass }

        let keyCode = UInt16(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode))
        let flags = EventFlags(rawValue: event.flags.rawValue)
        let raw: RawKeyEvent
        switch type {
        case .keyDown:
            raw = .keyDown(keyCode: keyCode, flags: flags,
                           isRepeat: event.getIntegerValueField(.keyboardEventAutorepeat) != 0)
        case .keyUp:
            raw = .keyUp(keyCode: keyCode, flags: flags)
        default:
            raw = .flagsChanged(keyCode: keyCode, flags: flags)
        }

        let swallow = handler(raw)
        return swallow && !listenOnly ? nil : pass
    }
}

private func eventTapCallback(
    proxy: CGEventTapProxy,
    type: CGEventType,
    event: CGEvent,
    refcon: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    guard let refcon else { return Unmanaged.passUnretained(event) }
    let tap = Unmanaged<EventTap>.fromOpaque(refcon).takeUnretainedValue()
    return tap.handle(type: type, event: event)
}
