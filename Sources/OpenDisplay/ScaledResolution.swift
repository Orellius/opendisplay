// SPDX-License-Identifier: AGPL-3.0-only
// Copyright © 2026 Orellius - https://github.com/Orellius/opendisplay
// Resolutions the panel does not have. macOS offers only the modes the EDID declares,
// plus the hidden HiDPI ones SkyLight digs out; on a 1440p panel that is exactly one.
// This synthesizes the rest the way BetterDisplay does: build a CGVirtualDisplay at an
// arbitrary looks-like size with hiDPI=1 (so it renders at 2x), then mirror the real
// panel onto it. macOS draws the desktop on the oversized virtual framebuffer and the
// GPU resamples that onto the panel's grid. Above 50% of native the render is larger
// than the panel, so the downsample is true supersampling, and text lands sharper than
// any mode the panel actually enumerates.
//
// Every path here is behind a countdown: apply() arms a timer that tears the whole thing
// down unless confirm() lands first. A mirror topology that goes wrong takes the only
// monitor with it, and a black screen cannot click "undo".
//
// Public surface: options(nativeW:nativeH:), apply(_:to:onResult:), confirm(), revert().
// NOT responsible for: enumerated modes (SkyLight), or the headless remote-access
// display (VirtualDisplay, a separate instance that is never mirrored).

import Cocoa
import MPBridge

/// A looks-like size synthesized from the panel's native size, expressed as a percentage
/// of native width so the ladder reads the same on any panel.
struct ScaledOption: Identifiable, Hashable {
    let looksW: Int
    let looksH: Int
    let percent: Int
    var id: Int { looksW }
    /// The virtual display renders at 2x the looks-like size (hiDPI = 1).
    var pxW: Int { looksW * 2 }
    var pxH: Int { looksH * 2 }
}

final class ScaledResolution {
    /// Seconds a change stays provisional before it reverts itself. Windows uses 15 for
    /// its "Keep these display settings?" box; 10 is his call, and it is long enough to
    /// read a dialog on a screen that just went wrong.
    static let confirmWindow = 10

    private let lock = NSLock()
    private let revertQueue = DispatchQueue(label: "com.orellius.opendisplay.scaled.revert", qos: .userInitiated)
    private var handle: CGVirtualDisplay?
    private var virtualID: CGDirectDisplayID = 0
    private var realID: CGDirectDisplayID = 0
    private var restoreMode: CGDisplayMode?
    private var backstop: DispatchSourceTimer?
    private var activity: NSObjectProtocol?

    private var _active: ScaledOption?
    private var _awaitingConfirm = false
    private var _onAutoRevert: (() -> Void)?
    private var _onTeardown: (() -> Void)?

    var active: ScaledOption? {
        lock.lock(); defer { lock.unlock() }
        return _active
    }

    var awaitingConfirm: Bool {
        lock.lock(); defer { lock.unlock() }
        return _awaitingConfirm
    }

