import Foundation
import CryptoKit

/// Downloads the Whisper model on a Mac that doesn't have it, and verifies it before use.
///
/// The model (large-v3-turbo, q5_0, 574 MB) is too large to ship inside the app. It comes from the whisper.cpp
/// project's Hugging Face repository; the size and SHA-256 below were taken from the copy used in the Phase 1
/// spike, so a truncated or tampered download is rejected.
public final class ModelInstaller: NSObject, ObservableObject, URLSessionDownloadDelegate {
    public enum State: Equatable {
        case installed
        case missing
        case downloading(progress: Double)
        case verifying
        case failed(String)
    }

    public static let sourceURL = URL(string: "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3-turbo-q5_0.bin")!
    public static let expectedSize: Int64 = 574_041_195
    public static let expectedSHA256 = "394221709cd5ad1f40c46e6031ca61bce88931e6e088c188294c6d5a55ffa7e2"

    @Published public private(set) var state: State = .missing

    public let destination: URL
    private var session: URLSession?
    private var task: URLSessionDownloadTask?

    public init(destination: URL = WhisperServerProcess.modelURL) {
        self.destination = destination
        super.init()
        refresh()
    }

    public var isInstalled: Bool { state == .installed }
    public var sizeDescription: String { ByteCountFormatter.string(fromByteCount: Self.expectedSize, countStyle: .file) }

    /// Re-checks the file on disk (size only; the full hash is checked right after a download).
    public func refresh() {
        if case .downloading = state { return }
        if state == .verifying { return }
        let size = (try? FileManager.default.attributesOfItem(atPath: destination.path)[.size] as? Int64) ?? 0
        setState(size == Self.expectedSize ? .installed : .missing)
    }

    public func install() {
        if case .downloading = state { return }
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForResource = 60 * 60
        session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        task = session?.downloadTask(with: Self.sourceURL)
        setState(.downloading(progress: 0))
        AppLogger.shared.log(.info, .app, "Downloading Whisper model from \(Self.sourceURL.host ?? "")")
        task?.resume()
    }

    public func cancel() {
        task?.cancel()
        session?.invalidateAndCancel()
        task = nil; session = nil
        setState(.missing)
    }

    // MARK: - Verification

    /// Streams the file through SHA-256 (the model is too large to hash in memory at once).
    public static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 8 * 1024 * 1024), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Checks size and hash, then moves the file into place. Public for tests.
    public func installVerified(from downloaded: URL, expectedSize: Int64 = ModelInstaller.expectedSize,
                                expectedSHA256: String = ModelInstaller.expectedSHA256) throws {
        let size = (try FileManager.default.attributesOfItem(atPath: downloaded.path)[.size] as? Int64) ?? 0
        guard size == expectedSize else {
            throw TranscriptionError.modelNotFound("download was \(size) bytes, expected \(expectedSize)")
        }
        let hash = try Self.sha256(of: downloaded)
        guard hash == expectedSHA256 else {
            throw TranscriptionError.modelNotFound("download failed its integrity check (SHA-256 mismatch)")
        }
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.moveItem(at: downloaded, to: destination)
    }

    // MARK: - URLSessionDownloadDelegate

    public func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                           totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        let total = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : Self.expectedSize
        setState(.downloading(progress: min(1, Double(totalBytesWritten) / Double(total))))
    }

    public func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        // The temporary file is deleted when this method returns, so move it first.
        let staged = destination.deletingLastPathComponent().appendingPathComponent("model-download.partial")
        do {
            if let http = downloadTask.response as? HTTPURLResponse, http.statusCode != 200 {
                throw TranscriptionError.modelNotFound("server answered HTTP \(http.statusCode)")
            }
            try FileManager.default.createDirectory(at: staged.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? FileManager.default.removeItem(at: staged)
            try FileManager.default.moveItem(at: location, to: staged)
        } catch {
            fail(error); return
        }
        setState(.verifying)
        DispatchQueue.global(qos: .utility).async { [self] in
            do {
                try installVerified(from: staged)
                AppLogger.shared.log(.info, .app, "Whisper model installed and verified")
                setState(.installed)
            } catch {
                try? FileManager.default.removeItem(at: staged)
                fail(error)
            }
        }
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }
        if (error as NSError).code == NSURLErrorCancelled { return }
        fail(error)
    }

    private func fail(_ error: Error) {
        AppLogger.shared.log(.error, .app, "Whisper model download failed: \(error.localizedDescription)")
        setState(.failed(error.localizedDescription))
    }

    private func setState(_ new: State) {
        if Thread.isMainThread { state = new } else { DispatchQueue.main.async { self.state = new } }
    }
}
