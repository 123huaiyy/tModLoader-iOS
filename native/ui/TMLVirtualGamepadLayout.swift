import Foundation
import SwiftUI
import UIKit

// ---- tModLoader iOS Theme System --------------------------------------------

enum TMLHudTheme: Int, CaseIterable, Codable, Identifiable {
    case terrariaStone = 0   // 暗曜石金框（泰拉瑞亚经典，默认）
    case woodMinimal = 1     // 橡木暖铜
    case frostedMinimal = 2  // 极简雾透

    var id: Int { rawValue }

    var displayName: String {
        switch self {
        case .terrariaStone: return "曜石金框"
        case .woodMinimal: return "橡木暖铜"
        case .frostedMinimal: return "极简雾透"
        }
    }

    var fillTop: Color {
        switch self {
        case .terrariaStone: return Color(red: 0.14, green: 0.16, blue: 0.24).opacity(0.76)
        case .woodMinimal: return Color(red: 0.27, green: 0.16, blue: 0.08).opacity(0.76)
        case .frostedMinimal: return Color(red: 0.16, green: 0.16, blue: 0.20).opacity(0.45)
        }
    }

    var fillBottom: Color {
        switch self {
        case .terrariaStone: return Color(red: 0.08, green: 0.09, blue: 0.15).opacity(0.84)
        case .woodMinimal: return Color(red: 0.17, green: 0.10, blue: 0.05).opacity(0.84)
        case .frostedMinimal: return Color(red: 0.10, green: 0.10, blue: 0.13).opacity(0.55)
        }
    }

    var pressedFill: Color {
        switch self {
        case .terrariaStone: return Color(red: 0.30, green: 0.60, blue: 0.90).opacity(0.85)
        case .woodMinimal: return Color(red: 0.78, green: 0.54, blue: 0.22).opacity(0.88)
        case .frostedMinimal: return Color(red: 0.68, green: 0.82, blue: 0.98).opacity(0.76)
        }
    }

    var outerBorder: Color {
        switch self {
        case .terrariaStone: return Color(red: 0.28, green: 0.34, blue: 0.52).opacity(0.92)
        case .woodMinimal: return Color(red: 0.40, green: 0.22, blue: 0.09).opacity(0.92)
        case .frostedMinimal: return Color.white.opacity(0.32)
        }
    }

    var innerRim: Color {
        switch self {
        case .terrariaStone: return Color(red: 0.94, green: 0.78, blue: 0.36).opacity(0.65)
        case .woodMinimal: return Color(red: 0.94, green: 0.77, blue: 0.43).opacity(0.58)
        case .frostedMinimal: return Color.white.opacity(0.18)
        }
    }

    var primaryText: Color { Color(red: 0.96, green: 0.96, blue: 0.98) }
    var secondaryText: Color { Color(red: 0.84, green: 0.86, blue: 0.94).opacity(0.84) }

    var joystickTrackFill: Color {
        switch self {
        case .terrariaStone: return Color(red: 0.10, green: 0.12, blue: 0.18).opacity(0.46)
        case .woodMinimal: return Color(red: 0.18, green: 0.11, blue: 0.06).opacity(0.48)
        case .frostedMinimal: return Color.black.opacity(0.28)
        }
    }

    var joystickKnobTop: Color {
        switch self {
        case .terrariaStone: return Color(red: 0.92, green: 0.78, blue: 0.40).opacity(0.92)
        case .woodMinimal: return Color(red: 0.93, green: 0.76, blue: 0.43).opacity(0.92)
        case .frostedMinimal: return Color.white.opacity(0.78)
        }
    }

    var joystickKnobBottom: Color {
        switch self {
        case .terrariaStone: return Color(red: 0.62, green: 0.46, blue: 0.16).opacity(0.94)
        case .woodMinimal: return Color(red: 0.68, green: 0.46, blue: 0.19).opacity(0.94)
        case .frostedMinimal: return Color.gray.opacity(0.82)
        }
    }
}