    /// Fired when the countdown expires and the change is rolled back, so the UI resettles.
    var onAutoRevert: (() -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return _onAutoRevert }
        set { lock.lock(); _onAutoRevert = newValue; lock.unlock() }
    }

    /// Internal hook invoked when teardown executes (used for deterministic unit tests).
    var onTeardown: (() -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return _onTeardown }
        set { lock.lock(); _onTeardown = newValue; lock.unlock() }
    }

    deinit {
        teardown(restoringMode: true)
    }

    // The framebuffer the virtual display advertises. hiDPI = 1 doubles the looks-like
    // size, so the largest offerable option is half of this on each axis. 8K is what the
    // descriptor accepts without the private API rejecting the settings outright.
    private static let maxPxW = 7680
    private static let maxPxH = 4320

    // Percentages of native width. Below 100 the UI is larger than native (less desktop
    // space, still supersampled above 50); above 100 it is smaller, with more room.
    private static let ladder = [50, 60, 70, 75, 80, 85, 90, 100, 110, 125, 140, 150, 175, 200]

    /// The synthesized ladder for a panel, largest first, clipped to what the virtual
    /// display can actually render. Empty when the panel's native size is unknown.
    static func options(nativeW: Int, nativeH: Int) -> [ScaledOption] {
        guard nativeW > 0, nativeH > 0 else { return [] }
        let aspect = Double(nativeH) / Double(nativeW)
        var out: [ScaledOption] = []
        for p in ladder {
            // Even on both axes: an odd framebuffer axis is legal, but macOS reports some
            // odd HiDPI modes inconsistently and the 2x pair stops being exact.
            let w = (Int((Double(nativeW) * Double(p) / 100.0).rounded()) / 2) * 2
            let h = (Int((Double(w) * aspect).rounded()) / 2) * 2
            guard w >= 640, h >= 360, w * 2 <= maxPxW, h * 2 <= maxPxH else { continue }
            out.append(ScaledOption(looksW: w, looksH: h, percent: p))
        }
        return out.sorted { $0.looksW > $1.looksW }
    }

    /// Build the virtual display, switch it to its HiDPI mode, mirror `real` onto it, and
    /// arm the revert countdown. `onResult` fires on the main queue once the topology has
    /// settled or failed; registration is asynchronous, so this cannot be synchronous.
    func apply(_ option: ScaledOption, to real: CGDirectDisplayID, onResult: @escaping (Bool) -> Void) {
        teardown(restoringMode: true)
        let savedMode = CGDisplayCopyDisplayMode(real)
        lock.lock()
        realID = real
        restoreMode = savedMode
        lock.unlock()
        // Carry the panel's refresh rate onto the virtual mode so the mirror set is not
        // pinned to 60 Hz. UNVERIFIED above 60: the private API accepts the value, but
        // whether the mirror actually runs at it has not been measured.
        let hz = savedMode?.refreshRate ?? 60
        let mode = CGVirtualDisplayMode(
            width: UInt(option.looksW),
            height: UInt(option.looksH),
            refreshRate: hz > 0 ? hz : 60
        )

        let desc = CGVirtualDisplayDescriptor()
        desc.setDispatchQueue(.main)
        desc.name = "OpenDisplay Scaled"
        desc.maxPixelsWide = UInt32(max(Self.maxPxW, option.pxW))
        desc.maxPixelsHigh = UInt32(max(Self.maxPxH, option.pxH))
        // Match the real panel's physical size so macOS derives a sane DPI for the mirror.
        let mm = CGDisplayScreenSize(real)
        desc.sizeInMillimeters = (mm.width > 0 && mm.height > 0) ? mm : CGSize(width: 600, height: 340)
        desc.vendorID = DisplayMarker.vendorID   // tags this as ours, see PhysicalDisplay
        desc.productID = 0x5CA1
        desc.serialNum = 0x0002     // distinct from the headless display's, so the two coexist

        let display = CGVirtualDisplay(descriptor: desc)
        let settings = CGVirtualDisplaySettings()
        settings.hiDPI = 1
        settings.modes = [mode]
        guard display.apply(settings) else { onResult(false); return }
        lock.lock()
        handle = display
        virtualID = display.displayID
        lock.unlock()

        // The display registers asynchronously and boots at a 1x mode; poll until the
        // HiDPI variant exists rather than guessing a delay that is wrong on a busy box.
        waitForHiDPI(on: display.displayID, looksW: option.looksW, tries: 12) { [weak self] found in
            guard let self else { onResult(false); return }
            self.lock.lock()
            let targetReal = self.realID
            let targetVirtual = self.virtualID
            self.lock.unlock()
            guard let found, SkyLight.setMode(found, on: targetVirtual),
                  Self.mirror(targetReal, onto: targetVirtual) else {
                self.teardown(restoringMode: true)
                onResult(false)
                return
            }
            self.lock.lock()
            self._active = option
            self.lock.unlock()
            // The panel is a mirror slave now, so the GPU cursor plane no longer reaches it
            // and the pointer vanishes, games worst of all. Put it on the software path.
            SoftwareCursor.force()
            self.arm()
            onResult(true)
        }
    }

    /// Keep the current scaled mode: cancels the revert countdown.
    func confirm() {
        lock.lock()
        backstop?.cancel(); backstop = nil
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
        _awaitingConfirm = false
        lock.unlock()
    }

    /// Drop the scaled mode and put the panel back on its own framebuffer.
    func revert() {
        lock.lock()
        let callback = teardownLocked(restoringMode: true)
        lock.unlock()
        callback?()
    }

    /// Arms the auto-revert countdown on a dedicated background queue.
    /// Executes CoreGraphics teardown directly on the timer queue so App Nap or a
    /// non-GUI / stalled main run loop can never leave the display stuck in a mirrored
    /// topology. UI notifications (`onAutoRevert`) are dispatched to main best-effort.
    func arm(after seconds: TimeInterval = Double(ScaledResolution.confirmWindow)) {
        lock.lock()
        _awaitingConfirm = true
        backstop?.cancel()
        backstop = nil
        if let existing = activity {
            ProcessInfo.processInfo.endActivity(existing)
        }
        // Hold an activity assertion while a change is unconfirmed, and run the timer
        // off a dedicated background queue so it does not depend on the main run loop.
        activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .idleSystemSleepDisabled],
            reason: "scaled resolution awaiting confirmation")
        let src = DispatchSource.makeTimerSource(queue: revertQueue)
        src.schedule(deadline: .now() + seconds)
        src.setEventHandler { [weak self] in
            guard let self else { return }
            self.lock.lock()
            guard self._awaitingConfirm else {
                self.lock.unlock()
                return
            }
            let teardownCallback = self.teardownLocked(restoringMode: true)
            let uiCallback = self._onAutoRevert
            self.lock.unlock()

            teardownCallback?()
            if let uiCallback {
                DispatchQueue.main.async { uiCallback() }
            }
        }
        src.resume()
        backstop = src
        lock.unlock()
    }

    /// Unmirror first, then release the virtual display. The other order leaves the panel
    /// mirroring a display that no longer exists, which is exactly the black screen this
    /// whole file is built to avoid.
    private func teardown(restoringMode: Bool) {
        lock.lock()
        let callback = teardownLocked(restoringMode: restoringMode)
        lock.unlock()
        callback?()
    }

    private func teardownLocked(restoringMode: Bool) -> (() -> Void)? {
        backstop?.cancel(); backstop = nil
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
        let hadState = _awaitingConfirm || handle != nil || _active != nil || restoreMode != nil
        _awaitingConfirm = false
        if handle != nil {
            SoftwareCursor.restore()   // the panel drives its own pipe again, hardware cursor is fine
            if realID != 0 {
                Self.mirror(realID, onto: kCGNullDirectDisplay)
            }
        }
        handle = nil
        virtualID = 0
        if restoringMode, let restoreMode, realID != 0 {
            _ = SkyLight.setMode(restoreMode, on: realID)
        }
        restoreMode = nil
        _active = nil
        return hadState ? _onTeardown : nil
    }

    private func waitForHiDPI(
        on id: CGDirectDisplayID,
        looksW: Int,
        tries: Int,
        then: @escaping (CGDisplayMode?) -> Void
    ) {
        if let m = Self.hidpiMode(on: id, looksW: looksW) { then(m); return }
        guard tries > 0 else { then(nil); return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self else { then(nil); return }
            self.waitForHiDPI(on: id, looksW: looksW, tries: tries - 1, then: then)
        }
    }

    private static func hidpiMode(on id: CGDirectDisplayID, looksW: Int) -> CGDisplayMode? {
        let opts = [kCGDisplayShowDuplicateLowResolutionModes as String: true] as CFDictionary
        guard let modes = CGDisplayCopyAllDisplayModes(id, opts) as? [CGDisplayMode] else { return nil }
        return modes.filter { $0.width == looksW && $0.pixelWidth == 2 * looksW }
            .max { $0.refreshRate < $1.refreshRate }
    }

    /// `master` drives the mode; kCGNullDirectDisplay disables mirroring.
    /// .forSession, never .permanently: a bad topology must not survive a logout.
    @discardableResult
    private static func mirror(_ display: CGDirectDisplayID, onto master: CGDirectDisplayID) -> Bool {
        var cfg: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&cfg) == .success else { return false }
        CGConfigureDisplayMirrorOfDisplay(cfg, display, master)
        return CGCompleteDisplayConfiguration(cfg, .forSession) == .success
    }
}
