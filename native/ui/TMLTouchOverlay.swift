import SwiftUI
import UIKit

private struct TMLHudHitRectsKey: PreferenceKey {
    static var defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue()) { _, new in new }
    }
}

private extension View {
    func tmlHudHitRegion(_ id: String) -> some View {
        background(
            GeometryReader { geo in
                Color.clear.preference(key: TMLHudHitRectsKey.self, value: [id: geo.frame(in: .global)])
            }
        )
    }
}

// ---- Root Overlay -----------------------------------------------------------

struct TMLRootOverlayView: View {
    @ObservedObject var state: TMLOverlayState
    @ObservedObject var layoutStore: TMLTouchLayoutStore = .shared
    @State private var gearOffsetY: CGFloat = 0

    private var visibleControls: [TMLVirtualControlItem] {
        guard !state.isHudHidden && !state.controllerConnected else { return [] }
        return layoutStore.controls
    }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                if !state.hasEnteredGameLoop && !state.isEditingLayout {
                    TMLLoadingBackdropView(
                        status: state.loadingStatus.isEmpty ? "正在启动 tModLoader 引擎..." : state.loadingStatus,
                        progress: state.loadingProgress,
                        elapsedSeconds: state.loadingElapsedSeconds,
                        memoryText: state.loadingMemoryText,
                        memoryRatio: state.loadingMemoryRatio
                    )
                    .frame(width: geo.size.width, height: geo.size.height)
                    .allowsHitTesting(false)
                }

                if state.isEditingLayout {
                    TMLLayoutEditorOverlayView(
                        state: state,
                        layoutStore: layoutStore,
                        canvasSize: geo.size
                    )
                } else {
                    if state.hasEnteredGameLoop {
                        ForEach(visibleControls) { item in
                            let px = CGFloat(item.normX) * geo.size.width
                            let py = CGFloat(item.normY) * geo.size.height
                            TMLLiveControlNode(
                                item: item,
                                theme: layoutStore.theme,
                                globalScale: CGFloat(state.hudScale),
                                layoutStore: layoutStore
                            )
                            .opacity(max(0.15, min(1.0, state.hudOpacity * item.opacityScale)))
                            .tmlHudHitRegion("ctrl_\(item.id)")
                            .position(x: px, y: py)
                        }
                    }

                    // Right-edge floating utility bar (Hide / Gear / Live FPS & RAM pill)
                    HStack {
                        Spacer()
                        VStack(spacing: 8) {
                            Button {
                                withAnimation(.easeInOut(duration: 0.18)) {
                                    state.isHudHidden.toggle()
                                }
                            } label: {
                                HStack(spacing: 3) {
                                    Image(systemName: state.isHudHidden ? "chevron.left" : "eye.slash")
                                        .font(.system(size: 11, weight: .bold))
                                    Text(state.isHudHidden ? "展开" : "隐藏")
                                        .font(.system(size: 11, weight: .semibold))
                                }
                                .foregroundColor(.white.opacity(0.92))
                                .padding(.horizontal, 9)
                                .padding(.vertical, 5)
                                .background(
                                    Capsule()
                                        .fill(Color(red: 0.12, green: 0.14, blue: 0.22).opacity(state.isHudHidden ? 0.50 : 0.84))
                                        .overlay(Capsule().stroke(Color(red: 0.86, green: 0.72, blue: 0.34).opacity(0.72), lineWidth: 1))
                                )
                            }

                            Button {
                                TMLOverlayHost.shared.openModManager(initialTab: 0)
                            } label: {
                                ZStack {
                                    Circle()
                                        .fill(
                                            LinearGradient(
                                                colors: [Color(red: 0.22, green: 0.26, blue: 0.40), Color(red: 0.11, green: 0.13, blue: 0.21)],
                                                startPoint: .topLeading,
                                                endPoint: .bottomTrailing
                                            )
                                        )
                                        .frame(width: 44, height: 44)
                                        .overlay(Circle().stroke(Color(red: 0.94, green: 0.78, blue: 0.36), lineWidth: 1.8))
                                        .shadow(color: .black.opacity(0.45), radius: 4, x: 0, y: 2)

                                    Image(systemName: "gearshape.fill")
                                        .font(.system(size: 20, weight: .semibold))
                                        .foregroundColor(Color(red: 1.0, green: 0.92, blue: 0.68))
                                }
                            }
                            .opacity(state.isHudHidden ? 0.45 : 0.94)

                            TMLTelemetryPillView(isHudHidden: state.isHudHidden) {
                                state.requestMemoryPurge()
                            }
                        }
                        .offset(y: gearOffsetY)
                        .tmlHudHitRegion("gear")
                        .gesture(
                            DragGesture(minimumDistance: 6)
                                .onChanged { val in
                                    gearOffsetY = max(-140, min(140, val.translation.height))
                                }
                        )
                        .padding(.trailing, 10)
                    }
                }

