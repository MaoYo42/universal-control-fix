// ucmode — 读写 macOS 显示器分辨率/刷新率/HiDPI 模式
//
//   ucmode list [--tsv]                          列出在线显示器当前模式
//   ucmode info <uuid>                           打印指定显示器当前模式
//   ucmode find <uuid> <W> <H> <Hz> [PW]         查找目标模式是否存在
//   ucmode check <uuid> <W> <H> <Hz> [PW]        比对当前模式（0=一致, 1=不一致, 2=找不到/休眠）
//   ucmode set <uuid> <W> <H> <Hz> [PW] [--permanent]
//                                                切换显示模式（默认仅会话级，避免降级钉盘）
//
// 编译：swiftc -O -o ucmode ucmode.swift -framework CoreGraphics

import Foundation
import CoreGraphics
import ColorSync

func onlineDisplays() -> [CGDirectDisplayID] {
    var count: UInt32 = 0
    guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
    var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
    guard CGGetOnlineDisplayList(count, &ids, &count) == .success else { return [] }
    return Array(ids.prefix(Int(count)))
}

func uuidString(_ id: CGDirectDisplayID) -> String {
    guard let cf = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue() else { return "-" }
    return (CFUUIDCreateString(nil, cf) as String).uppercased()
}

func findDisplay(_ key: String) -> CGDirectDisplayID? {
    let k = key.uppercased()
    for id in onlineDisplays() {
        let u = uuidString(id)
        if u == k || u.hasPrefix(k) { return id }
    }
    return nil
}

func formatMode(_ m: CGDisplayMode) -> String {
    let hz = Int(m.refreshRate.rounded())
    let tag = m.pixelWidth > m.width ? "HiDPI" : "1x"
    return "looks \(m.width)x\(m.height) / pixels \(m.pixelWidth)x\(m.pixelHeight) @ \(hz)Hz \(tag)"
}

func matchesMode(_ m: CGDisplayMode, w: Int, h: Int, hz: Int, pw: Int?) -> Bool {
    guard m.width == w && m.height == h else { return false }
    if hz > 0 && abs(Int(m.refreshRate.rounded()) - hz) > 1 { return false }
    if let pw = pw, pw > 0, m.pixelWidth != pw { return false }
    return true
}

func allModes(_ id: CGDirectDisplayID) -> [CGDisplayMode] {
    let opts = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
    return (CGDisplayCopyAllDisplayModes(id, opts) as? [CGDisplayMode]) ?? []
}

func findMatchingMode(_ id: CGDirectDisplayID, w: Int, h: Int, hz: Int, pw: Int?) -> CGDisplayMode? {
    let modes = allModes(id).filter { matchesMode($0, w: w, h: h, hz: hz, pw: pw) }
    if modes.isEmpty { return nil }
    // 优先选高像素密度（HiDPI）且刷新率最接近的
    return modes.sorted { a, b in
        if a.pixelWidth != b.pixelWidth { return a.pixelWidth > b.pixelWidth }
        return abs(a.refreshRate - Double(hz)) < abs(b.refreshRate - Double(hz))
    }.first
}

func err(_ s: String) {
    FileHandle.standardError.write((s + "\n").data(using: .utf8)!)
}

let rawArgs = Array(CommandLine.arguments.dropFirst())
let permanent = rawArgs.contains("--permanent")
let tsv = rawArgs.contains("--tsv")
let args = rawArgs.filter { $0 != "--permanent" && $0 != "--tsv" }

guard let cmd = args.first else {
    print("用法：ucmode list [--tsv] | info <uuid> | find|check|set <uuid> <W> <H> <Hz> [PW]")
    exit(1)
}

switch cmd {
case "list":
    for id in onlineDisplays() {
        guard let m = CGDisplayCopyDisplayMode(id) else { continue }
        let u = uuidString(id)
        let hz = Int(m.refreshRate.rounded())
        if tsv {
            print("\(u)\t\(m.width)\t\(m.height)\t\(hz)\t\(m.pixelWidth)")
        } else {
            print("\(u)  \(formatMode(m))")
        }
    }

case "info":
    guard args.count >= 2 else {
        err("用法：ucmode info <uuid>")
        exit(2)
    }
    guard let id = findDisplay(args[1]), let m = CGDisplayCopyDisplayMode(id) else {
        err("找不到显示器：\(args[1])")
        exit(2)
    }
    print(formatMode(m))

case "check":
    guard args.count >= 5, let w = Int(args[2]), let h = Int(args[3]), let hz = Int(args[4]) else {
        err("用法：ucmode check <uuid> <W> <H> <Hz> [PW]")
        exit(2)
    }
    let pw = args.count >= 6 ? Int(args[5]) : nil
    guard let id = findDisplay(args[1]) else {
        err("找不到显示器：\(args[1])")
        exit(2)
    }
    if CGDisplayIsAsleep(id) != 0 {
        err("显示器休眠中：\(args[1])")
        exit(2)
    }
    guard let cur = CGDisplayCopyDisplayMode(id) else {
        err("读不到当前显示模式")
        exit(2)
    }
    print(formatMode(cur))
    exit(matchesMode(cur, w: w, h: h, hz: hz, pw: pw) ? 0 : 1)

case "find":
    guard args.count >= 5, let w = Int(args[2]), let h = Int(args[3]), let hz = Int(args[4]) else {
        err("用法：ucmode find <uuid> <W> <H> <Hz> [PW]")
        exit(2)
    }
    let pw = args.count >= 6 ? Int(args[5]) : nil
    guard let id = findDisplay(args[1]) else {
        err("找不到显示器：\(args[1])")
        exit(2)
    }
    guard let target = findMatchingMode(id, w: w, h: h, hz: hz, pw: pw) else {
        err("找不到模式：\(w)x\(h)@\(hz)Hz\(pw.map { " pw=\($0)" } ?? "")")
        exit(1)
    }
    print(formatMode(target))

case "set":
    guard args.count >= 5, let w = Int(args[2]), let h = Int(args[3]), let hz = Int(args[4]) else {
        err("用法：ucmode set <uuid> <W> <H> <Hz> [PW] [--permanent]")
        exit(2)
    }
    let pw = args.count >= 6 ? Int(args[5]) : nil
    guard let id = findDisplay(args[1]) else {
        err("找不到显示器：\(args[1])")
        exit(2)
    }
    if CGDisplayIsAsleep(id) != 0 {
        err("显示器休眠中，拒绝切换模式")
        exit(9)
    }
    guard let target = findMatchingMode(id, w: w, h: h, hz: hz, pw: pw) else {
        err("找不到目标模式：\(w)x\(h)@\(hz)Hz")
        exit(3)
    }
    var cfg: CGDisplayConfigRef?
    guard CGBeginDisplayConfiguration(&cfg) == .success, let c = cfg else {
        err("CGBeginDisplayConfiguration 失败")
        exit(5)
    }
    let r = CGConfigureDisplayWithDisplayMode(c, id, target, nil)
    if r != .success {
        CGCancelDisplayConfiguration(c)
        err("设置显示模式失败（错误码 \(r.rawValue)）")
        exit(6)
    }
    let opt: CGConfigureOption = permanent ? .permanently : .forSession
    let done = CGCompleteDisplayConfiguration(c, opt)
    if done != .success {
        err("提交显示模式失败（错误码 \(done.rawValue)）")
        exit(7)
    }
    print(formatMode(target))

default:
    err("未知命令：\(cmd)")
    exit(1)
}
