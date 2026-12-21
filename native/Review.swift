import AppKit
import ApplicationServices

// Keep the rows of a table together. Dedupe across adjacent views only, so a
// repeated value in another row or a later section is still part of the report.
struct ReviewRow: Equatable {
    let text: String
    let x: Int
    let y: Int

    static func rows(_ elements: [DetectedElement]) -> [ReviewRow] {
        var lines = [[DetectedElement]]()
        for item in elements.sorted(by: { $0.y < $1.y }) {
            if let first = lines.last?.first, item.y - first.y <= min(6, max(2, first.h / 3)) {
                lines[lines.count - 1].append(item)
            } else {
                lines.append([item])
            }
        }
        return lines.map { line in
            let sorted = line.sorted { $0.x < $1.x }
            let text = sorted.map { $0.text }.joined(separator: " | ")
            return ReviewRow(text: text, x: sorted[0].x, y: sorted[0].y)
        }
    }

    func aligns(with other: ReviewRow) -> Bool {
        text == other.text && abs(x - other.x) <= 5
    }
}

struct ReviewReport {
    let up: Bool
    let maxCharacters: Int
    private(set) var views = 0
    private(set) var unchanged = 0
    private(set) var truncated = false
    private(set) var navigationPartial = false
    private(set) var navigation = [String]()
    private(set) var body = ""
    private var previous = [ReviewRow]()
    private var seenControls = Set<String>()

    init(up: Bool, maxCharacters: Int) {
        self.up = up
        self.maxCharacters = maxCharacters
    }

    mutating func add(_ rows: [ReviewRow], controls: [String], partial: Bool) {
        views += 1
        navigationPartial = navigationPartial || partial
        for label in controls where seenControls.insert(label).inserted {
            if navigation.count < 40 {
                navigation.append("[v\(views)] " + String(label.prefix(100)))
            } else { navigationPartial = true }
        }
        let same = !rows.isEmpty && previous.count == rows.count && zip(previous, rows).allSatisfy {
            $0.aligns(with: $1) && abs($0.y - $1.y) <= 3
        }
        unchanged = same ? unchanged + 1 : 0
        defer { previous = rows }
        if same { return }

        // Suppress stationary headers and a contiguous overlap between pages.
        // A single matching row is insufficient evidence of a moving overlap.
        let stationary: (ReviewRow, ReviewRow) -> Bool = { a, b in
            a.aligns(with: b) && abs(a.y - b.y) <= 3
        }
        let old = previous.filter { a in !rows.contains { stationary(a, $0) } }
        var fresh = rows.filter { b in !previous.contains { stationary($0, b) } }
        for count in stride(from: min(old.count, fresh.count), through: 2, by: -1) {
            let a = up ? old.prefix(count) : old.suffix(count)
            let b = up ? fresh.suffix(count) : fresh.prefix(count)
            let shift = b.first!.y - a.first!.y
            if (up ? shift > 3 : shift < -3) && zip(a, b).allSatisfy({
                $0.aligns(with: $1) && abs($1.y - $0.y - shift) <= 4
            }) {
                if up { fresh.removeLast(count) } else { fresh.removeFirst(count) }
                break
            }
        }
        guard !fresh.isEmpty else { return }
        let section = "\n[v\(views)]\n" + fresh.map { $0.text }.joined(separator: "\n")
        let space = max(0, maxCharacters - body.count)
        if section.count > space { truncated = true }
        body += String(section.prefix(space))
    }

    func render(reason: String) -> String {
        var summary = "Coverage: \(views) view(s), \(up ? "up" : "down") from starting position. Stop: \(reason)."
        if truncated { summary += " Text clipped in last view. Increase max_chars if the first view alone was clipped." }
        if reason == "scroll limit" || reason == "time limit" || truncated {
            summary += " PARTIAL. Continue macos_review from the current view."
        } else if reason == "unchanged" {
            summary += " End unconfirmed. Check the scroll pane or choose x,y."
        }
        summary += "\nNavigation candidates (none opened here\(navigationPartial ? ", partial list" : "")):"
        summary += navigation.isEmpty ? " none detected" : "\n" + navigation.joined(separator: "\n")
        summary += "\nInspect relevant unopened sections separately. OCR data, grouped by view:"
        return summary + (body.isEmpty ? " no readable text" : body)
    }
}

