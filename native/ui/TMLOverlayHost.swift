import QuartzCore
import SwiftUI
import UIKit

/// Landscape-locked hosting controller for modal Mod Manager & Steam Workshop sheets.
private final class TMLLandscapeHostingController<Content: View>: UIHostingController<Content> {
    var onDismiss: (() -> Void)?
    private var didNotifyDismiss = false
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { .landscape }
    override var preferredInterfaceOrientationForPresentation: UIInterfaceOrientation { .landscapeRight }
    override var prefersStatusBarHidden: Bool { true }

    func invokeDismissOnce() {
        guard !didNotifyDismiss else { return }
        didNotifyDismiss = true
        onDismiss?()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed || presentingViewController == nil {
            invokeDismissOnce()
        }
    }

    deinit {
        if !didNotifyDismiss, let cb = onDismiss {
            didNotifyDismiss = true
            DispatchQueue.main.async(execute: cb)
        }
    }
}

/// Passthrough UIView routing HUD hits to SwiftUI while passing world touches straight to SDL2 EAGL view.
final class TMLPassthroughView: UIView {
    private var lastBoundsSize: CGSize = .zero

    override func layoutSubviews() {
        super.layoutSubviews()
        for sub in subviews where sub.frame != bounds {
            sub.frame = bounds
        }
        if let win = superview as? UIWindow, win.subviews.last !== self {
            win.bringSubviewToFront(self)
        }
        if bounds.size.width > 0 && bounds.size.height > 0 && bounds.size != lastBoundsSize {
            lastBoundsSize = bounds.size
            tml_sdl_notify_window_bounds_changed()
        }
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let winPt = convert(point, to: nil)
        guard TMLOverlayHost.shared.isPointInHud(winPt) else {
            return nil
        }
        let hit = super.hitTest(point, with: event)
        return (hit === self) ? nil : hit
    }
}

/// Isolated live telemetry store so 2.5s FPS/RAM refreshes never interrupt active virtual sticks.
final class TMLTelemetryState: ObservableObject {
    static let shared = TMLTelemetryState()

    @Published var liveMemoryShortText: String = ""
    @Published var liveMemoryFullText: String = ""
    @Published var liveMemoryRatio: Double = 0.0
    @Published var liveFps: Int = 0
    @Published var liveFrameMs: Int = 0
    @Published var isJitEnabled: Bool = false
    @Published var jitStatusText: String = "解释器模式（兼容免 JIT）"
    @Published var maxDisplayFps: Int = 60
    @Published var thermalState: Int = 0
    @Published var effectiveTargetFps: Int = 60
    @Published var liveResolutionText: String = ""

    private init() {}
}

final class TMLOverlayState: ObservableObject {
    static let shared = TMLOverlayState()

    @Published var isModManagerPresented: Bool = false
    @Published var selectedSheetTab: Int = 0 // 0=Mods, 1=Workshop, 2=Perf/HUD, 3=Logs
    @Published var isEditingLayout: Bool = false
    @Published var isHudHidden: Bool = false {
        didSet {
            if isHudHidden {
                TMLDirectTouchUIView.resetAll()
                tml_sdl_reset_touches()
            }
        }
    }
    @Published var controllerConnected: Bool = false
    @Published var isGameMenuActive: Bool = true
    @Published var hasEnteredGameLoop: Bool = false
    @Published var hudOpacity: Double = 0.78 { didSet { saveConfig() } }
    @Published var hudScale: Double = 1.0 { didSet { saveConfig() } }
    @Published var toastMessage: String? = nil

    @Published var loadingStatus: String = "正在初始化 Mono 9 与 tModLoader..."
    @Published var loadingProgress: Double = 0.02
    @Published var loadingElapsedSeconds: Int = 0
    @Published var loadingMemoryText: String = ""
    @Published var loadingMemoryRatio: Double = 0.0

