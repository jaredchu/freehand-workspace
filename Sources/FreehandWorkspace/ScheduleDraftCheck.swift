import CryptoKit
import Foundation
import ScheduleBridge

/// Compatibility check for the opt-in encrypted Preview fixture, bound to one immutable review.
struct ScheduleDraftCheck {
    struct Request: Codable {
        let project: String
        let toml: String
        let content: String
        let clock: Int
    }

    private struct Effective: Codable, Equatable {
        let project, id, kind, at, zone, digest: String
        let enabled: Bool
        let weekdays: [String]
        let grace, timeout: Int
        let slots: [Int]
        let model, effort: String?
        let reads: [String]?
        let script: String?
        let allowScript: Bool?
    }

    enum Failure: Error { case invalid, tooLarge, mismatch }
    private(set) var matched = false
    let reviewID: UUID
    let toml: String
    let input: Data
    private let expected: Effective

    init(_ review: ScheduleDraftBook.Review) throws {
        let draft = review.proposed
        guard review.editor.current, draft.errors.isEmpty, let grace = Int(draft.grace), let timeout = Int(draft.timeout) else {
            throw Failure.invalid
        }
        reviewID = review.id
        let days = ScheduleDraft.days.filter(draft.weekdays.contains).map { $0.lowercased() }
        let reads = ScheduleDraft.documents.filter(draft.reads.contains)
        // Only validated ASCII identifiers, times and fixed choices enter TOML. Never interpolate
        // free text (name, prompt, script contents). Project and filenames are fictional.
        func array(_ values: [String]) -> String { "[" + values.map { "\"\($0)\"" }.joined(separator: ", ") + "]" }
        let common = """
        id = "\(draft.id)"
        enabled = false
        at = "\(draft.at)"
        weekdays = \(array(days))
        timeout_seconds = \(timeout)
        """
        let agent = draft.kind == .agent
        if agent {
            toml = """
            timezone = "\(draft.zone)"
            catch_up_minutes = \(grace)

            [[jobs]]
            \(common)
            mode = "agent"
            working_directory = "."
            prompt_file = "prompt.md"
            model = "\(draft.model)"
            effort = "\(draft.effort)"
            read_files = \(array(reads))
            """
        } else {
            toml = """
            timezone = "\(draft.zone)"
            grace_minutes = \(grace)
            \(common)
            allow_script = false
            script = "/__workspace_sample__/\(draft.project)/\(draft.script.file)"
            sha256 = "\(draft.script.digest)"
            """
        }
        let content = agent ? draft.prompt : draft.script.source
        let digest = SHA256.hash(data: Data(content.utf8)).map { String(format: "%02x", $0) }.joined()
        expected = Effective(project: draft.project, id: draft.id, kind: agent ? "agent" : "script",
                             at: draft.at, zone: draft.zone, digest: digest, enabled: false, weekdays: days,
                             grace: grace, timeout: timeout, slots: review.slots.map { Int($0.timeIntervalSince1970) },
                             model: agent ? draft.model : nil, effort: agent ? draft.effort : nil,
                             reads: agent ? reads : nil, script: agent ? nil : draft.script.rawValue,
                             allowScript: agent ? nil : false)
        input = try JSONEncoder().encode(Request(project: draft.project, toml: toml, content: content,
                                                 clock: Int(review.clock.timeIntervalSince1970)))
        guard input.count <= 16384 else { throw Failure.tooLarge }
    }

    func verify(_ output: Data) throws {
        guard let actual = try? JSONDecoder().decode(Effective.self, from: output), actual == expected else {
            throw Failure.mismatch
        }
    }

    static var previewLibrary: String? {
        ScheduleCapture.isPreview ? ProcessInfo.processInfo.environment["WORKSPACE_PREVIEW_DRAFT_DIR"] : nil
    }

    static func validate(_ review: ScheduleDraftBook.Review,
                         engine: (Data) async throws -> Data = { try await ScheduleCapture.checkDraft($0) }) async throws -> Self {
        var check = try Self(review)
        try check.verify(try await engine(check.input))
        guard review.editor.current else { throw Failure.invalid }
        check.matched = true
        return check
    }
}