enum TMLButtonAccent: String, CaseIterable, Codable, Identifiable {
    case gold
    case emerald
    case coral
    case sky
    case lavender
    case slate

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .gold: return "秘银金"
        case .emerald: return "叶绿"
        case .coral: return "狱岩红"
        case .sky: return "天蓝"
        case .lavender: return "星云紫"
        case .slate: return "精钢灰"
        }
    }

    var tintColor: Color {
        switch self {
        case .gold: return Color(red: 0.96, green: 0.79, blue: 0.34)
        case .emerald: return Color(red: 0.46, green: 0.86, blue: 0.48)
        case .coral: return Color(red: 0.94, green: 0.45, blue: 0.42)
        case .sky: return Color(red: 0.44, green: 0.78, blue: 0.96)
        case .lavender: return Color(red: 0.76, green: 0.58, blue: 0.95)
        case .slate: return Color(red: 0.78, green: 0.82, blue: 0.90)
        }
    }
}

// ---- Virtual Control Definitions --------------------------------------------

enum TMLControlKind: String, CaseIterable, Codable, Identifiable {
    case joystick
    case aimStick
    case dpad
    case faceButton
    case shoulderButton
    case miniButton

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .joystick: return "左移动摇杆"
        case .aimStick: return "右瞄准攻击摇杆"
        case .dpad: return "十字方向键"
        case .faceButton: return "圆键"
        case .shoulderButton: return "肩键条"
        case .miniButton: return "小热键"
        }
    }

    var baseSize: CGSize {
        switch self {
        case .joystick, .aimStick: return CGSize(width: 112, height: 112)
        case .dpad: return CGSize(width: 116, height: 116)
        case .faceButton: return CGSize(width: 54, height: 54)
        case .shoulderButton: return CGSize(width: 66, height: 32)
        case .miniButton: return CGSize(width: 46, height: 30)
        }
    }
}

enum TMLControlAction: Codable, Equatable, Hashable {
    case joystick
    case aimStick(useButton: Int32) // 1=LMB (swing/mine), 3=RMB (interact)
    case dpad
    case key(scancode: Int32, keycode: Int32)
    case hotbarPrev
    case hotbarNext
    case mouseLeft
    case mouseRight
    case keyboardPrompt

    var shortDescription: String {
        switch self {
        case .joystick: return "WASD 移动"
        case .aimStick(let btn): return btn == 3 ? "360° 交互摇杆" : "360° 挥砍/挖掘"
        case .dpad: return "十字键"
        case .key(let sc, _): return TMLKeyCatalog.keyName(forScancode: sc)
        case .hotbarPrev: return "滚轮上 (上一格)"
        case .hotbarNext: return "滚轮下 (下一格)"
        case .mouseLeft: return "左键 (使用/挖掘)"
        case .mouseRight: return "右键 (打开/交互)"
        case .keyboardPrompt: return "弹出输入法"
        }
    }

    func trigger(pressed: Bool) {
        switch self {
        case .joystick, .aimStick, .dpad:
            break
        case .key(let sc, let kc):
            tml_input_push_key(sc, kc, pressed ? 1 : 0)
        case .hotbarPrev:
            if pressed { tml_input_push_mouse_wheel(1) }
        case .hotbarNext:
            if pressed { tml_input_push_mouse_wheel(-1) }
        case .mouseLeft:
            tml_input_push_mouse_button(1, pressed ? 1 : 0, 1, 0, 0)
        case .mouseRight:
            tml_input_push_mouse_button(3, pressed ? 1 : 0, 1, 0, 0)
        case .keyboardPrompt:
            if pressed {
                TMLOverlayHost.shared.promptTextInput(title: "发送键盘文本", initialText: "")
            }
        }
    }
}

