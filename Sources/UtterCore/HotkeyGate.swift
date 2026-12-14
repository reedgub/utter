import Foundation

/// The part of hotkey handling that runs on the event tap's own thread.
///
/// Every keystroke on the Mac passes through the tap and waits for it, so this
/// must never wait on the main thread: it decides from its own state (guarded by
/// a lock, never held for longer than a struct update) and hands signals off
/// asynchronously. The main thread only changes settings.
public final class HotkeyGate: @unchecked Sendable {
    public typealias SignalHandler = @Sendable (HotkeySignal, _ uptime: TimeInterval) -> Void

    private let lock = NSLock()
    private var detector: HotkeyDetector
    private var enabled = true
    private let onSignal: SignalHandler
    private let clock: @Sendable () -> TimeInterval

    public init(hotkey: Hotkey,
                clock: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
                onSignal: @escaping SignalHandler) {
        self.detector = HotkeyDetector(hotkey: hotkey)
        self.clock = clock
        self.onSignal = onSignal
    }

    public var hotkey: Hotkey {
        lock.lock(); defer { lock.unlock() }
        return detector.hotkey
    }

    public var isEnabled: Bool {
        lock.lock(); defer { lock.unlock() }
        return enabled
    }

    public func setHotkey(_ hotkey: Hotkey) {
        lock.lock(); defer { lock.unlock() }
        if detector.hotkey != hotkey { detector.hotkey = hotkey }
    }

    public func setEnabled(_ on: Bool) {
        lock.lock(); defer { lock.unlock() }
        enabled = on
        if !on { detector.reset() }
    }

    /// Called on the tap thread for every key event. Returns true to swallow it.
    public func handle(_ event: RawKeyEvent) -> Bool {
        lock.lock()
        guard enabled else {
            lock.unlock()
            return false
        }
        let output = detector.handle(event)
        lock.unlock()

        if let signal = output.signal { onSignal(signal, clock()) }
        return output.swallow
    }
}
