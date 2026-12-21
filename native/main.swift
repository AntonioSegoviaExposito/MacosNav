import AppKit
import ApplicationServices

let rawArgs = Array(CommandLine.arguments.dropFirst())
if rawArgs.isEmpty || rawArgs.contains("-h") || rawArgs.contains("--help") {
    printUsage()
    exit(0)
}

let cmd = rawArgs[0]
let cli = CLI(Array(rawArgs.dropFirst()))
let statePath = cli.opt("--state") ?? DEFAULT_STATE_PATH
let scopePath = cli.opt("--scope")

if !["status", "wait", "sys", "run"].contains(cmd) {
    requireVisibleHUD(display: cli.opt("--display"))
}

switch cmd {
case "review":
    await review(cli)

case "run":
    guard let plan = Workflow.decode(FileHandle.standardInput.readDataToEndOfFile())
    else { fail("Invalid workflow. Check steps, shortcuts and wait limits.") }
    requireVisibleHUD()
    runWorkflow(plan, scopePath: scopePath)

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
    let appName = cli.opt("--app") ?? DefaultBrowser.alias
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
        "default_browser": DefaultBrowser.resolve()?.name ?? NSNull(),
        "window": win.map { ["wid": $0.wid, "owner": $0.owner, "title": $0.title, "x": Int($0.x), "y": Int($0.y), "w": Int($0.w), "h": Int($0.h)] } ?? NSNull(),
    ]
    if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]),
       let s = String(data: data, encoding: .utf8) {
        print(s)
    }

case "focus":
    let appName = cli.opt("--app") ?? DefaultBrowser.alias
    focusApp(appName)


case "shot":
    let outPath = cli.positional.first ?? "/tmp/macos_nav_shot.jpg"
    let maxWidth = Int(cli.opt("--max-width") ?? "1400") ?? 1400
    let quality = Double(cli.opt("--quality") ?? "0.78") ?? 0.78
    hudStatus("vision", "Capturing screen & running OCR...")
    let state = await performShot(
        outPath: outPath,
        appName: cli.opt("--app"),
        displaySpec: cli.opt("--display"),
        drawGrid: !cli.has("--no-grid"),
        runOcr: !cli.has("--no-ocr"),
        runAx: !cli.has("--no-ax"),
        fastOcr: cli.has("--fast-ocr"),
        maxWidth: maxWidth,
        quality: quality,
        statePath: statePath,
        includeImage: !cli.has("--no-image")
    )
    if let did = state.displayID { SearchScope(displayID: did, window: state.window).save(to: scopePath) }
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
        let front = NSWorkspace.shared.frontmostApplication?.localizedName ?? "unknown"
        let scope = state.window.map { "\($0.owner) [wid=\($0.wid)]" } ?? "Screen"
        let targetDesc = "\(scope) displayID=\(state.displayID ?? 0) foreground=\(front)"
        let axCount = state.elements.filter { $0.source == "ax" }.count
        let preview = state.imagePath.isEmpty ? "text" : "\(state.pixelW)x\(state.pixelH) \(kb)KB"
        print("SHOT \(preview) | \(targetDesc) logical=(\(Int(state.originX)),\(Int(state.originY)) \(Int(state.logicalW))x\(Int(state.logicalH))) | elements=\(state.elements.count) (ax_icons=\(axCount))")
        for el in state.elements {
            let tag = el.source == "ax" ? "[ax] " : ""
            print("[\(el.id)] (\(el.x),\(el.y)) \(tag)\(el.text)")
        }
    }