                if state.hasEnteredGameLoop && !state.loadingStatus.isEmpty {
                    VStack {
                        TMLLoadingStatusBanner(
                            status: state.loadingStatus,
                            progress: state.loadingProgress,
                            elapsedSeconds: state.loadingElapsedSeconds,
                            memoryText: state.loadingMemoryText,
                            memoryRatio: state.loadingMemoryRatio
                        )
                        .padding(.top, 14)
                        Spacer()
                    }
                    .transition(.opacity)
                    .allowsHitTesting(false)
                }

                if let toast = state.toastMessage {
                    VStack {
                        Text(toast)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(
                                Capsule()
                                    .fill(Color(red: 0.12, green: 0.14, blue: 0.22).opacity(0.92))
                                    .overlay(Capsule().stroke(Color(red: 0.92, green: 0.76, blue: 0.38).opacity(0.8), lineWidth: 1))
                            )
                            .padding(.top, state.loadingStatus.isEmpty ? (state.isEditingLayout ? 56 : 14) : 74)
                        Spacer()
                    }
                    .transition(.opacity)
                    .allowsHitTesting(false)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .ignoresSafeArea()
        .onPreferenceChange(TMLHudHitRectsKey.self) { rects in
            TMLOverlayHost.shared.updateHudHitRects(rects)
        }
    }
}

// ---- Telemetry Pill ---------------------------------------------------------

private struct TMLTelemetryPillView: View {
    @ObservedObject var telemetry: TMLTelemetryState = .shared
    let isHudHidden: Bool
    let onTap: () -> Void

    private var fpsColor: Color {
        if telemetry.liveFps >= 50 { return Color(red: 0.45, green: 0.92, blue: 0.56) }
        if telemetry.liveFps >= 25 { return Color(red: 1.0, green: 0.80, blue: 0.34) }
        return Color(red: 1.0, green: 0.46, blue: 0.42)
    }

    private var ramColor: Color {
        if telemetry.liveMemoryRatio >= 0.84 { return Color(red: 1.0, green: 0.46, blue: 0.42) }
        if telemetry.liveMemoryRatio >= 0.68 { return Color(red: 1.0, green: 0.80, blue: 0.34) }
        return Color(red: 0.72, green: 0.88, blue: 1.0)
    }

    var body: some View {
        Button(action: onTap) {
            VStack(spacing: 1) {
                Text(telemetry.liveFps > 0 ? "\(telemetry.liveFps) FPS" : "-- FPS")
                    .font(.system(size: 10, weight: .heavy, design: .monospaced))
                    .foregroundColor(fpsColor)
                if !telemetry.liveMemoryShortText.isEmpty {
                    Text(telemetry.liveMemoryShortText)
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .foregroundColor(ramColor)
                }
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color(red: 0.10, green: 0.12, blue: 0.18).opacity(isHudHidden ? 0.50 : 0.84))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .stroke(Color(red: 0.86, green: 0.72, blue: 0.34).opacity(0.65), lineWidth: 1)
                    )
            )
        }
    }
}

// ---- Direct UIKit Multi-Touch Pad ------------------------------------------

final class TMLDirectTouchUIView: UIView {
    private static let registry = NSHashTable<TMLDirectTouchUIView>.weakObjects()

