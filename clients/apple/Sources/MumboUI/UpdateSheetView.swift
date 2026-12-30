import MumboCore
import SwiftUI

// MARK: - Environment Key for Optional Update Service Injection

private struct MumboUpdateServiceKey: EnvironmentKey {
    static let defaultValue: AppUpdateService? = nil
}

public extension Notification.Name {
    /// Opens the Software Update sheet without forcing a redundant network check.
    static let mumboPresentUpdateSheet = Notification.Name("com.mumbo.apple.presentUpdateSheet")
}

public extension EnvironmentValues {
    var mumboUpdateService: AppUpdateService? {
        get { self[MumboUpdateServiceKey.self] }
        set { self[MumboUpdateServiceKey.self] = newValue }
    }
}

// MARK: - Shared Formatting & Localization Helpers

public enum UpdateUIFormatting {
    public static func l10n(_ key: String) -> String {
        NSLocalizedString(
            key,
            tableName: nil,
            bundle: MumboAssets.localizationBundle,
            value: key,
            comment: ""
        )
    }

    public static func relativeLastCheckedLabel(_ date: Date?, now: Date = Date()) -> String {
        guard let date else {
            return l10n("Never checked")
        }
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .short
        return formatter.localizedString(for: date, relativeTo: now)
    }

    public static func channelBadgeTitle(for channel: UpdateChannel) -> String {
        switch channel {
        case .stable: return l10n("Stable")
        case .preview: return l10n("Preview")
        }
    }

    public static func shortSHA256(_ digest: String?) -> String? {
        guard let digest, digest.count >= 12 else { return nil }
        return "\(digest.prefix(12))…"
    }

    public static func statusSummary(for state: UpdateInstallState, lastCheckedAt: Date?) -> String {
        switch state {
        case .idle:
            if let lastCheckedAt {
                return "\(l10n("Last checked")): \(relativeLastCheckedLabel(lastCheckedAt))"
            }
            return l10n("Automatic checks enabled or ready to check manually.")
        case .checking:
            return l10n("Checking for updates…")
        case let .upToDate(currentVersion, _):
            return "\(l10n("Up to date")) (\(currentVersion))"
        case let .updateAvailable(manifest, _, _, isMandatory):
            return isMandatory
                ? "\(l10n("Required update available")): \(manifest.version)"
                : "\(l10n("Update available")): \(manifest.version)"
        case let .downloading(_, _, progress, _, _):
            let pct = Int((progress * 100.0).rounded())
            return "\(l10n("Downloading update…")) \(pct)%"
        case .verifying:
            return l10n("Verifying SHA-256 checksum…")
        case let .readyToInstall(manifest, _, _, deferred):
            return deferred
                ? "\(l10n("Update ready (paused for active call)")): \(manifest.version)"
                : "\(l10n("Update ready to install")): \(manifest.version)"
        case let .installing(_, version):
            return "\(l10n("Installing update")): \(version)"
        case let .failed(message, _):
            return message
        }
    }
}

// MARK: - Channel Badge

struct UpdateChannelBadge: View {
    let channel: UpdateChannel

    var body: some View {
        let tint: Color = channel == .preview ? .orange : .blue
        Text(UpdateUIFormatting.channelBadgeTitle(for: channel))
            .font(.caption2.weight(.semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(tint.opacity(0.14), in: Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(tint.opacity(0.28), lineWidth: 1)
            )
            .accessibilityLabel("\(UpdateUIFormatting.l10n("Update Channel")): \(UpdateUIFormatting.channelBadgeTitle(for: channel))")
    }
}

// MARK: - Update Sheet View (Apple-First Benchmark)

/// Tier-2 overlay glass sheet presenting update availability, release notes,
/// SHA-256 verified macOS download/install progress, active-call deferral warning,
/// and iOS/iPadOS external release links.
public struct UpdateSheetView: View {
    @ObservedObject var updateService: AppUpdateService
    private let isVoiceActive: Bool
    private let onDismiss: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.openURL) private var openURL
    @State private var confirmInterruptingCall = false

    public init(
        updateService: AppUpdateService,
        isVoiceActive: Bool = false,
        onDismiss: @escaping () -> Void = {}
    ) {
        self.updateService = updateService
        self.isVoiceActive = isVoiceActive
        self.onDismiss = onDismiss
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            headerRow
            Divider()
            stateContent
            Spacer(minLength: 0)
            Divider()
            footerActions
        }
        .padding(20)
        #if os(macOS)
        .frame(minWidth: 460, idealWidth: 480, minHeight: 300, maxHeight: 560)
        #else
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        #endif
        .modifier(UpdateSheetSurfaceModifier())
        .confirmationDialog(
            l10n("Restart During Active Call?"),
            isPresented: $confirmInterruptingCall,
            titleVisibility: .visible
        ) {
            Button(l10n("Restart & Interrupt Call"), role: .destructive) {
                try? updateService.applyPreparedUpdate(
                    isVoiceActive: isVoiceActive,
                    userConfirmedInterruptingCall: true
                )
            }
            Button(l10n("Install After Call"), role: .cancel) {}
        } message: {
            Text(l10n("Installing this update will close Mumbo and disconnect your current voice call."))
        }
    }

