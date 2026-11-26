import Foundation
import AppKit
import Speech

/// Everything a Mac needs for PersonalCoach, checked in one place (Settings → Setup and the main window).
public final class SetupStatus: ObservableObject {
    public enum Engine: Equatable {
        case bundled, homebrew(String), missing
    }

    public let installer: ModelInstaller
    @Published public private(set) var whisperEngine: Engine = .missing
    @Published public private(set) var appleSpeechModel: String = "Checking…"
    @Published public private(set) var glossaryTermCount = 0

    public init(installer: ModelInstaller = ModelInstaller()) {
        self.installer = installer
        refresh()
    }

    public var macOSVersion: String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
    }

    /// Live transcription uses SpeechAnalyzer, new in macOS 26. Older systems record and transcribe after the call.
    public var supportsLiveTranscription: Bool {
        ProcessInfo.processInfo.isOperatingSystemAtLeast(OperatingSystemVersion(majorVersion: 26, minorVersion: 0, patchVersion: 0))
    }

    public var isAppleSilicon: Bool {
        #if arch(arm64)
        return true
        #else
        return false
        #endif
    }

    public var glossaryURL: URL { Glossary.defaultURL }

    public func refresh() {
        installer.refresh()
        if let path = WhisperServerProcess.binaryPath {
            whisperEngine = path.hasPrefix(Bundle.main.bundleURL.path) ? .bundled : .homebrew(path)
        } else {
            whisperEngine = .missing
        }
        glossaryTermCount = Glossary.load().terms.count
        if #available(macOS 26.0, *) {
            Task { [weak self] in
                let installed = await SpeechTranscriber.installedLocales
                    .contains { $0.identifier(.bcp47) == Locale(identifier: "en-US").identifier(.bcp47) }
                await MainActor.run {
                    self?.appleSpeechModel = installed ? "Installed (English)" : "Downloads automatically on first recording"
                }
            }
        } else {
            appleSpeechModel = "Not used on this macOS version"
        }
    }

    public func editGlossary() {
        let url = Glossary.ensureFileExists()
        NSWorkspace.shared.open([url], withApplicationAt: URL(fileURLWithPath: "/System/Applications/TextEdit.app"),
                                configuration: NSWorkspace.OpenConfiguration())
    }
}
