import AppKit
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
