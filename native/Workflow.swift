import AppKit
import ApplicationServices

// One request owns one foreground window. Never re-activate it behind the user's back.
struct Workflow: Decodable {
    let app: String
    let window_id: UInt32?
    let steps: [Step]

    struct Step: Decodable {
        let action: String
        let label: String?
        let text: String?
        let combo: String?
        let dy: Int32?
        let x: Int?
        let y: Int?
        let timeout_ms: Int?

        var valid: Bool {
            let named = !(label?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            let hasValue = text.map { $0.utf8.count <= 32768 } ?? false
            switch action {
            case "press": return named
            case "fill": return named && hasValue
            case "fill_focused": return label == nil && hasValue
            case "key": return combo.flatMap(parseCombo) != nil
            case "scroll": return dy != nil && dy != 0 && (-4000...4000).contains(dy!) && (x == nil) == (y == nil)
            case "wait_for": return named && (50...5000).contains(timeout_ms ?? 1500)
            default: return false
            }
        }
    }

    static func decode(_ input: Data) -> Workflow? {
        guard let plan = try? JSONDecoder().decode(Workflow.self, from: input),
              !plan.app.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              plan.steps.count <= 12, plan.steps.allSatisfy({ $0.valid }),
              plan.steps.reduce(0, { $0 + ($1.action == "wait_for" ? $1.timeout_ms ?? 1500 : 0) }) <= 15000
        else { return nil }
        return plan
    }
}

func axChild(_ node: AXUIElement, _ key: String) -> AXUIElement? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(node, key as CFString, &value) == .success,
          let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
    return (value as! AXUIElement)
}

func axFlag(_ node: AXUIElement, _ key: String) -> Bool? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(node, key as CFString, &value) == .success else { return nil }
    return value as? Bool
}

let fieldRoles: Set<String> = ["AXTextField", "AXTextArea", "AXSearchField", "AXComboBox"]
let buttonRoles: Set<String> = ["AXButton", "AXLink", "AXRadioButton", "AXCheckBox", "AXPopUpButton", "AXSwitch", "AXMenuButton"]

struct Control {
    let node: AXUIElement
    let role: String
    let label: String
    let frame: CGRect
    let focused: Bool
    let enabled: Bool

    var summary: String {
        let name = label.isEmpty ? "(unlabeled)" : String(label.prefix(100)).replacingOccurrences(of: "\n", with: " ")
        let flags = (focused ? " [focused]" : "") + (enabled ? "" : " [disabled]")
        return "\(role.dropFirst(2)) \(name) (\(Int(frame.midX)),\(Int(frame.midY)))\(flags)"
    }
}

func controlLabel(_ node: AXUIElement) -> String? {
    if let label = axString(node, kAXTitleAttribute) ?? axString(node, kAXDescriptionAttribute) { return label }
    if let caption = axChild(node, kAXTitleUIElementAttribute),
       axString(caption, kAXRoleAttribute) == "AXStaticText",
       let label = axString(caption, kAXValueAttribute) { return label }
    return axString(node, kAXPlaceholderValueAttribute) ?? axString(node, kAXHelpAttribute)
}

typealias ControlScan = (items: [Control], partial: Bool, text: [String])

