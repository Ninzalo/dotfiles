#!/usr/bin/env swift
/*
 swapDisplays v2 — identity-free A<->B toggle for the two MAG 274QF X24 displays.

 Why v2:
   v1 anchored display identity on EDID serials and on a CONSTANT offset
   between CG unit numbers and IORegistry DCP indices. Both broke: the unit
   numbering shifts when the machine's built-in display joins or leaves the
   active set (measured: units 2,3 with built-in active -> units 0,1 without
   it), so the offset changed and every serial lookup silently failed.

 Identity model (no EDID serial dependency):
   - MAG classification: IORegistry per-display ProductName (contains "MAG"),
     fallback: external displays at 2560x1440 when ioreg data is missing.
   - Per-display port address: the crossbar node's ConnectionMapping maps each
     DCPEXTk role to a stable Thunderbolt Address ("0.2.2"); each display's
     DCP subtree carries its role. Port addresses are stable across reboots,
     reconnects and EDID changes (as long as the cable stays in the port).
   - CG display <-> DCP: active external displays in unit order correspond
     one-to-one with connected DCPs in DCPIndex order (count-guarded; the
     relation was verified empirically by reconfiguring one CG display and
     observing which DCP node's timing changed).
   - Physical left/right labels: anchored ONCE to port addresses in a state
     file, re-anchored with:  swapDisplays --anchor <left|right>
     (meaning: "the display with the menu bar is the physical <side> MAG").
   - EDID serial: change detection only (a warning if the serial at an
     anchored port changed, i.e. cable or monitor moved). Never identity.

 Operation:
   toggle (default): virtual-left MAG -> (0,0) + main; virtual-right MAG ->
     (-2560,0). A blind flip — every run exchanges the two MAGs' virtual
     sides; the main flag follows the display at the origin.
   repair (--repair): no geometry change — enforces the canonical wallpaper
     for the CURRENT arrangement: "Dunes left.png" on the virtual-left MAG,
     "Dunes right.png" on the virtual-right MAG (min-x / max-x MAG), 120Hz.
   Both modes work from ANY starting wallpaper state (duplicate/lost
   per-display wallpapers are repaired). EVERY other attached display (e.g.
   iPad via Sidecar) is strictly untouched and verified before/after.

 Usage:
   swapDisplays                  perform the toggle
   swapDisplays --dry-run        show the plan, change nothing
   swapDisplays --repair         fix wallpaper/refresh without flipping
   swapDisplays --state          show the current state report only
   swapDisplays --anchor SIDE    SIDE = left|right: the main display (menu bar)
                                 is the physical SIDE MAG; (re)writes the
                                 state file and exits without changes
 State file: ~/Library/Application Support/swapDisplays/sides.json
 Exit codes: 0 = success, 1 = aborted or failed (see printed message).
*/

import CoreGraphics
import Darwin
import Foundation

// MARK: - Configuration
let MAG_PRODUCT = "MAG"                 // IORegistry ProductName substring
let MAG_W: Int32 = 2560
let MAG_H: Int32 = 1440
let TARGET_HZ: Double = 120.0
let HOME = NSHomeDirectory()
let LEFT_WP  = HOME + "/Style/Wallpapers/Dunes/Dunes left.png"
let RIGHT_WP = HOME + "/Style/Wallpapers/Dunes/Dunes right.png"
let LOCK_PATH = NSTemporaryDirectory() + "swapDisplays.lock"
let STATE_DIR  = HOME + "/Library/Application Support/swapDisplays"
let STATE_PATH = STATE_DIR + "/sides.json"
let PRE_READ_ATTEMPTS = 3          // pre-read wallpaper retries
let PRE_READ_DELAY_S: Double = 2
let FIGHT_ITERS = 12               // post-change stabilization loop
let FIGHT_DELAY_S: Double = 3

// MARK: - Utilities
func die(_ msg: String) -> Never {
    FileHandle.standardError.write(("[swapDisplays] " + msg + "\n").data(using: .utf8)!)
    exit(1)
}

func runCmd(_ args: [String]) -> (out: String, ok: Bool)? {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: args[0])
    p.arguments = Array(args.dropFirst())
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { return nil }
    // Drain the pipe BEFORE waiting — ioreg emits >2MB and a full pipe buffer
    // would deadlock the child (write) and us (wait) otherwise.
    let outData = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    // Lossy: ioreg output contains raw binary bytes that are not valid UTF-8.
    let out = String(decoding: outData, as: UTF8.self)
    return (out, p.terminationStatus == 0)
}

