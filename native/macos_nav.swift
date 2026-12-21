import AppKit
import ApplicationServices
import CoreAudio
import CoreGraphics
import Darwin
import Foundation
import ImageIO
import IOKit.ps
import UniformTypeIdentifiers
import Vision
import ScreenCaptureKit

let HUD_SOCKET_PATH = "/tmp/macos_nav_hud.sock"

// MARK: - Unix Domain Socket Client for macos-nav-hud

@discardableResult
func hudSend(_ msg: String) -> String? {
    let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    defer { Darwin.close(fd) }

    var tv = timeval(tv_sec: 0, tv_usec: 150_000)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let pathBytes = HUD_SOCKET_PATH.utf8CString
    guard pathBytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else { return nil }
    withUnsafeMutableBytes(of: &addr.sun_path) { buf in
        pathBytes.withUnsafeBytes { src in
            buf.copyMemory(from: src)
        }
    }

    let res = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    guard res == 0 else { return nil }

    let payload = msg.hasSuffix("\n") ? msg : msg + "\n"
    _ = payload.withCString { Darwin.send(fd, $0, strlen($0), 0) }

    var buf = [CChar](repeating: 0, count: 64)
    let n = Darwin.recv(fd, &buf, buf.count - 1, 0)
    if n > 0 {
        buf[n] = 0
        return String(cString: buf).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    return nil
}

func isHudAlive(_ reply: String?) -> Bool {
    guard let r = reply else { return false }
    return r.hasPrefix("ALIVE|")
}

func requireVisibleHUD(display: String? = nil) {
    let initial = hudSend("CHECK")
    if initial == "ABORT" {
        fputs("aborted: emergency stop (Esc x2) active\n", stderr)
        exit(130)
    }
    if isHudAlive(initial) {
        return
    }

    // Border not running/visible: attempt to start macos-nav-hud once
    let dir = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().path
    let hudPath = "\(dir)/macos-nav-hud"
    guard FileManager.default.isExecutableFile(atPath: hudPath) else {
        fputs("BLOCKED: macos-nav-hud binary not found at \(hudPath). GUI actions are forbidden without the glowing border.\n", stderr)
        exit(2)
    }
    _ = try? runProc(hudPath, ["start", "--bg", "--display", display ?? "auto"])

    for _ in 0..<20 {
        let reply = hudSend("CHECK")
        if reply == "ABORT" {
            fputs("aborted: emergency stop (Esc x2) active\n", stderr)
            exit(130)
        }
        if isHudAlive(reply) {
            return
        }
        usleep(50_000)
    }

    fputs("BLOCKED: glowing HUD border is not running/visible. GUI actions are forbidden without the border.\n", stderr)
    exit(2)
}

func hudStatus(_ phase: String, _ message: String) {
    let clean = message.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "|", with: " ")
    let reply = hudSend("STATUS|\(phase)|\(clean)")
    if reply == "ABORT" {
        fputs("aborted: emergency stop (Esc x2) active\n", stderr)
        exit(130)
    }
    if reply == nil || reply == "NO_BORDER" {
        fputs("BLOCKED: glowing HUD border lost connection during execution. Stopping.\n", stderr)
        exit(2)
    }
}
// MARK: - Models

struct WindowInfo: Codable {
    var frame: CGRect { CGRect(x: x, y: y, width: w, height: h) }
    let wid: UInt32
    let pid: Int32
    let owner: String
    let title: String
    let x: Double
    let y: Double
    let w: Double
    let h: Double
}

struct DetectedElement: Codable {
    let id: Int
    let text: String
    let source: String
    let x: Int
    let y: Int
    let w: Int
    let h: Int
    let confidence: Float
    // Set only for an unambiguous exact AX association in a window shot.
    var axRole: String?
}

struct ShotState: Codable {
    let timestamp: Double
    let imagePath: String
    let originX: Double
    let originY: Double
    let logicalW: Double
    let logicalH: Double
    let pixelW: Int
    let pixelH: Int
    let displayID: CGDirectDisplayID?
    let window: WindowInfo?
    let elements: [DetectedElement]
}

// An input invalidates coordinates and OCR, but a subsequent search still needs
// to know which display/window to observe. Keep no title or screen contents here.
struct SearchScope: Codable {
    let displayID: CGDirectDisplayID
    let pid: Int32?
    let wid: UInt32?

    init(displayID: CGDirectDisplayID, window: WindowInfo?) {
        self.displayID = displayID
        pid = window?.pid
        wid = window?.wid
    }

    func save(to path: String?) {
        guard let path else { return }
        do {
            try JSONEncoder().encode(self).write(to: URL(fileURLWithPath: path), options: .atomic)
        } catch { fail("Unable to save the search target.") }
    }

    static func load(from path: String?) -> SearchScope? {
        guard let path, FileManager.default.fileExists(atPath: path) else { return nil }
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let target = try? JSONDecoder().decode(Self.self, from: data),
              (target.pid == nil) == (target.wid == nil) else { fail("Invalid search target. Take a new shot.") }
        return target
    }

    func matches(_ window: WindowInfo) -> Bool {
        window.pid == pid && window.wid == wid
    }

    func resolveWindow() -> WindowInfo? {
        guard wid != nil else { return nil }
        guard let window = visibleWindows().first(where: matches) else {
            fail("Previous window unavailable. Specify a new target.")
        }
        return window
    }
}

// MARK: - Keycodes & Modifiers

let MOD_FLAGS: [String: CGEventFlags] = [
    "shift": .maskShift,
    "ctrl": .maskControl,
    "control": .maskControl,
    "alt": .maskAlternate,
    "opt": .maskAlternate,
    "option": .maskAlternate,
    "cmd": .maskCommand,
    "command": .maskCommand,
]

let KEYCODES: [String: CGKeyCode] = [
    "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
    "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19,
    "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26, "-": 27, "8": 28,
    "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35, "enter": 36,
    "return": 36, "l": 37, "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43,
    "/": 44, "n": 45, "m": 46, ".": 47, "tab": 48, "space": 49, "`": 50,
    "backspace": 51, "delete": 51, "esc": 53, "escape": 53,
    "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97, "f7": 98, "f8": 100,
    "f9": 101, "f10": 109, "f11": 103, "f12": 111,
    "home": 115, "pageup": 116, "forwarddelete": 117, "end": 119, "pagedown": 121,
    "left": 123, "right": 124, "down": 125, "up": 126,
]

let DEFAULT_STATE_PATH = "/tmp/macos_nav_state.json"

// MARK: - Helpers

func fail(_ msg: String) -> Never {
    fputs("error: \(msg)\n", stderr)
    exit(1)
}

func runProc(_ launchPath: String, _ args: [String]) throws -> (Int32, String) {
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: launchPath)
    proc.arguments = args
    let pipe = Pipe()
    proc.standardOutput = pipe
    proc.standardError = pipe
    try proc.run()
    proc.waitUntilExit()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    let out = String(data: data, encoding: .utf8) ?? ""
    return (proc.terminationStatus, out)
}

struct DisplayInfo {
    let index: Int // 1-based index matching screencapture -D
    let id: CGDirectDisplayID
    let name: String
    let builtin: Bool
    let bounds: CGRect
}

