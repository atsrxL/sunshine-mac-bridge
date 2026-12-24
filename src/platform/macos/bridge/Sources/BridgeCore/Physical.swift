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

        if io.isOnline(displayID) && io.isActive(displayID) {
            return
        }
        try io.setEnabled(displayID, true)
    }
}