    // MARK: - Header

    private var headerRow: some View {
        HStack(alignment: .center, spacing: 14) {
            MumboLogoView(size: 52)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(l10n("Software Update"))
                        .font(.title3.weight(.semibold))
                    UpdateChannelBadge(channel: activeChannelForHeader)
                }

                Text(headerSubtitle)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 0)
        }
    }

    private var activeChannelForHeader: UpdateChannel {
        switch updateService.state {
        case let .updateAvailable(manifest, _, _, _),
             let .downloading(manifest, _, _, _, _),
             let .verifying(manifest, _),
             let .readyToInstall(manifest, _, _, _),
             let .installing(manifest, _):
            return manifest.channel
        default:
            return updateService.activeChannel
        }
    }

    private var headerSubtitle: String {
        switch updateService.state {
        case let .updateAvailable(manifest, _, currentVersion, _):
            return "\(currentVersion) → \(manifest.version)"
        case let .downloading(manifest, _, _, _, _),
             let .verifying(manifest, _),
             let .readyToInstall(manifest, _, _, _),
             let .installing(manifest, _):
            return "\(updateService.currentVersion) → \(manifest.version)"
        default:
            return "\(l10n("Current version")): \(updateService.currentVersion)"
        }
    }

    // MARK: - State Content

    @ViewBuilder
    private var stateContent: some View {
        switch updateService.state {
        case .idle:
            statusHero(
                systemImage: "arrow.triangle.2.circlepath.circle",
                tint: .secondary,
                title: l10n("Ready to check for updates"),
                subtitle: UpdateUIFormatting.relativeLastCheckedLabel(updateService.lastCheckedAt)
            )

        case .checking:
            HStack(spacing: 12) {
                ProgressView()
                    .controlSize(.regular)
                VStack(alignment: .leading, spacing: 3) {
                    Text(l10n("Checking for updates…"))
                        .font(.headline)
                    Text(l10n("Contacting release feed over HTTPS."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 20)

        case let .upToDate(currentVersion, checkedAt):
            statusHero(
                systemImage: "checkmark.seal.fill",
                tint: .green,
                title: l10n("Mumbo is up to date"),
                subtitle: "\(currentVersion) • \(l10n("Checked")) \(UpdateUIFormatting.relativeLastCheckedLabel(checkedAt))"
            )

        case let .updateAvailable(manifest, artifact, currentVersion, isMandatory):
            updateAvailableContent(
                manifest: manifest,
                artifact: artifact,
                currentVersion: currentVersion,
                isMandatory: isMandatory
            )

        case let .downloading(manifest, artifact, progress, received, total):
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 10) {
                    Image(systemName: "arrow.down.circle.fill")
                        .font(.title2)
                        .foregroundStyle(Color.mumboSelfAccent(for: colorScheme))
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(l10n("Downloading Mumbo")) \(manifest.version)…")
                            .font(.headline)
                        Text(artifact.filename ?? "")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }

                ProgressView(value: progress)
                    .progressViewStyle(.linear)

                HStack {
                    Text("\(AppUpdateService.formattedByteCount(received)) / \(AppUpdateService.formattedByteCount(total))")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("\(Int((progress * 100).rounded()))%")
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .foregroundStyle(.primary)
                }

                if isVoiceActive {
                    activeCallNoticeBanner(
                        text: l10n("Voice call in progress — download continues in background and will not restart automatically.")
                    )
                }
            }
            .padding(.vertical, 4)

        case let .verifying(manifest, artifact):
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 12) {
                    ProgressView()
                        .controlSize(.regular)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("\(l10n("Verifying Mumbo")) \(manifest.version)…")
                            .font(.headline)
                        Text(l10n("Verifying SHA-256 digest and app bundle signature."))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                if let prefix = UpdateUIFormatting.shortSHA256(artifact.sha256) {
                    LabeledContent("SHA-256", value: prefix)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 16)

        case let .readyToInstall(manifest, artifact, _, deferredForActiveCall):
            VStack(alignment: .leading, spacing: 12) {
                statusHero(
                    systemImage: "checkmark.shield.fill",
                    tint: .green,
                    title: "\(l10n("Mumbo")) \(manifest.version) \(l10n("is ready to install"))",
                    subtitle: artifact.sha256.flatMap(UpdateUIFormatting.shortSHA256)
                        .map { "\(l10n("SHA-256 verified")): \($0)" }
                        ?? l10n("Package integrity verified.")
                )

                if isVoiceActive || deferredForActiveCall {
                    activeCallNoticeBanner(
                        text: l10n("Voice call in progress — update will not restart automatically.")
                    )
                }
            }

        case let .installing(_, version):
            HStack(spacing: 12) {
                ProgressView()
                    .controlSize(.regular)
                VStack(alignment: .leading, spacing: 3) {
                    Text("\(l10n("Installing Mumbo")) \(version)…")
                        .font(.headline)
                    Text(l10n("Mumbo will relaunch automatically once replacement completes."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 20)

        case let .failed(message, _):
            statusHero(
                systemImage: "exclamationmark.triangle.fill",
                tint: .red,
                title: l10n("Update failed"),
                subtitle: message
            )
        }
    }

    private func updateAvailableContent(
        manifest: UpdateManifest,
        artifact: UpdateArtifact,
        currentVersion: String,
        isMandatory: Bool
    ) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 8) {
                Text("\(l10n("A new version of Mumbo is available"))!")
                    .font(.headline)
                if isMandatory {
                    Text(l10n("Required"))
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.red)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Color.red.opacity(0.14), in: Capsule())
                }
            }

            HStack(spacing: 8) {
                Label("\(currentVersion) → \(manifest.version)", systemImage: "arrow.up.circle.fill")
                    .font(.subheadline.weight(.semibold).monospacedDigit())
                    .foregroundStyle(Color.mumboSelfAccent(for: colorScheme))
                Spacer()
                if artifact.installMode == .externalReleaseLink {
                    Label(
                        artifact.format == .appStoreLink ? l10n("App Store") : l10n("External Release"),
                        systemImage: "arrow.up.right.square"
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                } else if let size = artifact.sizeBytes {
                    Text(AppUpdateService.formattedByteCount(size))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }

            if isMandatory {
                mandatoryHotfixBanner(minSupportedVersion: manifest.minSupportedVersion)
            }

            if isVoiceActive {
                activeCallNoticeBanner(
                    text: isMandatory
                        ? l10n("Voice call in progress — you can download now. Your call will not be interrupted without your confirmation.")
                        : l10n("Voice call in progress — you can download now and restart after your call.")
                )
            }

            // Bounded scrollable release notes surface (flat tinted surface — zero per-item shaders).
            VStack(alignment: .leading, spacing: 6) {
                Text(l10n("Release Notes"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)

                ScrollView {
                    Text(releaseNotesBody(for: manifest))
                        .font(.callout)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                        .padding(10)
                }
                .mumboScrollEdgeEffect(edges: [.top, .bottom], style: .soft)
                .frame(minHeight: 88, maxHeight: 200)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color.primary.opacity(colorScheme == .dark ? 0.06 : 0.035))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
                )
            }

            HStack(spacing: 10) {
                if let shaPrefix = UpdateUIFormatting.shortSHA256(artifact.sha256) {
                    Label("SHA-256: \(shaPrefix)", systemImage: "lock.shield")
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if let notesURLStr = manifest.releaseNotesURL,
                   AppUpdateManifestValidator.isValidHTTPSURL(notesURLStr),
                   let notesURL = URL(string: notesURLStr) {
                    Button(l10n("View on Web")) {
                        openURL(notesURL)
                    }
                    .font(.caption)
                    #if os(macOS)
                    .buttonStyle(.link)
                    #else
                    .buttonStyle(.borderless)
                    #endif
                }
            }
        }
    }

    private func releaseNotesBody(for manifest: UpdateManifest) -> String {
        if let md = manifest.releaseNotesMarkdown?.trimmingCharacters(in: .whitespacesAndNewlines),
           !md.isEmpty {
            return md
        }
        return "\(l10n("Version")) \(manifest.version) (\(manifest.tag))"
    }

    private func statusHero(
        systemImage: String,
        tint: Color,
        title: String,
        subtitle: String
    ) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: systemImage)
                .font(.system(size: 32, weight: .semibold))
                .foregroundStyle(tint)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.headline)
                Text(subtitle)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 12)
    }

    private func mandatoryHotfixBanner(minSupportedVersion: String?) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.shield.fill")
                .font(.body.weight(.semibold))
                .foregroundStyle(.red)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(l10n("Required Security or Compatibility Update"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)

                if let minSupportedVersion, !minSupportedVersion.isEmpty {
                    Text("\(l10n("Your installed version is below the minimum supported version")) (\(minSupportedVersion)). \(l10n("Please update as soon as possible."))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text(l10n("This update is required and cannot be skipped."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Spacer(minLength: 0)
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.red.opacity(colorScheme == .dark ? 0.18 : 0.10))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.red.opacity(0.36), lineWidth: 1)
        )
        .accessibilityElement(children: .combine)
    }

    private func activeCallNoticeBanner(text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "waveform.circle.fill")
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
            Text(text)
                .font(.caption)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.orange.opacity(colorScheme == .dark ? 0.16 : 0.12))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.orange.opacity(0.32), lineWidth: 1)
        )
        .accessibilityElement(children: .combine)
    }

    // MARK: - Footer Actions

    @ViewBuilder
    private var footerActions: some View {
        switch updateService.state {
        case .idle, .upToDate:
            HStack {
                Button(l10n("Check Again")) {
                    Task { await updateService.checkForUpdates(manual: true, isVoiceActive: isVoiceActive) }
                }
                .buttonStyle(.bordered)
                Spacer()
                Button(l10n("Done")) {
                    onDismiss()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
            }

        case .checking, .verifying, .installing:
            HStack {
                Spacer()
                Button(l10n("Hide")) {
                    onDismiss()
                }
                .buttonStyle(.bordered)
            }

        case let .updateAvailable(manifest, artifact, _, isMandatory):
            HStack(spacing: 10) {
                if !isMandatory {
                    Button(l10n("Skip This Version")) {
                        updateService.skipCurrentUpdate()
                        onDismiss()
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                }

                Spacer()

                Button(isMandatory && isVoiceActive ? l10n("Remind After Call") : l10n("Later")) {
                    onDismiss()
                }
                .buttonStyle(.bordered)

                if artifact.installMode == .externalReleaseLink {
                    Button(
                        artifact.format == .appStoreLink
                            ? l10n("Open in App Store")
                            : l10n("Open Release Page")
                    ) {
                        if !updateService.openReleaseLink(for: artifact),
                           AppUpdateManifestValidator.isValidHTTPSURL(artifact.url),
                           let url = URL(string: artifact.url) {
                            openURL(url)
                        }
                    }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                } else {
                    Button(isVoiceActive ? l10n("Download Update") : l10n("Update & Restart")) {
                        updateService.startDownload(
                            manifest: manifest,
                            artifact: artifact,
                            isVoiceActive: isVoiceActive
                        )
                    }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                }
            }

        case .downloading:
            HStack {
                Button(l10n("Cancel")) {
                    updateService.cancelDownload()
                }
                .buttonStyle(.bordered)
                Spacer()
                Button(l10n("Continue in Background")) {
                    onDismiss()
                }
                .buttonStyle(.borderedProminent)
            }

        case let .readyToInstall(_, _, _, deferredForActiveCall):
            if isVoiceActive || deferredForActiveCall {
                HStack(spacing: 10) {
                    Button(l10n("Restart & Interrupt Call"), role: .destructive) {
                        confirmInterruptingCall = true
                    }
                    .buttonStyle(.bordered)
                    Spacer()
                    Button(l10n("Install After Call")) {
                        onDismiss()
                    }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                }
            } else {
                HStack {
                    Button(l10n("Later")) {
                        onDismiss()
                    }
                    .buttonStyle(.bordered)
                    Spacer()
                    Button(l10n("Install & Restart")) {
                        try? updateService.applyPreparedUpdate(
                            isVoiceActive: false,
                            userConfirmedInterruptingCall: false
                        )
                    }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                }
            }

        case let .failed(_, canRetry):
            HStack {
                Button(l10n("Close")) {
                    onDismiss()
                }
                .buttonStyle(.bordered)
                Spacer()
                if canRetry {
                    Button(l10n("Retry")) {
                        Task { await updateService.checkForUpdates(manual: true, isVoiceActive: isVoiceActive) }
                    }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                }
            }
        }
    }

    private func l10n(_ key: String) -> String {
        UpdateUIFormatting.l10n(key)
    }
}

/// Persistent static warning banner displayed in the main workspace when a
/// mandatory update (`min_supported_version`) is active and the sheet is dismissed.
/// Uses flat tinted chrome (zero per-item scrolling shaders).
public struct MandatoryUpdateBannerView: View {
    public let notice: MumboMandatoryUpdateNotice
    public let isVoiceActive: Bool
    public let onViewUpdate: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    public init(
        notice: MumboMandatoryUpdateNotice,
        isVoiceActive: Bool,
        onViewUpdate: @escaping () -> Void
    ) {
        self.notice = notice
        self.isVoiceActive = isVoiceActive
        self.onViewUpdate = onViewUpdate
    }

    public var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: "exclamationmark.shield.fill")
                .font(.body.weight(.semibold))
                .foregroundStyle(.red)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text("\(UpdateUIFormatting.l10n("Required update available")): \(notice.version)")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)

                Text(subtitleText)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }

            Spacer(minLength: 8)

            Button(UpdateUIFormatting.l10n("View Update…"), action: onViewUpdate)
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .tint(.red)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.red.opacity(colorScheme == .dark ? 0.18 : 0.10))
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Color.red.opacity(0.32))
                .frame(height: 1)
        }
        .accessibilityElement(children: .contain)
    }

    private var subtitleText: String {
        let base: String
        if let minSupported = notice.minSupportedVersion, !minSupported.isEmpty {
            base = "\(UpdateUIFormatting.l10n("Minimum supported version")): \(minSupported)."
        } else {
            base = UpdateUIFormatting.l10n("This update is required and cannot be skipped.")
        }
        if isVoiceActive {
            return "\(base) \(UpdateUIFormatting.l10n("Active call will not be interrupted without confirmation."))"
        }
        return base
    }
}

