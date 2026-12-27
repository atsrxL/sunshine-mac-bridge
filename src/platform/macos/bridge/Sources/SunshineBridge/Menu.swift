import AppKit
import ApplicationServices
import BridgeCore
import ServiceManagement

/// @brief Keep dimension fields editable only for an explicit fixed client size.
private final class ClientResolutionPicker: NSPopUpButton {
    let pixelLabel = NSTextField(labelWithString: "像素（宽 × 高）")
    let widthField = NSTextField(frame: NSRect(x: 0, y: 42, width: 90, height: 24))
    let heightField = NSTextField(frame: NSRect(x: 105, y: 42, width: 90, height: 24))

    /// @brief Fill in the saved policy without promoting a prior client's dimensions.
    func load(_ mode: Resolution) {
        selectItem(at: mode.inheritResolution == true ? 2 : mode.width == 0 ? 0 : 1)
        widthField.integerValue = mode.width > 0 ? mode.width : Target.defaultWidth
        heightField.integerValue = mode.height > 0 ? mode.height : Target.defaultHeight
        updateFields()
    }

    /// @brief Hide unused dimensions so the fallback size cannot be mistaken for a saved override.
    @objc func updateFields() {
        let fixed = indexOfSelectedItem == 1
        widthField.isHidden = !fixed
        heightField.isHidden = !fixed
        pixelLabel.isHidden = !fixed
    }

    /// @brief Return a validated policy, preserving the independent scaling preference.
    func selection(scale: Bool?) -> Resolution? {
        if indexOfSelectedItem != 1 {
            return Resolution(width: 0, height: 0, hiDPI: scale, inheritResolution: indexOfSelectedItem == 2 ? true : nil)
        }
        guard let w = Int(widthField.stringValue), let h = Int(heightField.stringValue), w > 0, h > 0 else { return nil }
        return Resolution(width: w, height: h, hiDPI: scale)
    }
}