func listDisplays() -> [DisplayInfo] {
    var ids = [CGDirectDisplayID](repeating: 0, count: 16)
    var count: UInt32 = 0
    guard CGGetActiveDisplayList(16, &ids, &count) == .success, count > 0 else {
        let mid = CGMainDisplayID()
        return [DisplayInfo(index: 1, id: mid, name: "Main", builtin: CGDisplayIsBuiltin(mid) != 0, bounds: CGDisplayBounds(mid))]
    }
    let nsScreens = NSScreen.screens
    var out: [DisplayInfo] = []
    for i in 0..<Int(count) {
        let did = ids[i]
        let name = nsScreens.first(where: {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == did
        })?.localizedName ?? (CGDisplayIsBuiltin(did) != 0 ? "Built-in" : "External \(i + 1)")
        out.append(DisplayInfo(
            index: i + 1,
            id: did,
            name: name,
            builtin: CGDisplayIsBuiltin(did) != 0,
            bounds: CGDisplayBounds(did)
        ))
    }
    return out
}

func resolveDisplay(_ spec: String?) -> DisplayInfo {
    let displays = listDisplays()
    let s = (spec ?? "auto").lowercased()
    if let idx = Int(s), idx >= 1, idx <= displays.count {
        return displays[idx - 1]
    }
    if s == "builtin" || s == "main" {
        return displays.first(where: { $0.builtin }) ?? displays[0]
    }
    // "auto" or "external": prefer external display when connected
    return displays.first(where: { !$0.builtin }) ?? displays[0]
}

func displayContaining(rect: CGRect) -> DisplayInfo? {
    let displays = listDisplays()
    var best: DisplayInfo? = nil
    var bestArea: CGFloat = 0
    for d in displays {
        let inter = d.bounds.intersection(rect)
        if !inter.isNull {
            let area = inter.width * inter.height
            if area > bestArea {
                bestArea = area
                best = d
            }
        }
    }
    return best ?? displays.first
}

func moveWindowToDisplay(pid: Int32, target: DisplayInfo) {
    guard pid > 0, AXIsProcessTrusted() else { return }
    let appEl = AXUIElementCreateApplication(pid)
    var winVal: AnyObject?
    let winEl: AXUIElement
    if AXUIElementCopyAttributeValue(appEl, kAXFocusedWindowAttribute as CFString, &winVal) == .success, let w = winVal {
        winEl = (w as! AXUIElement)
    } else if AXUIElementCopyAttributeValue(appEl, kAXMainWindowAttribute as CFString, &winVal) == .success, let w = winVal {
        winEl = (w as! AXUIElement)
    } else if AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute as CFString, &winVal) == .success,
              let wins = winVal as? [AXUIElement], let first = wins.first {
        winEl = first
    } else {
        return
    }

    if let curFrame = axFrame(winEl), let curDisp = displayContaining(rect: curFrame), curDisp.id == target.id {
        return // Already on target display
    }

    let b = target.bounds
    var newPos = CGPoint(x: b.origin.x + 16, y: b.origin.y + 32)
    var newSize = CGSize(width: max(800, b.width - 32), height: max(600, b.height - 64))
    if let posAx = AXValueCreate(.cgPoint, &newPos) {
        AXUIElementSetAttributeValue(winEl, kAXPositionAttribute as CFString, posAx)
    }
    if let sizeAx = AXValueCreate(.cgSize, &newSize) {
        AXUIElementSetAttributeValue(winEl, kAXSizeAttribute as CFString, sizeAx)
    }
    usleep(200_000)
}

func hudSetDisplay(_ did: CGDirectDisplayID) {
    _ = hudSend("DISPLAY|id:\(did)")
}

func mainDisplayBounds() -> CGRect {
    return CGDisplayBounds(CGMainDisplayID())
}

func cursorPos() -> CGPoint {
    return CGEvent(source: nil)?.location ?? .zero
}

// CGWindowList is front-to-back. The largest window may be behind a dialog.
func visibleWindows() -> [WindowInfo] {
    let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
    return list.compactMap { item in
        guard let owner = item[kCGWindowOwnerName as String] as? String,
              item[kCGWindowLayer as String] as? Int == 0,
              let wid = item[kCGWindowNumber as String] as? UInt32,
              let pid = item[kCGWindowOwnerPID as String] as? Int32,
              let bounds = item[kCGWindowBounds as String] as? NSDictionary,
              let rect = CGRect(dictionaryRepresentation: bounds), !rect.isEmpty
        else { return nil }
        return WindowInfo(wid: wid, pid: pid, owner: owner, title: item[kCGWindowName as String] as? String ?? "",
                          x: rect.minX, y: rect.minY, w: rect.width, h: rect.height)
    }
}

func windowAtPoint(_ point: CGPoint) -> WindowInfo? {
    visibleWindows().first { $0.frame.contains(point) }
}

func findAppWindow(_ appName: String, exact: Bool = false) -> WindowInfo? {
    let candidates = visibleWindows().filter { $0.w >= 120 && $0.h >= 80 }
    if appName == DefaultBrowser.alias {
        guard let browser = DefaultBrowser.resolve() else { return nil }
        let pids = Set(NSRunningApplication.runningApplications(withBundleIdentifier: browser.bundleID).map { $0.processIdentifier })
        return candidates.first { pids.contains($0.pid) }
    }
    if let match = candidates.first(where: { matchesLabel($0.owner, appName) }) { return match }
    if exact || appName.isEmpty { return nil }
    let partial = candidates.filter { $0.owner.localizedCaseInsensitiveContains(appName) }
    return Set(partial.map { $0.pid }).count == 1 ? partial.first : nil
}

func focusApp(pid: Int32) {
    guard pid > 0 else { return }
    if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid { return }
    if let app = NSRunningApplication(processIdentifier: pid) {
        if let bid = app.bundleIdentifier, !bid.isEmpty {
            _ = try? runProc("/usr/bin/open", ["-b", bid])
        } else {
            app.activate()
        }
        usleep(350_000)
    }
}

func focusApp(_ appName: String) {
    if appName == DefaultBrowser.alias {
        guard let browser = DefaultBrowser.resolve() else { fail("No default web browser found in macOS.") }
        _ = try? runProc("/usr/bin/open", ["-a", browser.url.path])
    } else if let running = NSWorkspace.shared.runningApplications.first(where: {
        matchesLabel($0.localizedName ?? "", appName)
    }), let bid = running.bundleIdentifier, !bid.isEmpty {
        _ = try? runProc("/usr/bin/open", ["-b", bid])
    } else {
        _ = try? runProc("/usr/bin/open", ["-a", appName])
    }
    // Wait up to ~900ms for Space switch / window raise to complete
    for _ in 0..<9 {
        usleep(100_000)
        if findAppWindow(appName) != nil {
            usleep(120_000)
            return
        }
    }
}

// MARK: - Human Input

