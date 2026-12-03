// PlayCard — a NetEase-style "now playing" card that sits on the macOS desktop.
// Reads the system Now Playing session through mediaremote-adapter (BSD-3-Clause),
// which runs inside /usr/bin/perl because macOS 15.4+ only lets Apple-signed
// processes talk to MediaRemote.

import AppKit
import CoreAudio
import ServiceManagement
import SwiftUI

// MARK: - Settings

enum Pref {
    static let d = UserDefaults.standard
    static var floating: Bool { get { d.bool(forKey: "floating") } set { d.set(newValue, forKey: "floating") } }
    static var showLyrics: Bool {
        get { d.object(forKey: "showLyrics") as? Bool ?? true }
        set { d.set(newValue, forKey: "showLyrics") }
    }
    static var hidden: Bool { get { d.bool(forKey: "hidden") } set { d.set(newValue, forKey: "hidden") } }
    /// A mode picked while NetEase was closed, to apply when it starts.
    static var dockPopup: Bool {
        get { d.object(forKey: "dockPopup") as? Bool ?? true }
        set { d.set(newValue, forKey: "dockPopup") }
    }
    /// Clicking NetEase's Dock icon while it's the active app hides it (like ⌘H).
    static var dockClickHide: Bool {
        get { d.object(forKey: "dockClickHide") as? Bool ?? true }
        set { d.set(newValue, forKey: "dockClickHide") }
    }
    static var modePending: Bool { get { d.bool(forKey: "modePending") } set { d.set(newValue, forKey: "modePending") } }
    /// Last play mode PlayCard set in NetEase (NetEase can't report it).
    static var mode: PlayMode? {
        get { (d.object(forKey: "playMode") as? Int).flatMap(PlayMode.init(rawValue:)) }
        set { if let m = newValue { d.set(m.rawValue, forKey: "playMode") } else { d.removeObject(forKey: "playMode") } }
    }
    static var origin: NSPoint? {
        get {
            guard let a = d.array(forKey: "origin") as? [Double], a.count == 2 else { return nil }
            return NSPoint(x: a[0], y: a[1])
        }
        set {
            if let p = newValue { d.set([p.x, p.y], forKey: "origin") } else { d.removeObject(forKey: "origin") }
        }
    }
}

// MARK: - Adapter (perl + MediaRemoteAdapter.framework)

final class Adapter {
    private let script: String
    private let framework: String
    private var proc: Process?
    private var buffer = Data()
    private var stopped = false
    var onPayload: (([String: Any], Bool) -> Void)?

    init() {
        let res = Bundle.main.resourcePath ?? ""
        script = res + "/mediaremote-adapter.pl"
        framework = res + "/MediaRemoteAdapter.framework"
    }

    func start() {
        guard !stopped else { return }
        buffer = Data()
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        p.arguments = [script, framework, "stream", "--micros", "--debounce=60"]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        pipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            if !d.isEmpty { self?.consume(d) }
        }
        p.terminationHandler = { [weak self] _ in
            pipe.fileHandleForReading.readabilityHandler = nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self?.start() }
        }
        do { try p.run(); proc = p } catch {
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in self?.start() }
        }
    }

    func stop() {
        stopped = true
        proc?.terminationHandler = nil
        proc?.terminate()
    }

    // Runs on the pipe's background queue.
    private func consume(_ d: Data) {
        buffer.append(d)
        while let nl = buffer.firstIndex(of: 0x0A) {
            let line = buffer.subdata(in: buffer.startIndex..<nl)
            buffer = buffer.subdata(in: (nl + 1)..<buffer.endIndex)
            guard !line.isEmpty,
                  let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let payload = obj["payload"] as? [String: Any] else { continue }
            let diff = obj["diff"] as? Bool ?? false
            DispatchQueue.main.async { self.onPayload?(payload, diff) }
        }
    }

    func run(_ args: [String]) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        p.arguments = [script, framework] + args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try? p.run()
    }

    func send(_ command: Int) { run(["send", String(command)]) }

    /// One-shot full snapshot (nil when nothing is playing).
    func get(_ done: @escaping ([String: Any]?) -> Void) {
        DispatchQueue.global(qos: .utility).async { [script, framework] in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
            p.arguments = [script, framework, "get", "--micros"]
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = FileHandle.nullDevice
            var obj: [String: Any]?
            if (try? p.run()) != nil {
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                obj = (try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])) as? [String: Any]
            }
            DispatchQueue.main.async { done(obj) }
        }
    }
    func seek(seconds: Double) { run(["seek", String(Int64(max(0, seconds) * 1_000_000))]) }
}

// MARK: - Play mode & "like" through NetEase's own 控制 menu (Accessibility API)
//
// NetEase only exposes play/pause/next/previous/seek to macOS Now Playing, so the
// play mode and the like button drive its 控制 menu instead. Tested on NetEase 3.1.12:
//   循环播放 ▸ 关 = 顺序播放 · 循环播放 ▸ 全部 = 列表循环 · 循环播放 ▸ 单曲 = 单曲循环
//   随机播放 = 随机播放 (each sets the mode directly, none of them toggles)
// NetEase never shows a checkmark on these items, so the current mode can't be read
// back; PlayCard remembers the last mode it set.

enum PlayMode: Int, CaseIterable {
    case order, loopAll, loopOne, shuffle

    var label: String {
        switch self {
        case .order: return "顺序播放"
        case .loopAll: return "列表循环"
        case .loopOne: return "单曲循环"
        case .shuffle: return "随机播放"
        }
    }

    var symbol: String {
        switch self {
        case .order: return "list.bullet"
        case .loopAll: return "repeat"
        case .loopOne: return "repeat.1"
        case .shuffle: return "shuffle"
        }
    }

    /// The order the button cycles through.
    var next: PlayMode { PlayMode(rawValue: (rawValue + 1) % PlayMode.allCases.count)! }

    /// Path of the NetEase menu item that switches to this mode.
    var menuPath: [String] {
        switch self {
        case .order: return ["控制", "循环播放", "关"]
        case .loopAll: return ["控制", "循环播放", "全部"]
        case .loopOne: return ["控制", "循环播放", "单曲"]
        case .shuffle: return ["控制", "随机播放"]
        }
    }
}

final class NetEaseMenu {
    static let bundleID = "com.netease.163music"
    private let queue = DispatchQueue(label: "playcard.ax")
    private var dumped = false

    struct Item {
        let path: [String]
        let element: AXUIElement
        let checked: Bool
        var title: String { path.last ?? "" }
        var parent: String { path.count >= 2 ? path[path.count - 2] : "" }
    }

    struct Snapshot {
        var liked: Bool?
    }

    static var trusted: Bool { AXIsProcessTrusted() }

