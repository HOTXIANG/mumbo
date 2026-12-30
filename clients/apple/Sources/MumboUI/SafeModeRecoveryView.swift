import MumboCore
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Pure-Foundation JSON Diagnostic Bundle Document & Builder

/// Pure-`Foundation` JSON document used by SwiftUI `.fileExporter` for 1-click
/// redacted diagnostic bundle export without invoking external subprocesses.
public struct MumboDiagnosticsBundleExportDocument: FileDocument, Sendable {
    public static var readableContentTypes: [UTType] { [.json] }
    public static let defaultFilename = "mumbo-diagnostics-redacted.json"

    public var jsonText: String

    public init(jsonText: String) {
        self.jsonText = jsonText
    }

    public init(configuration: ReadConfiguration) throws {
        if let data = configuration.file.regularFileContents,
           let decoded = String(data: data, encoding: .utf8) {
            self.jsonText = decoded
        } else {
            self.jsonText = "{}"
        }
    }

    public func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: Data(jsonText.utf8))
    }
}

/// Shared builder assembling a double-redacted diagnostic bundle from runtime stores.
public enum MumboDiagnosticsBundleBuilder {
    public static var currentPlatformLabel: String {
        #if os(macOS)
        return "macos"
        #elseif os(iOS)
        return "ios"
        #else
        return "apple"
        #endif
    }

    @MainActor
    public static func makeBundleJSON(
        logBuffer: MumboDiagnosticsLogBuffer = .shared,
        crashBreadcrumb: MumboCrashBreadcrumb? = nil,
        crashBreadcrumbRecorder: MumboCrashBreadcrumbRecorder = .shared,
        startupCrashGuard: MumboStartupCrashGuard = .shared,
        safeModeActive: Bool = false,
        updateService: AppUpdateService? = nil,
        minLevel: MumboLogLevel? = nil,
        category: MumboLogCategory? = nil,
        appVersion: String = PreferencesView.appShortVersion,
        buildNumber: String = PreferencesView.appBuildNumber
    ) -> String {
        let isoFormatter = ISO8601DateFormatter()
        isoFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        let resolvedBreadcrumb = crashBreadcrumb ?? crashBreadcrumbRecorder.loadLatestRedacted()
        let updateChannel = updateService?.activeChannel.rawValue ?? "unknown"
        let lastCheck = updateService?.lastCheckedAt.map { isoFormatter.string(from: $0) }
        let updateSummary = updateService?.redactedDiagnosticsSummary() ?? "unavailable"

        let input = MumboDiagnosticsBundleInput(
            buildNumber: buildNumber,
            osVersion: ProcessInfo.processInfo.operatingSystemVersionString,
            safeModeActive: safeModeActive,
            crashLoopCount: startupCrashGuard.currentUncleanExitCount,
            updateChannel: updateChannel,
            lastUpdateCheckAt: lastCheck,
            updateStateSummary: updateSummary
        )

        let exporter = MumboDiagnosticsExporter(
            platform: currentPlatformLabel,
            appVersion: appVersion
        )

        let entries = logBuffer.entries(minLevel: minLevel, category: category)
        if let json = try? exporter.exportBundleJSON(
            entries: entries,
            metadata: input,
            crashBreadcrumb: resolvedBreadcrumb
        ) {
            return json
        }
        return "{\"schema_version\":1,\"metadata\":{\"entry_count\":0},\"entries\":[]}"
    }
}

/// Shared 1-click redacted diagnostic bundle export controls reused across
/// `PreferencesView` (About & Logging) and `SafeModeRecoveryView`.
public struct RedactedDiagnosticsExportControls: View {
    private let buildJSON: @MainActor () -> String
    private let onStatusChange: ((String) -> Void)?
    private let compact: Bool

    @State private var showingBundleExporter = false
    @State private var bundleDocument = MumboDiagnosticsBundleExportDocument(jsonText: "")

    public init(
        compact: Bool = false,
        buildJSON: @escaping @MainActor () -> String,
        onStatusChange: ((String) -> Void)? = nil
    ) {
        self.compact = compact
        self.buildJSON = buildJSON
        self.onStatusChange = onStatusChange
    }

    public var body: some View {
        Group {
            #if os(macOS)
            HStack(spacing: compact ? 8 : 12) {
                exportButton
                shareButton
            }
            #else
            ViewThatFits(in: .horizontal) {
                HStack(spacing: compact ? 8 : 12) {
                    exportButton
                    shareButton
                }
                VStack(alignment: .leading, spacing: 8) {
                    exportButton
                    shareButton
                }
            }
            #endif
        }
        .fileExporter(
            isPresented: $showingBundleExporter,
            document: bundleDocument,
            contentType: .json,
            defaultFilename: MumboDiagnosticsBundleExportDocument.defaultFilename
        ) { result in
            switch result {
            case let .success(url):
                onStatusChange?("\(l10n("Exported to")) \(url.lastPathComponent)")
            case let .failure(error):
                onStatusChange?("\(l10n("Export failed")): \(error.localizedDescription)")
            }
        }
    }