struct TMLVirtualControlItem: Identifiable, Codable, Equatable {
    var id: String
    var kind: TMLControlKind
    var label: String
    var sublabel: String
    var symbolName: String?
    var accent: TMLButtonAccent
    var action: TMLControlAction
    var normX: Double
    var normY: Double
    var sizeScale: Double
    var opacityScale: Double

    var isMovementOrAim: Bool {
        kind == .joystick || kind == .aimStick || kind == .dpad
    }

    init(
        id: String = UUID().uuidString,
        kind: TMLControlKind,
        label: String,
        sublabel: String = "",
        symbolName: String? = nil,
        accent: TMLButtonAccent = .gold,
        action: TMLControlAction,
        normX: Double,
        normY: Double,
        sizeScale: Double = 1.0,
        opacityScale: Double = 1.0
    ) {
        self.id = id
        self.kind = kind
        self.label = label
        self.sublabel = sublabel
        self.symbolName = symbolName
        self.accent = accent
        self.action = action
        self.normX = normX
        self.normY = normY
        self.sizeScale = sizeScale
        self.opacityScale = opacityScale
    }
}

// ---- Key Catalog & Presets --------------------------------------------------

struct TMLSDLKeyDef: Identifiable, Hashable {
    var id: Int32 { scancode }
    let name: String
    let scancode: Int32
    let keycode: Int32
}

enum TMLKeyCatalog {
    static let allKeyboardKeys: [TMLSDLKeyDef] = {
        var list: [TMLSDLKeyDef] = [
            TMLSDLKeyDef(name: "Space (跳跃)", scancode: 44, keycode: 32),
            TMLSDLKeyDef(name: "Esc (背包/暂停)", scancode: 41, keycode: 27),
            TMLSDLKeyDef(name: "Tab (透明地图)", scancode: 43, keycode: 9),
            TMLSDLKeyDef(name: "Left Ctrl (智能光标)", scancode: 224, keycode: 1073742048),
            TMLSDLKeyDef(name: "Left Shift (火把/自动)", scancode: 225, keycode: 1073742049),
            TMLSDLKeyDef(name: "Enter (聊天)", scancode: 40, keycode: 13),
        ]
        for i in 0..<26 {
            let letter = String(UnicodeScalar(65 + i)!)
            list.append(TMLSDLKeyDef(name: letter, scancode: Int32(4 + i), keycode: Int32(97 + i)))
        }
        for i in 0..<12 {
            let sc = Int32(58 + i)
            list.append(TMLSDLKeyDef(name: "F\(i + 1)", scancode: sc, keycode: 0x40000000 | sc))
        }
        return list
    }()

    static func keyName(forScancode sc: Int32) -> String {
        allKeyboardKeys.first(where: { $0.scancode == sc })?.name ?? "Key \(sc)"
    }
}

enum TMLLayoutPreset: Int, CaseIterable, Identifiable {
    case dualStickStandard = 0
    case modRichHud = 1
    case dpadClassic = 2
    case touchMinimal = 3

    var id: Int { rawValue }

    var displayName: String {
        switch self {
        case .dualStickStandard: return "双摇杆标准（推荐）"
        case .modRichHud: return "模组扩展全键"
        case .dpadClassic: return "经典十字键"
        case .touchMinimal: return "极简点触"
        }
    }

    var subtitle: String {
        switch self {
        case .dualStickStandard: return "左移动 + 右360°瞄准攻击 + 跳跃/背包/钩爪/加血"
        case .modRichHud: return "双摇杆 + 智能光标(Ctrl) + 增益/坐骑/Mod热键"
        case .dpadClassic: return "十字键移动 + 右摇杆瞄准 + 核心功能键"
        case .touchMinimal: return "隐藏摇杆，纯触屏点击 + 跳跃/背包/右键辅助"
        }
    }

