import AppKit
import CoreGraphics

/// Bơm chuột/phím vào macOS.
final class InputInjector {
    /// Từ macOS 27.3 người dùng có thể chỉ cho phép từng app, và AXIsProcessTrusted() vẫn trả về true
    /// dù chỉ được một app. Điều khiển từ xa cần quyền cho TẤT CẢ app nên phải hỏi đích danh.
    static var allowed: Bool { wholeMac(prompt: false) }

    static func requestAccess() { _ = wholeMac(prompt: true) }

    private static func wholeMac(prompt: Bool) -> Bool {
        let promptKey = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        if #available(macOS 27.3, *) {
            return AXIsProcessTrustedWithOptions([
                promptKey: prompt,
                kAXTrustedCheckOptionTargetBundleIdentifier as String: kAXTrustedCheckTargetAllApplications as String,
            ] as CFDictionary)
        }
        return AXIsProcessTrustedWithOptions([promptKey: prompt] as CFDictionary)
    }

    var displayID = CGMainDisplayID()
    /// Nơi nhận sự kiện; bản test thay bằng bộ ghi để không đụng vào máy thật.
    var sink: (CGEvent) -> Void = { $0.post(tap: .cghidEventTap) }

    private let source = CGEventSource(stateID: .privateState)
    private var pos = CGPoint.zero
    private var buttons = Set<Int>()
    private var clickCount = 1
    private var keysDown = Set<CGKeyCode>()
    private var modifiers = Set<CGKeyCode>()

    private static let modFlags: [CGKeyCode: CGEventFlags] = [
        55: .maskCommand, 54: .maskCommand, 56: .maskShift, 60: .maskShift,
        58: .maskAlternate, 61: .maskAlternate, 59: .maskControl, 62: .maskControl,
    ]

    private var held: CGEventFlags {
        modifiers.reduce(into: CGEventFlags()) { $0.formUnion(Self.modFlags[$1] ?? []) }
    }

    // MARK: Chuột

    private func point(_ x: Double, _ y: Double) -> CGPoint {
        let b = CGDisplayBounds(displayID)
        let cx = min(max(x, 0), 1), cy = min(max(y, 0), 1)
        return CGPoint(x: b.minX + min(cx * b.width, b.width - 1), y: b.minY + min(cy * b.height, b.height - 1))
    }

    func move(_ x: Double, _ y: Double) {
        let p = point(x, y)
        let type: CGEventType = buttons.contains(0) ? .leftMouseDragged
            : buttons.contains(2) ? .rightMouseDragged
            : buttons.contains(1) ? .otherMouseDragged : .mouseMoved
        let btn: CGMouseButton = buttons.contains(0) ? .left : buttons.contains(2) ? .right : buttons.contains(1) ? .center : .left
        guard let e = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: p, mouseButton: btn) else { return }
        e.setIntegerValueField(.mouseEventDeltaX, value: Int64(p.x - pos.x))
        e.setIntegerValueField(.mouseEventDeltaY, value: Int64(p.y - pos.y))
        e.flags = held
        pos = p
        sink(e)
    }

    func button(_ b: Int, down: Bool, x: Double, y: Double, clicks: Int) {
        guard (0...2).contains(b), down != buttons.contains(b) else { return }
        pos = point(x, y)
        if down { buttons.insert(b); clickCount = min(max(clicks, 1), 3) } else { buttons.remove(b) }
        postButton(b, down: down)
    }

    private func postButton(_ b: Int, down: Bool) {
        let type: CGEventType, btn: CGMouseButton
        switch b {
        case 0: type = down ? .leftMouseDown : .leftMouseUp; btn = .left
        case 2: type = down ? .rightMouseDown : .rightMouseUp; btn = .right
        default: type = down ? .otherMouseDown : .otherMouseUp; btn = .center
        }
        guard let e = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: pos, mouseButton: btn) else { return }
        e.setIntegerValueField(.mouseEventClickState, value: Int64(clickCount))
        e.flags = held
        sink(e)
    }

    func scroll(dx: Double, dy: Double) {
        func clamp(_ v: Double) -> Int32 { Int32(min(max(v, -4000), 4000).rounded()) }
        guard let e = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2,
                              wheel1: clamp(-dy), wheel2: clamp(-dx), wheel3: 0) else { return }
        e.flags = held
        sink(e)
    }

    // MARK: Phím

    func key(_ code: String, down: Bool, caps: Bool) {
        guard let k = Self.keyMap[code] else { return }
        post(k, down: down, caps: caps)
    }

    private func post(_ k: CGKeyCode, down: Bool, caps: Bool = false) {
        if Self.modFlags[k] != nil {
            if down { modifiers.insert(k) } else { modifiers.remove(k) }
        } else {
            if down { keysDown.insert(k) } else { keysDown.remove(k) }
        }
        guard let e = CGEvent(keyboardEventSource: source, virtualKey: k, keyDown: down) else { return }
        // Giữ lại cờ fn/numpad mà hệ thống tự gắn cho phím mũi tên, F1..F12.
        var f = e.flags.intersection([.maskSecondaryFn, .maskNumericPad])
        f.formUnion(held)
        if caps { f.insert(.maskAlphaShift) }
        e.flags = f
        sink(e)
    }

    /// Bấm tổ hợp, ví dụ ["MetaLeft", "Space"].
    func combo(_ codes: [String]) {
        releaseAll()
        let ks = codes.prefix(5).compactMap { Self.keyMap[$0] }
        ks.forEach { post($0, down: true) }
        ks.reversed().forEach { post($0, down: false) }
    }

    /// Gõ thẳng chữ Unicode (bàn phím điện thoại, tiếng Việt).
    func text(_ s: String, backspaces: Int) {
        for _ in 0..<min(max(backspaces, 0), 200) { post(51, down: true); post(51, down: false) }
        for ch in s {
            if ch == "\n" || ch == "\r\n" { post(36, down: true); post(36, down: false); continue }
            if ch == "\t" { post(48, down: true); post(48, down: false); continue }
            var u = Array(String(ch).utf16)
            for down in [true, false] {
                guard let e = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down) else { continue }
                e.flags = []
                e.keyboardSetUnicodeString(stringLength: u.count, unicodeString: &u)
                sink(e)
            }
        }
    }

    /// Nhả hết phím/chuột đang giữ, để mất mạng giữa chừng không bị kẹt phím.
    func releaseAll() {
        for k in keysDown { post(k, down: false) }
        for k in modifiers { post(k, down: false) }
        for b in buttons { postButton(b, down: false) }
        buttons.removeAll()
    }

    static let keyMap: [String: CGKeyCode] = {
        var m: [String: CGKeyCode] = [
            "IntlBackslash": 10, "Equal": 24, "Minus": 27, "BracketRight": 30, "BracketLeft": 33, "Enter": 36,
            "Quote": 39, "Semicolon": 41, "Backslash": 42, "Comma": 43, "Slash": 44, "Period": 47, "Tab": 48,
            "Space": 49, "Backquote": 50, "Backspace": 51, "Escape": 53, "MetaRight": 54, "MetaLeft": 55,
            "ShiftLeft": 56, "AltLeft": 58, "ControlLeft": 59, "ShiftRight": 60, "AltRight": 61,
            "ControlRight": 62, "NumpadDecimal": 65, "NumpadMultiply": 67, "NumpadAdd": 69, "NumLock": 71,
            "NumpadDivide": 75, "NumpadEnter": 76, "NumpadSubtract": 78, "NumpadEqual": 81,
            "Insert": 114, "Home": 115, "PageUp": 116, "Delete": 117, "End": 119, "PageDown": 121,
            "ArrowLeft": 123, "ArrowRight": 124, "ArrowDown": 125, "ArrowUp": 126,
        ]
        let letters: [(String, CGKeyCode)] = [("A",0),("S",1),("D",2),("F",3),("H",4),("G",5),("Z",6),("X",7),("C",8),("V",9),
            ("B",11),("Q",12),("W",13),("E",14),("R",15),("Y",16),("T",17),("O",31),("U",32),("I",34),("P",35),("L",37),("J",38),("K",40),("N",45),("M",46)]
        letters.forEach { m["Key" + $0.0] = $0.1 }
        let digits: [CGKeyCode] = [29, 18, 19, 20, 21, 23, 22, 26, 28, 25]
        let pad: [CGKeyCode] = [82, 83, 84, 85, 86, 87, 88, 89, 91, 92]
        for i in 0...9 { m["Digit\(i)"] = digits[i]; m["Numpad\(i)"] = pad[i] }
        let f: [CGKeyCode] = [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111, 105, 107, 113]
        for (i, k) in f.enumerated() { m["F\(i + 1)"] = k }
        return m
    }()
}
