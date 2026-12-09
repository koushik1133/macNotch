import AppKit
import ScreenCaptureKit

/// YouTube mode (Ambient Light › YouTube): the light takes its colors from
/// the video on screen while the waves keep following the sound.
///
/// Runs only while the option is on, Ambient Light is on, Screen Recording
/// is allowed, and the frontmost app's front window is a YouTube page (any
/// browser, windowed or full screen). It grabs a 64×36 thumbnail of that
/// window four times a second; no frame is stored, logged or sent anywhere.
/// Anything else (another tab, another app) gives the light its normal
/// colors back.
@MainActor
final class AmbientYouTubeColors {
    static let shared = AmbientYouTubeColors()
    private static let feature = "Ambient Light YouTube mode"
    /// Browsers whose YouTube windows are followed.
    static let browsers: Set<String> = [
        "com.google.Chrome", "com.google.Chrome.beta", "com.google.Chrome.canary", "com.apple.Safari",
        "company.thebrowser.Browser", "com.microsoft.edgemac", "com.brave.Browser", "org.mozilla.firefox",
        "com.operasoftware.Opera", "com.vivaldi.Vivaldi",
    ]

    /// True while colors are coming from a video (for the settings view).
    private(set) var isFollowingVideo = false
    var onChange: (([AmbientLightPalette.RGB]?) -> Void)?

    private var loop: Task<Void, Never>?
    private var slots: [AmbientLightPalette.RGB] = []
    private var lastWindowLookup = Date.distantPast
    private var window: SCWindow?

    /// Starts or stops with the setting, Ambient Light and the permission.
    func refresh() {
        let settings = AmbientLightSettings.shared
        let wanted = settings.youTubeColors && settings.isActive && PermissionCenter.shared.isGranted(.screenRecording)
        if wanted, loop == nil {
            PermissionCenter.shared.noteScreenCaptureUse(from: Self.feature)
            loop = Task { [weak self] in
                while !Task.isCancelled {
                    await self?.tick()
                    try? await Task.sleep(for: .milliseconds(250))
                }
            }
        } else if !wanted, let running = loop {
            running.cancel()
            loop = nil
            release()
        }
    }

    /// Called from the setting's toggle: asks for Screen Recording once.
    func requestPermission() async {
        _ = await PermissionCenter.shared.request(.screenRecording, from: Self.feature)
        refresh()
    }

    private func release() {
        window = nil
        slots = []
        if isFollowingVideo {
            isFollowingVideo = false
            onChange?(nil)
        }
    }

    private func tick() async {
        // Only while something plays: a paused video costs nothing.
        guard AmbientLightController.shared.isAudioActive else { return release() }
        guard let front = NSWorkspace.shared.frontmostApplication,
              let bundleID = front.bundleIdentifier, Self.browsers.contains(bundleID) else { return release() }
        // The window list is looked up at most every 1.5 s (a tab switch
        // changes the title; capture keeps using the same window meanwhile).
        if window == nil || Date().timeIntervalSince(lastWindowLookup) > 1.5 {
            lastWindowLookup = Date()
            window = await youTubeWindow(pid: front.processIdentifier)
        }
        guard let window else { return release() }
        guard let colors = await Self.sample(window) else { return }
        blend(colors)
    }

    /// The app's frontmost on-screen YouTube window ("… - YouTube" title).
    private func youTubeWindow(pid: pid_t) async -> SCWindow? {
        guard let content = try? await PermissionCenter.shared.shareableContent(from: Self.feature, excludingDesktopWindows: true, maxAge: 1) else { return nil }
        return content.windows
            .filter { $0.owningApplication?.processID == pid && $0.isOnScreen && $0.windowLayer == 0 && $0.frame.width > 200 }
            .first { ($0.title ?? "").localizedCaseInsensitiveContains("YouTube") }
    }

    /// Dominant colors of a small thumbnail of the window.
    nonisolated private static func sample(_ window: SCWindow) async -> [AmbientLightPalette.RGB]? {
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let configuration = SCStreamConfiguration()
        configuration.width = 64
        configuration.height = 36
        configuration.showsCursor = false
        configuration.capturesAudio = false
        guard let image = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration) else { return nil }
        let colors = AmbientLightPalette.dominantColors(image)
        return colors.isEmpty ? nil : colors
    }

    /// Eases each color slot toward the nearest new color, so the light
    /// drifts with the picture instead of flickering frame to frame.
    private func blend(_ fresh: [AmbientLightPalette.RGB]) {
        var next = slots
        if next.isEmpty {
            next = fresh
        } else {
            var unused = fresh
            for index in next.indices {
                guard !unused.isEmpty else { break }
                let hue = AmbientLightPalette.hsb(next[index]).h
                let nearest = unused.indices.min {
                    AmbientLightPalette.hueDistance(AmbientLightPalette.hsb(unused[$0]).h, hue)
                        < AmbientLightPalette.hueDistance(AmbientLightPalette.hsb(unused[$1]).h, hue)
                }!
                let target = unused.remove(at: nearest)
                let k = 0.35
                next[index] = .init(r: next[index].r + (target.r - next[index].r) * k,
                                    g: next[index].g + (target.g - next[index].g) * k,
                                    b: next[index].b + (target.b - next[index].b) * k)
            }
            // A scene with more colors than before adds them.
            next.append(contentsOf: unused.prefix(max(0, 4 - next.count)))
            // Fewer colors now: drop the extra slots.
            if fresh.count < next.count { next = Array(next.prefix(max(fresh.count, 1))) }
        }
        let moved = zip(next, slots).map { abs($0.r - $1.r) + abs($0.g - $1.g) + abs($0.b - $1.b) }.max() ?? 1
        guard !isFollowingVideo || next.count != slots.count || moved > 0.02 else { return }
        slots = next
        isFollowingVideo = true
        onChange?(next)
    }
}