    func makeControls() -> [TMLVirtualControlItem] {
        switch self {
        case .dualStickStandard:
            return [
                TMLVirtualControlItem(id: "l_stick", kind: .joystick, label: "移动", accent: .gold, action: .joystick, normX: 0.13, normY: 0.72),
                TMLVirtualControlItem(id: "r_aim", kind: .aimStick, label: "瞄准", sublabel: "攻击", accent: .coral, action: .aimStick(useButton: 1), normX: 0.85, normY: 0.72),
                TMLVirtualControlItem(id: "btn_jump", kind: .faceButton, label: "跳", sublabel: "Space", accent: .emerald, action: .key(scancode: 44, keycode: 32), normX: 0.73, normY: 0.80),
                TMLVirtualControlItem(id: "btn_hook", kind: .faceButton, label: "钩", sublabel: "E", accent: .sky, action: .key(scancode: 8, keycode: 101), normX: 0.75, normY: 0.62),
                TMLVirtualControlItem(id: "btn_rmb", kind: .faceButton, label: "右", sublabel: "交互", accent: .gold, action: .mouseRight, normX: 0.86, normY: 0.50),
                TMLVirtualControlItem(id: "btn_bag", kind: .miniButton, label: "背包", sublabel: "Esc", accent: .lavender, action: .key(scancode: 41, keycode: 27), normX: 0.92, normY: 0.34),
                TMLVirtualControlItem(id: "btn_heal", kind: .miniButton, label: "血瓶", sublabel: "H", accent: .coral, action: .key(scancode: 11, keycode: 104), normX: 0.08, normY: 0.42),
                TMLVirtualControlItem(id: "btn_ctrl", kind: .miniButton, label: "智能", sublabel: "Ctrl", accent: .sky, action: .key(scancode: 224, keycode: 1073742048), normX: 0.16, normY: 0.42),
                TMLVirtualControlItem(id: "lb_prev", kind: .shoulderButton, label: "LB", sublabel: "上一格", accent: .slate, action: .hotbarPrev, normX: 0.085, normY: 0.14),
                TMLVirtualControlItem(id: "rb_next", kind: .shoulderButton, label: "RB", sublabel: "下一格", accent: .slate, action: .hotbarNext, normX: 0.815, normY: 0.14),
                TMLVirtualControlItem(id: "btn_map", kind: .miniButton, label: "地图", accent: .sky, action: .key(scancode: 16, keycode: 109), normX: 0.18, normY: 0.14),
                TMLVirtualControlItem(id: "btn_kb", kind: .miniButton, label: "键盘", symbolName: "keyboard", accent: .slate, action: .keyboardPrompt, normX: 0.72, normY: 0.14),
            ]
        case .modRichHud:
            var base = TMLLayoutPreset.dualStickStandard.makeControls()
            base.append(contentsOf: [
                TMLVirtualControlItem(id: "btn_buff", kind: .miniButton, label: "增益", sublabel: "B", accent: .emerald, action: .key(scancode: 5, keycode: 98), normX: 0.08, normY: 0.32),
                TMLVirtualControlItem(id: "btn_mount", kind: .miniButton, label: "坐骑", sublabel: "R", accent: .gold, action: .key(scancode: 21, keycode: 114), normX: 0.16, normY: 0.32),
                TMLVirtualControlItem(id: "btn_mod_k", kind: .miniButton, label: "K", sublabel: "Mod", accent: .lavender, action: .key(scancode: 14, keycode: 107), normX: 0.27, normY: 0.14),
                TMLVirtualControlItem(id: "btn_mod_p", kind: .miniButton, label: "P", sublabel: "Boss", accent: .lavender, action: .key(scancode: 19, keycode: 112), normX: 0.34, normY: 0.14),
                TMLVirtualControlItem(id: "btn_mod_f1", kind: .miniButton, label: "F1", accent: .slate, action: .key(scancode: 58, keycode: 1073741882), normX: 0.63, normY: 0.14),
            ])
            return base
        case .dpadClassic:
            var list = TMLLayoutPreset.dualStickStandard.makeControls().filter { $0.kind != .joystick }
            list.insert(TMLVirtualControlItem(id: "l_dpad", kind: .dpad, label: "十字键", accent: .gold, action: .dpad, normX: 0.13, normY: 0.72), at: 0)
            return list
        case .touchMinimal:
            return [
                TMLVirtualControlItem(id: "btn_jump", kind: .faceButton, label: "跳", sublabel: "Space", accent: .emerald, action: .key(scancode: 44, keycode: 32), normX: 0.88, normY: 0.78),
                TMLVirtualControlItem(id: "btn_rmb", kind: .faceButton, label: "右键", accent: .gold, action: .mouseRight, normX: 0.88, normY: 0.60),
                TMLVirtualControlItem(id: "btn_bag", kind: .miniButton, label: "背包", accent: .lavender, action: .key(scancode: 41, keycode: 27), normX: 0.90, normY: 0.14),
                TMLVirtualControlItem(id: "btn_kb", kind: .miniButton, label: "键盘", symbolName: "keyboard", accent: .slate, action: .keyboardPrompt, normX: 0.82, normY: 0.14),
            ]
        }
    }
}