    static func requestTrust() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }

    static var running: Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty
    }

    private func attr(_ e: AXUIElement, _ name: String) -> AnyObject? {
        var v: AnyObject?
        return AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success ? v : nil
    }

    private func children(_ e: AXUIElement) -> [AXUIElement] {
        (attr(e, kAXChildrenAttribute) as? [AXUIElement]) ?? []
    }

    private func title(_ e: AXUIElement) -> String { (attr(e, kAXTitleAttribute) as? String) ?? "" }

    /// All menu items under NetEase's 控制 / Controls menu (falls back to every menu).
    private func scan() -> [Item] {
        guard Self.trusted,
              let pid = NSRunningApplication.runningApplications(withBundleIdentifier: Self.bundleID).first?.processIdentifier
        else { return [] }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.6)
        guard let barObj = attr(app, kAXMenuBarAttribute) else { return [] }
        let bar = barObj as! AXUIElement
        let top = children(bar)
        let controls = top.filter { ["控制", "Controls"].contains(title($0)) }
        var out: [Item] = []
        func walk(_ e: AXUIElement, _ path: [String], _ depth: Int) {
            guard depth < 5 else { return }
            for c in children(e) {
                let t = title(c)
                let p = t.isEmpty ? path : path + [t]
                if (attr(c, kAXRoleAttribute) as? String) == (kAXMenuItemRole as String), !t.isEmpty {
                    let mark = (attr(c, kAXMenuItemMarkCharAttribute) as? String) ?? ""
                    out.append(Item(path: p, element: c, checked: !mark.isEmpty))
                }
                walk(c, p, depth + 1)
            }
        }
        for m in (controls.isEmpty ? top : controls) { walk(m, [title(m)], 0) }
        if !dumped, !out.isEmpty { dumped = true; dump(out) }
        return out
    }

    private func dump(_ items: [Item]) {
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/PlayCard")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let text = items.map { "\($0.checked ? "✓" : " ") \($0.path.joined(separator: " ▸ "))" }.joined(separator: "\n")
        try? text.write(to: dir.appendingPathComponent("netease-menu.txt"), atomically: true, encoding: .utf8)
    }

    private func find(_ items: [Item], _ titles: [String], parent: [String]? = nil) -> Item? {
        items.first { titles.contains($0.title) && (parent == nil || parent!.contains($0.parent)) }
    }

    private func read(_ items: [Item]) -> Snapshot {
        var s = Snapshot()
        if find(items, ["取消喜欢", "Dislike"]) != nil { s.liked = true }
        else if find(items, ["喜欢歌曲", "Like"]) != nil { s.liked = false }
        return s
    }

    private func press(_ item: Item?) -> Bool {
        guard let item else { return false }
        return AXUIElementPerformAction(item.element, kAXPressAction as CFString) == .success
    }

    func refresh(_ done: @escaping (Snapshot) -> Void) {
        queue.async {
            let s = self.read(self.scan())
            DispatchQueue.main.async { done(s) }
        }
    }

    /// After launch: wait until NetEase's 控制 menu (with 播放/暂停) is available.
    func waitUntilReady(timeout: TimeInterval, _ done: @escaping (Bool) -> Void) {
        queue.async {
            let deadline = Date().addingTimeInterval(timeout)
            var ready = false
            while Date() < deadline {
                if self.find(self.scan(), ["播放", "暂停", "Play", "Pause"], parent: ["控制", "Controls"]) != nil { ready = true; break }
                Thread.sleep(forTimeInterval: 0.4)
            }
            DispatchQueue.main.async { done(ready) }
        }
    }

    /// Presses the first menu item whose path matches one of `paths`.
    func press(anyOf paths: [[String]], _ done: @escaping (Bool) -> Void) {
        queue.async {
            let items = self.scan()
            let item = paths.lazy.compactMap { p in items.first { $0.path == p } }.first
            let ok = self.press(item)
            DispatchQueue.main.async { done(ok) }
        }
    }

    /// Play or pause for sure. After a play-mode change NetEase's own play/pause flag
    /// can be wrong (menu says 播放 while audio is playing). If only the opposite item
    /// is there, press it first so NetEase resyncs, then press the one we want.
    func setPlaying(_ play: Bool, _ done: @escaping (Bool) -> Void) {
        queue.async {
            let want = play ? ["播放", "Play"] : ["暂停", "Pause"]
            let other = play ? ["暂停", "Pause"] : ["播放", "Play"]
            var items = self.scan()
            var ok = self.press(self.find(items, want, parent: ["控制", "Controls"]))
            // Right after a pause/play NetEase takes ~1 s to relabel its menu item;
            // give it time before treating the menu as out of sync.
            var waited = 0.0
            while !ok, waited < 1.5 {
                Thread.sleep(forTimeInterval: 0.15)
                waited += 0.15
                items = self.scan()
                if let item = self.find(items, want, parent: ["控制", "Controls"]) { ok = self.press(item) }
            }
            if !ok, self.press(self.find(items, other, parent: ["控制", "Controls"])) {
                for _ in 0..<6 {
                    Thread.sleep(forTimeInterval: 0.25)
                    items = self.scan()
                    if let item = self.find(items, want, parent: ["控制", "Controls"]) { ok = self.press(item); break }
                }
            }
            DispatchQueue.main.async { done(ok) }
        }
    }

    func setMode(_ mode: PlayMode, _ done: @escaping (Bool) -> Void) {
        queue.async {
            let items = self.scan()
            let ok = self.press(items.first { $0.path == mode.menuPath })
            DispatchQueue.main.async { done(ok) }
        }
    }

    // MARK: Debug channel
    // swift -e 'import Foundation; DistributedNotificationCenter.default().postNotificationName(.init("local.playcard.debug"), object: "tree", userInfo: nil, deliverImmediately: true)'
    // Commands: tree | menuopen | press:控制▸循环播放▸单曲 . Output: ~/Library/Logs/PlayCard/debug.txt

    func debug(_ cmd: String) {
        queue.async {
            var out = "# \(cmd)  @ \(Date())\ntrusted=\(Self.trusted) running=\(Self.running)\n"
            guard let pid = NSRunningApplication.runningApplications(withBundleIdentifier: Self.bundleID).first?.processIdentifier else {
                self.writeDebug(out + "no NetEase process\n"); return
            }
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, 1.5)
            if cmd == "tree" {
                // Ask Chromium/CEF to build its accessibility tree.
                AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
                AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
                Thread.sleep(forTimeInterval: 1.0)
                var count = 0
                func line(_ e: AXUIElement, _ depth: Int) {
                    guard depth < 40, count < 6000 else { return }
                    count += 1
                    let role = (self.attr(e, kAXRoleAttribute) as? String) ?? "?"
                    var bits: [String] = [role]
                    for a in [kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXHelpAttribute, kAXIdentifierAttribute, "AXDOMClassList"] {
                        if let v = self.attr(e, a) {
                            let s = "\(v)".replacingOccurrences(of: "\n", with: " ")
                            if !s.isEmpty, s != "()" { bits.append("\(a.replacingOccurrences(of: "AX", with: ""))=\(s.prefix(80))") }
                        }
                    }
                    if let v = self.attr(e, kAXValueAttribute) { bits.append("value=\("\(v)".prefix(40))") }
                    out += String(repeating: "  ", count: depth) + bits.joined(separator: " | ") + "\n"
                    for c in self.children(e) { line(c, depth + 1) }
                }
                for w in (self.attr(app, kAXWindowsAttribute) as? [AXUIElement]) ?? [] { line(w, 0) }
                out += "nodes=\(count)\n"
            } else if cmd == "menuopen" {
                if let barObj = self.attr(app, kAXMenuBarAttribute) {
                    let bar = barObj as! AXUIElement
                    if let ctl = self.children(bar).first(where: { self.title($0) == "控制" }) {
                        let r = AXUIElementPerformAction(ctl, kAXPressAction as CFString)
                        out += "open=\(r.rawValue)\n"
                        Thread.sleep(forTimeInterval: 0.4)
                        func walk(_ e: AXUIElement, _ path: String, _ d: Int) {
                            guard d < 5 else { return }
                            for c in self.children(e) {
                                let t = self.title(c)
                                let mark = (self.attr(c, kAXMenuItemMarkCharAttribute) as? String) ?? ""
                                if !t.isEmpty { out += "[\(mark)] \(path)▸\(t)\n" }
                                walk(c, t.isEmpty ? path : path + "▸" + t, d + 1)
                            }
                        }
                        walk(ctl, "控制", 0)
                        if let menu = self.children(ctl).first {
                            out += "cancel=\(AXUIElementPerformAction(menu, kAXCancelAction as CFString).rawValue)\n"
                        }
                    }
                }
            } else if cmd == "submenu" {
                // Open 控制, then the 循环播放 submenu, read marks, close.
                if let barObj = self.attr(app, kAXMenuBarAttribute) {
                    let bar = barObj as! AXUIElement
                    if let ctl = self.children(bar).first(where: { self.title($0) == "控制" }), let menu = self.children(ctl).first {
                        out += "open=\(AXUIElementPerformAction(ctl, kAXPressAction as CFString).rawValue)\n"
                        Thread.sleep(forTimeInterval: 0.35)
                        for item in self.children(menu) where ["循环播放", "随机播放"].contains(self.title(item)) {
                            let mark = (self.attr(item, kAXMenuItemMarkCharAttribute) as? String) ?? ""
                            out += "[\(mark)] \(self.title(item))\n"
                            if let sub = self.children(item).first {
                                // Hovering/selecting opens the submenu.
                                AXUIElementSetAttributeValue(item, kAXSelectedAttribute as CFString, kCFBooleanTrue)
                                out += "  showmenu=\(AXUIElementPerformAction(item, "AXShowMenu" as CFString).rawValue)\n"
                                Thread.sleep(forTimeInterval: 0.35)
                                for s in self.children(sub) {
                                    let m = (self.attr(s, kAXMenuItemMarkCharAttribute) as? String) ?? ""
                                    out += "  [\(m)] \(self.title(s)) enabled=\(self.attr(s, kAXEnabledAttribute) as? Bool ?? true)\n"
                                }
                            }
                        }
                        out += "cancel=\(AXUIElementPerformAction(menu, kAXCancelAction as CFString).rawValue)\n"
                    }
                }
            } else if cmd == "attrs" {
                var names: CFArray?
                AXUIElementCopyAttributeNames(app, &names)
                out += "app attrs: \((names as? [String]) ?? [])\n"
                out += "manualAX=\(AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue).rawValue) enhancedUI=\(AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue).rawValue)\n"
                for w in (self.attr(app, kAXWindowsAttribute) as? [AXUIElement]) ?? [] {
                    var wn: CFArray?
                    AXUIElementCopyAttributeNames(w, &wn)
                    out += "window title=\(self.title(w)) minimized=\(self.attr(w, kAXMinimizedAttribute) ?? "-" as AnyObject) attrs=\((wn as? [String]) ?? [])\n"
                }
                if let fr = self.attr(app, "AXFunctionRowTopLevelElements") as? [AXUIElement] {
                    out += "function row elements: \(fr.count)\n"
                    func walk(_ e: AXUIElement, _ d: Int) {
                        guard d < 8 else { return }
                        let role = (self.attr(e, kAXRoleAttribute) as? String) ?? "?"
                        let desc = (self.attr(e, kAXDescriptionAttribute) as? String) ?? ""
                        let ident = (self.attr(e, kAXIdentifierAttribute) as? String) ?? ""
                        let val = self.attr(e, kAXValueAttribute).map { "\($0)" } ?? ""
                        let sel = self.attr(e, kAXSelectedAttribute).map { "\($0)" } ?? ""
                        out += String(repeating: "  ", count: d) + "\(role) t=\(self.title(e)) d=\(desc) id=\(ident) v=\(val) sel=\(sel)\n"
                        for c in self.children(e) { walk(c, d + 1) }
                    }
                    for e in fr { walk(e, 1) }
                } else {
                    out += "no function row\n"
                }
            } else if cmd.hasPrefix("find") {
                // Look for where NetEase persists its play mode.
                let base = FileManager.default.homeDirectoryForCurrentUser.path + "/Library/Containers/com.netease.163music/Data"
                let needles = ["playMode", "playingMode", "play_mode", "PlayMode", "repeatMode", "playModeOption", "loopMode"].map { Data($0.utf8) }
                guard let en = FileManager.default.enumerator(atPath: base) else { self.writeDebug(out + "cannot enumerate \(base)\n"); return }
                var files = 0
                var hits = 0
                while let rel = en.nextObject() as? String, files < 30000 {
                    let path = base + "/" + rel
                    guard let a = try? FileManager.default.attributesOfItem(atPath: path),
                          (a[.type] as? FileAttributeType) == .typeRegular else { continue }
                    files += 1
                    let size = (a[.size] as? NSNumber)?.intValue ?? 0
                    guard size > 0, size < 30_000_000, let d = FileManager.default.contents(atPath: path) else { continue }
                    for n in needles {
                        var ranges: [Range<Data.Index>] = []
                        var from = d.startIndex
                        while let r = d.range(of: n, in: from..<d.endIndex) { ranges.append(r); from = r.upperBound; if ranges.count > 2000 { break } }
                        guard let last = ranges.last else { continue }
                        hits += 1
                        let lo = max(d.startIndex, last.lowerBound - 40), hi = min(d.endIndex, last.upperBound + 80)
                        let snip = String(decoding: d[lo..<hi].map { (32...126).contains($0) ? $0 : 46 }, as: UTF8.self)
                        out += "\(rel) size=\(size) mtime=\(a[.modificationDate] ?? "") n=\(ranges.count) key=\(String(decoding: n, as: UTF8.self))\n    …\(snip)\n"
                    }
                }
                out += "files=\(files) hits=\(hits)\n"
            } else if cmd.hasPrefix("press:") {
                let want = cmd.dropFirst(6).components(separatedBy: "▸")
                let items = self.scan()
                if let it = items.first(where: { $0.path == want }) {
                    out += "press=\(AXUIElementPerformAction(it.element, kAXPressAction as CFString).rawValue)\n"
                } else {
                    out += "not found. have: \(items.map { $0.path.joined(separator: "▸") })\n"
                }
            }
            self.writeDebug(out)
        }
    }

    private func writeDebug(_ s: String) {
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/PlayCard")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? s.write(to: dir.appendingPathComponent("debug.txt"), atomically: true, encoding: .utf8)
    }

    func toggleLike(_ done: @escaping (Bool, Snapshot) -> Void) {
        queue.async {
            let items = self.scan()
            let ok = self.press(self.find(items, ["取消喜欢", "Dislike"]) ?? self.find(items, ["喜欢歌曲", "Like"]))
            Thread.sleep(forTimeInterval: 0.35)
            let s = self.read(self.scan())
            DispatchQueue.main.async { done(ok, s) }
        }
    }
}

// MARK: - Is the player really making sound? (CoreAudio process objects, macOS 14+)
//
// NetEase sometimes keeps reporting a stale "paused"/"playing" state to Now Playing
// (e.g. right after switching to shuffle). Whether its process is actually sending
// audio to an output device is the ground truth for the play/pause button.

