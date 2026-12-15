import Foundation

struct PlayerAutoPiPSettings: Equatable {
    var normal = false
    var casting = true

    func enabled(externalPlayback: Bool, mirrored: Bool) -> Bool {
        externalPlayback || mirrored ? casting : normal
    }
}

/// A page may appear before its network-backed video layer is mounted. The
/// two events must agree on ownership, regardless of which happens first.
struct PlayerInlinePresentationState {
    private var sourceOwnerID: UUID?
    private var appearedOwnerID: UUID?
    var isReady: Bool { sourceOwnerID != nil && sourceOwnerID == appearedOwnerID }
    mutating func attach(ownerID: UUID) { sourceOwnerID = ownerID }
    mutating func appear(ownerID: UUID) { appearedOwnerID = ownerID }
    mutating func disappear(ownerID: UUID? = nil) {
        if ownerID == nil || appearedOwnerID == ownerID { appearedOwnerID = nil }
    }
}

struct PlayerPictureInPictureState {
    enum Mode { case automatic, manual, floating }
    private(set) var mode: Mode?
    private(set) var isRetainingSession = false
    private(set) var isStopping = false
    private(set) var isBeingReplaced = false
    private(set) var restorationSucceeded = false
    private(set) var sessionID = UUID()

    mutating func begin(_ mode: Mode) {
        guard !isRetainingSession else { return }
        self.mode = mode
        isRetainingSession = true
        isStopping = false
        isBeingReplaced = false
        restorationSucceeded = false
        sessionID = UUID()
    }
    mutating func fallBackToFloating() {
        guard mode == .manual, !isStopping else { return }
        mode = .floating
    }
    var shouldRestoreOnForeground: Bool { mode == .automatic && isRetainingSession && !isStopping }
    var shouldRestoreInterface: Bool { isRetainingSession && !isBeingReplaced }
    mutating func willStop(replacing: Bool = false) {
        isStopping = true
        isBeingReplaced = isBeingReplaced || replacing
    }
    mutating func restored(_ success: Bool) { restorationSucceeded = success }
    mutating func finish(failed: Bool = false, replaced: Bool = false) -> PlayerPictureInPictureStopReason {
        let reason: PlayerPictureInPictureStopReason = (replaced || isBeingReplaced) ? .replaced : (failed ? .failedToStart : (restorationSucceeded ? .restored : .closed))
        self = Self()
        return reason
    }
}
