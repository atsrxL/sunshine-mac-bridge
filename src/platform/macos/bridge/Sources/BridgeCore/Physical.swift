import ColorSync
import CoreGraphics
import Darwin
import DisplayNative
import Foundation

private typealias ConfigureDisplayEnabledFn = @convention(c) (CGDisplayConfigRef, CGDirectDisplayID, Bool) -> Int32

private let coreGraphicsPath = "/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics"
private let defaultSymbolScope = UnsafeMutableRawPointer(bitPattern: -2)

private let configureDisplayEnabledSymbol: ConfigureDisplayEnabledFn? = {
    if let handle = dlopen(coreGraphicsPath, RTLD_LAZY | RTLD_NOLOAD) ?? dlopen(coreGraphicsPath, RTLD_LAZY),
       let sym = dlsym(handle, "CGSConfigureDisplayEnabled") {
        return unsafeBitCast(sym, to: ConfigureDisplayEnabledFn.self)
    }
    if let sym = dlsym(defaultSymbolScope, "CGSConfigureDisplayEnabled") {
        return unsafeBitCast(sym, to: ConfigureDisplayEnabledFn.self)
    }
    return nil
}()

/// Injectable display operations for physical soft-disconnect and reconnect.
struct PhysicalIO {
    var readScreens: () throws -> [Screen]
    var onlineDisplayIDs: () -> [UInt32]
    var displayIDForUUID: (String) -> UInt32?
    var uuidForDisplayID: (UInt32) -> String
    var isOnline: (UInt32) -> Bool
    var isActive: (UInt32) -> Bool
    var setEnabled: (UInt32, Bool) throws -> Void

    static var hasConfigureDisplayEnabled: Bool { configureDisplayEnabledSymbol != nil }

    /// Execute a session-scoped `CGSConfigureDisplayEnabled` transaction.
    static func applyDisplayEnabled(
        _ id: UInt32,
        _ enabled: Bool,
        configure: ((CGDisplayConfigRef, CGDirectDisplayID, Bool) -> Int32)?,
        begin: () -> (CGError, CGDisplayConfigRef?) = {
            var config: CGDisplayConfigRef?
            return (CGBeginDisplayConfiguration(&config), config)
        },
        cancel: (CGDisplayConfigRef) -> Void = { _ = CGCancelDisplayConfiguration($0) },
        complete: (CGDisplayConfigRef, CGConfigureOption) -> CGError = { CGCompleteDisplayConfiguration($0, $1) }
    ) throws {
        guard let configure else { throw Failure("private_api_unavailable") }
        let (beginStatus, maybeConfig) = begin()
        guard beginStatus == .success, let config = maybeConfig else {
            throw Failure("cg_begin")
        }
        guard configure(config, id, enabled) == CGError.success.rawValue else {
            cancel(config)
            throw Failure(enabled ? "cg_enable" : "cg_disable")
        }
        guard complete(config, .forSession) == .success else {
            throw Failure("cg_commit")
        }
    }

    static let live = PhysicalIO(
        readScreens: Screen.read,
        onlineDisplayIDs: {
            var ids = Array(repeating: UInt32(0), count: 64)
            var count: UInt32 = 0
            guard CGGetOnlineDisplayList(UInt32(ids.count), &ids, &count) == .success,
                  count < ids.count else { return [] }
            return Array(ids.prefix(Int(count)))
        },
        displayIDForUUID: { uuid in
            guard !uuid.isEmpty,
                  let cfUUID = CFUUIDCreateFromString(nil, uuid as CFString) else { return nil }
            let id = CGDisplayGetDisplayIDFromUUID(cfUUID)
            return id == 0 ? nil : id
        },
        uuidForDisplayID: { SDBUUID($0) },
        isOnline: { CGDisplayIsOnline($0) != 0 },
        isActive: { CGDisplayIsActive($0) != 0 },
        setEnabled: { id, enabled in
            try PhysicalIO.applyDisplayEnabled(
                id,
                enabled,
                configure: configureDisplayEnabledSymbol.map { fn in
                    { config, display, on in fn(config, display, on) }
                }
            )
        }
    )
}

extension Journal {
    static var loginSession: String? {
        let info = CGSessionCopyCurrentDictionary() as? [String: Any]
        return info?["CGSSessionUniqueSessionUUID"] as? String
    }

    /// Soft-disconnect the single recorded physical display for the current session
    /// after verifying the live two-display layout exactly matches `ownedLayout`.
    func disconnectPhysical() throws {
        try disconnectPhysical(using: .live)
    }

    /// Idempotently re-enable the single recorded physical display for the current
    /// session, verifying its live UUID to guard against display ID reuse.
    func reconnectPhysical() throws {
        try reconnectPhysical(using: .live)
    }