/// AppleScript wallpaper list, one entry per active display ("desktop").
func wallpaperList() -> [String]? {
    guard let r = runCmd(["/usr/bin/osascript", "-e",
                          "tell application \"System Events\" to get picture of every desktop"]),
          r.ok else { return nil }
    let items = r.out.split(separator: ",").map {
        $0.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    return items.isEmpty ? nil : items
}

func setDesktopPicture(_ index1Based: Int, _ path: String) -> Bool {
    let script = "tell application \"System Events\" to set picture of desktop \((index1Based)) to \"\(path)\""
    guard let r = runCmd(["/usr/bin/osascript", "-e", script]) else { return false }
    return r.ok
}

// MARK: - Independent wallpaper truth (wallpaper store + WallpaperAgent log)
// The AppleScript list and its slot-order rule share one mapping: a wrong rule
// verifies as "OK" while the screens are swapped (permutation invariance).
// The store (UUID -> file) + agent log (UUID -> frame) is an independent
// position -> file ground truth that breaks that invariance.

func storeWallpapers() -> (byUuid: [String: String], systemDefault: String?) {
    let path = HOME + "/Library/Application Support/com.apple.wallpaper/Store/Index.plist"
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
          let obj = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
          let displays = obj["Displays"] as? [String: Any] else { return ([:], nil) }
    func fileOf(_ entry: Any?) -> String? {
        guard let e = entry as? [String: Any], let desk = e["Desktop"] as? [String: Any],
              let content = desk["Content"] as? [String: Any],
              let choices = content["Choices"] as? [[String: Any]] else { return nil }
        for ch in choices {
            if let files = ch["Files"] as? [String] {
                for f in files {
                    let decoded = f.replacingOccurrences(of: "%20", with: " ")
                    if decoded.hasSuffix(".png") { return decoded }
                }
            }
            if let cfg = ch["Configuration"] as? Data {
                // bplist strings are length-prefixed, not quote-terminated:
                // after "file://" collect the run of printable ASCII.
                let bytes = [UInt8](cfg)
                var i = 0
                while i + 7 < bytes.count {
                    if bytes[i] == 0x66, bytes[i+1] == 0x69, bytes[i+2] == 0x6C, bytes[i+3] == 0x65,
                       bytes[i+4] == 0x3A, bytes[i+5] == 0x2F, bytes[i+6] == 0x2F { // "file://"
                        var j = i + 7
                        while j < bytes.count, bytes[j] >= 0x20, bytes[j] <= 0x7E { j += 1 }
                        if let s = String(bytes: bytes[(i+7)..<j], encoding: .utf8), s.hasSuffix(".png") {
                            return s.replacingOccurrences(of: "%20", with: " ")
                        }
                    }
                    i += 1
                }
            }
        }
        return nil
    }
    var byUuid: [String: String] = [:]
    for (uuid, e) in displays {
        if (e as? [String: Any])?["Type"] as? String == "individual", let f = fileOf(e) {
            byUuid[uuid] = f
        }
    }
    return (byUuid, fileOf(obj["SystemDefault"]))
}

/// Latest known frame per display UUID from the WallpaperAgent log.
/// `log show` takes tens of seconds — budget 90 s, best-effort.
func agentLogUUIDFrames(window: String = "2h") -> (frames: [String: (Int32, Int32)], lastSeen: [String: String])? {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/log")
    p.arguments = ["show", "--last", window, "--predicate", "process == \"WallpaperAgent\"", "--style", "compact"]
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { return nil }
    let outData = pipe.fileHandleForReading.readDataToEndOfFile()
    let sem = DispatchSemaphore(value: 0)
    p.terminationHandler = { _ in sem.signal() }
    if sem.wait(timeout: .now() + 180) != .success { p.terminate(); return nil }
    guard p.terminationStatus == 0 else { return nil }
    let text = String(decoding: outData, as: UTF8.self)
    var frames: [String: (Int32, Int32)] = [:]
    var lastSeen: [String: String] = [:]
    for line in text.components(separatedBy: "\n") {
        guard let idR = line.range(of: "id: "),
              let dashR = line.range(of: " - [frame: ") else { continue }
        let uuid = String(line[idR.upperBound..<dashR.lowerBound]).trimmingCharacters(in: .whitespaces)
        guard uuid.range(of: "^[0-9A-F-]{36}$", options: .regularExpression) != nil else { continue }
        // latest frame = the LAST "[frame: (x, y, ...)" on the line (destination of '->')
        let parts = line.components(separatedBy: " - [frame: ")
        guard parts.count >= 2, let last = parts.last,
              let paren = last.range(of: "("), let close = last.range(of: ")") else { continue }
        let nums = last[paren.upperBound..<close.lowerBound]
            .components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        // frame values are doubles in the log: "(-2560.0, 0.0, 2560.0, 1440.0, ...)"
        guard nums.count >= 2, let xd = Double(nums[0]), let yd = Double(nums[1]) else { continue }
        frames[uuid] = (Int32(xd), Int32(yd))
        // fixed-width leading timestamp "YYYY-MM-DD HH:MM:SS.uuu" sorts chronologically
        if line.count >= 23 { lastSeen[uuid] = String(line.prefix(23)) }
    }
    return frames.isEmpty ? nil : (frames, lastSeen)
}

/// position "x,y" -> wallpaper file, for every active external display.
/// nil when any display cannot be attributed (incomplete truth).
///
/// UUID -> position comes from the WallpaperAgent log (fresh events); a cache
/// in the state file covers quiet periods with no recent log events. Files
/// come from the LIVE wallpaper store, so the truth is current either way.
func wallpaperTruth(all: [Disp], st: SideState?) -> (truth: [String: String], cache: [String: String], source: String)? {
    let (byUuid, sysDef) = storeWallpapers()
    guard !byUuid.isEmpty else { return nil }
    let actives = all.filter { !$0.isBuiltin }
    guard !actives.isEmpty else { return nil }
    // Cache path: the mapping must be exact (one candidate per display).
    func coverStrict(_ m: [String: (Int32, Int32, Int32, Int32)]) -> [String: String]? {
        var t: [String: String] = [:]
        for d in actives {
            var cands: [String] = []
            for (uuid, f) in m where f.0 == d.x && f.1 == d.y && f.2 == d.w && f.3 == d.h { cands.append(uuid) }
            guard cands.count == 1 else { return nil }
            t["\(d.x),\(d.y)"] = byUuid[cands[0]] ?? sysDef
        }
        return t
    }
    // Log path: stale UUIDs from old connections may share a position — the
    // most recently seen wins. Returns the truth AND the chosen uuid per
    // display (so the cache only ever holds unambiguous winners).
    func coverLatest(_ m: [String: (Int32, Int32, Int32, Int32)], seen: [String: String]) -> (t: [String: String], chosen: [String: (Int32, Int32, Int32, Int32)])? {
        var t: [String: String] = [:]
        var chosen: [String: (Int32, Int32, Int32, Int32)] = [:]
        for d in actives {
            var best: (uuid: String, s: String)? = nil
            for (uuid, f) in m where f.0 == d.x && f.1 == d.y && f.2 == d.w && f.3 == d.h {
                let s = seen[uuid] ?? ""
                if best == nil || s > best!.s { best = (uuid, s) }
            }
            guard let b = best else { return nil }
            t["\(d.x),\(d.y)"] = byUuid[b.uuid] ?? sysDef
            chosen[b.uuid] = (d.x, d.y, d.w, d.h)
        }
        return (t, chosen)
    }
    // Fast path: cached uuid -> "x,y,w,h" (valid for 24 h, no log query).
    if let st, st.uuidPosEpoch > 0,
       Date().timeIntervalSince1970 - Double(st.uuidPosEpoch) < 86400 {
        var m: [String: (Int32, Int32, Int32, Int32)] = [:]
        for (u, s) in st.uuidPos {
            let p = s.components(separatedBy: ",").compactMap { Int32($0) }
            if p.count == 4 { m[u] = (p[0], p[1], p[2], p[3]) }
        }
        if let t = coverStrict(m) {
            return (t, m.mapValues { "\($0.0),\($0.1),\($0.2),\($0.3)" }, "cached uuid map + live wallpaper store")
        }
    }
    // Slow path: agent log (2 h window) — also refreshes the cache.
    if let log = agentLogUUIDFrames() {
        var m: [String: (Int32, Int32, Int32, Int32)] = [:]
        for d in actives {
            for (uuid, f) in log.frames where f == (d.x, d.y) { m[uuid] = (d.x, d.y, d.w, d.h) }
        }
        if let (t, chosen) = coverLatest(m, seen: log.lastSeen) {
            return (t, chosen.mapValues { "\($0.0),\($0.1),\($0.2),\($0.3)" }, "agent log (2h) + live wallpaper store")
        }
    }
    return nil
}

// MARK: - IORegistry parsing
/// Leading-run width of the ioreg tree prefix (chars " |+-\\").
func pwidth(_ s: String) -> Int {
    let chars = Array(s)
    var i = 0
    while i < chars.count, let c = chars[i].unicodeScalars.first,
          c.value == 0x20 || c.value == 0x7C || c.value == 0x2B || c.value == 0x2D || c.value == 0x5C {
        i += 1
    }
    return i
}

/// Parse `"Key" = "value"` or `"Key"="value"` (also plain numeric) from one line.
func parseProp(_ s: String, key: String) -> String? {
    guard let kr = s.range(of: "\"\(key)\"") else { return nil }
    var rest = s[kr.upperBound...]
    while let f = rest.first, f == " " || f == "\t" { rest = rest.dropFirst() }
    guard let eq = rest.firstIndex(of: "=") else { return nil }
    rest = rest[rest.index(after: eq)...]
    while let f = rest.first, f == " " || f == "\t" { rest = rest.dropFirst() }
    if rest.first == "\"" {
        rest = rest.dropFirst()
        guard let end = rest.firstIndex(of: "\"") else { return nil }
        return String(rest[..<end])
    }
    let v = rest.prefix(while: { $0.isNumber })
    return v.isEmpty ? nil : String(v)
}

/// First `DCPEXT<n>` token in a line (case-sensitive; "dispext0" must not match).
func firstDCPEXT(_ s: String) -> String? {
    guard let start = s.range(of: "DCPEXT")?.lowerBound else { return nil }
    var i = s.index(start, offsetBy: 6)
    var digits = ""
    while i < s.endIndex, s[i].isNumber, digits.count < 3 {
        digits.append(s[i])
        i = s.index(after: i)
    }
    return digits.isEmpty ? nil : "DCPEXT" + digits
}

/// Crossbar ConnectionMapping: role DCPEXTk -> stable port Address.
func parseConnectionMapping(_ text: String) -> [String: String] {
    var out: [String: String] = [:]
    for line in text.components(separatedBy: "\n") {
        guard line.contains("\"ConnectionMapping\"") else { continue }
        var i = line.startIndex
        while i < line.endIndex, let open = line.range(of: "{", range: i..<line.endIndex) {
            guard let close = line.range(of: "}", range: open.upperBound..<line.endIndex) else { break }
            let entry = String(line[open.lowerBound..<close.upperBound])
            if let role = firstDCPEXT(entry), let addr = parseProp(entry, key: "Address") {
                out[role] = addr
            }
            i = close.upperBound
        }
        break // first (only) ConnectionMapping line
    }
    return out
}

struct DCPInfo {
    let dcp: Int
    let role: String?        // "DCPEXT0"... (nil on older machines / fallback)
    let product: String?     // e.g. "MAG 274QF X24"; nil = no display attached
    let serial: String?      // change detection only — never identity
    var connected: Bool { product != nil }
}

/// Per-DCP-node info from ioreg. Primary: IOMobileFramebufferShim nodes
/// (one per external display; own properties at pwidth+4, subtree holds the
/// DCPEXT role). Fallback (no Shim found): v1-style ±30-line window.
func parseDCPs(_ text: String) -> (infos: [Int: DCPInfo], roleToAddr: [String: String]) {
    let roleToAddr = parseConnectionMapping(text)
    let lines = text.components(separatedBy: "\n")
    var shimIdx: [(line: Int, pw: Int)] = []
    for (i, l) in lines.enumerated() where l.contains("IOMobileFramebufferShim") && l.contains("<class") {
        shimIdx.append((i, pwidth(l)))
    }
    var map: [Int: DCPInfo] = [:]
    if shimIdx.isEmpty {
        for (i, l) in lines.enumerated() {
            guard let d = parseProp(l, key: "DCPIndex").flatMap(Int.init) else { continue }
            var serial: String? = nil, product: String? = nil
            let lo = max(0, i - 30), hi = min(lines.count - 1, i + 30)
            for j in lo...hi {
                if serial == nil { serial = parseProp(lines[j], key: "AlphanumericSerialNumber") }
                if product == nil { product = parseProp(lines[j], key: "ProductName") }
            }
            map[d] = DCPInfo(dcp: d, role: nil, product: product, serial: serial)
        }
        return (map, roleToAddr)
    }
    for k in shimIdx.indices {
        let start = shimIdx[k].line
        let end = k + 1 < shimIdx.count ? shimIdx[k + 1].line : lines.count
        let pw = shimIdx[k].pw
        var dcp: Int? = nil, role: String? = nil, product: String? = nil, serial: String? = nil
        for j in (start + 1)..<end {
            let l = lines[j]
            if dcp == nil, pwidth(l) == pw + 4, let v = parseProp(l, key: "DCPIndex").flatMap(Int.init) {
                dcp = v
            }
            if role == nil { role = firstDCPEXT(l) }
            if product == nil { product = parseProp(l, key: "ProductName") }
            if serial == nil { serial = parseProp(l, key: "AlphanumericSerialNumber") }
            if dcp != nil && role != nil && product != nil && serial != nil { break }
        }
        if let d = dcp {
            map[d] = DCPInfo(dcp: d, role: role, product: product, serial: serial)
        }
    }
    return (map, roleToAddr)
}

// MARK: - Display snapshot
struct Disp {
    let id: CGDirectDisplayID
    var main: Bool
    var x: Int32
    var y: Int32
    var w: Int32
    var h: Int32
    var unit: Int
    var hz: Double
    var name: String
    var serial: String?
    var portKey: String?     // Thunderbolt Address ("0.2.2") or "dcp<N>"; nil = no ioreg data
    var isMag: Bool
    var isBuiltin: Bool
}

func snapshotDisplays() -> [Disp] {
    var n: UInt32 = 0
    CGGetActiveDisplayList(0, nil, &n)
    var ids = [CGDirectDisplayID](repeating: 0, count: Int(n))
    CGGetActiveDisplayList(n, &ids, &n)
    return ids.map { id in
        let b = CGDisplayBounds(id)
        return Disp(id: id,
                    main: CGDisplayIsMain(id) == 1,
                    x: Int32(b.origin.x), y: Int32(b.origin.y),
                    w: Int32(b.size.width), h: Int32(b.size.height),
                    unit: Int(CGDisplayUnitNumber(id)),
                    hz: CGDisplayCopyDisplayMode(id).map { $0.refreshRate } ?? 0,
                    name: "?", serial: nil, portKey: nil,
                    isMag: false,
                    isBuiltin: CGDisplayIsBuiltin(id) == 1)
    }
}

/// CG display <-> DCP: active EXTERNAL displays in unit order <-> connected
/// DCPs in DCPIndex order. (Verified empirically; count-guarded; a 3rd display
/// without ioreg data — e.g. Sidecar — is allowed ONLY if it sorts after the
/// physical ones in unit order, and is then kept strictly untouched.)
func classify(_ all: [Disp],
              dcpInfos: [Int: DCPInfo],
              roleToAddr: [String: String]) -> (displays: [Disp], problem: String?) {
    var out = all
    let externals = all.filter { !$0.isBuiltin }.sorted { $0.unit < $1.unit }
    let conns = dcpInfos.values.filter { $0.connected }.sorted { $0.dcp < $1.dcp }
    if conns.count > externals.count {
        return (out, "ioreg reports \(conns.count) connected displays but CG sees only " +
                "\(externals.count) external — a connection may still be settling. No changes made; retry in a few seconds.")
    }
    for (i, d) in externals.enumerated() where i < conns.count {
        let info = conns[i]
        let pk = info.role.flatMap { roleToAddr[$0] } ?? "dcp\(info.dcp)"
        for j in out.indices where out[j].id == d.id {
            out[j].serial = info.serial
            out[j].name = info.product ?? "?"
            out[j].portKey = pk
        }
    }
    for j in out.indices where !out[j].isBuiltin {
        out[j].isMag = out[j].name != "?"
            ? out[j].name.contains(MAG_PRODUCT)
            : (out[j].w == MAG_W && out[j].h == MAG_H) // no ioreg data: size fallback
    }
    return (out, nil)
}

// MARK: - State file (port address -> physical side)
struct SideState {
    var sides: [String: String] = [:]   // portKey -> "left"/"right"
    var serials: [String: String] = [:] // portKey -> serial at anchor time (change detection)
    var slotRule: String?               // SlotOrder case name confirmed by wallpaper truth
    var uuidPos: [String: String] = [:] // display UUID -> "x,y,w,h" (cache for wallpaper truth)
    var anchoredEpoch: Int = 0
    var slotEpoch: Int = 0
    var uuidPosEpoch: Int = 0
}

func loadState() -> SideState? {
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: STATE_PATH)),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
    var st = SideState()
    st.sides = (obj["sides"] as? [String: String]) ?? [:]
    st.serials = (obj["serials"] as? [String: String]) ?? [:]
    st.slotRule = obj["slot_rule"] as? String
    st.uuidPos = (obj["uuid_pos"] as? [String: String]) ?? [:]
    st.anchoredEpoch = (obj["anchored_epoch"] as? Int) ?? 0
    st.slotEpoch = (obj["slot_epoch"] as? Int) ?? 0
    st.uuidPosEpoch = (obj["uuid_pos_epoch"] as? Int) ?? 0
    return st.sides.isEmpty ? nil : st
}