func moveHuman(to target: CGPoint, duration: Double = 0.32) {
    let start = cursorPos()
    let dx = target.x - start.x
    let dy = target.y - start.y
    let dist = hypot(dx, dy)
    let steps = max(10, min(55, Int(dist / 14.0)))
    let jitter = min(28.0, max(6.0, dist * 0.08))
    let ctrl = CGPoint(
        x: (start.x + target.x) / 2.0 + Double.random(in: -jitter...jitter),
        y: (start.y + target.y) / 2.0 + Double.random(in: -jitter...jitter)
    )
    let dt = max(0.06, duration) / Double(steps)

    for i in 1...steps {
        let t = Double(i) / Double(steps)
        let u = 3 * t * t - 2 * t * t * t
        let inv = 1.0 - u
        let px = inv * inv * start.x + 2 * inv * u * ctrl.x + u * u * target.x
        let py = inv * inv * start.y + 2 * inv * u * ctrl.y + u * u * target.y
        if let ev = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: CGPoint(x: px, y: py), mouseButton: .left) {
            ev.post(tap: .cghidEventTap)
        }
        usleep(UInt32(dt * Double.random(in: 0.72...1.28) * 1_000_000))
    }
    if let ev = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: target, mouseButton: .left) {
        ev.post(tap: .cghidEventTap)
    }
}

func clickTravelTime(from start: CGPoint, to target: CGPoint) -> Double {
    min(0.24, 0.065 + hypot(target.x - start.x, target.y - start.y) / 7000)
}

func clickHuman(at pt: CGPoint, button: String = "left", count: Int = 1, duration: Double? = nil, check: () -> Void = {}) {
    moveHuman(to: pt, duration: duration ?? clickTravelTime(from: cursorPos(), to: pt))
    usleep(UInt32(Double.random(in: 0.035...0.08) * 1_000_000))

    let (downType, upType, cgBtn): (CGEventType, CGEventType, CGMouseButton) =
        button == "right" ? (.rightMouseDown, .rightMouseUp, .right) : (.leftMouseDown, .leftMouseUp, .left)

    for c in 1...max(1, count) {
        check()
        let cursor = cursorPos()
        guard hypot(cursor.x - pt.x, cursor.y - pt.y) <= 3 else { fail("Pointer moved. Click stopped.") }
        if let down = CGEvent(mouseEventSource: nil, mouseType: downType, mouseCursorPosition: pt, mouseButton: cgBtn) {
            down.setIntegerValueField(.mouseEventClickState, value: Int64(c))
            down.post(tap: .cghidEventTap)
        }
        usleep(UInt32(Double.random(in: 0.035...0.075) * 1_000_000))
        if let up = CGEvent(mouseEventSource: nil, mouseType: upType, mouseCursorPosition: pt, mouseButton: cgBtn) {
            up.setIntegerValueField(.mouseEventClickState, value: Int64(c))
            up.post(tap: .cghidEventTap)
        }
        if c < count {
            usleep(UInt32(Double.random(in: 0.055...0.105) * 1_000_000))
        }
    }
}

func dragHuman(from start: CGPoint, to end: CGPoint, duration: Double = 0.45) {
    moveHuman(to: start, duration: 0.25)
    usleep(50_000)
    if let down = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: start, mouseButton: .left) {
        down.post(tap: .cghidEventTap)
    }
    usleep(40_000)
    let dist = hypot(end.x - start.x, end.y - start.y)
    let steps = max(14, min(60, Int(dist / 12.0)))
    let dt = max(0.12, duration) / Double(steps)
    for i in 1...steps {
        let t = Double(i) / Double(steps)
        let u = 3 * t * t - 2 * t * t * t
        let px = start.x + (end.x - start.x) * u
        let py = start.y + (end.y - start.y) * u
        if let drag = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDragged, mouseCursorPosition: CGPoint(x: px, y: py), mouseButton: .left) {
            drag.post(tap: .cghidEventTap)
        }
        usleep(UInt32(dt * 1_000_000))
    }
    if let up = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: end, mouseButton: .left) {
        up.post(tap: .cghidEventTap)
    }
}

func needsDirectUnicodePaste(_ text: String) -> Bool {
    // Japanese/CJK, emojis, or non-BMP/complex scripts work 100% reliably via clipboard-preserving direct paste
    for scalar in text.unicodeScalars {
        let v = scalar.value
        if v > 0x024F { return true } // Beyond Latin Extended-B (covers Japanese Hiragana/Katakana/Kanji, CJK, Cyrillic, Arabic, Emoji)
    }
    return false
}

// Save all pasteboard representations, including rich text and multiple
// items. Refuse a lossy paste and never restore over a newer user copy.
func pasteText(_ text: String, board: NSPasteboard, check: () -> Bool, send: () -> Void) -> Bool {
    let initial = board.changeCount
    guard check(), let items = board.pasteboardItems else { return false }
    var saved = [NSPasteboardItem]()
    for item in items {
        let copy = NSPasteboardItem()
        guard !item.types.isEmpty else { return false }
        for type in item.types {
            if let data = item.data(forType: type) {
                guard copy.setData(data, forType: type) else { return false }
            } else if type.rawValue == "public.utf16-external-plain-text", item.types.contains(.string) {
                // AppKit advertises this conversion even when it provides only UTF-8.
                continue
            } else { return false }
        }
        saved.append(copy)
    }
    guard check(), board.changeCount == initial else { return false }
    let owned = board.clearContents()
    let written = board.setString(text, forType: .string)
    defer {
        if board.changeCount == owned {
            board.clearContents()
            if !saved.isEmpty { board.writeObjects(saved) }
        }
    }
    guard written, check(), board.changeCount == owned else { return false }
    send()
    usleep(140_000)
    return true
}

func typeHuman(_ text: String, wpm: Int = 220, usePaste: Bool = false, forceKeys: Bool = false, check: () -> Bool = { true }) {
    let direct = usePaste || (!forceKeys && needsDirectUnicodePaste(text))
    if direct {
        guard pasteText(text, board: NSPasteboard.general, check: check, send: { hotkey("cmd+v") })
        else { fail("Paste cancelled. Check keyboard focus and clipboard availability.") }
        return
    }

    // WPM is measured from key-down to key-down, including key hold and
    // focus checks. Never send a burst to catch up after a slow target.
    let baseDelay = 60.0 / (Double(max(40, wpm)) * 5)
    var nextKey = 0.0
    for ch in text {
        let remaining = nextKey - ProcessInfo.processInfo.systemUptime
        if remaining > 0 { usleep(UInt32(remaining * 1_000_000)) }
        guard check() else { fail("Keyboard focus changed or HUD stopped. Inspect before continuing.") }
        nextKey = ProcessInfo.processInfo.systemUptime + baseDelay * Double.random(in: 0.8...1.2)
        if ch == "\n" {
            hotkey("enter")
            nextKey = ProcessInfo.processInfo.systemUptime + baseDelay
            continue
        }
        if ch == "\t" {
            hotkey("tab")
            nextKey = ProcessInfo.processInfo.systemUptime + baseDelay
            continue
        }
        var utf16 = Array(String(ch).utf16)
        if let down = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true) {
            down.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: &utf16)
            down.post(tap: .cghidEventTap)
        }
        usleep(UInt32(Double.random(in: 0.012...0.032) * 1_000_000))
        if let up = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false) {
            up.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: &utf16)
            up.post(tap: .cghidEventTap)
        }
    }
}

