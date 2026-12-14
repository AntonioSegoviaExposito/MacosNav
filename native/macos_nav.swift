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

func requireVisibleHUD() {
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
    _ = try? runProc(hudPath, ["start", "--bg"])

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
    let window: WindowInfo?
    let elements: [DetectedElement]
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

func findAppWindow(_ appName: String) -> WindowInfo? {
    guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
        return nil
    }
    let needle = appName.lowercased()
    var best: WindowInfo? = nil
    var bestArea: Double = 0

    for item in list {
        guard let owner = item[kCGWindowOwnerName as String] as? String,
              owner.lowercased().contains(needle),
              let layer = item[kCGWindowLayer as String] as? Int, layer == 0,
              let wid = item[kCGWindowNumber as String] as? UInt32,
              let boundsDict = item[kCGWindowBounds as String] as? NSDictionary,
              let rect = CGRect(dictionaryRepresentation: boundsDict)
        else { continue }

        let w = Double(rect.width)
        let h = Double(rect.height)
        if w < 120 || h < 120 { continue }
        let area = w * h
        if area > bestArea {
            bestArea = area
            let title = (item[kCGWindowName as String] as? String) ?? ""
            let pid = (item[kCGWindowOwnerPID as String] as? Int32) ?? 0
            best = WindowInfo(
                wid: wid,
                pid: pid,
                owner: owner,
                title: title,
                x: Double(rect.origin.x),
                y: Double(rect.origin.y),
                w: w,
                h: h
            )
        }
    }
    return best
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
    let lower = appName.lowercased()
    if let running = NSWorkspace.shared.runningApplications.first(where: {
        ($0.localizedName?.lowercased() == lower) || ($0.localizedName?.lowercased().contains(lower) == true)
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

func clickHuman(at pt: CGPoint, button: String = "left", count: Int = 1, duration: Double = 0.28) {
    moveHuman(to: pt, duration: duration)
    usleep(UInt32(Double.random(in: 0.035...0.08) * 1_000_000))

    let (downType, upType, cgBtn): (CGEventType, CGEventType, CGMouseButton) =
        button == "right" ? (.rightMouseDown, .rightMouseUp, .right) : (.leftMouseDown, .leftMouseUp, .left)

    for c in 1...max(1, count) {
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

func typeHuman(_ text: String, wpm: Int = 220, usePaste: Bool = false, forceKeys: Bool = false) {
    let direct = usePaste || (!forceKeys && needsDirectUnicodePaste(text))
    if direct {
        let pb = NSPasteboard.general
        let prev = pb.string(forType: .string)
        pb.clearContents()
        pb.setString(text, forType: .string)
        usleep(45_000)
        hotkey("cmd+v")
        usleep(140_000)
        pb.clearContents()
        if let prev = prev {
            pb.setString(prev, forType: .string)
        }
        return
    }

    let baseDelay = 60.0 / Double(max(40, wpm) * 5)
    for ch in text {
        if ch == "\n" {
            hotkey("enter")
            usleep(UInt32(baseDelay * 1_000_000))
            continue
        }
        if ch == "\t" {
            hotkey("tab")
            usleep(UInt32(baseDelay * 1_000_000))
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
        usleep(UInt32(baseDelay * Double.random(in: 0.6...1.55) * 1_000_000))
    }
}

func hotkey(_ combo: String) {
    let parts = combo.split(separator: "+").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
    var flags: CGEventFlags = []
    var keyName: String? = nil
    for p in parts {
        if let f = MOD_FLAGS[p] {
            flags.insert(f)
        } else {
            keyName = p
        }
    }
    guard let k = keyName, let kc = KEYCODES[k] else {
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

func scrollHuman(dy: Int32, dx: Int32 = 0, steps: Int = 8, at pt: CGPoint? = nil) {
    if let pt = pt {
        moveHuman(to: pt, duration: 0.22)
        usleep(30_000)
    }
    let s = max(1, steps)
    let stepY = dy / Int32(s)
    let stepX = dx / Int32(s)
    for _ in 0..<s {
        if let ev = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: stepY, wheel2: stepX, wheel3: 0) {
            ev.post(tap: .cghidEventTap)
        }
        usleep(UInt32(Double.random(in: 0.02...0.045) * 1_000_000))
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
    try? handler.perform([request])
    return results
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
    var pt = CGPoint.zero
    var sz = CGSize.zero
    guard AXValueGetValue(pVal as! AXValue, .cgPoint, &pt),
          AXValueGetValue(sVal as! AXValue, .cgSize, &sz)
    else { return nil }
    return CGRect(origin: pt, size: sz)
}

func runAXIcons(
    pid: Int32,
    originX: Double,
    originY: Double,
    logicalW: Double,
    logicalH: Double,
    existingOCR: [DetectedElement]
) -> [DetectedElement] {
    guard pid > 0, AXIsProcessTrusted() else { return [] }
    let appEl = AXUIElementCreateApplication(pid)
    var winVal: AnyObject?
    let root: AXUIElement
    if AXUIElementCopyAttributeValue(appEl, kAXFocusedWindowAttribute as CFString, &winVal) == .success,
       let w = winVal {
        root = (w as! AXUIElement)
    } else if AXUIElementCopyAttributeValue(appEl, kAXMainWindowAttribute as CFString, &winVal) == .success,
              let w = winVal {
        root = (w as! AXUIElement)
    } else if AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute as CFString, &winVal) == .success,
              let wins = winVal as? [AXUIElement], let first = wins.first {
        root = first
    } else {
        return []
    }

    let interestingRoles: Set<String> = [
        "AXButton", "AXTextField", "AXSearchField", "AXComboBox", "AXCheckBox", "AXPopUpButton"
    ]
    let captureRect = CGRect(x: originX, y: originY, width: logicalW, height: logicalH)
    let ocrRects: [CGRect] = existingOCR.map {
        CGRect(x: Double($0.x) - Double($0.w) / 2.0, y: Double($0.y) - Double($0.h) / 2.0, width: Double($0.w), height: Double($0.h))
    }

    var found: [DetectedElement] = []
    var seenRects: [CGRect] = []
    var queue: [(AXUIElement, Int)] = [(root, 0)]
    var idx = 0
    let deadline = Date().timeIntervalSince1970 + 0.22
    let maxNodes = 500
    let maxDepth = 10

    while idx < queue.count && idx < maxNodes && Date().timeIntervalSince1970 < deadline {
        let (node, depth) = queue[idx]
        idx += 1

        if let role = axString(node, kAXRoleAttribute), interestingRoles.contains(role),
           let frame = axFrame(node),
           frame.width >= 14, frame.height >= 14, frame.width <= 700, frame.height <= 120,
           captureRect.contains(CGPoint(x: frame.midX, y: frame.midY)) {
            let label = axString(node, kAXDescriptionAttribute)
                ?? axString(node, kAXTitleAttribute)
                ?? axString(node, kAXHelpAttribute)
            if let label = label, !label.isEmpty {
                let overlapsOCR = ocrRects.contains { $0.intersects(frame.insetBy(dx: 2, dy: 2)) }
                let overlapsSeen = seenRects.contains { $0.intersects(frame.insetBy(dx: 4, dy: 4)) }
                if !overlapsOCR && !overlapsSeen {
                    seenRects.append(frame)
                    found.append(DetectedElement(
                        id: 0,
                        text: label,
                        source: "ax",
                        x: Int(frame.midX.rounded()),
                        y: Int(frame.midY.rounded()),
                        w: Int(frame.width.rounded()),
                        h: Int(frame.height.rounded()),
                        confidence: 1.0
                    ))
                }
            }
        }

        if depth < maxDepth {
            var childrenVal: AnyObject?
            if AXUIElementCopyAttributeValue(node, kAXChildrenAttribute as CFString, &childrenVal) == .success,
               let children = childrenVal as? [AXUIElement] {
                for ch in children.prefix(40) {
                    queue.append((ch, depth + 1))
                }
            }
        }
    }
    return found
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
    enc.outputFormatting = [.prettyPrinted]
    if let data = try? enc.encode(state) {
        try? data.write(to: URL(fileURLWithPath: path))
    }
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
            "--max-scrolls",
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

      status [--app <name>]
      sys status
      sys set [--volume 0..100] [--mute true|false] [--brightness 0..100] [--wifi on|off] [--dark-mode true|false] [--clipboard <text>] [--notify <text>] [--sleep-display]
      focus [--app <name>]
      shot [path=/tmp/macos_nav_shot.jpg] [--app <name>] [--display auto|external|builtin|1|2] [--no-grid] [--no-ocr] [--no-ax] [--fast-ocr] [--max-width 1400] [--quality 0.78] [--state <json>] [--json]
      find <query> [--scroll] [--max-scrolls 5] [--app <name>] [--click] [--state <json>]
      move <x> <y> [--duration 0.32]
      click [<x> <y> | --id <N> | --text <query>] [--button left|right] [--count 1|2|3] [--duration 0.28] [--state <json>]
      drag <x1> <y1> <x2> <y2> [--duration 0.45]
      type <text> [--wpm 220] [--direct|--paste] [--force-keys]
      key <combo>                         (e.g. cmd+l, cmd+t, enter, esc, tab, backspace, up/down)
      scroll <dy> [--dx 0] [--steps 8] [--at x,y]
      open <url> [--app Zen] [--same-tab] [--direct|--paste]
      wait <seconds>
    """)
}

// MARK: - Main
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
    statePath: String
) -> ShotState {
    var win: WindowInfo? = nil
    if let name = appName, !name.isEmpty {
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
    } else {
        targetDisplay = resolveDisplay(displaySpec)
    }
    hudSetDisplay(targetDisplay.id)

    let originX = win?.x ?? Double(targetDisplay.bounds.origin.x)
    let originY = win?.y ?? Double(targetDisplay.bounds.origin.y)
    let logicalW = win?.w ?? Double(targetDisplay.bounds.width)
    let logicalH = win?.h ?? Double(targetDisplay.bounds.height)

    let rawTmp = "/tmp/macos_nav_raw_\(ProcessInfo.processInfo.processIdentifier).png"
    defer { try? FileManager.default.removeItem(atPath: rawTmp) }

    var scArgs = ["-x"]
    if let win = win {
        scArgs += ["-o", "-l", "\(win.wid)"]
    } else {
        scArgs += ["-D", "\(targetDisplay.index)"]
    }
    scArgs.append(rawTmp)
    let (rc, scOut) = (try? runProc("/usr/sbin/screencapture", scArgs)) ?? (1, "failed to launch screencapture")
    if rc != 0 { fail("screencapture failed: \(scOut)") }

    guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: rawTmp) as CFURL, nil),
          let cgImg = CGImageSourceCreateImageAtIndex(src, 0, nil)
    else {
        fail("Failed to load captured PNG")
    }

    let ocrEls = runOcr ? runOCR(on: cgImg, originX: originX, originY: originY, logicalW: logicalW, logicalH: logicalH, fast: fastOcr) : []
    let axPid = win?.pid ?? NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
    let axEls = runAx ? runAXIcons(pid: axPid, originX: originX, originY: originY, logicalW: logicalW, logicalH: logicalH, existingOCR: ocrEls) : []
    let elements = mergeAndIndexElements(ocrEls, axEls)

    let (outW, outH) = renderAnnotatedImage(
        source: cgImg,
        originX: originX,
        originY: originY,
        logicalW: logicalW,
        logicalH: logicalH,
        elements: elements,
        drawGrid: drawGrid,
        drawBadges: runOcr || runAx,
        maxWidth: maxWidth,
        outPath: outPath,
        jpegQuality: quality
    )

    let state = ShotState(
        timestamp: Date().timeIntervalSince1970,
        imagePath: outPath,
        originX: originX,
        originY: originY,
        logicalW: logicalW,
        logicalH: logicalH,
        pixelW: outW,
        pixelH: outH,
        window: win,
        elements: elements
    )
    saveState(state, path: statePath)
    return state
}

let rawArgs = Array(CommandLine.arguments.dropFirst())
if rawArgs.isEmpty || rawArgs.contains("-h") || rawArgs.contains("--help") {
    printUsage()
    exit(0)
}

let cmd = rawArgs[0]
let cli = CLI(Array(rawArgs.dropFirst()))
let statePath = cli.opt("--state") ?? DEFAULT_STATE_PATH

if cmd != "status" && cmd != "wait" && cmd != "sys" {
    requireVisibleHUD()
}

switch cmd {
case "sys":
    let sub = cli.positional.first ?? "status"
    if sub == "status" {
        let payload = getSystemStatus()
        if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]),
           let s = String(data: data, encoding: .utf8) {
            print(s)
        }
    } else if sub == "set" {
        var applied: [String] = []
        if let volStr = cli.opt("--volume"), let vol = Int(volStr) {
            let clamped = max(0, min(100, vol))
            let (rc, out) = (try? runProc("/usr/bin/osascript", ["-e", "set volume output volume \(clamped)"])) ?? (1, "failed")
            if rc != 0 { fail("volume failed: \(out)") }
            applied.append("volume=\(clamped)")
        }
        if let muteStr = cli.opt("--mute")?.lowercased() {
            let muted = (muteStr == "true" || muteStr == "1" || muteStr == "on")
            let (rc, out) = (try? runProc("/usr/bin/osascript", ["-e", "set volume output muted \(muted ? "true" : "false")"])) ?? (1, "failed")
            if rc != 0 { fail("mute failed: \(out)") }
            applied.append("muted=\(muted)")
        }
        if let brStr = cli.opt("--brightness"), let br = Int(brStr) {
            let clamped = max(0, min(100, br))
            if !setDisplayBrightness(clamped) { fail("brightness failed (external display or unsupported)") }
            applied.append("brightness=\(clamped)")
        }
        if let wifiStr = cli.opt("--wifi")?.lowercased(), wifiStr == "on" || wifiStr == "off" {
            let iface = wifiInterface()
            let (rc, out) = (try? runProc("/usr/sbin/networksetup", ["-setairportpower", iface, wifiStr])) ?? (1, "failed")
            if rc != 0 { fail("wifi failed: \(out)") }
            applied.append("wifi(\(iface))=\(wifiStr)")
        }
        if let dmStr = cli.opt("--dark-mode")?.lowercased() {
            let dark = (dmStr == "true" || dmStr == "1" || dmStr == "on")
            let (rc, out) = (try? runProc("/usr/bin/osascript", ["-e", "tell application \"System Events\" to tell appearance preferences to set dark mode to \(dark ? "true" : "false")"])) ?? (1, "failed")
            if rc != 0 { fail("dark_mode failed: \(out)") }
            applied.append("dark_mode=\(dark)")
        }
        if let clip = cli.opt("--clipboard") {
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setString(clip, forType: .string)
            applied.append("clipboard=(\(clip.count) chars)")
        }
        if let note = cli.opt("--notify") {
            let safe = note.replacingOccurrences(of: "\"", with: "\\\"")
            _ = try? runProc("/usr/bin/osascript", ["-e", "display notification \"\(safe)\" with title \"MacosNav\""])
            applied.append("notified")
        }
        if let media = cli.opt("--media") {
            if !sendMediaKey(media) { fail("Unknown media action: \(media) (use play_pause|next|previous)") }
            applied.append("media=\(media)")
        }
        if cli.has("--sleep-display") {
            _ = try? runProc("/usr/bin/pmset", ["displaysleepnow"])
            applied.append("sleep_display")
        }
        if applied.isEmpty { fail("No settings provided to 'sys set'") }
        print("APPLIED: " + applied.joined(separator: ", "))
    } else {
        fail("Usage: sys status | sys set [--volume N] [--mute true|false] [--brightness N] [--wifi on|off] [--dark-mode true|false] [--clipboard text] [--notify text] [--sleep-display]")
    }

case "status":
    let appName = cli.opt("--app") ?? "Zen"
    let display = mainDisplayBounds()
    let cur = cursorPos()
    let win = findAppWindow(appName)
    let front = NSWorkspace.shared.frontmostApplication?.localizedName ?? "unknown"
    let payload: [String: Any] = [
        "screen_capture": CGPreflightScreenCaptureAccess(),
        "post_event": CGPreflightPostEventAccess(),
        "accessibility": AXIsProcessTrusted(),
        "display_logical": ["w": Int(display.width), "h": Int(display.height)],
        "cursor": ["x": Int(cur.x.rounded()), "y": Int(cur.y.rounded())],
        "frontmost_app": front,
        "window": win.map { ["wid": $0.wid, "owner": $0.owner, "title": $0.title, "x": Int($0.x), "y": Int($0.y), "w": Int($0.w), "h": Int($0.h)] } ?? NSNull(),
    ]
    if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]),
       let s = String(data: data, encoding: .utf8) {
        print(s)
    }

case "focus":
    let appName = cli.opt("--app") ?? "Zen"
    focusApp(appName)


case "shot":
    let outPath = cli.positional.first ?? "/tmp/macos_nav_shot.jpg"
    let maxWidth = Int(cli.opt("--max-width") ?? "1400") ?? 1400
    let quality = Double(cli.opt("--quality") ?? "0.78") ?? 0.78
    hudStatus("vision", "Capturing screen & running OCR...")
    let state = performShot(
        outPath: outPath,
        appName: cli.opt("--app"),
        displaySpec: cli.opt("--display"),
        drawGrid: !cli.has("--no-grid"),
        runOcr: !cli.has("--no-ocr"),
        runAx: !cli.has("--no-ax"),
        fastOcr: cli.has("--fast-ocr"),
        maxWidth: maxWidth,
        quality: quality,
        statePath: statePath
    )
    hudStatus("thinking", "Thinking")
    if cli.has("--json") {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted]
        if let data = try? enc.encode(state), let s = String(data: data, encoding: .utf8) {
            print(s)
        }
    } else {
        let bytes = (try? FileManager.default.attributesOfItem(atPath: outPath)[.size] as? Int) ?? 0
        let kb = bytes / 1024
        let targetDesc = state.window.map { "\($0.owner) [wid=\($0.wid)]" } ?? "Screen"
        let axCount = state.elements.filter { $0.source == "ax" }.count
        print("SHOT \(outPath) (\(state.pixelW)x\(state.pixelH), \(kb)KB) | \(targetDesc) logical=(\(Int(state.originX)),\(Int(state.originY)) \(Int(state.logicalW))x\(Int(state.logicalH))) | elements=\(state.elements.count) (ax_icons=\(axCount))")
        for el in state.elements {
            let tag = el.source == "ax" ? "[ax] " : ""
            print("[\(el.id)] (\(el.x),\(el.y)) \(tag)\(el.text)")
        }
    }

case "find":
    guard let q = cli.positional.first?.lowercased(), !q.isEmpty else {
        fail("Usage: find <query> [--scroll] [--max-scrolls 5] [--app <name>] [--click]")
    }
    let doScroll = cli.has("--scroll")
    let maxScrolls = Int(cli.opt("--max-scrolls") ?? "5") ?? 5
    let appName = cli.opt("--app")
    var state: ShotState
    if FileManager.default.fileExists(atPath: statePath) {
        state = loadState(path: statePath)
    } else {
        state = performShot(outPath: "/tmp/macos_nav_shot.jpg", appName: appName, drawGrid: true, runOcr: true, runAx: true, fastOcr: false, maxWidth: 1400, quality: 0.78, statePath: statePath)
    }

    var matches = state.elements.filter { $0.text.lowercased().contains(q) }
    if matches.isEmpty && doScroll {
        let scrollCenter = CGPoint(x: state.originX + state.logicalW * 0.55, y: state.originY + state.logicalH * 0.55)
        for step in 1...max(1, maxScrolls) {
            scrollHuman(dy: -480, dx: 0, steps: 8, at: scrollCenter)
            usleep(500_000)
            state = performShot(
                outPath: state.imagePath,
                appName: appName ?? state.window?.owner,
                drawGrid: true,
                runOcr: true,
                runAx: true,
                fastOcr: false,
                maxWidth: 1400,
                quality: 0.78,
                statePath: statePath
            )
            matches = state.elements.filter { $0.text.lowercased().contains(q) }
            if !matches.isEmpty {
                print("FOUND after \(step) scroll(s)")
                break
            }
        }
    }

    if matches.isEmpty {
        fail("No elements matching '\(q)'")
    }
    for m in matches {
        let tag = m.source == "ax" ? "[ax] " : ""
        print("[\(m.id)] (\(m.x),\(m.y)) \(tag)\(m.text)")
    }
    if cli.has("--click"), let first = matches.first {
        hudStatus("action", "Clicking '\(first.text)'")
        clickHuman(at: CGPoint(x: first.x, y: first.y))
        print("CLICKED [\(first.id)] (\(first.x),\(first.y)) \(first.text)")
    }
case "move":
    guard cli.positional.count >= 2,
          let x = Double(cli.positional[0]),
          let y = Double(cli.positional[1])
    else { fail("Usage: move <x> <y> [--duration 0.32]") }
    let dur = Double(cli.opt("--duration") ?? "0.32") ?? 0.32
    hudStatus("action", "Moving cursor to (\(Int(x)),\(Int(y)))")
    moveHuman(to: CGPoint(x: x, y: y), duration: dur)

case "click":
    let btn = cli.opt("--button") ?? "left"
    let cnt = Int(cli.opt("--count") ?? "1") ?? 1
    let dur = Double(cli.opt("--duration") ?? "0.28") ?? 0.28
    var pt: CGPoint? = nil
    var desc = ""

    var targetPid: Int32 = 0
    if let idStr = cli.opt("--id"), let id = Int(idStr) {
        let state = loadState(path: statePath)
        guard let el = state.elements.first(where: { $0.id == id }) else {
            fail("Element id \(id) not found in \(statePath)")
        }
        pt = CGPoint(x: el.x, y: el.y)
        desc = "[\(el.id)] '\(el.text)'"
        targetPid = state.window?.pid ?? 0
    } else if let query = cli.opt("--text")?.lowercased() {
        let state = loadState(path: statePath)
        guard let el = state.elements.first(where: { $0.text.lowercased().contains(query) }) else {
            fail("No element matching '\(query)' in \(statePath)")
        }
        pt = CGPoint(x: el.x, y: el.y)
        desc = "[\(el.id)] '\(el.text)'"
        targetPid = state.window?.pid ?? 0
    } else if cli.positional.count >= 2,
              let x = Double(cli.positional[0]),
              let y = Double(cli.positional[1]) {
        pt = CGPoint(x: x, y: y)
        desc = "(\(Int(x)),\(Int(y)))"
    } else {
        fail("Usage: click <x> <y> | click --id <N> | click --text <query>")
    }

    if let p = pt {
        if targetPid > 0 { focusApp(pid: targetPid) }
        hudStatus("action", "Clicking \(desc)")
        clickHuman(at: p, button: btn, count: cnt, duration: dur)
        print("CLICKED \(desc) at (\(Int(p.x)),\(Int(p.y)))")
        hudStatus("thinking", "Thinking")
    }

case "drag":
    guard cli.positional.count >= 4,
          let x1 = Double(cli.positional[0]),
          let y1 = Double(cli.positional[1]),
          let x2 = Double(cli.positional[2]),
          let y2 = Double(cli.positional[3])
    else { fail("Usage: drag <x1> <y1> <x2> <y2> [--duration 0.45]") }
    let dur = Double(cli.opt("--duration") ?? "0.45") ?? 0.45
    hudStatus("action", "Dragging (\(Int(x1)),\(Int(y1))) → (\(Int(x2)),\(Int(y2)))")
    dragHuman(from: CGPoint(x: x1, y: y1), to: CGPoint(x: x2, y: y2), duration: dur)

case "type":
    guard let text = cli.positional.first else { fail("Usage: type <text> [--wpm 220] [--direct|--paste] [--force-keys]") }
    let wpm = Int(cli.opt("--wpm") ?? "220") ?? 220
    let direct = cli.has("--direct") || cli.has("--paste")
    let forceKeys = cli.has("--force-keys")
    let preview = text.count > 36 ? String(text.prefix(36)) + "…" : text
    hudStatus("typing", "Typing \"\(preview)\"")
    typeHuman(text, wpm: wpm, usePaste: direct, forceKeys: forceKeys)
    hudStatus("thinking", "Thinking")

case "key":
    guard let combo = cli.positional.first else { fail("Usage: key <combo>") }
    hudStatus("action", "Pressing \(combo)")
    hotkey(combo)
    hudStatus("thinking", "Thinking")

case "scroll":
    guard let dyStr = cli.positional.first, let dy = Int32(dyStr) else {
        fail("Usage: scroll <dy> [--dx 0] [--steps 8] [--at x,y]")
    }
    let dx = Int32(cli.opt("--dx") ?? "0") ?? 0
    let steps = Int(cli.opt("--steps") ?? "8") ?? 8
    var atPt: CGPoint? = nil
    if let atStr = cli.opt("--at") {
        let parts = atStr.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        if parts.count == 2 { atPt = CGPoint(x: parts[0], y: parts[1]) }
    }
    hudStatus("action", dy < 0 ? "Scrolling down..." : "Scrolling up...")
    scrollHuman(dy: dy, dx: dx, steps: steps, at: atPt)
    hudStatus("thinking", "Thinking")

case "open":
    guard let url = cli.positional.first else { fail("Usage: open <url> [--app Zen] [--same-tab] [--direct|--paste]") }
    let appName = cli.opt("--app") ?? "Zen"
    let targetDisplay = resolveDisplay(cli.opt("--display"))
    hudSetDisplay(targetDisplay.id)
    hudStatus("action", "Opening \(url)")
    focusApp(appName)
    if let win = findAppWindow(appName) {
        moveWindowToDisplay(pid: win.pid, target: targetDisplay)
        if cli.has("--same-tab") {
            hotkey("cmd+l")
            usleep(300_000)
        } else {
            hotkey("cmd+t")
            usleep(600_000)
        }
    } else {
        hotkey("cmd+n")
        usleep(750_000)
        if let win = findAppWindow(appName) {
            moveWindowToDisplay(pid: win.pid, target: targetDisplay)
        }
        hotkey("cmd+l")
        usleep(250_000)
    }
    typeHuman(url, wpm: 240, usePaste: cli.has("--direct") || cli.has("--paste"))
    usleep(150_000)
    hotkey("enter")
    hudStatus("thinking", "Thinking")

case "wait":
    guard let secStr = cli.positional.first, let sec = Double(secStr) else { fail("Usage: wait <seconds>") }
    usleep(UInt32(max(0, sec) * 1_000_000))

default:
    fail("Unknown command: \(cmd)")
}