    private var exportButton: some View {
        Button {
            bundleDocument = MumboDiagnosticsBundleExportDocument(jsonText: buildJSON())
            showingBundleExporter = true
        } label: {
            Label(
                l10n("Export Redacted Diagnostics…"),
                systemImage: "ladybug.fill"
            )
            .lineLimit(1)
        }
        .buttonStyle(.bordered)
        .fixedSize(horizontal: true, vertical: false)
    }

    private var shareButton: some View {
        ShareLink(
            item: buildJSON(),
            subject: Text(l10n("Mumbo Redacted Diagnostics")),
            preview: SharePreview(MumboDiagnosticsBundleExportDocument.defaultFilename)
        ) {
            Label(l10n("Share…"), systemImage: "square.and.arrow.up")
                .lineLimit(1)
        }
        .buttonStyle(.bordered)
        .fixedSize(horizontal: true, vertical: false)
    }

    private func l10n(_ key: String) -> String {
        UpdateUIFormatting.l10n(key)
    }
}

// MARK: - Safe Mode Recovery View (Apple-First Benchmark)

/// Tier-2 overlay glass sheet shown when the startup crash-loop guard (`>= 2` unclean
/// exits within `15 s`) or the Audio Rack safe-mode verification store detects an
/// unexpected prior exit. Preserves Keychain credentials and offers all 4 recovery
/// actions on macOS and iOS.
public struct SafeModeRecoveryView: View {
    public let context: MumboSafeModeRecoveryContext
    public let updateService: AppUpdateService?
    public let isVoiceActive: Bool
    private let buildDiagnosticsJSON: @MainActor () -> String
    private let onStartSafeMode: () -> Void
    private let onCheckForUpdates: (() -> Void)?
    private let onContinueNormally: () -> Void
    private let onClearCrashBreadcrumb: (() -> Void)?

    @Environment(\.colorScheme) private var colorScheme
    @State private var exportStatusMessage: String?
    @State private var showingUpdateSheet = false
    @State private var breadcrumbDismissed = false

    public init(
        context: MumboSafeModeRecoveryContext,
        updateService: AppUpdateService? = nil,
        isVoiceActive: Bool = false,
        buildDiagnosticsJSON: @escaping @MainActor () -> String = {
            MumboDiagnosticsBundleBuilder.makeBundleJSON()
        },
        onStartSafeMode: @escaping () -> Void = {},
        onCheckForUpdates: (() -> Void)? = nil,
        onContinueNormally: @escaping () -> Void = {},
        onClearCrashBreadcrumb: (() -> Void)? = nil
    ) {
        self.context = context
        self.updateService = updateService
        self.isVoiceActive = isVoiceActive
        self.buildDiagnosticsJSON = buildDiagnosticsJSON
        self.onStartSafeMode = onStartSafeMode
        self.onCheckForUpdates = onCheckForUpdates
        self.onContinueNormally = onContinueNormally
        self.onClearCrashBreadcrumb = onClearCrashBreadcrumb
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            headerRow
            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    recoveryReasonCard
                    keychainSafetyBanner
                    if let breadcrumb = visibleBreadcrumb {
                        crashBreadcrumbCard(breadcrumb)
                    }
                    if let exportStatusMessage {
                        Text(exportStatusMessage)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .accessibilityLabel(exportStatusMessage)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .mumboScrollEdgeEffect(edges: [.top, .bottom], style: .soft)

            Divider()
            actionsSection
        }
        .padding(20)
        #if os(macOS)
        .frame(minWidth: 540, idealWidth: 580, minHeight: 390, maxHeight: 660)
        #else
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        #endif
        .modifier(SafeModeSurfaceModifier())
        .sheet(isPresented: $showingUpdateSheet) {
            if let updateService {
                UpdateSheetView(
                    updateService: updateService,
                    isVoiceActive: isVoiceActive,
                    onDismiss: { showingUpdateSheet = false }
                )
            }
        }
    }

    private var visibleBreadcrumb: MumboCrashBreadcrumb? {
        guard !breadcrumbDismissed else { return nil }
        return context.lastCrashBreadcrumb
    }