enum AudioMonitor {
    private static func prop<T>(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector, _ def: T) -> T {
        var addr = AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var v = def
        var size = UInt32(MemoryLayout<T>.size)
        return AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, &v) == noErr ? v : def
    }

    private static func bundleID(_ obj: AudioObjectID) -> String {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyBundleID, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var cf: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, &cf) == noErr, let cf else { return "" }
        return cf.takeRetainedValue() as String
    }

    /// nil when the app has no audio process object (unknown).
    static func isOutputting(_ bundle: String) -> Bool? {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        let sys = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(sys, &addr, 0, nil, &size) == noErr, size > 0 else { return nil }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(sys, &addr, 0, nil, &size, &ids) == noErr else { return nil }
        var found = false
        for id in ids where bundleID(id).hasPrefix(bundle) {
            found = true
            let running: UInt32 = prop(id, kAudioProcessPropertyIsRunningOutput, 0)
            if running != 0 { return true }
        }
        return found ? false : nil
    }
}

// MARK: - Model

func friendlyName(_ bundleID: String) -> String? {
    [
        "com.netease.163music": "网易云音乐",
        "com.tencent.QQMusicMac": "QQ音乐",
        "com.apple.Music": "Apple Music",
        "com.spotify.client": "Spotify",
        "com.apple.WebKit.GPU": "Safari",
    ][bundleID]
}

final class NowPlaying: ObservableObject {
    @Published var title: String?
    @Published var artist: String?
    @Published var album: String?
    @Published var artwork: NSImage?
    @Published var playing = false
    @Published var duration: Double = 0
    @Published var elapsed: Double = 0
    @Published var appName = ""
    @Published var appIcon: NSImage?
    @Published var lyricLine: String?
    @Published var mode: PlayMode?        // nil = unknown (no permission / player not running)
    @Published var liked: Bool?           // nil = unknown
    @Published var toast: String?
    var bundleID: String?

    /// Asks the adapter for a fresh full snapshot.
    var requestSnapshot: ((@escaping ([String: Any]?) -> Void) -> Void)?

    private var state: [String: Any] = [:]
    private var reportedPlaying = false
    private var audioPlaying: Bool?           // CoreAudio ground truth, nil = unknown
    // What the player reported or the user just tapped. A fresh belief wins for a
    // grace period (NetEase keeps its audio device running ~5-8 s after pausing);
    // after that, whether the app is really outputting audio wins.
    private var belief = false
    private var beliefChangedAt = Date.distantPast
    private var baseline = ""
    private var anchorTs: Double = 0          // timestamp of the report the clock is anchored to
    private var lastPayloadHadTiming = true
    private var resyncPending = false
    /// The player withdrew its Now Playing info but is still open (NetEase does this
    /// after a play-mode change until the next track): keep showing the last track.
    private(set) var isSticky = false
    private var baseElapsed: Double = 0
    private var baseTime: Double = 0
    private var rate: Double = 0
    private var artworkKey = ""
    private var trackKey = ""
    private var hdKey = ""                // track whose HD cover is currently shown
    // Last 20 covers in memory (least recently used dropped first).
    private var hdCache: [String: NSImage] = [:]
    private var hdOrder: [String] = []
    private func remember(_ key: String, _ img: NSImage) {
        hdCache[key] = img
        hdOrder.removeAll { $0 == key }
        hdOrder.append(key)
        while hdOrder.count > 20 { hdCache.removeValue(forKey: hdOrder.removeFirst()) }
    }
    private var toastTimer: Timer?
    private var lyrics: [(Double, String)] = []
    private var lyricKey = ""
    private var tick: Timer?

    init() {
        tick = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in self?.updateClock() }
    }

    func ingest(_ payload: [String: Any], diff: Bool) {
        lastPayloadHadTiming = !diff || payload["elapsedTimeMicros"] != nil || payload["timestampEpochMicros"] != nil
        var next = diff ? state : [:]
        for (k, v) in payload {
            if v is NSNull { next.removeValue(forKey: k) } else { next[k] = v }
        }
        state = next
        // Players briefly clear Now Playing while they rebuild it (NetEase does this
        // when the play mode changes). Keep showing the track and double-check first.
        if next["title"] as? String == nil, title != nil {
            scheduleResync()
            return
        }
        apply()
    }

    /// Full snapshot from `get` (periodic resync). Ignores empty results.
    func ingestSnapshot(_ snap: [String: Any]?) {
        guard var s = snap, let t = s["title"] as? String else { return }
        lastPayloadHadTiming = true
        if s["artworkData"] == nil, t == state["title"] as? String, let art = state["artworkData"] { s["artworkData"] = art }
        state = s
        apply()
    }

    private func scheduleResync() {
        guard !resyncPending else { return }
        resyncPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self else { return }
            guard let request = self.requestSnapshot else { self.resyncPending = false; self.apply(); return }
            request { snap in
                self.resyncPending = false
                if let snap, snap["title"] is String {
                    self.ingestSnapshot(snap)
                } else if self.state["title"] as? String != nil {
                    self.apply()
                } else if let bid = self.bundleID,
                          !NSRunningApplication.runningApplications(withBundleIdentifier: bid).isEmpty {
                    self.isSticky = true          // keep the card as it is
                } else {
                    self.apply()                  // player really stopped / quit
                }
            }
        }
    }

    /// Called ~every 0.75 s with whether the source app is really outputting audio.
    func setAudioPlaying(_ v: Bool?) {
        audioPlaying = v
        let eff = effectivePlaying()
        guard eff != playing else { return }
        // Continue from what the card shows now, not from a stale report.
        baseElapsed = elapsed
        baseTime = Date().timeIntervalSince1970
        if eff && rate == 0 { rate = 1 }
        playing = eff
        updateClock()
    }

    private func setBelief(_ b: Bool) {
        if b != belief { belief = b; beliefChangedAt = Date() }
    }

    private func effectivePlaying() -> Bool {
        let grace: TimeInterval = belief ? 3 : 8
        if let a = audioPlaying, Date().timeIntervalSince(beliefChangedAt) > grace { return a }
        return belief
    }

    private func num(_ k: String) -> Double? { (state[k] as? NSNumber)?.doubleValue }

    /// Leave sticky mode when the player has quit.
    func dropStickyIfPlayerQuit() {
        guard isSticky, let bid = bundleID,
              NSRunningApplication.runningApplications(withBundleIdentifier: bid).isEmpty else { return }
        apply()
    }

    private func apply() {
        isSticky = false
        let newTitle = state["title"] as? String
        // On a play-mode change NetEase flips `playing` to false with no timing info (and
        // may re-publish an older snapshot) before withdrawing. For the same track, ignore
        // reports without timing info or with an older timestamp than our anchor.
        let ts = num("timestampEpochMicros").map { $0 / 1_000_000 }
        let stale = newTitle != nil && newTitle == title && anchorTs > 0
            && (!lastPayloadHadTiming || (ts ?? anchorTs) < anchorTs - 0.001)
        title = newTitle
        artist = (state["artist"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        album = (state["album"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let wasReported = reportedPlaying
        if !stale {
            reportedPlaying = state["playing"] as? Bool ?? false
            if reportedPlaying != wasReported { setBelief(reportedPlaying) }
        }
        duration = (num("durationMicros") ?? 0) / 1_000_000
        // Only re-anchor the clock when the player reports a new timing baseline;
        // a repeated stale report must not undo the local estimate.
        let b = "\(num("elapsedTimeMicros") ?? -1)|\(num("timestampEpochMicros") ?? -1)|\(num("playbackRate") ?? -1)|\(state["title"] ?? "")"
        if b != baseline && !stale {
            baseline = b
            anchorTs = ts ?? Date().timeIntervalSince1970
            baseElapsed = (num("elapsedTimeMicros") ?? 0) / 1_000_000
            baseTime = (num("timestampEpochMicros") ?? Date().timeIntervalSince1970 * 1_000_000) / 1_000_000
            rate = num("playbackRate") ?? (reportedPlaying ? 1 : 0)
        }
        playing = effectivePlaying()

        // Source app
        let bid = (state["parentApplicationBundleIdentifier"] as? String) ?? (state["bundleIdentifier"] as? String)
        if bid != bundleID {
            bundleID = bid
            if let bid, let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bid) {
                appIcon = NSWorkspace.shared.icon(forFile: url.path)
                appName = friendlyName(bid) ?? FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
            } else {
                appIcon = nil
                appName = ""
            }
        }

        // Artwork. The player only hands macOS a ~100 px thumbnail, so we show it
        // first and then swap in the full-size cover from NetEase once it loads.
        let tk = "\(newTitle ?? "")|\(artist ?? "")|\(album ?? "")"
        if tk != trackKey {
            let titleChanged = tk.split(separator: "|", omittingEmptySubsequences: false).first
                != trackKey.split(separator: "|", omittingEmptySubsequences: false).first
            trackKey = tk
            // New song: don't keep showing the previous cover while the new one loads.
            // (artworkKey stays, so the old thumbnail isn't re-applied either.)
            if titleChanged { artwork = nil; hdKey = "" }
            if let t = newTitle { loadHDCover(title: t, artist: artist, album: album, duration: duration, key: tk) }
        }
        if hdKey != tk {
            if let b64 = state["artworkData"] as? String {
                let key = "\(b64.count):\(b64.prefix(64)):\(b64.suffix(64))"
                if key != artworkKey {
                    artworkKey = key
                    artwork = Data(base64Encoded: b64, options: .ignoreUnknownCharacters).flatMap { NSImage(data: $0) }
                }
            } else if newTitle == nil {
                artworkKey = ""
                artwork = nil
            }
        }

        // Lyrics
        let lk = "\(newTitle ?? "")|\(artist ?? "")"
        if lk != lyricKey {
            lyricKey = lk
            lyrics = []
            lyricLine = nil
            if let t = newTitle, Pref.showLyrics { fetchLyrics(title: t, artist: artist, album: album, duration: duration, key: lk) }
        }
        updateClock()
    }

    func refetchLyrics() {
        lyrics = []
        lyricLine = nil
        lyricKey = ""
        if Pref.showLyrics { apply() }
    }

    private func updateClock() {
        var e = baseElapsed
        if playing { e += (Date().timeIntervalSince1970 - baseTime) * (rate == 0 ? 1 : rate) }
        if duration > 0 { e = min(e, duration) }
        e = max(0, e)
        if abs(e - elapsed) > 0.05 { elapsed = e }
        if !lyrics.isEmpty {
            let line = lyrics.last(where: { $0.0 <= e + 0.3 })?.1
            if line != lyricLine { lyricLine = line }
        }
    }

    /// We know for sure what the player should be doing now (after our own actions).
    func setIntent(playing p: Bool) {
        belief = p
        beliefChangedAt = Date()
        if p != playing {
            baseElapsed = elapsed
            baseTime = Date().timeIntervalSince1970
            if p && rate == 0 { rate = 1 }
            playing = p
        }
    }

    // Optimistic local updates so the card reacts instantly.
    func localToggle() {
        baseElapsed = elapsed
        baseTime = Date().timeIntervalSince1970
        playing.toggle()
        rate = playing ? 1 : 0
        belief = playing
        beliefChangedAt = Date()
    }

    var debugSummary: String {
        "title=\(title ?? "nil") playing=\(playing) reported=\(reportedPlaying) audio=\(audioPlaying.map { "\($0)" } ?? "nil") elapsed=\(Int(elapsed))/\(Int(duration)) belief=\(belief) artwork=\(artwork.map { "\(Int($0.size.width))" } ?? "nil") mode=\(mode?.label ?? "nil") liked=\(liked.map { "\($0)" } ?? "nil")"
    }

    func localSeek(_ s: Double) {
        baseElapsed = s
        baseTime = Date().timeIntervalSince1970
        elapsed = s
        updateClock()
    }

    func showToast(_ text: String, duration: TimeInterval = 1.8) {
        toast = text
        toastTimer?.invalidate()
        toastTimer = Timer.scheduledTimer(withTimeInterval: duration, repeats: false) { [weak self] _ in self?.toast = nil }
    }

    func clearToast() { toastTimer?.invalidate(); toast = nil }

    // MARK: Full-size cover from NetEase's public search API

    private func loadHDCover(title: String, artist: String?, album: String?, duration: Double, key: String, attempt: Int = 0) {
        if let img = hdCache[key] { remember(key, img); hdKey = key; artwork = img; return }
        // Network hiccups / rate limits: try again a couple of times.
        let retry = { [weak self] in
            guard attempt < 2 else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                guard let self, self.trackKey == key else { return }
                self.loadHDCover(title: title, artist: artist, album: album, duration: self.duration, key: key, attempt: attempt + 1)
            }
        }
        var c = URLComponents(string: "https://music.163.com/api/cloudsearch/pc")!
        c.queryItems = [
            URLQueryItem(name: "s", value: [title, artist?.replacingOccurrences(of: "/", with: " ")].compactMap { $0 }.joined(separator: " ")),
            URLQueryItem(name: "type", value: "1"),
            URLQueryItem(name: "limit", value: "10"),
        ]
        request(c.url!) { [weak self] obj in
            guard let self else { return }
            guard let songs = ((obj as? [String: Any])?["result"] as? [String: Any])?["songs"] as? [[String: Any]] else { retry(); return }
            guard let pic = Self.bestCover(songs, title: title, artist: artist, album: album, duration: duration),
                  var u = URLComponents(string: pic) else { return }
            u.scheme = "https"
            // The card shows the cover at 88 pt (176 px on Retina); 360 px stays sharp
            // and is a fraction of the download of the full-size image.
            u.queryItems = [URLQueryItem(name: "param", value: "360y360")]
            guard let url = u.url else { return }
            URLSession.shared.dataTask(with: url) { data, _, _ in
                guard let data, let img = NSImage(data: data) else { DispatchQueue.main.async { retry() }; return }
                DispatchQueue.main.async {
                    self.remember(key, img)
                    if self.trackKey == key { self.hdKey = key; self.artwork = img }
                }
            }.resume()
        }
    }

    private static func norm(_ s: String?) -> String {
        (s ?? "").lowercased().filter { !$0.isWhitespace && !"()（）[]【】-·.,'’".contains($0) }
    }

    private static func bestCover(_ songs: [[String: Any]], title: String, artist: String?, album: String?, duration: Double) -> String? {
        let wantArtists = Set((artist ?? "").split(separator: "/").map { norm(String($0)) })
        var best: (Int, String)?
        for s in songs {
            guard let al = s["al"] as? [String: Any], let pic = al["picUrl"] as? String else { continue }
            var score = 0
            if norm(s["name"] as? String) == norm(title) { score += 4 } else { continue }
            if let album, norm(al["name"] as? String) == norm(album) { score += 4 }
            let ars = Set(((s["ar"] as? [[String: Any]]) ?? []).map { norm($0["name"] as? String) })
            if !wantArtists.isDisjoint(with: ars) { score += 2 }
            if let dt = (s["dt"] as? NSNumber)?.doubleValue, duration > 0, abs(dt / 1000 - duration) < 3 { score += 1 }
            if score >= 6, score > (best?.0 ?? 0) { best = (score, pic) }
        }
        return best?.1
    }

    // MARK: Lyrics from LRCLIB (free, open lyrics database)

    private func fetchLyrics(title: String, artist: String?, album: String?, duration: Double, key: String) {
        var c = URLComponents(string: "https://lrclib.net/api/get")!
        var q = [URLQueryItem(name: "track_name", value: title)]
        if let artist { q.append(URLQueryItem(name: "artist_name", value: artist)) }
        if let album { q.append(URLQueryItem(name: "album_name", value: album)) }
        if duration > 0 { q.append(URLQueryItem(name: "duration", value: String(Int(duration.rounded())))) }
        c.queryItems = q
        request(c.url!) { [weak self] obj in
            if let s = (obj as? [String: Any])?["syncedLyrics"] as? String {
                self?.setLyrics(s, key: key)
                return
            }
            var sc = URLComponents(string: "https://lrclib.net/api/search")!
            var sq = [URLQueryItem(name: "track_name", value: title)]
            if let artist { sq.append(URLQueryItem(name: "artist_name", value: artist)) }
            sc.queryItems = sq
            self?.request(sc.url!) { obj in
                let items = obj as? [[String: Any]] ?? []
                if let s = items.lazy.compactMap({ $0["syncedLyrics"] as? String }).first {
                    self?.setLyrics(s, key: key)
                }
            }
        }
    }

    private func request(_ url: URL, done: @escaping (Any?) -> Void) {
        var r = URLRequest(url: url, timeoutInterval: 10)
        r.setValue("PlayCard/1.0 (macOS desktop widget)", forHTTPHeaderField: "User-Agent")
        URLSession.shared.dataTask(with: r) { data, resp, _ in
            let ok = (resp as? HTTPURLResponse)?.statusCode == 200
            let obj = ok ? data.flatMap { try? JSONSerialization.jsonObject(with: $0) } : nil
            DispatchQueue.main.async { done(obj) }
        }.resume()
    }

    private func setLyrics(_ lrc: String, key: String) {
        guard key == lyricKey else { return }
        var out: [(Double, String)] = []
        for raw in lrc.split(separator: "\n") {
            var line = Substring(raw)
            var times: [Double] = []
            while line.hasPrefix("["), let close = line.firstIndex(of: "]") {
                let tag = line[line.index(after: line.startIndex)..<close]
                let parts = tag.split(separator: ":")
                if parts.count == 2, let m = Double(parts[0]), let s = Double(parts[1]) { times.append(m * 60 + s) }
                line = line[line.index(after: close)...]
            }
            let text = line.trimmingCharacters(in: .whitespaces)
            for t in times { out.append((t, text)) }
        }
        lyrics = out.sorted { $0.0 < $1.0 }
        updateClock()
    }
}

// MARK: - Views

/// Offscreen snapshots can't capture the behind-window blur; fake it with a tint.
let isSnapshot = CommandLine.arguments.contains("--snapshot")

struct Blur: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = .hudWindow
        v.blendingMode = .behindWindow
        v.state = .active
        return v
    }
    func updateNSView(_ v: NSVisualEffectView, context: Context) {}
}