    @Published var targetFpsMode: Int = 0 {
        didSet {
            tml_touch_set_target_fps_mode(Int32(targetFpsMode))
            saveConfig()
        }
    }
    @Published var autoThermalGuard: Bool = true {
        didSet {
            tml_touch_set_auto_thermal_guard(autoThermalGuard ? 1 : 0)
            saveConfig()
        }
    }
    @Published var renderResolutionMode: Int = 0 {
        didSet {
            if !isLoadingConfig {
                tml_touch_set_render_resolution_mode(Int32(renderResolutionMode))
            }
            saveConfig()
            if !isLoadingConfig {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                    self?.refreshTelemetryLocked()
                }
            }
        }
    }

    private var toastTimer: Timer?
    private var loadingTimer: Timer?
    private var telemetryTimer: Timer?
    private var loadingStartDate: Date = Date()
    private var isLoadingConfig: Bool = false
    private static let defaultsKey = "TMLTouchConfigV1"

    private init() {
        loadConfig()
        tml_touch_set_target_fps_mode(Int32(targetFpsMode))
        tml_touch_set_auto_thermal_guard(autoThermalGuard ? 1 : 0)
        tml_touch_set_render_resolution_mode(Int32(renderResolutionMode))
        NotificationCenter.default.addObserver(
            forName: UIApplication.willResignActiveNotification,
            object: nil,
            queue: .main
        ) { _ in
            TMLDirectTouchUIView.resetAll()
            tml_sdl_reset_touches()
        }
        DispatchQueue.main.async {
            if !self.loadingStatus.isEmpty {
                self.startLoadingTimerLocked()
            }
            self.startTelemetryTimerLocked()
        }
    }

    func setLoadingStatus(_ status: String) {
        setLoadingProgress(nil, status: status)
    }

    func setLoadingProgress(_ progress: Double?, status: String) {
        let applyUpdate = {
            if self.hasEnteredGameLoop && !status.isEmpty {
                return
            }
            let wasEmpty = self.loadingStatus.isEmpty
            let statusChanged = (self.loadingStatus != status)
            self.loadingStatus = status
            if status.isEmpty {
                self.loadingProgress = 1.0
                self.loadingTimer?.invalidate()
                self.loadingTimer = nil
            } else {
                if let p = progress {
                    let clamped = min(0.99, max(0.01, p))
                    self.loadingProgress = wasEmpty ? clamped : max(self.loadingProgress, clamped)
                }
                if self.loadingTimer == nil {
                    self.loadingStartDate = Date()
                    self.loadingElapsedSeconds = 0
                    self.startLoadingTimerLocked()
                } else {
                    self.loadingElapsedSeconds = max(0, Int(Date().timeIntervalSince(self.loadingStartDate)))
                    self.refreshTelemetryLocked()
                }
            }
            if Thread.isMainThread {
                TMLOverlayHost.shared.pumpRunLoopDuringLoading(force: status.isEmpty || statusChanged)
            }
        }
        if Thread.isMainThread {
            applyUpdate()
        } else {
            DispatchQueue.main.async(execute: applyUpdate)
        }
    }

    private func refreshTelemetryLocked() {
        let tel = TMLTelemetryState.shared
        var fp: Int32 = 0
        var total: Int32 = 0
        tml_bridge_get_memory_snapshot(&fp, &total)
        if total > 0 {
            let fpGb = Double(fp) / 1024.0
            let totalGb = Double(total) / 1024.0
            let ratio = min(1.0, max(0.0, Double(fp) / Double(total)))
            if !loadingStatus.isEmpty {
                loadingMemoryText = String(format: "%.1f/%.1fG", fpGb, totalGb)
                loadingMemoryRatio = ratio
            }
            tel.liveMemoryShortText = String(format: "%.1fG", fpGb)
            tel.liveMemoryFullText = String(format: "%.2f / %.1f GB（剩余 %d MB）", fpGb, totalGb, max(0, Int(total - fp)))
            tel.liveMemoryRatio = ratio
        }
        var fps: Int32 = 0
        var frameMs: Int32 = 0
        tml_bridge_get_fps_snapshot(&fps, &frameMs)
        tel.liveFps = Int(fps)
        tel.liveFrameMs = Int(frameMs)
        tel.isJitEnabled = tml_bridge_is_jit_enabled() != 0
        if let cstr = tml_bridge_get_jit_status_text() {
            tel.jitStatusText = String(cString: cstr)
        }
        tel.maxDisplayFps = max(60, Int(tml_sdl_get_max_display_fps()))
        tel.thermalState = Int(tml_bridge_get_thermal_state())
        tel.effectiveTargetFps = Int(tml_bridge_get_effective_target_fps())
        var dw: Int32 = 0
        var dh: Int32 = 0
        tml_sdl_get_drawable_size(&dw, &dh)
        if dw > 0 && dh > 0 {
            tel.liveResolutionText = "\(dw) × \(dh)"
        }
    }

    private func startTelemetryTimerLocked() {
        telemetryTimer?.invalidate()
        refreshTelemetryLocked()
        telemetryTimer = Timer.scheduledTimer(withTimeInterval: 2.5, repeats: true) { [weak self] _ in
            self?.refreshTelemetryLocked()
        }
    }

    private func startLoadingTimerLocked() {
        loadingTimer?.invalidate()
        refreshTelemetryLocked()
        loadingTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            if self.loadingStatus.isEmpty {
                self.loadingTimer?.invalidate()
                self.loadingTimer = nil
                return
            }
            self.loadingElapsedSeconds = max(0, Int(Date().timeIntervalSince(self.loadingStartDate)))
            self.refreshTelemetryLocked()
        }
    }

    func refreshMemoryNow() {
        DispatchQueue.main.async { [weak self] in
            self?.refreshTelemetryLocked()
        }
    }

    func refreshLoadingElapsedAndTelemetry() {
        guard Thread.isMainThread else { return }
        if !loadingStatus.isEmpty {
            loadingElapsedSeconds = max(0, Int(Date().timeIntervalSince(loadingStartDate)))
        }
        refreshTelemetryLocked()
    }

    func requestMemoryPurge() {
        tml_bridge_request_memory_purge()
        showToast("已请求 .NET GC 内存压缩与清理", duration: 2.2)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            self?.refreshTelemetryLocked()
        }
    }

    func showToast(_ message: String, duration: TimeInterval = 2.6) {
        DispatchQueue.main.async {
            self.toastMessage = message
            self.toastTimer?.invalidate()
            self.toastTimer = Timer.scheduledTimer(withTimeInterval: duration, repeats: false) { [weak self] _ in
                DispatchQueue.main.async { self?.toastMessage = nil }
            }
        }
    }

    private struct ConfigDTO: Codable {
        var hudOpacity: Double
        var hudScale: Double
        var targetFpsMode: Int
        var autoThermalGuard: Bool
        var renderResolutionMode: Int
    }

    private var configURL: URL {
        let docs = String(cString: tml_bridge_get_documents_dir())
        return URL(fileURLWithPath: docs).appendingPathComponent("tml_touch_config.json")
    }

    func loadConfig() {
        let disk = try? Data(contentsOf: configURL)
        let backup = UserDefaults.standard.data(forKey: Self.defaultsKey)
        guard let data = disk ?? backup,
              let dto = try? JSONDecoder().decode(ConfigDTO.self, from: data) else { return }
        isLoadingConfig = true
        defer { isLoadingConfig = false }
        hudOpacity = max(0.25, min(1.0, dto.hudOpacity))
        hudScale = max(0.7, min(1.4, dto.hudScale))
        if (0...3).contains(dto.targetFpsMode) { targetFpsMode = dto.targetFpsMode }
        autoThermalGuard = dto.autoThermalGuard
        if (0...3).contains(dto.renderResolutionMode) { renderResolutionMode = dto.renderResolutionMode }
    }

    func saveConfig() {
        if isLoadingConfig { return }
        let dto = ConfigDTO(
            hudOpacity: hudOpacity,
            hudScale: hudScale,
            targetFpsMode: targetFpsMode,
            autoThermalGuard: autoThermalGuard,
            renderResolutionMode: renderResolutionMode
        )
        if let data = try? JSONEncoder().encode(dto) {
            try? data.write(to: configURL, options: .atomic)
            UserDefaults.standard.set(data, forKey: Self.defaultsKey)
        }
    }
}

