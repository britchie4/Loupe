import Testing
@testable import LoupeFeature

/// Which agent messages count as a question for the person
struct AgentQuestionTests {

    @Test(arguments: [
        "Which blue, the accent or system blue?",
        "Partly done. Should it always be gray?",
        "Should I use the accent color? I left it as it was for now.",
        "**Which one?**",
        "(Did you mean the toolbar button?)",
        "Is this the page you meant, https://example.com/a?b=c?",
        "Should I rename it to \"Save changes?\"",
        "Which label do you prefer, “Save?” or “Keep?”",
        "Do you want `value?` or `value!`?",
        "Is it blue? or green, like the header",
        "Quel bleu ?",
        "どちらの青ですか？",
        "Before I start: can it be wider?\nThe sidebar is 200 points now.",
    ])
    func questionsAreRecognized(_ message: String) {
        #expect(AgentQuestion.isAsked(in: message))
    }

    @Test(arguments: [
        "Working on it.",
        "Renamed the alert to \"Save changes?\" in SaveSheet.swift.",
        "Renamed the alert to “Save changes?”",
        "Changed the title to 'Delete this note?' and don't expect other changes.",
        "The spec is at https://example.com/docs?page=2 and I followed it.",
        "See https://example.com/docs?page=2",
        "Switched to `value?.count` so an empty list is fine.",
        "Switched to value?.count so an empty list is fine.",
        "The title is now a String? so it can be empty.",
        "```\nlet a = b ? c : d?\n```\nThat's the change.",
        "When it closes, it asks \"Save changes?\"",
        "",
    ])
    func otherQuestionMarksAreNot(_ message: String) {
        #expect(!AgentQuestion.isAsked(in: message))
    }
}
