// Keyboard Light Service (Mantra), v1 (5.12.2026). Marko: "That is the new service daemon running to control my MacBook
// Pro keyboard." A background service: no Dock icon, no menu bar icon. While it runs, Fn + F1 / Fn + F2 (which on his Mac
// arrive as the brightness-down / brightness-up media keys, because "Use F1, F2 etc. as standard function keys" is ON)
// change the MacBook's KEYBOARD backlight in 1/16 steps instead of the screen. Plain F1 / F2 are never touched (Voice
// to Text uses them). Nothing starts by itself: the star's tick opens it, a second tick quits it.
// Local control: http://127.0.0.1:8886 (also `kbdctl status|up|down|set N|max|off|quit`). Log ~/.kbdd/log.txt, 1 MB rotation.
import AppKit

let VERSION = 1
let APP_NAME = "Keyboard Light Service (Mantra)"

// MARK: log
enum Log {
    static let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".kbdd")
    static let file = dir.appendingPathComponent("log.txt")
    static let q = DispatchQueue(label: "kbdd.log")
    static func w(_ s: String) {
        q.async {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            if let a = try? FileManager.default.attributesOfItem(atPath: file.path), let n = a[.size] as? Int, n > 1_000_000 {
                let old = dir.appendingPathComponent("log.1.txt")
                try? FileManager.default.removeItem(at: old)
                try? FileManager.default.moveItem(at: file, to: old)
            }
            let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm:ss"
            let line = "\(f.string(from: Date())) \(s)\n"
            if let h = try? FileHandle(forWritingTo: file) { h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); try? h.close() }
            else { try? line.write(to: file, atomically: true, encoding: .utf8) }
        }
    }
}

// MARK: the backlight (private CoreBrightness KeyboardBrightnessClient, proven on macOS 15 by G815 Lights v34)
enum Backlight {
    static let steps: Float = 16
    private typealias Get = @convention(c) (AnyObject, Selector, UInt64) -> Float
    private typealias Put = @convention(c) (AnyObject, Selector, Float, UInt64) -> Bool
    private typealias Susp = @convention(c) (AnyObject, Selector, Bool, UInt64) -> Void
    private static let client: NSObject? = {
        guard dlopen("/System/Library/PrivateFrameworks/CoreBrightness.framework/CoreBrightness", RTLD_NOW) != nil,
              let cls = NSClassFromString("KeyboardBrightnessClient") as? NSObject.Type else { return nil }
        return cls.init()
    }()
    private static let kid: UInt64 = {
        if let a = client?.perform(Selector(("copyKeyboardBacklightIDs")))?.takeUnretainedValue() as? [NSNumber], let f = a.first { return f.uint64Value }
        return 1
    }()
    static var available: Bool { client != nil }
    static func get() -> Float? {
        guard let c = client else { return nil }
        let sel = Selector(("brightnessForKeyboard:"))
        return unsafeBitCast(c.method(for: sel), to: Get.self)(c, sel, kid)
    }
    @discardableResult static func set(_ v: Float) -> Float? {
        guard let c = client else { return nil }
        let x = max(0, min(1, v))
        let sel = Selector(("setBrightness:forKeyboard:"))
        _ = unsafeBitCast(c.method(for: sel), to: Put.self)(c, sel, x, kid)
        return x
    }
    /// n steps of 1/16, snapped to the grid first, so held keys walk 0, 1/16, 2/16 ... like the system's own keys
    @discardableResult static func step(_ n: Int) -> Float? {
        guard let now = get() else { return nil }
        let k = max(0, min(Int(steps), Int((now * steps).rounded()) + n))
        return set(Float(k) / steps)
    }
    static func level16() -> Int? { get().map { Int(($0 * steps).rounded()) } }
}

// MARK: the key tap: system-defined media keys, subtype 8, brightness up = 2, down = 3
final class KeyTap {
    static var tap: CFMachPort?
    static var steals = 0
    static func install() -> Bool {
        if tap != nil { return true }
        guard AXIsProcessTrusted() else { return false }
        let mask = CGEventMask(1 << 14) // NX_SYSDEFINED
        let cb: CGEventTapCallBack = { _, type, event, _ in
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                if let t = KeyTap.tap { CGEvent.tapEnable(tap: t, enable: true) }
                Log.w("tap re-enabled")
                return Unmanaged.passUnretained(event)
            }
            guard let ns = NSEvent(cgEvent: event), ns.subtype.rawValue == 8 else { return Unmanaged.passUnretained(event) }
            let code = (ns.data1 & 0xFFFF0000) >> 16
            let state = (ns.data1 & 0xFF00) >> 8     // 0xA down, 0xB up
            guard code == 2 || code == 3 else { return Unmanaged.passUnretained(event) }
            if state == 0xA {
                let now = Backlight.step(code == 2 ? 1 : -1)
                KeyTap.steals += 1
                if let n = now { HUD.show(Int((n * 16).rounded())) }
            }
            return nil // swallow down and up: the screen does not change
        }
        guard let t = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap, eventsOfInterest: mask, callback: cb, userInfo: nil) else { return false }
        tap = t
        let src = CFMachPortCreateRunLoopSource(nil, t, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
        CGEvent.tapEnable(tap: t, enable: true)
        Log.w("tap installed")
        return true
    }
}

