import AppKit
import AudioToolbox
import CoreAudio
import Observation

/// The mixer's model: which apps play audio, their volumes, and the output devices.
@MainActor
@Observable
final class MixerStore {
    private(set) var apps: [MixerApp] = []
    private(set) var devices: [OutputDevice] = []
    private(set) var currentDevice: OutputDevice?
    private(set) var outputVolume: Float = 1
    private(set) var outputMuted = false
    private(set) var outputHasVolumeControl = false
    private(set) var outputHasMuteControl = false
    private(set) var permission: CapturePermission.Status = .unknown

    /// True while the mixer window is on screen. Level meters only run while it is.
    var isPresented = false {
        didSet {
            guard isPresented != oldValue, !isDemo else { return }
            if isPresented {
                refreshDevices()
                refreshProcesses()
                startMetering()
            } else {
                stopMetering()
                reconcileTaps()
            }
        }
    }

    /// Whether sliders go up to 200 %. Off by default.
    var allowsBoost: Bool {
        didSet {
            guard allowsBoost != oldValue else { return }
            boostChanged()
        }
    }

    /// The highest volume a slider can be set to.
    var volumeCeiling: Float { allowsBoost ? MixerApp.boostCeiling : 1 }

    /// True when Reset All Volumes would change something, including remembered
    /// volumes of apps that are not running.
    var canResetAll: Bool {
        !settings.isEmpty || apps.contains(where: \.isAdjusted)
    }

    var outputCanMute: Bool { outputHasMuteControl || outputHasVolumeControl }

    private var settings: [String: SavedSetting]
    @ObservationIgnored private let permissionOverride: CapturePermission.Status?
    @ObservationIgnored private let persistsSettings: Bool
    /// True for a store with staged content that never touches Core Audio.
    @ObservationIgnored private let isDemo: Bool
    @ObservationIgnored private var systemListeners: [PropertyListener] = []
    @ObservationIgnored private var deviceListeners: [PropertyListener] = []
    @ObservationIgnored private var processListeners: [AudioObjectID: [PropertyListener]] = [:]
    /// Every audio process seen so far, to tell which ones are new.
    @ObservationIgnored private var knownProcesses: Set<AudioObjectID> = []
    @ObservationIgnored private var wakeObserver: NSObjectProtocol?
    @ObservationIgnored private var refreshScheduled = false
    @ObservationIgnored private var saveScheduled = false
    @ObservationIgnored private var meterTimer: Timer?
    @ObservationIgnored private var outputVolumeBeforeMute: Float?
    /// Set once a tap has delivered a real signal. Only matters when the permission
    /// status cannot be read: then no app is muted until capture is known to work.
    @ObservationIgnored private var captureProven = false

    private struct SavedSetting: Codable {
        var volume: Float
        var isMuted: Bool
    }

    private static let settingsKey = "appSettings"
    private static let boostKey = "allowsBoost"
    private static let ownPID = getpid()
    /// How long audio IO keeps running after an app with a custom volume goes quiet.
    /// Keeping it warm means the start of the next sound is not lost.
    private static let idleStopDelay: Duration = .seconds(30)

