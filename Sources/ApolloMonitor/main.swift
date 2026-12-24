// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Nicholas Smith

import ApolloMonitorCore
import AppKit
import HotkeyKit
import StatusItemKit

/// Apollo Monitor — a menu-bar control for the Apollo's monitor level.
///
/// The Apollo exposes no volume control to Core Audio, so macOS volume keys and
/// `set volume` cannot touch it. This drives UA Mixer Engine's StateTree API
/// directly (127.0.0.1:4710) instead, which is the same channel UAD Console
/// uses, and works whether or not the Console window is open.
final class App: NSObject, NSApplicationDelegate {
    private enum Token {
        static let up = "monitor.up"
        static let down = "monitor.down"
        static let mute = "monitor.mute"
        static let lineUp = "line.up"
        static let lineDown = "line.down"
    }

    /// NX media-key codes, from `IOKit/hidsystem/ev_keymap.h`.
    private enum MediaKey {
        static let soundUp: Int32 = 0    // NX_KEYTYPE_SOUND_UP
        static let soundDown: Int32 = 1  // NX_KEYTYPE_SOUND_DOWN
        static let mute: Int32 = 7       // NX_KEYTYPE_MUTE
        static let play: Int32 = 16      // NX_KEYTYPE_PLAY, F8 on Apple keyboards
        static let previous: Int32 = 18  // NX_KEYTYPE_PREVIOUS
        static let rewind: Int32 = 20    // NX_KEYTYPE_REWIND, F7 on Apple keyboards
    }

    /// F7 and F8 as ordinary function keys, from `Carbon/HIToolbox/Events.h`.
    private enum FunctionKey {
        static let f7: CGKeyCode = 98
        static let f8: CGKeyCode = 100
    }

    /// F7 and F8 move Line 3–4. A keyboard sends either the media key printed on
    /// the cap or the plain function key, depending on the keyboard and on macOS's
    /// "Use F1, F2, etc. keys as standard function keys", so both are bound.
    private static let lineBindings: [Binding] = [
        Binding(token: Token.lineDown, trigger: .key(FunctionKey.f7, [])),
        Binding(token: Token.lineUp, trigger: .key(FunctionKey.f8, [])),
    ] + [
        (Token.lineDown, MediaKey.rewind), (Token.lineDown, MediaKey.previous),
        (Token.lineUp, MediaKey.play),
    ].flatMap { token, key in
        [Binding(token: token, trigger: .mediaKey(key, [])),
         Binding(token: token, trigger: .mediaKey(key, [.fn]))]
    }

    private var status: StatusItemController!
    /// Once a minute, in his turn with the other mascots, Apollo blinks.
    private var minuteCue: MinuteCue!
    private var blinkTime: TimeInterval?
    private lazy var blinkAnimation = IconAnimation(duration: CharacterIcon.apolloBlinkDuration, frame: { [weak self] t in
        self?.blinkTime = t
        self?.refreshIcon()
    }, completion: { [weak self] in
        self?.blinkTime = nil
        self?.refreshIcon()
    })
    /// While the Apollo is dimmed the lit ticks pulse, 0.5625 s at 75% green
    /// and 0.5625 s full green, easing between the two rather than snapping.
    /// Runs only while dim is on.
    private var dimPulseTimer: Timer?
    private var dimPulseLow = false
    /// The lit ticks' current opacity, 0.75 … 1, as the fade moves it.
    private var dimPulseAlpha: CGFloat = 1
    private var dimPulseFrom: CGFloat = 1
    private lazy var dimPulseFade = IconAnimation(duration: 0.18, frame: { [weak self] t in
        guard let self else { return }
        let p = t / 0.18
        let eased = CGFloat(p * p * (3 - 2 * p))   // smoothstep: ease in and out
        self.dimPulseAlpha = self.dimPulseFrom + (self.dimPulseTarget - self.dimPulseFrom) * eased
        self.refreshIcon()
    }, completion: { [weak self] in
        guard let self else { return }
        self.dimPulseAlpha = self.dimPulseTarget
        self.refreshIcon()
    })
    private var dimPulseTarget: CGFloat { dimPulseLow ? 0.75 : 1 }
    /// Gives up this item's width while Curtain reveals its hidden block, so the
    /// block has room to land; restores itself from the TTL if Curtain vanishes.
    private var yieldClient: YieldClient!
    private let engine = EngineClient()
    private let output = DefaultOutputWatcher()
    /// Restarts the mixer engine when it has lost an Apollo that macOS still sees.
    private let recovery = EngineRecovery()
    private let hud = VolumeHUD()
    private let overlayPreference = OverlayPreference()
    private var tap: HotkeyTap!
    private var trustTimer: Timer?

