import ServiceManagement
import SwiftUI

/// The window that opens from the menu bar.
struct MixerView: View {
    @Environment(MixerStore.self) private var store

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            OutputVolumeRow()
                .padding(.horizontal, 14)
                .padding(.bottom, 10)

            SectionDivider()
            SectionTitle("Apps")
            appList

            SectionDivider()
            SectionTitle("Output")
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(store.devices) { device in
                        DeviceRow(device: device, isSelected: device == store.currentDevice) {
                            store.select(device)
                        }
                    }
                }
                .padding(.horizontal, 6)
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(maxHeight: 221) // six and a half rows, so a longer list visibly scrolls
            .fixedSize(horizontal: false, vertical: true)
            .padding(.bottom, 4)

            SectionDivider()
            MenuRow("Sound Settings…") {
                if let url = URL(string: "x-apple.systempreferences:com.apple.Sound-Settings.extension") {
                    NSWorkspace.shared.open(url)
                }
            }
            .padding(.horizontal, 6)
            .padding(.bottom, 6)
        }
        .frame(width: 320)
    }

    private var header: some View {
        HStack {
            Text("Sound")
                .font(.system(size: 13, weight: .semibold))
            Spacer()
            OptionsMenu()
        }
        .padding(.horizontal, 14)
        .padding(.top, 12)
        .padding(.bottom, 8)
    }

    @ViewBuilder
    private var appList: some View {
        switch store.permission {
        case .notDetermined:
            PermissionNotice(
                message: "Faderbar needs your permission to change the volume of individual apps.",
                buttonTitle: "Allow Access…"
            ) {
                store.requestPermission()
            }
        case .denied:
            PermissionNotice(
                message: "Faderbar is not allowed to access app audio. Turn it on under System Audio Recording Only in System Settings.",
                buttonTitle: "Open System Settings…"
            ) {
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture") {
                    NSWorkspace.shared.open(url)
                }
            }
        case .authorized, .unknown:
            if store.apps.isEmpty {
                Text("No apps are playing audio")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 18)
            } else {
                ScrollView {
                    VStack(spacing: 10) {
                        ForEach(store.apps) { app in
                            AppRow(app: app)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.top, 2)
                    .padding(.bottom, 10)
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(maxHeight: 340)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

// MARK: - Rows

private struct OutputVolumeRow: View {
    @Environment(MixerStore.self) private var store

    var body: some View {
        let isSilent = store.outputMuted || (store.outputHasVolumeControl && store.outputVolume < 0.005)
        HStack(spacing: 8) {
            MuteButton(isMuted: isSilent, label: Text("Mute Output")) {
                store.toggleOutputMute()
            }
            .disabled(!store.outputCanMute)
            Slider(
                value: Binding(
                    get: { Double(store.outputMuted ? 0 : store.outputVolume) },
                    set: { store.setOutputVolume(Float($0)) }
                )
            )
            .accessibilityLabel("Output Volume")
            .disabled(!store.outputHasVolumeControl)
        }
        .help(store.outputHasVolumeControl ? "" : String(localized: "This device has no volume control."))
    }
}

/// Maps slider positions to volumes. Without boost the two are the same. With boost
/// the first two thirds of the track still cover 0 to 100 %, so turning an app down
/// stays as precise as before, and the last third covers 100 % to the ceiling.
enum VolumeScale {
    static let split = 2.0 / 3.0

    static func volume(at position: Double, ceiling: Double) -> Double {
        guard ceiling > 1 else { return position }
        return position <= split
            ? position / split
            : 1 + (position - split) / (1 - split) * (ceiling - 1)
    }

    static func position(of volume: Double, ceiling: Double) -> Double {
        guard ceiling > 1 else { return volume }
        return volume <= 1
            ? volume * split
            : split + (volume - 1) / (ceiling - 1) * (1 - split)
    }
}

private struct AppRow: View {
    @Environment(MixerStore.self) private var store
    let app: MixerApp
    @State private var isDragging = false
    @State private var isAtDetent = false

    /// The volume for a slider position. While dragging with boost on, the slider
    /// catches at 100 %, so the normal volume is easy to find again.
    private func volume(at position: Double) -> Float {
        let ceiling = Double(store.volumeCeiling)
        if ceiling > 1, isDragging, abs(position - VolumeScale.split) < 0.01 {
            if !isAtDetent {
                isAtDetent = true
                NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
            }
            return 1
        }
        if isAtDetent {
            isAtDetent = false
        }
        let volume = VolumeScale.volume(at: position, ceiling: ceiling)
        if ceiling > 1, !isDragging {
            // Arrow keys move in steps that would jump over 100 %; stop there instead.
            let old = Double(app.isMuted ? 0 : app.volume)
            let moved = abs(position - VolumeScale.position(of: old, ceiling: ceiling))
            if moved < 0.12, (old < 1 && volume > 1) || (old > 1 && volume < 1) {
                return 1
            }
        }
        return Float(volume)
    }

    /// One VoiceOver step, in volume rather than track position, stopping at 100 %.
    private func step(_ direction: AccessibilityAdjustmentDirection) {
        let old = app.isMuted ? 0 : app.volume
        var new = old + (direction == .increment ? 0.1 : -0.1)
        if (old < 1 && new > 1) || (old > 1 && new < 1) {
            new = 1
        }
        store.beginVolumeEdit(for: app)
        store.setVolume(new, for: app)
    }

    private var isSilent: Bool { app.isMuted || app.volume < 0.005 }

    /// "50%" in English, "50 %" in German, and so on.
    private var percentage: String {
        Double(app.volume).formatted(.percent.precision(.fractionLength(0)))
    }

    var body: some View {
        HStack(spacing: 10) {
            Image(nsImage: app.icon)
                .resizable()
                .interpolation(.high)
                .frame(width: 30, height: 30)
                .opacity(app.isPlaying ? 1 : 0.55)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(verbatim: app.name)
                        .font(.system(size: 13))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .help(app.name)
                    Spacer(minLength: 8)
                    if app.hasError {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 10))
                            .foregroundStyle(.yellow)
                            .help("Faderbar could not change the volume of this app.")
                            .accessibilityLabel("Faderbar could not change the volume of this app.")
                    }
                    Text(verbatim: app.isMuted ? "–" : percentage)
                        .font(.system(size: 11))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                // The slider speaks the name and value, so the texts above stay silent.
                .accessibilityHidden(!app.hasError)

                HStack(spacing: 8) {
                    Slider(
                        value: Binding(
                            get: {
                                VolumeScale.position(
                                    of: Double(app.isMuted ? 0 : app.volume), ceiling: Double(store.volumeCeiling)
                                )
                            },
                            set: { store.setVolume(volume(at: $0), for: app) }
                        ),
                        onEditingChanged: { isEditing in
                            isDragging = isEditing
                            if !isEditing {
                                isAtDetent = false
                            }
                            if isEditing {
                                store.beginVolumeEdit(for: app)
                            }
                        }
                    )
                    .controlSize(.small)
                    .accessibilityLabel(Text(verbatim: app.name))
                    .accessibilityValue(app.isMuted ? Text("Muted") : Text(verbatim: percentage))
                    .accessibilityAdjustableAction { step($0) }
                    .accessibilityAction(named: Text("Reset Volume")) {
                        store.reset(app)
                    }

                    MuteButton(isMuted: isSilent, label: Text("Mute \(app.name)")) {
                        store.toggleMute(for: app)
                    }
                }
                LevelMeter(app: app)
                    .padding(.trailing, 28)
            }
        }
        .contextMenu {
            Button("Reset Volume") {
                store.reset(app)
            }
            .disabled(!app.isAdjusted)
        }
    }
}