func parseCombo(_ combo: String) -> (CGKeyCode, CGEventFlags)? {
    let parts = combo.split(separator: "+", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
    var flags: CGEventFlags = []
    var keyName: String? = nil
    for p in parts {
        if let f = MOD_FLAGS[p] {
            flags.insert(f)
        } else {
            guard keyName == nil else { return nil }
            keyName = p
        }
    }
    guard let k = keyName, let kc = KEYCODES[k] else { return nil }
    return (kc, flags)
}

func hotkey(_ combo: String) {
    guard let (kc, flags) = parseCombo(combo) else {
        fail("Unknown key combo: \(combo)")
    }
    if let down = CGEvent(keyboardEventSource: nil, virtualKey: kc, keyDown: true) {
        down.flags = flags
        down.post(tap: .cghidEventTap)
    }
    usleep(UInt32(Double.random(in: 0.035...0.07) * 1_000_000))
    if let up = CGEvent(keyboardEventSource: nil, virtualKey: kc, keyDown: false) {
        up.flags = flags
        up.post(tap: .cghidEventTap)
    }
}

func scrollHuman(dy: Int32, dx: Int32 = 0, steps: Int = 8, at pt: CGPoint? = nil,
                 fast: Bool = false, check: () -> Void = {}) {
    if let pt, hypot(cursorPos().x - pt.x, cursorPos().y - pt.y) > 1 {
        moveHuman(to: pt, duration: fast ? 0.06 : 0.22)
        usleep(15_000)
    }
    let count = min(max(1, steps), 100)
    func portion(_ total: Int32, _ step: Int) -> Int32 {
        Int32(Int(total) * (step + 1) / count - Int(total) * step / count)
    }
    for i in 0..<count {
        check()
        if let pt, fast, hypot(cursorPos().x - pt.x, cursorPos().y - pt.y) > 3 { fail("Pointer moved during scroll") }
        guard let ev = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                               wheel1: portion(dy, i), wheel2: portion(dx, i), wheel3: 0)
        else { fail("Could not create scroll event") }
        ev.post(tap: .cghidEventTap)
        usleep(fast ? 12_000 : UInt32.random(in: 20_000...45_000))
    }
}

// MARK: - Vision OCR + Optimized Annotated Screenshot

func runOCR(on cgImage: CGImage, originX: Double, originY: Double, logicalW: Double, logicalH: Double, fast: Bool) -> [DetectedElement] {
    var results: [DetectedElement] = []
    let request = VNRecognizeTextRequest { req, _ in
        guard let obs = req.results as? [VNRecognizedTextObservation] else { return }
        for o in obs {
            guard let top = o.topCandidates(1).first else { continue }
            let text = top.string.trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty { continue }
            let box = o.boundingBox
            let w = box.size.width * logicalW
            let h = box.size.height * logicalH
            if w < 6 || h < 6 { continue }
            let cx = originX + (box.origin.x + box.size.width / 2.0) * logicalW
            let cy = originY + (1.0 - (box.origin.y + box.size.height / 2.0)) * logicalH
            results.append(DetectedElement(
                id: 0,
                text: text,
                source: "ocr",
                x: Int(cx.rounded()),
                y: Int(cy.rounded()),
                w: Int(w.rounded()),
                h: Int(h.rounded()),
                confidence: top.confidence
            ))
        }
    }
    request.recognitionLevel = fast ? .fast : .accurate
    request.usesLanguageCorrection = false
    request.recognitionLanguages = ["en-US", "es-ES", "ja-JP"]

    let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
    do {
        try handler.perform([request])
        // Vision can report success but return no regions on a text-heavy page.
        if results.isEmpty && !fast {
            request.recognitionLevel = .fast
            try handler.perform([request])
        }
    } catch { fail("Vision OCR failed: \(error.localizedDescription)") }
    return results
}

// Only the immutable image goes to the Vision child task. AX objects
// stay in the caller. Merge after both reads from this view have finished.
func withOCR<T>(on image: CGImage, originX: Double, originY: Double, logicalW: Double,
                logicalH: Double, fast: Bool, alongside: () -> T) async -> ([DetectedElement], T) {
    async let text = runOCR(on: image, originX: originX, originY: originY,
                            logicalW: logicalW, logicalH: logicalH, fast: fast)
    let other = alongside()
    return await (text, other)
}

// MARK: - Lightweight AX Icon Detector (icon-only controls missed by OCR)

func axString(_ el: AXUIElement, _ attr: String) -> String? {
    var val: AnyObject?
    guard AXUIElementCopyAttributeValue(el, attr as CFString, &val) == .success,
          let s = val as? String
    else { return nil }
    let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed
}

func axFrame(_ el: AXUIElement) -> CGRect? {
    var posVal: AnyObject?
    var sizeVal: AnyObject?
    guard AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &posVal) == .success,
          AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &sizeVal) == .success,
          let pVal = posVal, let sVal = sizeVal
    else { return nil }
    return axRect(pVal, sVal)
}

func axRect(_ pVal: CFTypeRef, _ sVal: CFTypeRef) -> CGRect? {
    guard CFGetTypeID(pVal) == AXValueGetTypeID(), CFGetTypeID(sVal) == AXValueGetTypeID()
    else { return nil }
    var pt = CGPoint.zero
    var sz = CGSize.zero
    guard AXValueGetValue(pVal as! AXValue, .cgPoint, &pt),
          AXValueGetValue(sVal as! AXValue, .cgSize, &sz)
    else { return nil }
    return CGRect(origin: pt, size: sz)
}

func iconCandidates(pid: Int32, in bounds: CGRect, window: WindowInfo?) -> ControlScan {
    guard pid > 0, AXIsProcessTrusted() else { return ([], true, []) }
    let appEl = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(appEl, 0.1)
    guard let root = axChild(appEl, kAXFocusedWindowAttribute) ?? axChild(appEl, kAXMainWindowAttribute)
    else { return ([], true, []) }
    if let window {
        guard let rect = axFrame(root), sameFrame(rect, window.frame) else { return ([], true, []) }
    }
    return scanControls(root, in: bounds, budget: 0.22)
}

func uncoveredIcons(_ controls: [Control], existingOCR: [DetectedElement]) -> [DetectedElement] {
    let ocrRects = existingOCR.map {
        CGRect(x: $0.x - $0.w / 2, y: $0.y - $0.h / 2, width: $0.w, height: $0.h)
    }
    return controls.compactMap { control in
        let rect = control.frame
        guard !ocrRects.contains(where: { $0.intersects(rect.insetBy(dx: 2, dy: 2)) }) else { return nil }
        let name = control.label.isEmpty ? "(unlabeled \(control.role.dropFirst(2)))" : control.label
        return DetectedElement(id: 0, text: name, source: "ax",
                               x: Int(rect.midX.rounded()), y: Int(rect.midY.rounded()),
                               w: Int(rect.width.rounded()), h: Int(rect.height.rounded()), confidence: 1)
    }
}

func mergeAndIndexElements(_ ocr: [DetectedElement], _ ax: [DetectedElement]) -> [DetectedElement] {
    var all = ocr + ax
    all.sort { a, b in
        let rowA = a.y / 12
        let rowB = b.y / 12
        if rowA != rowB { return rowA < rowB }
        return a.x < b.x
    }
    return all.enumerated().map { idx, el in
        DetectedElement(id: idx + 1, text: el.text, source: el.source, x: el.x, y: el.y, w: el.w, h: el.h, confidence: el.confidence)
    }
}