final class TMLOverlayHost {
    static let shared = TMLOverlayHost()
    private weak var hostWindow: UIWindow?
    private var overlayContainer: TMLPassthroughView?
    private var hostingController: UIHostingController<TMLRootOverlayView>?
    private weak var presentedModManager: UIViewController?
    private var isPromptingText = false
    private var hudHitRects: [String: CGRect] = [:]
    private var gameLoopStarted = false
    private var lastPumpUptime: CFTimeInterval = 0
    private var lastElapsedRefreshUptime: CFTimeInterval = 0
    private var isPumpingRunLoop = false

    func notifyGameLoopStarted() {
        gameLoopStarted = true
        DispatchQueue.main.async {
            TMLOverlayState.shared.hasEnteredGameLoop = true
            TMLOverlayState.shared.setLoadingProgress(1.0, status: "")
            self.ensureOverlayOnTop(in: nil)
        }
    }

    func pumpRunLoopDuringLoading(force: Bool = false) {
        guard Thread.isMainThread, !isPumpingRunLoop, overlayContainer != nil else { return }
        if !gameLoopStarted { ensureOverlayOnTop(in: nil) }
        let now = CACurrentMediaTime()
        let minInterval: CFTimeInterval = gameLoopStarted ? 0.20 : 0.06
        if !force && (now - lastPumpUptime) < minInterval { return }
        lastPumpUptime = now
        if (now - lastElapsedRefreshUptime) >= 0.45 && !TMLOverlayState.shared.loadingStatus.isEmpty {
            lastElapsedRefreshUptime = now
            TMLOverlayState.shared.refreshLoadingElapsedAndTelemetry()
        }
        isPumpingRunLoop = true
        defer { isPumpingRunLoop = false }
        if force {
            hostingController?.view.setNeedsLayout()
            hostingController?.view.layoutIfNeeded()
        }
        CFRunLoopRunInMode(CFRunLoopMode.defaultMode, force ? 0.025 : 0.008, false)
        if force {
            CATransaction.flush()
        }
    }

