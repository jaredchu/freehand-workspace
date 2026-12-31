import Foundation

/// Invented journal-shaped records. No file URL, session adapter or generic transcript decoder.
struct ScheduleSampleEvent: Encodable {
    let kind: String
    var text: String? = nil
    var context_only = false
    var queued = false
    var truncated = false
    var metadata: String? = nil
    var attachments: [String]? = nil

    /// The picker accepts only complete, standalone prose. Don't recover a fragment from
    /// context-bearing or ambiguous records, or fall back to a caption, path or payload.
    func message(page: UUID, turn: Int, position: Int) -> ScheduleConversation.Message? {
        let role: ScheduleConversation.Message.Role
        switch kind {
        case "user": role = .request
        case "assistant": role = .reply
        default: return nil
        }
        guard !context_only, !truncated, attachments == nil, let text,
              text.utf8.count <= 65_536,
              text.range(of: "<context", options: .caseInsensitive) == nil,
              text.range(of: "</context", options: .caseInsensitive) == nil,
              !text.unicodeScalars.contains(where: { scalar in
                  // Reject the entire sample rather than silently changing joiners or variants.
                  scalar.properties.isDefaultIgnorableCodePoint || scalar.properties.generalCategory == .format ||
                      (scalar.properties.generalCategory == .control && ![9, 10, 13].contains(scalar.value))
              }) else { return nil }
        let visible = ScheduleDraft.normalizedPrompt(text)
        guard !visible.isEmpty else { return nil }
        return .init(id: .init(page: page, turn: turn, position: position), role: role, text: visible)
    }
}

extension Conversation {
    /// Deliberately interleave two assistant messages with non-message records in a single turn.
    func sampleEvents(at turn: Int) -> [ScheduleSampleEvent] {
        let request = ScheduleSampleEvent(kind: "user", text: request(at: turn))
        let reply = ScheduleSampleEvent(kind: "assistant", text: reply(at: turn))
        guard self == Self.releaseBuild else { return [request, reply] }
        return [
            .init(kind: "user", text: request.text, metadata: "HIDDEN-METADATA"),
            .init(kind: "user", text: "<context>HIDDEN-CONTEXT</context>"),
            .init(kind: "assistant", text: "HIDDEN-INTERNAL", context_only: true),
            .init(kind: "tool_call", text: "HIDDEN-ARGUMENTS"),
            .init(kind: "tool_result", text: "HIDDEN-OUTPUT"),
            .init(kind: "terminal", text: "HIDDEN-TERMINAL"),
            .init(kind: "assistant", text: "**Release notes**\n- Tóm tắt thay đổi."),
            .init(kind: "user", text: "HIDDEN-CAPTION", queued: true, attachments: ["HIDDEN-FILE.pdf"]),
            .init(kind: "image", text: "HIDDEN-IMAGE"),
            .init(kind: "reasoning", text: "HIDDEN-REASONING"),
            .init(kind: "assistant", text: "```swift\nlet ready = true\n```"),
            .init(kind: "metadata", text: "HIDDEN-PROJECT"),
            .init(kind: "unknown", text: "HIDDEN-UNKNOWN")
        ]
    }
}