func saveState(_ st: SideState) -> Bool {
    var obj: [String: Any] = ["version": 2,
                              "anchored_epoch": st.anchoredEpoch,
                              "slot_epoch": st.slotEpoch,
                              "sides": st.sides,
                              "serials": st.serials]
    if let r = st.slotRule { obj["slot_rule"] = r }
    if !st.uuidPos.isEmpty { obj["uuid_pos"] = st.uuidPos }
    if st.uuidPosEpoch > 0 { obj["uuid_pos_epoch"] = st.uuidPosEpoch }
    guard let data = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]) else { return false }
    do {
        try FileManager.default.createDirectory(atPath: STATE_DIR, withIntermediateDirectories: true)
        try data.write(to: URL(fileURLWithPath: STATE_PATH), options: .atomic)
        return true
    } catch { return false }
}

func magLabel(_ d: Disp, state: SideState?) -> String {
    var base = d.name
    if d.isMag, let pk = d.portKey {
        if let st = state, let side = st.sides[pk] {
            base = "MAG physical \(side) (port \(pk))"
            if let live = d.serial, let rec = st.serials[pk], !rec.isEmpty, live != rec {
                base += "  [WARNING: serial at this port changed — cable/monitor moved? re-anchor with --anchor]"
            }
        } else {
            base = "MAG (port \(pk), unanchored — run --anchor)"
        }
    } else if d.isMag {
        base = "MAG (no ioreg data)"
    } else {
        base = "other (\(d.name)) — untouched"
    }
    return base
}