    func updateHudHitRects(_ rects: [String: CGRect]) {
        hudHitRects = rects
    }

    func isPointInHud(_ windowPoint: CGPoint) -> Bool {
        if TMLOverlayState.shared.isEditingLayout { return true }
        for rect in hudHitRects.values where !rect.isEmpty {
            if rect.insetBy(dx: -2, dy: -2).contains(windowPoint) { return true }
        }
        return false
    }

    private func configureEaglMultitouch(in view: UIView?) {
        guard let view else { return }
        if view.layer is CAEAGLLayer {
            view.isMultipleTouchEnabled = true
            view.isExclusiveTouch = false
        }
        for sub in view.subviews {
            configureEaglMultitouch(in: sub)
        }
    }

    func ensureOverlayOnTop(in window: UIWindow?) {
        let doRaise = {
            let targetWin = window ?? self.hostWindow
            guard let win = targetWin, let container = self.overlayContainer else { return }
            self.hostWindow = win
            self.configureEaglMultitouch(in: win.rootViewController?.view ?? win)
            if container.superview !== win {
                container.removeFromSuperview()
                win.addSubview(container)
            }
            if container.frame != win.bounds {
                container.frame = win.bounds
                self.hostingController?.view.frame = container.bounds
            }
            container.isHidden = TMLOverlayState.shared.isModManagerPresented
            container.alpha = 1.0
            container.layer.zPosition = 10000
            if win.subviews.last !== container {
                win.bringSubviewToFront(container)
            }
        }
        if Thread.isMainThread { doRaise() } else { DispatchQueue.main.async(execute: doRaise) }
    }

