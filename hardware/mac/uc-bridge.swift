// uc-bridge — Mac 端键鼠事件捕获与 ESP32-S3 串口转发守护原型
//
// 针对「主屏正下方固定摆放 iPad」的桌面拓扑设计：
//   · 鼠标推到主屏底边中间区域，或按 ⌃⌥I，立刻将键鼠切换至 iPad
//   · 再按 ⌃⌥I 或连按 3 次 Esc 立刻脱出回到 Mac
//   · 支持硬件层滚轮倍率（--scroll-mult）与反向（--invert-scroll），解决 iPadOS 滚轮不顺
//   · 支持 --dry-run（无 ESP32 硬件时可验证边缘穿越与串口帧封包）
//
// 编译：
//   swiftc -O -o uc-bridge uc-bridge.swift \
//     -framework CoreGraphics -framework ApplicationServices -framework AppKit

import AppKit
import ApplicationServices
import CoreGraphics
import Darwin
import Foundation

// ─────────────────────────── 协议常量 ───────────────────────────

let kSync0: UInt8 = 0xAA
let kSync1: UInt8 = 0x55
let kMsgMouse: UInt8 = 0x01
let kMsgKeyboard: UInt8 = 0x02
let kMsgConsumer: UInt8 = 0x03
let kMsgReleaseAll: UInt8 = 0x04
let kMsgPing: UInt8 = 0x05

// ─────────────────────────── 串口驱动 ───────────────────────────

final class SerialPort {
    private var fd: Int32 = -1
    let path: String
    let dryRun: Bool

    init(path: String, dryRun: Bool) {
        self.path = path
        self.dryRun = dryRun
    }

    func openPort(baud: speed_t = 921600) throws {
        if dryRun { return }
        fd = Darwin.open(path, O_RDWR | O_NOCTTY | O_NONBLOCK)
        guard fd >= 0 else {
            throw NSError(domain: "uc-bridge", code: Int(errno),
                          userInfo: [NSLocalizedDescriptionKey: "打开串口失败 \(path): \(String(cString: strerror(errno)))"])
        }
        var opts = termios()
        tcgetattr(fd, &opts)
        cfmakeraw(&opts)
        opts.c_cflag |= tcflag_t(CLOCAL | CREAD)
        opts.c_cflag &= ~tcflag_t(PARENB | CSTOPB | CSIZE)
        opts.c_cflag |= tcflag_t(CS8)
        cfsetspeed(&opts, speed_t(B115200))
        tcsetattr(fd, TCSANOW, &opts)

        // macOS 使用 IOSSIOSPEED ioctl 设置非标准高速波特率（如 921600）
        var speed = UInt(baud)
        let IOSSIOSPEED: UInt = 0x80045402
        _ = ioctl(fd, IOSSIOSPEED, &speed)
    }

    func sendFrame(type: UInt8, p0: UInt8 = 0, p1: UInt8 = 0, p2: UInt8 = 0,
                   p3: UInt8 = 0, p4: UInt8 = 0, p5: UInt8 = 0) {
        var frame: [UInt8] = [kSync0, kSync1, type, p0, p1, p2, p3, p4, p5, 0]
        var x: UInt8 = 0
        for i in 2...8 { x ^= frame[i] }
        frame[9] = x
        if dryRun {
            if type != kMsgPing {
                let hex = frame.map { String(format: "%02X", $0) }.joined(separator: " ")
                print("[dry-run TX] \(hex)")
            }
            return
        }
        guard fd >= 0 else { return }
        _ = frame.withUnsafeBytes { ptr in
            Darwin.write(fd, ptr.baseAddress, frame.count)
        }
    }

    func closePort() {
        if fd >= 0 {
            Darwin.close(fd)
            fd = -1
        }
    }

    deinit { closePort() }
}

func autoDetectSerialPort() -> String? {
    let dev = "/dev"
    guard let items = try? FileManager.default.contentsOfDirectory(atPath: dev) else { return nil }
    let preferred = items.filter {
        $0.hasPrefix("cu.wchusbserial") || $0.hasPrefix("cu.usbserial") || $0.hasPrefix("cu.SLAB_USBtoUART")
    }.sorted()
    if let first = preferred.first { return "/dev/\(first)" }
    return nil
}