// MARK: - Slot ordering for "get picture of every desktop"
/// The list order is configuration-dependent (macOS 27, measured 2026-11-30:
/// in the 2-display same-row state it is MAIN-FIRST, not left-to-right). It is
/// never trusted blindly: the empirically determined slot map is persisted in
/// the state file and independent truth (store + agent log) re-verifies it
/// after every run. The rule below is only the fallback for first runs.
enum SlotOrder: Int, CaseIterable {
    case yDescXAsc, xAscYDesc, mainFirstThenYDescXAsc, idAsc, idDesc

    var caseName: String {
        switch self {
        case .yDescXAsc: return "yDescXAsc"
        case .xAscYDesc: return "xAscYDesc"
        case .mainFirstThenYDescXAsc: return "mainFirstThenYDescXAsc"
        case .idAsc: return "idAsc"
        case .idDesc: return "idDesc"
        }
    }
    static func named(_ s: String) -> SlotOrder? { allCases.first { $0.caseName == s } }

    func apply(_ ds: [Disp]) -> [Disp] {
        switch self {
        case .yDescXAsc:
            return ds.sorted { a, b in a.y == b.y ? a.x < b.x : a.y > b.y }
        case .xAscYDesc:
            return ds.sorted { a, b in a.x == b.x ? a.y > b.y : a.x < b.x }
        case .mainFirstThenYDescXAsc:
            return ds.sorted { a, b in
                if a.main != b.main { return b.main }
                return a.y == b.y ? a.x < b.x : a.y > b.y
            }
        case .idAsc:  return ds.sorted { $0.id < $1.id }
        case .idDesc: return ds.sorted { $0.id > $1.id }
        }
    }
}
let PRIMARY_RULE: SlotOrder = .mainFirstThenYDescXAsc

// MARK: - Desktop slot resolution
/// The truth-confirmed rule persisted in the state file, else the default.
/// (The slot order is a function of the current layout — e.g. which display
/// is main — so we persist the RULE, not a fixed port->slot map.)
func effectiveRule(_ st: SideState?) -> SlotOrder {
    if let st, let name = st.slotRule, let r = SlotOrder.named(name) { return r }
    return PRIMARY_RULE
}

/// 1-based desktop index of a display under a rule applied to ds.
func slotOf(_ d: Disp, ds: [Disp], rule: SlotOrder) -> Int {
    let ordered = rule.apply(ds)
    if let j = ordered.firstIndex(where: { $0.id == d.id }) { return j + 1 }
    return 1
}

// MARK: - Plan
/// Toggle: virtual-left MAG -> (0,0) + main; virtual-right MAG -> (-2560,0).
struct Plan {
    var toggle: Bool            // false = repair mode (geometry unchanged)
    var toOrigin: Disp          // toggle: moves to (0,0), becomes main
    var toLeft: Disp            // toggle: moves to (-2560,0)
    var magVirtualLeft: CGDirectDisplayID   // canonical wallpaper: gets LEFT_WP
    var magVirtualRight: CGDirectDisplayID  // canonical wallpaper: gets RIGHT_WP
}