// MARK: a small HUD (a dark pill with 16 pips), only while a key is pressed
enum HUD {
    static var win: NSWindow?
    static var pips: [NSView] = []
    static var hide: DispatchWorkItem?
    static func show(_ lvl: Int) {
        DispatchQueue.main.async {
            if win == nil {
                let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 220, height: 44), styleMask: .borderless, backing: .buffered, defer: false)
                w.level = .screenSaver; w.isOpaque = false; w.backgroundColor = .clear; w.ignoresMouseEvents = true
                w.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
                let v = NSView(frame: w.contentRect(forFrameRect: w.frame)); v.wantsLayer = true
                v.layer?.backgroundColor = NSColor(white: 0.1, alpha: 0.85).cgColor; v.layer?.cornerRadius = 14
                for i in 0..<16 {
                    let p = NSView(frame: NSRect(x: 14 + CGFloat(i) * 12, y: 14, width: 9, height: 16)); p.wantsLayer = true; p.layer?.cornerRadius = 2
                    v.addSubview(p); pips.append(p)
                }
                w.contentView = v; win = w
            }
            for (i, p) in pips.enumerated() { p.layer?.backgroundColor = (i < lvl ? NSColor.white : NSColor(white: 0.35, alpha: 1)).cgColor }
            if let s = NSScreen.main { win?.setFrameOrigin(NSPoint(x: s.frame.midX - 110, y: s.frame.minY + 90)) }
            win?.orderFrontRegardless()
            hide?.cancel()
            let h = DispatchWorkItem { win?.orderOut(nil) }
            hide = h; DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: h)
        }
    }
}

// MARK: the local API, 127.0.0.1:8886
enum API {
    static let port: UInt16 = 8886
    static let started = Date()
    static func status() -> String {
        let lvl = Backlight.level16()
        let l = Backlight.get()
        let up = Int(Date().timeIntervalSince(started))
        return "{\"app\":\"\(APP_NAME)\",\"version\":\(VERSION),\"level\":\(lvl ?? -1),\"brightness\":\(l.map { String(format: "%.4f", $0) } ?? "null"),\"steps\":16,\"tap\":\(KeyTap.tap != nil),\"accessibility\":\(AXIsProcessTrusted()),\"presses\":\(KeyTap.steals),\"uptime\":\(up),\"port\":\(port)}"
    }
    static func handle(_ path: String) -> (Int, String) {
        let p = path.split(separator: "?").first.map(String.init) ?? path
        let parts = p.split(separator: "/").map(String.init)
        guard let cmd = parts.first else { return (200, status()) }
        switch cmd {
        case "status": return (200, status())
        case "up": Backlight.step(1); return (200, status())
        case "down": Backlight.step(-1); return (200, status())
        case "max": Backlight.set(1); return (200, status())
        case "off": Backlight.set(0); return (200, status())
        case "set":
            guard parts.count > 1, let n = Int(parts[1]), (0...16).contains(n) else { return (400, "{\"error\":\"set 0..16\"}") }
            Backlight.set(Float(n) / 16); return (200, status())
        case "quit":
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { NSApp.terminate(nil) }
            return (200, "{\"quit\":true}")
        default: return (404, "{\"error\":\"unknown\"}")
        }
    }
    static func start() {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        var one: Int32 = 1; setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        var a = sockaddr_in(); a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); a.sin_family = sa_family_t(AF_INET)
        a.sin_port = port.bigEndian; a.sin_addr.s_addr = inet_addr("127.0.0.1")
        let ok = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        guard ok == 0, listen(fd, 8) == 0 else { Log.w("port \(port) busy: another copy is running, quitting"); exit(0) }
        Thread.detachNewThread {
            while true {
                let c = accept(fd, nil, nil); if c < 0 { continue }
                var buf = [UInt8](repeating: 0, count: 2048)
                let n = read(c, &buf, 2047)
                let req = n > 0 ? String(decoding: buf[0..<n], as: UTF8.self) : ""
                let path = req.split(separator: " ").dropFirst().first.map(String.init) ?? "/"
                let (code, body) = DispatchQueue.main.sync { handle(path) }
                let resp = "HTTP/1.1 \(code) OK\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
                _ = resp.withCString { write(c, $0, strlen($0)) }
                close(c)
            }
        }
        Log.w("api on 127.0.0.1:\(port)")
    }
}

// MARK: app
final class Delegate: NSObject, NSApplicationDelegate {
    var retry: Timer?
    func applicationDidFinishLaunching(_ n: Notification) {
        Log.w("v\(VERSION) start, backlight client \(Backlight.available ? "ok" : "MISSING")")
        API.start()
        if !KeyTap.install() {
            Log.w("no Accessibility yet: asking, retrying every 5 s")
            _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
            retry = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { t in if KeyTap.install() { t.invalidate() } }
        }
        for s in [SIGTERM, SIGINT] {
            signal(s, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: s, queue: .main)
            src.setEventHandler { NSApp.terminate(nil) }; src.resume(); sigs.append(src)
        }
        Updater.checkAtStart()
    }
    var sigs: [DispatchSourceSignal] = []
    func applicationWillTerminate(_ n: Notification) {
        if let t = KeyTap.tap { CGEvent.tapEnable(tap: t, enable: false) }
        Log.w("stopped")
        Log.q.sync {}
    }
}

@main enum Main {
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let d = Delegate(); app.delegate = d
        app.run()
    }
}