struct RingButton: View {
    let symbol: String
    let size: CGFloat
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            ZStack {
                Circle().stroke(Color.white.opacity(0.9), lineWidth: 1.6)
                Image(systemName: symbol)
                    .font(.system(size: size * 0.36, weight: .bold))
                    .foregroundColor(.white)
                    .offset(x: symbol == "play.fill" ? size * 0.04 : 0)
            }
            .frame(width: size, height: size)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
    }
}

struct ProgressBar: View {
    let value: Double
    let total: Double
    let onSeek: (Double) -> Void
    @ObservedObject var ui: UIState
    var body: some View {
        GeometryReader { g in
            let frac = total > 0 ? (ui.seeking ?? value) / total : 0
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.18))
                Capsule().fill(Color(red: 0.86, green: 0.12, blue: 0.12))
                    .frame(width: max(0, min(1, frac)) * g.size.width)
            }
            .frame(height: 3)
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { v in
                    guard total > 0 else { return }
                    ui.seeking = max(0, min(1, v.location.x / g.size.width)) * total
                }
                .onEnded { _ in
                    if let d = ui.seeking { onSeek(d) }
                    ui.seeking = nil
                })
        }
        .frame(height: 9)
    }
}

func fmt(_ s: Double) -> String {
    let t = Int(s.rounded(.down))
    return String(format: "%02d:%02d", t / 60, t % 60)
}

/// Same width as a macOS medium desktop widget.
let cardSize = NSSize(width: 344, height: 133)

struct CardView: View {
    @ObservedObject var np: NowPlaying
    let actions: CardActions
    @ObservedObject var ui: UIState