func makePlan(_ ds: [Disp], toggle: Bool) -> Plan? {
    let mags = ds.filter { $0.isMag }
    guard mags.count == 2 else { return nil }
    guard mags.allSatisfy({ $0.w == MAG_W && $0.h == MAG_H && $0.y == 0 }) else { return nil }
    let xs = Set(mags.map { $0.x })
    guard xs == Set([-MAG_W, 0]) || xs == Set([0, MAG_W]) else { return nil }
    guard let mainD = ds.first(where: { $0.main }), mainD.isMag else { return nil }
    let vl = mags.min(by: { $0.x < $1.x })!   // virtual-left MAG (min x)
    let vr = mags.max(by: { $0.x < $1.x })!   // virtual-right MAG (max x)
    return Plan(toggle: toggle,
                toOrigin: vl, toLeft: vr,
                magVirtualLeft: vl.id, magVirtualRight: vr.id)
}

/// Canonical wallpaper for a display given the live MAG geometry.
func canonicalWallpaper(_ id: CGDirectDisplayID, _ ds: [Disp]) -> String? {
    let mags = ds.filter { $0.isMag }
    guard mags.count == 2 else { return nil }
    let vl = mags.min(by: { $0.x < $1.x })!.id
    let vr = mags.max(by: { $0.x < $1.x })!.id
    if id == vl { return LEFT_WP }
    if id == vr { return RIGHT_WP }
    return nil
}

// MARK: - CG geometry (transactional)
func pickMode(_ id: CGDirectDisplayID, curHz: Double) -> (mode: CGDisplayMode, needChange: Bool, note: String) {
    let cur = CGDisplayCopyDisplayMode(id)!
    if abs(curHz - TARGET_HZ) < 0.25 { return (cur, false, "already \(String(format: "%.1f", curHz))Hz — no change") }
    if let arr = CGDisplayCopyAllDisplayModes(id, nil) {
        for i in 0..<CFArrayGetCount(arr) {
            let m = Unmanaged<CGDisplayMode>.fromOpaque(CFArrayGetValueAtIndex(arr, i)).takeUnretainedValue()
            let mw = Int(m.pixelWidth), mh = Int(m.pixelHeight)
            if mw == Int(MAG_W), mh == Int(MAG_H), abs(m.refreshRate - TARGET_HZ) < 0.25 {
                return (m, true, "\(String(format: "%.1f", curHz))Hz -> \(String(format: "%.1f", TARGET_HZ))Hz")
            }
        }
    }
    return (cur, false, "WARNING: no \(String(format: "%.1f", TARGET_HZ))Hz mode found; keeping \(String(format: "%.1f", curHz))Hz")
}

func applyGeometry(_ plan: Plan, all: [Disp],
                   modeOrigin: CGDisplayMode, hzOrigin: Bool,
                   modeLeft: CGDisplayMode, hzLeft: Bool) -> Bool {
    if !plan.toggle && !hzOrigin && !hzLeft { return true } // repair, nothing to do
    var config: CGDisplayConfigRef?
    guard CGBeginDisplayConfiguration(&config) == .success, let c = config else { return false }
    var ok = true
    if hzOrigin, CGConfigureDisplayWithDisplayMode(c, plan.toOrigin.id, modeOrigin, nil) != .success { ok = false }
    if hzLeft, CGConfigureDisplayWithDisplayMode(c, plan.toLeft.id, modeLeft, nil) != .success { ok = false }
    if plan.toggle {
        if ok, CGConfigureDisplayOrigin(c, plan.toOrigin.id, 0, 0) != .success { ok = false }
        if ok, CGConfigureDisplayOrigin(c, plan.toLeft.id, -MAG_W, 0) != .success { ok = false }
    }
    let result: CGError = ok ? CGCompleteDisplayConfiguration(c, .forSession)
                             : CGCancelDisplayConfiguration(c)
    return ok && result == .success
}

// MARK: - Report helpers
func reportLine(_ d: Disp, wp: String?, state: SideState?) -> String {
    let mainStr = d.main ? "main" : "non-main"
    let wpStr = wp.map { (($0 as NSString).lastPathComponent) } ?? "?"
    let hzStr = String(format: "%.1fHz", d.hz)
    let label = magLabel(d, state: state).padding(toLength: 52, withPad: " ", startingAt: 0)
    return "  id=\(d.id) unit=\(d.unit)  \(label)  pos=(\(d.x), \(d.y))  " +
           mainStr.padding(toLength: 8, withPad: " ", startingAt: 0) +
           "  " + hzStr.padding(toLength: 7, withPad: " ", startingAt: 0) +
           "  wp=\(wpStr)"
}

func wpOf(_ d: Disp, in rule: SlotOrder, list: [String], ds: [Disp]) -> String? {
    let ordered = rule.apply(ds)
    guard let i = ordered.firstIndex(where: { $0.id == d.id }), i < list.count else { return nil }
    return list[i]
}

// MARK: - ioreg (fresh every run)
func freshIoreg() -> (infos: [Int: DCPInfo], roleToAddr: [String: String])? {
    guard let r = runCmd(["/usr/sbin/ioreg", "-l", "-w0", "-p", "IOService"]), r.ok else { return nil }
    return parseDCPs(r.out)
}

// MARK: - Main
let args = Array(CommandLine.arguments.dropFirst())
let dryRun = args.contains("--dry-run")
let stateOnly = args.contains("--state")
let repair = args.contains("--repair")
var anchorSide: String? = nil
if let i = args.firstIndex(of: "--anchor") {
    guard i + 1 < args.count, args[i + 1] == "left" || args[i + 1] == "right" else {
        die("--anchor requires 'left' or 'right' (the physical side of the display with the menu bar)")
    }
    anchorSide = args[i + 1]
}

// Lock: refuse to run concurrently (two simultaneous runs fought before).
let lockFD = open(LOCK_PATH, O_CREAT | O_RDWR, 0o644)
if lockFD < 0 { die("cannot open lock file") }
if flock(lockFD, LOCK_EX | LOCK_NB) != 0 {
    die("another swapDisplays is already running — aborting to avoid a fight")
}

// 1. Classify (fresh ioreg + CG snapshot).
guard let io = freshIoreg() else {
    die("ioreg read failed — cannot identify displays. No changes made.")
}
var all = snapshotDisplays()
var cls = classify(all, dcpInfos: io.infos, roleToAddr: io.roleToAddr)
if let problem = cls.problem { all = cls.displays; die(problem) }
all = cls.displays
let mags = all.filter { $0.isMag }
var state = loadState()