// ─────────────────────────── macOS 键码 -> USB HID Usage ID ───────────────────────────

let macKeyToHID: [Int64: UInt8] = [
    0x00: 0x04, 0x0B: 0x05, 0x08: 0x06, 0x02: 0x07, 0x0E: 0x08, 0x03: 0x09, // A-F
    0x05: 0x0A, 0x04: 0x0B, 0x22: 0x0C, 0x26: 0x0D, 0x28: 0x0E, 0x25: 0x0F, // G-L
    0x2E: 0x10, 0x2D: 0x11, 0x1F: 0x12, 0x23: 0x13, 0x0C: 0x14, 0x0F: 0x15, // M-R
    0x01: 0x16, 0x11: 0x17, 0x20: 0x18, 0x09: 0x19, 0x0D: 0x1A, 0x07: 0x1B, // S-X
    0x10: 0x1C, 0x06: 0x1D,                                                 // Y-Z
    0x12: 0x1E, 0x13: 0x1F, 0x14: 0x20, 0x15: 0x21, 0x17: 0x22,             // 1-5
    0x16: 0x23, 0x1A: 0x24, 0x1C: 0x25, 0x19: 0x26, 0x1D: 0x27,             // 6-0
    0x24: 0x28, 0x35: 0x29, 0x33: 0x2A, 0x30: 0x2B, 0x31: 0x2C,             // Return, Esc, Backspace, Tab, Space
    0x1B: 0x2D, 0x18: 0x2E, 0x21: 0x2F, 0x1E: 0x30, 0x2A: 0x31,             // - = [ ] backslash
    0x29: 0x33, 0x27: 0x34, 0x32: 0x35, 0x2B: 0x36, 0x2F: 0x37, 0x2C: 0x38, // ; ' ` , . /
    0x39: 0x39,                                                             // CapsLock
    0x7A: 0x3A, 0x78: 0x3B, 0x63: 0x3C, 0x76: 0x3D, 0x60: 0x3E, 0x61: 0x3F, // F1-F6
    0x62: 0x40, 0x64: 0x41, 0x65: 0x42, 0x6D: 0x43, 0x67: 0x44, 0x6F: 0x45, // F7-F12
    0x75: 0x4C, 0x73: 0x4A, 0x77: 0x4D, 0x74: 0x4B, 0x79: 0x4E,             // Del, Home, End, PgUp, PgDn
    0x7C: 0x4F, 0x7B: 0x50, 0x7D: 0x51, 0x7E: 0x52,                         // Right, Left, Down, Up
]

func hidModifiers(from flags: CGEventFlags) -> UInt8 {
    var m: UInt8 = 0
    if flags.contains(.maskControl)   { m |= 0x01 }
    if flags.contains(.maskShift)     { m |= 0x02 }
    if flags.contains(.maskAlternate) { m |= 0x04 }
    if flags.contains(.maskCommand)   { m |= 0x08 }
    return m
}

func clampI8(_ v: Int) -> UInt8 {
    let c = max(-127, min(127, v))
    return UInt8(bitPattern: Int8(c))
}

// ─────────────────────────── 桥接状态机 ───────────────────────────

final class BridgeController {
    let serial: SerialPort
    let scrollMult: Int
    let invertScroll: Bool
    let edgeEnabled: Bool

    var routedToIPad = false
    var mouseButtons: UInt8 = 0
    var pressedKeys: [UInt8] = []
    var currentMods: UInt8 = 0
    var lockPoint = CGPoint.zero
    var edgePushCount = 0
    var escTimestamps: [TimeInterval] = []
    var pingSeq: UInt8 = 0
    var mainBounds = CGRect.zero
    var tap: CFMachPort?

    init(serial: SerialPort, scrollMult: Int, invertScroll: Bool, edgeEnabled: Bool) {
        self.serial = serial
        self.scrollMult = scrollMult
        self.invertScroll = invertScroll
        self.edgeEnabled = edgeEnabled
        self.mainBounds = CGDisplayBounds(CGMainDisplayID())
    }