/// Applies Tier-2 overlay glass background for standalone previews/windows while staying
/// crisp inside native SwiftUI sheets.
private struct UpdateSheetSurfaceModifier: ViewModifier {
    func body(content: Content) -> some View {
        #if os(macOS)
        content
            .background(.regularMaterial)
        #else
        content
            .background(Color.secondarySystemBackground)
        #endif
    }
}

// MARK: - About Tab Updates Settings Section

/// Reusable Updates section embedded inside `PreferencesView.aboutTab`.
struct AboutUpdatesSettingsSection: View {
    @ObservedObject var store: MumboSessionStore
    @ObservedObject var preferences: MumboPreferencesStore
    @ObservedObject var updateService: AppUpdateService

    @State private var manifestURLDraft: String = ""
    @State private var manifestURLValidationError: String?
    @State private var showingUpdateSheet = false

    var body: some View {
        Section(UpdateUIFormatting.l10n("Updates")) {
            LabeledContent(UpdateUIFormatting.l10n("Status")) {
                Text(UpdateUIFormatting.statusSummary(for: updateService.state, lastCheckedAt: updateService.lastCheckedAt))
                    .font(.caption)
                    .foregroundStyle(statusForegroundColor)
                    .multilineTextAlignment(.trailing)
            }

            HStack(spacing: 10) {
                Button {
                    Task {
                        _ = await updateService.checkForUpdates(
                            manual: true,
                            isVoiceActive: store.isVoiceActive
                        )
                        showingUpdateSheet = true
                    }
                } label: {
                    if case .checking = updateService.state {
                        HStack(spacing: 6) {
                            ProgressView()
                                .controlSize(.small)
                            Text(UpdateUIFormatting.l10n("Checking…"))
                        }
                    } else {
                        Text(UpdateUIFormatting.l10n("Check for Updates…"))
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(updateService.state.isBusy)

                if updateService.hasActionableUpdate {
                    Button(UpdateUIFormatting.l10n("View Update…")) {
                        showingUpdateSheet = true
                    }
                    .buttonStyle(.bordered)
                }

                Spacer(minLength: 0)
            }

            Toggle(
                UpdateUIFormatting.l10n("Automatically check for updates"),
                isOn: $preferences.autoCheckForUpdatesEnabled
            )

            Picker(UpdateUIFormatting.l10n("Update Channel"), selection: $preferences.updateChannel) {
                ForEach(UpdateChannel.allCases) { channel in
                    Text(UpdateUIFormatting.channelBadgeTitle(for: channel)).tag(channel)
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                Text(UpdateUIFormatting.l10n("Custom Manifest or Mirror URL (Optional HTTPS)"))
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)

                HStack(spacing: 8) {
                    TextField(
                        "https://mirror.example.invalid/mumbo/update-manifest.json",
                        text: $manifestURLDraft
                    )
                    .textFieldStyle(.roundedBorder)
                    .font(.caption)
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled(true)
                    .keyboardType(.URL)
                    #endif
                    .accessibilityLabel(UpdateUIFormatting.l10n("Custom HTTPS Update Manifest URL"))

                    Button(UpdateUIFormatting.l10n("Apply")) {
                        applyManifestURLDraft()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    if !preferences.customUpdateManifestURL.isEmpty || !manifestURLDraft.isEmpty {
                        Button(UpdateUIFormatting.l10n("Reset")) {
                            manifestURLDraft = ""
                            manifestURLValidationError = nil
                            preferences.customUpdateManifestURL = ""
                        }
                        .buttonStyle(.borderless)
                        .font(.caption)
                    }
                }

                if let manifestURLValidationError {
                    Text(manifestURLValidationError)
                        .font(.caption2)
                        .foregroundStyle(.red)
                }
            }

            if let skipped = updateService.skippedVersion {
                HStack {
                    Text("\(UpdateUIFormatting.l10n("Skipped version")): \(skipped)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button(UpdateUIFormatting.l10n("Clear")) {
                        updateService.clearSkippedVersion()
                    }
                    .font(.caption)
                    .buttonStyle(.borderless)
                }
            }
        }
        .onAppear {
            manifestURLDraft = preferences.customUpdateManifestURL
        }
        .sheet(isPresented: $showingUpdateSheet) {
            UpdateSheetView(
                updateService: updateService,
                isVoiceActive: store.isVoiceActive,
                onDismiss: { showingUpdateSheet = false }
            )
        }
    }

    private var statusForegroundColor: Color {
        switch updateService.state {
        case .failed: return .red
        case .updateAvailable, .readyToInstall: return .accentColor
        case .upToDate: return .green
        default: return .secondary
        }
    }

    private func applyManifestURLDraft() {
        let trimmed = manifestURLDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            preferences.customUpdateManifestURL = ""
            manifestURLValidationError = nil
            return
        }
        if AppUpdateManifestValidator.isValidHTTPSURL(trimmed) {
            preferences.customUpdateManifestURL = trimmed
            manifestURLValidationError = nil
        } else {
            manifestURLValidationError = UpdateUIFormatting.l10n(
                "Manifest URL must start with https:// and contain no embedded credentials or whitespace."
            )
        }
    }
}

/// Wrapper owning a default `AppUpdateService` when `PreferencesView` is rendered
/// without an explicitly injected or environment-provided service.
struct FallbackAboutUpdatesSection: View {
    @ObservedObject var store: MumboSessionStore
    @ObservedObject var preferences: MumboPreferencesStore
    @StateObject private var updateService: AppUpdateService

    init(
        store: MumboSessionStore,
        preferences: MumboPreferencesStore,
        currentVersion: String
    ) {
        self.store = store
        self.preferences = preferences
        self._updateService = StateObject(
            wrappedValue: AppUpdateService(
                preferences: preferences,
                currentVersion: currentVersion
            )
        )
    }

    var body: some View {
        AboutUpdatesSettingsSection(
            store: store,
            preferences: preferences,
            updateService: updateService
        )
    }
}
