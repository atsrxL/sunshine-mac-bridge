import AppKit
import ApplicationServices
import BridgeCore
import ServiceManagement

final class MenuDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var item: NSStatusItem!
    private let summary = NSMenuItem()
    private var toggle: NSMenuItem!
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
    func start(port: Int, videoReady: Bool) throws {
        let watcher = try Guardian()
        guardian = watcher
        let server = try Service(pulse: watcher.pulse)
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
        if videoReady && state.hasPrefix("idle") && !DisplayManager.canPrepare {
            summary.title = "Sunshine · 请检查镜像、多屏或虚拟屏支持"
            item.button?.toolTip = summary.title
        }
    }

    private func update(_ state: String) {
        self.state = state
        let paused = (try? paths.readPreferences().paused) ?? false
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
    @objc private func recover() { control("recover") }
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

    @objc private func client() {
        do {
            let prefs = try paths.readPreferences()
            let dialog = NSAlert()
            dialog.messageText = "按 Sunshine 配对名称设置"
            dialog.informativeText = "下次首个连接时应用。没有覆盖的客户端使用虚拟显示器的默认设置。"
            let name = NSComboBox(frame: NSRect(x: 0, y: 42, width: 320, height: 26))
            name.placeholderString = "配对名称（区分大小写）"
            name.addItems(withObjectValues: prefs.clients.keys.sorted())
            let width = NSTextField(frame: NSRect(x: 0, y: 4, width: 90, height: 24))
            let height = NSTextField(frame: NSRect(x: 105, y: 4, width: 90, height: 24))
            let text = NSTextField(labelWithString: "像素")
            text.frame = NSRect(x: 203, y: 6, width: 117, height: 20)
            width.stringValue = "3040"
            height.stringValue = "1904"
            let fields = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 72))
            [name, width, height, text].forEach { fields.addSubview($0) }
            dialog.accessoryView = fields
            dialog.addButton(withTitle: "保存")
            dialog.addButton(withTitle: "取消")
            dialog.addButton(withTitle: "移除覆盖")
            let observe = NotificationCenter.default.addObserver(forName: NSComboBox.selectionDidChangeNotification,
                object: name, queue: .main) { [weak name] _ in
                if let selected = name?.objectValueOfSelectedItem as? String, let t = prefs.clients[selected] {
                    width.integerValue = t.width
                    height.integerValue = t.height
                }
            }
            defer { NotificationCenter.default.removeObserver(observe) }
            NSApp.activate(ignoringOtherApps: true)
            let result = dialog.runModal()
            guard result == .alertFirstButtonReturn || result == .alertThirdButtonReturn else { return }
            let target = Target(width: width.integerValue, height: height.integerValue)
            try service?.update(client: name.stringValue, target: result == .alertFirstButtonReturn ? target : nil)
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