case "find":
    guard let query = cli.positional.first, !query.isEmpty else { fail("Provide a search string") }
    let limit = cli.has("--scroll") ? min(20, max(1, Int(cli.opt("--max-scrolls") ?? "5") ?? 5)) : 0
    let inherit = cli.opt("--app") == nil && cli.opt("--display") == nil
    let previous = inherit && FileManager.default.fileExists(atPath: statePath) ? loadState(path: statePath) : nil
    let scope = inherit && previous == nil ? SearchScope.load(from: scopePath) : nil
    let display = previous?.displayID ?? scope?.displayID
    let initial = previous?.window ?? scope?.resolveWindow()
    func observe(_ pinned: WindowInfo?, _ did: CGDirectDisplayID?) async -> ShotState {
        await performShot(outPath: "", appName: cli.opt("--app"), displaySpec: cli.opt("--display"),
                          drawGrid: false, runOcr: true, runAx: true, fastOcr: cli.has("--fast-ocr"),
                          maxWidth: 860, quality: 0.72, statePath: statePath, includeImage: false,
                          pinned: pinned, pinnedDisplay: did)
    }
    hudStatus("vision", "Finding text")
    var state: ShotState
    if inherit, let previous, limit == 0, !cli.has("--click"),
       Date().timeIntervalSince1970 - previous.timestamp < 3, !previous.elements.isEmpty {
        state = previous
    } else {
        state = await observe(initial, display)
    }
    if let did = state.displayID { SearchScope(displayID: did, window: state.window).save(to: scopePath) }
    var matches = findMatches(state.elements, query: query, click: cli.has("--click"))
    let center = CGPoint(x: state.originX + state.logicalW * 0.55, y: state.originY + state.logicalH * 0.55)
    var unchanged = 0
    var scrolls = 0
    if matches.isEmpty && limit > 0 {
        guard let target = state.window ?? windowAtPoint(center), CGPreflightPostEventAccess()
        else { fail("No visible scroll target or input permission") }
        while matches.isEmpty && scrolls < limit {
            let before = state
            scrollHuman(dy: cli.opt("--direction") == "up" ? 480 : -480, steps: 4, at: center, fast: true) {
                checkWindow(target, at: center)
            }
            scrolls += 1
            usleep(130_000)
            checkWindow(target, at: center)
            state = await observe(before.window, before.displayID)
            matches = findMatches(state.elements, query: query, click: cli.has("--click"))
            unchanged = sameContent(before.elements, state.elements) ? unchanged + 1 : 0
            if matches.isEmpty && unchanged >= 2 {
                fail("No progress after \(scrolls) scrolls. Inspect the scroll area instead of repeating.")
            }
        }
    }
    guard !matches.isEmpty else { fail("No match after \(scrolls) scrolls") }
    print("FOUND \(matches.count) after \(scrolls) scrolls")
    for m in matches.prefix(40) {
        print("[\(m.id)] (\(m.x),\(m.y)) \(m.text)")
    }
    if cli.has("--click") {
        guard let match = uniqueMatch(matches, query) else { fail("No unique safe click. Numeric labels require exact text. Inspect before choosing an ID.") }
        let point = CGPoint(x: match.x, y: match.y)
        guard let target = state.window ?? windowAtPoint(point) else { fail("No visible window at match") }
        hudStatus("action", "Clicking match")
        _ = clickObserved(at: point, element: match, window: target, display: state.displayID, duration: 0.09)
        print("CLICKED [\(match.id)]")
        observeClick(state.window)
    }
    hudStatus("thinking", "Thinking")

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
    let dur = cli.opt("--duration").flatMap(Double.init)
    var pt: CGPoint? = nil
    var desc = ""

    var target: WindowInfo?
    var selected: DetectedElement?
    if let idStr = cli.opt("--id"), let id = Int(idStr) {
        let state = loadState(path: statePath)
        guard let el = state.elements.first(where: { $0.id == id }) else {
            fail("Element id \(id) not found in \(statePath)")
        }
        selected = el
        pt = CGPoint(x: el.x, y: el.y)
        desc = "[\(el.id)] '\(el.text)'"
        target = state.window
    } else if let query = cli.opt("--text")?.lowercased() {
        let state = loadState(path: statePath)
        guard let el = uniqueMatch(state.elements, query) else {
            fail("No unique safe click. Numeric labels require exact text. Inspect macos_shot before choosing an ID.")
        }
        selected = el
        pt = CGPoint(x: el.x, y: el.y)
        desc = "[\(el.id)] '\(el.text)'"
        target = state.window
    } else if cli.positional.count >= 2,
              let x = Double(cli.positional[0]),
              let y = Double(cli.positional[1]) {
        target = SearchScope.load(from: scopePath)?.resolveWindow()
        pt = CGPoint(x: x, y: y)
        desc = "(\(Int(x)),\(Int(y)))"
    } else {
        fail("Usage: click <x> <y> | click --id <N> | click --text <query>")
    }

    if let pt {
        let display = SearchScope.load(from: scopePath)?.displayID
        if let display, !CGDisplayBounds(display).contains(pt) { fail("Click outside last display. Take a new shot.") }
        if let target {
            guard target.frame.contains(pt) else { fail("Click outside last window. Take a new shot.") }
            focusApp(pid: target.pid)
        }
        hudStatus("action", "Clicking \(desc)")
        let p = clickObserved(at: pt, element: selected, window: target, display: display,
                              button: btn, count: cnt, duration: dur)
        print("CLICKED \(desc) at (\(Int(p.x)),\(Int(p.y)))")
        observeClick(target)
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
    hudStatus("typing", "Typing \(text.count) characters")
    let check = keyboardGuard(scope: SearchScope.load(from: scopePath))
    typeHuman(text, wpm: wpm, usePaste: direct, forceKeys: forceKeys, check: check)
    hudStatus("thinking", "Thinking")

case "key":
    guard let combo = cli.positional.first else { fail("Usage: key <combo>") }
    hudStatus("action", "Pressing \(combo)")
    let check = keyboardGuard(scope: SearchScope.load(from: scopePath))
    guard check() else { fail("Keyboard focus changed or HUD stopped. Inspect before continuing.") }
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
    let scope = SearchScope.load(from: scopePath)
    let target = scope?.resolveWindow()
    if let scope {
        let bounds = CGDisplayBounds(scope.displayID)
        let pane = bounds.intersection(target?.frame ?? bounds)
        guard !pane.isEmpty, !pane.isNull else { fail("Scroll target moved. Take a new shot.") }
        if atPt == nil {
            let cursor = cursorPos()
            atPt = pane.contains(cursor) ? cursor : CGPoint(x: pane.midX, y: pane.midY)
        }
        guard let point = atPt, pane.contains(point) else { fail("Scroll outside last target.") }
        if let target { checkWindow(target, at: point) }
    }
    scrollHuman(dy: dy, dx: dx, steps: steps, at: atPt) {
        if let target { checkWindow(target, at: cursorPos()) }
    }
    hudStatus("thinking", "Thinking")

case "open", "open-url":
    await openBrowser(cli, scopePath: scopePath)

case "wait":
    guard let secStr = cli.positional.first, let sec = Double(secStr) else { fail("Usage: wait <seconds>") }
    usleep(UInt32(max(0, sec) * 1_000_000))

default:
    fail("Unknown command: \(cmd)")
}