func renderAnnotatedImage(
    source: CGImage,
    originX: Double,
    originY: Double,
    logicalW: Double,
    logicalH: Double,
    elements: [DetectedElement],
    drawGrid: Bool,
    drawBadges: Bool,
    maxWidth: Int,
    outPath: String,
    jpegQuality: Double
) -> (Int, Int) {
    let srcW = Double(source.width)
    let srcH = Double(source.height)
    let scale = srcW > Double(maxWidth) ? Double(maxWidth) / srcW : 1.0
    let outW = max(1, Int((srcW * scale).rounded()))
    let outH = max(1, Int((srcH * scale).rounded()))

    let colorSpace = CGColorSpaceCreateDeviceRGB()
    guard let ctx = CGContext(
        data: nil,
        width: outW,
        height: outH,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else {
        fail("Failed to create CGContext")
    }

    ctx.interpolationQuality = .high
    // Draw base screenshot (bottom-left CG origin)
    ctx.draw(source, in: CGRect(x: 0, y: 0, width: outW, height: outH))

    // Flip to top-left origin for overlays & NSAttributedString text
    ctx.saveGState()
    ctx.translateBy(x: 0, y: CGFloat(outH))
    ctx.scaleBy(x: 1, y: -1)

    let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: true)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = nsCtx

    let toPxX: (Double) -> CGFloat = { lx in CGFloat(((lx - originX) / logicalW) * Double(outW)) }
    let toPxY: (Double) -> CGFloat = { ly in CGFloat(((ly - originY) / logicalH) * Double(outH)) }

    // 1. Subtle logical coordinate grid (every 100 logical points)
    if drawGrid {
        let step = 100.0
        ctx.setLineWidth(1.0)
        ctx.setStrokeColor(CGColor(red: 0.0, green: 0.65, blue: 1.0, alpha: 0.24))

        let gridFont = NSFont.monospacedSystemFont(ofSize: 10, weight: .bold)
        let labelAttrs: [NSAttributedString.Key: Any] = [
            .font: gridFont,
            .foregroundColor: NSColor.white,
        ]

        let firstX = ceil(originX / step) * step
        var lx = firstX
        while lx < originX + logicalW {
            let px = toPxX(lx)
            ctx.move(to: CGPoint(x: px, y: 0))
            ctx.addLine(to: CGPoint(x: px, y: CGFloat(outH)))
            ctx.strokePath()

            let tag = "\(Int(lx))" as NSString
            let sz = tag.size(withAttributes: labelAttrs)
            ctx.setFillColor(CGColor(red: 0.0, green: 0.35, blue: 0.75, alpha: 0.78))
            ctx.fill(CGRect(x: px + 2, y: 2, width: sz.width + 4, height: sz.height + 1))
            tag.draw(at: CGPoint(x: px + 4, y: 2), withAttributes: labelAttrs)
            lx += step
        }

        let firstY = ceil(originY / step) * step
        var ly = firstY
        while ly < originY + logicalH {
            let py = toPxY(ly)
            ctx.move(to: CGPoint(x: 0, y: py))
            ctx.addLine(to: CGPoint(x: CGFloat(outW), y: py))
            ctx.strokePath()

            let tag = "\(Int(ly))" as NSString
            let sz = tag.size(withAttributes: labelAttrs)
            ctx.setFillColor(CGColor(red: 0.0, green: 0.35, blue: 0.75, alpha: 0.78))
            ctx.fill(CGRect(x: 2, y: py + 2, width: sz.width + 4, height: sz.height + 1))
            tag.draw(at: CGPoint(x: 4, y: py + 2), withAttributes: labelAttrs)
            ly += step
        }
    }

    // 2. Numbered OCR element markers
    if drawBadges && !elements.isEmpty {
        let badgeFont = NSFont.monospacedSystemFont(ofSize: 10, weight: .bold)
        let badgeAttrs: [NSAttributedString.Key: Any] = [
            .font: badgeFont,
            .foregroundColor: NSColor.white,
        ]
        var usedBadges: [CGRect] = []

        for el in elements {
            let bx = toPxX(Double(el.x) - Double(el.w) / 2.0)
            let by = toPxY(Double(el.y) - Double(el.h) / 2.0)
            let bw = CGFloat(Double(el.w) / logicalW * Double(outW))
            let bh = CGFloat(Double(el.h) / logicalH * Double(outH))

            let isAX = el.source == "ax"
            // Thin box around detected element (red=OCR, teal=AX icon)
            ctx.setLineWidth(1.0)
            ctx.setStrokeColor(isAX
                ? CGColor(red: 0.05, green: 0.72, blue: 0.45, alpha: 0.65)
                : CGColor(red: 1.0, green: 0.25, blue: 0.15, alpha: 0.55))
            ctx.stroke(CGRect(x: bx, y: by, width: bw, height: bh))

            // Compact ID badge at top-left corner of box
            let tag = "\(el.id)" as NSString
            let sz = tag.size(withAttributes: badgeAttrs)
            let pillW = sz.width + 5
            let pillH = sz.height + 1
            let pillX = max(1, min(CGFloat(outW) - pillW - 1, bx))
            let pillY = max(1, min(CGFloat(outH) - pillH - 1, by - pillH + 2))
            let pillRect = CGRect(x: pillX, y: pillY, width: pillW, height: pillH)

            // Skip drawing badge text if it directly overlaps an existing badge (still in JSON/table)
            if usedBadges.contains(where: { $0.intersects(pillRect) }) { continue }
            usedBadges.append(pillRect)

            ctx.setFillColor(isAX
                ? CGColor(red: 0.05, green: 0.58, blue: 0.36, alpha: 0.88)
                : CGColor(red: 0.85, green: 0.12, blue: 0.12, alpha: 0.86))
            ctx.fill(pillRect)
            tag.draw(at: CGPoint(x: pillX + 2.5, y: pillY), withAttributes: badgeAttrs)
        }
    }

    NSGraphicsContext.restoreGraphicsState()
    ctx.restoreGState()

    guard let outImg = ctx.makeImage() else {
        fail("Failed to produce output image")
    }

    let url = URL(fileURLWithPath: outPath)
    let isPng = outPath.lowercased().hasSuffix(".png")
    let uti = isPng ? UTType.png.identifier : UTType.jpeg.identifier
    guard let dest = CGImageDestinationCreateWithURL(url as CFURL, uti as CFString, 1, nil) else {
        fail("Failed to create image destination at \(outPath)")
    }
    let props: [CFString: Any] = isPng ? [:] : [kCGImageDestinationLossyCompressionQuality: jpegQuality]
    CGImageDestinationAddImage(dest, outImg, props as CFDictionary)
    if !CGImageDestinationFinalize(dest) {
        fail("Failed to write image to \(outPath)")
    }
    return (outW, outH)
}

func saveState(_ state: ShotState, path: String) {
    let enc = JSONEncoder()
    do {
        try enc.encode(state).write(to: URL(fileURLWithPath: path), options: .atomic)
    } catch { fail("Could not save shot state: \(error.localizedDescription)") }
}