    var onTouchUpdate: ((CGPoint, CGSize) -> Void)?
    var onTouchEnd: (() -> Void)?
    var circularHitArea: Bool = false
    private weak var activeTouch: UITouch?
    private var isTracking = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isMultipleTouchEnabled = true
        isExclusiveTouch = false
        TMLDirectTouchUIView.registry.add(self)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        guard super.point(inside: point, with: event) else { return false }
        if !circularHitArea { return true }
        let rx = bounds.width * 0.5
        let ry = bounds.height * 0.5
        guard rx > 0 && ry > 0 else { return true }
        let dx = (point.x - rx) / rx
        let dy = (point.y - ry) / ry
        return (dx * dx + dy * dy) <= 1.05
    }

    static func resetAll() {
        let doReset = {
            for view in registry.allObjects { view.forceRelease() }
        }
        if Thread.isMainThread { doReset() } else { DispatchQueue.main.async(execute: doReset) }
    }

    func forceRelease() {
        if activeTouch != nil || isTracking {
            activeTouch = nil
            isTracking = false
            onTouchEnd?()
        }
    }

    override var isHidden: Bool { didSet { if isHidden { forceRelease() } } }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { forceRelease() }
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        if let prev = activeTouch {
            let live = (prev.phase != .ended && prev.phase != .cancelled) && (event?.allTouches?.contains(prev) ?? false)
            if !live { forceRelease() }
        }
        guard activeTouch == nil, let t = touches.first else { return }
        activeTouch = t
        isTracking = true
        onTouchUpdate?(t.location(in: self), bounds.size)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let t = activeTouch, touches.contains(t) else { return }
        onTouchUpdate?(t.location(in: self), bounds.size)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let t = activeTouch, touches.contains(t) else { return }
        forceRelease()
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let t = activeTouch, touches.contains(t) else { return }
        forceRelease()
    }
}

private struct TMLDirectTouchPad: UIViewRepresentable {
    var circular: Bool = false
    let onUpdate: (CGPoint, CGSize) -> Void
    let onEnd: () -> Void

    func makeUIView(context: Context) -> TMLDirectTouchUIView {
        let v = TMLDirectTouchUIView(frame: .zero)
        v.circularHitArea = circular
        v.onTouchUpdate = onUpdate
        v.onTouchEnd = onEnd
        return v
    }

    func updateUIView(_ uiView: TMLDirectTouchUIView, context: Context) {
        uiView.circularHitArea = circular
        uiView.onTouchUpdate = onUpdate
        uiView.onTouchEnd = onEnd
    }
}

// ---- Control Renderers ------------------------------------------------------

private struct TMLLiveControlNode: View {
    let item: TMLVirtualControlItem
    let theme: TMLHudTheme
    let globalScale: CGFloat
    let layoutStore: TMLTouchLayoutStore

    var body: some View {
        let effScale = globalScale * CGFloat(item.sizeScale)
        switch item.kind {
        case .joystick:
            TMLJoystickView(diameter: item.kind.baseSize.width * effScale, theme: theme, isInteractive: true)
        case .aimStick:
            let btn: Int32 = {
                if case .aimStick(let b) = item.action { return b }
                return 1
            }()
            TMLAimStickView(diameter: item.kind.baseSize.width * effScale, theme: theme, accent: item.accent, useButton: btn, isInteractive: true)
        case .dpad:
            TMLDPadView(size: item.kind.baseSize.width * effScale, theme: theme, isInteractive: true)
        case .faceButton, .shoulderButton, .miniButton:
            TMLActionButtonView(item: item, theme: theme, scale: effScale, isInteractive: true, layoutStore: layoutStore)
        }
    }
}

private struct TMLJoystickView: View {
    let diameter: CGFloat
    let theme: TMLHudTheme
    let isInteractive: Bool
    @State private var knobOffset: CGSize = .zero
    @State private var isActive = false