// Scroll events are expressed in pixels but apps can scale them. Calibrate
// against two or more moving rows in the same pane before increasing the step.
struct ReviewStride {
    private var previous: [ReviewRow] = []
    private var lastPane: CGRect?
    private var lastStep: Double = 0

    mutating func next(pane: CGRect?, rows: [ReviewRow], fallback: Double, up: Bool) -> Int32 {
        guard let pane, pane.height >= 2 else {
            self = ReviewStride()
            return Int32(fallback)
        }
        let current = rows.filter { pane.contains(CGPoint(x: $0.x, y: $0.y)) }
        // Sparse panes may have large fixed headers. Start conservatively
        // until a pair of overlapping rows shows how much actually moved.
        let fraction = min(0.50, max(0.30, Double(current.count) / 24))
        var step = min(fallback, pane.height * fraction)
        if pane == lastPane, lastStep > 0 {
            let old = Dictionary(grouping: previous, by: { $0.text })
            let new = Dictionary(grouping: current, by: { $0.text })
            let shifts = current.compactMap { row -> Int? in
                guard let matches = old[row.text], matches.count == 1, new[row.text]?.count == 1,
                      abs(matches[0].x - row.x) <= 5 else { return nil }
                let shift = (row.y - matches[0].y) * (up ? 1 : -1)
                return shift > 3 ? shift : nil
            }
            if let high = shifts.max(), let low = shifts.min(), shifts.count >= 2, high - low <= 4 {
                // Exclude sticky headers and footers. Leave two visible rows
                // at the trailing edge so the next view can confirm overlap.
                let moving = current.filter { row in
                    old[row.text]?.contains { abs($0.y - row.y) <= 3 } != true
                }
                if moving.count >= 4 {
                    let span = moving[moving.count - 1].y - moving[0].y
                    let reserve = up ? moving[1].y - moving[0].y :
                        moving[moving.count - 1].y - moving[moving.count - 2].y
                    let desired = min(pane.height * 0.80, Double(span - reserve))
                    step = min(600, step * 2, desired * lastStep / Double(high))
                }
            } else if shifts.count < 2 {
                step *= 0.9
            }
        }
        previous = current
        lastPane = pane
        lastStep = max(1, step.rounded(.down))
        return Int32(lastStep)
    }
}

// Only use a scrollbar on an ancestor of the intended scroll point. A sidebar
// or an unrelated document may have its own independent scroll position.
func scrollInfo(at point: CGPoint, window: AXUIElement) -> (position: Double, pane: CGRect?)? {
    var hit: AXUIElement?
    guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &hit) == .success,
          let node = hit, let owner = axChild(node, kAXWindowAttribute), CFEqual(owner, window)
    else { return nil }
    var current: AXUIElement? = node
    for _ in 0..<18 {
        guard let item = current, !CFEqual(item, window) else { break }
        AXUIElementSetMessagingTimeout(item, 0.06)
        if let bar = axChild(item, kAXVerticalScrollBarAttribute) {
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(bar, kAXValueAttribute as CFString, &value) == .success,
                  let position = value as? Double, (0...1).contains(position) else { return nil }
            return (position, axFrame(item))
        }
        current = axChild(item, kAXParentAttribute)
    }
    return nil
}