// 2. --state: lenient report, no guard rails, exit.
if stateOnly {
    let rule = effectiveRule(state)
    // Independent truth first — it drives the report (cached after the
    // first log-sourced run, so it is fast in steady state).
    var truthNow: [String: String]? = nil
    var truthSource = ""
    if let res = wallpaperTruth(all: all, st: state) {
        truthNow = res.truth
        truthSource = res.source
        if res.source.hasPrefix("agent log"), let st = state {
            var st2 = st
            st2.uuidPos = res.cache
            st2.uuidPosEpoch = Int(Date().timeIntervalSince1970)
            if saveState(st2) { state = st2 }
        }
    }
    let list = wallpaperList() ?? []
    var perId: [CGDirectDisplayID: String] = [:]
    for d in all {
        if let w = truthNow?["\(d.x),\(d.y)"] {
            perId[d.id] = w
        } else {
            let i = slotOf(d, ds: all, rule: rule) - 1
            if i >= 0, i < list.count { perId[d.id] = list[i] }
        }
    }
    print("== swapDisplays: current state ==")
    for d in all { print(reportLine(d, wp: perId[d.id], state: state)) }
    print("wallpaper source: " + (truthNow != nil ? truthSource : "list readback under fallback rule \(rule.caseName) (truth unavailable)"))
    if mags.count == 2, mags.allSatisfy({ $0.y == 0 }) {
        for d in mags {
            let expect = canonicalWallpaper(d.id, all)
            let w = perId[d.id]
            if let expect, let w {
                print("  wallpaper: id \(d.id): " + (w == expect ? "OK" : "WRONG (shows \((w as NSString).lastPathComponent), expected \((expect as NSString).lastPathComponent)) — --repair or a toggle fixes it"))
            }
        }
    }
    if let st = state {
        for (pk, side) in st.sides.sorted(by: { $0.value < $1.value }) {
            print("sides: port \(pk) = \(side)")
        }
    } else {
        print("sides: not anchored (run --anchor when the arrangement looks right)")
    }
    exit(0)
}

// 3. Guard rails (zero changes unless all hold).
guard mags.count == 2 else {
    die("expected exactly two \(MAG_PRODUCT) displays; found \(mags.count). " +
        "All displays: " + all.filter { !$0.isBuiltin }.map { "\($0.name) \($0.w)x\($0.h) unit \($0.unit)" }.joined(separator: " | ") +
        " — is a display unplugged, mirrored, or misdetected? No changes made.")
}
guard mags.allSatisfy({ $0.w == MAG_W && $0.h == MAG_H }) else {
    die("a \(MAG_PRODUCT) display is not at \(MAG_W)x\(MAG_H): " +
        mags.map { "\($0.name) \($0.w)x\($0.h)" }.joined(separator: " | ") +
        " — check System Settings > Displays. No changes made.")
}
guard let mainD = all.first(where: { $0.main }), mainD.isMag else {
    die("the main display is not one of the two \(MAG_PRODUCT) displays. This script never runs " +
        "with the main display on another screen. No changes made.")
}
guard let plan = makePlan(all, toggle: !repair) else {
    die("display layout is not the expected horizontal arrangement (both \(MAG_W)x\(MAG_H) at y=0, " +
        "adjacent, one at the origin) — check System Settings > Displays (mirroring? odd position? " +
        "resolution?) and try again. No changes made.")
}
let others = all.filter { !$0.isMag }

// 4. --anchor: record the current main's side, exit (no changes).
if let anchor = anchorSide {
    guard let pkMain = mainD.portKey,
          let otherMag = mags.first(where: { $0.id != mainD.id }),
          let pkOther = otherMag.portKey else {
        die("cannot determine the port addresses of both MAGs (ioreg data missing) — cannot anchor.")
    }
    guard pkMain != pkOther else {
        die("both MAGs resolve to the same port key (\(pkMain)) — cannot anchor until this is understood.")
    }
    var st = state ?? SideState()
    st.sides = [pkMain: anchor, pkOther: (anchor == "left" ? "right" : "left")]
    st.serials[pkMain] = mainD.serial ?? ""
    st.serials[pkOther] = otherMag.serial ?? ""
    st.anchoredEpoch = Int(Date().timeIntervalSince1970)
    guard saveState(st) else { die("failed to write the state file at \(STATE_PATH)") }
    print("anchored: main (port \(pkMain)) = physical \(anchor); other MAG (port \(pkOther)) = physical \(anchor == "left" ? "right" : "left")")
    print("state file: \(STATE_PATH)")
    exit(0)
}

// 5. Pre-read wallpapers (baseline for "others untouched").
var list: [String]? = nil
for attempt in 1...PRE_READ_ATTEMPTS {
    if let l = wallpaperList() { list = l; break }
    if attempt < PRE_READ_ATTEMPTS { Thread.sleep(forTimeInterval: PRE_READ_DELAY_S) }
}
guard let list = list else {
    die("cannot read the current wallpaper state (System Events failed) — retry. No changes made.")
}
guard list.count == all.count else {
    die("wallpaper list has \(list.count) entries but CG sees \(all.count) displays — " +
        "state is inconsistent (reconnecting?). No changes made; retry in a few seconds.")
}
// Pre-run per-display wallpapers. Prefer the independent truth (position ->
// file, immune to the unstable desktop order); fall back to list + rule.
let rule = effectiveRule(state)
var truthBefore: [String: String]? = nil
if let res = wallpaperTruth(all: all, st: state) {
    truthBefore = res.truth
    if res.source.hasPrefix("agent log"), let st = state {
        var st2 = st
        st2.uuidPos = res.cache
        st2.uuidPosEpoch = Int(Date().timeIntervalSince1970)
        if saveState(st2) { state = st2 }
    }
}
var wpBefore: [CGDirectDisplayID: String] = [:]
if let tb = truthBefore {
    for d in all { if let w = tb["\(d.x),\(d.y)"] { wpBefore[d.id] = w } }
} else {
    for d in all {
        let i = slotOf(d, ds: all, rule: rule) - 1
        if i >= 0, i < list.count { wpBefore[d.id] = list[i] }
    }
}
var boundsBefore: [CGDirectDisplayID: (Int32, Int32)] = [:]
for d in others { boundsBefore[d.id] = (d.x, d.y) }

// 6. Plan + report.
let (modeA, hzChangeA, noteA) = pickMode(plan.toOrigin.id, curHz: plan.toOrigin.hz)
let (modeB, hzChangeB, noteB) = pickMode(plan.toLeft.id, curHz: plan.toLeft.hz)
print("== swapDisplays (\(plan.toggle ? "toggle" : "repair")) ==")
for d in all { print(reportLine(d, wp: wpBefore[d.id], state: state)) }
print("plan:")
if plan.toggle {
    print("  geometry : id \(plan.toOrigin.id) -> (0, 0) [becomes main] ; id \(plan.toLeft.id) -> (-2560, 0)")
} else {
    print("  geometry : unchanged")
}
print("  refresh  : id \(plan.toOrigin.id): " + noteA)
print("  refresh  : id \(plan.toLeft.id): " + noteB)
// Wallpaper plan (canonical target for the post-run geometry).
var post = all
if plan.toggle {
    for i in post.indices where post[i].id == plan.toOrigin.id { post[i].x = 0; post[i].y = 0; post[i].main = true }
    for i in post.indices where post[i].id == plan.toLeft.id { post[i].x = -MAG_W; post[i].y = 0; post[i].main = false }
}
for d in post {
    if d.isMag {
        let target = canonicalWallpaper(d.id, post)!
        print("  wallpaper: id \(d.id) (virtual \(d.x == 0 && d.y == 0 ? "right" : (d.x == -MAG_W ? "left" : "\(d.x)"))) <- \((target as NSString).lastPathComponent)  [desktop slot is derived at runtime]")
    } else {
        print("  wallpaper: id \(d.id) (\(d.name)) — untouched")
    }
}
if let st = state, let preSide = all.first(where: { $0.x == 0 && $0.y == 0 })?.portKey.flatMap({ st.sides[$0] }) {
    if plan.toggle, let postSide = st.sides[plan.toOrigin.portKey ?? ""] {
        print("state: " + (preSide == "right" ? "A" : "B") + " -> " + (postSide == "right" ? "A" : "B"))
    } else {
        print("state: " + (preSide == "right" ? "A (target)" : "B (swapped)"))
    }
} else {
    print("state: (unanchored — run --anchor when the arrangement looks right)")
}

