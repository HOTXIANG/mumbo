import CMumboAtomics
import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Constants governing bounded crash breadcrumb capture and persistence.
public enum MumboCrashBreadcrumbDefaults {
    /// Hard upper bound on serialized UTF-8 JSON bytes written to disk.
    public static let maxPayloadBytes: Int = 4_096

    /// Maximum number of call-stack frames retained in a crash breadcrumb.
    public static let maxCallStackFrames: Int = 16

    /// Maximum character length allowed for individual text fields prior to byte fitting.
    public static let maxFieldLength: Int = 512

    /// Canonical filename inside the app-owned diagnostics support directory.
    public static let fileName: String = "last-crash-breadcrumb.json"
}

/// Bounded, redacted Objective-C `NSException` crash breadcrumb persisted before exit.
///
/// Coverage note: `NSSetUncaughtExceptionHandler` captures uncaught Objective-C
/// `NSException` instances only on a best-effort basis. Swift runtime traps, Mach
/// exceptions, and POSIX signals remain out of scope because capturing arbitrary
/// Swift/Foundation state inside non-async-signal-safe signal handlers is unsafe.
public struct MumboCrashBreadcrumb: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let timestampISO8601: String
    public let appVersion: String
    public let buildNumber: String
    public let platform: String
    public let osVersion: String
    public let exceptionName: String
    public let reason: String
    public let callStackSymbols: [String]
    public let truncated: Bool

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case timestampISO8601 = "timestamp"
        case appVersion = "app_version"
        case buildNumber = "build_number"
        case platform
        case osVersion = "os_version"
        case exceptionName = "exception_name"
        case reason
        case callStackSymbols = "call_stack_symbols"
        case truncated
    }

    public init(
        schemaVersion: Int = 1,
        timestampISO8601: String,
        appVersion: String,
        buildNumber: String,
        platform: String,
        osVersion: String,
        exceptionName: String,
        reason: String,
        callStackSymbols: [String],
        truncated: Bool = false
    ) {
        self.schemaVersion = schemaVersion
        self.timestampISO8601 = timestampISO8601
        self.appVersion = appVersion
        self.buildNumber = buildNumber
        self.platform = platform
        self.osVersion = osVersion
        self.exceptionName = exceptionName
        self.reason = reason
        self.callStackSymbols = callStackSymbols
        self.truncated = truncated
    }

    /// Returns a copy with every text field scrubbed through query-string stripping
    /// and `MumboLogRedactor` (defense-in-depth).
    public func redacted() -> MumboCrashBreadcrumb {
        MumboCrashBreadcrumb(
            schemaVersion: schemaVersion,
            timestampISO8601: Self.scrub(timestampISO8601),
            appVersion: Self.scrub(appVersion),
            buildNumber: Self.scrub(buildNumber),
            platform: Self.scrub(platform),
            osVersion: Self.scrub(osVersion),
            exceptionName: Self.scrub(exceptionName),
            reason: Self.scrub(reason),
            callStackSymbols: callStackSymbols.map(Self.scrub),
            truncated: truncated
        )
    }

    /// Human-readable one-line summary suitable for Safe Mode recovery UI.
    public var summaryLine: String {
        let safeName = Self.scrub(exceptionName)
        let safeReason = Self.scrub(reason)
        if safeReason.isEmpty {
            return safeName
        }
        return "\(safeName): \(safeReason)"
    }

    /// Strips URL query strings/fragments and scrubs sensitive tokens/keys via `MumboLogRedactor`.
    public static func scrub(_ raw: String) -> String {
        guard !raw.isEmpty else { return raw }
        let stripped = MumboDiagnosticsExporter.stripURLQueryAndFragment(raw)
        let firstPass = MumboLogRedactor.redactMessage(stripped)
        return MumboLogRedactor.redactMessage(firstPass)
    }

    /// Produces a bounded, redacted UTF-8 JSON representation whose byte count
    /// never exceeds `maxBytes` (when `maxBytes` is large enough for the minimal envelope).
    public static func encodeBounded(
        _ breadcrumb: MumboCrashBreadcrumb,
        maxBytes: Int = MumboCrashBreadcrumbDefaults.maxPayloadBytes,
        maxFrames: Int = MumboCrashBreadcrumbDefaults.maxCallStackFrames,
        maxFieldLength: Int = MumboCrashBreadcrumbDefaults.maxFieldLength
    ) -> Data? {
        let safeMaxBytes = max(256, maxBytes)
        let safeMaxFrames = max(0, maxFrames)
        let safeMaxField = max(16, maxFieldLength)

        let scrubbed = breadcrumb.redacted()
        var wasTruncated = scrubbed.truncated

        func clampField(_ value: String, limit: Int) -> String {
            guard value.count > limit else { return value }
            wasTruncated = true
            return String(value.prefix(limit))
        }

        let appVersion = clampField(scrubbed.appVersion, limit: 64)
        let buildNumber = clampField(scrubbed.buildNumber, limit: 64)
        let platform = clampField(scrubbed.platform, limit: 32)
        let osVersion = clampField(scrubbed.osVersion, limit: 96)
        let timestamp = clampField(scrubbed.timestampISO8601, limit: 64)
        var exceptionName = clampField(scrubbed.exceptionName, limit: 128)
        var reason = clampField(scrubbed.reason, limit: safeMaxField)

        var frames: [String]
        if scrubbed.callStackSymbols.count > safeMaxFrames {
            wasTruncated = true
            frames = Array(scrubbed.callStackSymbols.prefix(safeMaxFrames))
        } else {
            frames = scrubbed.callStackSymbols
        }
        frames = frames.map { clampField($0, limit: 256) }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]

        func encodeCurrent() -> Data? {
            let candidate = MumboCrashBreadcrumb(
                schemaVersion: scrubbed.schemaVersion,
                timestampISO8601: timestamp,
                appVersion: appVersion,
                buildNumber: buildNumber,
                platform: platform,
                osVersion: osVersion,
                exceptionName: exceptionName,
                reason: reason,
                callStackSymbols: frames,
                truncated: wasTruncated
            )
            return try? encoder.encode(candidate)
        }

        var encoded = encodeCurrent()
        while let data = encoded, data.count > safeMaxBytes, !frames.isEmpty {
            wasTruncated = true
            frames.removeLast()
            encoded = encodeCurrent()
        }

        while let data = encoded, data.count > safeMaxBytes, !reason.isEmpty {
            wasTruncated = true
            let nextCount = reason.count > 1 ? reason.count / 2 : 0
            reason = nextCount > 0 ? String(reason.prefix(nextCount)) : ""
            encoded = encodeCurrent()
        }

        while let data = encoded, data.count > safeMaxBytes, !exceptionName.isEmpty {
            wasTruncated = true
            let nextCount = exceptionName.count > 1 ? exceptionName.count / 2 : 0
            exceptionName = nextCount > 0 ? String(exceptionName.prefix(nextCount)) : ""
            encoded = encodeCurrent()
        }

        return encoded
    }
}