    var body: some View {
        let radius = diameter * 0.5
        let knobDia = diameter * 0.40

        ZStack {
            Circle()
                .fill(theme.joystickTrackFill)
                .frame(width: diameter, height: diameter)
                .overlay(Circle().stroke(theme.outerBorder, lineWidth: 2.0))
                .overlay(Circle().inset(by: 2.0).stroke(theme.innerRim, lineWidth: 1.0))

            Circle()
                .fill(LinearGradient(colors: [theme.joystickKnobTop, theme.joystickKnobBottom], startPoint: .topLeading, endPoint: .bottomTrailing))
                .frame(width: knobDia, height: knobDia)
                .overlay(Circle().stroke(theme.outerBorder, lineWidth: 1.6))
                .scaleEffect(isActive ? 1.06 : 1.0)
                .offset(knobOffset)
        }
        .frame(width: diameter, height: diameter)
        .allowsHitTesting(false)
        .overlay {
            if isInteractive {
                TMLDirectTouchPad(
                    circular: true,
                    onUpdate: { loc, size in
                        let cx = size.width > 0 ? size.width * 0.5 : radius
                        let cy = size.height > 0 ? size.height * 0.5 : radius
                        let travel = max(1, min(cx, cy) * 0.58)
                        isActive = true
                        let dx = loc.x - cx
                        let dy = loc.y - cy
                        let clamped = min(hypot(dx, dy), travel)
                        let angle = atan2(dy, dx)
                        let ox = cos(angle) * clamped
                        let oy = sin(angle) * clamped
                        knobOffset = CGSize(width: ox, height: oy)
                        tml_input_set_joystick(Float(ox / travel), Float(oy / travel))
                    },
                    onEnd: {
                        withAnimation(.spring(response: 0.14, dampingFraction: 0.75)) {
                            knobOffset = .zero
                            isActive = false
                        }
                        tml_input_set_joystick(0, 0)
                    }
                )
            }
        }
    }
}

private struct TMLAimStickView: View {
    let diameter: CGFloat
    let theme: TMLHudTheme
    let accent: TMLButtonAccent
    let useButton: Int32
    let isInteractive: Bool
    @State private var knobOffset: CGSize = .zero
    @State private var isActive = false

    var body: some View {
        let radius = diameter * 0.5
        let knobDia = diameter * 0.40

        ZStack {
            Circle()
                .fill(theme.joystickTrackFill)
                .frame(width: diameter, height: diameter)
                .overlay(Circle().stroke(accent.tintColor.opacity(0.80), lineWidth: 2.0))
                .overlay(Circle().inset(by: 2.2).stroke(theme.innerRim.opacity(0.55), lineWidth: 1.0))

            Image(systemName: "scope")
                .font(.system(size: diameter * 0.20, weight: .semibold))
                .foregroundColor(accent.tintColor.opacity(0.45))

            Circle()
                .fill(LinearGradient(colors: [accent.tintColor, theme.joystickKnobBottom], startPoint: .topLeading, endPoint: .bottomTrailing))
                .frame(width: knobDia, height: knobDia)
                .overlay(Circle().stroke(theme.outerBorder, lineWidth: 1.6))
                .scaleEffect(isActive ? 1.08 : 1.0)
                .offset(knobOffset)
        }
        .frame(width: diameter, height: diameter)
        .allowsHitTesting(false)
        .overlay {
            if isInteractive {
                TMLDirectTouchPad(
                    circular: true,
                    onUpdate: { loc, size in
                        let cx = size.width > 0 ? size.width * 0.5 : radius
                        let cy = size.height > 0 ? size.height * 0.5 : radius
                        let travel = max(1, min(cx, cy) * 0.58)
                        isActive = true
                        let dx = loc.x - cx
                        let dy = loc.y - cy
                        let dist = hypot(dx, dy)
                        let clamped = min(dist, travel)
                        let angle = atan2(dy, dx)
                        let ox = cos(angle) * clamped
                        let oy = sin(angle) * clamped
                        knobOffset = CGSize(width: ox, height: oy)
                        let triggerBtn: Int32 = (dist / travel) > 0.35 ? useButton : 0
                        tml_input_set_aim_stick(Float(ox / travel), Float(oy / travel), 1, triggerBtn)
                    },
                    onEnd: {
                        withAnimation(.spring(response: 0.14, dampingFraction: 0.75)) {
                            knobOffset = .zero
                            isActive = false
                        }
                        tml_input_set_aim_stick(0, 0, 0, 0)
                    }
                )
            }
        }
    }
}

