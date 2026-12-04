import Foundation

/// Turns spoken layout and punctuation commands ("new paragraph", "comma", "bullet point"…) into text with
/// exact rules, before any language model sees the transcript. Rules never miss a command and cost nothing;
/// the model is left with the judgment calls (fillers, corrections, numbers, lists).
enum SpokenCommands {
    private struct Rule {
        let regex: NSRegularExpression
        let replacement: String
        init(_ pattern: String, _ replacement: String) {
            regex = try! NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
            self.replacement = replacement
        }
    }

    // Speech recognizers often put commas or periods around a spoken command ("Sarah, new paragraph, thanks"),
    // so each rule also swallows that stray punctuation. A period *before* a layout command is kept: it
    // usually ends a real sentence.
    private static let rules: [Rule] = [
        Rule(#"[ \t,]*\b(?:new|next) paragraph\b[ \t,.]*"#, "\n\n"),
        Rule(#"[ \t,]*\b(?:new|next) line\b[ \t,.]*|[ \t,]*\bnewline\b[ \t,.]*"#, "\n"),
        Rule(#"[ \t,]*\bbullet[ \t,.]*point\b[ \t,.:]*"#, "\n- "),
        Rule(#"[ \t,]*\bquestion mark\b[ \t,.?]*"#, "? "),
        Rule(#"[ \t,]*\bexclamation (?:point|mark)\b[ \t,.!]*"#, "! "),
        Rule(#"[ \t,]*\bfull stop\b[ \t,.]*"#, ". "),
        Rule(#"[ \t,]*\bperiod\b[ \t,.]*(?=$|\n)"#, "."),           // only at the end of a line: "trial period" stays
        Rule(#"[ \t,]*\bsemi[ -]?colon\b[ \t,.;]*"#, "; "),
        Rule(#"[ \t,]*\bcolon\b[ \t,.:]*"#, ": "),
        Rule(#"[ \t,]*\bcomma\b[ \t,.]*"#, ", "),
    ]

    private static let cleanups: [Rule] = [
        Rule(#"[ \t]+([,.;:?!])"#, "$1"),          // no space before punctuation
        Rule(#"([,;:])[ \t]*([.?!])"#, "$2"),       // ", ." → "."
        Rule(#"([.?!])[ \t]*[,.]"#, "$1"),          // ". ," → "."
        Rule(#"[ \t]+\n"#, "\n"),                   // no trailing spaces on a line
        Rule(#"\n[ \t]+(?!- )"#, "\n"),
        Rule(#":\n\n- "#, ":\n- "),                 // a list right after its lead-in
        Rule(#"\n{3,}"#, "\n\n"),
        Rule(#"[ \t]{2,}"#, " "),
        Rule(#"(?m)^(- [^\n.?!]{1,40})\.$"#, "$1"), // short bullet items get no final period
    ]

    /// True when the text contains a command these rules handle.
    static func containsCommand(_ text: String) -> Bool {
        let range = NSRange(text.startIndex..., in: text)
        return rules.contains { $0.regex.firstMatch(in: text, range: range) != nil }
    }

    static func apply(_ text: String) -> String {
        guard containsCommand(text) else { return text }
        var result = text
        for rule in rules + cleanups {
            result = rule.regex.stringByReplacingMatches(in: result, range: NSRange(result.startIndex..., in: result),
                                                         withTemplate: rule.replacement)
        }
        return capitalizeSentenceStarts(result).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Capitalizes the first letter after a line break, a list marker or a sentence end ("." "?" "!" followed by
    /// a space). A period inside a token, as in "jane.doe@x.com" or "2.5", doesn't count.
    private static func capitalizeSentenceStarts(_ text: String) -> String {
        var output = ""
        var capitalizeNext = true
        var afterSentenceMark = false
        for character in text {
            if afterSentenceMark {
                afterSentenceMark = false
                if character.isWhitespace { capitalizeNext = true }
            }
            if capitalizeNext, character.isLetter {
                output.append(contentsOf: character.uppercased())
                capitalizeNext = false
                continue
            }
            output.append(character)
            if character == "\n" {
                capitalizeNext = true
            } else if ".?!".contains(character) {
                afterSentenceMark = true
            } else if !character.isWhitespace && character != "-" && character != "\"" {
                capitalizeNext = false
            }
        }
        return output
    }
}
