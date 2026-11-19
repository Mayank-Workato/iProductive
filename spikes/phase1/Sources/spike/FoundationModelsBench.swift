import Foundation
import FoundationModels

/// Action-item extraction with Apple's on-device system LLM, using the same transcript and instructions as
/// llm_bench.py. Two variants per run: free-text JSON (comparable to the Ollama runs) and guided generation
/// (@Generable, the framework's structured-output path). Writes one JSON line per run to `out`.

// The @Generable macro needs the Xcode macro plugin, which the Command Line Tools toolchain lacks, so the
// guided-generation schema is built at runtime with DynamicGenerationSchema instead (same constrained decoding).
@available(macOS 26.0, *)
func extractionSchema() throws -> GenerationSchema {
    let str = DynamicGenerationSchema(type: String.self)
    let item = DynamicGenerationSchema(name: "ActionItem", description: "One commitment made by one person", properties: [
        .init(name: "text", description: "What the person committed to do", schema: str),
        .init(name: "owner", description: "You, Them, or the person's name", schema: str),
        .init(name: "due", description: "Due date exactly as spoken, or empty if none was said", schema: str),
    ])
    let root = DynamicGenerationSchema(name: "ActionItems", properties: [
        .init(name: "items", schema: DynamicGenerationSchema(arrayOf: item)),
    ])
    return try GenerationSchema(root: root, dependencies: [])
}

let fmInstructions =
    "You extract action items from a meeting transcript. An action item is a commitment by a specific "
    + "person to do something. \"You\" is the user; \"Them\" is the other party. Do not invent items. "
    + "Do not add dates or years that were not spoken."

@available(macOS 26.0, *)
func runFoundationModels(transcript: String, reps: Int, out: String) async throws {
    let model = SystemLanguageModel.default
    guard case .available = model.availability else {
        throw SpikeError("SystemLanguageModel unavailable: \(model.availability)")
    }
    FileManager.default.createFile(atPath: out, contents: nil)
    let fh = try FileHandle(forWritingTo: URL(fileURLWithPath: out))
    func emit(_ obj: [String: Any]) {
        if let d = try? JSONSerialization.data(withJSONObject: obj) {
            fh.write(d); fh.write(Data("\n".utf8))
        }
    }

    for rep in 0..<reps {
        // 1. Free text, asked for the same JSON shape as the Ollama benchmark.
        do {
            let session = LanguageModelSession(model: model, instructions: fmInstructions
                + " Reply with JSON only: {\"items\":[{\"text\":\"...\",\"owner\":\"You|Them|<name>\",\"due\":\"<date or null>\"}]}.")
            let t0 = Date()
            let r = try await session.respond(to: "Transcript:\n" + transcript,
                                              options: GenerationOptions(temperature: 0))
            emit(["variant": "text", "rep": rep, "wall": Date().timeIntervalSince(t0), "content": r.content])
        } catch {
            emit(["variant": "text", "rep": rep, "error": "\(error)"])
        }

        // 2. Guided generation.
        do {
            let session = LanguageModelSession(model: model, instructions: fmInstructions)
            let t0 = Date()
            let r = try await session.respond(to: "Transcript:\n" + transcript, schema: try extractionSchema(),
                                              options: GenerationOptions(temperature: 0))
            let json = r.content.jsonString
            emit(["variant": "guided", "rep": rep, "wall": Date().timeIntervalSince(t0),
                  "content": json])
        } catch {
            emit(["variant": "guided", "rep": rep, "error": "\(error)"])
        }
    }
    try? fh.close()
}