    var body: some View {
        ZStack {
            if !isSnapshot { Blur() }
            Color.black.opacity(isSnapshot ? 0.38 : 0.28)
            VStack(alignment: .leading, spacing: 7) {
                header
                HStack(alignment: .center, spacing: 12) {
                    cover
                    VStack(alignment: .leading, spacing: 4) {
                        Text(np.title ?? "未在播放")
                            .font(.system(size: 15.5, weight: .semibold))
                            .foregroundColor(.white)
                            .lineLimit(1)
                        HStack(spacing: 6) {
                            Text(subtitle)
                                .font(.system(size: 10.5))
                                .foregroundColor(.white.opacity(np.toast == nil ? 0.6 : 0.95))
                                .lineLimit(1)
                            Spacer(minLength: 3)
                            if np.duration > 0 {
                                Text("\(fmt(np.elapsed)) / \(fmt(np.duration))")
                                    .font(.system(size: 10).monospacedDigit())
                                    .foregroundColor(.white.opacity(0.9))
                            }
                        }
                        ProgressBar(value: np.elapsed, total: np.duration, onSeek: actions.seek, ui: ui)
                            .opacity(np.duration > 0 ? 1 : 0.4)
                        controls
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
        }
        .frame(width: cardSize.width, height: cardSize.height)
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).stroke(Color.white.opacity(0.14), lineWidth: 1))
        .contentShape(Rectangle())
        .gesture(windowDrag)
    }

    private var subtitle: String {
        if let t = np.toast { return t }
        if let l = np.lyricLine, !l.isEmpty { return l }
        if np.title == nil { return "在网易云音乐里放一首歌吧" }
        return [np.artist, np.album].compactMap { $0 }.joined(separator: " · ")
    }

    private var header: some View {
        HStack(spacing: 5) {
            if let icon = np.appIcon {
                Image(nsImage: icon).resizable().interpolation(.high).frame(width: 14, height: 14)
            } else {
                Image(systemName: "music.note").font(.system(size: 11)).foregroundColor(.white.opacity(0.7))
            }
            Text(np.appName.isEmpty ? "正在播放" : np.appName)
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(.white.opacity(0.72))
            Spacer()
            Button(action: actions.openApp) {
                Image(systemName: "square.grid.2x2.fill")
                    .font(.system(size: 11.5))
                    .foregroundColor(.white.opacity(0.75))
            }
            .buttonStyle(.plain)
            .help("打开播放器")
        }
    }

    private var cover: some View {
        Group {
            if let img = np.artwork {
                Image(nsImage: img).resizable().interpolation(.high).antialiased(true).aspectRatio(contentMode: .fill)
            } else {
                ZStack {
                    LinearGradient(colors: [Color(white: 0.25), Color(white: 0.12)], startPoint: .topLeading, endPoint: .bottomTrailing)
                    Image(systemName: "music.note").font(.system(size: 26)).foregroundColor(.white.opacity(0.5))
                }
            }
        }
        .frame(width: 88, height: 88)
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        .shadow(color: .black.opacity(0.35), radius: 4, y: 1.5)
    }

    private var controls: some View {
        HStack(spacing: 0) {
            Button(action: actions.cycleMode) {
                Image(systemName: (np.mode ?? .order).symbol)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(.white.opacity(np.mode == nil ? 0.45 : 0.9))
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(np.mode?.label ?? "播放模式")
            Spacer()
            HStack(spacing: 11) {
                RingButton(symbol: "backward.end.fill", size: 28, action: actions.previous)
                RingButton(symbol: np.playing ? "pause.fill" : "play.fill", size: 35, action: actions.playPause)
                RingButton(symbol: "forward.end.fill", size: 28, action: actions.next)
            }
            Spacer()
            Button(action: actions.toggleLike) {
                Image(systemName: np.liked == true ? "heart.fill" : "heart")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(np.liked == true ? Color(red: 0.93, green: 0.16, blue: 0.16) : .white.opacity(np.liked == nil ? 0.45 : 0.85))
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(np.liked == true ? "取消喜欢" : "喜欢歌曲")
        }
        .padding(.top, 1)
    }

    // Drag the card anywhere by its background.
    private var windowDrag: some Gesture {
        DragGesture(minimumDistance: 2)
            .onChanged { _ in
                guard let w = actions.window() else { return }
                let mouse = NSEvent.mouseLocation
                if ui.dragStart == nil { ui.dragStart = (w.frame.origin, mouse) }
                if let (o, m) = ui.dragStart {
                    w.setFrameOrigin(NSPoint(x: o.x + mouse.x - m.x, y: o.y + mouse.y - m.y))
                }
            }
            .onEnded { _ in
                ui.dragStart = nil
                if let w = actions.window() { Pref.origin = w.frame.origin }
            }
    }
}

final class UIState: ObservableObject {
    @Published var seeking: Double?
    var dragStart: (NSPoint, NSPoint)?   // not published: no redraw needed
}

struct CardActions {
    var previous: () -> Void
    var playPause: () -> Void
    var next: () -> Void
    var cycleMode: () -> Void
    var toggleLike: () -> Void
    var seek: (Double) -> Void
    var openApp: () -> Void
    var window: () -> NSWindow?
}

// MARK: - Mini player when hovering NetEase's Dock icon (like the Windows taskbar)
//
// The Dock is an accessibility client like any other: its icon list posts
// AXSelectedChildrenChanged as the pointer moves over icons.

final class DockHover {
    /// Frame (Cocoa coordinates) of NetEase's Dock icon while the pointer is on it, else nil.
    var onChange: ((CGRect?) -> Void)?
    private var observer: AXObserver?
    private var list: AXUIElement?
    private var pending = false

    func start() {
        attach()
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [weak self] n in
            if (n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier == "com.apple.dock" {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { self?.attach() }   // Dock restarted
            }
        }
    }

    private func attr(_ e: AXUIElement, _ name: String) -> AnyObject? {
        var v: AnyObject?
        return AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success ? v : nil
    }

    private func retryLater() {
        guard !pending else { return }
        pending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in self?.pending = false; self?.attach() }
    }

    func attach() {
        if let obs = observer {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .commonModes)
            observer = nil
        }
        guard AXIsProcessTrusted(),
              let dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first else { retryLater(); return }
        let app = AXUIElementCreateApplication(dock.processIdentifier)
        guard let kids = attr(app, kAXChildrenAttribute) as? [AXUIElement],
              let list = kids.first(where: { (attr($0, kAXRoleAttribute) as? String) == (kAXListRole as String) }) else { retryLater(); return }
        let callback: AXObserverCallback = { _, _, _, refcon in
            guard let refcon else { return }
            Unmanaged<DockHover>.fromOpaque(refcon).takeUnretainedValue().selectionChanged()
        }
        var obs: AXObserver?
        guard AXObserverCreate(dock.processIdentifier, callback, &obs) == .success, let obs else { retryLater(); return }
        AXObserverAddNotification(obs, list, kAXSelectedChildrenChangedNotification as CFString, Unmanaged.passUnretained(self).toOpaque())
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .commonModes)
        observer = obs
        self.list = list
    }

    /// NetEase's Dock icon frame (Cocoa coordinates), whether or not it's hovered.
    func netEaseIconFrame() -> CGRect? {
        if list == nil { attach() }
        for item in (list.flatMap { attr($0, kAXChildrenAttribute) as? [AXUIElement] } ?? []) {
            guard let url = attr(item, kAXURLAttribute) as? URL, Bundle(url: url)?.bundleIdentifier == NetEaseMenu.bundleID,
                  let posV = attr(item, kAXPositionAttribute), let sizeV = attr(item, kAXSizeAttribute) else { continue }
            var p = CGPoint.zero, s = CGSize.zero
            AXValueGetValue(posV as! AXValue, .cgPoint, &p)
            AXValueGetValue(sizeV as! AXValue, .cgSize, &s)
            let h = NSScreen.screens.first?.frame.height ?? 0
            return CGRect(x: p.x, y: h - p.y - s.height, width: s.width, height: s.height)
        }
        return nil
    }

    func debugDump() {
        var out = "# dock  attached=\(observer != nil)\n"
        for item in (list.flatMap { attr($0, kAXChildrenAttribute) as? [AXUIElement] } ?? []) {
            let t = (attr(item, kAXTitleAttribute) as? String) ?? ""
            let url = (attr(item, kAXURLAttribute) as? URL).flatMap { Bundle(url: $0)?.bundleIdentifier } ?? ""
            if url == NetEaseMenu.bundleID || t.contains("网易") { out += "NetEase item: \(t) \(url)\n" }
        }
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/PlayCard")
        try? out.write(to: dir.appendingPathComponent("debug.txt"), atomically: true, encoding: .utf8)
    }

    private func selectionChanged() {
        guard let list, let item = (attr(list, kAXSelectedChildrenAttribute) as? [AXUIElement])?.first,
              let url = attr(item, kAXURLAttribute) as? URL,
              Bundle(url: url)?.bundleIdentifier == NetEaseMenu.bundleID,
              let posV = attr(item, kAXPositionAttribute), let sizeV = attr(item, kAXSizeAttribute) else {
            onChange?(nil)
            return
        }
        var p = CGPoint.zero, s = CGSize.zero
        AXValueGetValue(posV as! AXValue, .cgPoint, &p)
        AXValueGetValue(sizeV as! AXValue, .cgSize, &s)
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        onChange?(CGRect(x: p.x, y: primaryHeight - p.y - s.height, width: s.width, height: s.height))
    }
}

struct SquareButton: View {
    let symbol: String
    var tint: Color = .white
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundColor(tint)
                .frame(width: 33, height: 27)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.white.opacity(0.13)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

let popupSize = NSSize(width: 182, height: 236)

struct DockPopupView: View {
    @ObservedObject var np: NowPlaying
    let actions: CardActions

    /// Show NetEase's track only (another app may be the system's Now Playing source).
    private var isNetEase: Bool { np.bundleID == NetEaseMenu.bundleID && np.title != nil }

    var body: some View {
        ZStack {
            if !isSnapshot { Blur() }
            Color.black.opacity(isSnapshot ? 0.42 : 0.32)
            VStack(spacing: 9) {
                HStack(spacing: 6) {
                    if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: NetEaseMenu.bundleID) {
                        Image(nsImage: NSWorkspace.shared.icon(forFile: url.path)).resizable().interpolation(.high).frame(width: 17, height: 17)
                    }
                    Text(headline)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundColor(.white.opacity(0.92))
                        .lineLimit(1)
                    Spacer(minLength: 0)
                }
                Button(action: actions.openApp) {
                    Group {
                        if isNetEase, let img = np.artwork {
                            Image(nsImage: img).resizable().interpolation(.high).aspectRatio(contentMode: .fill)
                        } else {
                            ZStack {
                                LinearGradient(colors: [Color(white: 0.28), Color(white: 0.14)], startPoint: .topLeading, endPoint: .bottomTrailing)
                                Image(systemName: "music.note").font(.system(size: 34)).foregroundColor(.white.opacity(0.45))
                            }
                        }
                    }
                    .frame(width: 158, height: 158)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(.plain)
                .help("打开网易云音乐")
                HStack(spacing: 6) {
                    SquareButton(symbol: "backward.end.fill", action: actions.previous)
                    SquareButton(symbol: isNetEase && np.playing ? "pause.fill" : "play.fill", action: actions.playPause)
                    SquareButton(symbol: "forward.end.fill", action: actions.next)
                    SquareButton(symbol: isNetEase && np.liked == true ? "heart.fill" : "heart",
                                 tint: isNetEase && np.liked == true ? Color(red: 0.95, green: 0.2, blue: 0.22) : .white,
                                 action: actions.toggleLike)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
        }
        .frame(width: popupSize.width, height: popupSize.height)
        .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).stroke(Color.white.opacity(0.14), lineWidth: 1))
    }

    private var headline: String {
        if let t = np.toast { return t }
        guard isNetEase, let title = np.title else { return NetEaseMenu.running ? "网易云音乐 · 未在播放" : "网易云音乐 · 点 ▶ 开始播放" }
        return [title, np.artist].compactMap { $0 }.joined(separator: " - ")
    }
}

final class DockPopupController {
    private let panel: CardPanel
    private var iconFrame: CGRect?
    private var showWork: DispatchWorkItem?
    private var tracker: Timer?
    private var outsideSince: Date?
    private enum Edge { case bottom, left, right }
    private var edge = Edge.bottom

    init(np: NowPlaying, actions: CardActions) {
        panel = CardPanel(contentRect: NSRect(origin: .zero, size: popupSize),
                          styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        let host = ClickThroughHostingView(rootView: DockPopupView(np: np, actions: actions))
        host.frame = NSRect(origin: .zero, size: popupSize)
        panel.contentView = host
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .popUpMenu
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .transient]
    }