    func setRouted(_ enable: Bool, reason: String) {
        guard enable != routedToIPad else { return }
        routedToIPad = enable
        edgePushCount = 0
        if enable {
            lockPoint = CGEvent(source: nil)?.location ?? CGPoint(x: mainBounds.midX, y: mainBounds.maxY - 20)
            CGAssociateMouseAndMouseCursorPosition(boolean_t(0))
            print("→ 已切换到 iPad（\(reason)）  [按 ⌃⌥I 或连按 3 次 Esc 切回 Mac]")
        } else {
            mouseButtons = 0
            pressedKeys.removeAll()
            currentMods = 0
            serial.sendFrame(type: kMsgReleaseAll)
            CGAssociateMouseAndMouseCursorPosition(boolean_t(1))
            // 切回 Mac 时把光标稍微抬离底边，避免立刻再次触发边缘穿越
            let safeY = max(mainBounds.minY + 10, mainBounds.maxY - 30)
            CGWarpMouseCursorPosition(CGPoint(x: lockPoint.x, y: min(lockPoint.y, safeY)))
            print("← 已切回 Mac（\(reason)）")
        }
    }

    func sendKeyboard() {
        let k0 = pressedKeys.count > 0 ? pressedKeys[0] : 0
        let k1 = pressedKeys.count > 1 ? pressedKeys[1] : 0
        let k2 = pressedKeys.count > 2 ? pressedKeys[2] : 0
        let k3 = pressedKeys.count > 3 ? pressedKeys[3] : 0
        let k4 = pressedKeys.count > 4 ? pressedKeys[4] : 0
        serial.sendFrame(type: kMsgKeyboard, p0: currentMods, p1: k0, p2: k1, p3: k2, p4: k3, p5: k4)
    }

    func sendPing() {
        pingSeq &+= 1
        serial.sendFrame(type: kMsgPing, p0: pingSeq)
    }

    func handleEvent(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let t = tap { CGEvent.tapEnable(tap: t, enable: true) }
            return Unmanaged.passUnretained(event)
        }

        // 快捷键 ⌃⌥I 切换控制目标（无论当前在 Mac 还是 iPad）
        if type == .keyDown {
            let kc = event.getIntegerValueField(.keyboardEventKeycode)
            let fl = event.flags
            if kc == 0x22 && fl.contains(.maskControl) && fl.contains(.maskAlternate) {
                setRouted(!routedToIPad, reason: "快捷键 ⌃⌥I")
                return nil
            }
            // 紧急脱出：在 iPad 模式下 0.8 秒内连按 3 次 Esc
            if routedToIPad && kc == 0x35 {
                let now = Date().timeIntervalSince1970
                escTimestamps = escTimestamps.filter { now - $0 < 0.8 } + [now]
                if escTimestamps.count >= 3 {
                    escTimestamps.removeAll()
                    setRouted(false, reason: "连按 3 次 Esc 脱出")
                    return nil
                }
            }
        }

        // 未切换到 iPad：监听主屏底边穿越（对应你固定摆在主屏正下方的 iPad）
        if !routedToIPad {
            if edgeEnabled && type == .mouseMoved {
                let loc = event.location
                let dy = event.getIntegerValueField(.mouseEventDeltaY)
                let minX = mainBounds.minX + mainBounds.width * 0.20
                let maxX = mainBounds.minX + mainBounds.width * 0.80
                if loc.x >= minX && loc.x <= maxX && loc.y >= mainBounds.maxY - 2 && dy > 0 {
                    edgePushCount += 1
                    if edgePushCount >= 3 {
                        setRouted(true, reason: "主屏底边穿越")
                        return nil
                    }
                } else if loc.y < mainBounds.maxY - 12 {
                    edgePushCount = 0
                }
            }
            return Unmanaged.passUnretained(event)
        }

