// Launcher settings, validation and persistence. Shared by the iOS UI, the Mac app's settings window (dm/mac/Launcher.swift) and the native storage regression test.
import Foundation
import Combine

struct Setting: Decodable, Identifiable {
    let env, kind, label, note, def: String
    let section: String?   // heading on the settings screen; absent in older bundles
    let needs: String?     // "<VAR>=<value>": a sub-setting, drawn only while that setting has that value
    let level: String?     // "basic": shown first (the Mac window's Basic settings); any other or none: Advanced settings. The iPhone keeps one list
    let base: Base?        // render scale: the 3D views' size at 1.0, docked and handheld, for the size in pixels (the Mac window)
    struct Base: Decodable { let docked, handheld: [Int] }
    let options: [[String]]?   // choice: [value, label]
    let min, max, step: Double?   // range
    let marks: [[String]]?   // range: [value, label] names for values (Ocarina of Time's 0.25, Potato)
    let on, off: String?   // toggle: the values the variable takes (1 / 0 when not given)
    var id: String { env }
    var sectionTitle: String { section ?? "Game" }
    var basic: Bool { level == "basic" }
    var onValue: String { on ?? "1" }
    var offValue: String { off ?? "0" }
    func isDefault(_ v: String) -> Bool {   // a range compares as numbers (a slider writes 1.00 for 1.0)
        kind == "range" ? abs((Double(v) ?? .nan) - (Double(def) ?? .nan)) < 1e-6 : v == def
    }
    func accepts(_ v: String) -> Bool {   // a saved choice the game still offers
        switch kind {
        case "choice": return options?.contains { $0[0] == v } ?? false
        case "range":
            guard !v.contains(where: { $0 == "x" || $0 == "X" }), let n = Double(v), n.isFinite, let lo = min, let hi = max else { return false }
            return n >= lo && n <= hi
        case "toggle": return v == onValue || v == offValue
        default: return true
        }
    }
    enum CodingKeys: String, CodingKey { case env, kind, label, note, def = "default", section, needs, level, base, options, min, max, step, marks, on, off }
}
struct SettingsFile: Decodable { let settings: [Setting] }

// The Frame rate row offers 40 and 120 only where the screen shows 120 Hz: on an iPhone or iPad the host's reading of the game's screen (front_ios.m front_screen_max_fps:
// 60 on a screen below 120 Hz and in Low Power Mode, where the host holds 30 or 60 anyway, hle_nvn.c fps40_refused / high_cap_tick). The value in use stays listed, so a
// choice made on another screen is not dropped. The Mac app's window keeps every option: its display can change under the window
func offeredOptions(_ s: Setting, current: String?) -> [[String]] {
    let options = s.options ?? []
    #if canImport(UIKit)
    guard s.env == "DM_FPS_TARGET", front_screen_max_fps() < 120 else { return options }
    return options.filter { ($0[0] != "120" && $0[0] != "40") || $0[0] == current }
    #else
    return options
    #endif
}

final class LauncherModel: ObservableObject {
    // The screen's width / height (the iOS launcher sets it from the app's window, as front_ios.m measures it for Wide view), for the render scale's size in pixels with
    // Wide view on; nil keeps 16:9 (the Mac)
    static var screenAspect: Double?
    // This phone's own starting values, and the settings it can't use with why (the iOS launcher sets both before it makes the model, Launcher.swift deviceSetup; the Mac
    // window leaves them empty). A starting value stands in for the game's default (base): Reset returns to it, and a choice equal to it is not stored. A setting the phone
    // can't use starts off, whatever was saved, and its row is drawn disabled with the reason
    static var deviceDefaults: [String: String] = [:]
    static var unavailable: [String: String] = [:]
    let settings: [Setting]
    let fixed: Set<String>      // set by the launch environment: shown, not changed
    let fromLaunch: Set<String>   // the same set (a front end's launch overrides, Xcode; DM_ENV_LAUNCH_KEYS from launcher.c or main.m)
    // Set by an env file (Documents/env.txt, the bundle's dm/env.txt; DM_ENV_FILE_KEYS from main.m): the row starts at that value and the player can still move it
    // (kid-with-sword-remake: an env.txt with DM_RENDER_SCALE no longer locks the Render scale slider). Reset returns to it; a choice equal to it is not stored
    let fromFile: [String: String]
    let ignoreSaved: Bool   // DM_SAVED_CHOICES=0: start from the defaults, and leave the saved choices as they are
    @Published var values: [String: String] = [:]

