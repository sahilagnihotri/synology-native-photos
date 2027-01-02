import SwiftUI

/// Backs the Settings panel: holds the theme and the current RAM/disk byte
/// budgets as observable values the controls bind to, persists any change
/// through `CacheSettingsStore`, and applies it at once: the theme to the app,
/// a size to the running `OriginalImageCache`. Also
/// surfaces current disk usage and the "Clear cache" action.
///
/// The `cache` is optional so the panel still renders (persistence only) on the
/// rare launch where the local store failed to open and there is no live cache
/// to apply changes to.
@MainActor
@Observable
final class CacheSettingsModel {
    var ramLimitBytes: Int {
        didSet { store.ramLimitBytes = ramLimitBytes; applyRam() }
    }
    var theme: AppTheme {
        didSet { store.theme = theme; applyTheme(theme) }
    }
    var diskLimitBytes: Int {
        didSet { store.diskLimitBytes = diskLimitBytes; applyDisk() }
    }

    /// Bytes currently resident in the disk tier, refreshed from the live
    /// cache; 0 when there is no cache to read.
    private(set) var diskUsageBytes = 0
    private(set) var diskFileCount = 0

    private var store: CacheSettingsStore
    private let cache: OriginalImageCache?
    @ObservationIgnored private let applyTheme: @MainActor (AppTheme) -> Void

    init(
        store: CacheSettingsStore = CacheSettingsStore(), cache: OriginalImageCache?,
        applyTheme: @escaping @MainActor (AppTheme) -> Void = { $0.apply() }
    ) {
        self.applyTheme = applyTheme
        self.theme = store.theme
        self.store = store
        self.cache = cache
        self.ramLimitBytes = store.ramLimitBytes
        self.diskLimitBytes = store.diskLimitBytes
    }

    private func applyRam() {
        guard let cache else { return }
        let bytes = ramLimitBytes
        Task { await cache.setRamLimit(bytes) }
    }

    private func applyDisk() {
        guard let cache else { return }
        let bytes = diskLimitBytes
        Task {
            await cache.setDiskLimit(bytes)
            await refreshUsage()
        }
    }

    func refreshUsage() async {
        guard let cache else { return }
        diskUsageBytes = await cache.currentDiskUsage()
        diskFileCount = await cache.diskFileCount()
    }

    func clearCache() async {
        guard let cache else { return }
        await cache.clear(keepingWhatLoads: true)
        await refreshUsage()
    }
}

/// The Settings panel (Preferences window): the theme, two sliders, RAM in MB
/// and disk in GB, a live usage readout, a Clear Cache button, the licenses and
/// a note about the trusted device. Changes persist
/// immediately (see `CacheSettingsModel`), so there is no explicit Save.
struct CacheSettingsView: View {
    @State var model: CacheSettingsModel
    @State private var isClearing = false

    static let trustedDeviceNote = "After signing out your NAS still trusts this Mac: with your password alone, without a two-factor code, you can sign in again. To end that, remove this Mac from the trusted devices of your account in DSM, or sign in once without \"Remember me\"."

    private static let byteFormatter: ByteCountFormatter = {
        let f = ByteCountFormatter()
        f.countStyle = .file
        f.allowsNonnumericFormatting = false
        return f
    }()

    var body: some View {
        Form {
            Section("Account") {
                Text(Self.trustedDeviceNote)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .accessibilityIdentifier("settings.trusteddevice")
            }

            Section("Appearance") {
                Picker("Theme", selection: $model.theme) {
                    ForEach(AppTheme.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .accessibilityIdentifier("settings.theme")
            }

            Section("Memory Cache") {
                VStack(alignment: .leading) {
                    HStack {
                        Text("Decoded images in memory")
                        Spacer()
                        Text(Self.byteFormatter.string(fromByteCount: Int64(model.ramLimitBytes)))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                            .accessibilityIdentifier("settings.cache.ram.value")
                    }
                    Slider(
                        value: Binding(
                            get: { Double(model.ramLimitBytes) },
                            set: { model.ramLimitBytes = Int($0) }),
                        in: Double(CacheSizeDefaults.ramMinBytes)...Double(CacheSizeDefaults.ramMaxBytes),
                        step: Double(64 * CacheSizeDefaults.bytesPerMB))
                        .accessibilityIdentifier("settings.cache.ram.slider")
                }
            }

            Section("Disk Cache") {
                VStack(alignment: .leading) {
                    HStack {
                        Text("Downloaded originals on disk")
                        Spacer()
                        Text(Self.byteFormatter.string(fromByteCount: Int64(model.diskLimitBytes)))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                            .accessibilityIdentifier("settings.cache.disk.value")
                    }
                    Slider(
                        value: Binding(
                            get: { Double(model.diskLimitBytes) },
                            set: { model.diskLimitBytes = Int($0) }),
                        in: Double(CacheSizeDefaults.diskMinBytes)...Double(CacheSizeDefaults.diskMaxBytes),
                        step: Double(CacheSizeDefaults.bytesPerGB / 4))
                        .accessibilityIdentifier("settings.cache.disk.slider")
                }
                HStack {
                    Text("Currently using")
                    Spacer()
                    Text("\(Self.byteFormatter.string(fromByteCount: Int64(model.diskUsageBytes))) in \(model.diskFileCount) files")
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("settings.cache.disk.usage")
                }
                Button(role: .destructive) {
                    isClearing = true
                    Task {
                        await model.clearCache()
                        isClearing = false
                    }
                } label: {
                    if isClearing {
                        ProgressView().controlSize(.small)
                    } else {
                        Text("Clear Cache")
                    }
                }
                .disabled(isClearing)
                .accessibilityIdentifier("settings.cache.clear")
            }

            if let licenses = LicenseTexts.file() {
                Section("About") {
                    Button("Licenses of the libraries") { NSWorkspace.shared.open(licenses) }
                        .buttonStyle(.link)
                        .accessibilityIdentifier("settings.licenses")
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 460, height: 560)
        .task { await model.refreshUsage() }
    }
}
