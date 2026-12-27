import ApplicationServices
import DisplayNative
import Foundation
import Security

/// @brief A verified per-login menu agent and its current set of session proxies.
struct JumpViewers: Equatable {
    let agent: pid_t  ///< Zero when idle, negative when discovery is inconclusive.
    let proxies: Set<pid_t>  ///< Only proxies observed before the first disconnect may be displaced.

    /// @brief Read all concurrent viewers without treating an idle login agent as a session.
    static func read() -> JumpViewers {
        var ids = [pid_t](repeating: 0, count: 32)
        let agent = ids.withUnsafeMutableBufferPointer { SDBJumpSessionAgent($0.baseAddress!, $0.count) }
        guard agent > 0 else { return JumpViewers(agent: agent, proxies: []) }
        guard JumpMenu.verified(agent) else { return JumpViewers(agent: -1, proxies: []) }
        return JumpViewers(agent: agent, proxies: Set(ids.filter { $0 > 0 }))
    }

    /// @brief Permit original viewers to leave, while preserving any later connection.
    func contains(_ current: JumpViewers) -> Bool {
        agent > 0 && agent == current.agent && !current.proxies.isEmpty && current.proxies.isSubset(of: proxies)
    }
}

/// @brief Session-only handoff. The persistent Jump server and login agent must remain running.
struct JumpDesktop {
    var viewers: () -> JumpViewers
    var disconnect: (JumpViewers, Double) throws -> Void
    var prepareReadback: () throws -> () -> Bool
    var clock = now
    var wait: () -> Void = { Thread.sleep(forTimeInterval: 0.08) }

    static let live = JumpDesktop(viewers: JumpViewers.read, disconnect: JumpMenu.disconnect, prepareReadback: {
        guard let login = CGSessionCopyCurrentDictionary() as? [String: Any],
              login["CGSSessionScreenIsLocked"] as? Bool != true else { throw Failure("jump_desktop_locked") }
        guard CGPreflightScreenCaptureAccess() else { throw Failure("screen_capture_required") }
        guard SDBOutput.available() else { throw Failure("private_api_unavailable") }
        let panel = try recoveryPanel(in: Screen.read()) {
            $0.displayName?.hasPrefix("Jump Desktop Display ") == true
        }
        return {
            guard let screens = try? Screen.read(), screens.count == 1, let screen = screens.first else { return false }
            return screen.uuid == panel.uuid && screen.usable && screen.main
        }
    })

    /**
     * @brief Predict the sole remaining panel before asking an existing viewer to leave.
     *
     * @param layout Current displays before any destructive action.
     * @param isJump Predicate identifying a Jump virtual output.
     * @return The shared panel or the verified receiver of a Jump virtual main display.
     */
    static func recoveryPanel(in layout: [Screen], isJump: (Screen) -> Bool) throws -> Screen {
        if layout.count == 1, let panel = layout.first, panel.main, panel.usable, !isJump(panel) {
            return panel
        }
        guard layout.count == 2, let source = layout.first(where: isJump),
              source.online, source.main, source.active, source.mirrored, source.mirrors == 0,
              let panel = layout.first(where: { $0.id != source.id }), !isJump(panel),
              panel.online, !panel.main, panel.mirrored, panel.mirrors == source.id
        else { throw Failure("jump_layout_unsupported") }
        return panel
    }

    /**
     * @brief Ask Connect to end the older session, then wait for its proxy and display to retire.
     *
     * @param deadline Last permissible completion time within the original prepare budget.
     * @return True if Sunshine displaced a Jump session.
     */
    func takeControl(until deadline: Double) throws -> Bool {
        let original = viewers()
        guard original.agent >= 0 else { throw Failure("jump_detection_failed") }
        guard original.agent > 0 else { return false }
        guard clock() < deadline else { throw Failure("expired") }
        let ready = try prepareReadback()
        guard viewers() == original else { throw Failure("jump_session_changed") }
        try disconnect(original, deadline)
        // Never disconnect again while waiting. A new viewer arriving now wins.
        while clock() < deadline {
            let current = viewers()
            if current.agent == 0 {
                if ready() { return true }
            } else if !original.contains(current) {
                throw Failure("jump_session_changed")
            }
            wait()
        }
        throw Failure("jump_disconnect_pending")
    }
}

/// @brief Use only the per-viewer Disconnect actions of the installed, signed Connect menu.
enum JumpMenu {
    /// @brief Accept an explicit count from Connect's session menu, never a viewer name or a Quit command.
    static func viewerCount(_ title: String) -> Int? {
        let fields = title.split(separator: " ")
        guard fields.count == 3, let n = Int(fields[0]), (1...32).contains(n),
              fields[1] == (n == 1 ? "user" : "users"), fields[2] == "connected" else { return nil }
        return n
    }