    private let defaults: UserDefaults

    init(_ settings: [Setting], defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.settings = settings
        let env = ProcessInfo.processInfo.environment
        fromLaunch = Set((env["DM_ENV_LAUNCH_KEYS"] ?? "").split(separator: " ").map(String.init))
        fixed = fromLaunch
        var file: [String: String] = [:]
        for k in (env["DM_ENV_FILE_KEYS"] ?? "").split(separator: " ").map(String.init) where !fromLaunch.contains(k) { file[k] = env[k] }
        fromFile = file
        ignoreSaved = env["DM_SAVED_CHOICES"] == "0"
        if ignoreSaved { fputs("launcher: saved choices ignored (DM_SAVED_CHOICES=0)\n", stderr) }
        for s in settings {
            if fixed.contains(s.env), let v = env[s.env] {
                values[s.env] = v
                if !ignoreSaved, let saved = defaults.object(forKey: "launcher." + s.env) as? String {
                    fputs("launcher: saved choice \(s.env)=\(saved) not used: \(s.env)=\(v) is set (\(fromLaunch.contains(s.env) ? "launch environment" : "env file"))\n", stderr)
                }
                continue
            }
            if !ignoreSaved, let raw = defaults.object(forKey: "launcher." + s.env) {
                if let saved = raw as? String {   // a string: not string(forKey:), which turns a number into one
                    if s.accepts(saved) {
                        values[s.env] = saved
                    } else {
                        fputs("launcher: saved choice \(s.env)=\(saved) ignored: this build does not offer it\n", stderr)
                        values[s.env] = base(s)
                    }
                } else {
                    fputs("launcher: saved choice for \(s.env) ignored: not a string\n", stderr)
                    values[s.env] = base(s)
                }
            } else {
                values[s.env] = base(s)
            }
            if LauncherModel.unavailable[s.env] != nil, s.kind == "toggle" { values[s.env] = s.offValue }
        }
    }
    // A row's starting value: the env file's, when it set one the row takes, else this phone's own (deviceDefaults), else the game's default
    func base(_ s: Setting) -> String {
        if let v = fromFile[s.env], s.accepts(v) { return v }
        // kid-with-sword-remake L9.5: with frame generation on, the render scale starts at 0.50. Frame generation shows every picture, the game's own frames too, at
        // DM_FRAMEGEN_SCALE of the screen (0.5 in the fork's env file: 1072x492 on an iPhone 18 Pro) and MetalFX brings it back up, so 3D drawn at 0.6 (1432x658) was
        // drawn and then shrunk away; at 0.5 (about 1193x548) it is still over what is shown, for about 30% fewer pixels in the game's heaviest passes
        #if os(iOS)
        if s.env == "DM_RENDER_SCALE", LauncherModel.unavailable["DM_FRAMEGEN"] == nil, s.accepts("0.50"),
           (values["DM_FRAMEGEN"] ?? (ignoreSaved ? nil : defaults.object(forKey: "launcher.DM_FRAMEGEN") as? String)) == "1" { return "0.50" }
        #endif
        return LauncherModel.deviceDefaults[s.env].flatMap { s.accepts($0) ? $0 : nil } ?? s.def
    }
    private func isBase(_ s: Setting, _ v: String) -> Bool {
        let b = base(s)
        return s.kind == "range" ? abs((Double(v) ?? .nan) - (Double(b) ?? .nan)) < 1e-6 : v == b   // a slider writes 1.00 for 1.0
    }