func loadState(path: String) -> ShotState {
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
          let state = try? JSONDecoder().decode(ShotState.self, from: data)
    else {
        fail("No previous shot state found at \(path). Run 'shot' first.")
    }
    return state
}
// MARK: - macOS System State & Control

func getBatteryInfo() -> [String: Any] {
    guard let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
          let list = IOPSCopyPowerSourcesList(snapshot)?.takeRetainedValue() as? [CFTypeRef]
    else { return ["present": false] }

    for ps in list {
        if let desc = IOPSGetPowerSourceDescription(snapshot, ps)?.takeUnretainedValue() as? [String: Any] {
            let cap = desc[kIOPSCurrentCapacityKey] as? Int ?? -1
            let maxCap = desc[kIOPSMaxCapacityKey] as? Int ?? 100
            let pct = maxCap > 0 ? Int((Double(cap) / Double(maxCap) * 100.0).rounded()) : cap
            let isCharging = (desc[kIOPSIsChargingKey] as? Bool) ?? false
            let isCharged = (desc[kIOPSIsChargedKey] as? Bool) ?? false
            let source = (desc[kIOPSPowerSourceStateKey] as? String) ?? "unknown"
            let timeToEmpty = desc[kIOPSTimeToEmptyKey] as? Int ?? -1
            let timeToFull = desc[kIOPSTimeToFullChargeKey] as? Int ?? -1
            let state = isCharged ? "charged" : (isCharging ? "charging" : "discharging")
            var info: [String: Any] = [
                "present": true,
                "percent": pct,
                "state": state,
                "power_source": source,
            ]
            if isCharging && timeToFull > 0 { info["minutes_to_full"] = timeToFull }
            if !isCharging && timeToEmpty > 0 { info["minutes_remaining"] = timeToEmpty }
            return info
        }
    }
    return ["present": false]
}

func wifiInterface() -> String {
    if let (_, out) = try? runProc("/usr/sbin/networksetup", ["-listallhardwareports"]) {
        let lines = out.components(separatedBy: .newlines)
        for i in 0..<lines.count {
            if lines[i].contains("Wi-Fi") || lines[i].contains("AirPort") {
                if i + 1 < lines.count, let range = lines[i + 1].range(of: "Device: ") {
                    let dev = String(lines[i + 1][range.upperBound...]).trimmingCharacters(in: .whitespaces)
                    if !dev.isEmpty { return dev }
                }
            }
        }
    }
    return "en0"
}

func getWifiInfo() -> [String: Any] {
    let iface = wifiInterface()
    var power = "unknown"
    if let (_, out) = try? runProc("/usr/sbin/networksetup", ["-getairportpower", iface]) {
        if out.lowercased().contains("on") { power = "on" }
        else if out.lowercased().contains("off") { power = "off" }
    }
    var ip = ""
    if let (rc, out) = try? runProc("/usr/sbin/ipconfig", ["getifaddr", iface]), rc == 0 {
        ip = out.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    var ssid = ""
    if let (rc, out) = try? runProc("/usr/sbin/ipconfig", ["getsummary", iface]), rc == 0 {
        for line in out.components(separatedBy: .newlines) {
            if line.contains(" SSID : ") {
                ssid = line.components(separatedBy: " SSID : ").last?.trimmingCharacters(in: .whitespaces) ?? ""
                break
            }
        }
    }
    return ["interface": iface, "power": power, "ip": ip, "ssid": ssid]
}

func coreAudioDeviceName(_ devID: AudioDeviceID) -> String {
    var addr = AudioObjectPropertyAddress(
        mSelector: kAudioObjectPropertyName,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    var name: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    if AudioObjectGetPropertyData(devID, &addr, 0, nil, &size, &name) == noErr,
       let n = name?.takeRetainedValue() {
        return n as String
    }
    return "unknown"
}

func defaultAudioDeviceName(_ selector: AudioObjectPropertySelector) -> String {
    var addr = AudioObjectPropertyAddress(
        mSelector: selector,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    var devID = AudioDeviceID(0)
    var size = UInt32(MemoryLayout<AudioDeviceID>.size)
    if AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &devID) == noErr {
        return coreAudioDeviceName(devID)
    }
    return "unknown"
}

func getActiveAudioApps() -> [[String: Any]] {
    var procAddr = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyProcessObjectList,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    var propSize: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &procAddr, 0, nil, &propSize) == noErr,
          propSize > 0
    else { return [] }

    let count = Int(propSize) / MemoryLayout<AudioObjectID>.size
    var objs = [AudioObjectID](repeating: 0, count: count)
    guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &procAddr, 0, nil, &propSize, &objs) == noErr else {
        return []
    }

    var active: [[String: Any]] = []
    for obj in objs {
        var runAddr = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyIsRunningOutput,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var isRun: UInt32 = 0
        var rSize = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(obj, &runAddr, 0, nil, &rSize, &isRun) == noErr, isRun != 0 else { continue }

        var pidAddr = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyPID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var pid: pid_t = 0
        var pSize = UInt32(MemoryLayout<pid_t>.size)
        _ = AudioObjectGetPropertyData(obj, &pidAddr, 0, nil, &pSize, &pid)

        var bidAddr = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyBundleID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var bid: Unmanaged<CFString>?
        var bSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var bundle = ""
        if AudioObjectGetPropertyData(obj, &bidAddr, 0, nil, &bSize, &bid) == noErr,
           let b = bid?.takeRetainedValue() {
            bundle = b as String
        }
        let appName = NSRunningApplication(processIdentifier: pid)?.localizedName ?? bundle
        active.append(["pid": Int(pid), "app": appName, "bundle_id": bundle])
    }
    return active
}

func sendMediaKey(_ action: String) -> Bool {
    let keyType: Int32
    switch action.lowercased() {
    case "play", "pause", "play_pause", "toggle": keyType = 16 // NX_KEYTYPE_PLAY
    case "next", "forward": keyType = 17                       // NX_KEYTYPE_NEXT
    case "previous", "prev", "back": keyType = 18              // NX_KEYTYPE_PREVIOUS
    default: return false
    }
    for isDown in [true, false] {
        let flags = NSEvent.ModifierFlags(rawValue: isDown ? 0xa00 : 0xb00)
        let data1 = Int((keyType << 16) | (isDown ? 0xa00 : 0xb00))
        if let ev = NSEvent.otherEvent(
            with: .systemDefined,
            location: .zero,
            modifierFlags: flags,
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            subtype: 8,
            data1: data1,
            data2: -1
        ) {
            ev.cgEvent?.post(tap: .cghidEventTap)
        }
        usleep(30_000)
    }
    return true
}

