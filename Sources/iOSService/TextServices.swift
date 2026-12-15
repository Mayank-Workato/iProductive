import AppKit
import Foundation
import PCChannel
import Translation
import Vision

/// Vision OCR and Apple's on-device translation.
///
///   ocr.read {languages?} + JPEG/PNG bytes -> {lines: [{text, confidence, box: [x, y, w, h]}], ms}
///        box is normalized with the origin at the top left. Languages default to English, French, German.
///   translate {texts: [String], source: "fr", target: "en"} -> {texts: [String], ms}
///        Fails with not_installed when the language pair is not downloaded on this Mac (System Settings >
///        General > Language & Region > Translation Languages).
///   translate.status -> {pairs: [{source, target, status: installed|supported|unsupported}]}
enum TextServices {
    static let ocrLanguages = ["en-US", "fr-FR", "de-DE"]

    static func register(_ server: PCServer) {
        server.handle("ocr.read") { body, payload in
            guard !payload.isEmpty else { throw PCChannelError("bad_request", "image bytes are required") }
            let languages = body["languages"] as? [String] ?? ocrLanguages
            let started = DispatchTime.now().uptimeNanoseconds
            let lines = try await Task.detached { try recognize(payload, languages: languages) }.value
            let ms = Double(DispatchTime.now().uptimeNanoseconds - started) / 1e6
            return (["lines": lines, "ms": ms], Data())
        }
        server.handle("translate") { body, _ in
            guard #available(macOS 26.0, *) else { throw PCChannelError("unavailable", "translation needs macOS 26") }
            guard let texts = body["texts"] as? [String], let source = body["source"] as? String,
                  let target = body["target"] as? String else {
                throw PCChannelError("bad_request", "texts, source and target are required")
            }
            if source == target || texts.isEmpty { return (["texts": texts, "ms": 0], Data()) }
            let started = DispatchTime.now().uptimeNanoseconds
            let out = try await Translator.shared.translate(texts, from: source, to: target)
            let ms = Double(DispatchTime.now().uptimeNanoseconds - started) / 1e6
            return (["texts": out, "ms": ms], Data())
        }
        server.handle("translate.status") { _, _ in
            guard #available(macOS 26.0, *) else { return (["pairs": []], Data()) }
            let availability = LanguageAvailability()
            var pairs: [[String: Any]] = []
            for s in SpeechHub.languages {
                for t in SpeechHub.languages where t != s {
                    let st = await availability.status(from: Locale.Language(identifier: s), to: Locale.Language(identifier: t))
                    let name: String
                    switch st {
                    case .installed: name = "installed"
                    case .supported: name = "supported"
                    default: name = "unsupported"
                    }
                    pairs.append(["source": s, "target": t, "status": name])
                }
            }
            return (["pairs": pairs], Data())
        }
    }

    static func recognize(_ image: Data, languages: [String]) throws -> [[String: Any]] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.recognitionLanguages = languages
        let handler = VNImageRequestHandler(data: image, options: [:])
        try handler.perform([request])
        return (request.results ?? []).compactMap { obs in
            guard let top = obs.topCandidates(1).first else { return nil }
            let b = obs.boundingBox
            return ["text": top.string, "confidence": Double(top.confidence),
                    "box": [b.minX, 1 - b.maxY, b.width, b.height].map { Double($0) }]
        }
    }
}

/// One TranslationSession per language pair, reused; a pair's requests run one at a time.
@available(macOS 26.0, *)
actor Translator {
    static let shared = Translator()
    private var sessions: [String: TranslationSession] = [:]

    func translate(_ texts: [String], from source: String, to target: String) async throws -> [String] {
        let key = "\(source)>\(target)"
        let session: TranslationSession
        if let s = sessions[key] {
            session = s
        } else {
            let src = Locale.Language(identifier: source), dst = Locale.Language(identifier: target)
            let status = await LanguageAvailability().status(from: src, to: dst)
            guard status == .installed else {
                throw PCChannelError("not_installed", "translation \(source)→\(target) is not downloaded on this Mac")
            }
            // The default model: the low-latency one is a separate download and was slower to start anyway.
            session = TranslationSession(installedSource: src, target: dst)
            sessions[key] = session
        }
        let requests = texts.enumerated().map { TranslationSession.Request(sourceText: $1, clientIdentifier: String($0)) }
        let responses: [TranslationSession.Response]
        do {
            responses = try await session.translations(from: requests)
        } catch {
            sessions[key] = nil
            throw PCChannelError("internal", "translation \(source)→\(target) failed: \(error)")
        }
        var out = texts
        for r in responses {
            if let id = r.clientIdentifier, let i = Int(id), i < out.count { out[i] = r.targetText }
        }
        return out
    }
}