    func disconnectPhysical(using io: PhysicalIO) throws {
        guard original.count == 1, let expectedPhysical = original.first,
              !expectedPhysical.uuid.isEmpty, expectedPhysical.id != 0,
              let virtualUUID, !virtualUUID.isEmpty, virtualUUID != expectedPhysical.uuid,
              let ownedLayout, ownedLayout.count == 2
        else { throw Failure("external_layout_changed") }

        let current = try io.readScreens()
        guard current.count == 2, current == ownedLayout else {
            throw Failure("external_layout_changed")
        }

        let virtualMatches = current.filter { $0.uuid == virtualUUID }
        let physicalMatches = current.filter { $0.uuid == expectedPhysical.uuid }
        guard virtualMatches.count == 1, let virtual = virtualMatches.first,
              physicalMatches.count == 1, let physical = physicalMatches.first,
              virtual.id != 0, physical.id != 0, virtual.id != physical.id,
              physical.id == expectedPhysical.id
        else { throw Failure("external_layout_changed") }

        guard virtual.main, virtual.usable, !physical.main, physical.usable else {
            throw Failure("external_layout_changed")
        }

        guard io.uuidForDisplayID(virtual.id) == virtualUUID,
              io.uuidForDisplayID(physical.id) == expectedPhysical.uuid
        else { throw Failure("display_uuid_mismatch") }

        guard io.isOnline(virtual.id), io.isActive(virtual.id) else {
            throw Failure("virtual_not_usable")
        }

        try io.setEnabled(physical.id, false)
    }

    func reconnectPhysical(using io: PhysicalIO) throws {
        guard original.count == 1, let target = original.first,
              !target.uuid.isEmpty, target.id != 0
        else { throw Failure("invalid_physical_journal") }

        if let virtualUUID, virtualUUID.isEmpty || virtualUUID == target.uuid {
            throw Failure("invalid_physical_journal")
        }

        var candidates = [UInt32]()
        func appendCandidate(_ id: UInt32) {
            if id != 0 && !candidates.contains(id) {
                candidates.append(id)
            }
        }
        let online = io.onlineDisplayIDs()
        for id in online { appendCandidate(id) }
        if let resolved = io.displayIDForUUID(target.uuid) { appendCandidate(resolved) }
        appendCandidate(target.id)

        let matches = candidates.filter { id in
            if virtualUUID == nil, let attachingID, id == attachingID { return false }
            return io.uuidForDisplayID(id) == target.uuid
        }
        guard matches.count <= 1 else { throw Failure("ambiguous_display") }
        guard let displayID = matches.first else {
            // A soft-disabled HDMI output can disappear from both UUID maps.
            // Enable only the now-unassigned ID from this login. The caller
            // verifies the original UUID before releasing the virtual screen.
            guard let disconnectSession, disconnectSession == Self.loginSession,
                  !online.contains(target.id), io.uuidForDisplayID(target.id).isEmpty
            else { throw Failure("physical_display_missing") }
            try io.setEnabled(target.id, true)
            return
        }

        if io.isOnline(displayID) {
            if io.isActive(displayID) { return }
            let live = try io.readScreens()
            guard let panel = live.first(where: { $0.id == displayID && $0.uuid == target.uuid }) else {
                throw Failure("physical_display_missing")
            }
            if panel.mirrored || panel.mirrors != 0 {
                // Never enable a mirror receiver. WindowServer may still be
                // assembling the group, so let the host retry its readback.
                guard panelRecovered(in: live) else { throw Failure("mirror_transition") }
                return
            }
        }
        try io.setEnabled(displayID, true)
    }

    /**
     * @brief Check physical recovery without granting permission to capture an external desktop.
     *
     * @param layout A fresh snapshot of online displays, possibly after a hot-plug.
     * @return True for the original usable panel or a verified receiver of another active source.
     */
    func panelRecovered(in layout: [Screen]) -> Bool {
        guard original.count == 1, let original = original.first, !original.uuid.isEmpty,
              let panel = layout.first(where: { $0.uuid == original.uuid }),
              panel.id != 0, panel.online, !owns(panel) else { return false }
        if panel.usable { return true }
        guard panel.mirrored, !panel.main, panel.mirrors != 0, panel.mirrors != panel.id,
              let source = layout.first(where: { $0.id == panel.mirrors }),
              !source.uuid.isEmpty, source.uuid != panel.uuid, !owns(source),
              source.online, source.active, source.mirrored, source.mirrors == 0
        else { return false }
        return true
    }
}