    /// Clock time for the engine-recovery rows ("restarted 14:02").
    private let clockFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm"
        return f
    }()

    /// What the overlay last reflected, so it only appears on a real change.
    /// Tracked even while the overlay is switched off — see
    /// `showOverlayIfStateChanged`.
    private struct Observed: Equatable {
        let db: Double
        let muted: Bool
    }
    private var lastObserved: Observed?
    /// Coalesced UI work. Redrawing runs on the next main-queue turn rather than
    /// inside the event-tap callback, so the keystroke is never waiting on drawing.
    private var pendingState: MonitorState?
    private var uiRefreshScheduled = false
    /// What the menu-bar icon was last drawn from, to skip identical redraws.
    private var lastIconKey: String?

    /// Menu ▸ Preferences… (⌘,): Start at Login, the overlay and the icon.
    private lazy var preferences = PreferencesPane.apolloMonitor(model: PreferencesModel(
        overlayPreference: overlayPreference,
        onOverlay: { [weak self] on in self?.setOverlay(on) },
        onIconStyle: { [weak self] style in self?.setIconStyle(style) }
    ))
    /// Turns taps and holds of the volume keys into dB.
    private var ramp = KeyRamp()
    private let repeatProbe = KeyRepeatProbe()
    /// Dragging the menu slider is its own feedback; an overlay on top of the open
    /// menu would just be in the way.
    private var hudSuppressedUntil = Date.distantPast
    /// F7 and F8 show Line 3–4 in the overlay until then, which leaves time for
    /// the engine's echo to bring the bar into line. Other changes to it do not.
    private var lineOverlayUntil = Date.distantPast

    /// The slider inside the currently-open menu, if any, so pushes from the
    /// hardware knob move it while the user is looking at it.
    private weak var lineSlider: VolumeSliderView?
    private weak var sliderView: VolumeSliderView?
    private weak var muteView: ToggleMenuItemView?
    private weak var dimView: ToggleMenuItemView?

    func applicationDidFinishLaunching(_ notification: Notification) {
        status = StatusItemController(
            pollInterval: 5,
            onPoll: { [weak self] in
                self?.reassertTap()
                // Belt and braces: the property listener normally keeps this
                // current, but a stale answer here means the volume keys go to
                // the wrong device.
                self?.output.refresh()
                self?.refreshIcon()
                // The recovery grace period has to elapse even when nothing
                // else changes, so it is ticked from here as well as on change.
                self?.evaluateRecovery()
            },
            onBuildMenu: { [weak self] menu in self?.buildMenu(menu) }
        )
        status.start()
        yieldClient = YieldClient(item: status)
        yieldClient.start()
        minuteCue = MinuteCue { [weak self] in
            guard IconStyle.current == .apollo else { return }
            self?.blinkAnimation.start()
        }
        minuteCue.start()

        output.onPresenceChange = { [weak self] in self?.refreshIcon() }
        engine.onChange = { [weak self] state in self?.scheduleUIRefresh(state) }
        engine.start()

        // A restart timed from before sleep would fire the instant the machine
        // wakes, right when the engine is re-enumerating; restart the clock instead.
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.recovery.noteWake()
            self?.evaluateRecovery()
        }

        // The machine's own volume keys, not a chord: macOS cannot control the
        // Apollo's level (it has no Core Audio volume), so pressing them today
        // only raises a HUD with a greyed-out slider. Taking them over is both the
        // obvious gesture and free of the conflicts a chord like ⌘⌥↑ runs into.
        //
        // Bound with and without `.fn` because some keyboards report the function
        // layer's modifier on media keys and `Binding.matches` is exact.
        tap = HotkeyTap(
            bindings: [
                Binding(token: Token.up, trigger: .mediaKey(MediaKey.soundUp, [])),
                Binding(token: Token.up, trigger: .mediaKey(MediaKey.soundUp, [.fn])),
                Binding(token: Token.down, trigger: .mediaKey(MediaKey.soundDown, [])),
                Binding(token: Token.down, trigger: .mediaKey(MediaKey.soundDown, [.fn])),
                // Mute must not repeat on hold, or holding it would flap the
                // output on and off several times a second.
                Binding(token: Token.mute, trigger: .mediaKey(MediaKey.mute, []),
                        repeatsOnHold: false),
                Binding(token: Token.mute, trigger: .mediaKey(MediaKey.mute, [.fn]),
                        repeatsOnHold: false),
            ] + Self.lineBindings,
            onMatch: { [weak self] token in self?.handle(token: token) ?? false }
        )

        if !tap.isTrusted { tap.requestTrust() }
        startTapIfPossible()
        refreshIcon()
    }

    // MARK: - Tap lifecycle

    private func startTapIfPossible() {
        // Gate on trust, not on start()'s return: an untrusted process can get a
        // non-nil-but-inert tap, and granting permission later won't activate it
        // without recreating.
        guard tap.isTrusted else {
            scheduleTrustRecheck()
            refreshIcon()
            return
        }
        if !tap.isRunning { tap.start() }
        repeatProbe.start()
        trustTimer?.invalidate()
        trustTimer = nil
        refreshIcon()
    }

    /// Other apps re-create their session taps on display reconfiguration,
    /// head-inserting in front of ours, after which they see our keys first.
    /// Re-creating ours each poll tick keeps it frontmost at negligible cost.
    private func reassertTap() {
        guard let tap, tap.isTrusted, tap.isRunning else { return }
        repeatProbe.stop()
        tap.stop()
        tap.start()
        repeatProbe.start()
    }

    private func scheduleTrustRecheck() {
        guard trustTimer == nil else { return }
        trustTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            guard let self else { return }
            if self.tap.isTrusted { self.startTapIfPossible() }
        }
    }

    // MARK: - Action

    /// Returns true to swallow the volume key so macOS never also acts on it —
    /// which is what suppresses the useless greyed-out volume HUD.
    ///
    /// Passing the key through is the important branch: unless the Apollo is both
    /// the current output device and reachable, the key has to keep working the way
    /// it always did, or switching to the built-in speakers would leave them with
    /// no volume keys at all.
    private func handle(token: String) -> Bool {
        guard output.isUniversalAudio, engine.state.isLive else { return false }

        if token == Token.mute {
            engine.toggleMute()
            return true
        }

        let direction: StepDirection
        switch token {
        case Token.up, Token.lineUp: direction = .up
        case Token.down, Token.lineDown: direction = .down
        default: return false
        }
        let isLine = token == Token.lineUp || token == Token.lineDown
        // Without a usable Line 3–4 send, F7 and F8 keep their normal jobs.
        if isLine, !engine.state.line.available { return false }

        // Everything here is on the event-tap callback, which the system will
        // disable if it dawdles, and which delays the keystroke itself. So this
        // does only arithmetic and a socket write; drawing happens afterwards.
        let state = engine.state
        let move = ramp.move(
            token: token, direction, isRepeat: repeatProbe.isRepeat,
            now: ProcessInfo.processInfo.systemUptime,
            position: isLine ? state.line.tapered ?? 0 : state.tapered,
            grid: isLine ? KeyRamp.lineGrid : KeyRamp.monitorGrid
        )
        if isLine { lineOverlayUntil = Date().addingTimeInterval(0.5) }
        switch move {
        case .none: break
        case .tap where isLine: return engine.stepLine(direction, step: KeyRamp.tapStep)
        case .tap: engine.stepDb(direction, step: KeyRamp.tapStep)
        case .position(let position) where isLine: engine.setLinePosition(position)
        case .position(let position): engine.setPosition(position)
        }
        return true
    }

    // MARK: - Coalesced UI

    /// State changes arrive in bursts — the optimistic write, then the engine's dB
    /// echo, then its coarser tapered echo — and each one used to trigger a full
    /// redraw from inside the tap callback. Collapsing them into one pass on the
    /// next main-queue turn keeps the keystroke off the drawing path.
    private func scheduleUIRefresh(_ state: MonitorState) {
        pendingState = state
        guard !uiRefreshScheduled else { return }
        uiRefreshScheduled = true

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.uiRefreshScheduled = false
            guard let state = self.pendingState else { return }
            self.pendingState = nil

            self.refreshIcon()
            self.sliderView?.apply(
                tapered: state.tapered, db: state.db, isLive: state.isLive
            )
            self.refreshLineSlider(state)
            self.applyToggles(state)
            self.showOverlayIfStateChanged(state)
            self.showLineOverlayAfterKeyPress(state)
            self.evaluateRecovery()
        }
    }

    private func refreshLineSlider(_ state: MonitorState) {
        lineSlider?.apply(tapered: state.line.tapered ?? 0, db: state.line.db ?? -144,
                          isLive: state.isLive && state.line.available)
    }

    /// Keeps the open menu's Mute and Dim ticks on the engine's state.
    private func applyToggles(_ state: MonitorState) {
        for (view, on) in [(muteView, state.muted), (dimView, state.dimmed)] {
            guard let view else { continue }
            if view.isOn != on { view.isOn = on }
            if view.isEnabled != state.isLive { view.isEnabled = state.isLive }
        }
    }

    private func evaluateRecovery() {
        recovery.evaluate(engine.state, hardwarePresent: output.isUniversalAudioPresent)
    }

    /// The overlay follows the state itself rather than the keypress, so turning the
    /// knob on the Apollo, moving Console's fader, or muting from the menu all show
    /// the same readout. Driven off dB rather than the tapered position because dB
    /// changes on every single press, and off mute because muting changes no level
    /// at all — without it the mute key would have no visible effect beyond the
    /// menu-bar arc turning red.
    private func showOverlayIfStateChanged(_ state: MonitorState) {
        guard state.isLive else { return }

        // Track even while the overlay is switched off, or the record goes stale:
        // changes made with it off would leave the last *shown* value behind, and
        // coming back to that value later would read as "no change" and show
        // nothing.
        let previous = lastObserved
        lastObserved = Observed(db: state.db, muted: state.muted)

        guard overlayPreference.isEnabled else { return }
        guard let previous, previous != lastObserved else { return }
        guard Date() >= hudSuppressedUntil else { return }

        hud.show(
            deviceName: state.deviceName,
            db: state.db,
            fraction: state.tapered,
            muted: state.muted
        )
    }

    private func showLineOverlayAfterKeyPress(_ state: MonitorState) {
        guard Date() < lineOverlayUntil, overlayPreference.isEnabled, state.isLive,
              let db = state.line.db, let tapered = state.line.tapered else { return }
        hud.show(deviceName: "Line 3–4", db: db, fraction: tapered)
    }

    // MARK: - Icon + menu

    private func refreshIcon() {
        // No Universal Audio device, nothing to control: off the bar until one
        // appears. Ahead of the redraw cache, which knows nothing of presence.
        status.isSuppressed = !output.isUniversalAudioPresent
        let state = engine.state
        let fraction = CGFloat(state.tapered)
        let live = state.isLive && tap?.isRunning == true
        updateDimPulse(live && state.dimmed && !state.muted)
        // Muted reads red; dimmed pulses the green (muted wins when both are on).
        let tickColor: NSColor = state.muted ? .systemRed
            : NSColor.systemGreen.withAlphaComponent(dimPulseAlpha)

        // The arc is 18 points across, so changes finer than this cannot show.
        // Skipping identical redraws matters during a held key, when the level
        // changes several times a second.
        let blink = blinkTime.map { CharacterIcon.apolloBlinkClosure(at: $0) } ?? 0
        let key = "\(Int((state.tapered * 200).rounded()))|\(live)|\(state.muted)|\(Int(dimPulseAlpha * 100))|\(IconStyle.current.rawValue)|\(Int(blink * 20))"
        guard key != lastIconKey else { return }
        lastIconKey = key

        // Full colour, not a template: template tinting keeps only the drawn alpha
        // and would throw the green away. `MeterIcon.arc` draws its track at 28%
        // alpha of the same colour, so this reads as a soft green track with a
        // solid green fill, and stays legible on a light or dark menu bar.
        //
        // Grey when the level cannot be changed — engine down, Apollo offline,
        // or Accessibility not yet granted. The menu says which.
        if IconStyle.current == .apollo {
            status.setIcon(CharacterIcon.apollo(level: fraction, online: live, blink: blink, tickColor: tickColor))
            return
        }
        status.setIcon(MeterIcon.arc(
            fraction: fraction,
            color: live ? tickColor : .systemGray
        ))
    }

    private func updateDimPulse(_ on: Bool) {
        guard on else {
            dimPulseTimer?.invalidate()
            dimPulseTimer = nil
            dimPulseFade.cancel()
            dimPulseLow = false
            dimPulseAlpha = 1
            return
        }
        guard dimPulseTimer == nil else { return }
        dimPulseTimer = Timer.scheduledTimer(withTimeInterval: 0.5625, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.dimPulseFade.cancel()
            self.dimPulseFrom = self.dimPulseAlpha
            self.dimPulseLow.toggle()
            self.dimPulseFade.start()
        }
    }

    private func buildMenu(_ menu: NSMenu) {
        let state = engine.state

        // Take over enabling. AppKit's automatic version disables anything with a
        // nil action, which greys out the slider row even when the Apollo is
        // connected and it is perfectly usable.
        menu.autoenablesItems = false

        // Read-only, so grey like every other row you cannot click.
        menu.addItem(InfoMenuItem.make(state.statusLine))

        let sliderItem = NSMenuItem()
        let slider = VolumeSliderView(
            tapered: state.tapered, db: state.db, isLive: state.isLive
        )
        slider.onPercentChange = { [weak self] percent in
            guard let self else { return }
            self.hudSuppressedUntil = Date().addingTimeInterval(1)
            self.engine.setPercent(percent)
        }
        // Tracking ignored live updates; show the position the hardware settled on.
        slider.onTrackingEnd = { [weak self] in
            guard let self else { return }
            let current = self.engine.state
            self.sliderView?.apply(
                tapered: current.tapered, db: current.db, isLive: current.isLive
            )
        }
        sliderItem.view = slider
        sliderItem.isEnabled = state.isLive
        sliderView = slider
        menu.addItem(sliderItem)

        menu.addItem(.separator())

        // Keep-open checkboxes: ticking Mute or Dim leaves the menu up, and the
        // ticks follow the engine (knob, Console, volume keys) while it is.
        let mute = ToggleMenuItem.make(title: "Mute", isOn: state.muted, enabled: state.isLive) { [weak self] on in
            self?.engine.setMuted(on)
        }
        muteView = ToggleMenuItem.view(of: mute)
        menu.addItem(mute)

        let dim = ToggleMenuItem.make(title: "Dim", isOn: state.dimmed, enabled: state.isLive) { [weak self] on in
            self?.engine.setDimmed(on)
        }
        dimView = ToggleMenuItem.view(of: dim)
        menu.addItem(dim)

        if let position = state.line.tapered, let db = state.line.db {
            menu.addItem(.separator())
            menu.addItem(InfoMenuItem.make("Line 3–4 · Virtual 1/2"))
            let view = VolumeSliderView(tapered: position, db: db,
                                        isLive: state.isLive && state.line.available)
            view.onPercentChange = { [weak self] in self?.engine.setLinePercent($0) }
            view.onTrackingEnd = { [weak self] in
                guard let self else { return }
                self.refreshLineSlider(self.engine.state)
            }
            let item = NSMenuItem()
            item.view = view
            lineSlider = view
            menu.addItem(item)
        }

        addRecoveryItems(to: menu, state: state)

        if !(tap?.isTrusted ?? false) {
            menu.addItem(.separator())
            menu.addItem(actionItem("⚠ Grant Accessibility…", #selector(grantTrust)))
        } else if !output.isUniversalAudio {
            // Otherwise "my volume keys stopped controlling the Apollo" is a
            // mystery with no visible cause.
            menu.addItem(.separator())
            menu.addItem(InfoMenuItem.make("Volume keys: system output isn't the Apollo"))
        }

        PreferencesMenu.addFooter(to: menu, appName: "Apollo Monitor") { [weak self] in
            self?.preferences.show()
        }

        // Every option leaves the menu open (Mute and Dim already do, as
        // ToggleMenuItems); Quit and the "…" items, which open something, close it.
        KeepOpenMenu.apply(to: menu.items)
    }

    /// Engine recovery, shown only while it is relevant: the engine says the Apollo
    /// is offline but Core Audio still has it (a stale engine — say what is about
    /// to happen and offer to do it now), or a restart was issued recently.
    private func addRecoveryItems(to menu: NSMenu, state: MonitorState) {
        let stale = state.socketConnected && !state.deviceOnline && output.isUniversalAudioPresent
        let recent = recovery.lastAttempt.flatMap { attempt in
            Date().timeIntervalSince(attempt.date) < 3600 ? attempt : nil
        }
        guard stale || recent != nil else { return }

        menu.addItem(.separator())
        if stale {
            let line: String
            if let due = recovery.pendingRestartAt {
                let wait = max(0, due.timeIntervalSinceNow)
                line = "Apollo is present but the mixer engine lost it · restarting engine in \(RelativeTime.short(wait))"
            } else {
                line = "Apollo is present but the mixer engine lost it"
            }
            menu.addItem(InfoMenuItem.make(line))
        }
        if let recent {
            let when = clockFormatter.string(from: recent.date)
            let line = recent.succeeded
                ? "Mixer engine restarted \(when)\(recent.manual ? "" : " to recover the Apollo")"
                : "⚠ Mixer engine restart failed \(when)"
            menu.addItem(InfoMenuItem.make(line))
        }
        if state.socketConnected && !state.isLive {
            menu.addItem(actionItem("Restart UA Mixer Engine", #selector(restartEngine(_:))))
        }
    }

    private func actionItem(_ title: String, _ selector: Selector, key: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: selector, keyEquivalent: key)
        item.target = self
        return item
    }

    // MARK: - Menu selectors

    /// Kept open by `KeepOpenMenu`, so the row greys out once pressed rather
    /// than inviting a second restart; the next menu shows how it went.
    @objc private func restartEngine(_ sender: NSMenuItem) {
        recovery.restartNow()
        sender.isEnabled = false
    }

    @objc private func grantTrust() {
        tap.requestTrust()
        startTapIfPossible()
    }

    private func setOverlay(_ on: Bool) {
        overlayPreference.isEnabled = on
        // Switching it off while it happens to be on screen should take it down
        // now, not leave it sitting there for its remaining second.
        if !overlayPreference.isEnabled { hud.dismiss() }
    }

    private func setIconStyle(_ style: IconStyle) {
        IconStyle.current = style
        lastIconKey = nil
        refreshIcon()
    }
}

// MARK: - Headless one-shot mode

/// `ApolloMonitor --step up|down` adjusts the level once and exits, without a
/// menu-bar item. Two uses: binding the hotkeys with an external tool (this path
/// needs no Accessibility permission, unlike the event tap), and exercising the
/// write path without a UI.
func runHeadlessStep(_ direction: StepDirection) {
    let engine = EngineClient()
    var stepped = false

    engine.onChange = { state in
        guard state.isLive, !stepped else { return }
        stepped = true
        engine.stepDb(direction)
        // Let the engine's echo land so the number printed is the level the
        // hardware actually settled on, not just what we asked for.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            print(LevelDb.label(engine.state.db))
            exit(0)
        }
    }
    engine.start()

    DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
        FileHandle.standardError.write(Data("ApolloMonitor: engine not ready\n".utf8))
        exit(1)
    }

    // The run loop (not dispatchMain) so EngineClient's Timers fire too.
    RunLoop.main.run()
    exit(1)
}

// MARK: - Entry point

let arguments = CommandLine.arguments
if arguments.count >= 2, arguments[1] == "--step" {
    let direction: StepDirection = arguments.count > 2 && arguments[2] == "down" ? .down : .up
    runHeadlessStep(direction)
}

// --login on|off|status registers, unregisters or reports Start at Login and
// exits — the shared StatusItemKit entry point, since SMAppService can only
// register the calling process's own bundle.
LoginCLI.runIfRequested(arguments: arguments)

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = App()
app.delegate = delegate
app.run()