if dryRun {
    print("dry run — nothing changed.")
    exit(0)
}

// 7. Apply geometry (+ refresh).
guard applyGeometry(plan, all: all, modeOrigin: modeA, hzOrigin: hzChangeA,
                    modeLeft: modeB, hzLeft: hzChangeB) else {
    die("display reconfiguration failed and was cancelled — no changes made. Run again after a moment.")
}
Thread.sleep(forTimeInterval: 1.5)
let io2 = freshIoreg()
var all2 = snapshotDisplays()
var cls2 = classify(all2, dcpInfos: io2?.infos ?? [:], roleToAddr: io2?.roleToAddr ?? [:])
if let problem = cls2.problem { all2 = cls2.displays; die(problem) }
all2 = cls2.displays
guard let v1 = all2.first(where: { $0.id == plan.toOrigin.id }),
      let v2 = all2.first(where: { $0.id == plan.toLeft.id }) else {
    die("displays disappeared after the change — aborting, check the connections.")
}
if plan.toggle {
    guard v1.x == 0, v1.y == 0, v1.main, v2.x == -MAG_W, v2.y == 0, !v2.main else {
        die("geometry did not land as planned (id \(v1.id) at (\(v1.x),\(v1.y)) main=\(v1.main); " +
            "id \(v2.id) at (\(v2.x),\(v2.y)) main=\(v2.main)). Run again to try restoring.")
    }
} else {
    guard (v1.x, v1.y) == (plan.toOrigin.x, plan.toOrigin.y),
          (v2.x, v2.y) == (plan.toLeft.x, plan.toLeft.y) else {
        die("geometry changed unexpectedly (repair must not move displays): " +
            "id \(v1.id) at (\(v1.x),\(v1.y)); id \(v2.id) at (\(v2.x),\(v2.y)). Check the displays.")
    }
}

// 8. Apply wallpapers via the DERIVED desktop order, then fight the wallpaper
// agent until the INDEPENDENT TRUTH matches.
//
// The legacy "desktop N" enumeration is NOT a stable function of the display
// geometry: the wallpaper agent has been observed re-sorting it (the order
// flipped after a client-disconnect timeline rebuild, with no geometry
// change at all). So no rule can be trusted in advance. Every pass instead
// re-derives the order from two independent facts: the per-slot list
// (AppleScript) and the per-position truth (wallpaper store + display UUIDs).
// A named slot rule is kept only as an unverified fallback for when the
// truth sources are unavailable.
var truthProblems: [String] = []
var truthNote = ""
var truthResult: [String: String]? = nil

/// Truth read that also keeps the state-file uuid->pos cache fresh
/// (log-sourced results refresh it; the local `state` is kept in sync so
/// later reads in this run hit the fast cached path).
func freshTruth(_ ds: [Disp]) -> [String: String]? {
    guard let res = wallpaperTruth(all: ds, st: state) else { return nil }
    if res.source.hasPrefix("agent log"), let st = state {
        var st2 = st
        st2.uuidPos = res.cache
        st2.uuidPosEpoch = Int(Date().timeIntervalSince1970)
        if saveState(st2) { state = st2 }
    }
    return res.truth
}

/// display id -> 1-based desktop index, from truth (per-position files) and
/// the per-slot list. Requires distinguishable per-display files — identical
/// files make the order ambiguous (a probe is needed).
func deriveSlotMap(ds: [Disp], truth: [String: String], list: [String]) -> [CGDirectDisplayID: Int]? {
    guard list.count == ds.count else { return nil }
    var m: [CGDirectDisplayID: Int] = [:]
    for d in ds {
        guard let tf = truth["\(d.x),\(d.y)"] else { return nil }
        let hits = (0..<list.count).filter { list[$0] == tf }
        guard hits.count == 1 else { return nil }
        m[d.id] = hits[0] + 1
    }
    guard Set(m.values).count == m.count else { return nil }
    return m
}

var slotMap: [CGDirectDisplayID: Int]? = nil
for probeAttempt in 0..<2 {
    if let t = freshTruth(all2), let l = wallpaperList(),
       let m = deriveSlotMap(ds: all2, truth: t, list: l) {
        slotMap = m
        break
    }
    if probeAttempt == 0, others.isEmpty,
       let l0 = wallpaperList(), !l0.isEmpty {
        // Ambiguous: both MAGs show the same file. Probe slot 1 with the
        // other canonical file to make the two displays distinguishable.
        let probe = (l0[0] == LEFT_WP) ? RIGHT_WP : LEFT_WP
        if setDesktopPicture(1, probe) {
            Thread.sleep(forTimeInterval: 3)
            if let t2 = freshTruth(all2), let l2 = wallpaperList(),
               let m = deriveSlotMap(ds: all2, truth: t2, list: l2) {
                slotMap = m
            }
        }
    }
}