// Batch the common attributes into a single IPC round trip per node.
// Never include field values in the representation sent to the harness.
func scanControls(_ root: AXUIElement, in bounds: CGRect, budget: Double, observe: Bool = false) -> ControlScan {
    let deadline = ProcessInfo.processInfo.systemUptime + budget
    let attrs = [kAXRoleAttribute, kAXChildrenAttribute, "AXHidden", kAXSubroleAttribute,
                 kAXPositionAttribute, kAXSizeAttribute, kAXFocusedAttribute, kAXEnabledAttribute] as CFArray
    var nodes = [(root, bounds, observe)]
    var text = [String]()
    var items = [Control]()
    var idx = 0
    var partial = false
    while idx < nodes.count {
        if ProcessInfo.processInfo.systemUptime >= deadline { partial = true; break }
        let (node, clip, readText) = nodes[idx]
        idx += 1
        AXUIElementSetMessagingTimeout(node, 0.08)
        var values: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(node, attrs, [], &values) == .success,
              let args = values as? [Any], args.count == 8, let role = args[0] as? String
        else { partial = true; continue }
        if args[2] as? Bool == true || args[3] as? String == "AXSecureTextField" { continue }
        let frame = axRect(args[4] as CFTypeRef, args[5] as CFTypeRef)
        let visible = role == "AXScrollArea" ? clip.intersection(frame ?? clip) : clip
        if visible.isEmpty { continue }
        if let children = args[1] as? [AXUIElement] {
            let space = 1500 - nodes.count
            if children.count > space { partial = true }
            let allowText = readText && !fieldRoles.contains(role)
            nodes.append(contentsOf: children.prefix(space).map { ($0, visible, allowText) })
        }
        guard let rect = frame, rect.width > 0, rect.height > 0,
              visible.contains(CGPoint(x: rect.midX, y: rect.midY)) else { continue }
        if readText, role == "AXStaticText", text.count < 3,
           axFlag(node, "AXProtectedContent") != true, let value = axString(node, kAXValueAttribute) {
            text.append(String(value.prefix(100)))
        }
        guard fieldRoles.contains(role) || buttonRoles.contains(role) else { continue }
        let label = controlLabel(node) ?? ""
        if label.isEmpty && !fieldRoles.contains(role) { continue }
        items.append(Control(node: node, role: role, label: label, frame: rect,
                             focused: args[6] as? Bool == true, enabled: args[7] as? Bool == true))
    }
    return (items, partial, text)
}

// Observed state, never an assertion that the app saved or submitted anything.
func axSummary(_ controls: [String], partial: Bool, text: [String], limit: Int) -> String {
    var lines = ["AX controls=\(controls.count)" + (partial || controls.count > limit ? " (partial)" : "")]
    lines += controls.prefix(limit)
    for value in text.prefix(3) {
        lines.append("Visible: " + String(value.prefix(100)).replacingOccurrences(of: "\n", with: " "))
    }
    return lines.joined(separator: "\n")
}

// Only observe the original window. A lost focus after mouse-up must never
// turn a dispatched click into an invitation to retry or expose a different app.
func observeClick(_ win: WindowInfo?) {
    guard let win else { return }
    func current() -> AXUIElement? {
        guard isHudAlive(hudSend("CHECK")),
              let front = findAppWindow(win.owner, exact: true), front.pid == win.pid, front.wid == win.wid,
              sameFrame(front.frame, win.frame), let root = focusedWindow(pid: win.pid),
              let frame = axFrame(root), sameFrame(frame, win.frame) else { return nil }
        return root
    }
    usleep(65_000)
    guard let root = current() else { print("Target changed. Inspect before further input."); return }
    let scan = scanControls(root, in: win.frame, budget: 0.25, observe: true)
    guard let after = current(), CFEqual(after, root) else { print("Target changed. Inspect before further input."); return }
    print("\(win.owner) wid=\(win.wid) | " + axSummary(scan.items.map { $0.summary }, partial: scan.partial, text: scan.text, limit: 12))
}

func sameFrame(_ a: CGRect, _ b: CGRect) -> Bool {
    abs(a.minX - b.minX) <= 1 && abs(a.minY - b.minY) <= 1 &&
        abs(a.width - b.width) <= 1 && abs(a.height - b.height) <= 1
}

func focusedWindow(pid: Int32) -> AXUIElement? {
    let system = AXUIElementCreateSystemWide()
    guard let app = axChild(system, kAXFocusedApplicationAttribute) else { return nil }
    var owner: pid_t = 0
    AXUIElementSetMessagingTimeout(app, 0.12)
    guard AXUIElementGetPid(app, &owner) == .success, owner == pid else { return nil }
    return axChild(app, kAXFocusedWindowAttribute)
}

func matchesLabel(_ actual: String, _ expected: String) -> Bool {
    actual.caseInsensitiveCompare(expected.trimmingCharacters(in: .whitespacesAndNewlines)) == .orderedSame
}

// A delayed or ignored Tab must never replace the field we just filled.
struct FieldFocus {
    private var pendingTab = false
    private var beforeTab: AXUIElement?
    private var lastWritten: AXUIElement?

    mutating func tab(from node: AXUIElement?) {
        pendingTab = true
        beforeTab = node
    }

    func canFill(_ node: AXUIElement) -> Bool {
        if pendingTab {
            guard let beforeTab, !CFEqual(beforeTab, node) else { return false }
        }
        return lastWritten.map { !CFEqual($0, node) } ?? true
    }

