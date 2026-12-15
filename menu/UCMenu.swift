// UCMenu — 通用控制菜单栏常驻开关 + 显示器排列快照
//
// 设计要点：
//   · 菜单打开时**不做任何 IO**，只用后台轮询好的缓存渲染，保证点开即出
//   · 显示器排列用「快照 + 一键还原」，不做拖拽画布
//   · 通用控制下的 iPad 不是显示器，无法参与排列，位置也改不了
//     （只能看，见 `uc ipad`）
//   · 图标点击自己接事件：左键＝立刻重新握手，右键/⌥＝弹菜单。
//     挂 statusItem.menu 的话 AppKit 会吞掉点击、只能弹菜单，所以不挂。
//
// 编译：./build.sh

import AppKit
import Carbon.HIToolbox
import CoreGraphics
import Foundation

// ─────────────────────────── 路径 ───────────────────────────

let kUCApp = "/System/Library/CoreServices/UniversalControl.app"
let kUCPattern = "UniversalControl.app/Contents/MacOS/UniversalControl"
let kSettingsURL = "x-apple.systempreferences:com.apple.Displays-Settings.extension?sidecarSection"

let home = NSHomeDirectory() as NSString
let cfgDir = home.appendingPathComponent(".config/uc")
let cfgFile = (cfgDir as NSString).appendingPathComponent("menu.conf")
let arrangeFile = (cfgDir as NSString).appendingPathComponent("arrange.tsv")
let keepaliveOffFile = (cfgDir as NSString).appendingPathComponent("keepalive.noauto")

func resolveUCBin() -> String {
    let candidates = [
        home.appendingPathComponent("bin/uc"),
        "/usr/local/bin/uc",
        "/opt/homebrew/bin/uc",
    ]
    for p in candidates where FileManager.default.isExecutableFile(atPath: p) {
        return p
    }
    return candidates[0]
}

let ucBin = resolveUCBin()

// ─────────────────────────── 配置 ───────────────────────────

struct Cfg {
    var shortcutOn = ""
    var shortcutOff = ""
    var shortcutState = ""
    /// restart＝单击图标直接重新握手；menu＝单击只弹菜单
    var clickAction = "restart"
}

func loadCfg() -> Cfg {
    var c = Cfg()
    guard let text = try? String(contentsOfFile: cfgFile, encoding: .utf8) else { return c }
    for raw in text.split(separator: "\n") {
        let line = raw.trimmingCharacters(in: .whitespaces)
        if line.isEmpty || line.hasPrefix("#") { continue }
        guard let eq = line.firstIndex(of: "=") else { continue }
        let k = String(line[line.startIndex..<eq]).trimmingCharacters(in: .whitespaces)
        let v = String(line[line.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
        switch k {
        case "shortcut_on": c.shortcutOn = v
        case "shortcut_off": c.shortcutOff = v
        case "shortcut_state": c.shortcutState = v
        case "click_action": c.clickAction = (v == "menu" ? "menu" : "restart")
        default: break
        }
    }
    return c
}

func saveCfgKey(_ key: String, _ value: String) {
    var lines: [String] = []
    if let text = try? String(contentsOfFile: cfgFile, encoding: .utf8) {
        lines = text.split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)
            .filter { !$0.hasPrefix(key + "=") && !$0.trimmingCharacters(in: .whitespaces).isEmpty }
    }
    if !value.isEmpty { lines.append("\(key)=\(value)") }
    try? FileManager.default.createDirectory(atPath: cfgDir, withIntermediateDirectories: true)
    try? (lines.joined(separator: "\n") + "\n").write(toFile: cfgFile, atomically: true, encoding: .utf8)
}

// ─────────────────────────── 执行外部命令 ───────────────────────────

@discardableResult
func run(_ path: String, _ args: [String], timeout: TimeInterval = 5) -> (Int32, String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = pipe
    do { try p.run() } catch { return (-1, "") }

    // 边读边等：必须并发清空管道，否则子进程输出超过 64KB 会写满 pipe 死锁直到超时
    var outData = Data()
    let readDone = DispatchSemaphore(value: 0)
    DispatchQueue.global(qos: .utility).async {
        outData = pipe.fileHandleForReading.readDataToEndOfFile()
        readDone.signal()
    }

    let deadline = Date().addingTimeInterval(timeout)
    while p.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }

    // 超时后先 SIGTERM，给 1 秒收尾；还不退就 SIGKILL。
    // 只发 SIGTERM 就 waitUntilExit 是有风险的：进程忽略信号时会永久挂住，
    // 而调用方（fastBusy/slowBusy 的守卫）会被永久卡在 busy 状态。
    if p.isRunning {
        p.terminate()
        let grace = Date().addingTimeInterval(1.0)
        while p.isRunning && Date() < grace { Thread.sleep(forTimeInterval: 0.02) }
        if p.isRunning { kill(p.processIdentifier, SIGKILL) }
    }

    p.waitUntilExit()
    _ = readDone.wait(timeout: .now() + 1.0)
    let out = String(data: outData, encoding: .utf8) ?? ""
    return (p.terminationStatus, out)
}

/// 统计 UniversalControl 当前活跃 TCP 连接数（连着 iPad 时稳定为 4 条：SYNC/EVNT/CLIP/DRAG）
func queryEstabCount(_ pid: String) -> Int {
    guard !pid.isEmpty else { return 0 }
    let (_, out) = run("/usr/sbin/lsof", ["-nP", "-a", "-p", pid, "-iTCP", "-sTCP:ESTABLISHED"], timeout: 2)
    return out.split(separator: "\n").filter { $0.contains("ESTABLISHED") }.count
}