func review(_ cli: CLI) async {
    guard AXIsProcessTrusted(), CGPreflightScreenCaptureAccess() else {
        fail("Review requires Accessibility and Screen Recording permissions.")
    }
    let up = cli.opt("--direction") == "up"
    let limit = min(15, max(0, Int(cli.opt("--max-scrolls") ?? "6") ?? 6))
    guard let app = cli.opt("--app"), let win = findAppWindow(app, exact: true),
          cli.opt("--window-id").map({ UInt32($0) == win.wid }) ?? true,
          let root = focusedWindow(pid: win.pid), let frame = axFrame(root), sameFrame(frame, win.frame),
          let display = displayContaining(rect: frame)
    else { fail("Review needs the exact focused app and window. Inspect the foreground app.") }
    var point = CGPoint(x: frame.minX + frame.width * 0.60, y: frame.minY + frame.height * 0.55)
    if let raw = cli.opt("--at") {
        let parts = raw.split(separator: ",").compactMap { Double($0) }
        guard parts.count == 2 else { fail("Set both x and y for the scroll area.") }
        point = CGPoint(x: parts[0], y: parts[1])
    }
    guard frame.contains(point), display.bounds.contains(point) else { fail("Scroll point outside target.") }
    if limit > 0 && !CGPreflightPostEventAccess() { fail("Review scrolling requires input permission.") }
    SearchScope(displayID: display.id, window: win).save(to: cli.opt("--scope"))
    hudSetDisplay(display.id)
    hudStatus("vision", "Reviewing \(win.owner)")
    let maxChars = min(32000, max(2000, Int(cli.opt("--max-chars") ?? "12000") ?? 12000))
    var report = ReviewReport(up: up, maxCharacters: maxChars)
    let deadline = ProcessInfo.processInfo.systemUptime + 30
    var stride = ReviewStride()
    var dy: Int32 = 0
    var reason = "scroll limit"
    var initialPosition: Double?
    func check() {
        checkWindow(win, at: point)
        guard let current = focusedWindow(pid: win.pid), CFEqual(current, root) else { fail("Review window changed.") }
    }
    for step in 0...limit {
        check()
        if step > 0 {
            scrollHuman(dy: dy, steps: 4, at: point, fast: true, check: check)
            usleep(report.unchanged == 0 ? 180_000 : 400_000)
            check()
        }
        var text = [DetectedElement]()
        var scan: ControlScan = ([], true, [])
        for attempt in 0...1 {
            if attempt > 0 {
                try? await Task.sleep(nanoseconds: 350_000_000)
                check()
            }
            let image = await capture(win, display: display)
            (text, scan) = await withOCR(on: image, originX: win.x, originY: win.y,
                                         logicalW: win.w, logicalH: win.h, fast: cli.has("--fast-ocr")) {
                scanControls(root, in: frame, budget: 0.32)
            }
            if !text.isEmpty { break }
        }
        let controls = scan.items.filter { buttonRoles.contains($0.role) && $0.enabled }.map {
            "\($0.role.dropFirst(2)) " + $0.label.replacingOccurrences(of: "\n", with: " ")
        }
        check()
        let rows = ReviewRow.rows(text)
        report.add(rows, controls: controls, partial: scan.partial)
        if report.truncated { reason = "text limit"; break }
        if text.isEmpty { reason = "empty OCR, inspect with macos_shot"; break }
        let info = scrollInfo(at: point, window: root)
        let position = info?.position
        let pane = info?.pane?.intersection(frame).intersection(display.bounds)
        dy = stride.next(pane: pane, rows: rows, fallback: min(600, frame.height * 0.50),
                         up: up) * (up ? 1 : -1)
        if step == 0 { initialPosition = position }
        if let position, up ? position == 0 : position == 1 {
            reason = "scrollbar at \(up ? "top" : "bottom")"
            break
        }
        if report.unchanged >= 2 { reason = "unchanged"; break }
        if ProcessInfo.processInfo.systemUptime >= deadline { reason = "time limit"; break }
    }
    hudStatus("thinking", "Thinking")
    print("REVIEW \(win.owner) wid=\(win.wid) display=\(display.index) scroll=(\(Int(point.x)),\(Int(point.y)))")
    if let initialPosition {
        print("Starting scrollbar position: \(Int((initialPosition * 100).rounded()))%")
        if up ? initialPosition < 1 : initialPosition > 0 {
            print("Content \(up ? "below" : "above") the starting view was outside this pass.")
        }
    } else {
        print("Starting position unknown. Check \(up ? "below" : "above") if needed.")
    }
    print(report.render(reason: reason))
}