    func attach(to window: UIWindow) {
        let doAttach = {
            if let existing = self.overlayContainer, self.hostWindow === window {
                if existing.superview !== window { window.addSubview(existing) }
                existing.frame = window.bounds
                self.hostingController?.view.frame = existing.bounds
                existing.isHidden = TMLOverlayState.shared.isModManagerPresented
                existing.layer.zPosition = 10000
                window.bringSubviewToFront(existing)
                self.configureEaglMultitouch(in: window.rootViewController?.view ?? window)
                return
            }
            self.hostWindow = window
            self.overlayContainer?.removeFromSuperview()
            self.hudHitRects.removeAll()

            let container = TMLPassthroughView(frame: window.bounds)
            container.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            container.backgroundColor = .clear
            container.isMultipleTouchEnabled = true
            container.isExclusiveTouch = false
            container.layer.zPosition = 10000

            let rootView = TMLRootOverlayView(state: TMLOverlayState.shared)
            let hc = UIHostingController(rootView: rootView)
            hc.view.backgroundColor = .clear
            hc.view.isMultipleTouchEnabled = true
            hc.view.isExclusiveTouch = false
            hc.view.frame = container.bounds
            hc.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]

            container.addSubview(hc.view)
            window.addSubview(container)
            window.bringSubviewToFront(container)

            self.overlayContainer = container
            self.hostingController = hc
            self.configureEaglMultitouch(in: window.rootViewController?.view ?? window)
            if !self.gameLoopStarted {
                self.pumpRunLoopDuringLoading(force: true)
            }
        }
        if Thread.isMainThread {
            doAttach()
            DispatchQueue.main.async { self.ensureOverlayOnTop(in: window) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { self.ensureOverlayOnTop(in: window) }
        } else {
            DispatchQueue.main.async {
                doAttach()
                self.ensureOverlayOnTop(in: window)
            }
        }
    }

    func openModManager(initialTab: Int = 0) {
        DispatchQueue.main.async {
            TMLOverlayState.shared.selectedSheetTab = initialTab
            if let existing = self.presentedModManager, existing.presentingViewController != nil {
                return
            }
            guard let presenter = self.topPresenter() else { return }
            TMLOverlayState.shared.isModManagerPresented = true
            TMLDirectTouchUIView.resetAll()
            self.overlayContainer?.isHidden = true
            tml_sdl_reset_touches()
            tml_sdl_set_modal_active(1)
            let modal = TMLLandscapeHostingController(rootView: TMLModManagerView(state: TMLOverlayState.shared))
            modal.modalPresentationStyle = .fullScreen
            modal.onDismiss = { [weak self] in
                self?.finishModManagerDismiss()
            }
            self.presentedModManager = modal
            presenter.present(modal, animated: true)
        }
    }

    func closeModManager() {
        DispatchQueue.main.async {
            if let modal = self.presentedModManager, modal.presentingViewController != nil {
                modal.dismiss(animated: true) { self.finishModManagerDismiss() }
            } else {
                self.finishModManagerDismiss()
            }
        }
    }

    private func finishModManagerDismiss() {
        TMLOverlayState.shared.isModManagerPresented = false
        self.presentedModManager = nil
        self.overlayContainer?.isHidden = false
        tml_sdl_reset_touches()
        tml_sdl_set_modal_active(0)
        tml_sdl_notify_window_bounds_changed()
        self.ensureOverlayOnTop(in: nil)
    }

    func openLayoutEditor() {
        DispatchQueue.main.async {
            let enterEdit = {
                TMLDirectTouchUIView.resetAll()
                TMLOverlayState.shared.isHudHidden = false
                TMLOverlayState.shared.isEditingLayout = true
                tml_sdl_reset_touches()
                tml_sdl_set_modal_active(0)
                self.overlayContainer?.isHidden = false
                self.ensureOverlayOnTop(in: nil)
            }
            if let existing = self.presentedModManager, existing.presentingViewController != nil {
                existing.dismiss(animated: true) {
                    self.finishModManagerDismiss()
                    enterEdit()
                }
            } else {
                enterEdit()
            }
        }
    }

    func promptTextInput(title: String, initialText: String) {
        DispatchQueue.main.async {
            guard !self.isPromptingText, let presenter = self.topPresenter() else { return }
            self.isPromptingText = true
            let alert = UIAlertController(title: title.isEmpty ? "输入文本" : title, message: nil, preferredStyle: .alert)
            alert.addTextField { tf in
                tf.text = initialText
                tf.clearButtonMode = .whileEditing
                tf.returnKeyType = .done
            }
            alert.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in
                self.isPromptingText = false
            })
            alert.addAction(UIAlertAction(title: "确定", style: .default) { _ in
                self.isPromptingText = false
                let newText = alert.textFields?.first?.text ?? ""
                for _ in 0..<initialText.count {
                    tml_input_push_key(42, 8, 1)
                    tml_input_push_key(42, 8, 0)
                }
                if !newText.isEmpty {
                    newText.withCString { cstr in tml_input_push_text(cstr) }
                }
            })
            presenter.present(alert, animated: true)
        }
    }

    func topPresenter() -> UIViewController? {
        var vc = hostWindow?.rootViewController
        while let presented = vc?.presentedViewController {
            vc = presented
        }
        return vc
    }
}

