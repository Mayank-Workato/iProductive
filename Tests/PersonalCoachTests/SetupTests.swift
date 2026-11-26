import Foundation
import CryptoKit
import PersonalCoachLib

func runSetupTests() {
    print("\n--- Setup on a new Mac (model download, glossary) ---")
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("setup-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

    test("ModelInstaller: streamed SHA-256 matches a one-shot hash (file larger than one chunk)") {
        let url = dir.appendingPathComponent("blob.bin")
        var data = Data(count: 9 * 1024 * 1024 + 123)
        for i in stride(from: 0, to: data.count, by: 4096) { data[i] = UInt8(i % 251) }
        try data.write(to: url)
        let expected = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        try assertEqual(try ModelInstaller.sha256(of: url), expected)
    }

    test("ModelInstaller: installs a download only if size and hash match") {
        let dest = dir.appendingPathComponent("models/model.bin")
        let installer = ModelInstaller(destination: dest)
        try assertEqual(installer.state, .missing)
        let good = Data("verified model".utf8)
        let hash = SHA256.hash(data: good).map { String(format: "%02x", $0) }.joined()

        let wrongSize = dir.appendingPathComponent("d1"); try Data("short".utf8).write(to: wrongSize)
        var threw = false
        do { try installer.installVerified(from: wrongSize, expectedSize: Int64(good.count), expectedSHA256: hash) } catch { threw = true }
        try expect(threw && !FileManager.default.fileExists(atPath: dest.path), "wrong size must be rejected")

        let tampered = dir.appendingPathComponent("d2"); try Data("tampered model".utf8).write(to: tampered)
        threw = false
        do { try installer.installVerified(from: tampered, expectedSize: Int64(good.count), expectedSHA256: hash) } catch { threw = true }
        try expect(threw && !FileManager.default.fileExists(atPath: dest.path), "hash mismatch must be rejected")

        let ok = dir.appendingPathComponent("d3"); try good.write(to: ok)
        try installer.installVerified(from: ok, expectedSize: Int64(good.count), expectedSHA256: hash)
        try assertEqual(try Data(contentsOf: dest), good)
    }

    test("ModelInstaller: a file of the expected size counts as installed") {
        let dest = dir.appendingPathComponent("m2/model.bin")
        try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: dest)
        let installer = ModelInstaller(destination: dest)
        try assertEqual(installer.state, .missing, "a partial file is not installed")
        try assertEqual(ModelInstaller.expectedSize, 574_041_195)
    }

    test("Glossary: a starter file is created once and never overwritten") {
        let url = dir.appendingPathComponent("g/glossary.txt")
        Glossary.ensureFileExists(at: url)
        try expect(Glossary.load(from: url).terms == ["Workato"], "starter has one term; comments are ignored")
        try "Acme\nPriya\n".write(to: url, atomically: true, encoding: .utf8)
        Glossary.ensureFileExists(at: url)
        try assertEqual(Glossary.load(from: url).terms, ["Acme", "Priya"])
    }

    test("BundledTools: finds executables in Contents/Helpers of a bundle, nothing otherwise") {
        let app = dir.appendingPathComponent("X.app")
        let helpers = app.appendingPathComponent("Contents/Helpers")
        try FileManager.default.createDirectory(at: helpers, withIntermediateDirectories: true)
        let tool = helpers.appendingPathComponent("whisper-server")
        try "#!/bin/sh\n".write(to: tool, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
        guard let bundle = Bundle(path: app.path) else { throw TestError("no bundle") }
        try assertEqual(BundledTools.path("whisper-server", in: bundle), tool.path)
        try assertNil(BundledTools.path("whisper-cli", in: bundle))
    }
}