        // 已切换到 iPad：拦截并转发给 ESP32-S3
        switch type {
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            let dx = Int(event.getIntegerValueField(.mouseEventDeltaX))
            let dy = Int(event.getIntegerValueField(.mouseEventDeltaY))
            if dx != 0 || dy != 0 {
                serial.sendFrame(type: kMsgMouse, p0: mouseButtons, p1: clampI8(dx), p2: clampI8(dy))
            }
            return nil

        case .leftMouseDown:
            mouseButtons |= 0x01
            serial.sendFrame(type: kMsgMouse, p0: mouseButtons)
            return nil
        case .leftMouseUp:
            mouseButtons &= ~0x01
            serial.sendFrame(type: kMsgMouse, p0: mouseButtons)
            return nil
        case .rightMouseDown:
            mouseButtons |= 0x02
            serial.sendFrame(type: kMsgMouse, p0: mouseButtons)
            return nil
        case .rightMouseUp:
            mouseButtons &= ~0x02
            serial.sendFrame(type: kMsgMouse, p0: mouseButtons)
            return nil
        case .otherMouseDown:
            let btn = event.getIntegerValueField(.mouseEventButtonNumber)
            if btn == 2 { mouseButtons |= 0x04 }
            else if btn == 3 { mouseButtons |= 0x08 }
            else if btn == 4 { mouseButtons |= 0x10 }
            serial.sendFrame(type: kMsgMouse, p0: mouseButtons)
            return nil
        case .otherMouseUp:
            let btn = event.getIntegerValueField(.mouseEventButtonNumber)
            if btn == 2 { mouseButtons &= ~0x04 }
            else if btn == 3 { mouseButtons &= ~0x08 }
            else if btn == 4 { mouseButtons &= ~0x10 }
            serial.sendFrame(type: kMsgMouse, p0: mouseButtons)
            return nil

        case .scrollWheel:
            var dy = Int(event.getIntegerValueField(.scrollWheelEventDeltaAxis1))
            var dx = Int(event.getIntegerValueField(.scrollWheelEventDeltaAxis2))
            if invertScroll { dy = -dy; dx = -dx }
            dy *= scrollMult
            if dy != 0 || dx != 0 {
                serial.sendFrame(type: kMsgMouse, p0: mouseButtons, p1: 0, p2: 0,
                                 p3: clampI8(dy), p4: clampI8(dx))
            }
            return nil

        case .keyDown:
            let kc = event.getIntegerValueField(.keyboardEventKeycode)
            currentMods = hidModifiers(from: event.flags)
            if let hid = macKeyToHID[kc], !pressedKeys.contains(hid), pressedKeys.count < 5 {
                pressedKeys.append(hid)
            }
            sendKeyboard()
            return nil

        case .keyUp:
            let kc = event.getIntegerValueField(.keyboardEventKeycode)
            currentMods = hidModifiers(from: event.flags)
            if let hid = macKeyToHID[kc] {
                pressedKeys.removeAll { $0 == hid }
            }
            sendKeyboard()
            return nil

        case .flagsChanged:
            currentMods = hidModifiers(from: event.flags)
            sendKeyboard()
            return nil

        default:
            return nil
        }
    }
}

// ─────────────────────────── CLI 入口 ───────────────────────────

func printUsage() {
    print("""
    uc-bridge — Mac -> ESP32-S3 硬件键鼠桥接守护进程（原型 v0.1）

    用法：
      uc-bridge [选项]

    选项：
      --port <path>       指定串口设备（默认自动探测 /dev/cu.wchusbserial* / usbserial*）
      --dry-run           无硬件干跑模式（在终端打印 HID 帧）
      --scroll-mult <N>   滚轮步进倍率，默认 2（修复 iPadOS 滚轮偏慢）
      --invert-scroll     翻转滚轮方向
      --no-edge           关闭主屏底边穿越（仅用 ⌃⌥I 快捷键切换）
      -h, --help          显示帮助
    """)
}

var portArg = ""
var dryRun = false
var scrollMult = 2
var invertScroll = false
var edgeEnabled = true

let cliArgs = Array(CommandLine.arguments.dropFirst())
var idx = 0
while idx < cliArgs.count {
    switch cliArgs[idx] {
    case "--port":
        idx += 1
        if idx < cliArgs.count { portArg = cliArgs[idx] }
    case "--dry-run":
        dryRun = true
    case "--scroll-mult":
        idx += 1
        if idx < cliArgs.count, let v = Int(cliArgs[idx]) { scrollMult = max(1, min(10, v)) }
    case "--invert-scroll":
        invertScroll = true
    case "--no-edge":
        edgeEnabled = false
    case "-h", "--help":
        printUsage()
        exit(0)
    default:
        fputs("未知参数：\(cliArgs[idx])\n", stderr)
        printUsage()
        exit(1)
    }
    idx += 1
}