/// Lock-free C11 atomic re-entrancy guard safe for exception callbacks.
/// Backed by heap-allocated `MumboAtomicU32` to avoid Swift class-property exclusivity checks.
public final class MumboAtomicReentrancyGuard: @unchecked Sendable {
    private let flag = MumboAtomicU32(0)

    public init() {}

    /// Atomically enters the guarded region. Returns `false` if already active.
    public func tryEnter() -> Bool {
        flag.exchangeAcqRel(1) == 0
    }

    /// Exits the guarded region.
    public func leave() {
        flag.storeRelease(0)
    }
}

/// Persists, loads (with defense-in-depth re-redaction), and clears bounded crash breadcrumbs.
///
/// Registers `NSSetUncaughtExceptionHandler` only when explicitly requested during
/// production app startup (never in unit tests or UI-reference capture mode), chains
/// any previously installed handler, and guards against re-entrancy using a lock-free
/// C11 atomic flag via `CMumboAtomics` (zero `NSLock` inside the exception callback).
public final class MumboCrashBreadcrumbRecorder: @unchecked Sendable {
    public static let shared = MumboCrashBreadcrumbRecorder()

    public let fileURL: URL
    public let maxPayloadBytes: Int
    public let maxCallStackFrames: Int
    public let appVersion: String
    public let buildNumber: String
    public let platform: String
    public let osVersion: String