    private var headerRow: some View {
        HStack(alignment: .center, spacing: 14) {
            MumboLogoView(size: 52)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(l10n("Safe Mode Recovery"))
                        .font(.title3.weight(.semibold))
                    Text(l10n("Recovery"))
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.orange)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.orange.opacity(0.14), in: Capsule())
                        .overlay(
                            Capsule()
                                .strokeBorder(Color.orange.opacity(0.32), lineWidth: 1)
                        )
                }

                Text(l10n("Mumbo detected an unexpected startup interruption."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 0)
        }
    }

    private var recoveryReasonCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            if context.crashGuard.shouldEnterSafeMode {
                Label {
                    Text(
                        String(
                            format: l10n("Mumbo exited unexpectedly %d times within %d seconds of launch."),
                            context.crashGuard.uncleanExitCount,
                            Int(context.crashGuard.stabilityWindowSeconds.rounded())
                        )
                    )
                    .font(.subheadline)
                    .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                }
            }

            if context.audioRack.shouldOfferSafeMode && !context.audioRack.pendingTrackKeys.isEmpty {
                Label {
                    Text(
                        "\(l10n("Audio Units were active during the previous interruption on")): \(context.audioRack.pendingTrackKeys.joined(separator: ", "))."
                    )
                    .font(.subheadline)
                    .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "slider.horizontal.3")
                        .foregroundStyle(.orange)
                }
            }

            Text(l10n("Starting in Safe Mode disables optional Audio Unit plugins while preserving your saved racks, presets, and preferences."))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.orange.opacity(colorScheme == .dark ? 0.14 : 0.09))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.orange.opacity(0.30), lineWidth: 1)
        )
    }

    private var keychainSafetyBanner: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "lock.shield.fill")
                .foregroundStyle(.green)
                .accessibilityHidden(true)

            Text(l10n("Your saved account credentials in Keychain are preserved and will not be cleared."))
                .font(.caption)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 0)
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.green.opacity(colorScheme == .dark ? 0.14 : 0.09))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.green.opacity(0.28), lineWidth: 1)
        )
        .accessibilityElement(children: .combine)
    }

    private func crashBreadcrumbCard(_ breadcrumb: MumboCrashBreadcrumb) -> some View {
        let safe = breadcrumb.redacted()
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(l10n("Last Crash Summary (Redacted)"), systemImage: "doc.text.magnifyingglass")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if let onClearCrashBreadcrumb {
                    Button(l10n("Clear")) {
                        breadcrumbDismissed = true
                        onClearCrashBreadcrumb()
                    }
                    .font(.caption)
                    .buttonStyle(.borderless)
                }
            }

            VStack(alignment: .leading, spacing: 3) {
                Text(safe.summaryLine)
                    .font(.caption.weight(.medium).monospaced())
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)

                Text("\(safe.platform) • \(safe.appVersion) (\(safe.buildNumber)) • \(safe.timestampISO8601)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)

                if !safe.callStackSymbols.isEmpty {
                    Text(safe.callStackSymbols.prefix(4).joined(separator: "\n"))
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(4)
                        .textSelection(.enabled)
                        .padding(.top, 2)
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.primary.opacity(colorScheme == .dark ? 0.06 : 0.035))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }

    private var actionsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            #if os(macOS)
            HStack(spacing: 10) {
                RedactedDiagnosticsExportControls(
                    compact: true,
                    buildJSON: buildDiagnosticsJSON,
                    onStatusChange: { exportStatusMessage = $0 }
                )
                checkForUpdatesButton
                Spacer(minLength: 0)
            }
            HStack(spacing: 10) {
                continueNormallyButton()
                Spacer(minLength: 0)
                startSafeModeButton()
            }
            #else
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    RedactedDiagnosticsExportControls(
                        compact: true,
                        buildJSON: buildDiagnosticsJSON,
                        onStatusChange: { exportStatusMessage = $0 }
                    )
                    checkForUpdatesButton
                    Spacer(minLength: 0)
                }
                VStack(alignment: .leading, spacing: 8) {
                    RedactedDiagnosticsExportControls(
                        compact: true,
                        buildJSON: buildDiagnosticsJSON,
                        onStatusChange: { exportStatusMessage = $0 }
                    )
                    checkForUpdatesButton
                }
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    continueNormallyButton()
                    Spacer(minLength: 0)
                    startSafeModeButton()
                }
                VStack(alignment: .leading, spacing: 8) {
                    startSafeModeButton(expanded: true)
                    continueNormallyButton(expanded: true)
                }
            }
            #endif
        }
    }

    private var checkForUpdatesButton: some View {
        Button {
            if let onCheckForUpdates {
                onCheckForUpdates()
            }
            if let updateService {
                showingUpdateSheet = true
                if !updateService.state.isBusy {
                    Task {
                        _ = await updateService.checkForUpdates(
                            manual: true,
                            isVoiceActive: isVoiceActive
                        )
                    }
                }
            }
        } label: {
            Label(l10n("Check for Updates…"), systemImage: "arrow.triangle.2.circlepath")
                .lineLimit(1)
        }
        .buttonStyle(.bordered)
        .fixedSize(horizontal: true, vertical: false)
        .disabled(updateService == nil && onCheckForUpdates == nil)
    }

    private func continueNormallyButton(expanded: Bool = false) -> some View {
        Button(action: onContinueNormally) {
            Text(l10n("Continue Normally"))
                .frame(maxWidth: expanded ? .infinity : nil)
        }
        .buttonStyle(.bordered)
    }

    private func startSafeModeButton(expanded: Bool = false) -> some View {
        Button(action: onStartSafeMode) {
            Text(l10n("Disable Optional Plugins / Safe Mode"))
                .frame(maxWidth: expanded ? .infinity : nil)
        }
        .keyboardShortcut(.defaultAction)
        .buttonStyle(.borderedProminent)
    }

    private func l10n(_ key: String) -> String {
        UpdateUIFormatting.l10n(key)
    }
}

private struct SafeModeSurfaceModifier: ViewModifier {
    func body(content: Content) -> some View {
        #if os(macOS)
        content.background(.regularMaterial)
        #else
        content.background(Color.secondarySystemBackground)
        #endif
    }
}