// ---- C Exports matching native/ui/TMLOverlayBridge.h -----------------------

@_cdecl("tml_overlay_attach_to_window")
public func tml_overlay_attach_to_window(_ ptr: UnsafeMutableRawPointer?) {
    guard let ptr else { return }
    let window = Unmanaged<UIWindow>.fromOpaque(ptr).takeUnretainedValue()
    TMLOverlayHost.shared.attach(to: window)
}

@_cdecl("tml_overlay_bring_to_front")
public func tml_overlay_bring_to_front(_ ptr: UnsafeMutableRawPointer?) {
    let window = ptr.map { Unmanaged<UIWindow>.fromOpaque($0).takeUnretainedValue() }
    TMLOverlayHost.shared.ensureOverlayOnTop(in: window)
}

@_cdecl("tml_overlay_open_mod_manager")
public func tml_overlay_open_mod_manager() {
    TMLOverlayHost.shared.openModManager(initialTab: 0)
}

@_cdecl("tml_overlay_open_workshop")
public func tml_overlay_open_workshop() {
    TMLOverlayHost.shared.openModManager(initialTab: 1)
}

@_cdecl("tml_overlay_notify_controller_changed")
public func tml_overlay_notify_controller_changed(_ connected: Int32) {
    DispatchQueue.main.async {
        TMLOverlayState.shared.controllerConnected = (connected != 0)
    }
}

@_cdecl("tml_bridge_prompt_text_input")
public func tml_bridge_prompt_text_input(_ titlePtr: UnsafePointer<CChar>?, _ initialPtr: UnsafePointer<CChar>?) {
    let title = titlePtr.map { String(cString: $0) } ?? "输入文本"
    let initial = initialPtr.map { String(cString: $0) } ?? ""
    TMLOverlayHost.shared.promptTextInput(title: title, initialText: initial)
}

@_cdecl("tml_overlay_set_loading_status")
public func tml_overlay_set_loading_status(_ statusPtr: UnsafePointer<CChar>?) {
    let status = statusPtr.map { String(cString: $0) } ?? ""
    TMLOverlayState.shared.setLoadingStatus(status)
}

@_cdecl("tml_overlay_set_loading_progress_i")
public func tml_overlay_set_loading_progress_i(_ permille: Int32, _ statusPtr: UnsafePointer<CChar>?) {
    let status = statusPtr.map { String(cString: $0) } ?? ""
    let ratio = Double(max(0, min(1000, permille))) / 1000.0
    TMLOverlayState.shared.setLoadingProgress(ratio, status: status)
}

@_cdecl("tml_overlay_pump_startup")
public func tml_overlay_pump_startup() {
    TMLOverlayHost.shared.pumpRunLoopDuringLoading(force: false)
}

@_cdecl("tml_overlay_notify_game_loop_started")
public func tml_overlay_notify_game_loop_started() {
    TMLOverlayHost.shared.notifyGameLoopStarted()
}

@_cdecl("tml_overlay_show_toast")
public func tml_overlay_show_toast(_ msgPtr: UnsafePointer<CChar>?) {
    guard let msgPtr else { return }
    let msg = String(cString: msgPtr)
    if !msg.isEmpty {
        TMLOverlayState.shared.showToast(msg, duration: 3.0)
        TMLOverlayState.shared.refreshMemoryNow()
    }
}

@_cdecl("tml_overlay_notify_menu_active")
public func tml_overlay_notify_menu_active(_ active: Int32) {
    let isActive = (active != 0)
    DispatchQueue.main.async {
        TMLOverlayState.shared.isGameMenuActive = isActive
    }
}

@_cdecl("tml_overlay_haptic_light")
public func tml_overlay_haptic_light() {
    DispatchQueue.main.async {
        TMLTouchLayoutStore.shared.fireLightHaptic()
    }
}