/// A thin bar that shows how loud an app currently is.
/// It reads `level` on its own so that meter updates never redraw the whole row.
private struct LevelMeter: View {
    let app: MixerApp

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(.quaternary)
                Capsule()
                    .fill(app.isLimiting ? AnyShapeStyle(.orange) : AnyShapeStyle(.tint))
                    .frame(width: max(0, geometry.size.width * CGFloat(app.level)))
                    .opacity(app.level > 0 ? 0.9 : 0)
                if app.isLimiting {
                    // A mark at the end of the track, visible with any accent colour.
                    HStack {
                        Spacer(minLength: 0)
                        Capsule().fill(.primary).frame(width: 3)
                    }
                }
            }
        }
        .frame(height: 2.5)
        .accessibilityHidden(true)
    }
}

private struct MuteButton: View {
    let isMuted: Bool
    let label: Text
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                .font(.system(size: 12))
                .foregroundStyle(isMuted ? .secondary : .primary)
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 20, height: 18)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityValue(isMuted ? Text("On") : Text("Off"))
    }
}

/// The look of a row in a system menu bar window: a rounded highlight on hover that
/// darkens while the mouse button is down.
private struct RowButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        RowBackground(isPressed: configuration.isPressed) { configuration.label }
    }

    private struct RowBackground<Label: View>: View {
        let isPressed: Bool
        @ViewBuilder let label: Label
        @State private var isHovered = false
        @Environment(\.colorSchemeContrast) private var contrast

        var body: some View {
            label
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(fill)
                )
                .contentShape(Rectangle())
                .onHover { isHovered = $0 }
        }

        private var fill: AnyShapeStyle {
            if isPressed {
                return AnyShapeStyle(contrast == .increased ? .secondary : .tertiary)
            }
            if isHovered {
                return AnyShapeStyle(contrast == .increased ? .tertiary : .quaternary)
            }
            return AnyShapeStyle(.clear)
        }
    }
}