if !dryRun && portArg.isEmpty {
    if let detected = autoDetectSerialPort() {
        portArg = detected
    } else {
        fputs("✗ 未检测到 ESP32-S3 串口设备（/dev/cu.wchusbserial* 或 usbserial*）。\n", stderr)
        fputs("  插上板子后重试，或先用 uc-bridge --dry-run 做无硬件测试。\n", stderr)
        exit(1)
    }
}

if !AXIsProcessTrusted() {
    fputs("⚠ 当前终端尚未授予「辅助功能」权限，CGEventTap 将无法拦截键鼠。\n", stderr)
    fputs("  请到：系统设置 → 隐私与安全性 → 辅助功能，勾选当前终端后重试。\n", stderr)
    exit(2)
}

let serial = SerialPort(path: portArg.isEmpty ? "dry-run" : portArg, dryRun: dryRun)
do {
    try serial.openPort()
} catch {
    fputs("✗ \(error.localizedDescription)\n", stderr)
    exit(1)
}

let controller = BridgeController(serial: serial, scrollMult: scrollMult,
                                  invertScroll: invertScroll, edgeEnabled: edgeEnabled)

// 信号退出时务必恢复光标与释放按键
signal(SIGINT) { _ in
    CGAssociateMouseAndMouseCursorPosition(boolean_t(1))
    exit(0)
}
signal(SIGTERM) { _ in
    CGAssociateMouseAndMouseCursorPosition(boolean_t(1))
    exit(0)
}

let mask: CGEventMask =
    (1 << CGEventType.mouseMoved.rawValue) |
    (1 << CGEventType.leftMouseDown.rawValue) |
    (1 << CGEventType.leftMouseUp.rawValue) |
    (1 << CGEventType.leftMouseDragged.rawValue) |
    (1 << CGEventType.rightMouseDown.rawValue) |
    (1 << CGEventType.rightMouseUp.rawValue) |
    (1 << CGEventType.rightMouseDragged.rawValue) |
    (1 << CGEventType.otherMouseDown.rawValue) |
    (1 << CGEventType.otherMouseUp.rawValue) |
    (1 << CGEventType.otherMouseDragged.rawValue) |
    (1 << CGEventType.scrollWheel.rawValue) |
    (1 << CGEventType.keyDown.rawValue) |
    (1 << CGEventType.keyUp.rawValue) |
    (1 << CGEventType.flagsChanged.rawValue)

let selfPtr = Unmanaged.passUnretained(controller).toOpaque()
guard let tap = CGEvent.tapCreate(
    tap: .cgSessionEventTap,
    place: .headInsertEventTap,
    options: .defaultTap,
    eventsOfInterest: mask,
    callback: { proxy, type, event, refcon in
        guard let refcon = refcon else { return Unmanaged.passUnretained(event) }
        let ctrl = Unmanaged<BridgeController>.fromOpaque(refcon).takeUnretainedValue()
        return ctrl.handleEvent(proxy: proxy, type: type, event: event)
    },
    userInfo: selfPtr
) else {
    fputs("✗ 创建 CGEventTap 失败（请检查辅助功能权限）\n", stderr)
    exit(2)
}

controller.tap = tap
let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes)
CGEvent.tapEnable(tap: tap, enable: true)

// 每 200ms 发一次心跳，保证 ESP32 500ms 防粘键看门狗不误触发
let pingTimer = Timer(timeInterval: 0.2, repeats: true) { _ in
    controller.sendPing()
}
RunLoop.current.add(pingTimer, forMode: .common)

print("uc-bridge 已启动（端口：\(serial.path) · 滚轮倍率：\(scrollMult)x · 反向：\(invertScroll ? "开" : "关") · 底边穿越：\(edgeEnabled ? "开" : "关")）")
print("主屏范围：\(Int(controller.mainBounds.width))x\(Int(controller.mainBounds.height)) · 快捷键：⌃⌥I 切换 · 连按 3 次 Esc 紧急脱出")
CFRunLoopRun()