    var sections: [String] {
        settings.reduce(into: []) { if !$0.contains($1.sectionTitle) { $0.append($1.sectionTitle) } }
    }
    // A row with "needs" is a sub-setting of the row it names: drawn only while that setting has that value, so a
    // setting that cannot do anything is not offered (an upscaler's detail with the upscaler off, rumble strength
    // with rumble off). A row naming a setting this game does not have stays drawn, as it has nothing to hide behind
    func visible(_ s: Setting) -> Bool {
        guard let n = s.needs, let eq = n.firstIndex(of: "=") else { return true }
        let key = String(n[n.startIndex..<eq]), want = String(n[n.index(after: eq)...])
        guard let v = values[key] else { return true }
        return v == want
    }
    func rows(in section: String) -> [Setting] { settings.filter { $0.sectionTitle == section && visible($0) } }
    // The Mac window: Basic settings first, then Advanced settings, each in the list's sections and order
    func sections(basic: Bool) -> [String] {
        settings.filter { $0.basic == basic }.reduce(into: []) { if !$0.contains($1.sectionTitle) { $0.append($1.sectionTitle) } }
    }
    func rows(in section: String, basic: Bool) -> [Setting] { rows(in: section).filter { $0.basic == basic } }
    // A range's label: its percentage, with the size in pixels for the chosen console mode when the list has the base size (the render scale)
    func rangeLabel(_ s: Setting, _ chosen: Double) -> String {
        let v = chosen
        var p = "\(Int((v * 100).rounded())) %"
        if let name = s.marks?.first(where: { $0.count == 2 && abs((Double($0[0]) ?? -1) - v) < 0.001 })?[1] { p += " · \(name)" }
        guard let b = s.base else { return p }
        let handheld = (values["DM_OPMODE"] ?? "1") == "0", size = handheld ? b.handheld : b.docked
        guard size.count == 2 else { return p }
        var w = Int((Double(size[0]) * v).rounded()); let h = Int((Double(size[1]) * v).rounded())
        // Wide view (Ocarina of Time): the output's width follows the screen at 1080 or 1440 tall, a multiple of 16 (loader.c dm_fps_state_apply), and the game takes the 3D
        // width from the 3D height and the output's shape, rounded down (logs at 0.6: 1432 x 658 for 2352 x 1080, 1909 x 877 for 3136 x 1440)
        if values["DM_WIDE_VIEW"] == "1", let r = LauncherModel.screenAspect, (r >= 1.8 && r <= 2.6) || (r >= 1.3 && r < 1.75) {
            let oh = handheld ? 1080.0 : 1440.0, ow = (oh * r / 16).rounded() * 16
            w = Int((Double(h) * ow / oh).rounded(.down))
        }
        return "\(w) × \(h) (\(p))"
    }
    var changed: Bool { settings.contains { !fixed.contains($0.env) && !isBase($0, values[$0.env] ?? base($0)) } }

    // Reset every launcher choice to the game's defaults on the screen; values fixed by an env file or at launch stay. The saved choices are forgotten when Play applies
    // the defaults (apply() keeps no default), so Quit after Reset keeps them, and a choice a launch override hides is kept
    func reset() {
        for s in settings where !fixed.contains(s.env) { values[s.env] = base(s) }
        fputs("launcher: settings reset to the game's defaults\n", stderr)
    }

    // Before the game starts: every setting not fixed by the launch environment or an env file goes into the environment (DM_LANG replaces the packed language main.m set as a default).
    // With persist=true (Play), only a choice that differs from the game's default is stored so a setting the player left at its default follows a later build's tested defaults.
    // With persist=false (no window: DM_LAUNCHER=0, --no-launcher, or "Show this window at launch" off), the same resolved values (saved choices, else launcher.json defaults) go into the
    // environment without writing UserDefaults.
    func apply(persist: Bool = true) {
        for s in settings {
            let v = values[s.env] ?? base(s)
            if fixed.contains(s.env) { fputs("launcher: \(s.env) kept at \(v) (\(fromLaunch.contains(s.env) ? "launch environment" : "env file"))\n", stderr); continue }
            if persist { store(s, v) }
            setenv(s.env, v, 1)
            let tag = isBase(s, v) ? (fromFile[s.env] != nil ? " (env file)" : "") : (persist ? " (changed)" : " (saved choice)")
            fputs("launcher: \(s.env)=\(v)\(tag)\n", stderr)
        }
    }
    private func store(_ s: Setting, _ v: String) {
        if !ignoreSaved { if isBase(s, v) { defaults.removeObject(forKey: "launcher." + s.env) } else { defaults.set(v, forKey: "launcher." + s.env) } }
    }

    // A choice made while the game runs (the iOS in-game menu, GameMenu.swift): saved as Play saves it, so the settings screen shows it at the next start, and put in the environment.
    // A value an env file or the launch fixed stays
    func choose(_ s: Setting, _ v: String) {
        guard !fixed.contains(s.env), s.accepts(v) else { return }
        values[s.env] = v; store(s, v); setenv(s.env, v, 1)
        fputs("launcher: \(s.env)=\(v) (in-game menu)\n", stderr)
    }
}