    /// - Parameters:
    ///   - persistsSettings: Pass `false` for a throwaway store that neither reads nor
    ///     writes saved volumes. The diagnostics use this so they never disturb the
    ///     user's settings or a running copy of the app.
    ///   - permissionOverride: Skips the permission lookup. For diagnostics only.
    ///   - allowsBoost: Overrides the saved preference. For diagnostics only.
    init(
        persistsSettings: Bool = true,
        permissionOverride: CapturePermission.Status? = nil,
        allowsBoost: Bool? = nil
    ) {
        self.persistsSettings = persistsSettings
        self.permissionOverride = permissionOverride
        self.isDemo = false
        let boost = allowsBoost ?? (persistsSettings && UserDefaults.standard.bool(forKey: Self.boostKey))
        self.allowsBoost = boost
        let ceiling = boost ? MixerApp.boostCeiling : 1
        if persistsSettings,
           let data = UserDefaults.standard.data(forKey: Self.settingsKey),
           let decoded = try? JSONDecoder().decode([String: SavedSetting].self, from: data) {
            settings = decoded.mapValues {
                SavedSetting(volume: min(max($0.volume.isFinite ? $0.volume : 1, 0), ceiling), isMuted: $0.isMuted)
            }.filter { MixerApp.isAdjusted(volume: $0.value.volume, isMuted: $0.value.isMuted) }
        } else {
            settings = [:]
        }
        permission = permissionOverride ?? CapturePermission.status

        let system = AudioObjectID.system
        systemListeners = [
            PropertyListener(system, AudioObjectPropertyAddress(kAudioHardwarePropertyProcessObjectList)) { [weak self] in
                self?.attachNewProcesses()
                self?.scheduleRefresh()
            },
            PropertyListener(system, AudioObjectPropertyAddress(kAudioHardwarePropertyDefaultOutputDevice)) { [weak self] in
                self?.refreshDevices()
                self?.reconcileTaps()
            },
            PropertyListener(system, AudioObjectPropertyAddress(kAudioHardwarePropertyDevices)) { [weak self] in
                self?.refreshDevices()
            },
            PropertyListener(system, AudioObjectPropertyAddress(kAudioHardwarePropertyServiceRestarted)) { [weak self] in
                self?.audioServiceRestarted()
            },
        ].compactMap { $0 }

        // Audio IO does not always survive sleep, so start over after waking.
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.rebuildTaps() }
        }

        refreshDevices()
        refreshProcesses()
    }

    /// A store with staged apps and devices and no connection to Core Audio. The
    /// README demo is rendered from one, so it never shows what the person who
    /// renders it happens to be running.
    init(demoApps: [MixerApp], devices: [OutputDevice]) {
        persistsSettings = false
        permissionOverride = .authorized
        isDemo = true
        allowsBoost = false
        settings = [:]
        permission = .authorized
        apps = demoApps
        self.devices = devices
        currentDevice = devices.first
        outputVolume = 0.6
        outputHasVolumeControl = true
        outputHasMuteControl = true
    }

    // MARK: - Intents

    func setVolume(_ volume: Float, for app: MixerApp) {
        guard volume.isFinite else { return }
        app.volume = min(max(volume, 0), volumeCeiling)
        if app.isMuted, volume > 0 {
            app.isMuted = false
        }
        didChangeSetting(of: app)
    }

    /// Call when the user starts dragging a slider.
    func beginVolumeEdit(for app: MixerApp) {
        if !app.isMuted, app.volume >= 0.05 {
            app.volumeBeforeEdit = app.volume
        }
    }

    func toggleMute(for app: MixerApp) {
        if app.isMuted || app.volume < 0.005 {
            // A slider at zero would stay silent after unmuting, so bring it back up.
            if app.volume < 0.005 {
                app.volume = min(app.volumeBeforeEdit ?? 0.5, volumeCeiling)
            }
            app.isMuted = false
        } else {
            app.isMuted = true
        }
        didChangeSetting(of: app)
    }

    func reset(_ app: MixerApp) {
        app.volume = 1
        app.isMuted = false
        app.volumeBeforeEdit = nil
        didChangeSetting(of: app)
    }

    func resetAll() {
        for app in apps {
            app.volume = 1
            app.isMuted = false
            app.volumeBeforeEdit = nil
        }
        settings.removeAll()
        scheduleSave()
        reconcileTaps()
    }

    func setOutputVolume(_ volume: Float) {
        guard let currentDevice, outputHasVolumeControl else { return }
        if isDemo {
            outputVolume = volume
            return
        }
        currentDevice.volume = volume
        outputVolume = volume
        if outputMuted, volume > 0, outputHasMuteControl {
            currentDevice.isMuted = false
            outputMuted = false
        }
    }

    func toggleOutputMute() {
        guard let currentDevice, !isDemo else { return }
        let isSilent = outputMuted || (outputHasVolumeControl && outputVolume < 0.005)
        if isSilent {
            if outputMuted, outputHasMuteControl {
                currentDevice.isMuted = false
                outputMuted = false
            }
            if outputHasVolumeControl, outputVolume < 0.005 {
                setOutputVolume(outputVolumeBeforeMute ?? 0.25)
            }
        } else if outputHasMuteControl {
            currentDevice.isMuted = true
            outputMuted = true
        } else if outputHasVolumeControl {
            // The device has no mute switch, so turn it all the way down instead.
            outputVolumeBeforeMute = outputVolume
            setOutputVolume(0)
        }
    }

    func select(_ device: OutputDevice) {
        if isDemo {
            currentDevice = device
            return
        }
        device.makeSystemDefault()
    }

    func requestPermission() {
        CapturePermission.request { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.permission = self.permissionOverride ?? CapturePermission.status
                self.reconcileTaps()
            }
        }
    }

    /// Destroys every tap so that all apps play at full volume again.
    func shutDown() {
        saveSettings()
        stopMetering()
        for app in apps {
            dropTap(of: app)
        }
    }

    // MARK: - Settings

    private func boostChanged() {
        if persistsSettings {
            UserDefaults.standard.set(allowsBoost, forKey: Self.boostKey)
        }
        guard !allowsBoost else { return }
        // Bring everything that was boosted back to 100 %.
        for app in apps {
            if app.volume > 1 {
                app.volume = 1
            }
            if let before = app.volumeBeforeEdit, before > 1 {
                app.volumeBeforeEdit = 1
            }
        }
        settings = settings.mapValues { SavedSetting(volume: min($0.volume, 1), isMuted: $0.isMuted) }
            .filter { MixerApp.isAdjusted(volume: $0.value.volume, isMuted: $0.value.isMuted) }
        scheduleSave()
        reconcileTaps()
    }

    private func didChangeSetting(of app: MixerApp) {
        if app.isAdjusted {
            settings[app.id] = SavedSetting(volume: app.volume, isMuted: app.isMuted)
        } else if settings[app.id] != nil {
            settings[app.id] = nil
        }
        scheduleSave()
        app.blockedSignature = nil
        reconcileTap(for: app)
    }

    private func scheduleSave() {
        guard !saveScheduled else { return }
        saveScheduled = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard let self else { return }
            self.saveScheduled = false
            self.saveSettings()
        }
    }

    private func saveSettings() {
        guard persistsSettings else { return }
        if let data = try? JSONEncoder().encode(settings) {
            UserDefaults.standard.set(data, forKey: Self.settingsKey)
        }
    }

    // MARK: - Devices

    private func refreshDevices() {
        let all = OutputDevice.all().sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        if all != devices {
            devices = all
        }
        let device = OutputDevice.systemDefault()
        if device != currentDevice {
            currentDevice = device
            outputVolumeBeforeMute = nil
            deviceListeners = []
            if let device {
                let scope = kAudioObjectPropertyScopeOutput
                deviceListeners = [
                    PropertyListener(device.id, AudioObjectPropertyAddress(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, scope: scope)) { [weak self] in
                        self?.refreshOutputVolume()
                    },
                    PropertyListener(device.id, AudioObjectPropertyAddress(kAudioDevicePropertyMute, scope: scope)) { [weak self] in
                        self?.refreshOutputVolume()
                    },
                    PropertyListener(device.id, AudioObjectPropertyAddress(kAudioDevicePropertyNominalSampleRate)) { [weak self] in
                        self?.rebuildTaps()
                    },
                    PropertyListener(device.id, AudioObjectPropertyAddress(kAudioDevicePropertyStreamConfiguration, scope: scope)) { [weak self] in
                        self?.rebuildTaps()
                    },
                ].compactMap { $0 }
            }
        }
        refreshOutputVolume()
    }

    private func refreshOutputVolume() {
        let hasVolume = currentDevice?.hasVolumeControl ?? false
        let hasMute = currentDevice?.hasMuteControl ?? false
        let volume = hasVolume ? (currentDevice?.volume ?? 1) : 1
        let muted = currentDevice?.isMuted ?? false
        if hasVolume != outputHasVolumeControl { outputHasVolumeControl = hasVolume }
        if hasMute != outputHasMuteControl { outputHasMuteControl = hasMute }
        if volume != outputVolume { outputVolume = volume }
        if muted != outputMuted { outputMuted = muted }
    }

    /// The audio server restarted: every object ID this store holds is stale.
    private func audioServiceRestarted() {
        for app in apps {
            dropTap(of: app)
        }
        processListeners = [:]
        knownProcesses = []
        deviceListeners = []
        currentDevice = nil
        refreshDevices()
        refreshProcesses()
    }

    // MARK: - Processes

    private func scheduleRefresh() {
        guard !refreshScheduled else { return }
        refreshScheduled = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(40))
            guard let self else { return }
            self.refreshScheduled = false
            self.refreshProcesses()
        }
    }

    /// A process started or stopped playing. Starting is handled right here, without
    /// waiting for the debounced refresh, so as little of the sound as possible is lost.
    private func processRunningStateChanged(_ objectID: AudioObjectID) {
        // "Is running" arrives a moment before "is running output", and for some
        // processes it is the only one of the two that arrives at all.
        func isOn(_ selector: AudioObjectPropertySelector) -> Bool {
            ((try? objectID.value(AudioObjectPropertyAddress(selector), default: UInt32(0))) ?? 0) != 0
        }
        let playsOutput = isOn(kAudioProcessPropertyIsRunningOutput)
        if playsOutput || isOn(kAudioProcessPropertyIsRunning),
           let app = apps.first(where: { $0.processes.contains { $0.objectID == objectID } }),
           let tap = app.tap, tap.mode == .control, !tap.isRunning, needsIO(app, tap: tap, isPlaying: true) {
            app.pendingStop?.cancel()
            app.pendingStop = nil
            try? startIO(of: tap, for: app)
            if !playsOutput, tap.isRunning {
                // "Is running" is also true for a process that only records. If no
                // output follows, stop again soon instead of keeping IO warm.
                app.pendingStop = Task { @MainActor [weak app, weak tap] in
                    try? await Task.sleep(for: .seconds(2))
                    guard !Task.isCancelled, let app, let tap, app.tap === tap else { return }
                    app.pendingStop = nil
                    let playing = app.processes.contains {
                        ((try? $0.objectID.value(
                            AudioObjectPropertyAddress(kAudioProcessPropertyIsRunningOutput), default: UInt32(0)
                        )) ?? 0) != 0
                    }
                    if !playing {
                        tap.stop()
                    }
                }
            }
        }
        scheduleRefresh()
    }

    private func refreshProcesses() {
        let status = permissionOverride ?? CapturePermission.status
        if status != permission {
            permission = status
        }

        let processes = HALProcess.all().filter { $0.pid != Self.ownPID }

        // Watch every process for starting and stopping playback.
        let objectIDs = Set(processes.map(\.objectID))
        processListeners = processListeners.filter { objectIDs.contains($0.key) }
        knownProcesses = objectIDs
        for objectID in objectIDs {
            watchRunningState(of: objectID)
        }
        AppResolver.forget(notIn: processes)

        var groups: [String: (owner: AppResolver.Owner, processes: [HALProcess])] = [:]
        for process in processes {
            let owner = AppResolver.owner(of: process)
            guard owner.id != Bundle.main.bundleIdentifier else { continue }
            groups[owner.id, default: (owner, [])].processes.append(process)
        }

        var updated: [MixerApp] = []
        for app in apps {
            guard let group = groups.removeValue(forKey: app.id) else {
                // The app quit.
                dropTap(of: app)
                continue
            }
            let isPlaying = group.processes.contains(where: \.isRunningOutput)
            app.processes = group.processes
            if isPlaying != app.isPlaying {
                app.isPlaying = isPlaying
            }
            updated.append(app)
        }
        for (id, group) in groups {
            let isPlaying = group.processes.contains(where: \.isRunningOutput)
            let saved = settings[id]
            guard isPlaying || saved != nil else { continue }
            let app = MixerApp(owner: group.owner, volume: saved?.volume ?? 1, isMuted: saved?.isMuted ?? false)
            app.processes = group.processes
            app.isPlaying = isPlaying
            updated.append(app)
        }
        updated.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        if updated.map(\.id) != apps.map(\.id) {
            apps = updated
        }
        reconcileTaps()
    }

    private func watchRunningState(of objectID: AudioObjectID) {
        guard processListeners[objectID] == nil else { return }
        let listeners = [kAudioProcessPropertyIsRunningOutput, kAudioProcessPropertyIsRunning].compactMap {
            PropertyListener(objectID, AudioObjectPropertyAddress($0)) { [weak self] in
                self?.processRunningStateChanged(objectID)
            }
        }
        // Left empty, so that the next refresh tries again.
        processListeners[objectID] = listeners.isEmpty ? nil : listeners
    }

    /// A process registered with the audio system. If it belongs to an app with a
    /// custom volume, add it to that app's tap right away: a new process starts playing
    /// within a few hundredths of a second, sooner than the debounced refresh runs.
    private func attachNewProcesses() {
        guard !isDemo, apps.contains(where: \.isAdjusted) || !settings.isEmpty else { return }
        let ids = (try? AudioObjectID.system.array(
            AudioObjectPropertyAddress(kAudioHardwarePropertyProcessObjectList), of: AudioObjectID.self
        )) ?? []
        let alive = Set(ids)
        var needsRefresh = false
        for id in ids where !knownProcesses.contains(id) {
            guard let process = HALProcess(objectID: id), process.pid != Self.ownPID else { continue }
            let owner = AppResolver.owner(of: process)
            guard owner.id != Bundle.main.bundleIdentifier else { continue }
            guard let app = apps.first(where: { $0.id == owner.id }), app.isAdjusted else {
                if settings[owner.id] != nil {
                    // An app with a saved volume that has no row yet.
                    needsRefresh = true
                } else {
                    // This early an owner can be a guess, so let the refresh decide again.
                    AppResolver.forget(process)
                }
                continue
            }
            guard !app.processes.contains(where: { $0.objectID == id }) else { continue }
            knownProcesses.insert(id)
            watchRunningState(of: id)
            app.processes = app.processes.filter { alive.contains($0.objectID) } + [process]
            reconcileTap(for: app)
            // The process may already be playing: its listeners were only added just now.
            processRunningStateChanged(id)
        }
        if needsRefresh {
            refreshProcesses()
        }
    }

    /// Removes rows for apps that are silent and back at their default volume.
    private func pruneIdleApps() {
        guard !isPresented else { return }
        let kept = apps.filter { $0.isPlaying || $0.isAdjusted }
        if kept.count != apps.count {
            for app in apps where !kept.contains(where: { $0 === app }) {
                dropTap(of: app)
            }
            apps = kept
        }
    }

    // MARK: - Taps

    private func dropTap(of app: MixerApp) {
        app.pendingStop?.cancel()
        app.pendingStop = nil
        app.tapListeners = []
        app.tap?.invalidate()
        app.tap = nil
        if app.level != 0 {
            app.level = 0
        }
        app.limitHold = 0
        if app.isLimiting {
            app.isLimiting = false
        }
    }

    private func rebuildTaps() {
        for app in apps {
            reconcileTap(for: app, forceRebuild: true)
        }
        pruneIdleApps()
    }

    private func reconcileTaps() {
        for app in apps {
            reconcileTap(for: app)
        }
        pruneIdleApps()
    }

    /// Whether a tap has to run its audio callback right now.
    private func needsIO(_ app: MixerApp, tap: ProcessTap, isPlaying: Bool) -> Bool {
        guard isPlaying else { return false }
        // A silenced app needs no playback at all: the muted tap keeps it quiet by
        // itself. While the mixer is open IO keeps running so unmuting has no delay.
        if tap.mode == .control, app.gain <= 0, !isPresented { return false }
        return true
    }

    private func reconcileTap(for app: MixerApp, forceRebuild: Bool = false) {
        let mayMonitor = permission == .authorized || permission == .unknown
        let permitsControl = permission == .authorized || (permission == .unknown && captureProven)
        let objects = app.processes.map(\.objectID).sorted()

        let signature = "\(currentDevice?.uid ?? "")|\(objects)"
        if app.blockedSignature != nil, app.blockedSignature != signature {
            app.blockedSignature = nil
        }
        let mayControl = permitsControl && app.blockedSignature == nil

        var desired: ProcessTap.Mode?
        if let currentDevice, !objects.isEmpty {
            if app.isAdjusted, mayControl {
                desired = .control
            } else if isPresented, mayControl, app.tap?.mode == .control, app.tap?.outputDeviceUID == currentDevice.uid {
                // Stay in control while the mixer is open so that dragging a slider
                // through 100 % does not rebuild the tap mid-gesture.
                desired = .control
            } else if isPresented, mayMonitor, app.isPlaying {
                desired = .monitor
            }
        }

        defer {
            let wantsControl = app.isAdjusted && !objects.isEmpty
            let failed = wantsControl && (app.blockedSignature != nil || (mayControl && app.tap?.mode != .control))
            if failed != app.hasError {
                app.hasError = failed
            }
        }

        guard let desired, let device = currentDevice else {
            dropTap(of: app)
            return
        }

        var reused = false
        if !forceRebuild, let tap = app.tap, tap.mode == desired, tap.outputDeviceUID == device.uid {
            if tap.processObjects != objects {
                // A helper process came or went. Hand the live tap the new list; if the
                // system refuses, the tap is rebuilt below.
                // Only while it is playing: a stopped tap has no sound to interrupt, and
                // a fresh tap is the better-proven way to start.
                if tap.isRunning, (try? tap.updateProcesses(objects)) != nil {
                    verifyUpdate(of: tap, for: app)
                }
            }
            if tap.processObjects == objects {
                tap.state.targetGain = app.gain
                reused = true
            }
        }
        if !reused {
            // Build the replacement before tearing the old tap down. Both mute the app,
            // so a rebuild (a helper process came or went, the device changed) gives a
            // few milliseconds of silence instead of a burst at full volume.
            let old = app.tap
            let audibleGain = old?.mode == .control ? (old?.state.targetGain ?? 1) : 1
            do {
                let new = try ProcessTap(
                    processObjects: objects, outputDevice: device, mode: desired,
                    gain: app.gain, initialGain: desired == .control ? audibleGain : nil, name: app.name
                )
                if desired == .control, let old, old.mode == .control {
                    new.state.seedLimiter(old.state.limiterReduction)
                }
                dropTap(of: app)
                app.tap = new
                observeInterruptions(of: new, for: app)
            } catch {
                dropTap(of: app)
                if desired == .control {
                    app.blockedSignature = signature
                }
                return
            }
        }

        guard let tap = app.tap else { return }
        if needsIO(app, tap: tap, isPlaying: app.isPlaying) {
            app.pendingStop?.cancel()
            app.pendingStop = nil
            do {
                try startIO(of: tap, for: app)
            } catch {
                // Never leave an app muted by a tap that is not playing it back.
                dropTap(of: app)
                if tap.mode == .control {
                    app.blockedSignature = signature
                }
            }
        } else if tap.mode == .control, tap.isRunning, app.gain > 0 {
            // The app went quiet. Keep IO warm for a moment: sounds often come in
            // bursts, and a running tap does not lose the start of the next one.
            if app.pendingStop == nil {
                app.pendingStop = Task { @MainActor [weak app, weak tap] in
                    try? await Task.sleep(for: Self.idleStopDelay)
                    guard !Task.isCancelled, let app, let tap, app.tap === tap else { return }
                    app.pendingStop = nil
                    if !app.isPlaying {
                        tap.stop()
                    }
                }
            }
        } else {
            app.pendingStop?.cancel()
            app.pendingStop = nil
            tap.stop()
        }
    }

    private func startIO(of tap: ProcessTap, for app: MixerApp) throws {
        let wasRunning = tap.isRunning
        try tap.start()
        guard !wasRunning, tap.mode == .control else { return }
        // The audio callback outputs silence when the device's buffers are not laid out
        // as expected. For a muted tap that would silence the app, so check shortly
        // after starting and give the app back if the callback cannot play it.
        Task { @MainActor [weak self, weak app, weak tap] in
            try? await Task.sleep(for: .milliseconds(700))
            guard let self, let app, let tap, app.tap === tap else { return }
            self.giveUpControlIfUnplayable(app, tap: tap)
        }
    }

    /// After a live tap was given a new process list, makes sure it still plays. A tap
    /// that mutes an app without playing it must never be left in place.
    private func verifyUpdate(of tap: ProcessTap, for app: MixerApp) {
        guard tap.mode == .control else { return }
        let callbacksBefore = tap.state.callbackCount
        let wasRunning = tap.isRunning
        Task { @MainActor [weak self, weak app, weak tap] in
            try? await Task.sleep(for: .milliseconds(300))
            guard let self, let app, let tap, app.tap === tap else { return }
            if wasRunning, tap.isRunning, tap.state.callbackCount == callbacksBefore,
               callbacksBefore > tap.callbacksAtStart {
                // Audio IO was flowing and stalled right after the update: go back to
                // rebuilding taps for the rest of this run.
                ProcessTap.inPlaceUpdatesDisabled.store(true, ordering: .relaxed)
                self.dropTap(of: app)
                self.reconcileTap(for: app)
                return
            }
            try? await Task.sleep(for: .milliseconds(400))
            guard app.tap === tap else { return }
            self.giveUpControlIfUnplayable(app, tap: tap)
        }
    }

    private func giveUpControlIfUnplayable(_ app: MixerApp, tap: ProcessTap) {
        guard tap.mode == .control, tap.isRunning, tap.state.consecutiveLayoutMismatches > 20 else { return }
        let objects = app.processes.map(\.objectID).sorted()
        app.blockedSignature = "\(currentDevice?.uid ?? "")|\(objects)"
        dropTap(of: app)
        reconcileTap(for: app)
    }

    /// If the aggregate device dies or its IO stops on its own, the tap would keep the
    /// app muted without playing it. Throw the tap away and build a fresh one.
    private func observeInterruptions(of tap: ProcessTap, for app: MixerApp) {
        let aggregateID = tap.aggregateID
        let handler: @MainActor @Sendable () -> Void = { [weak self, weak app, weak tap] in
            guard let self, let app, let tap, app.tap === tap else { return }
            self.dropTap(of: app)
            self.reconcileTap(for: app)
        }
        app.tapListeners = [
            PropertyListener(aggregateID, AudioObjectPropertyAddress(kAudioDevicePropertyDeviceIsAlive)) {
                let alive = (try? aggregateID.value(
                    AudioObjectPropertyAddress(kAudioDevicePropertyDeviceIsAlive), default: UInt32(0)
                )) ?? 0
                if alive == 0 {
                    handler()
                }
            },
            PropertyListener(aggregateID, AudioObjectPropertyAddress(kAudioDevicePropertyIOStoppedAbnormally), handler: handler),
        ].compactMap { $0 }
    }

    // MARK: - Metering

    private func startMetering() {
        guard meterTimer == nil else { return }
        let timer = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateMeters() }
        }
        timer.tolerance = 0.005
        // Forget limiting that happened while nobody was looking.
        for app in apps {
            _ = app.tap?.state.takeLimited()
        }
        RunLoop.main.add(timer, forMode: .common)
        meterTimer = timer
    }

    private func stopMetering() {
        meterTimer?.invalidate()
        meterTimer = nil
        for app in apps {
            if app.level != 0 {
                app.level = 0
            }
            app.limitHold = 0
            if app.isLimiting {
                app.isLimiting = false
            }
        }
    }

    private func updateMeters() {
        var provedCapture = false
        for app in apps {
            var target: Float = 0
            if let tap = app.tap {
                giveUpControlIfUnplayable(app, tap: tap)
            }
            if let tap = app.tap, tap.isRunning {
                let peaks = tap.state.takePeaks()
                let peak = max(peaks.left, peaks.right)
                if peak > 0.00001 {
                    // Map -50 dB … 0 dB onto 0 … 1.
                    let decibels = 20 * log10(peak)
                    target = min(max((decibels + 50) / 50, 0), 1)
                    if !captureProven, tap.mode == .monitor {
                        captureProven = true
                        provedCapture = true
                    }
                }
            }
            if let tap = app.tap, tap.isRunning, tap.state.takeLimited() {
                app.limitHold = 12
            } else if app.limitHold > 0 {
                app.limitHold -= 1
            }
            if app.isLimiting != (app.limitHold > 0) {
                app.isLimiting = app.limitHold > 0
            }
            let level = target > app.level ? target : max(target, app.level - 0.06)
            if abs(level - app.level) > 0.001 {
                app.level = level
            }
        }
        if provedCapture, permission == .unknown {
            reconcileTaps()
        }
    }
}