    mutating func didFill(_ node: AXUIElement) {
        lastWritten = node
        pendingTab = false
        beforeTab = nil
    }
}

// A press can start an asynchronous view transition. Only retry the read, and
// only while the complete AX tree has no matching target. Never replay input.
func namedControlScan(label: String, roles: Set<String>, afterPress: Bool, check: () -> Void,
                      read: (Double) -> ControlScan) -> (scan: ControlScan, matches: [Control]) {
    let deadline = ProcessInfo.processInfo.systemUptime + 0.7
    var budget = 0.7
    while true {
        let scan = read(budget)
        let matches = scan.items.filter { roles.contains($0.role) && matchesLabel($0.label, label) }
        guard afterPress, matches.isEmpty, !scan.partial,
              deadline - ProcessInfo.processInfo.systemUptime > 0.06 else { return (scan, matches) }
        usleep(60_000)
        check()
        budget = deadline - ProcessInfo.processInfo.systemUptime
        if budget <= 0 { return (scan, matches) }
    }
}

func runWorkflow(_ plan: Workflow, scopePath: String?) {
    guard AXIsProcessTrusted() else { fail("Accessibility permission required") }
    guard let win = findAppWindow(plan.app, exact: true),
          plan.window_id == nil || plan.window_id == win.wid,
          let root = focusedWindow(pid: win.pid), let frame = axFrame(root), sameFrame(frame, win.frame),
          let display = displayContaining(rect: frame)
    else {
        let front = NSWorkspace.shared.frontmostApplication?.localizedName ?? "unknown"
        fail("Target window unavailable or not focused. Foreground app is \(front). Inspect before retrying.")
    }

    var completed = 0
    func stop(_ reason: String) -> Never {
        fail("Stopped after \(completed)/\(plan.steps.count) completed steps in \(win.owner) wid=\(win.wid). \(reason) Inspect before retrying.")
    }
    func checkTarget() {
        guard isHudAlive(hudSend("CHECK")) else { stop("HUD lost or emergency stop.") }
        guard let current = focusedWindow(pid: win.pid), CFEqual(root, current),
              let rect = axFrame(current), sameFrame(rect, frame),
              let front = findAppWindow(win.owner, exact: true), front.wid == win.wid,
              sameFrame(front.frame, frame) else { stop("Focus or window geometry changed.") }
    }
    let app = AXUIElementCreateApplication(win.pid)
    AXUIElementSetMessagingTimeout(app, 0.12)
    var focus = FieldFocus()

    func fill(_ node: AXUIElement, text: String, requireFocus: Bool) {
        var writable = DarwinBoolean(false)
        let attr = kAXValueAttribute as CFString
        guard let role = axString(node, kAXRoleAttribute), fieldRoles.contains(role),
              axString(node, kAXSubroleAttribute) != "AXSecureTextField",
              axFlag(node, "AXProtectedContent") != true, axFlag(node, kAXEnabledAttribute) == true,
              AXUIElementIsAttributeSettable(node, attr, &writable) == .success, writable.boolValue
        else { stop("Expected a writable, non-secure text field.") }
        checkTarget()
        if requireFocus {
            guard let owner = axChild(node, kAXWindowAttribute), CFEqual(owner, root),
                  let rect = axFrame(node), frame.contains(CGPoint(x: rect.midX, y: rect.midY)),
                  let focused = axChild(app, kAXFocusedUIElementAttribute), CFEqual(focused, node),
                  focus.canFill(node)
            else { stop("Focus did not advance to a new editable field in this window.") }
        }
        guard AXUIElementSetAttributeValue(node, attr, text as CFString) == .success
        else { stop("AX value write failed or timed out.") }
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(node, attr, &value) == .success,
              value as? String == text else { stop("Field may have changed. Could not verify its value.") }
        focus.didFill(node)
    }

    SearchScope(displayID: display.id, window: win).save(to: scopePath)
    hudSetDisplay(display.id)
    hudStatus("action", "Working in \(win.owner)")
    for step in plan.steps {
        checkTarget()
        switch step.action {
        case "key":
            guard CGPreflightPostEventAccess() else { stop("Keyboard access required.") }
            if parseCombo(step.combo!)?.0 == KEYCODES["tab"] {
                focus.tab(from: axChild(app, kAXFocusedUIElementAttribute))
            }
            hotkey(step.combo!)
        case "fill_focused":
            guard let focused = axChild(app, kAXFocusedUIElementAttribute) else { stop("No focused field.") }
            AXUIElementSetMessagingTimeout(focused, 0.12)
            fill(focused, text: step.text!, requireFocus: true)
        case "scroll":
            let pt = CGPoint(x: step.x.map(Double.init) ?? frame.midX, y: step.y.map(Double.init) ?? frame.midY)
            guard CGPreflightPostEventAccess(), frame.contains(pt), display.bounds.contains(pt),
                  windowAtPoint(pt)?.wid == win.wid else { stop("Scroll point is outside the visible target.") }
            scrollHuman(dy: step.dy!, steps: 4, at: pt, fast: true, check: checkTarget)
        case "wait_for":
            let end = ProcessInfo.processInfo.systemUptime + Double(step.timeout_ms ?? 1500) / 1000
            while true {
                let remaining = end - ProcessInfo.processInfo.systemUptime
                if remaining <= 0 { stop("Timed out waiting for control.") }
                let scan = scanControls(root, in: frame, budget: min(remaining, 0.5))
                if scan.items.contains(where: { matchesLabel($0.label, step.label!) }) { break }
                usleep(60_000)
                checkTarget()
            }
        case "fill", "press":
            let roles = step.action == "fill" ? fieldRoles : buttonRoles
            let (scan, matches) = namedControlScan(label: step.label!, roles: roles,
                    afterPress: completed > 0 && plan.steps[completed - 1].action == "press", check: checkTarget) {
                scanControls(root, in: frame, budget: $0)
            }
            guard !scan.partial else { stop("Incomplete AX tree. Use macos_shot.") }
            guard matches.count == 1, let control = matches.first else {
                let hints = scan.items.filter { roles.contains($0.role) }.prefix(15).map { $0.summary }
                stop("Expected one matching \(step.action) target, found \(matches.count). Available controls: " + hints.joined(separator: " | "))
            }
            let node = control.node
            guard axFlag(node, kAXEnabledAttribute) == true,
                  axString(node, kAXRoleAttribute) == control.role,
                  axString(node, kAXSubroleAttribute) != "AXSecureTextField",
                  controlLabel(node) == control.label, let updated = axFrame(node),
                  sameFrame(updated, control.frame) else { stop("Control changed or disabled.") }
            if step.action == "press" {
                checkTarget()
                // AppKit can animate a press longer than the 80 ms AX read budget.
                // Allow the original request to finish. Never replay a timed-out press.
                AXUIElementSetMessagingTimeout(node, 0.6)
                guard AXUIElementPerformAction(node, kAXPressAction as CFString) == .success
                else { stop("AXPress was not confirmed. The button may already have been pressed.") }
            } else {
                fill(node, text: step.text!, requireFocus: false)
            }
        default: stop("Invalid step.")
        }
        completed += 1
        if step.action != "wait_for" { usleep(65_000) }
    }
    checkTarget()
    let final = scanControls(root, in: frame, budget: 0.55, observe: plan.steps.last?.action == "press")
    checkTarget()
    hudStatus("thinking", "Thinking")
    let summary = axSummary(final.items.map { $0.summary }, partial: final.partial, text: final.text, limit: 60)
    print("Completed \(completed)/\(plan.steps.count) | \(win.owner) wid=\(win.wid) display=\(display.index) | \(summary)")
}

// Bind standalone key and type calls to the last inspected window. With only a
// display snapshot, require keyboard focus on that display before sending input.
func keyboardGuard(scope: SearchScope?) -> () -> Void {
    guard let scope else { return {} }
    let pinned = scope.resolveWindow()
    guard let pid = pinned?.pid ?? NSWorkspace.shared.frontmostApplication?.processIdentifier,
          let window = focusedWindow(pid: pid), let frame = axFrame(window),
          pinned.map({ sameFrame($0.frame, frame) }) ?? true,
          displayContaining(rect: frame)?.id == scope.displayID else {
        fail("Keyboard target changed. Inspect the focused window first.")
    }
    return {
        guard isHudAlive(hudSend("CHECK")), let current = focusedWindow(pid: pid), CFEqual(window, current) else {
            fail("Keyboard focus changed or HUD stopped. Inspect before continuing.")
        }
    }
}
