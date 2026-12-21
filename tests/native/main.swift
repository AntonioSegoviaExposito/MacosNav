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
