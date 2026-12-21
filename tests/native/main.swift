import AppKit
import ApplicationServices
import Foundation

func valid(_ steps: String) -> Bool {
    Workflow.decode(Data("{\"app\":\"Example\",\"steps\":[\(steps)]}".utf8)) != nil
}

precondition(valid(""))
precondition(valid(#"{"action":"fill","label":"País","text":"España"},{"action":"press","label":"Next"},{"action":"wait_for","label":"Save"},{"action":"key","combo":"cmd+shift+l"},{"action":"scroll","dy":-480}"#))
precondition(!valid(#"{"action":"key","combo":"tab"},{"action":"key","combo":"typo+s"}"#))
precondition(!valid(#"{"action":"fill","label":"Name"}"#))
precondition(!valid(#"{"action":"scroll","dy":-480,"x":0}"#))
precondition(!valid(#"{"action":"scroll","dy":0}"#))
precondition(!valid(#"{"action":"press","label":"  "}"#))
precondition(!valid(Array(repeating: #"{"action":"wait_for","label":"Next","timeout_ms":5000}"#, count: 4).joined(separator: ",")))
precondition(!valid(Array(repeating: #"{"action":"key","combo":"tab"}"#, count: 13).joined(separator: ",")))
precondition(!valid(#"{"action":"quit"}"#))

let window = CGRect(x: -1250, y: 30, width: 1100, height: 640)
precondition(sameFrame(window, window.offsetBy(dx: 0.5, dy: 0)))
precondition(!sameFrame(window, window.offsetBy(dx: 20, dy: 0)))
precondition(!sameFrame(window, window.insetBy(dx: 0, dy: 8)))

func element(_ text: String, _ y: Int) -> DetectedElement {
    DetectedElement(id: y, text: text, source: "ocr", x: -400, y: y, w: 100, h: 20, confidence: 1)
}
// Check the decision to click as well as the decision to abstain.
// Each expected index refers to a different physical control.
let selectionCases: [([String], String, Int?)] = [
    (["Faro 170", "Faro 17", "Faro 71"], "faro 17", 1),
    (["Faro 17", "Faro 17"], "Faro 17", nil),
    (["Faro 170"], "Faro 17", nil),
    (["Faro 17 copia"], "Faro 17", nil),
    (["117"], "17", nil),
    (["Faro 71"], "Faro 17", nil),
    (["12.50 €"], "12.5", nil),
    (["17"], "17", 0),
    (["Save as", "Save"], "save", 1),
    (["Save", "Save as"], "sav", nil),
    (["Save", "Save as"], "as", 1),
    (["Open"], "  ", nil)
]
for (labels, query, expected) in selectionCases {
    let candidates = labels.enumerated().map { element($0.element, $0.offset) }
    precondition(uniqueMatch(candidates, query)?.id == expected)
}
let save = element("Save", 40)
let saveAs = element("Save as", 60)
precondition(uniqueMatch([save, saveAs], "Save")?.id == 40)
precondition(uniqueMatch([save, saveAs], "sav") == nil)
precondition(uniqueMatch([save, save], "save") == nil)
precondition(uniqueMatch([save, saveAs], "AS")?.id == 60)
precondition(!sameContent([], []))
precondition(sameContent([save], [element("Save", 41)]))
precondition(!sameContent([save], [element("Save", 100)]))
precondition(!sameContent([save], [element("Next", 40)]))
print("Native validation, matching, progress and window geometry tests passed")

// A generated test page exercises Vision and preview generation without screen access.
if CommandLine.arguments.contains("--benchmark") {
    let width = 2880, height = 1800
    let bitmap = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                           space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    bitmap.setFillColor(CGColor(gray: 1, alpha: 1))
    bitmap.fill(CGRect(x: 0, y: 0, width: width, height: height))
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: bitmap, flipped: false)
    for i in 0..<24 {
        ("Product \(i)      Quantity       Description      Save" as NSString).draw(
            at: CGPoint(x: 120, y: 90 + 69 * i),
            withAttributes: [.font: NSFont.systemFont(ofSize: 31), .foregroundColor: NSColor.black])
    }
    NSGraphicsContext.restoreGraphicsState()
    let page = bitmap.makeImage()!
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".jpg")
    defer { try? FileManager.default.removeItem(at: file) }
    func measure(_ name: String, _ work: () -> Void) {
        work()
        let samples = (1...5).map { _ -> Double in
            let start = ProcessInfo.processInfo.systemUptime
            autoreleasepool(invoking: work)
            return (ProcessInfo.processInfo.systemUptime - start) * 1000
        }
        print("\(name) median ms (5 warm samples): \(String(format: "%.1f", samples.sorted()[2]))")
    }
    var elements = [DetectedElement]()
    for fast in [false, true] {
        measure(fast ? "Fast OCR" : "Default OCR (including empty-result fallback)") {
            elements = runOCR(on: page, originX: 0, originY: 0, logicalW: 1440, logicalH: 900, fast: fast)
        }
        print("Recognized \(elements.count) text regions")
    }
    measure("Annotated JPEG") {
        _ = renderAnnotatedImage(source: page, originX: 0, originY: 0, logicalW: 1440, logicalH: 900,
                                 elements: elements, drawGrid: true, drawBadges: true, maxWidth: 860,
                                 outPath: file.path, jpegQuality: 0.72)
    }
}

precondition(valid(#"{"action":"fill_focused","text":"City"},{"action":"key","combo":"tab"},{"action":"fill_focused","text":"Country"}"#))
precondition(!valid(#"{"action":"fill_focused","label":"wrong","text":"a"}"#))
precondition(!valid(#"{"action":"fill_focused"}"#))
// Identity checks only. No messages are sent to these AX objects.
let original = AXUIElementCreateApplication(getpid())
let other = AXUIElementCreateSystemWide()
var fieldFocus = FieldFocus()
precondition(fieldFocus.canFill(original))
fieldFocus.didFill(original)
precondition(!fieldFocus.canFill(original))
fieldFocus.tab(from: nil)
precondition(!fieldFocus.canFill(other))
fieldFocus.tab(from: original)
precondition(!fieldFocus.canFill(original))
precondition(fieldFocus.canFill(other))

let testWindow = WindowInfo(wid: 23, pid: 99, owner: "App", title: "private window title", x: 2, y: 4, w: 900, h: 600)
let scopeFile = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
defer { try? FileManager.default.removeItem(at: scopeFile) }
SearchScope(displayID: 987, window: testWindow).save(to: scopeFile.path)
let pinned = SearchScope.load(from: scopeFile.path)!
precondition(pinned.displayID == 987 && pinned.matches(testWindow))
precondition(!pinned.matches(WindowInfo(wid: 24, pid: 99, owner: "App", title: "", x: 2, y: 4, w: 900, h: 600)))
let serialized = try String(contentsOf: scopeFile, encoding: .utf8)
precondition(!serialized.contains(testWindow.title))
SearchScope(displayID: 321, window: nil).save(to: scopeFile.path)
let screen = SearchScope.load(from: scopeFile.path)!
precondition(screen.wid == nil && screen.displayID == 321)

// Read Launch Services only. Do not open a browser or change the user's settings.
let registered = NSWorkspace.shared.urlForApplication(toOpen: URL(string: "https://example.org/")!)
let browser = DefaultBrowser.resolve()
precondition(browser?.url == registered)
precondition(browser?.bundleID == registered.flatMap { Bundle(url: $0)?.bundleIdentifier })
if let window = findAppWindow(DefaultBrowser.alias, exact: true) {
    precondition(browser != nil && NSRunningApplication(processIdentifier: window.pid)?.bundleIdentifier == browser?.bundleID)
}
precondition(webURL("https://example.org/docs?item=50#more") != nil)
precondition(webURL("http://localhost:3000/") != nil)
for bad in ["", "file:///tmp/example", "https://", "example.org", "https://a\nhttps://b"] {
    precondition(webURL(bad) == nil)
}

func row(_ name: String, _ y: Int) -> ReviewRow { ReviewRow(text: name, x: 50, y: y) }
let first = [row("Menu", 10), row("One", 50), row("Two", 100), row("Three", 150)]
let second = [row("Menu", 10), row("Two", 50), row("Three", 100), row("Four", 150)]
var report = ReviewReport(up: false, maxCharacters: 1000)
report.add(first, controls: ["Link Details"], partial: false)
report.add(second, controls: ["Link Details", "Button More"], partial: true)
precondition(report.body == "\n[v1]\nMenu\nOne\nTwo\nThree\n[v2]\nFour")
precondition(report.navigation == ["[v1] Link Details", "[v2] Button More"])
precondition(report.navigationPartial)
precondition(report.render(reason: "scroll limit").contains("PARTIAL"))
report.add(second, controls: [], partial: false)
report.add(second, controls: [], partial: false)
precondition(report.unchanged == 2 && report.render(reason: "unchanged").contains("End unconfirmed"))
var backwards = ReviewReport(up: true, maxCharacters: 1000)
backwards.add(second, controls: [], partial: false)
backwards.add(first, controls: [], partial: false)
precondition(backwards.body.hasSuffix("[v2]\nOne"))
var clipped = ReviewReport(up: false, maxCharacters: 12)
clipped.add(first, controls: [], partial: false)
precondition(clipped.truncated && clipped.body.count == 12)
let table = ReviewRow.rows([element("Row 1", 10), element("Row 2", 40),
    DetectedElement(id: 4, text: "123", source: "ocr", x: 60, y: 11, w: 60, h: 20, confidence: 1)])
precondition(table.map { $0.text } == ["Row 1 | 123", "Row 2"])
print("Review, focus, browser URL and session scope tests passed")

let brief = axSummary(["Button Edit", "Button Later"], partial: false,
                      text: ["Saved\nlocally", "A", "B", "C"], limit: 1)
precondition(brief == "AX controls=2 (partial)\nButton Edit\nVisible: Saved locally\nVisible: A\nVisible: B")
precondition(axSummary([], partial: true, text: [], limit: 12).contains("(partial)"))
precondition(axSummary([], partial: false, text: [], limit: 12) == "AX controls=0")

// Only the AX read is simulated. Exercise the same resolver as macos_run.
let delayedButton = Control(node: original, role: "AXButton", label: "Next",
                            frame: window, focused: false, enabled: true)
func transitionTest(afterPress: Bool, first: [Control], partial: Bool = false) -> (reads: Int, checks: Int, hits: Int) {
    var reads = 0, checks = 0
    let result = namedControlScan(label: "Next", roles: buttonRoles, afterPress: afterPress, check: { checks += 1 }) { _ in
        reads += 1
        return (reads == 1 ? first : [delayedButton], partial, [])
    }
    return (reads, checks, result.matches.count)
}
let transition = transitionTest(afterPress: true, first: [])
precondition(transition == (2, 1, 1))
precondition(transitionTest(afterPress: false, first: []).reads == 1)
precondition(transitionTest(afterPress: true, first: [], partial: true).reads == 1)
precondition(transitionTest(afterPress: true, first: [delayedButton, delayedButton]).reads == 1)
precondition(transitionTest(afterPress: true, first: [delayedButton]).reads == 1)

// A verified fill can enable the next target asynchronously. Never retry
// input or fall through to the wrong role while waiting.
let disabled = Control(node: original, role: "AXButton", label: "Next",
                       frame: window, focused: false, enabled: false)
var lookups = 0
let ready = namedControlScan(label: "Next", roles: buttonRoles, afterPress: false,
                             check: {}, afterFill: true) { _ in
    lookups += 1
    return (lookups == 1 ? [disabled] : [delayedButton], false, [])
}
precondition(lookups == 2 && ready.matches.first?.enabled == true)
// A previously visible target cannot serve as evidence of a view transition.
let visibleNext = Workflow.decode(Data(#"{"app":"Example","steps":[{"action":"press","label":"Next"}]}"#.utf8))!.steps[0]
precondition(!leftView(after: delayedButton, scan: ([delayedButton], false, []), next: visibleNext))
let keyboardStep = Workflow.decode(Data(#"{"app":"Example","steps":[{"action":"key","combo":"tab"}]}"#.utf8))!.steps[0]
precondition(!leftView(after: delayedButton, scan: ([], false, []), next: keyboardStep))
let grouped = axSummary(["Button A (0,0)", "Button A (1,2) [disabled]", "Button C (3,4)",
                         "TextField City (5,6) [focused]", "Button D"], partial: false, text: [], limit: 4)
precondition(grouped == """
AX controls=5 (partial)
[Button]
A (0,0)
A (1,2) [disabled]
C (3,4)
TextField City (5,6) [focused]
""")

let numeric = [element("Faro 170", 10), element("Faro 17 copia", 40)]
precondition(findMatches(numeric, query: "Faro 17", click: false).count == 2)
precondition(findMatches(numeric, query: "Faro 17", click: true).isEmpty)
precondition(findMatches(numeric + [element("Faro 17", 60)], query: "faro 17", click: true).first?.id == 60)
let next = element("Next", 50)
let moved = Control(node: other, role: "AXButton", label: "Next",
                    frame: window.offsetBy(dx: 50, dy: 0), focused: false, enabled: true)
let link = Control(node: other, role: "AXLink", label: "Next", frame: window, focused: false, enabled: true)
func rebound(_ controls: [Control], partial: Bool = false) -> Control? {
    resolveClick(next, role: "AXButton", scan: (controls, partial, []))
}
precondition(rebound([moved])?.frame == moved.frame)
precondition(rebound([moved], partial: true) == nil)
precondition(rebound([moved, delayedButton]) == nil)
precondition(rebound([link]) == nil && rebound([disabled]) == nil && rebound([]) == nil)
precondition(uncoveredIcons([delayedButton], existingOCR: [next]).isEmpty)
precondition(uncoveredIcons([delayedButton], existingOCR: []).first?.text == "Next")
precondition(clickTravelTime(from: .zero, to: CGPoint(x: 10, y: 0)) <
             clickTravelTime(from: .zero, to: CGPoint(x: 700, y: 0)))
precondition(clickTravelTime(from: .zero, to: CGPoint(x: 10000, y: 0)) <= 0.28)

// A small pane must not inherit half the height of a large parent window.
// Increase stride only once distinct moving rows establish the actual scale.
let pane = CGRect(x: 0, y: 0, width: 300, height: 400)
func pageRows(_ offset: Int) -> [ReviewRow] {
    (0..<10).map { row("Order \($0 + offset)", 20 + $0 * 40) }
}
for up in [true, false] {
    var stride = ReviewStride()
    precondition(stride.next(pane: nil, rows: [], fallback: 480, up: up) == 480)
    let firstStep = stride.next(pane: pane, rows: pageRows(5), fallback: 480, up: up)
    precondition(firstStep > 0 && firstStep <= 200)
    let larger = stride.next(pane: pane, rows: pageRows(up ? 0 : 10), fallback: 480, up: up)
    precondition(larger > firstStep && Double(larger) * 200 / Double(firstStep) <= 320)
    let repeated = (0..<10).map { row("Same", 20 + $0 * 40) }
    precondition(stride.next(pane: pane, rows: repeated, fallback: 480, up: up) < 200)
    precondition(stride.next(pane: pane.offsetBy(dx: 1, dy: 0), rows: repeated, fallback: 480, up: up) == firstStep)
}

// Tall sticky headers used to hide rows on the upward pass.
for up in [true, false] {
    var stride = ReviewStride()
    var seen = Set<Int>()
    let view = CGRect(x: 0, y: 0, width: 400, height: 720)
    let bottom = 110 * 70 - 720
    var offset = up ? bottom : 0
    for _ in 0..<60 {
        var rows = (0..<3).map { row("Header \($0)", 35 + 70 * $0) }
        for i in 0..<110 {
            let y = 35 + i * 70 - offset
            if (233...697).contains(y) {
                rows.append(row("Item \(i)", y))
                seen.insert(i)
            }
        }
        if up ? offset == 0 : offset == bottom { break }
        let step = stride.next(pane: view, rows: rows, fallback: 480, up: up)
        offset = min(bottom, max(0, offset + (up ? -1 : 1) * Int(step)))
    }
    precondition(seen == Set(3..<110))
}

// Exercise the paste transaction without touching the system clipboard or
// posting events. Preserve non-text formats and concurrent copies.
func testPaste() {
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    let a = NSPasteboardItem(), b = NSPasteboardItem()
    let format = NSPasteboard.PasteboardType("test.macos-nav.bytes")
    let bytes = Data([0, 1, 2])
    a.setString("first", forType: .string)
    a.setData(bytes, forType: format)
    b.setString("second", forType: .string)
    board.clearContents()
    precondition(board.writeObjects([a, b]))
    var sent = 0
    precondition(pasteText("🍎", board: board, check: { true }) {
        precondition(board.string(forType: .string) == "🍎")
        sent += 1
    })
    precondition(sent == 1 && board.pasteboardItems?.count == 2)
    precondition(board.pasteboardItems?[0].data(forType: format) == bytes)
    precondition(board.pasteboardItems?[1].string(forType: .string) == "second")
    var checks = 0
    precondition(!pasteText("cancel", board: board, check: { checks += 1; return checks < 3 }) {
        preconditionFailure("Focus was lost")
    })
    precondition(board.pasteboardItems?.count == 2)
    precondition(pasteText("temporary", board: board, check: { true }) {
        board.clearContents()
        board.setString("newer", forType: .string)
    })
    precondition(board.string(forType: .string) == "newer")
}
testPaste()
print("Delayed controls, click identity, scroll coverage, summaries and private pasteboard tests passed")