extension Screen {
    /// @brief Read the device name independently of the selected ICC profile.
    var displayName: String? {
        guard let uuid = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue(),
              let deviceClass = kColorSyncDisplayDeviceClass?.takeUnretainedValue(),
              let key = kColorSyncDeviceDescription?.takeUnretainedValue(),
              let info = ColorSyncDeviceCopyDeviceInfo(deviceClass, uuid)?.takeRetainedValue(),
              let name = (info as NSDictionary)[key] as? String else { return nil }
        return name
    }

    /// @brief Match the panel's device name, independently of its current ICC profile.
    var isPiKVM: Bool { displayName.map(Self.isPiKVMName) ?? false }

    /// Only opt a named PiKVM receiver into mirroring, never an arbitrary HDMI display.
    static func isPiKVMName(_ name: String) -> Bool {
        name.split(whereSeparator: \.isWhitespace).first?.lowercased() == "pikvm"
    }
}

extension Journal {
    /**
     * @brief Recognize a mirror restored by WindowServer before the first independent mode readback.
     *
     * @param layout Live displays after the new output was attached.
     * @param ownedID Display ID read directly from the retained virtual output in this process.
     * @return A recoverable directed pair, or nil if any display or identity is unverified.
     */
    func automaticMirror(in layout: [Screen], ownedID: UInt32) -> Journal? {
        guard mirrorRequested != true, disconnectSession == nil,
              original.count == 1, let panel = original.first, panel.main, panel.usable,
              !panel.uuid.isEmpty, panel.id != 0, ownedID != 0, panel.id != ownedID,
              attachingID == ownedID, layout.count == 2,
              let source = layout.first(where: { $0.id == ownedID }),
              !source.uuid.isEmpty, source.uuid != panel.uuid,
              virtualUUID == nil || virtualUUID == source.uuid,
              source.online, source.active, source.mirrored, source.mirrors == 0
        else { return nil }
        var candidate = self
        candidate.virtualUUID = source.uuid
        candidate.ownedLayout = layout
        candidate.mirrorRequested = true
        guard candidate.hasMirrorReceiver(layout) else { return nil }
        return candidate
    }

    /// Validate the direction and both identities of our mirror group. A macOS
    /// mirror receiver is online but may be inactive and track the source mode.
    func ownsMirror(_ layout: [Screen]) -> Bool {
        guard layout.count == 2, hasMirrorReceiver(layout), let source = layout.first(where: owns) else {
            return false
        }
        return source.active && source.main && source.mirrored && source.mirrors == 0 &&
            source.x == 0 && source.y == 0
    }

    /// @brief A third display may already be main. Detach only the recorded directed link.
    /// @param layout The complete live layout during cleanup.
    /// @return True only for the original receiver still pointing at our verified output.
    func hasMirrorReceiver(_ layout: [Screen]) -> Bool {
        guard mirrorRequested == true, disconnectSession == nil,
              original.count == 1, let panel = original.first,
              let source = layout.first(where: owns),
              source.id != 0, source.id != panel.id, source.uuid != panel.uuid,
              source.id == ownedLayout?.first(where: owns)?.id,
              source.online,
              let sink = layout.first(where: { $0.uuid == panel.uuid && $0.id == panel.id })
        else { return false }
        return sink.online && !sink.main && sink.mirrored && sink.mirrors == source.id
    }

    /// @brief Check for an independent recovery desktop before releasing a demoted virtual output.
    /// @param layout The complete live layout during cleanup.
    /// @return True for an online, active external main source distinct from both recorded displays.
    func hasExternalMain(_ layout: [Screen]) -> Bool {
        guard original.count == 1, let panel = original.first, !panel.uuid.isEmpty else { return false }
        return layout.contains {
            $0.id != 0 && !$0.uuid.isEmpty && $0.uuid != panel.uuid && !owns($0) &&
                $0.online && $0.active && $0.main && $0.mirrors == 0
        }
    }

    /// WindowServer can select another cached mode when the HDMI output goes
    /// offline. Verify the surviving display before correcting its mode.
    func isSoleVirtual(_ layout: [Screen], id: UInt32) -> Bool {
        guard layout.count == 1, let source = layout.first else { return false }
        return source.id == id && source.uuid == virtualUUID && source.usable &&
            source.main && source.x == 0 && source.y == 0
    }

    /// Permit only the expected transition from mirroring or offline HDMI
    /// to our extended layout, with the original physical timing and identity.
    func canRestoreOrigins(_ layout: [Screen]) -> Bool {
        guard mirrorRequested == true || disconnectSession != nil,
              original.count == 1, var panel = original.first, layout.count == 2,
              let width = Int32(exactly: panel.mode.w), width > 0,
              let source = layout.first(where: owns),
              source.id == ownedLayout?.first(where: owns)?.id, source.usable,
              source.main, source.x == 0, source.y == 0 else { return false }
        panel.main = false
        panel.x = -width
        return layout.contains(panel)
    }
}