    /// @brief Validate the running process against the Jump Desktop Connect signing identity.
    static func verified(_ pid: pid_t) -> Bool {
        var code: SecCode?
        var requirement: SecRequirement?
        let attributes = [kSecGuestAttributePid as String: NSNumber(value: pid)] as CFDictionary
        let rule = #"anchor apple generic and identifier "com.p5sys.jump.connect" and certificate leaf[subject.OU] = "2HCKV38EEC""#
        guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess,
              let requirement else { return false }
        return SecCodeCheckValidity(code, [], requirement) == errSecSuccess
    }

    /// @brief Read one Accessibility attribute without recording remote account names.
    private static func value(_ node: AXUIElement, _ key: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(node, key as CFString, &value) == .success else { return nil }
        return value
    }

    /// @brief Inspect only the menu hierarchy, with a bounded number of entries.
    private static func children(_ node: AXUIElement) -> [AXUIElement] {
        let list = value(node, kAXChildrenAttribute) as? [AXUIElement] ?? []
        return list.count <= 128 ? list : []
    }

    /// @brief Return the verified login agent's sole status item.
    private static func statusItem(_ pid: pid_t) throws -> AXUIElement {
        guard verified(pid) else { throw Failure("jump_identity_unverified") }
        guard AXIsProcessTrusted() else { throw Failure("jump_accessibility_required") }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        guard let bar = value(app, kAXExtrasMenuBarAttribute), CFGetTypeID(bar) == AXUIElementGetTypeID() else {
            throw Failure("jump_menu_unavailable")
        }
        let items = children(bar as! AXUIElement)
        guard items.count == 1, let item = items.first else { throw Failure("jump_menu_unavailable") }
        return item
    }

    /**
     * @brief Find an unambiguous set of per-session actions within the status menu.
     *
     * @param menu Root menu of the signed Jump agent.
     * @param deadline Maximum traversal time.
     * @return Only enabled leaf actions matching the visible connection count.
     */
    private static func actions(_ menu: AXUIElement, until deadline: Double) -> [AXUIElement] {
        var counts = [Int]()
        var buttons = [AXUIElement]()
        func visit(_ node: AXUIElement, depth: Int) {
            guard depth <= 6, now() < deadline else { return }
            let role = value(node, kAXRoleAttribute) as? String
            guard role == kAXMenuRole || role == kAXMenuItemRole else { return }
            let entries = children(node)
            if role == kAXMenuItemRole, let title = value(node, kAXTitleAttribute) as? String {
                if let count = viewerCount(title) { counts.append(count) }
                if depth >= 3 && entries.isEmpty && title == "Disconnect" &&
                    value(node, kAXEnabledAttribute) as? Bool == true {
                    buttons.append(node)
                }
            }
            for entry in entries { visit(entry, depth: depth + 1) }
        }
        visit(menu, depth: 0)
        return now() < deadline && counts == [buttons.count] ? buttons : []
    }

    /**
     * @brief Disconnect the original viewers once without stopping Connect or sending global input.
     *
     * @param viewers Current desktop proxies observed at admission.
     * @param deadline Absolute uptime limit for menu operations.
     */
    static func disconnect(_ viewers: JumpViewers, until deadline: Double) throws {
        try disconnectOriginalViewers(viewers, current: JumpViewers.read) { maximum in
            let item = try statusItem(viewers.agent)
            guard now() < deadline, viewers.contains(JumpViewers.read()) else { throw Failure("jump_session_changed") }
            let opened = children(item).isEmpty
            if opened { AXUIElementPerformAction(item, kAXPressAction as CFString) }
            defer {
                if opened, let menu = children(item).first {
                    AXUIElementPerformAction(menu, kAXCancelAction as CFString)
                }
            }
            let menuDeadline = min(deadline, now() + 1.2)
            while now() < menuDeadline {
                if let menu = children(item).first {
                    let buttons = actions(menu, until: menuDeadline)
                    if let button = buttons.first, buttons.count <= maximum {
                        guard viewers.contains(JumpViewers.read()), now() < deadline else {
                            throw Failure("jump_session_changed")
                        }
                        guard AXUIElementPerformAction(button, kAXPressAction as CFString) == .success
                        else { throw Failure("jump_disconnect_failed") }
                        return buttons.count
                    }
                }
                Thread.sleep(forTimeInterval: 0.06)
            }
            throw Failure("jump_menu_unavailable")
        }
    }

    /**
     * @brief Reopen the menu for each viewer since one action invalidates all other menu references.
     *
     * @param original Proxies observed before the first action.
     * @param current Read the latest login agent and proxies.
     * @param pressOne Press one verified action only if the menu contains at most the supplied count.
     */
    static func disconnectOriginalViewers(_ original: JumpViewers, current: () -> JumpViewers,
                                          pressOne: (Int) throws -> Int) throws {
        var maximum = 32
        while maximum > 0 {
            let live = current()
            if live.agent == 0 { return }
            guard original.contains(live) else { throw Failure("jump_session_changed") }
            let count = try pressOne(maximum)
            guard (1...maximum).contains(count) else { throw Failure("jump_session_changed") }
            maximum = count - 1
        }
    }
}