func getAudioInfo() -> [String: Any] {
    var res: [String: Any] = [
        "output_device": defaultAudioDeviceName(kAudioHardwarePropertyDefaultOutputDevice),
        "input_device": defaultAudioDeviceName(kAudioHardwarePropertyDefaultInputDevice),
        "active_audio_apps": getActiveAudioApps(),
    ]
    if let (rc, out) = try? runProc("/usr/bin/osascript", ["-e", "get volume settings"]), rc == 0 {
        for part in out.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: ",") {
            let kv = part.trimmingCharacters(in: .whitespaces).components(separatedBy: ":")
            if kv.count == 2 {
                let k = kv[0].trimmingCharacters(in: .whitespaces)
                let v = kv[1].trimmingCharacters(in: .whitespaces)
                if k == "output volume", let n = Int(v) { res["output_volume"] = n }
                else if k == "input volume", let n = Int(v) { res["input_volume"] = n }
                else if k == "output muted" { res["muted"] = (v == "true") }
            }
        }
    }
    return res
}

func getDisplayBrightness() -> Int? {
    guard let handle = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY),
          let sym = dlsym(handle, "DisplayServicesGetBrightness")
    else { return nil }
    typealias Fn = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
    let fn = unsafeBitCast(sym, to: Fn.self)
    var val: Float = 0
    let rc = fn(CGMainDisplayID(), &val)
    return rc == 0 ? Int((val * 100.0).rounded()) : nil
}

func setDisplayBrightness(_ percent: Int) -> Bool {
    guard let handle = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY),
          let sym = dlsym(handle, "DisplayServicesSetBrightness")
    else { return false }
    typealias Fn = @convention(c) (CGDirectDisplayID, Float) -> Int32
    let fn = unsafeBitCast(sym, to: Fn.self)
    let clamped = max(0.0, min(1.0, Float(percent) / 100.0))
    return fn(CGMainDisplayID(), clamped) == 0
}

func getDarkMode() -> Bool {
    let (rc, out) = (try? runProc("/usr/bin/osascript", ["-e", "tell application \"System Events\" to tell appearance preferences to get dark mode"])) ?? (1, "")
    return rc == 0 && out.trimmingCharacters(in: .whitespacesAndNewlines) == "true"
}

func thermalStateName(_ s: ProcessInfo.ThermalState) -> String {
    switch s {
    case .nominal: return "nominal"
    case .fair: return "fair"
    case .serious: return "serious"
    case .critical: return "critical"
    @unknown default: return "unknown"
    }
}

func getSystemStatus() -> [String: Any] {
    let pi = ProcessInfo.processInfo
    let display = mainDisplayBounds()
    let front = NSWorkspace.shared.frontmostApplication?.localizedName ?? "unknown"
    let runningApps = NSWorkspace.shared.runningApplications
        .filter { $0.activationPolicy == .regular }
        .compactMap { $0.localizedName }
        .sorted()
    var diskFreeGB: Double = -1
    if let attrs = try? FileManager.default.attributesOfFileSystem(forPath: "/"),
       let freeBytes = attrs[.systemFreeSize] as? Int64 {
        diskFreeGB = (Double(freeBytes) / 1_073_741_824.0 * 10.0).rounded() / 10.0
    }
    let allDisplays = listDisplays().map { d -> [String: Any] in
        [
            "index": d.index,
            "id": Int(d.id),
            "name": d.name,
            "builtin": d.builtin,
            "x": Int(d.bounds.origin.x),
            "y": Int(d.bounds.origin.y),
            "w": Int(d.bounds.width),
            "h": Int(d.bounds.height),
        ]
    }
    var displayInfo: [String: Any] = [
        "logical_w": Int(display.width),
        "logical_h": Int(display.height),
        "dark_mode": getDarkMode(),
        "displays": allDisplays,
    ]
    if let br = getDisplayBrightness() {
        displayInfo["brightness"] = br
    }
    return [
        "battery": getBatteryInfo(),
        "wifi": getWifiInfo(),
        "audio": getAudioInfo(),
        "display": displayInfo,
        "permissions": [
            "screen_capture": CGPreflightScreenCaptureAccess(),
            "accessibility": AXIsProcessTrusted(),
            "post_event": CGPreflightPostEventAccess(),
        ],
        "system": [
            "thermal_state": thermalStateName(pi.thermalState),
            "uptime_hours": (pi.systemUptime / 3600.0 * 10.0).rounded() / 10.0,
            "memory_gb": Int((Double(pi.physicalMemory) / 1_073_741_824.0).rounded()),
            "disk_free_gb": diskFreeGB,
            "frontmost_app": front,
            "default_browser": DefaultBrowser.resolve()?.name ?? NSNull(),
            "running_apps": runningApps,
        ],
    ]
}

// MARK: - CLI Argument Parsing

struct CLI {
    let args: [String]
    var positional: [String] = []
    var flags: Set<String> = []
    var options: [String: String] = [:]

    init(_ raw: [String]) {
        self.args = raw
        var i = 0
        let valueOpts: Set<String> = [
            "--app", "--display", "--max-width", "--quality", "--state", "--duration",
            "--button", "--count", "--id", "--text", "--wpm", "--dx", "--steps", "--at",
            "--max-scrolls", "--scope", "--max-chars", "--direction", "--window-id",
            "--volume", "--mute", "--brightness", "--wifi", "--dark-mode", "--clipboard", "--notify", "--media"
        ]
        while i < raw.count {
            let a = raw[i]
            if valueOpts.contains(a), i + 1 < raw.count {
                options[a] = raw[i + 1]
                i += 2
            } else if a.hasPrefix("--") {
                flags.insert(a)
                i += 1
            } else {
                positional.append(a)
                i += 1
            }
        }
    }

    func opt(_ k: String) -> String? { options[k] }
    func has(_ k: String) -> Bool { flags.contains(k) }
}

func printUsage() {
    print("""
    macos-nav — MacosNav native macOS GUI controller (Swift + Vision OCR + CoreGraphics)

      review --app <name> [--window-id N] [--max-scrolls 6] [--direction up|down] [--at x,y] [--max-chars 12000]
      run                                Read JSON workflow from stdin
      status [--app <name>]
      sys status
      sys set [--volume 0..100] [--mute true|false] [--brightness 0..100] [--wifi on|off] [--dark-mode true|false] [--clipboard <text>] [--notify <text>] [--sleep-display]
      focus [--app <name>]
      shot [path=/tmp/macos_nav_shot.jpg] [--app <name>] [--display auto|external|builtin|1|2] [--no-image] [--no-grid] [--no-ocr] [--no-ax] [--fast-ocr] [--max-width 1400] [--quality 0.78] [--state <json>] [--json]
      find <query> [--scroll] [--max-scrolls 5] [--app <name>] [--click] [--state <json>]
      move <x> <y> [--duration 0.32]
      click [<x> <y> | --id <N> | --text <query>] [--button left|right] [--count 1|2|3] [--duration 0.28] [--state <json>]
      drag <x1> <y1> <x2> <y2> [--duration 0.45]
      type <text> [--wpm 220] [--direct|--paste] [--force-keys]
      key <combo>                         (e.g. cmd+l, cmd+t, enter, esc, tab, backspace, up/down)
      scroll <dy> [--dx 0] [--steps 8] [--at x,y]
      open <url> [--same-tab]           Use the macOS default web browser
      wait <seconds>
    """)
}