    func hover(_ frame: CGRect?) {
        guard Pref.dockPopup else { hide(); return }
        guard let frame else { showWork?.cancel(); return }   // leaving: the tracker decides
        iconFrame = frame
        outsideSince = nil
        if panel.isVisible { place(); return }
        showWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.show() }
        showWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: work)   // don't flash while sweeping the Dock
    }

    private func show() {
        place()
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { $0.duration = 0.12; panel.animator().alphaValue = 1 }
        tracker?.invalidate()
        tracker = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in self?.track() }
    }

    var frame: NSRect { panel.frame }
    var isVisible: Bool { panel.isVisible }

    func hide() {
        showWork?.cancel()
        tracker?.invalidate()
        tracker = nil
        panel.orderOut(nil)
    }

    private func place() {
        guard let f = iconFrame else { return }
        let screen = NSScreen.screens.first { $0.frame.contains(CGPoint(x: f.midX, y: f.midY)) } ?? NSScreen.main
        guard let sf = screen?.frame, let vf = screen?.visibleFrame else { return }
        let gap: CGFloat = 10
        var o: CGPoint
        if f.minY - sf.minY < 160 {
            edge = .bottom
            o = CGPoint(x: f.midX - popupSize.width / 2, y: f.maxY + gap)
        } else if f.minX - sf.minX < 160 {
            edge = .left
            o = CGPoint(x: f.maxX + gap, y: f.midY - popupSize.height / 2)
        } else {
            edge = .right
            o = CGPoint(x: f.minX - gap - popupSize.width, y: f.midY - popupSize.height / 2)
        }
        o.x = min(max(o.x, vf.minX + 6), vf.maxX - popupSize.width - 6)
        o.y = min(max(o.y, sf.minY + 6), vf.maxY - popupSize.height - 6)
        panel.setFrameOrigin(o)
    }

    /// Hide once the pointer has been away from the icon, the popup and the gap
    /// between them for 0.3 s.
    private func track() {
        guard let f = iconFrame else { hide(); return }
        let m = NSEvent.mouseLocation
        let p = panel.frame
        let bridge: CGRect
        switch edge {
        case .bottom: bridge = CGRect(x: min(f.minX, p.minX), y: f.midY, width: max(f.maxX, p.maxX) - min(f.minX, p.minX), height: p.minY - f.midY)
        case .left: bridge = CGRect(x: f.midX, y: min(f.minY, p.minY), width: p.minX - f.midX, height: max(f.maxY, p.maxY) - min(f.minY, p.minY))
        case .right: bridge = CGRect(x: p.maxX, y: min(f.minY, p.minY), width: f.midX - p.maxX, height: max(f.maxY, p.maxY) - min(f.minY, p.minY))
        }
        let inside = p.insetBy(dx: -4, dy: -4).contains(m) || f.insetBy(dx: -2, dy: -2).contains(m) || bridge.contains(m)
        if inside { outsideSince = nil; return }
        if outsideSince == nil { outsideSince = Date() }
        if Date().timeIntervalSince(outsideSince!) > 0.3 { hide() }
    }
}

// MARK: - Window

final class ClickThroughHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

final class CardPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate {
    let np = NowPlaying()
    let ui = UIState()
    let adapter = Adapter()
    let menu = NetEaseMenu()
    var menuTimer: Timer?
    let dockHover = DockHover()
    var dockPopup: DockPopupController!
    var hoveredDockFrame: CGRect?        // NetEase's Dock icon while the pointer is on it
    var clickStartedOnFrontNetEase = false
    var audioTimer: Timer?
    var resyncTimer: Timer?
    var audioQuietSamples = 0
    var panel: CardPanel!
    var statusItem: NSStatusItem!