if let slotMap = slotMap {
    // Apply via the derived order.
    for d in all2 where d.isMag {
        guard let s = slotMap[d.id] else { continue }
        guard let target = canonicalWallpaper(d.id, all2) else { continue }
        if !setDesktopPicture(s, target) {
            print("[swapDisplays] WARNING: setting desktop \(s) to \((target as NSString).lastPathComponent) did not report success")
        }
    }
    // Fight until the TRUTH (not the list) matches the targets. The desktop
    // order can shift after a set, so re-derive it every pass.
    var stabilized = false
    for _ in 0..<FIGHT_ITERS {
        Thread.sleep(forTimeInterval: FIGHT_DELAY_S)
        guard let t = freshTruth(all2), let l = wallpaperList(), l.count == all2.count else { continue }
        truthResult = t
        let m = deriveSlotMap(ds: all2, truth: t, list: l)
        var ok = true
        for d in all2 {
            guard let w = t["\(d.x),\(d.y)"] else { ok = false; continue }
            if d.isMag {
                guard let target = canonicalWallpaper(d.id, all2) else { continue }
                if w != target {
                    ok = false
                    if let s = m?[d.id] ?? slotMap[d.id] { _ = setDesktopPicture(s, target) }
                }
            } else if let pre = wpBefore[d.id], w != pre, !list.contains(w) {
                // Defensive: an other display's wallpaper changed — restore it.
                ok = false
                if let s = m?[d.id] ?? slotMap[d.id] { _ = setDesktopPicture(s, pre) }
            }
        }
        if ok { stabilized = true; break }
    }
    guard stabilized else {
        let secs = Int(Double(FIGHT_ITERS) * FIGHT_DELAY_S)
        let cur = (truthResult.map { $0.values.sorted().joined(separator: " | ") } ?? "?")
        die("wallpapers did not match the wallpaper truth within \(secs)s. Truth: \(cur). " +
            "Geometry is already \(plan.toggle ? "swapped" : "unchanged"); check the displays and run again.")
    }
    truthNote = "independently verified against the wallpaper store + agent log"
} else {
    // Truth unavailable — fall back to the (unverified) slot rule.
    truthNote = "(independent wallpaper truth unavailable — using the slot rule \(rule.caseName), unverified)"
    print("[swapDisplays] WARNING: " + truthNote)
    for d in all2 where d.isMag {
        let i = slotOf(d, ds: all2, rule: rule)
        guard let target = canonicalWallpaper(d.id, all2) else { continue }
        if !setDesktopPicture(i, target) {
            print("[swapDisplays] WARNING: setting desktop \(i) to \((target as NSString).lastPathComponent) did not report success")
        }
    }
    var stabilized = false
    var lastList: [String]? = nil
    for _ in 0..<FIGHT_ITERS {
        Thread.sleep(forTimeInterval: FIGHT_DELAY_S)
        guard let l = wallpaperList(), l.count == all2.count else { continue }
        lastList = l
        var ok = true
        for d in all2 {
            let i0 = slotOf(d, ds: all2, rule: rule) - 1
            guard i0 >= 0, i0 < l.count else { continue }
            let w = l[i0]
            if d.isMag {
                if let target = canonicalWallpaper(d.id, all2), w != target {
                    ok = false
                    _ = setDesktopPicture(i0 + 1, target)
                }
            } else if let pre = wpBefore[d.id], w != pre {
                ok = false
                _ = setDesktopPicture(i0 + 1, pre)
            }
        }
        if ok { stabilized = true; break }
    }
    guard stabilized else {
        let secs = Int(Double(FIGHT_ITERS) * FIGHT_DELAY_S)
        let cur = (lastList ?? []).joined(separator: " | ")
        die("wallpapers did not stabilize within \(secs)s. Current list: \(cur). " +
            "Geometry is already \(plan.toggle ? "swapped" : "unchanged"); check the displays and run again.")
    }
}

// 8b. Final independent check (the last fight iteration may have ended
// without a fresh truth read).
if truthResult == nil { truthResult = freshTruth(all2) }
if let t = truthResult {
    for d in all2 {
        guard let w = t["\(d.x),\(d.y)"] else { continue }
        if d.isMag {
            if let expect = canonicalWallpaper(d.id, all2), w != expect {
                truthProblems.append("id \(d.id) (port \(d.portKey ?? "?")): wallpaper truth says it shows \((w as NSString).lastPathComponent), expected \((expect as NSString).lastPathComponent)")
            }
        } else if let pre = wpBefore[d.id], w != pre, !list.contains(w) {
            truthProblems.append("id \(d.id) (\(d.name)): wallpaper truth says it shows \((w as NSString).lastPathComponent), expected untouched \((pre as NSString).lastPathComponent)")
        }
    }
}
print("wallpaper verification: " + truthNote)

// 9. Final verification.
let io3 = freshIoreg()
var all3 = snapshotDisplays()
var cls3 = classify(all3, dcpInfos: io3?.infos ?? [:], roleToAddr: io3?.roleToAddr ?? [:])
all3 = cls3.displays
let finalList = wallpaperList() ?? []
var problems: [String] = []
problems += truthProblems
// Wallpaper values: truth first (independent of the slot rule), else list.
func finalWp(_ d: Disp) -> String? {
    if let t = truthResult, let w = t["\(d.x),\(d.y)"] { return w }
    return wpOf(d, in: rule, list: finalList, ds: all3)
}
for d in all3 where d.isMag {
    let w = finalWp(d)
    let expect = canonicalWallpaper(d.id, all3)
    if let expect, let w, w != expect {
        problems.append("id \(d.id): wallpaper is \(w), expected \(expect)")
    }
    if plan.toggle {
        if d.x == 0, d.y == 0 {
            if !d.main { problems.append("id \(d.id): at (0,0) but not main") }
        } else if d.x == -MAG_W, d.y == 0 {
            if d.main { problems.append("id \(d.id): at (-2560,0) but is main") }
        } else {
            problems.append("id \(d.id): at unexpected position (\(d.x), \(d.y))")
        }
    } else if (d.x, d.y) != (d.id == plan.toOrigin.id ? (plan.toOrigin.x, plan.toOrigin.y) : (plan.toLeft.x, plan.toLeft.y)) {
        problems.append("id \(d.id): moved to (\(d.x), \(d.y)) — repair must not move displays")
    }
    if abs(d.hz - TARGET_HZ) > 0.5 && (d.id == plan.toOrigin.id ? hzChangeA : hzChangeB) {
        problems.append("id \(d.id): refresh is \(String(format: "%.1f", d.hz))Hz, expected \(String(format: "%.1f", TARGET_HZ))Hz")
    }
}
for d in all3 where !d.isMag {
    if let pre = boundsBefore[d.id], (d.x, d.y) != pre {
        problems.append("id \(d.id) (\(d.name)): position changed to (\(d.x), \(d.y)) — expected untouched at (\(pre.0), \(pre.1))")
    }
    if let preW = wpBefore[d.id], let w = finalWp(d), w != preW {
        problems.append("id \(d.id) (\(d.name)): wallpaper changed to \(w) — expected untouched (\(preW))")
    }
}

for d in all3 { print(reportLine(d, wp: finalWp(d), state: state)) }
let otherProblems = problems.filter { $0.contains("untouched") || $0.contains("changed to") }
print("other displays (\(others.count)): " + (otherProblems.isEmpty ? "untouched (geometry + wallpaper verified)" : "CHECK PROBLEMS BELOW"))
if let st = state, let pk = all3.first(where: { $0.main && $0.isMag })?.portKey, let side = st.sides[pk] {
    print("main is on the physical \(side) — state " + (side == "right" ? "A (target)" : "B (swapped)"))
}

if problems.isEmpty {
    print("OK: \(plan.toggle ? "toggled" : "repaired") (wallpapers enforced, refresh \(String(format: "%.0f", TARGET_HZ))Hz)." +
          ((!hzChangeA && noteA.contains("WARNING")) || (!hzChangeB && noteB.contains("WARNING")) ?
              "  [WARNING: see refresh notes above]" : ""))
    exit(0)
} else {
    die("verification problems:\n  " + problems.joined(separator: "\n  ") +
        "\nCheck the displays; run again to try restoring.")
}