// ScreenCaptureKit returns a CGImage directly. No PNG round trip, cursor or HUD.
func capture(_ win: WindowInfo?, display: DisplayInfo) async -> CGImage {
    do {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let filter: SCContentFilter
        if let win {
            guard let source = content.windows.first(where: { $0.windowID == win.wid && $0.owningApplication?.processID == win.pid }),
                  sameFrame(source.frame, win.frame) else { fail("Window moved or closed during capture") }
            filter = SCContentFilter(desktopIndependentWindow: source)
        } else {
            guard let source = content.displays.first(where: { $0.displayID == display.id })
            else { fail("Target display disconnected") }
            guard let reply = hudSend("CHECK"), isHudAlive(reply),
                  let hudPID = reply.split(separator: "|").last.flatMap({ Int32($0) })
            else { fail("HUD lost during capture") }
            let excluded = content.windows.filter { $0.owningApplication?.processID == hudPID }
            filter = SCContentFilter(display: source, excludingWindows: excluded)
        }
        let cfg = SCStreamConfiguration()
        cfg.showsCursor = false
        cfg.ignoreShadowsSingleWindow = true
        let bounds = win?.frame ?? display.bounds
        let scale = CGFloat(filter.pointPixelScale)
        cfg.width = max(1, Int((bounds.width * scale).rounded()))
        cfg.height = max(1, Int((bounds.height * scale).rounded()))
        return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
    } catch { fail("ScreenCaptureKit failed: \(error.localizedDescription). Check Screen Recording permission.") }
}

func performShot(
    outPath: String,
    appName: String?,
    displaySpec: String? = nil,
    drawGrid: Bool,
    runOcr: Bool,
    runAx: Bool,
    fastOcr: Bool,
    maxWidth: Int,
    quality: Double,
    statePath: String,
    includeImage: Bool = true,
    pinned: WindowInfo? = nil,
    pinnedDisplay: CGDirectDisplayID? = nil
) async -> ShotState {
    var win: WindowInfo? = nil
    if let pinned {
        guard let current = findAppWindow(pinned.owner, exact: true), current.wid == pinned.wid,
              current.pid == pinned.pid, sameFrame(current.frame, pinned.frame)
        else { fail("Window changed. Take a new shot.") }
        win = current
    } else if let name = appName, !name.isEmpty {
        win = findAppWindow(name)
        if win == nil {
            focusApp(name)
            win = findAppWindow(name)
        }
        guard win != nil else {
            fail("Window for '\(name)' not found on screen (app may be closed, minimized, or have no open window)")
        }
    }
    let targetDisplay: DisplayInfo
    if let win = win {
        let rect = CGRect(x: win.x, y: win.y, width: win.w, height: win.h)
        targetDisplay = displayContaining(rect: rect) ?? resolveDisplay(displaySpec)
    } else if let pinnedDisplay {
        guard let active = listDisplays().first(where: { $0.id == pinnedDisplay })
        else { fail("Display disconnected. Take a new shot.") }
        targetDisplay = active
    } else {
        targetDisplay = resolveDisplay(displaySpec)
    }
    if let pinnedDisplay, pinnedDisplay != targetDisplay.id {
        fail("Target changed displays. Take a new shot.")
    }
    hudSetDisplay(targetDisplay.id)

    let originX = win?.x ?? Double(targetDisplay.bounds.origin.x)
    let originY = win?.y ?? Double(targetDisplay.bounds.origin.y)
    let logicalW = win?.w ?? Double(targetDisplay.bounds.width)
    let logicalH = win?.h ?? Double(targetDisplay.bounds.height)

    let cgImg = (runOcr || includeImage) ? await capture(win, display: targetDisplay) : nil
    let axPid = win?.pid ?? NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
    func icons() -> ControlScan {
        guard runAx else { return ([], true, []) }
        return iconCandidates(pid: axPid, in: win?.frame ?? targetDisplay.bounds, window: win)
    }
    let ocrEls: [DetectedElement], scan: ControlScan
    if runOcr, let cgImg {
        (ocrEls, scan) = await withOCR(on: cgImg, originX: originX, originY: originY,
                                           logicalW: logicalW, logicalH: logicalH, fast: fastOcr, alongside: icons)
    } else {
        (ocrEls, scan) = ([], icons())
    }
    let axEls = uncoveredIcons(scan.items, existingOCR: ocrEls)
    var elements = mergeAndIndexElements(ocrEls, axEls)
    if win != nil && !scan.partial && !scan.items.isEmpty {
        let byLabel = Dictionary(grouping: scan.items, by: { $0.label })
        for i in elements.indices {
            let el = elements[i]
            if let matches = byLabel[el.text], matches.count == 1,
               matches[0].frame.contains(CGPoint(x: el.x, y: el.y)) {
                elements[i].axRole = matches[0].role
            }
        }
    }

    var (outW, outH) = (0, 0)
    if includeImage, let cgImg {
        (outW, outH) = renderAnnotatedImage(
            source: cgImg, originX: originX, originY: originY, logicalW: logicalW, logicalH: logicalH,
            elements: elements, drawGrid: drawGrid, drawBadges: runOcr || runAx,
            maxWidth: maxWidth, outPath: outPath, jpegQuality: quality
        )
    }

    let state = ShotState(
        timestamp: Date().timeIntervalSince1970,
        imagePath: includeImage ? outPath : "",
        originX: originX,
        originY: originY,
        logicalW: logicalW,
        logicalH: logicalH,
        pixelW: outW,
        pixelH: outH,
        displayID: targetDisplay.id,
        window: win,
        elements: elements
    )
    saveState(state, path: statePath)
    return state
}

func checkWindow(_ window: WindowInfo, at point: CGPoint) {
    guard isHudAlive(hudSend("CHECK")),
          let hit = windowAtPoint(point), hit.wid == window.wid, hit.pid == window.pid,
          sameFrame(hit.frame, window.frame),
          let active = focusedWindow(pid: window.pid), let rect = axFrame(active),
          sameFrame(rect, window.frame)
    else { fail("HUD, focus or target changed. Inspect before continuing.") }
}

func findMatches(_ elements: [DetectedElement], query: String, click: Bool) -> [DetectedElement] {
    // A partial numeric match cannot be clicked. Keep scrolling for the exact one.
    if click && query.contains(where: { $0.isNumber }) {
        return elements.filter { matchesLabel($0.text, query) }
    }
    return elements.filter { $0.text.localizedCaseInsensitiveContains(query) }
}

func uniqueMatch(_ elements: [DetectedElement], _ query: String) -> DetectedElement? {
    let key = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !key.isEmpty else { return nil }
    let exact = elements.filter { matchesLabel($0.text, key) }
    if !exact.isEmpty { return exact.count == 1 ? exact.first : nil }
    // A unique substring can still be the wrong order, amount or account.
    // Keep broad discovery in find, but require an exact numeric label for input.
    guard !key.contains(where: { $0.isNumber }) else { return nil }
    let candidates = elements.filter { $0.text.localizedCaseInsensitiveContains(key) }
    return candidates.count == 1 ? candidates.first : nil
}

func sameContent(_ previous: [DetectedElement], _ current: [DetectedElement]) -> Bool {
    guard !previous.isEmpty, previous.count == current.count else { return false }
    return zip(previous, current).allSatisfy {
        $0.text == $1.text && abs($0.x - $1.x) <= 2 && abs($0.y - $1.y) <= 2
    }
}