private struct TMLDPadView: View {
    let size: CGFloat
    let theme: TMLHudTheme
    let isInteractive: Bool

    @State private var upHeld = false
    @State private var downHeld = false
    @State private var leftHeld = false
    @State private var rightHeld = false

    private func applyDirs(u: Bool, d: Bool, l: Bool, r: Bool) {
        if u != upHeld { upHeld = u; tml_input_push_key(26, 119, u ? 1 : 0) }
        if d != downHeld { downHeld = d; tml_input_push_key(22, 115, d ? 1 : 0) }
        if l != leftHeld { leftHeld = l; tml_input_push_key(4, 97, l ? 1 : 0) }
        if r != rightHeld { rightHeld = r; tml_input_push_key(7, 100, r ? 1 : 0) }
    }

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(theme.joystickTrackFill)
                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(theme.outerBorder, lineWidth: 1.8))

            VStack(spacing: 4) {
                Image(systemName: "chevron.up").foregroundColor(upHeld ? theme.pressedFill : theme.primaryText)
                HStack(spacing: size * 0.24) {
                    Image(systemName: "chevron.left").foregroundColor(leftHeld ? theme.pressedFill : theme.primaryText)
                    Image(systemName: "chevron.right").foregroundColor(rightHeld ? theme.pressedFill : theme.primaryText)
                }
                Image(systemName: "chevron.down").foregroundColor(downHeld ? theme.pressedFill : theme.primaryText)
            }
            .font(.system(size: max(12, size * 0.16), weight: .bold))
        }
        .frame(width: size, height: size)
        .allowsHitTesting(false)
        .overlay {
            if isInteractive {
                TMLDirectTouchPad(
                    circular: false,
                    onUpdate: { loc, sz in
                        let cx = sz.width * 0.5
                        let cy = sz.height * 0.5
                        let dx = (loc.x - cx) / max(1, cx)
                        let dy = (loc.y - cy) / max(1, cy)
                        applyDirs(u: dy < -0.25, d: dy > 0.25, l: dx < -0.25, r: dx > 0.25)
                    },
                    onEnd: {
                        applyDirs(u: false, d: false, l: false, r: false)
                    }
                )
            }
        }
    }
}

private struct TMLActionButtonView: View {
    let item: TMLVirtualControlItem
    let theme: TMLHudTheme
    let scale: CGFloat
    let isInteractive: Bool
    let layoutStore: TMLTouchLayoutStore
    @State private var isPressed = false

