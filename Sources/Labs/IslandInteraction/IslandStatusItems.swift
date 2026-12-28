import AppKit
import ApplicationServices

/// Where the menu bar icons are, through Accessibility (only when it is
/// already allowed; never prompts).
///
/// Up to macOS 26 every icon had a small window of its own, which the window
/// list shows. macOS 27 draws the whole menu bar in one window, so there the
/// icons were invisible to SparkV and the wings covered them.
///
/// Reading is kept light: an app is asked once whether it has icons, and
/// after that only the apps that do are read again.
final class IslandStatusItems: @unchecked Sendable {
    static let shared = IslandStatusItems()

    private let lock = NSLock()
    /// Asked before: true when the app has menu bar icons.
    private var known: [pid_t: Bool] = [:]
    private var lastFullLook = Date.distantPast
    /// Apps may add an icon later: everyone is asked again this often.
    private static let fullLookInterval: TimeInterval = 600

    /// Icon frames in AppKit coordinates, all displays. Call off the main
    /// thread: every app answers for itself, 0.15 s at most.
    func frames(pids: [pid_t], primaryHeight: CGFloat) -> [CGRect] {
        let ask = lock.withLock { () -> [pid_t] in
            let now = Date()
            if now.timeIntervalSince(lastFullLook) > Self.fullLookInterval {
                lastFullLook = now
                known = [:]
            }
            let running = Set(pids)
            known = known.filter { running.contains($0.key) }
            return pids.filter { known[$0] != false }
        }
        var frames: [CGRect] = []
        for pid in ask {
            guard let found = Self.read(pid) else { continue } // no answer: ask again next time
            lock.withLock { known[pid] = !found.isEmpty }
            frames += found.map { IslandScreenCoordinates.appKitRect(fromCG: $0, primaryScreenHeight: primaryHeight) }
        }
        return frames
    }

    /// The app's icon frames (top-left origin); empty when it has none, nil
    /// when it didn't answer in time.
    private static func read(_ pid: pid_t) -> [CGRect]? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.15)
        var barRef: CFTypeRef?
        switch AXUIElementCopyAttributeValue(app, "AXExtrasMenuBar" as CFString, &barRef) {
        case .success: break
        case .cannotComplete: return nil
        default: return []
        }
        guard let barRef, CFGetTypeID(barRef) == AXUIElementGetTypeID() else { return [] }
        let bar = barRef as! AXUIElement
        AXUIElementSetMessagingTimeout(bar, 0.15)
        var childrenRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(bar, kAXChildrenAttribute as CFString, &childrenRef) == .success,
              let children = childrenRef as? [AXUIElement] else { return [] }
        return children.compactMap { child in
            AXUIElementSetMessagingTimeout(child, 0.15)
            return IslandAppMenus.frame(of: child)
        }.filter { $0.width >= 1 && $0.height >= 1 }
    }
}
