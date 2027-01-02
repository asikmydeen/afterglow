// The only part that is not Saanru: Apple's on-device model can be asked from Swift alone. It turns a request into a few
// settings. The answer can only have the values listed here and genres of the library, whatever the request says.
import Foundation
import FoundationModels

private let rules = """
You turn a request for music into search settings. Use "any" for what the request neither says nor implies. \
Judge how the music should feel. Choose genres that fit the request, the best first. The title is a short, natural playlist name.
"""

@available(macOS 26.0, iOS 26.0, *)
private enum Model {
    static let asked = DispatchQueue(label: "tunemind.model")
    nonisolated(unsafe) static var next: LanguageModelSession?

    /// A session remembers what was asked before, so each request gets a new one. One waits, with the rules read.
    static func session() -> LanguageModelSession {
        asked.sync { defer { next = nil }; return next ?? LanguageModelSession(instructions: rules) }
    }
    static func warm() {
        asked.sync {
            if next == nil { next = LanguageModelSession(instructions: rules) }
            next?.prewarm()
        }
    }

    static func schema(_ genres: [String]) throws -> GenerationSchema {
        func one(_ name: String, _ values: [String], _ about: String) -> DynamicGenerationSchema.Property {
            .init(name: name, description: about, schema: .init(name: name.capitalized, anyOf: values))
        }
        var parts: [DynamicGenerationSchema.Property] = [
            .init(name: "title", description: "short playlist name", schema: .init(type: String.self)),
            one("energy", ["any", "low", "medium", "high"], "how energetic the music should be"),
            one("tempo", ["any", "low", "medium", "high"], "how fast it should be"),
            one("tone", ["any", "low", "medium", "high"], "low is dark or sad, high is bright or happy"),
        ]
        if !genres.isEmpty {
            parts.append(.init(name: "genres", description: "genres that fit, best first",
                               schema: .init(arrayOf: .init(name: "Genre", anyOf: genres), maximumElements: 5)))
        }
        return try GenerationSchema(root: .init(name: "Settings", properties: parts), dependencies: [])
    }

    static func ask(_ request: String, _ genres: [String]) async throws -> String {
        // Newer SDKs call it `samplingMode` and warn. This name is in all of them.
        let options = GenerationOptions(sampling: .greedy, maximumResponseTokens: 200)
        let answer = try await session().respond(to: request, schema: schema(genres), options: options)
        let c = answer.content
        func plain(_ s: String) -> String { String(s.map { $0.isNewline || $0 == "\t" || $0 == "|" ? " " : $0 }.prefix(60)) }
        let chosen = genres.isEmpty ? [] : try c.value([String].self, forProperty: "genres")
        return try [plain(c.value(String.self, forProperty: "title")), c.value(String.self, forProperty: "energy"), c.value(String.self, forProperty: "tempo"),
                    c.value(String.self, forProperty: "tone"), chosen.joined(separator: "|")].joined(separator: "\t")
    }
}

@_cdecl("tunemind_model_state")
public func state() -> Int32 {
    guard #available(macOS 26.0, iOS 26.0, *) else { return 1 }
    switch SystemLanguageModel.default.availability {
    case .available: return 0
    case .unavailable(.appleIntelligenceNotEnabled): return 3
    case .unavailable(.modelNotReady): return 4
    case .unavailable: return 2
    }
}

@_cdecl("tunemind_model_warm")
public func warm() { if #available(macOS 26.0, iOS 26.0, *) { Model.warm() } }

public typealias Answer = @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>) -> Void

/// `to` is called once, from another thread: title, energy, tempo, tone and genres with tabs between, or "error" and why.
@_cdecl("tunemind_model_ask")
public func ask(_ request: UnsafePointer<CChar>, _ genres: UnsafePointer<CChar>, _ with: UnsafeMutableRawPointer?, _ to: @escaping Answer) {
    let words = String(String(cString: request).prefix(500))
    var seen = Set<String>()
    let kinds = String(cString: genres).split(separator: "\n").map { String($0.filter { $0 != "|" && $0 != "\t" }.prefix(40)) }.filter { !$0.isEmpty && seen.insert($0).inserted }
    nonisolated(unsafe) let back = with
    guard #available(macOS 26.0, iOS 26.0, *) else { to(back, "error\tThis system has no model"); return }
    Task.detached(priority: .userInitiated) {
        var text: String
        do { text = try await Model.ask(words, kinds) }
        catch { text = "error\t" + error.localizedDescription.replacingOccurrences(of: "\t", with: " ").replacingOccurrences(of: "\n", with: " ") }
        text.withCString { to(back, $0) }
        Model.warm()
    }
}
