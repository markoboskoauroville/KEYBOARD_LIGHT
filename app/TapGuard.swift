// TapGuard.swift, kit tap-guard v1 (15.12.2026). THE ONE WAY a Mantra app watches the keyboard or the mouse.
// Source: MANTRA_MANIFEST/kits/tap-guard. Copied unchanged into every app (one-module-everywhere); fixes go to the kit first.
// Rules: MANTRA_MANIFEST/modules/input-taps.md.
//
// A filter tap (.defaultTap) makes every key and click of the whole Mac WAIT for its callback. So TapGuard
//  - gives the tap its own thread and run loop, never the main one: a busy main thread cannot hold his input;
//  - times its OWN callback with the monotonic clock. macOS's figure (CGGetEventTapList avg/maxUsecLatency) is never used:
//    it counts from event stamps and showed seconds on taps that handled nothing (Ableton Live Assistant v49, 15.12.2026);
//  - every 5 s: slow (over 5 ms on average, or one callback of 100 ms) = the filter steps aside for 30 s, the events pass;
//    the third time within 10 minutes it stays off until the app starts again;
//  - switches the tap on again when macOS switched it off, and logs it;
//  - writes its figures to ~/.mantra/taps/<name>.json (counts and milliseconds only, never a key).
//
// THE CALLER'S SIDE: `handler` runs on the tap's thread. It decides from state kept ready under a short lock and returns
// true to swallow the event. No AX, AppleScript, NSWorkspace, files, network, DispatchQueue.main.sync in it: send the work
// away with DispatchQueue.main.async. An NSLock it shares with the app is held for a few assignments only.
import CoreGraphics
import Foundation

/// Pure: is the callback slow, and what follows. Tested by TapGuardTests.swift.
struct TapJudge {
    static let avgLimitMs = 5.0, minEvents = 3, oneLimitMs = 100.0
    static let restSeconds = 30.0, windowSeconds = 600.0, maxTrips = 3
    enum Verdict: Equatable { case ok, rest(Double), off }
    private(set) var trips: [Double] = []

    /// events, their summed and longest time (ms) since the last look; now = seconds on a monotonic clock
    static func slow(events: Int, sumMs: Double, maxMs: Double) -> Bool {
        guard events > 0 else { return false }              // nothing handled: nothing to judge
        return maxMs >= oneLimitMs || (events >= minEvents && sumMs / Double(events) > avgLimitMs)
    }
    mutating func judge(events: Int, sumMs: Double, maxMs: Double, now: Double) -> Verdict {
        guard TapJudge.slow(events: events, sumMs: sumMs, maxMs: maxMs) else { return .ok }
        trips = trips.filter { now - $0 < TapJudge.windowSeconds } + [now]
        return trips.count >= TapJudge.maxTrips ? .off : .rest(TapJudge.restSeconds)
    }
}

final class TapGuard {
    typealias Handler = (CGEventType, CGEvent) -> Bool      // true = swallowed (only a filter can swallow)
    enum State: String { case stopped, on, paused, resting, off = "off until restart" }

    let name: String
    private let mask: CGEventMask, filter: Bool
    private let handler: Handler
    private let log: (String) -> Void
    private let onGap: (() -> Void)?                        // events may have been missed: forget held keys

    private let lock = NSLock()
    private var port: CFMachPort?, source: CFRunLoopSource?, loop: CFRunLoop?
    private var wanted = false, state = State.stopped, judge = TapJudge(), restUntil = 0.0, dead = false
    private var n = 0, sum = 0.0, top = 0.0, began = 0.0    // since the last look (ms); began = a callback running now
    private var allN = 0, allSum = 0.0, allTop = 0.0, gaps = 0, looks = 0, written = -1
    private var watch: DispatchSourceTimer?
    private var activity: NSObjectProtocol?