    var body: some View {
        let w = item.kind.baseSize.width * scale
        let h = item.kind.baseSize.height * scale
        let isCircle = (item.kind == .faceButton)
        let corner = isCircle ? w * 0.5 : max(8, h * 0.32)

        ZStack {
            RoundedRectangle(cornerRadius: corner, style: .continuous)
                .fill(isPressed
                      ? LinearGradient(colors: [theme.pressedFill, theme.pressedFill], startPoint: .top, endPoint: .bottom)
                      : LinearGradient(colors: [theme.fillTop, theme.fillBottom], startPoint: .topLeading, endPoint: .bottomTrailing))
                .overlay(RoundedRectangle(cornerRadius: corner, style: .continuous).stroke(theme.outerBorder, lineWidth: 1.8))
                .overlay(RoundedRectangle(cornerRadius: max(4, corner - 1.5), style: .continuous).inset(by: 1.8).stroke(item.accent.tintColor.opacity(0.68), lineWidth: 1.2))
                .shadow(color: .black.opacity(0.30), radius: 3, x: 0, y: 1.5)

            VStack(spacing: 0) {
                if let sym = item.symbolName, !sym.isEmpty {
                    Image(systemName: sym)
                        .font(.system(size: max(12, h * 0.36), weight: .bold))
                        .foregroundColor(theme.primaryText)
                } else {
                    Text(item.label)
                        .font(.system(size: max(11, h * (item.sublabel.isEmpty ? 0.36 : 0.32)), weight: .heavy, design: .rounded))
                        .foregroundColor(item.accent.tintColor)
                        .lineLimit(1)
                        .minimumScaleFactor(0.65)
                }
                if !item.sublabel.isEmpty {
                    Text(item.sublabel)
                        .font(.system(size: max(8, h * 0.18), weight: .semibold))
                        .foregroundColor(theme.secondaryText)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 4)
        }
        .frame(width: w, height: h)
        .scaleEffect(isPressed ? 0.92 : 1.0)
        .allowsHitTesting(false)
        .overlay {
            if isInteractive {
                TMLDirectTouchPad(
                    circular: isCircle,
                    onUpdate: { _, _ in
                        if !isPressed {
                            isPressed = true
                            layoutStore.fireLightHaptic()
                            item.action.trigger(pressed: true)
                        }
                    },
                    onEnd: {
                        if isPressed {
                            isPressed = false
                            item.action.trigger(pressed: false)
                        }
                    }
                )
            }
        }
    }
}

// ---- Interactive Layout Editor ----------------------------------------------

private struct TMLLayoutEditorOverlayView: View {
    @ObservedObject var state: TMLOverlayState
    @ObservedObject var layoutStore: TMLTouchLayoutStore
    let canvasSize: CGSize
    @State private var selectedId: String? = nil

    var body: some View {
        ZStack {
            Color.black.opacity(0.42).ignoresSafeArea()

            VStack {
                HStack(spacing: 10) {
                    Text("按键布局编辑器（直接拖动移动）")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundColor(.white)
                    Spacer()
                    Menu("切换预设") {
                        ForEach(TMLLayoutPreset.allCases) { p in
                            Button(p.displayName) { layoutStore.applyPreset(p) }
                        }
                    }
                    .buttonStyle(.bordered)
                    .tint(.yellow)

                    Button("完成保存") {
                        layoutStore.persist()
                        state.isEditingLayout = false
                        TMLOverlayHost.shared.openModManager(initialTab: 2)
                    }
                    .buttonStyle(.borderedProminent)
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
                Spacer()
            }

            ForEach(layoutStore.controls) { item in
                let px = CGFloat(item.normX) * canvasSize.width
                let py = CGFloat(item.normY) * canvasSize.height
                let effScale = CGFloat(state.hudScale) * CGFloat(item.sizeScale)
                ZStack {
                    TMLLiveControlNode(item: item, theme: layoutStore.theme, globalScale: CGFloat(state.hudScale), layoutStore: layoutStore)
                        .opacity(0.88)
                        .overlay(
                            RoundedRectangle(cornerRadius: 10)
                                .stroke(selectedId == item.id ? Color.yellow : Color.white.opacity(0.5), lineWidth: selectedId == item.id ? 2.5 : 1)
                        )
                }
                .frame(width: item.kind.baseSize.width * effScale, height: item.kind.baseSize.height * effScale)
                .position(x: px, y: py)
                .onTapGesture { selectedId = item.id }
                .gesture(
                    DragGesture()
                        .onChanged { val in
                            selectedId = item.id
                            var updated = item
                            updated.normX = min(0.95, max(0.05, Double(val.location.x / max(1, canvasSize.width))))
                            updated.normY = min(0.95, max(0.05, Double(val.location.y / max(1, canvasSize.height))))
                            layoutStore.updateControl(updated, persistNow: false)
                        }
                        .onEnded { _ in
                            layoutStore.persist()
                        }
                )
            }

            if let sid = selectedId, let item = layoutStore.controls.first(where: { $0.id == sid }) {
                VStack {
                    Spacer()
                    HStack(spacing: 12) {
                        Text(item.label).font(.caption.bold()).foregroundColor(.white)
                        Text("大小").font(.caption2).foregroundColor(.white.opacity(0.8))
                        Slider(
                            value: Binding(
                                get: { item.sizeScale },
                                set: { v in
                                    var u = item
                                    u.sizeScale = v
                                    layoutStore.updateControl(u, persistNow: true)
                                }
                            ),
                            in: 0.65...1.60, step: 0.05
                        )
                        .frame(width: 140)
                        Button(role: .destructive) {
                            layoutStore.deleteControl(id: item.id)
                            selectedId = nil
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.bordered)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(Color(red: 0.12, green: 0.14, blue: 0.22).opacity(0.95), in: Capsule())
                    .padding(.bottom, 16)
                }
            }
        }
    }
}

// ---- Startup Loading Backdrop & Progress Banner ----------------------------

private struct TMLLoadingBackdropView: View {
    let status: String
    let progress: Double
    let elapsedSeconds: Int
    let memoryText: String
    let memoryRatio: Double

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [
                    Color(red: 0.05, green: 0.08, blue: 0.14),
                    Color(red: 0.09, green: 0.15, blue: 0.25),
                    Color(red: 0.05, green: 0.08, blue: 0.13)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            .ignoresSafeArea()

            VStack(spacing: 16) {
                VStack(spacing: 6) {
                    Text("Terraria · tModLoader 1.4.4.9")
                        .font(.system(size: 24, weight: .heavy, design: .rounded))
                        .foregroundColor(Color(red: 1.0, green: 0.90, blue: 0.56))
                    Text("iOS ARM64 · Mono 9 解释器运行时 · OpenGL ES 3.0")
                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                        .foregroundColor(.white.opacity(0.72))
                }

                TMLLoadingStatusBanner(
                    status: status,
                    progress: progress,
                    elapsedSeconds: elapsedSeconds,
                    memoryText: memoryText,
                    memoryRatio: memoryRatio
                )

                Text("首次冷启动需构建图鉴、物品样本与合成配方（约 15–40 秒），点击右侧齿轮可实时查看日志与模组")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundColor(.white.opacity(0.65))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 36)
            }
        }
    }
}

private struct TMLLoadingStatusBanner: View {
    let status: String
    let progress: Double
    let elapsedSeconds: Int
    let memoryText: String
    let memoryRatio: Double