private struct DeviceRow: View {
    let device: OutputDevice
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                ZStack {
                    Circle()
                        .fill(isSelected ? AnyShapeStyle(.tint) : AnyShapeStyle(.quaternary))
                    Image(systemName: device.symbolName)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(isSelected ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
                }
                .frame(width: 26, height: 26)
                Text(verbatim: device.name)
                    .font(.system(size: 13))
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
        }
        .buttonStyle(RowButtonStyle())
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

private struct MenuRow: View {
    let title: LocalizedStringKey
    let action: () -> Void

    init(_ title: LocalizedStringKey, action: @escaping () -> Void) {
        self.title = title
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 13))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
        }
        .buttonStyle(RowButtonStyle())
    }
}

private struct PermissionNotice: View {
    let message: LocalizedStringKey
    let buttonTitle: LocalizedStringKey
    let action: () -> Void

    var body: some View {
        VStack(spacing: 10) {
            Text(message)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Button(buttonTitle, action: action)
                .controlSize(.small)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }
}

// MARK: - Chrome

private struct SectionTitle: View {
    let title: LocalizedStringKey

    init(_ title: LocalizedStringKey) {
        self.title = title
    }

    var body: some View {
        Text(title)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 14)
            .padding(.top, 8)
            .padding(.bottom, 6)
            .accessibilityAddTraits(.isHeader)
    }
}

private struct SectionDivider: View {
    var body: some View {
        Divider().padding(.horizontal, 14)
    }
}

private struct OptionsMenu: View {
    @Environment(MixerStore.self) private var store
    /// Bumped after changing the login item, to read its status again.
    @State private var revision = 0

    var body: some View {
        // Read the status every time the window opens: the user can change it in
        // System Settings while Faderbar is running.
        let _ = (store.isPresented, revision)
        let status = SMAppService.mainApp.status

        Menu {
            Button("Reset All Volumes") { store.resetAll() }
                .disabled(!store.canResetAll)
            Toggle("Allow Volume Above 100%", isOn: Binding(
                get: { store.allowsBoost },
                set: { store.allowsBoost = $0 }
            ))
            Divider()
            Toggle("Open at Login", isOn: Binding(
                get: { status == .enabled || status == .requiresApproval },
                set: { enabled in
                    do {
                        if enabled {
                            try SMAppService.mainApp.register()
                        } else {
                            try SMAppService.mainApp.unregister()
                        }
                    } catch {
                        NSSound.beep()
                    }
                    revision += 1
                }
            ))
            if status == .requiresApproval {
                Button("Allow in Login Items…") {
                    SMAppService.openSystemSettingsLoginItems()
                }
            }
            Button("About Faderbar") {
                NSApp.activate()
                NSApp.orderFrontStandardAboutPanel(nil)
            }
            Divider()
            Button("Quit Faderbar") { NSApp.terminate(nil) }
                .keyboardShortcut("q")
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Options")
        .accessibilityLabel("Options")
    }
}