    private let installLock = NSLock()
    private let reentrancyGuard = MumboAtomicReentrancyGuard()
    private let timestampProvider: @Sendable () -> Date
    private let isoFormatter: ISO8601DateFormatter
    private let fileManager: FileManager
    private var isInstalled = false

    #if (os(macOS) || os(iOS)) && canImport(ObjectiveC)
    private var previousExceptionHandler: NSUncaughtExceptionHandler?
    private static var activeGlobalRecorder: MumboCrashBreadcrumbRecorder?
    private static var restoredPreviousHandler: NSUncaughtExceptionHandler?
    #endif

    public init(
        fileURL: URL? = nil,
        appVersion: String? = nil,
        buildNumber: String? = nil,
        platform: String? = nil,
        osVersion: String? = nil,
        maxPayloadBytes: Int = MumboCrashBreadcrumbDefaults.maxPayloadBytes,
        maxCallStackFrames: Int = MumboCrashBreadcrumbDefaults.maxCallStackFrames,
        fileManager: FileManager = .default,
        timestampProvider: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.fileManager = fileManager
        self.timestampProvider = timestampProvider
        self.maxPayloadBytes = max(256, maxPayloadBytes)
        self.maxCallStackFrames = max(0, maxCallStackFrames)

        let resolvedVersion = appVersion
            ?? (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
        self.appVersion = (resolvedVersion?.isEmpty == false ? resolvedVersion : nil) ?? "dev"

        let resolvedBuild = buildNumber
            ?? (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
        self.buildNumber = (resolvedBuild?.isEmpty == false ? resolvedBuild : nil) ?? "0"

        if let platform {
            self.platform = platform
        } else {
            #if os(macOS)
            self.platform = "macos"
            #elseif os(iOS)
            self.platform = "ios"
            #else
            self.platform = "apple"
            #endif
        }

        self.osVersion = osVersion ?? ProcessInfo.processInfo.operatingSystemVersionString

        if let fileURL {
            self.fileURL = fileURL
        } else {
            let support = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? fileManager.temporaryDirectory
            self.fileURL = support
                .appendingPathComponent("Mumbo", isDirectory: true)
                .appendingPathComponent("Diagnostics", isDirectory: true)
                .appendingPathComponent(MumboCrashBreadcrumbDefaults.fileName)
        }

        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        self.isoFormatter = formatter
    }

    /// Pre-creates the diagnostics directory (`0700`) and installs `NSSetUncaughtExceptionHandler`
    /// while chaining any previously installed handler. Idempotent.
    public func installUncaughtExceptionHandler() {
        installLock.lock()
        defer { installLock.unlock() }
        guard !isInstalled else { return }
        ensureParentDirectory()
        #if (os(macOS) || os(iOS)) && canImport(ObjectiveC)
        previousExceptionHandler = NSGetUncaughtExceptionHandler()
        Self.activeGlobalRecorder = self
        NSSetUncaughtExceptionHandler(mumboUncaughtExceptionTrampoline)
        isInstalled = true
        #endif
    }

    /// Restores any previous uncaught exception handler (useful for controlled teardown).
    public func uninstallUncaughtExceptionHandler() {
        installLock.lock()
        defer { installLock.unlock() }
        guard isInstalled else { return }
        #if (os(macOS) || os(iOS)) && canImport(ObjectiveC)
        if Self.activeGlobalRecorder === self {
            if let prior = previousExceptionHandler {
                Self.restoredPreviousHandler = prior
                NSSetUncaughtExceptionHandler(mumboRestoredExceptionTrampoline)
            } else {
                Self.restoredPreviousHandler = nil
                NSSetUncaughtExceptionHandler(nil)
            }
            Self.activeGlobalRecorder = nil
        }
        previousExceptionHandler = nil
        isInstalled = false
        #endif
    }

    /// Records a bounded, redacted crash breadcrumb and invokes `chainHandler` once.
    /// Returns `false` if skipped due to re-entrancy or encoding/write failure.
    @discardableResult
    public func recordException(
        name: String,
        reason: String?,
        callStackSymbols: [String],
        chainHandler: (() -> Void)? = nil
    ) -> Bool {
        guard reentrancyGuard.tryEnter() else {
            return false
        }
        defer {
            reentrancyGuard.leave()
        }

        let breadcrumb = MumboCrashBreadcrumb(
            timestampISO8601: isoFormatter.string(from: timestampProvider()),
            appVersion: appVersion,
            buildNumber: buildNumber,
            platform: platform,
            osVersion: osVersion,
            exceptionName: name,
            reason: reason ?? "",
            callStackSymbols: callStackSymbols,
            truncated: false
        )

        var wrote = false
        if let data = MumboCrashBreadcrumb.encodeBounded(
            breadcrumb,
            maxBytes: maxPayloadBytes,
            maxFrames: maxCallStackFrames
        ) {
            wrote = writeAtomicallyPrivate(data: data, to: fileURL)
        }

        chainHandler?()
        return wrote
    }

    /// Loads the latest persisted crash breadcrumb, rejecting oversized/corrupt payloads
    /// and scrubbing every field again on read (defense-in-depth).
    public func loadLatestRedacted() -> MumboCrashBreadcrumb? {
        guard fileManager.fileExists(atPath: fileURL.path) else { return nil }
        let attrs = try? fileManager.attributesOfItem(atPath: fileURL.path)
        let maxReadBytes = maxPayloadBytes * 4
        if let fileSize = (attrs?[.size] as? NSNumber)?.intValue, fileSize <= 0 || fileSize > maxReadBytes {
            return nil
        }
        guard let data = try? Data(contentsOf: fileURL),
              data.count <= maxReadBytes,
              let decoded = try? JSONDecoder().decode(MumboCrashBreadcrumb.self, from: data) else {
            return nil
        }
        return decoded.redacted()
    }

    /// Deletes any persisted crash breadcrumb file.
    public func clear() {
        try? fileManager.removeItem(at: fileURL)
    }

    private func ensureParentDirectory() {
        let dir = fileURL.deletingLastPathComponent()
        try? fileManager.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
    }

    /// Writes `data` to a sibling temp file created with `0600` POSIX permissions
    /// and atomically renames it into place so the file is never world-readable.
    private func writeAtomicallyPrivate(data: Data, to destination: URL) -> Bool {
        let dirPath = destination.deletingLastPathComponent().path
        let destPath = destination.path
        let tmpPath = "\(destPath).tmp.\(getpid())"

        mkdir(dirPath, 0o700)

        let fd = open(tmpPath, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return false }
        guard fchmod(fd, 0o600) == 0 else {
            _ = close(fd)
            unlink(tmpPath)
            return false
        }

        let writeSucceeded: Bool = data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return true }
            var remaining = rawBuffer.count
            var offset = 0
            while remaining > 0 {
                let written = write(fd, base.advanced(by: offset), remaining)
                if written < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if written == 0 {
                    return false
                }
                remaining -= written
                offset += written
            }
            return true
        }

        let closeResult = close(fd)
        guard writeSucceeded, closeResult == 0 else {
            unlink(tmpPath)
            return false
        }

        if rename(tmpPath, destPath) != 0 {
            unlink(tmpPath)
            return false
        }
        return true
    }

    #if (os(macOS) || os(iOS)) && canImport(ObjectiveC)
    fileprivate static func handleTrampolineException(_ exception: NSException) {
        guard let recorder = activeGlobalRecorder else { return }
        let prior = recorder.previousExceptionHandler
        recorder.recordException(
            name: exception.name.rawValue,
            reason: exception.reason,
            callStackSymbols: exception.callStackSymbols,
            chainHandler: {
                prior?(exception)
            }
        )
    }

    fileprivate static func handleRestoredException(_ exception: NSException) {
        restoredPreviousHandler?(exception)
    }
    #endif
}

#if (os(macOS) || os(iOS)) && canImport(ObjectiveC)
private func mumboUncaughtExceptionTrampoline(_ exception: NSException) {
    MumboCrashBreadcrumbRecorder.handleTrampolineException(exception)
}

private func mumboRestoredExceptionTrampoline(_ exception: NSException) {
    MumboCrashBreadcrumbRecorder.handleRestoredException(exception)
}
#endif