final class MenuDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var item: NSStatusItem!
    private let summary = NSMenuItem()
    private var toggle: NSMenuItem!
    private var rotate: NSMenuItem!
    private var jumpExclusive: NSMenuItem!
    private var login: NSMenuItem!
    private var captureAccess: NSMenuItem!
    private var inputAccess: NSMenuItem!
    private var state = "idle"
    private var service: Service?
    var activeService: Service? { service }
    private var guardian: Guardian?
    private var webPort = 0
    private var terminating = false
    private var videoReady = false

    /// Install the single Sunshine status item on the host's AppKit event loop.
    func start(port: Int, videoReady: Bool, onJumpTakeover: @escaping (String) -> Void) throws {
        let watcher = try Guardian()
        guardian = watcher
        let server = try Service(pulse: watcher.pulse, onJumpTakeover: onJumpTakeover)
        service = server
        self.webPort = port
        self.videoReady = videoReady
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu(title: "Sunshine")
        menu.delegate = self
        item.menu = menu
        summary.title = "Sunshine"
        menu.addItem(summary)
        add("打开 Sunshine…", #selector(openWeb))
        add("配对设备…", #selector(pair))
        add("管理应用…", #selector(apps))
        add("设置…", #selector(settings))
        menu.addItem(.separator())
        toggle = add("暂停并恢复", #selector(pause))
        add("单次恢复原布局（允许重连）", #selector(recover))
        jumpExclusive = add("Sunshine 与 Jump 互斥（后连接者接管）", #selector(toggleJumpExclusive))
        rotate = add("旋转虚拟屏（仅本次串流）", #selector(rotateDisplay))
        add("客户端显示设置…", #selector(client))
        add("显示诊断…", #selector(diagnostics))
        add("虚拟显示器设置…", #selector(displaySettings))
        menu.addItem(.separator())
        captureAccess = add("录屏权限…", #selector(recording))
        inputAccess = add("键鼠控制权限…", #selector(accessibility))
        login = add("登录时启动", #selector(startAtLogin))
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(.separator())
        let quitItem = add("退出 Sunshine", #selector(quit))
        quitItem.keyEquivalent = "q"
        server.onChange = { [weak self] status in self?.update(status) }
        try server.start()
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(self, selector: #selector(sleep), name: NSWorkspace.willSleepNotification, object: nil)
        workspace.addObserver(self, selector: #selector(wake), name: NSWorkspace.didWakeNotification, object: nil)
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        update(state)
        captureAccess.state = CGPreflightScreenCaptureAccess() ? .on : .off
        inputAccess.state = AXIsProcessTrusted() ? .on : .off
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        if videoReady && state.contains("jump_accessibility_required") {
            summary.title = "Sunshine · 请授予辅助功能权限以断开 Jump"
            item.button?.toolTip = summary.title
        } else if videoReady && state.hasPrefix("idle") && !state.contains("jump_") && !DisplayManager.canPrepare {
            summary.title = jumpExclusive.state == .on && DisplayManager.jumpSessionActive
                ? "Sunshine · 下次串流将请求断开 Jump"
                : "Sunshine · 请检查镜像、多屏或虚拟屏支持"
            item.button?.toolTip = summary.title
        }
    }

    private func update(_ state: String) {
        self.state = state
        let settings = try? paths.readPreferences()
        let paused = settings?.paused ?? false
        jumpExclusive.state = settings?.jumpExclusive == false ? .off : .on
        toggle.title = paused ? "继续接受请求" : "暂停并恢复"
        let icon = !videoReady ? "sunshine-locked" : paused ? "sunshine-pausing" :
            state.hasPrefix("streaming") ? "sunshine-playing" : "logo-sunshine"
        if let image = Bundle.main.resourceURL.flatMap({
            NSImage(contentsOf: $0.appendingPathComponent("assets/web/images/\(icon)-45.png"))
        }) {
            image.size = NSSize(width: 18, height: 18)
            item.button?.image = image
        } else {
            item.button?.image = NSImage(systemSymbolName: "sun.max.fill", accessibilityDescription: "Sunshine")
        }
        let label = ["idle": "就绪", "paused": "已暂停", "sleeping": "睡眠中", "restore_pending": "等待恢复"]
        summary.title = videoReady ? "Sunshine · " + (label[state] ?? state) : "Sunshine · 检查录屏权限和编码器"
        item.button?.toolTip = summary.title
    }

    private func openPage(_ path: String) {
        guard let url = URL(string: "https://127.0.0.1:\(webPort)/" + path) else { return }
        NSWorkspace.shared.open(url)
    }

    @objc private func openWeb() { openPage("") }
    @objc private func pair() { openPage("pin") }
    @objc private func apps() { openPage("apps") }
    @objc private func displaySettings() { openPage("config#virtual-display") }
    @objc private func settings() { openPage("config") }

    private func privacy(_ pane: String) {
        NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_" + pane) {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func recording() { privacy("ScreenCapture") }
    @objc private func accessibility() { privacy("Accessibility") }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        openWeb()
        return false
    }

    @discardableResult private func add(_ title: String, _ action: Selector) -> NSMenuItem {
        let entry = item.menu!.addItem(withTitle: title, action: action, keyEquivalent: "")
        entry.target = self
        return entry
    }

    private func show(_ title: String, _ text: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    @objc private func sleep() { service?.sleep(true) }
    @objc private func wake() { service?.sleep(false) }
    @objc private func quit() {
        guard !terminating else { return }
        terminating = true
        // Use the host's normal shutdown path, including RTSP and video cleanup.
        raise(SIGTERM)
    }
    @objc func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem === rotate {
            return state.hasPrefix("streaming")
        }
        return true
    }

    /// @brief Toggle session takeover on the bridge queue without blocking AppKit.
    @objc private func toggleJumpExclusive() {
        let enabled = jumpExclusive.state != .on
        guard let service else { return }
        DispatchQueue.global().async {
            do { try service.setJumpExclusive(enabled) }
            catch { DispatchQueue.main.async { self.show("无法保存接管设置", "\(error)") } }
        }
    }

    @objc private func recover() { control("recover") }
    @objc private func rotateDisplay() { control("rotate") }
    @objc private func pause() { control((try? paths.readPreferences().paused) == true ? "unpause" : "pause") }

    private func control(_ command: String) {
        DispatchQueue.global().async {
            do { _ = try paths.control(command) }
            catch { DispatchQueue.main.async { self.show("操作失败", "\(error)") } }
        }
    }

    @objc private func diagnostics() {
        do { show("显示诊断", try DisplayManager.diagnostics()) }
        catch { show("读取失败", "\(error)") }
    }

    /// Edit a paired client's persisted size and optional HiDPI override.
    @objc private func client() {
        do {
            let prefs = try paths.readPreferences()
            let dialog = NSAlert()
            dialog.messageText = "按 Sunshine 配对名称设置"
            dialog.informativeText = "默认跟随每次连接请求的尺寸。选择固定分辨率可指定宽高。旋转和临时调整不会覆盖此设置。"
            let name = NSComboBox(frame: NSRect(x: 0, y: 114, width: 320, height: 26))
            name.placeholderString = "配对名称（区分大小写）"
            name.addItems(withObjectValues: prefs.clients.keys.sorted())
            let sizing = ClientResolutionPicker(frame: NSRect(x: 0, y: 78, width: 320, height: 26))
            sizing.addItems(withTitles: ["跟随客户端分辨率", "固定分辨率", "使用全局分辨率设置"])
            sizing.target = sizing
            sizing.action = #selector(ClientResolutionPicker.updateFields)
            sizing.pixelLabel.frame = NSRect(x: 203, y: 44, width: 117, height: 20)
            let scaling = NSPopUpButton(frame: NSRect(x: 0, y: 4, width: 320, height: 26))
            scaling.addItems(withTitles: ["跟随全局缩放", "1× 原生", "2× HiDPI"])
            func load(_ mode: Resolution) {
                sizing.load(mode)
                scaling.selectItem(at: mode.hiDPI.map { $0 ? 2 : 1 } ?? 0)
            }
            if let first = prefs.clients.keys.sorted().first, let mode = prefs.clients[first] {
                name.stringValue = first
                load(mode)
            } else {
                load(Resolution(width: 0, height: 0))
            }
            let fields = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 144))
            [name, sizing, sizing.widthField, sizing.heightField, sizing.pixelLabel, scaling].forEach { fields.addSubview($0) }
            dialog.accessoryView = fields
            dialog.addButton(withTitle: "保存")
            dialog.addButton(withTitle: "取消")
            dialog.addButton(withTitle: "移除覆盖")
            let observe = NotificationCenter.default.addObserver(forName: NSComboBox.selectionDidChangeNotification,
                object: name, queue: .main) { [weak name] _ in
                if let selected = name?.objectValueOfSelectedItem as? String, let t = prefs.clients[selected] {
                    load(t)
                }
            }
            let typing = NotificationCenter.default.addObserver(forName: NSControl.textDidChangeNotification,
                object: name, queue: .main) { [weak name] _ in
                load(prefs.clients[name?.stringValue ?? ""] ?? Resolution(width: 0, height: 0))
            }
            defer {
                NotificationCenter.default.removeObserver(observe)
                NotificationCenter.default.removeObserver(typing)
            }
            NSApp.activate(ignoringOtherApps: true)
            let result = dialog.runModal()
            guard result == .alertFirstButtonReturn || result == .alertThirdButtonReturn else { return }
            let index = scaling.indexOfSelectedItem
            let mode = sizing.selection(scale: index == 0 ? nil : index == 2)
            if result == .alertFirstButtonReturn && mode == nil {
                show("无法保存客户端设置", "固定分辨率需要有效的像素宽度和高度。")
                return
            }
            let clientName = name.stringValue
            let selection = result == .alertFirstButtonReturn ? mode : nil
            guard let service else { return }
            DispatchQueue.global().async {
                do { try service.update(client: clientName, resolution: selection) }
                catch { DispatchQueue.main.async { self.show("无法保存客户端设置", "\(error)") } }
            }
        } catch { show("无法保存客户端设置", "\(error)") }
    }

    @objc private func startAtLogin() {
        do {
            let app = SMAppService.mainApp
            if app.status == .enabled { try app.unregister() } else { try app.register() }
            login.state = app.status == .enabled ? .on : .off
            if app.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
        } catch { show("登录项未更新", "\(error)") }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        quit()
        return .terminateCancel
    }

    func stop() throws {
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        try service?.stop()
        guardian?.finish()
        NSStatusBar.system.removeStatusItem(item)
    }
}