private struct TMLLayoutDTO: Codable {
    var version: Int
    var theme: TMLHudTheme
    var hapticsEnabled: Bool
    var snapToGrid: Bool
    var controls: [TMLVirtualControlItem]
}

final class TMLTouchLayoutStore: ObservableObject {
    static let shared = TMLTouchLayoutStore()

    @Published var theme: TMLHudTheme = .terrariaStone { didSet { persist() } }
    @Published var hapticsEnabled: Bool = true { didSet { persist() } }
    @Published var snapToGrid: Bool = true { didSet { persist() } }
    @Published var controls: [TMLVirtualControlItem] = []

    private var isBootstrapping = false

    private var fileURL: URL {
        let docs = String(cString: tml_bridge_get_documents_dir())
        return URL(fileURLWithPath: docs).appendingPathComponent("tml_touch_layout.json")
    }

    private init() { load() }

    func load() {
        isBootstrapping = true
        defer { isBootstrapping = false }
        if let data = try? Data(contentsOf: fileURL),
           let dto = try? JSONDecoder().decode(TMLLayoutDTO.self, from: data),
           !dto.controls.isEmpty {
            theme = dto.theme
            hapticsEnabled = dto.hapticsEnabled
            snapToGrid = dto.snapToGrid
            controls = dto.controls
        } else {
            theme = .terrariaStone
            hapticsEnabled = true
            snapToGrid = true
            controls = TMLLayoutPreset.dualStickStandard.makeControls()
        }
    }

    func persist() {
        guard !isBootstrapping else { return }
        let dto = TMLLayoutDTO(version: 1, theme: theme, hapticsEnabled: hapticsEnabled, snapToGrid: snapToGrid, controls: controls)
        if let data = try? JSONEncoder().encode(dto) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }

    func applyPreset(_ preset: TMLLayoutPreset) {
        controls = preset.makeControls()
        persist()
    }

    @discardableResult
    func addControl(_ item: TMLVirtualControlItem) -> TMLVirtualControlItem {
        var placed = item
        var nx = placed.normX
        var ny = placed.normY
        for _ in 0..<8 {
            if !controls.contains(where: { abs($0.normX - nx) < 0.04 && abs($0.normY - ny) < 0.06 }) { break }
            nx = min(0.88, max(0.12, nx + 0.045))
            ny = min(0.84, max(0.16, ny + 0.045))
        }
        placed.normX = nx
        placed.normY = ny
        controls.append(placed)
        persist()
        return placed
    }

    func updateControl(_ updated: TMLVirtualControlItem, persistNow: Bool = true) {
        guard let idx = controls.firstIndex(where: { $0.id == updated.id }) else { return }
        controls[idx] = updated
        if persistNow { persist() }
    }

    func deleteControl(id: String) {
        controls.removeAll { $0.id == id }
        persist()
    }

    func fireLightHaptic() {
        guard hapticsEnabled else { return }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }
}