// ─────────────────────────── 显示器读取 ───────────────────────────

func onlineDisplayIDs() -> [CGDirectDisplayID] {
    var count: UInt32 = 0
    guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
    var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
    guard CGGetOnlineDisplayList(count, &ids, &count) == .success else { return [] }
    return Array(ids.prefix(Int(count)))
}

func uuid8(_ id: CGDirectDisplayID) -> String {
    guard let cf = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue() else { return "-" }
    return String((CFUUIDCreateString(nil, cf) as String).uppercased().prefix(8))
}

/// uuid8 -> (x, y, rot, 名称)
func currentRows() -> [String: (x: Int, y: Int, rot: Int, name: String)] {
    var names: [CGDirectDisplayID: String] = [:]
    for s in NSScreen.screens {
        if let n = s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
            names[CGDirectDisplayID(n.uint32Value)] = s.localizedName
        }
    }
    var m: [String: (x: Int, y: Int, rot: Int, name: String)] = [:]
    for id in onlineDisplayIDs() {
        let b = CGDisplayBounds(id)
        m[uuid8(id)] = (Int(b.origin.x.rounded()), Int(b.origin.y.rounded()),
                        Int(CGDisplayRotation(id).rounded()), names[id] ?? "显示器")
    }
    return m
}

/// uuid8 -> (x, y, rot)
func snapshotRows() -> [String: (x: Int, y: Int, rot: Int)] {
    guard let t = try? String(contentsOfFile: arrangeFile, encoding: .utf8) else { return [:] }
    var m: [String: (x: Int, y: Int, rot: Int)] = [:]
    for line in t.split(separator: "\n") {
        let f = line.split(separator: "\t").map(String.init)
        guard f.count >= 4, let x = Int(f[1]), let y = Int(f[2]), let r = Int(f[3]) else { continue }
        m[f[0].uppercased()] = (x, y, r)
    }
    return m
}

struct ArrangeDiff {
    var hasSnapshot = false
    var moved: [String] = []
    var count: Int { moved.count }
}

func diffArrangement() -> ArrangeDiff {
    var d = ArrangeDiff()
    let snap = snapshotRows()
    guard !snap.isEmpty else { return d }
    d.hasSnapshot = true
    let cur = currentRows()
    for (u, s) in snap {
        guard let c = cur[u] else { continue }   // 当前没接这台，跳过
        if s.x != c.x || s.y != c.y {
            d.moved.append("\(c.name) 快照(\(s.x),\(s.y)) 现在(\(c.x),\(c.y))")
        }
    }
    d.moved.sort()
    return d
}

// ─────────────────────────── 状态 ───────────────────────────

struct State {
    var pid = ""
    var estabCount = 0
    var keepaliveOn = true
    var ipad = ""
    var ledger: Date?
    var shareOn: Int?
    var shortcuts = Set<String>()
    var arrange = ArrangeDiff()
}

final class Controller: NSObject, NSMenuDelegate {
    let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    /// 自己持有菜单，**不**赋给 statusItem.menu —— 赋了之后点击会被 AppKit
    /// 直接拿去掉菜单，button 的 action 永远不触发。弹菜单时临时挂一下再摘掉。
    let menu = NSMenu()
    var cfg = loadCfg()
    var state = State()
    var menuOpen = false
    /// menuWillOpen 被调用的次数。自检靠它判断菜单到底弹没弹过 ——
    /// 只看 menuOpen 不行：performClick 直接被忽略时它一直是 false，
    /// 和「弹了又关掉」分不开。
    var openCount = 0
    var fastBusy = false
    var slowBusy = false
    var shareBusy = false
    var fastTimer: Timer?
    var slowTimer: Timer?
    /// 重连进行中：挡住连点，同时让 rebuild 不要抢走图标的临时外观
    var reconnecting = false
    /// 上一次渲染对应的状态指纹，用来避免每 4 秒无意义地重建整个菜单
    var lastSig = ""
    /// 全局应急热键（⌃⌥R）：光标在 iPad 断连后被 WindowServer/VHID 锁死时盲按解救
    var hotKeyRef: EventHotKeyRef?
    var hotKeyHandlerRef: EventHandlerRef?
    var hotKeyRegistered = false