    /// `types`: only what the app needs. `filter: false` = listen only, the events never wait.
    /// `log` is called from TapGuard's own queue, never inside the callback: it must not need the main thread.
    init(_ name: String, types: [CGEventType], extra: CGEventMask = 0, filter: Bool = true,
         log: @escaping (String) -> Void, onGap: (() -> Void)? = nil, handler: @escaping Handler) {
        self.name = name; self.filter = filter; self.log = log; self.onGap = onGap; self.handler = handler
        mask = types.reduce(extra) { $0 | (CGEventMask(1) << CGEventMask($1.rawValue)) }
    }

    /// seconds, monotonic, standing still while the Mac sleeps
    static func clock() -> Double { Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1e9 }
    private static let queue = DispatchQueue(label: "mantra.tapguard", qos: .utility)

    var made: Bool { lock.lock(); defer { lock.unlock() }; return port != nil }
    /// true when events reach the handler now
    var running: Bool { lock.lock(); defer { lock.unlock() }; return state == .on }

    /// false when macOS gives no tap (Accessibility or Input Monitoring is missing). Safe to call again.
    @discardableResult func start() -> Bool {
        if made { return true }
        let cb: CGEventTapCallBack = { _, type, event, ref in
            let me = Unmanaged<TapGuard>.fromOpaque(ref!).takeUnretainedValue()
            return me.called(type, event) ? nil : Unmanaged.passUnretained(event)
        }
        guard let t = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: filter ? .defaultTap : .listenOnly,
                                        eventsOfInterest: mask, callback: cb, userInfo: Unmanaged.passUnretained(self).toOpaque()),
              let s = CFMachPortCreateRunLoopSource(nil, t, 0) else { return false }
        CGEvent.tapEnable(tap: t, enable: false)            // nothing waits for it until its thread runs
        let ready = DispatchSemaphore(value: 0)
        // the thread holds `self` until its loop ends, so a late callback always finds it
        let th = Thread { [self] in
            let l = CFRunLoopGetCurrent()
            lock.lock(); loop = l; lock.unlock()
            CFRunLoopAddSource(l, s, .commonModes)
            ready.signal()
            CFRunLoopRun()
            withExtendedLifetime(self) {}
        }
        th.name = "tap " + name; th.qualityOfService = .userInteractive; th.start()
        ready.wait()
        lock.lock()
        port = t; source = s; wanted = true; began = 0
        // a tap made again (an app that wants to be first in the chain) does not escape its rest or its end
        state = dead ? .off : TapGuard.clock() < restUntil ? .resting : .on
        let live = state == .on
        // no App Nap while events wait for this process
        if filter { activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "input tap " + name) }
        lock.unlock()
        if live { CGEvent.tapEnable(tap: t, enable: true) }
        let w = DispatchSource.makeTimerSource(queue: TapGuard.queue)
        w.schedule(deadline: .now() + 5, repeating: 5, leeway: .milliseconds(500))
        w.setEventHandler { [weak self] in self?.look() }
        watch = w; w.resume()
        log("tap \(name): on (\(filter ? "filter" : "listen only"), own thread)")
        return true
    }

    func stop() {
        lock.lock()
        let t = port, s = source, l = loop, a = activity
        port = nil; source = nil; loop = nil; activity = nil; wanted = false; state = .stopped
        lock.unlock()
        watch?.cancel(); watch = nil
        if let t = t { CGEvent.tapEnable(tap: t, enable: false); CFMachPortInvalidate(t) }
        if let l = l { if let s = s { CFRunLoopRemoveSource(l, s, .commonModes) }; CFRunLoopStop(l) }
        if let a = a { ProcessInfo.processInfo.endActivity(a) }
        if t != nil { onGap?() }
    }

    /// The app has no use for the events now (or has again): an unused filter is switched off, not left to pass events.
    /// Any thread, at once. A filter that is resting or off stays so.
    func enable(_ on: Bool) {
        lock.lock()
        wanted = on
        guard let t = port, state == .on || state == .paused, (state == .on) != on else { lock.unlock(); return }
        state = on ? .on : .paused
        lock.unlock()
        CGEvent.tapEnable(tap: t, enable: on)
        if !on { onGap?() }
    }

    // MARK: the callback, on the tap's thread

    private func called(_ type: CGEventType, _ e: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            lock.lock()
            // our own switching off is not undone, and its late message (the tap is on again by then) is no gap
            let again = state == .on && port.map({ !CGEvent.tapIsEnabled(tap: $0) }) == true ? port : nil
            if again != nil { gaps += 1 }
            lock.unlock()
            if let t = again {
                CGEvent.tapEnable(tap: t, enable: true)
                let why = type == .tapDisabledByTimeout ? "timeout" : "user input"
                TapGuard.queue.async { self.log("tap \(self.name): macOS switched it off (\(why)), on again") }
                onGap?()
            }
            return false
        }
        let t0 = TapGuard.clock()
        lock.lock(); began = t0; lock.unlock()
        let swallow = handler(type, e)
        let ms = (TapGuard.clock() - t0) * 1000
        lock.lock(); began = 0; n += 1; sum += ms; top = max(top, ms); lock.unlock()
        return swallow && filter
    }

    // MARK: the self-watch, every 5 s

    private func look() {
        let now = TapGuard.clock()
        lock.lock()
        guard let t = port else { lock.unlock(); return }
        if state == .resting, now >= restUntil {
            state = wanted ? .on : .paused
            let on = wanted
            lock.unlock()
            if on { CGEvent.tapEnable(tap: t, enable: true) }
            log("tap \(name): on again after its rest")
            return
        }
        // a callback that has not come back yet counts as it stands
        let stuck = began > 0 ? (now - began) * 1000 : 0
        let c = n + (stuck > TapJudge.oneLimitMs ? 1 : 0), s = sum + (stuck > TapJudge.oneLimitMs ? stuck : 0), m = max(top, stuck > TapJudge.oneLimitMs ? stuck : 0)
        allN += n; allSum += sum; allTop = max(allTop, m); n = 0; sum = 0; top = 0; looks += 1
        let verdict = filter && state == .on ? judge.judge(events: c, sumMs: s, maxMs: m, now: now) : .ok
        switch verdict {
        case .ok: break
        case .rest(let secs): state = .resting; restUntil = now + secs
        case .off: state = .off; dead = true
        }
        let write = verdict != .ok || (looks % 12 == 1 && allN != written)
        if write { written = allN }
        lock.unlock()
        if verdict != .ok {
            CGEvent.tapEnable(tap: t, enable: false)
            onGap?()
            log(String(format: "tap %@: SLOW, own callback %d events avg %.1f ms max %.1f ms: %@", name, c, s / Double(max(1, c)), m,
                       verdict == .off ? "the third time in 10 min, off until the app starts again" : "the filter is off for 30 s"))
        }
        if write { writeStatus() }
    }

    /// own-callback figures since the tap began; never a key, a button or a place
    func status() -> [String: Any] {
        lock.lock(); defer { lock.unlock() }
        let c = allN + n, s = allSum + sum
        return ["tap": name, "kind": filter ? "filter" : "listen only", "state": state.rawValue, "events": c,
                "avg_ms": c > 0 ? (s / Double(c) * 1000).rounded() / 1000 : 0, "max_ms": (max(allTop, top) * 1000).rounded() / 1000,
                "trips": judge.trips.count, "switched_off_by_macos": gaps]
    }
    private func writeStatus() {
        var o = status()
        o["app"] = Bundle.main.bundleIdentifier ?? ProcessInfo.processInfo.processName
        o["version"] = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") ?? ""
        o["pid"] = getpid(); o["at"] = ISO8601DateFormatter().string(from: Date())
        let dir = NSHomeDirectory() + "/.mantra/taps"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        guard let d = try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys]) else { return }
        try? d.write(to: URL(fileURLWithPath: dir + "/" + name.replacingOccurrences(of: "/", with: "-") + ".json"), options: .atomic)
    }
}
