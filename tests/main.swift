// Kiểm tra lớp bơm chuột/phím. Sự kiện được ghi lại chứ không gửi vào máy thật, nên không cần cấp quyền.
import AppKit

var events = [CGEvent]()
let input = InputInjector()
input.sink = { events.append($0) }
var failed = 0

func check(_ name: String, _ ok: Bool) {
    print(ok ? "ok   " : "FAIL ", name)
    if !ok { failed += 1 }
}

let screen = CGDisplayBounds(CGMainDisplayID())

input.move(0.5, 0.5)
check("di chuột tới giữa màn hình", events[0].type == .mouseMoved
    && abs(events[0].location.x - screen.midX) < 1 && abs(events[0].location.y - screen.midY) < 1)

events = []
input.move(5, -3)
check("toạ độ sai bị kẹp trong màn hình", screen.contains(events[0].location))

events = []
input.button(0, down: true, x: 0.1, y: 0.1, clicks: 2)
input.button(0, down: true, x: 0.1, y: 0.1, clicks: 2) // gửi trùng phải bị bỏ
input.move(0.2, 0.2)
input.button(0, down: false, x: 0.2, y: 0.2, clicks: 2)
check("bấm đúp rồi kéo", events.map(\.type) == [.leftMouseDown, .leftMouseDragged, .leftMouseUp]
    && events[0].getIntegerValueField(.mouseEventClickState) == 2)

events = []
input.button(2, down: true, x: 0.1, y: 0.1, clicks: 1)
input.button(2, down: false, x: 0.1, y: 0.1, clicks: 1)
check("chuột phải", events.map(\.type) == [.rightMouseDown, .rightMouseUp])

events = []
input.scroll(dx: 0, dy: 120)
check("cuộn xuống", events[0].getIntegerValueField(.scrollWheelEventPointDeltaAxis1) == -120)

events = []
input.combo(["MetaLeft", "KeyC"])
check("Cmd+C", events.count == 4 && events[1].getIntegerValueField(.keyboardEventKeycode) == 8
    && events[1].flags.contains(.maskCommand) && !events[3].flags.contains(.maskCommand))

events = []
input.key("ArrowUp", down: true, caps: false) // cố ý giữ, để bài sau kiểm tra việc nhả phím
check("phím mũi tên có cờ fn", events[0].flags.contains(.maskSecondaryFn))

input.key("ShiftLeft", down: true, caps: false)
input.button(0, down: true, x: 0.1, y: 0.1, clicks: 1)
events = []
input.releaseAll()
check("mất mạng thì nhả hết phím và chuột", events.count == 3 && events.contains { $0.type == .leftMouseUp })

events = []
input.key("KeyA", down: true, caps: false)
check("không kẹt Shift sau khi nhả", !events[0].flags.contains(.maskShift))
input.releaseAll()

events = []
input.text("tiếng Việt 👍", backspaces: 2)
var typed = ""
for e in events where e.type == .keyDown && e.getIntegerValueField(.keyboardEventKeycode) == 0 {
    var n = 0
    var u = [UniChar](repeating: 0, count: 20)
    e.keyboardGetUnicodeString(maxStringLength: 20, actualStringLength: &n, unicodeString: &u)
    typed += String(utf16CodeUnits: u, count: n)
}
check("gõ tiếng Việt và emoji", typed == "tiếng Việt 👍")

print(failed == 0 ? "Tất cả đạt" : "\(failed) lỗi")
exit(failed == 0 ? 0 : 1)