    func applicationDidFinishLaunching(_ n: Notification) {
        // Covers and lyrics are cached on disk in ~/Library/Caches/local.playcard.desktop,
        // capped at 20 MB; the system evicts the oldest entries beyond that.
        URLCache.shared = URLCache(memoryCapacity: 2 * 1024 * 1024, diskCapacity: 20 * 1024 * 1024)
        adapter.onPayload = { [weak self] p, diff in self?.np.ingest(p, diff: diff) }
        np.requestSnapshot = { [weak self] done in self?.adapter.get(done) }
        audioTimer = Timer.scheduledTimer(withTimeInterval: 0.75, repeats: true) { [weak self] _ in self?.sampleAudio() }
        resyncTimer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            self?.adapter.get { self?.np.ingestSnapshot($0) }
        }
        adapter.start()
        buildPanel()
        buildStatusItem()
        buildDockPopup()
        refreshMenuState()
        menuTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.refreshMenuState() }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [weak self] n in
            let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            if app?.bundleIdentifier == NetEaseMenu.bundleID { self?.netEaseLaunched() }
        }
        DistributedNotificationCenter.default().addObserver(forName: .init("local.playcard.debug"), object: nil, queue: .main) { [weak self] n in
            guard let self, let cmd = n.object as? String else { return }
            if cmd == "state" {
                let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/PlayCard")
                try? "# state @ \(Date())\n\(self.np.debugSummary)\n".write(to: dir.appendingPathComponent("debug.txt"), atomically: true, encoding: .utf8)
            } else if cmd.hasPrefix("tap:") {
                // Simulate the card's buttons: tap:prev | tap:play | tap:next | tap:mode | tap:like
                switch cmd.dropFirst(4) {
                case "prev": self.transport(.previous)
                case "play": self.transport(.playPause)
                case "next": self.transport(.next)
                case "mode": self.cycleMode()
                case "like": self.toggleLike()
                case "popup": self.dockPopup.hover(CGRect(x: 600, y: 4, width: 60, height: 60))
                case "dock": self.dockHover.debugDump()
                case "demo": self.runDemo()
                case let x where x.hasPrefix("seek"): self.seek(to: Double(x.dropFirst(4)) ?? 0)
                default: break
                }
            } else {
                self.menu.debug(cmd)
            }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            self?.ensureOnScreen()
        }
    }

    func applicationWillTerminate(_ n: Notification) { adapter.stop() }

    private func buildPanel() {
        let actions = CardActions(
            previous: { [weak self] in self?.transport(.previous) },
            playPause: { [weak self] in self?.transport(.playPause) },
            next: { [weak self] in self?.transport(.next) },
            cycleMode: { [weak self] in self?.cycleMode() },
            toggleLike: { [weak self] in self?.toggleLike() },
            seek: { [weak self] s in self?.seek(to: s) },
            openApp: { [weak self] in self?.openPlayer() },
            window: { [weak self] in self?.panel }
        )
        let host = ClickThroughHostingView(rootView: CardView(np: np, actions: actions, ui: ui))
        let size = cardSize
        host.frame = NSRect(origin: .zero, size: size)

        panel = CardPanel(contentRect: NSRect(origin: .zero, size: size),
                          styleMask: [.borderless, .nonactivatingPanel],
                          backing: .buffered, defer: false)
        panel.contentView = host
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenNone]
        applyLevel()

        if let o = Pref.origin { panel.setFrameOrigin(o) } else { resetPosition() }
        ensureOnScreen()
        if !Pref.hidden { panel.orderFrontRegardless() }
    }

    private func applyLevel() {
        if Pref.floating {
            panel.level = .floating
        } else {
            // Just above the desktop icons, below every normal window.
            panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopIconWindow)) + 1)
        }
    }

    private func resetPosition() {
        guard let vf = NSScreen.main?.visibleFrame else { return }
        panel.setFrameOrigin(NSPoint(x: vf.minX + 28, y: vf.maxY - panel.frame.height - 28))
        Pref.origin = panel.frame.origin
    }

    private func ensureOnScreen() {
        let f = panel.frame
        let visible = NSScreen.screens.contains { $0.visibleFrame.insetBy(dx: -40, dy: -40).intersects(f) }
        if !visible { resetPosition() }
    }

    // MARK: Dock popup

    private func buildDockPopup() {
        let actions = CardActions(
            previous: { [weak self] in self?.transport(.previous, forceNetEase: true) },
            playPause: { [weak self] in self?.transport(.playPause, forceNetEase: true) },
            next: { [weak self] in self?.transport(.next, forceNetEase: true) },
            cycleMode: { [weak self] in self?.cycleMode() },
            toggleLike: { [weak self] in self?.toggleLike() },
            seek: { [weak self] s in self?.seek(to: s) },
            openApp: { [weak self] in
                self?.dockPopup.hide()
                if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: NetEaseMenu.bundleID) {
                    NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
                }
            },
            window: { nil }
        )
        dockPopup = DockPopupController(np: np, actions: actions)
        dockHover.onChange = { [weak self] frame in
            self?.hoveredDockFrame = frame
            self?.dockPopup.hover(frame)
        }
        dockHover.start()

        // Windows-style taskbar click: clicking the active NetEase's Dock icon hides it;
        // clicking again shows it (the Dock already un-hides apps on click).
        NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp]) { [weak self] e in
            guard let self, Pref.dockClickHide else { return }
            let onIcon = self.hoveredDockFrame?.insetBy(dx: -2, dy: -2).contains(NSEvent.mouseLocation) ?? false
            let netease = NSRunningApplication.runningApplications(withBundleIdentifier: NetEaseMenu.bundleID).first
            if e.type == .leftMouseDown {
                self.clickStartedOnFrontNetEase = onIcon && netease != nil && netease?.isActive == true && netease?.isHidden == false
            } else if self.clickStartedOnFrontNetEase, onIcon, let netease {
                self.clickStartedOnFrontNetEase = false
                self.dockPopup.hide()
                // Let the Dock finish handling the click first.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { _ = netease.hide() }
            }
        }
    }

    @objc private func toggleDockClickHide() {
        Pref.dockClickHide.toggle()
        rebuildMenu()
    }

    @objc private func toggleDockPopup() {
        Pref.dockPopup.toggle()
        if !Pref.dockPopup { dockPopup.hide() }
        rebuildMenu()
    }

    // MARK: Transport

    enum Transport { case previous, playPause, next }

    /// NetEase: use its own 控制 menu (works even when it has withdrawn its Now Playing
    /// info, and can never hit another app). Others: macOS Now Playing commands.
    private func transport(_ t: Transport, forceNetEase: Bool = false) {
        // Nothing playing anywhere, or NetEase was the source: NetEase is the target.
        let neteaseTarget = forceNetEase || np.bundleID == NetEaseMenu.bundleID || np.title == nil
        // The Dock popup acts on NetEase even while another app is the Now Playing source.
        if forceNetEase, NetEaseMenu.running, np.title != nil, np.bundleID != NetEaseMenu.bundleID {
            let path: [[String]]
            switch t {
            case .previous: path = [["控制", "上一个"]]
            case .next: path = [["控制", "下一个"]]
            case .playPause: path = [["控制", "暂停"], ["控制", "播放"]]
            }
            menu.press(anyOf: path) { _ in }
            return
        }
        if neteaseTarget && !NetEaseMenu.running {
            launchNetEaseAndPlay(then: t == .playPause ? nil : t)
            return
        }
        let viaMenu = neteaseTarget && NetEaseMenu.trusted && NetEaseMenu.running
        if t == .playPause { np.localToggle() }
        if viaMenu, t == .playPause {
            menu.setPlaying(np.playing) { [weak self] ok in
                guard let self, !ok else { return }
                self.sendViaNowPlaying(t)
            }
        } else if viaMenu {
            let paths: [[String]]
            switch t {
            case .previous: paths = [["控制", "上一个"], ["Controls", "Previous"]]
            case .next: paths = [["控制", "下一个"], ["Controls", "Next"]]
            case .playPause: paths = [["控制", "暂停"], ["控制", "播放"], ["Controls", "Pause"], ["Controls", "Play"]]
            }
            menu.press(anyOf: paths) { [weak self] ok in
                guard let self, !ok else { return }
                self.sendViaNowPlaying(t)
            }
        } else {
            sendViaNowPlaying(t)
        }
    }

    // MARK: Start NetEase from the card

    private var launching = false

    /// NetEase is closed: start it hidden in the background, apply a mode picked while
    /// it was closed, then press 播放 (it resumes the last song). `then` = skip after.
    private func launchNetEaseAndPlay(then extra: Transport?) {
        if launching { np.showToast("正在启动网易云…"); return }
        guard NetEaseMenu.trusted else {
            NetEaseMenu.requestTrust()
            np.showToast("请在「辅助功能」里打开 PlayCard")
            return
        }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: NetEaseMenu.bundleID) else {
            np.showToast("没有找到网易云音乐")
            return
        }
        launching = true
        np.showToast("正在后台启动网易云…", duration: 30)
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = false
        cfg.hides = true
        cfg.addsToRecentItems = false
        NSWorkspace.shared.openApplication(at: url, configuration: cfg) { [weak self] _, error in
            DispatchQueue.main.async {
                guard let self else { return }
                guard error == nil else { self.launchFailed("网易云启动失败"); return }
                self.menu.waitUntilReady(timeout: 30) { ready in
                    guard ready else { self.launchFailed("网易云启动超时，再点一次试试"); return }
                    // Let it restore its last queue before pressing play.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { self.startAfterLaunch(then: extra) }
                }
            }
        }
    }

    private func startAfterLaunch(then extra: Transport?) {
        let play = {
            self.menu.setPlaying(true) { ok in
                self.launching = false
                guard ok else { self.launchFailed("网易云已启动，但没能开始播放"); return }
                self.np.clearToast()
                if let extra {
                    let path = extra == .next ? ["控制", "下一个"] : ["控制", "上一个"]
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { self.menu.press(anyOf: [path]) { _ in } }
                }
                // Confirm it is really making sound.
                DispatchQueue.main.asyncAfter(deadline: .now() + 6) {
                    if AudioMonitor.isOutputting(NetEaseMenu.bundleID) != true, self.np.title == nil {
                        self.np.showToast("网易云已启动，但没有在播放，可以再点一次播放", duration: 4)
                    }
                }
            }
        }
        if Pref.modePending, let m = Pref.mode {
            menu.setMode(m) { ok in
                if ok { Pref.modePending = false }
                play()
            }
        } else {
            play()
        }
    }

    private func launchFailed(_ message: String) {
        launching = false
        np.showToast(message, duration: 4)
    }

    /// NetEase started some other way (e.g. opened by hand): apply a pending mode.
    private func netEaseLaunched() {
        guard !launching, Pref.modePending, let m = Pref.mode, NetEaseMenu.trusted else { return }
        menu.waitUntilReady(timeout: 30) { [weak self] ready in
            guard ready, let self, !self.launching else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                self.menu.setMode(m) { ok in if ok { Pref.modePending = false } }
            }
        }
    }

    private func sendViaNowPlaying(_ t: Transport) {
        switch t {
        case .previous: adapter.send(5)
        case .next: adapter.send(4)
        case .playPause: adapter.send(np.playing ? 0 : 1)   // np.playing already flipped
        }
    }

    // MARK: Seeking

    /// macOS can only send a seek to whichever app is registered as "now playing".
    /// After a play-mode change NetEase withdraws until the next track, so first make
    /// it register again (a quick pause+play through its menu), then seek.
    private func seek(to s: Double) {
        np.localSeek(s)
        guard np.isSticky, np.bundleID == NetEaseMenu.bundleID, NetEaseMenu.trusted, NetEaseMenu.running else {
            adapter.seek(seconds: s)
            return
        }
        let wasPlaying = np.playing
        menu.setPlaying(!wasPlaying) { [weak self] _ in
            self?.menu.setPlaying(wasPlaying) { _ in
                self?.np.setIntent(playing: wasPlaying)
                self?.seekWhenRegistered(s, tries: 0)
            }
        }
    }

    private func seekWhenRegistered(_ s: Double, tries: Int) {
        adapter.get { [weak self] snap in
            guard let self else { return }
            let bid = (snap?["parentApplicationBundleIdentifier"] as? String) ?? (snap?["bundleIdentifier"] as? String)
            if bid == NetEaseMenu.bundleID {
                self.adapter.seek(seconds: s)
            } else if tries < 8 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { self.seekWhenRegistered(s, tries: tries + 1) }
            } else {
                self.np.showToast("网易云没有响应，暂时无法拖动")
            }
        }
    }

    // MARK: Real playback state

    private func sampleAudio() {
        np.dropStickyIfPlayerQuit()
        guard let bid = np.bundleID, np.title != nil else { return }
        let v = AudioMonitor.isOutputting(bid)
        switch v {
        case true?:
            audioQuietSamples = 0
            np.setAudioPlaying(true)
        case false?:
            // Short gaps happen between tracks; require ~1.5 s of silence.
            audioQuietSamples += 1
            if audioQuietSamples >= 2 { np.setAudioPlaying(false) }
        case nil:
            audioQuietSamples = 0
            np.setAudioPlaying(nil)
        }
    }

    // MARK: Play mode & like

    private func refreshMenuState() {
        np.mode = Pref.mode
        guard NetEaseMenu.trusted, NetEaseMenu.running else {
            np.liked = nil
            return
        }
        menu.refresh { [weak self] s in self?.np.liked = s.liked }
    }

    /// Returns true when the menu can be driven; otherwise explains why on the card.
    private func menuReady() -> Bool {
        if !NetEaseMenu.running {
            np.showToast("网易云音乐没有在运行")
            return false
        }
        if !NetEaseMenu.trusted {
            NetEaseMenu.requestTrust()
            np.showToast("请在「辅助功能」里打开 PlayCard")
            return false
        }
        return true
    }

    private func cycleMode() {
        setMode((Pref.mode ?? .order).next)
    }

    private func setMode(_ target: PlayMode) {
        if !NetEaseMenu.running {
            Pref.mode = target
            Pref.modePending = true
            np.mode = target
            rebuildMenu()
            np.showToast("\(target.label) · 网易云启动后自动生效", duration: 2.5)
            return
        }
        guard menuReady() else { return }
        let previous = Pref.mode
        Pref.mode = target
        np.mode = target
        np.showToast(target.label)
        rebuildMenu()
        menu.setMode(target) { [weak self] ok in
            if ok { Pref.modePending = false }
            guard let self, !ok else { return }
            Pref.mode = previous
            self.np.mode = previous
            self.np.showToast("没找到网易云的播放模式菜单")
            self.rebuildMenu()
        }
    }

    @objc private func pickMode(_ sender: NSMenuItem) {
        if let m = PlayMode(rawValue: sender.tag) { setMode(m) }
    }

    private func toggleLike() {
        guard menuReady() else { return }
        let target = !(np.liked ?? false)
        np.liked = target
        np.showToast(target ? "已添加到我喜欢的音乐" : "已取消喜欢")
        menu.toggleLike { [weak self] ok, s in
            guard let self else { return }
            if !ok { self.np.showToast("没找到网易云的“喜欢歌曲”菜单") }
            self.np.liked = s.liked ?? self.np.liked
        }
    }

    private func openPlayer() {
        let bid = np.bundleID ?? "com.netease.163music"
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bid) {
            NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
        }
    }

    // MARK: Menu bar

    private func buildStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "music.note.list", accessibilityDescription: "PlayCard")
        rebuildMenu()
    }

    private func rebuildMenu() {
        let m = NSMenu()
        func item(_ title: String, _ sel: Selector, on: Bool? = nil) {
            let i = NSMenuItem(title: title, action: sel, keyEquivalent: "")
            i.target = self
            if let on { i.state = on ? .on : .off }
            m.addItem(i)
        }
        let modeItem = NSMenuItem(title: "播放模式", action: nil, keyEquivalent: "")
        let modeMenu = NSMenu()
        for mode in PlayMode.allCases {
            let i = NSMenuItem(title: mode.label, action: #selector(pickMode(_:)), keyEquivalent: "")
            i.target = self
            i.tag = mode.rawValue
            i.image = NSImage(systemSymbolName: mode.symbol, accessibilityDescription: nil)
            i.state = Pref.mode == mode ? .on : .off
            modeMenu.addItem(i)
        }
        modeItem.submenu = modeMenu
        m.addItem(modeItem)
        m.addItem(.separator())
        item("显示卡片", #selector(toggleVisible), on: !Pref.hidden)
        item("悬停程序坞网易云图标时显示迷你播放器", #selector(toggleDockPopup), on: Pref.dockPopup)
        item("点击程序坞网易云图标隐藏/显示网易云", #selector(toggleDockClickHide), on: Pref.dockClickHide)
        item("置顶在所有窗口之上", #selector(toggleFloating), on: Pref.floating)
        item("显示歌词（来自 LRCLIB）", #selector(toggleLyrics), on: Pref.showLyrics)
        item("登录时自动启动", #selector(toggleLogin), on: SMAppService.mainApp.status == .enabled)
        m.addItem(.separator())
        item("把卡片移回左上角", #selector(resetPos))
        m.addItem(.separator())
        item("退出 PlayCard", #selector(quit))
        statusItem.menu = m
    }

    @objc private func toggleVisible() {
        Pref.hidden.toggle()
        if Pref.hidden { panel.orderOut(nil) } else { panel.orderFrontRegardless() }
        rebuildMenu()
    }

    @objc private func toggleFloating() {
        Pref.floating.toggle()
        applyLevel()
        if !Pref.hidden { panel.orderFrontRegardless() }
        rebuildMenu()
    }

    @objc private func toggleLyrics() {
        Pref.showLyrics.toggle()
        np.refetchLyrics()
        rebuildMenu()
    }

    @objc private func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            let a = NSAlert()
            a.messageText = "没能设置登录时启动"
            a.informativeText = "可以在「系统设置 → 通用 → 登录项」里手动添加 PlayCard。\n\(error.localizedDescription)"
            a.runModal()
        }
        rebuildMenu()
    }

    @objc private func resetPos() {
        resetPosition()
        if !Pref.hidden { panel.orderFrontRegardless() }
    }

    @objc private func quit() { NSApp.terminate(nil) }
}


// MARK: - Scripted demo (for recording the README video)
//
// `tap:demo` (debug channel): hides other apps, parks the card next to the Dock,
// writes the region to record into ~/Library/Logs/PlayCard/demo-region.txt, then
// moves the real pointer over the controls and the Dock icon while pressing them.
// Afterwards it restores windows, card position, play mode and any like it added.

extension AppDelegate {
    private func cg(_ cocoa: NSPoint) -> CGPoint {
        CGPoint(x: cocoa.x, y: (NSScreen.screens.first?.frame.height ?? 0) - cocoa.y)
    }

    /// A point given as offset from a window's top-left corner, in CG (top-left) coords.
    private func point(in frame: NSRect, _ dx: CGFloat, _ dy: CGFloat) -> CGPoint {
        cg(NSPoint(x: frame.minX + dx, y: frame.maxY - dy))
    }

    /// Smoothly move the real pointer (posts mouseMoved, so the Dock reacts).
    private func glide(to p: CGPoint, duration: Double = 0.6) {
        let start = CGEvent(source: nil)?.location ?? p
        let steps = max(8, Int(duration * 60))
        for i in 1...steps {
            let t = Double(i) / Double(steps)
            let e = t < 0.5 ? 2 * t * t : 1 - pow(-2 * t + 2, 2) / 2   // ease in-out
            let q = CGPoint(x: start.x + (p.x - start.x) * e, y: start.y + (p.y - start.y) * e)
            CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: q, mouseButton: .left)?.post(tap: .cghidEventTap)
            Thread.sleep(forTimeInterval: duration / Double(steps))
        }
    }

    private func onMain(_ f: @escaping () -> Void) { DispatchQueue.main.sync(execute: f) }

    func runDemo() {
        guard let icon = dockHover.netEaseIconFrame() else {
            np.showToast("程序坞里没有网易云图标，无法演示"); return
        }
        let savedOrigin = panel.frame.origin
        let savedMode = Pref.mode
        let windowPIDs = Set(((CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]) ?? [])
            .filter { ($0[kCGWindowLayer as String] as? Int) == 0 }
            .compactMap { $0[kCGWindowOwnerPID as String] as? pid_t })
        let visibleApps = NSWorkspace.shared.runningApplications.filter {
            !$0.isHidden && $0 != NSRunningApplication.current
                && ($0.activationPolicy == .regular || windowPIDs.contains($0.processIdentifier))
        }
        for app in visibleApps { app.hide() }
        var log = "demo start \(Date())\nhid: \(visibleApps.compactMap { $0.localizedName })\n"
        panel.level = .floating                     // make sure nothing covers the card

        // Park the card left of the NetEase icon, just above the Dock.
        let cardOrigin = NSPoint(x: icon.midX - popupSize.width / 2 - 24 - cardSize.width, y: icon.maxY + 36)
        panel.setFrameOrigin(cardOrigin)
        panel.orderFrontRegardless()
        let card = panel.frame
        let popupTop = icon.maxY + 10 + popupSize.height
        let regionCocoa = NSRect(x: card.minX - 28, y: icon.minY - 6,
                                 width: (icon.midX + popupSize.width / 2 + 110) - (card.minX - 28),
                                 height: max(card.maxY, popupTop) + 26 - (icon.minY - 6))
        let r = CGRect(origin: cg(NSPoint(x: regionCocoa.minX, y: regionCocoa.maxY)), size: regionCocoa.size)
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/PlayCard")
        try? "\(Int(r.minX)),\(Int(r.minY)),\(Int(r.width)),\(Int(r.height))"
            .write(to: dir.appendingPathComponent("demo-region.txt"), atomically: true, encoding: .utf8)

        if !np.playing { transport(.playPause, forceNetEase: true) }

        DispatchQueue.global(qos: .userInitiated).async { [self] in
            var likedTitle: String?
            var reHidden: [NSRunningApplication] = []
            func note(_ s: String) { log += s + "\n"; try? log.write(to: dir.appendingPathComponent("demo-log.txt"), atomically: true, encoding: .utf8) }
            glide(to: point(in: card, 230, 30), duration: 0.3)   // rest over the title
            // Some apps (Finder) bring windows back right after hiding; sweep again.
            for _ in 0..<3 {
                Thread.sleep(forTimeInterval: 0.6)
                onMain {
                    let pids = Set(((CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]) ?? [])
                        .filter { ($0[kCGWindowLayer as String] as? Int) == 0 }
                        .compactMap { $0[kCGWindowOwnerPID as String] as? pid_t })
                    for pid in pids where pid != getpid() {
                        if let app = NSRunningApplication(processIdentifier: pid), !app.isHidden { app.hide(); reHidden.append(app); note("re-hid \(app.localizedName ?? "?")") }
                    }
                }
            }
            Thread.sleep(forTimeInterval: 1.7)                     // recorder starts meanwhile

            // Card: next track
            glide(to: point(in: card, 264, 101)); Thread.sleep(forTimeInterval: 0.3)
            onMain { self.transport(.next) }
            Thread.sleep(forTimeInterval: 2.2)
            // Card: like
            glide(to: point(in: card, 321, 101)); Thread.sleep(forTimeInterval: 0.3)
            onMain {
                note("like step: title=\(self.np.title ?? "nil") liked=\(String(describing: self.np.liked))")
                if self.np.liked != true { likedTitle = self.np.title; self.toggleLike() }
            }
            onMain { if likedTitle == nil { self.toggleLike() } }          // already liked: unlike…
            if likedTitle == nil {
                Thread.sleep(forTimeInterval: 0.9)
                onMain { self.toggleLike() }                                // …and like again
            }
            Thread.sleep(forTimeInterval: 1.8)
            // Card: cycle the four play modes (ends where it started)
            glide(to: point(in: card, 123, 101)); Thread.sleep(forTimeInterval: 0.3)
            for _ in 0..<4 { onMain { self.cycleMode() }; Thread.sleep(forTimeInterval: 1.1) }
            // Card: drag the progress bar
            glide(to: point(in: card, 150, 74.5)); Thread.sleep(forTimeInterval: 0.2)
            glide(to: point(in: card, 260, 74.5), duration: 0.8)
            onMain { self.seek(to: self.np.duration * 0.6) }
            Thread.sleep(forTimeInterval: 1.4)
            // Card: pause, then play
            glide(to: point(in: card, 222, 101)); Thread.sleep(forTimeInterval: 0.3)
            onMain { self.transport(.playPause) }
            Thread.sleep(forTimeInterval: 1.4)
            onMain { self.transport(.playPause) }
            Thread.sleep(forTimeInterval: 1.2)
            // Dock: hover NetEase -> mini player. Icons can shift (magnification,
            // running indicators), so re-locate the icon while approaching it.
            glide(to: cg(NSPoint(x: icon.midX, y: icon.midY)), duration: 0.9)
            for _ in 0..<5 {
                var f: CGRect?
                var shown = false
                onMain { f = self.dockHover.netEaseIconFrame(); shown = self.dockPopup.isVisible }
                if shown { break }
                if let f { glide(to: cg(NSPoint(x: f.midX, y: f.midY)), duration: 0.25) }
                Thread.sleep(forTimeInterval: 0.45)
            }
            var shownNow = false
            onMain { shownNow = self.dockPopup.isVisible }
            note("dock popup shown: \(shownNow)")
            Thread.sleep(forTimeInterval: 0.9)
            var popup = NSRect.zero
            onMain { popup = self.dockPopup.frame }
            glide(to: point(in: popup, 110.5, 216.5), duration: 0.7); Thread.sleep(forTimeInterval: 0.3)
            onMain { self.transport(.next, forceNetEase: true) }
            Thread.sleep(forTimeInterval: 2.0)
            glide(to: point(in: popup, 91, 115), duration: 0.5)   // admire the cover
            Thread.sleep(forTimeInterval: 1.5)
            glide(to: point(in: card, 230, 30), duration: 0.8)    // leave -> popup hides
            Thread.sleep(forTimeInterval: 2.5)

            // Restore
            onMain {
                self.applyLevel()
                self.panel.setFrameOrigin(savedOrigin)
                Pref.origin = savedOrigin
                if let m = savedMode, Pref.mode != m { self.setMode(m) }
                for app in visibleApps + reHidden { app.unhide() }
            }
            if let t = likedTitle {
                // Walk back to the track we liked and undo it.
                for _ in 0..<4 {
                    var current: String?
                    onMain { current = self.np.title }
                    if current == t {
                        onMain { if self.np.liked == true { self.toggleLike() } }
                        Thread.sleep(forTimeInterval: 1.0)
                        var now: Bool?
                        onMain { now = self.np.liked }
                        note("unliked \(t): liked now=\(String(describing: now))")
                        break
                    }
                    onMain { self.transport(.previous, forceNetEase: true) }
                    Thread.sleep(forTimeInterval: 2.0)
                }
            }
            onMain { if self.np.playing { self.transport(.playPause) } }
            note("liked during demo: \(likedTitle ?? "none")\ndemo end")
            try? "done".write(to: dir.appendingPathComponent("demo-region.txt"), atomically: true, encoding: .utf8)
        }
    }
}

// `PlayCard --snapshot out.png [--popup]` renders the card (or the Dock popup) with
// made-up sample data on a gradient backdrop. Used for the README screenshots.

/// An abstract stand-in for album art (so screenshots contain no copyrighted covers).
func sampleCover() -> NSImage {
    NSImage(size: NSSize(width: 360, height: 360), flipped: false) { r in
        NSGradient(colors: [NSColor(calibratedRed: 0.98, green: 0.55, blue: 0.45, alpha: 1),
                            NSColor(calibratedRed: 0.55, green: 0.35, blue: 0.85, alpha: 1)])?.draw(in: r, angle: -45)
        for (i, radius) in [150.0, 110, 70].enumerated() {
            NSColor.white.withAlphaComponent(0.10 + Double(i) * 0.06).setFill()
            NSBezierPath(ovalIn: NSRect(x: 230 - radius, y: 120 - radius, width: radius * 2, height: radius * 2)).fill()
        }
        let note = NSAttributedString(string: "♪", attributes: [.font: NSFont.systemFont(ofSize: 150, weight: .bold),
                                                               .foregroundColor: NSColor.white.withAlphaComponent(0.85)])
        note.draw(at: NSPoint(x: 70, y: 150))
        return true
    }
}

struct SnapshotScene<Content: View>: View {
    let size: NSSize
    let content: Content
    var body: some View {
        ZStack {
            LinearGradient(colors: [Color(red: 0.95, green: 0.76, blue: 0.60), Color(red: 0.58, green: 0.45, blue: 0.62)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            content.shadow(color: .black.opacity(0.28), radius: 14, y: 5)
        }
        .frame(width: size.width + 64, height: size.height + 64)
    }
}

if let i = CommandLine.arguments.firstIndex(of: "--snapshot"), i + 1 < CommandLine.arguments.count {
    _ = NSApplication.shared
    let np = NowPlaying()
    np.title = "夏夜晚风"
    np.artist = "示例歌手"
    np.lyricLine = "风吹过我们的夏天"
    np.duration = 248
    np.elapsed = 151
    np.playing = true
    np.mode = .loopOne
    np.liked = true
    np.artwork = sampleCover()
    if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.netease.163music") {
        np.appIcon = NSWorkspace.shared.icon(forFile: url.path)
    }
    np.appName = friendlyName("com.netease.163music") ?? ""
    np.bundleID = "com.netease.163music"
    let noop = CardActions(previous: {}, playPause: {}, next: {}, cycleMode: {}, toggleLike: {}, seek: { _ in }, openApp: {}, window: { nil })
    let popup = CommandLine.arguments.contains("--popup")
    let size = popup ? popupSize : cardSize
    let host: NSView = popup
        ? NSHostingView(rootView: SnapshotScene(size: size, content: DockPopupView(np: np, actions: noop)))
        : NSHostingView(rootView: SnapshotScene(size: size, content: CardView(np: np, actions: noop, ui: UIState())))
    host.frame = NSRect(x: 0, y: 0, width: size.width + 64, height: size.height + 64)
    let w = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
    w.contentView = host
    host.layoutSubtreeIfNeeded()
    RunLoop.current.run(until: Date().addingTimeInterval(0.5))
    np.localSeek(151)         // anchor the live clock at 02:31
    RunLoop.current.run(until: Date().addingTimeInterval(0.2))
    let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
    host.cacheDisplay(in: host.bounds, to: rep)
    try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[i + 1]))
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