    private var elapsedText: String {
        String(format: "%02d:%02d", elapsedSeconds / 60, elapsedSeconds % 60)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                ProgressView()
                    .progressViewStyle(.circular)
                    .tint(Color(red: 1.0, green: 0.85, blue: 0.42))
                    .scaleEffect(0.82)

                Text(status)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundColor(.white)
                    .lineLimit(1)

                Spacer(minLength: 4)

                Text("\(Int((min(1.0, max(0.0, progress)) * 100.0).rounded()))%")
                    .font(.system(size: 11.5, weight: .heavy, design: .monospaced))
                    .foregroundColor(Color(red: 1.0, green: 0.92, blue: 0.52))

                if !memoryText.isEmpty {
                    Text(memoryText)
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .foregroundColor(memoryRatio >= 0.82 ? .red : .green)
                }

                Text(elapsedText)
                    .font(.system(size: 11.5, weight: .bold, design: .monospaced))
                    .foregroundColor(Color(red: 0.85, green: 0.90, blue: 1.0))
            }

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.black.opacity(0.45))
                    Capsule()
                        .fill(LinearGradient(colors: [Color(red: 0.95, green: 0.72, blue: 0.24), Color(red: 0.40, green: 0.86, blue: 0.54)], startPoint: .leading, endPoint: .trailing))
                        .frame(width: max(8, geo.size.width * CGFloat(min(1.0, max(0.02, progress)))))
                }
            }
            .frame(height: 6)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .frame(maxWidth: 560)
        .background(
            RoundedRectangle(cornerRadius: 14)
                .fill(Color(red: 0.10, green: 0.12, blue: 0.20).opacity(0.92))
                .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color(red: 0.92, green: 0.76, blue: 0.36).opacity(0.82), lineWidth: 1.2))
        )
    }
}