    init(enableHotKey: Bool = true) {
        super.init()
        menu.delegate = self
        if let b = statusItem.button {
            b.image = NSImage(systemSymbolName: "keyboard", accessibilityDescription: "通用控制")
            b.image?.isTemplate = true
            b.toolTip = "通用控制 · 单击重连，右键菜单，全局 ⌃⌥R 应急找回光标"
            // 左右键都要送到 action 里，自己分辨
            b.target = self
            b.action = #selector(handleStatusClick)
            b.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }

        if enableHotKey { registerEmergencyHotKey() }

        refreshFast()
        refreshSlow()
        rebuild()

        // 后台轮询：菜单打开时纯渲染，不做任何 IO
        fastTimer = Timer.scheduledTimer(withTimeInterval: 4, repeats: true) { [weak self] _ in
            self?.refreshFast()
        }
        slowTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            self?.refreshSlow()
        }
    }

    deinit {
        if let hk = hotKeyRef { UnregisterEventHotKey(hk) }
        if let eh = hotKeyHandlerRef { RemoveEventHandler(eh) }
    }

    // ─────────────────────── 全局应急热键 ⌃⌥R ───────────────────────

    /// 使用 Carbon RegisterEventHotKey 注册系统级全局热键 ⌃⌥R：
    /// 无需辅助功能权限、ad-hoc 重签不失效、光标被隐藏或卡死时盲按即可触发。
    func registerEmergencyHotKey() {
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        let statusH = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, userData -> OSStatus in
                guard let userData = userData, let event = event else { return noErr }
                var hkID = EventHotKeyID()
                let err = GetEventParameter(
                    event,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &hkID
                )
                if err == noErr && hkID.id == 1 {
                    let ctrl = Unmanaged<Controller>.fromOpaque(userData).takeUnretainedValue()
                    DispatchQueue.main.async { ctrl.emergencyRescueCursor() }
                }
                return noErr
            },
            1,
            &eventType,
            selfPtr,
            &hotKeyHandlerRef
        )
        guard statusH == noErr else { return }

        let hkID = EventHotKeyID(signature: 0x55434D4E, id: 1) // 'UCMN'
        let statusK = RegisterEventHotKey(
            UInt32(kVK_ANSI_R),
            UInt32(controlKey | optionKey),
            hkID,
            GetApplicationEventTarget(),
            0,
            &hotKeyRef
        )
        hotKeyRegistered = (statusK == noErr)
    }

    /// 强制解除鼠标关联锁 + 刷新主屏光标表面 + 重启卡死的 UniversalControl 释放 VHID filter
    @objc func emergencyRescueCursor() {
        forceRestoreCursor()
        quickReconnect(deep: false, rescueCursor: true)
    }

    func forceRestoreCursor() {
        CGAssociateMouseAndMouseCursorPosition(boolean_t(1))
        let mainID = CGMainDisplayID()
        CGDisplayShowCursor(mainID)
        NSCursor.unhide()
        NSCursor.arrow.set()
        let b = CGDisplayBounds(mainID)
        CGWarpMouseCursorPosition(CGPoint(x: b.midX, y: b.midY))
    }

    // ─────────────────────── 图标点击 ───────────────────────

    /// 这次点击该弹菜单还是该重连。抽出来是为了能断言，
    /// 分支写反的后果是「想重连却弹菜单」或者「想看状态却断了连接」。
    func wantsMenu(_ type: NSEvent.EventType?,
                   _ mods: NSEvent.ModifierFlags,
                   _ action: String) -> Bool {
        if type == .rightMouseUp { return true }
        if mods.contains(.control) || mods.contains(.option) { return true }
        return action != "restart"
    }

    /// 左键＝立刻重新握手（使用场景就是断连了才点它，不该还要两步）
    /// 右键 / ⌥ 点击 / 把配置改成 menu＝弹菜单
    @objc func handleStatusClick() {
        let e = NSApp.currentEvent
        if wantsMenu(e?.type, e?.modifierFlags ?? [], cfg.clickAction) {
            popMenu()
        } else {
            quickReconnect()
        }
    }

    /// 临时把菜单挂到 statusItem 上再 performClick，AppKit 就会按原生方式
    /// 把菜单弹在图标下方（含高亮、动画）。performClick 是同步的，返回时
    /// 菜单已经关掉，所以紧接着摘掉不会影响后续点击。
    func popMenu() {
        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    func setIcon(_ symbol: String, tip: String, dim: Bool?) {
        guard let b = statusItem.button else { return }
        b.image = NSImage(systemSymbolName: symbol, accessibilityDescription: "通用控制")
        b.image?.isTemplate = true
        b.toolTip = tip
        if let d = dim { b.appearsDisabled = d }
    }

    /// 重新握手：杀掉通用控制进程再拉起来，让 iPad 重新协商一次。
    /// deep=true 时先刷新 rapportd（修复 RPErrorDomain -6727 / 设备表失步）。
    ///
    /// 严格校验新 PID != 旧 PID，绝不假报成功。
    func quickReconnect(deep: Bool = false, rescueCursor: Bool = false) {
        guard !reconnecting else { return }
        reconnecting = true
        let tipBusy = rescueCursor
            ? "正在应急找回光标并重连…"
            : (deep ? "正在深度重置（rapportd + 通用控制）…" : "正在重新握手…")
        setIcon("arrow.triangle.2.circlepath", tip: tipBusy, dim: true)

        DispatchQueue.global(qos: .userInitiated).async {
            if deep {
                let (_, rp0) = run("/usr/bin/pgrep", ["-x", "rapportd"], timeout: 3)
                let rpid = rp0.split(separator: "\n").first.map(String.init) ?? ""
                if !rpid.isEmpty {
                    run("/bin/kill", ["-TERM", rpid], timeout: 3)
                    var rnew = ""
                    for _ in 0..<10 {
                        Thread.sleep(forTimeInterval: 0.3)
                        let (_, rp1) = run("/usr/bin/pgrep", ["-x", "rapportd"], timeout: 2)
                        let cand = rp1.split(separator: "\n").first.map(String.init) ?? ""
                        if !cand.isEmpty && cand != rpid { rnew = cand; break }
                    }
                    if rnew.isEmpty {
                        run("/bin/kill", ["-9", rpid], timeout: 3)
                    }
                    Thread.sleep(forTimeInterval: 1.2)
                }
            }

            let (_, pg0) = run("/usr/bin/pgrep", ["-f", kUCPattern], timeout: 3)
            let oldPid = pg0.split(separator: "\n").first.map(String.init) ?? ""

            if !oldPid.isEmpty {
                run("/bin/kill", ["-9", oldPid], timeout: 3)
                if rescueCursor {
                    Thread.sleep(forTimeInterval: 0.25)
                    DispatchQueue.main.async { self.forceRestoreCursor() }
                }
            }

            var newPid = ""
            for _ in 0..<12 {
                Thread.sleep(forTimeInterval: 0.3)
                let (_, pg1) = run("/usr/bin/pgrep", ["-f", kUCPattern], timeout: 2)
                let cand = pg1.split(separator: "\n").first.map(String.init) ?? ""
                if !cand.isEmpty && cand != oldPid { newPid = cand; break }
            }
            if newPid.isEmpty {
                run("/usr/bin/open", ["-a", kUCApp], timeout: 5)
                for _ in 0..<6 {
                    Thread.sleep(forTimeInterval: 0.3)
                    let (_, pg2) = run("/usr/bin/pgrep", ["-f", kUCPattern], timeout: 2)
                    let cand = pg2.split(separator: "\n").first.map(String.init) ?? ""
                    if !cand.isEmpty && cand != oldPid { newPid = cand; break }
                }
            }

            let ok = !newPid.isEmpty
            DispatchQueue.main.async {
                if rescueCursor { self.forceRestoreCursor() }
                self.reconnecting = false
                let f = DateFormatter(); f.dateFormat = "HH:mm:ss"
                let t = f.string(from: Date())
                if ok {
                    let label = rescueCursor ? "已应急找回光标" : (deep ? "深度重置完成" : "最近重连")
                    self.setIcon("keyboard", tip: "通用控制 · \(label) \(t) (pid \(newPid))", dim: false)
                } else {
                    self.setIcon("exclamationmark.triangle", tip: "通用控制 · 重连失败 \(t)（请检查系统设置）", dim: false)
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { self.refreshFast() }
            }
        }
    }

    @objc func toggleClickAction() {
        cfg.clickAction = (cfg.clickAction == "restart") ? "menu" : "restart"
        saveCfgKey("click_action", cfg.clickAction)
        rebuild(force: true)
    }

    @objc func toggleKeepalive() {
        let targetOn = !state.keepaliveOn
        try? FileManager.default.createDirectory(atPath: cfgDir, withIntermediateDirectories: true)
        if targetOn {
            try? FileManager.default.removeItem(atPath: keepaliveOffFile)
        } else {
            FileManager.default.createFile(atPath: keepaliveOffFile, contents: nil)
        }
        state.keepaliveOn = targetOn
        rebuild(force: true)
    }

    func menuWillOpen(_ menu: NSMenu) {
        menuOpen = true
        openCount += 1
        rebuild()
        refreshShareState()
    }

    func menuDidClose(_ menu: NSMenu) {
        menuOpen = false
        // 展开期间后台刷新不重建菜单，这里补一次（没变化会自己跳过）
        rebuild()
    }

    /// 便宜：进程、账本时间、排列差异
    ///
    /// 注意：NSScreen 不是线程安全的，必须在主线程取。所以
    /// diffArrangement()（内部用 NSScreen.screens 拿显示器名字）
    /// 放在回到主线程之后算，后台只做真正会阻塞的进程调用和文件 stat。
    func refreshFast() {
        if fastBusy { return }
        fastBusy = true
        DispatchQueue.global(qos: .userInitiated).async {
            let (_, pg) = run("/usr/bin/pgrep", ["-f", kUCPattern], timeout: 2)
            let pid = pg.split(separator: "\n").first.map(String.init) ?? ""
            let estab = queryEstabCount(pid)
            let kaOn = !FileManager.default.fileExists(atPath: keepaliveOffFile)

            var ledger: Date?
            let byhost = (home as NSString).appendingPathComponent("Library/Preferences/ByHost")
            if let files = try? FileManager.default.contentsOfDirectory(atPath: byhost) {
                for f in files where f.hasPrefix("com.apple.universalcontrol.") && f.hasSuffix(".plist") {
                    let p = (byhost as NSString).appendingPathComponent(f)
                    if let a = try? FileManager.default.attributesOfItem(atPath: p),
                       let d = a[.modificationDate] as? Date {
                        if ledger == nil || d > ledger! { ledger = d }
                    }
                }
            }


            DispatchQueue.main.async {
                self.state.pid = pid
                self.state.estabCount = estab
                self.state.keepaliveOn = kaOn
                self.state.ledger = ledger
                self.state.arrange = diffArrangement()   // 主线程，NSScreen 安全
                self.fastBusy = false
                if !self.menuOpen { self.rebuild() }
            }
        }
    }

    /// 慢：system_profiler / shortcuts 列表
    func refreshSlow() {
        if slowBusy { return }
        slowBusy = true
        let cfgSnapshot = cfg

        DispatchQueue.global(qos: .utility).async {
            var ipad = ""
            let (_, bt) = run("/usr/sbin/system_profiler", ["SPBluetoothDataType"], timeout: 12)
            for line in bt.split(separator: "\n") {
                let t = line.trimmingCharacters(in: .whitespaces)
                if t.hasSuffix(":") && t.contains("iPad") { ipad = String(t.dropLast()); break }
            }

            var names = Set<String>()
            if !cfgSnapshot.shortcutOn.isEmpty || !cfgSnapshot.shortcutOff.isEmpty || !cfgSnapshot.shortcutState.isEmpty {
                let (_, lst) = run("/usr/bin/shortcuts", ["list"], timeout: 10)
                for line in lst.split(separator: "\n") {
                    names.insert(line.trimmingCharacters(in: .whitespaces))
                }
            }

            DispatchQueue.main.async {
                self.state.ipad = ipad
                self.state.shortcuts = names
                self.slowBusy = false
                if !self.menuOpen { self.rebuild() }
            }
        }
    }

    /// 共享键鼠的当前状态
    ///
    /// 只能靠「跑一个快捷指令、读它的输出」来查，而 `shortcuts run` 是有副作用的
    /// ——可能弹横幅、可能抢焦点。所以不放定时器里，改成打开菜单时才查一次。
    /// 菜单先用缓存值渲染，查到后如果变了再刷一次。
    func refreshShareState() {
        let name = cfg.shortcutState
        guard !name.isEmpty, state.shortcuts.contains(name) else { return }
        if shareBusy { return }
        shareBusy = true
        DispatchQueue.global(qos: .utility).async {
            let (_, out) = run("/usr/bin/shortcuts", ["run", name], timeout: 15)
            let v = out.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            var on: Int?
            if ["1", "true", "on", "yes", "开"].contains(v) { on = 1 }
            else if ["0", "false", "off", "no", "关"].contains(v) { on = 0 }
            DispatchQueue.main.async {
                self.state.shareOn = on
                self.shareBusy = false
                if !self.menuOpen { self.rebuild() }
            }
        }
    }

    // ─────────────────────── 菜单 ───────────────────────

    /// 把影响菜单外观的所有状态压成一个字符串。
    /// 每 4 秒无条件 removeAllItems 重建十几个菜单项，虽然不泄漏，
    /// 但会白白制造对象和两次 stat 系统调用，而且会让菜单有细微抖动。
    func stateSignature() -> String {
        var s = "\(state.pid)|\(state.estabCount)|\(state.keepaliveOn ? 1 : 0)|\(state.ipad)|\(state.shareOn.map(String.init) ?? "-")"
        s += "|" + state.shortcuts.sorted().joined(separator: ",")
        s += "|\(state.ledger?.timeIntervalSince1970 ?? 0)"
        s += "|\(state.arrange.hasSnapshot ? 1 : 0)"
        s += "|" + state.arrange.moved.joined(separator: ";")
        s += "|\(cfg.shortcutOn)|\(cfg.shortcutOff)|\(cfg.shortcutState)"
        s += "|\(cfg.clickAction)"
        s += "|\(FileManager.default.isExecutableFile(atPath: ucBin) ? 1 : 0)"
        return s
    }

    func rebuild(force: Bool = false) {
        let menu = self.menu
        let sig = stateSignature()
        if !force && sig == lastSig { return }
        lastSig = sig

        menu.removeAllItems()
        // 重连途中图标是同步箭头，别被这里的「未运行 / 未连 iPad」灰显盖掉
        let running = !state.pid.isEmpty
        if !reconnecting {
            statusItem.button?.appearsDisabled = !running || state.estabCount < 4
            if !running {
                statusItem.button?.toolTip = "通用控制（未运行）· 单击重连，右键菜单，全局 ⌃⌥R 找回光标"
            } else if state.estabCount >= 4 {
                statusItem.button?.toolTip = "通用控制（已连 iPad · \(state.estabCount) 条流）· 单击重连，右键菜单，全局 ⌃⌥R 找回光标"
            } else {
                statusItem.button?.toolTip = "通用控制（未连 iPad · \(state.estabCount)/4 流）· 单击重连，右键菜单，全局 ⌃⌥R 找回光标"
            }
        }

        let statusLine: String
        if !running {
            statusLine = "通用控制：未运行"
        } else if state.estabCount >= 4 {
            statusLine = "通用控制：已连 iPad（\(state.estabCount) 条流）"
        } else {
            statusLine = "通用控制：运行中（未连 iPad · \(state.estabCount)/4 流）"
        }
        menu.addItem(disabled(statusLine))
        menu.addItem(disabled(state.ipad.isEmpty ? "已配对设备：未发现" : "已配对设备：\(state.ipad)"))
        if let l = state.ledger {
            let f = DateFormatter(); f.dateFormat = "HH:mm:ss"
            menu.addItem(disabled("最近连接事件：\(f.string(from: l))"))
        }

        // ── 显示器排列 ──
        menu.addItem(.separator())
        menu.addItem(disabled("显示器排列"))

        let d = state.arrange
        if !d.hasSnapshot {
            menu.addItem(disabled("  尚未保存快照"))
        } else if d.count == 0 {
            menu.addItem(disabled("  ✓ 与快照一致"))
        } else {
            menu.addItem(disabled("  ⚠ \(d.count) 台位置与快照不同"))
            for line in d.moved.prefix(3) {
                menu.addItem(disabled("     \(line)"))
            }
        }

        let restore = NSMenuItem(title: "  还原排列", action: #selector(doRestoreArrangement), keyEquivalent: "")
        restore.target = self
        restore.isEnabled = d.hasSnapshot && FileManager.default.isExecutableFile(atPath: ucBin)
        menu.addItem(restore)

        let save = NSMenuItem(title: "  保存当前排列为快照", action: #selector(doSaveArrangement), keyEquivalent: "")
        save.target = self
        save.isEnabled = FileManager.default.isExecutableFile(atPath: ucBin)
        menu.addItem(save)

        // iPad 的逻辑位置改不了，只能看。点开把 uc ipad 的输出摆出来。
        // 以前这里是个「保存与还原一并处理」的勾选项，已经删了：
        // 写回通用控制配置既不改位置，又会重启进程把位置重置掉。
        let ipadItem = NSMenuItem(title: "  iPad 位置（只读）…", action: #selector(showIPadPosition), keyEquivalent: "")
        ipadItem.target = self
        ipadItem.isEnabled = FileManager.default.isExecutableFile(atPath: ucBin)
        menu.addItem(ipadItem)

        // ── 通用控制 ──
        menu.addItem(.separator())

        let re = NSMenuItem(title: "重新握手（重启通用控制）", action: #selector(doRestart), keyEquivalent: "r")
        re.target = self
        menu.addItem(re)

        let rescue = NSMenuItem(title: "应急找回光标并重连（全局 ⌃⌥R）", action: #selector(emergencyRescueCursor), keyEquivalent: "")
        rescue.target = self
        menu.addItem(rescue)

        let deepRe = NSMenuItem(title: "深度重置（含 rapportd · 修 -6727）", action: #selector(doDeepRestart), keyEquivalent: "R")
        deepRe.keyEquivalentModifierMask = [.command, .shift]
        deepRe.target = self
        menu.addItem(deepRe)

        let rfItem = NSMenuItem(title: "射频与链路快照…", action: #selector(showRFReport), keyEquivalent: "")
        rfItem.target = self
        rfItem.isEnabled = FileManager.default.isExecutableFile(atPath: ucBin)
        menu.addItem(rfItem)

        let kaItem = NSMenuItem(title: "激进保活（5s 断连秒级自愈）",
                                action: #selector(toggleKeepalive), keyEquivalent: "")
        kaItem.target = self
        kaItem.state = state.keepaliveOn ? .on : .off
        menu.addItem(kaItem)

        // 单击图标的行为：默认直接重连，关掉之后单击就只是弹菜单
        let clickItem = NSMenuItem(title: "单击图标直接重连",
                                   action: #selector(toggleClickAction), keyEquivalent: "")
        clickItem.target = self
        clickItem.state = (cfg.clickAction == "restart") ? .on : .off
        menu.addItem(clickItem)
        menu.addItem(disabled("  右键或 ⌥ 点击图标，随时打开这个菜单"))

        let shareItem = NSMenuItem(title: "共享键鼠", action: nil, keyEquivalent: "")
        let sub = NSMenu()
        if !cfg.shortcutOn.isEmpty || !cfg.shortcutOff.isEmpty || !cfg.shortcutState.isEmpty {
            if let on = state.shareOn {
                sub.addItem(disabled(on == 1 ? "当前：已开启" : "当前：已关闭"))
                sub.addItem(.separator())
            }
            addShortcutItem("开启", cfg.shortcutOn, #selector(doShareOn), to: sub)
            addShortcutItem("关闭", cfg.shortcutOff, #selector(doShareOff), to: sub)
            sub.addItem(.separator())
            let rc = NSMenuItem(title: "重新配置…", action: #selector(showShortcutHelp), keyEquivalent: "")
            rc.target = self
            sub.addItem(rc)
        } else {
            let hint = NSMenuItem(title: "尚未配置快捷指令…", action: #selector(showShortcutHelp), keyEquivalent: "")
            hint.target = self
            sub.addItem(hint)
        }
        shareItem.submenu = sub
        menu.addItem(shareItem)

        let mouse = NSMenuItem(title: "鼠标手感排查…", action: #selector(showMouseHelp), keyEquivalent: "")
        mouse.target = self
        menu.addItem(mouse)

        let st = NSMenuItem(title: "打开通用控制设置", action: #selector(doOpenSettings), keyEquivalent: ",")
        st.target = self
        menu.addItem(st)

        menu.addItem(.separator())
        let rf = NSMenuItem(title: "刷新", action: #selector(doRefresh), keyEquivalent: "")
        rf.target = self
        menu.addItem(rf)
        let q = NSMenuItem(title: "退出", action: #selector(doQuit), keyEquivalent: "q")
        q.target = self
        menu.addItem(q)
    }

    func disabled(_ title: String) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        i.isEnabled = false
        return i
    }

    func addShortcutItem(_ title: String, _ name: String, _ sel: Selector, to menu: NSMenu) {
        guard !name.isEmpty else { return }
        let exists = state.shortcuts.contains(name)
        let it = NSMenuItem(title: exists ? title : "\(title)（未找到「\(name)」）",
                            action: exists ? sel : nil, keyEquivalent: "")
        it.target = self
        it.isEnabled = exists
        menu.addItem(it)
    }

    // ─────────────────────── 动作 ───────────────────────

    @objc func doRestoreArrangement() {
        DispatchQueue.global().async {
            run(ucBin, ["arrange", "apply"], timeout: 30)
            DispatchQueue.main.async { self.refreshFast() }
        }
    }

    @objc func doSaveArrangement() {
        DispatchQueue.global().async {
            run(ucBin, ["arrange", "save"], timeout: 15)
            DispatchQueue.main.async { self.refreshFast() }
        }
    }

    /// iPad 的位置在 WindowServer 的显示配置里，没有 displayID，改不了。
    /// 这里只把 `uc ipad` 的输出原样摆出来，让用户知道它现在被系统放在哪。
    @objc func showIPadPosition() {
        DispatchQueue.global().async {
            let (_, out) = run(ucBin, ["ipad"], timeout: 15)
            let text = out.trimmingCharacters(in: .whitespacesAndNewlines)
            DispatchQueue.main.async {
                let a = NSAlert()
                a.messageText = "iPad 的逻辑位置"
                a.informativeText = text.isEmpty ? "没读到数据。可以在终端执行 uc ipad 看详细原因。" : text
                a.addButton(withTitle: "知道了")
                a.addButton(withTitle: "打开显示器设置")
                if a.runModal() == .alertSecondButtonReturn {
                    NSWorkspace.shared.open(URL(string: kSettingsURL)!)
                }
            }
        }
    }

    /// 菜单项「重新握手」和图标左键走同一条链路，行为与反馈保持一致
    @objc func doRestart() { quickReconnect(deep: false) }
    @objc func doDeepRestart() { quickReconnect(deep: true) }

    @objc func showRFReport() {
        DispatchQueue.global(qos: .userInitiated).async {
            let (_, out) = run(ucBin, ["rf"], timeout: 25)
            let text = out.trimmingCharacters(in: .whitespacesAndNewlines)
            DispatchQueue.main.async {
                let a = NSAlert()
                a.messageText = "射频与链路快照"
                a.informativeText = text.isEmpty ? "采集失败，请在终端执行 uc rf 查看。" : text
                a.addButton(withTitle: "知道了")
                a.addButton(withTitle: "复制成文本")
                if a.runModal() == .alertSecondButtonReturn {
                    let pb = NSPasteboard.general
                    pb.clearContents()
                    pb.setString(a.informativeText, forType: .string)
                }
            }
        }
    }

    func runShortcut(_ name: String) {
        guard !name.isEmpty else { return }
        DispatchQueue.global().async {
            run("/usr/bin/shortcuts", ["run", name], timeout: 30)
            DispatchQueue.main.async { self.refreshShareState() }
        }
    }

    @objc func doShareOn() { runShortcut(cfg.shortcutOn) }
    @objc func doShareOff() { runShortcut(cfg.shortcutOff) }
    @objc func doRefresh() {
        cfg = loadCfg()
        refreshFast()
        refreshSlow()
        refreshShareState()
    }
    @objc func doQuit() { NSApp.terminate(nil) }

    /// 通用控制下，鼠标在 iPad 上的手感不由 Mac 决定。
    /// Mac 只负责转发事件，怎么解释是 iPadOS 的事 —— 所以得去 iPad 上调。
    /// 苹果把这几项散在三个地方，按顺序走一遍。
    @objc func showMouseHelp() {
        // 进程内直接读系统偏好，不在主线程 fork 外部进程
        let rawNat = CFPreferencesCopyAppValue("com.apple.swipescrolldirection" as CFString,
                                               kCFPreferencesAnyApplication)
        let macNatural: String
        if let b = rawNat as? Bool {
            macNatural = b ? "开启" : "关闭"
        } else if let n = rawNat as? NSNumber {
            macNatural = (n.intValue != 0) ? "开启" : "关闭"
        } else {
            macNatural = "开启（默认）"
        }

        let a = NSAlert()
        a.messageText = "iPad 上的鼠标手感由 iPad 自己决定"
        a.informativeText = """
        Mac 只负责把指针和滚动事件转发过去，改 Mac 这边的设置不影响 iPad。
        当前 Mac 的「自然滚动」：\(macNatural)

        苹果把鼠标设置散在三个地方，按这个顺序走一遍：

        ① 设置 → 通用 → 触控板与鼠标
           自然滚动：和上面 Mac 的值保持一致，不一致就会反向。
           实测 Mac 开着自然滚动时，iPad 要关掉才是同一方向。

        ② 设置 → 无障碍（旧版叫「辅助功能」）→ 指针控制
           · 滚动速度 ← 最容易漏的一项，默认只有滑条的 1/3，
             拉到最右边，滚一格才真的走得动
           · 跟踪速度：拉到最快
           · 指针加速度：关掉，开着时滚轮会一顿一顿
           · 指针动画：关掉，光标就不会被 App 图标吸进去

        ③ 设置 → 无障碍 → 触控 → 辅助触控 → 指针设备
           · 追踪灵敏度：② 调完还嫌慢的话，这里能再快一档
           · 设备 → 点开你的鼠标 → 自定义按钮
             （可绑截屏、通知中心、控制中心、快捷指令）

        ④ 还是不顺就换触控板
           滚轮是离散步进，iPadOS 不做插值；
           触控板走的是手势，iPadOS 按原生方式处理。

        App Store 上没有能改这件事的软件：iPadOS 不开放系统级输入拦截，
        第三方 App 只能处理自己窗口里的输入，改不了全系统的鼠标行为。
        """
        a.addButton(withTitle: "知道了")
        a.addButton(withTitle: "复制成文本")
        if a.runModal() == .alertSecondButtonReturn {
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setString(a.informativeText, forType: .string)
        }
    }

    @objc func doOpenSettings() {        if let u = URL(string: kSettingsURL) { NSWorkspace.shared.open(u) }
    }

    @objc func showShortcutHelp() {        let a = NSAlert()
        a.messageText = "需要先建两个快捷指令"
        a.informativeText = """
        系统只通过 App Intent 暴露「共享键盘和鼠标」开关，没有别的调用方式。
        在「快捷指令」App 里新建两个快捷指令：

          1. 搜索「共享键盘和鼠标」，添加该动作，设为「开」，命名为：打开共享键鼠
          2. 再建一个，设为「关」，命名为：关闭共享键鼠

        然后执行：
          ~/Applications/UCMenu.app/Contents/MacOS/UCMenu shortcuts 打开共享键鼠 关闭共享键鼠
        """
        a.addButton(withTitle: "知道了")
        a.addButton(withTitle: "打开快捷指令")
        if a.runModal() == .alertSecondButtonReturn {
            if let u = URL(string: "shortcuts://") { NSWorkspace.shared.open(u) }
        }
    }
}

// ─────────────────────────── 入口 ───────────────────────────

/// 不开窗口，直接把菜单要显示的内容打出来，方便排查
func dumpState() {
    let (_, pg) = run("/usr/bin/pgrep", ["-f", kUCPattern], timeout: 3)
    let pid = pg.split(separator: "\n").first.map(String.init) ?? ""
    let estab = queryEstabCount(pid)
    let kaOn = !FileManager.default.fileExists(atPath: keepaliveOffFile)
    if pid.isEmpty {
        print("通用控制：未运行")
    } else if estab >= 4 {
        print("通用控制：已连 iPad (pid \(pid) · \(estab) 条流)")
    } else {
        print("通用控制：运行中，未连 iPad (pid \(pid) · \(estab)/4 流)")
    }
    print("激进保活：\(kaOn ? "开启（5s 轮询）" : "已关闭")")

    let byhost = (home as NSString).appendingPathComponent("Library/Preferences/ByHost")
    var ledger: Date?
    if let files = try? FileManager.default.contentsOfDirectory(atPath: byhost) {
        for f in files where f.hasPrefix("com.apple.universalcontrol.") && f.hasSuffix(".plist") {
            let p = (byhost as NSString).appendingPathComponent(f)
            if let a = try? FileManager.default.attributesOfItem(atPath: p),
               let d = a[.modificationDate] as? Date {
                if ledger == nil || d > ledger! { ledger = d }
            }
        }
    }
    let lf = DateFormatter(); lf.dateFormat = "MM-dd HH:mm:ss"
    print("最近连接事件：\(ledger.map { lf.string(from: $0) } ?? "无")")

    print("")
    print("显示器排列")
    let d = diffArrangement()
    if !d.hasSnapshot {
        print("  尚未保存快照（\(arrangeFile)）")
    } else if d.count == 0 {
        print("  ✓ 与快照一致")
    } else {
        print("  ⚠ \(d.count) 台位置与快照不同")
        for l in d.moved { print("     \(l)") }
    }

    // 逐台列出当前与快照，便于核对
    let cur = currentRows(), snap = snapshotRows()
    for (u, c) in cur.sorted(by: { $0.value.x < $1.value.x }) {
        let s = snap[u].map { "(\($0.x),\($0.y))" } ?? "无快照"
        print("  \(u)  \(c.name)  当前(\(c.x),\(c.y)) 快照\(s)")
    }

    print("")
    print("iPad 位置：只读，用 uc ipad 查看（命令行改不了）")
    let clickDesc = (loadCfg().clickAction == "restart") ? "直接重连（右键弹菜单）" : "打开菜单"
    print("单击图标：\(clickDesc)")
    print("全局应急键：⌃⌥R（强制找回光标 + 重连通用控制）")
    print("uc 可执行：\(FileManager.default.isExecutableFile(atPath: ucBin) ? ucBin : "找不到")")
}

@main
struct UCMenuMain {
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)

        let args = CommandLine.arguments
        if args.count >= 2 && args[1] == "shortcuts" {
            if args.count >= 3 { saveCfgKey("shortcut_on", args[2]) }
            if args.count >= 4 { saveCfgKey("shortcut_off", args[3]) }
            if args.count >= 5 { saveCfgKey("shortcut_state", args[4]) }
            print("已写入 \(cfgFile)")
            exit(0)
        }
        if args.count >= 2 && args[1] == "dump" {
            dumpState()
            exit(0)
        }

        // 自检：验证「临时挂菜单 + performClick」这条路真的能把菜单弹出来。
        // 弹不出来就是静默失效，光靠肉眼试点击很难判断是没弹还是弹歪了。
        // 全程有 6 秒兜底，不会挂住。
        if args.count >= 2 && args[1] == "selftest" {
            // 同一 bundle id 的第二个实例并存时，performClick 弹不出菜单。
            // 不提示的话自检会误报「菜单弹不出来」，排查方向全错。
            let (_, inst) = run("/usr/bin/pgrep", ["-f", "UCMenu.app/Contents/MacOS/UCMenu"], timeout: 2)
            let n = inst.split(separator: "\n").count
            if n > 1 {
                print("⚠ 有 \(n) 个 UCMenu 实例在跑，先全部退出再自检，否则菜单弹不出来")
            }

            let c = Controller(enableHotKey: true)
            print("全局热键注册（⌃⌥R）：\(c.hotKeyRegistered ? "成功" : "失败")")
            DispatchQueue.global().asyncAfter(deadline: .now() + 6) {
                print("selftest 超时（菜单没关掉）")
                exit(2)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                let cases: [(NSEvent.EventType?, NSEvent.ModifierFlags, String, Bool)] = [
                    (.leftMouseUp, [], "restart", false),
                    (.rightMouseUp, [], "restart", true),
                    (.leftMouseUp, [.option], "restart", true),
                    (.leftMouseUp, [.control], "restart", true),
                    (.leftMouseUp, [], "menu", true),
                ]
                var bad = 0
                for (t, m, a, want) in cases {
                    let got = c.wantsMenu(t, m, a)
                    if got != want {
                        bad += 1
                        print("  ✗ type=\(String(describing: t)) mods=\(m.rawValue) action=\(a) 期望\(want) 实际\(got)")
                    }
                }
                print("点击分支断言：\(bad == 0 ? "全部通过（\(cases.count) 条）" : "\(bad) 条失败")")

                // 菜单跟踪循环跑在 NSEventTrackingRunLoopMode 下，main queue 的
                // 块这时候不执行。要取样只能用挂到 common modes 的 Timer。
                let t = Timer(timeInterval: 0.9, repeats: false) { _ in
                    print("菜单展开中：menuOpen=\(c.menuOpen) items=\(c.menu.numberOfItems)")
                    c.menu.cancelTracking()
                }
                RunLoop.main.add(t, forMode: .common)
                let before = c.openCount
                c.popMenu()
                let opened = c.openCount > before
                print("菜单已关闭：menuOpen=\(c.menuOpen) 本次弹出=\(opened ? "是" : "否")")
                exit(opened ? 0 : 3)
            }
            app.run()
            return
        }

        let controller = Controller()
        _ = controller
        app.run()
    }
}
