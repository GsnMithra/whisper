import AppKit
import CoreText
import SwiftUI

/// A small TeX for the board: fractions, scripts, roots, accents, Greek, big operators with limits, matrices,
/// cases and stretchy brackets, set in STIX Two like a textbook. A formula comes out as outlines, so it's drawn,
/// revealed, saved and filmed exactly like the rest of the drawing. Words around $…$ math are set in the board's
/// own font.
enum CursorTeX {
    struct Layout {
        /// Every outline, with the formula's top left at the origin (y down).
        var path: Path
        var size: CGSize
    }

    // MARK: Spotting math

    /// Whether `string` should be typeset: it has $…$ math, a TeX command, braced scripts, or a formula-like
    /// script such as x_1, θ_t or e^-2 (but not a code name like env_step).
    static func looksLikeMath(_ string: String) -> Bool {
        if string.filter({ $0 == "$" }).count >= 2 { return true }
        if string.range(of: #"\\[A-Za-z]{2,}|\\[,;!{}|]"#, options: .regularExpression) != nil { return true }
        if string.range(of: #"[_^]\{"#, options: .regularExpression) != nil { return true }
        return string.range(of: #"(^|[^\p{L}\p{N}_])(\p{L}|\))(_|\^)([\p{L}\p{N}]{1,2}|[+\-−]?\p{N}+)(?![\p{L}\p{N}_])"#,
                            options: .regularExpression) != nil
    }

    // MARK: Laying out

    /// `string` set at `size` points (its words at `weight`), or nil if it has nothing to show.
    static func layout(_ string: String, size: CGFloat, weight: NSFont.Weight = .medium, align: String = "center") -> Layout? {
        let key = "\(size)|\(weight.rawValue)|\(align)|\(string)" as NSString
        if let cached = cache.object(forKey: key) { return cached.layout }
        var lines: [Box] = []
        for line in split(string) {
            var row: [Node] = []
            if line.explicit {
                for (index, part) in line.parts.enumerated() {
                    if index % 2 == 0 {
                        if !part.isEmpty { row.append(.text(part)) }
                    } else {
                        let math = Parser(tokens: tokenize(part), loose: false)
                        row.append(.row(math.parseAll()))
                    }
                }
            } else {
                row = Parser(tokens: tokenize(line.text), loose: true).parseAll()
            }
            let style = Style(size: size * mathScale, textSize: size, weight: weight, level: 0, bold: false)
            lines.append(Typesetter.row(row, style))
        }
        guard !lines.isEmpty, lines.contains(where: { $0.width > 0 }) else { return nil }
        // Lines stacked, aligned as the text is.
        let gap = size * 0.32
        var path = Path()
        var y: CGFloat = 0
        let width = lines.map(\.width).max() ?? 0
        for (index, line) in lines.enumerated() {
            if index > 0 { y += gap }
            y += line.ascent
            let x: CGFloat = switch align {
            case "left", "leading", "start": 0
            case "right", "trailing", "end": width - line.width
            default: (width - line.width) / 2
            }
            path.addPath(line.path, transform: CGAffineTransform(translationX: x, y: y))
            y += line.descent
        }
        let layout = Layout(path: path, size: CGSize(width: ceil(width), height: ceil(y)))
        cache.setObject(Cached(layout), forKey: key)
        return layout
    }

    /// Math is set a little larger than the words around it: STIX's letters are smaller than the board's font.
    private static let mathScale: CGFloat = 1.12

    private final class Cached {
        let layout: Layout
        init(_ layout: Layout) { self.layout = layout }
    }
    private static let cache: NSCache<NSString, Cached> = {
        let cache = NSCache<NSString, Cached>()
        cache.countLimit = 600
        return cache
    }()

    /// Lines (split at newlines and a top-level \\), each either explicit ($…$ math among words) or all math.
    private static func split(_ string: String) -> [(text: String, explicit: Bool, parts: [String])] {
        var lines: [String] = []
        for raw in string.components(separatedBy: "\n") {
            // A \\ outside any environment or braces starts a new line.
            var depth = 0, current = "", inEnvironment = 0
            let chars = Array(raw)
            var i = 0
            while i < chars.count {
                let c = chars[i]
                if c == "{" { depth += 1 }
                if c == "}" { depth -= 1 }
                if c == "\\", i + 1 < chars.count {
                    let rest = String(chars[i...].prefix(7))
                    if rest.hasPrefix("\\begin") { inEnvironment += 1 }
                    if rest.hasPrefix("\\end") { inEnvironment -= 1 }
                    if chars[i + 1] == "\\", depth == 0, inEnvironment == 0 {
                        lines.append(current)
                        current = ""
                        i += 2
                        continue
                    }
                }
                current.append(c)
                i += 1
            }
            lines.append(current)
        }
        return lines.map { line in
            let dollars = line.filter { $0 == "$" }.count
            guard dollars >= 2 else { return (line, false, []) }
            // $$…$$ reads as $…$; an unmatched last $ stays as a word.
            let parts = line.replacingOccurrences(of: "$$", with: "$").components(separatedBy: "$")
            return (line, true, parts.count % 2 == 1 ? parts : Array(parts.dropLast(2)) + [parts.suffix(2).joined(separator: "$")])
        }
    }

    // MARK: Tokens

    enum Token: Equatable {
        case command(String)
        case open, close, sup, sub, amp, prime
        case char(Character)
    }

    static func tokenize(_ string: String) -> [Token] {
        var tokens: [Token] = []
        let chars = Array(string)
        var i = 0
        while i < chars.count {
            let c = chars[i]
            switch c {
            case "\\":
                var j = i + 1
                var name = ""
                while j < chars.count, chars[j].isASCII, chars[j].isLetter { name.append(chars[j]); j += 1 }
                if name.isEmpty, j < chars.count {
                    name = String(chars[j])
                    j += 1
                } else if !name.isEmpty {
                    // As in TeX, spaces after a command's name only end the name.
                    while j < chars.count, chars[j] == " " { j += 1 }
                }
                tokens.append(.command(name))
                i = j
                continue
            case "{": tokens.append(.open)
            case "}": tokens.append(.close)
            case "^": tokens.append(.sup)
            case "_": tokens.append(.sub)
            case "&": tokens.append(.amp)
            case "'", "′": tokens.append(.prime)
            default: tokens.append(.char(c))
            }
            i += 1
        }
        return tokens
    }

    // MARK: Parsing

    enum Kind { case variable, upright, symbol, bigOp, function, word }
    enum Spacing { case ord, op, bin, rel, open, close, punct }
    enum Accent { case hat, bar, vec, dot, ddot, tilde, underline }
    enum Face { case bold, upright, italic, blackboard, calligraphic }

    indirect enum Node {
        case atom(String, Kind, Spacing, limits: Bool)
        case text(String)
        case row([Node])
        case scripts(Node, sub: Node?, sup: Node?)
        case frac(Node, Node, bar: Bool)
        case root(Node, index: Node?)
        case accent(Node, Accent, wide: Bool)
        case face(Node, Face)
        case fenced(String, Node, String)
        case grid([[Node]], left: String, right: String, leftAligned: Bool)
        case space(CGFloat)
        /// A typed space in a label read as math: kept next to words, dropped between symbols (as TeX would).
        case softSpace
        case boxed(Node)
        case over(Node, top: Node?, bottom: Node?)

        var spacing: Spacing {
            switch self {
            case .atom(_, _, let spacing, _): spacing
            case .scripts(let base, _, _): base.spacing
            case .face(let inner, _): inner.spacing
            case .fenced, .grid: .ord
            default: .ord
            }
        }
        var takesLimits: Bool {
            if case .atom(_, _, _, let limits) = self { return limits }
            return false
        }
    }

    final class Parser {
        let tokens: [Token]
        var index = 0
        /// Not inside $…$: spaces are kept as spaces (the whole label is being read as math).
        let loose: Bool

        init(tokens: [Token], loose: Bool) {
            self.tokens = tokens
            self.loose = loose
        }

        var peek: Token? { index < tokens.count ? tokens[index] : nil }

        func parseAll() -> [Node] {
            var nodes: [Node] = []
            while index < tokens.count {
                nodes += parseRow()
                if index < tokens.count { index += 1 } // a stray } or & at the top: skip it
            }
            return nodes
        }

        /// Items up to a closing brace, &, \\, \end or \right (not consumed).
        func parseRow() -> [Node] {
            var nodes: [Node] = []
            while let token = peek {
                switch token {
                case .close, .amp: return nodes
                case .command(let name) where ["\\", "end", "right", "cr"].contains(name): return nodes
                default: break
                }
                guard let atom = parseAtom() else { continue }
                nodes.append(parseScripts(atom))
            }
            return nodes
        }

        private func parseScripts(_ base: Node) -> Node {
            var sub: Node?, sup: Node?
            var primes = 0
            loop: while let token = peek {
                switch token {
                case .sup:
                    index += 1
                    sup = parseArgument(script: true)
                case .sub:
                    index += 1
                    sub = parseArgument(script: true)
                case .prime:
                    index += 1
                    primes += 1
                default: break loop
                }
            }
            if primes > 0 {
                let marks = Node.atom(String(repeating: "′", count: primes), .symbol, .ord, limits: false)
                sup = sup.map { .row([marks, $0]) } ?? marks
            }
            guard sub != nil || sup != nil else { return base }
            return .scripts(base, sub: sub, sup: sup)
        }

        /// A command's or a script's argument: a {group}, or one thing (in a script, a whole number or a signed one).
        func parseArgument(script: Bool = false) -> Node {
            while case .char(" ") = peek { index += 1 }
            guard let token = peek else { return .row([]) }
            switch token {
            case .open:
                index += 1
                let row = parseRow()
                if case .close = peek { index += 1 }
                return .row(row)
            case .char(let c) where script && (c.isNumber || ((c == "-" || c == "−" || c == "+") && nextIsDigit)):
                var number = ""
                if !c.isNumber { number = c == "+" ? "+" : "−"; index += 1 }
                while case .char(let d) = peek, d.isNumber || d == "." { number.append(d); index += 1 }
                return .atom(number, .upright, .ord, limits: false)
            default:
                return parseAtom() ?? .row([])
            }
        }

        private var nextIsDigit: Bool {
            guard index + 1 < tokens.count, case .char(let d) = tokens[index + 1] else { return false }
            return d.isNumber
        }

        func parseAtom() -> Node? {
            guard let token = peek else { return nil }
            index += 1
            switch token {
            case .open:
                let row = parseRow()
                if case .close = peek { index += 1 }
                return .row(row)
            case .close, .amp, .sup, .sub:
                return nil
            case .prime:
                return .atom("′", .symbol, .ord, limits: false)
            case .char(let c):
                return parseChar(c)
            case .command(let name):
                return parseCommand(name)
            }
        }

        private func parseChar(_ c: Character) -> Node? {
            if c == " " || c == "\t" {
                guard loose else { return nil }
                while case .char(" ") = peek { index += 1 }
                return .softSpace
            }
            if c.isNumber {
                var number = String(c)
                while case .char(let d) = peek, d.isNumber || (d == "." && nextIsDigit) { number.append(d); index += 1 }
                return .atom(number, .upright, .ord, limits: false)
            }
            if c.isLetter {
                // A run of three or more plain letters is a word (or a function name): set upright, not as variables.
                var word = String(c)
                var j = index
                while j < tokens.count, case .char(let d) = tokens[j], d.isLetter { word.append(d); j += 1 }
                if word.count >= 3 {
                    index = j
                    if CursorTeX.functions.contains(word) { return .atom(word, .function, .op, limits: CursorTeX.limitFunctions.contains(word)) }
                    return .text(word)
                }
                let upper = c.isUppercase && CursorTeX.greekUpper.values.contains(String(c))
                return .atom(String(c), upper ? .upright : .variable, .ord, limits: false)
            }
            if let (symbol, spacing) = CursorTeX.plainSymbols[c] {
                if CursorTeX.bigOperators.values.contains(where: { $0.0 == symbol }) {
                    return .atom(symbol, .bigOp, .op, limits: symbol != "∫" && symbol != "∮")
                }
                return .atom(symbol, .symbol, spacing, limits: false)
            }
            return .atom(String(c), .upright, .ord, limits: false)
        }

        private func parseCommand(_ name: String) -> Node? {
            switch name {
            case "frac", "dfrac", "tfrac", "cfrac":
                let top = parseArgument(), bottom = parseArgument()
                return .frac(top, bottom, bar: true)
            case "binom", "dbinom", "tbinom":
                let top = parseArgument(), bottom = parseArgument()
                return .fenced("(", .frac(top, bottom, bar: false), ")")
            case "sqrt":
                var degree: Node?
                if case .char("[") = peek {
                    index += 1
                    var inner: [Node] = []
                    while let token = peek, token != .char("]") {
                        guard let atom = parseAtom() else { continue }
                        inner.append(atom)
                    }
                    index += 1
                    degree = .row(inner)
                }
                return .root(parseArgument(), index: degree)
            case "hat", "widehat": return .accent(parseArgument(), .hat, wide: name == "widehat")
            case "bar", "overline": return .accent(parseArgument(), .bar, wide: name == "overline")
            case "vec", "overrightarrow": return .accent(parseArgument(), .vec, wide: name == "overrightarrow")
            case "dot": return .accent(parseArgument(), .dot, wide: false)
            case "ddot": return .accent(parseArgument(), .ddot, wide: false)
            case "tilde", "widetilde": return .accent(parseArgument(), .tilde, wide: name == "widetilde")
            case "underline": return .accent(parseArgument(), .underline, wide: true)
            case "mathbf", "boldsymbol", "bm", "textbf", "pmb": return .face(parseArgument(), .bold)
            case "mathrm", "rm", "mathsf", "mathtt", "operatorname", "textup":
                return .face(parseArgument(), .upright)
            case "mathit", "textit": return .face(parseArgument(), .italic)
            case "mathbb", "Bbb": return .face(parseArgument(), .blackboard)
            case "mathcal", "mathscr", "cal": return .face(parseArgument(), .calligraphic)
            case "text", "textrm", "mbox", "textnormal", "hbox", "textsf":
                return .text(rawGroup())
            case "left":
                let open = delimiter()
                let inner = parseRow()
                var close = "."
                if case .command("right") = peek {
                    index += 1
                    close = delimiter()
                }
                return .fenced(open, .row(inner), close)
            case "begin":
                return environment(rawGroup())
            case "overset", "stackrel":
                let top = parseArgument(), base = parseArgument()
                return .over(base, top: top, bottom: nil)
            case "underset":
                let bottom = parseArgument(), base = parseArgument()
                return .over(base, top: nil, bottom: bottom)
            case "boxed", "fbox": return .boxed(parseArgument())
            case "color", "textcolor":
                _ = rawGroup()
                return name == "textcolor" ? parseArgument() : nil
            case "displaystyle", "textstyle", "scriptstyle", "limits", "nolimits", "big", "Big", "bigg", "Bigg",
                 "bigl", "bigr", "Bigl", "Bigr", "biggl", "biggr", "nonumber", "notag", "label":
                if name == "label" { _ = rawGroup() }
                return nil
            case ",", "thinspace": return .space(0.17)
            case ":", ">", "medspace": return .space(0.22)
            case ";", "thickspace": return .space(0.28)
            case "!", "negthinspace": return .space(-0.17)
            case " ", "space": return .space(0.26)
            case "quad": return .space(1)
            case "qquad": return .space(2)
            case "enspace": return .space(0.5)
            case "{", "lbrace": return .atom("{", .upright, .open, limits: false)
            case "}", "rbrace": return .atom("}", .upright, .close, limits: false)
            case "%", "_", "&", "#", "$": return .atom(name, .upright, .ord, limits: false)
            case "|", "Vert": return .atom("‖", .symbol, .ord, limits: false)
            default: break
            }
            if let letter = CursorTeX.greekLower[name] { return .atom(letter, .variable, .ord, limits: false) }
            if let letter = CursorTeX.greekUpper[name] { return .atom(letter, .upright, .ord, limits: false) }
            if let (symbol, limits) = CursorTeX.bigOperators[name] { return .atom(symbol, .bigOp, .op, limits: limits) }
            if CursorTeX.functions.contains(name) {
                let shown = name == "argmax" ? "arg max" : name == "argmin" ? "arg min" : name
                return .atom(shown, .function, .op, limits: CursorTeX.limitFunctions.contains(name))
            }
            if let (symbol, spacing) = CursorTeX.symbols[name] { return .atom(symbol, .symbol, spacing, limits: false) }
            // Unknown: show its name rather than nothing.
            return .atom(name, .function, .ord, limits: false)
        }

        /// The delimiter after \left or \right.
        private func delimiter() -> String {
            guard let token = peek else { return "." }
            index += 1
            switch token {
            case .char(let c): return String(c)
            case .command(let name):
                switch name {
                case "{", "lbrace": return "{"
                case "}", "rbrace": return "}"
                case "langle": return "⟨"
                case "rangle": return "⟩"
                case "lvert", "rvert", "vert": return "|"
                case "lVert", "rVert", "Vert", "|": return "‖"
                case "lfloor": return "⌊"
                case "rfloor": return "⌋"
                case "lceil": return "⌈"
                case "rceil": return "⌉"
                default: return "."
                }
            default: return "."
            }
        }

        /// A {group} as the text it holds.
        func rawGroup() -> String {
            while case .char(" ") = peek { index += 1 }
            guard case .open = peek else {
                if case .char(let c) = peek { index += 1; return String(c) }
                return ""
            }
            index += 1
            var depth = 1, text = ""
            while let token = peek {
                index += 1
                switch token {
                case .open: depth += 1; text.append("{")
                case .close:
                    depth -= 1
                    if depth == 0 { return text }
                    text.append("}")
                case .char(let c): text.append(c)
                case .command(let name): text.append(name.count == 1 && !name.first!.isLetter ? name : "\\" + name)
                case .sup: text.append("^")
                case .sub: text.append("_")
                case .amp: text.append("&")
                case .prime: text.append("′")
                }
            }
            return text
        }

        private func environment(_ name: String) -> Node {
            if name == "array" || name == "tabular" { _ = rawGroup() }
            var rows: [[Node]] = []
            var cells: [Node] = []
            loop: while true {
                let cell = parseRow()
                cells.append(.row(cell))
                guard let token = peek else { break }
                index += 1
                switch token {
                case .amp: continue
                case .command("\\"), .command("cr"):
                    rows.append(cells)
                    cells = []
                case .command("end"):
                    _ = rawGroup()
                    break loop
                default: break loop
                }
            }
            if !(cells.count == 1 && isEmpty(cells[0])) || rows.isEmpty { rows.append(cells) }
            let (left, right): (String, String) = switch name {
            case "pmatrix": ("(", ")")
            case "bmatrix": ("[", "]")
            case "Bmatrix": ("{", "}")
            case "vmatrix": ("|", "|")
            case "Vmatrix": ("‖", "‖")
            case "cases", "dcases": ("{", ".")
            default: (".", ".")
            }
            return .grid(rows, left: left, right: right, leftAligned: name == "cases" || name == "dcases")
        }

        private func isEmpty(_ node: Node) -> Bool {
            if case .row(let items) = node { return items.isEmpty }
            return false
        }
    }

    // MARK: Boxes

    struct Style {
        var size: CGFloat
        /// The size words are set at (without the math scale).
        var textSize: CGFloat
        var weight: NSFont.Weight
        var level: Int
        var bold: Bool
        var face: Face?

        var script: Style {
            var next = self
            let factor: CGFloat = level == 0 ? 0.7 : 0.78
            next.size = max(7, size * factor)
            next.textSize = max(7, textSize * factor)
            next.level += 1
            return next
        }
        func scaled(_ factor: CGFloat) -> Style {
            var next = self
            next.size = max(7, size * factor)
            next.textSize = max(7, textSize * factor)
            return next
        }
        /// The height of the math axis (where fraction bars and the minus sign sit) above the baseline.
        var axis: CGFloat { size * 0.25 }
        var rule: CGFloat { max(0.9, size * 0.055) }
    }

    /// Something set: its outlines (origin at the left end of the baseline, y down) and its extent.
    struct Box {
        var width: CGFloat = 0
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        var path = Path()
        var italic = false

        mutating func append(_ box: Box, dx: CGFloat = 0, dy: CGFloat = 0) {
            path.addPath(box.path, transform: CGAffineTransform(translationX: width + dx, y: dy))
            ascent = max(ascent, box.ascent - dy)
            descent = max(descent, box.descent + dy)
            width += dx + box.width
        }
    }

    enum Typesetter {
        static func row(_ nodes: [Node], _ style: Style) -> Box {
            var box = Box()
            var previous: Spacing?
            for (index, node) in nodes.enumerated() {
                if case .space(let em) = node {
                    box.width += em * style.size
                    previous = nil
                    continue
                }
                if case .softSpace = node {
                    func isWord(_ node: Node?) -> Bool {
                        if case .text = node { return true }
                        return false
                    }
                    let before = index > 0 ? nodes[index - 1] : nil, after = index + 1 < nodes.count ? nodes[index + 1] : nil
                    if isWord(before) || isWord(after) {
                        box.width += style.textSize * 0.28
                        previous = nil
                    }
                    continue
                }
                var spacing = node.spacing
                // A + or − with nothing before it to act on is a sign.
                if spacing == .bin, previous == nil || [.bin, .rel, .open, .punct, .op].contains(previous!) { spacing = .ord }
                let gap = space(between: previous, and: spacing, style)
                let set = typeset(node, style)
                box.append(set, dx: gap)
                box.italic = set.italic
                previous = spacing
            }
            return box
        }

        private static func space(between a: Spacing?, and b: Spacing, _ style: Style) -> CGFloat {
            guard let a else { return 0 }
            let em = style.size, tight = style.level > 0
            if a == .rel || b == .rel { return (a == .rel && b == .rel) || tight ? 0 : em * 0.28 }
            if a == .bin || b == .bin { return tight ? 0 : em * 0.22 }
            if a == .punct { return em * 0.17 }
            if (a == .op && b == .ord) || (a == .ord && b == .op) || (a == .close && b == .op) { return em * 0.17 }
            return 0
        }

        static func typeset(_ node: Node, _ style: Style) -> Box {
            switch node {
            case .atom(let string, let kind, _, _):
                return atom(string, kind, style)
            case .text(let string):
                return glyphs(string, font: Hairline.nsFont(style.textSize, style.bold ? .bold : style.weight))
            case .row(let nodes):
                return row(nodes, style)
            case .space(let em):
                return Box(width: em * style.size)
            case .softSpace:
                return Box()
            case .face(let inner, let face):
                var next = style
                next.face = face
                if face == .bold { next.bold = true }
                return typeset(inner, next)
            case .scripts(let base, let sub, let sup):
                return scripts(base, sub: sub, sup: sup, style)
            case .frac(let top, let bottom, let bar):
                return fraction(top, bottom, bar: bar, style)
            case .root(let inner, let degree):
                return root(inner, degree: degree, style)
            case .accent(let inner, let accent, let wide):
                return accented(inner, accent, wide: wide, style)
            case .fenced(let open, let inner, let close):
                return fenced(open, typeset(inner, style), close, style)
            case .grid(let rows, let left, let right, let leftAligned):
                return grid(rows, left: left, right: right, leftAligned: leftAligned, style)
            case .boxed(let inner):
                var content = typeset(inner, style)
                let pad = style.size * 0.16
                let frame = CGRect(x: 0, y: -content.ascent - pad, width: content.width + pad * 2, height: content.ascent + content.descent + pad * 2)
                var box = Box(width: frame.width, ascent: content.ascent + pad + style.rule, descent: content.descent + pad + style.rule)
                box.path.addPath(Path(frame).strokedPath(StrokeStyle(lineWidth: style.rule)))
                content.path = content.path.offsetBy(dx: pad, dy: 0)
                box.path.addPath(content.path)
                return box
            case .over(let base, let top, let bottom):
                return stacked(typeset(base, style), top: top.map { typeset($0, style.script) },
                               bottom: bottom.map { typeset($0, style.script) }, style)
            }
        }

        // MARK: Glyphs

        static func atom(_ string: String, _ kind: Kind, _ style: Style) -> Box {
            var string = string
            if kind == .symbol, string == "-" { string = "−" }
            switch style.face {
            case .blackboard: string = mapped(string, CursorTeX.blackboard)
            case .calligraphic: string = mapped(string, CursorTeX.calligraphic)
            default: break
            }
            let font: NSFont
            // Letters are italic unless a face says otherwise (\mathbf is upright bold, like a vector).
            let slanted = style.face == nil || style.face == .italic
            switch (kind, style.face) {
            case (_, .blackboard), (_, .calligraphic):
                font = CursorTeX.mathFont(style.size)
            case (.variable, _):
                font = CursorTeX.textFont(style.size, italic: slanted, bold: style.bold)
            case (.bigOp, _):
                let big = CursorTeX.mathFont(style.size * (style.level == 0 ? 1.45 : 1.15))
                var box = glyphs(string, font: big)
                // Centered on the math axis.
                let shift = (box.ascent - box.descent) / 2 - style.axis
                box.path = box.path.offsetBy(dx: 0, dy: shift)
                box.ascent -= shift
                box.descent += shift
                return box
            case (.symbol, _):
                font = CursorTeX.mathFont(style.size)
            default:
                font = CursorTeX.textFont(style.size, italic: style.face == .italic, bold: style.bold)
            }
            var box = glyphs(string, font: font)
            box.italic = kind == .variable && slanted
            if box.italic { box.width += style.size * 0.03 }
            return box
        }

        private static func mapped(_ string: String, _ table: [Character: String]) -> String {
            string.map { table[$0] ?? String($0) }.joined()
        }

        /// A run of text in one font as outlines.
        static func glyphs(_ string: String, font: NSFont) -> Box {
            guard !string.isEmpty else { return Box() }
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: string, attributes: [.font: font]))
            var ascent: CGFloat = 0, descent: CGFloat = 0, leading: CGFloat = 0
            let width = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
            let path = CGMutablePath()
            for run in CTLineGetGlyphRuns(line) as? [CTRun] ?? [] {
                let attributes = CTRunGetAttributes(run) as NSDictionary
                let runFont = attributes[kCTFontAttributeName as String].map { $0 as! CTFont } ?? (font as CTFont)
                let count = CTRunGetGlyphCount(run)
                var glyphs = [CGGlyph](repeating: 0, count: count)
                var positions = [CGPoint](repeating: .zero, count: count)
                CTRunGetGlyphs(run, CFRange(), &glyphs)
                CTRunGetPositions(run, CFRange(), &positions)
                for index in 0..<count {
                    var transform = CGAffineTransform(translationX: positions[index].x, y: -positions[index].y).scaledBy(x: 1, y: -1)
                    if let glyph = CTFontCreatePathForGlyph(runFont, glyphs[index], &transform) { path.addPath(glyph) }
                }
            }
            let bounds = path.boundingBoxOfPath
            let x = font.xHeight
            return Box(width: width,
                       ascent: bounds.isNull ? x : max(-bounds.minY, x * 0.9),
                       descent: bounds.isNull ? 0 : max(bounds.maxY, 0),
                       path: Path(path))
        }

        // MARK: Structures

        static func scripts(_ baseNode: Node, sub: Node?, sup: Node?, _ style: Style) -> Box {
            let base = typeset(baseNode, style)
            let small = style.script
            let top = sup.map { typeset($0, small) }, bottom = sub.map { typeset($0, small) }
            if baseNode.takesLimits, style.level == 0 { return stacked(base, top: top, bottom: bottom, style) }
            var box = base
            let start = base.width
            var up = max(style.size * 0.38, base.ascent - style.size * 0.26)
            var down = max(style.size * 0.2, base.descent + style.size * 0.05)
            if let top { up = max(up, top.descent + style.size * 0.12) }
            if let bottom { down = max(down, bottom.ascent - style.size * 0.38) }
            if let top, let bottom {
                let gap = (up - top.descent) - (bottom.ascent - down)
                if gap < style.size * 0.14 { down += style.size * 0.14 - gap }
            }
            var width = start
            if let top {
                let x = start + (base.italic ? style.size * 0.05 : 0) + style.size * 0.02
                box.path.addPath(top.path, transform: CGAffineTransform(translationX: x, y: -up))
                box.ascent = max(box.ascent, up + top.ascent)
                width = max(width, x + top.width)
            }
            if let bottom {
                let x = start - (base.italic ? style.size * 0.03 : 0) + style.size * 0.02
                box.path.addPath(bottom.path, transform: CGAffineTransform(translationX: x, y: down))
                box.descent = max(box.descent, down + bottom.descent)
                width = max(width, x + bottom.width)
            }
            box.width = width + style.size * 0.04
            box.italic = false
            return box
        }

        /// Limits over and under a big operator (or a \lim), or \overset and \underset.
        static func stacked(_ base: Box, top: Box?, bottom: Box?, _ style: Style) -> Box {
            let width = max(base.width, top?.width ?? 0, bottom?.width ?? 0)
            var box = Box(width: width, ascent: base.ascent, descent: base.descent)
            box.path.addPath(base.path, transform: CGAffineTransform(translationX: (width - base.width) / 2, y: 0))
            let gap = style.size * 0.12
            if let top {
                let y = -(base.ascent + gap + top.descent)
                box.path.addPath(top.path, transform: CGAffineTransform(translationX: (width - top.width) / 2, y: y))
                box.ascent = base.ascent + gap + top.descent + top.ascent
            }
            if let bottom {
                let y = base.descent + gap + bottom.ascent
                box.path.addPath(bottom.path, transform: CGAffineTransform(translationX: (width - bottom.width) / 2, y: y))
                box.descent = base.descent + gap + bottom.ascent + bottom.descent
            }
            return box
        }

        static func fraction(_ topNode: Node, _ bottomNode: Node, bar: Bool, _ style: Style) -> Box {
            let inner = style.level == 0 ? style.scaled(0.9) : style.script
            let top = typeset(topNode, inner), bottom = typeset(bottomNode, inner)
            let pad = style.size * 0.12
            let width = max(top.width, bottom.width) + pad * 2
            let rule = style.rule
            let gap = style.size * (bar ? 0.16 : 0.24)
            let barY = -style.axis
            var box = Box(width: width + style.size * 0.08)
            let topBaseline = barY - rule / 2 - gap - top.descent
            let bottomBaseline = barY + rule / 2 + gap + bottom.ascent
            let x0 = style.size * 0.04
            box.path.addPath(top.path, transform: CGAffineTransform(translationX: x0 + (width - top.width) / 2, y: topBaseline))
            box.path.addPath(bottom.path, transform: CGAffineTransform(translationX: x0 + (width - bottom.width) / 2, y: bottomBaseline))
            if bar { box.path.addRect(CGRect(x: x0, y: barY - rule / 2, width: width, height: rule)) }
            box.ascent = -topBaseline + top.ascent
            box.descent = bottomBaseline + bottom.descent
            return box
        }

        static func root(_ innerNode: Node, degree: Node?, _ style: Style) -> Box {
            let content = typeset(innerNode, style)
            let rule = style.rule
            let top = -(max(content.ascent, style.size * 0.5) + style.size * 0.14)
            let bottom = max(content.descent, style.size * 0.05) + style.size * 0.06
            let height = bottom - top
            var indexBox: Box?
            var lead: CGFloat = 0
            if let degree {
                let set = typeset(degree, style.script.script)
                indexBox = set
                lead = max(0, set.width - style.size * 0.28)
            }
            let hook = style.size * 0.56
            var sign = Path()
            sign.move(to: CGPoint(x: lead, y: bottom - height * 0.38))
            sign.addLine(to: CGPoint(x: lead + style.size * 0.12, y: bottom - height * 0.46))
            sign.addLine(to: CGPoint(x: lead + style.size * 0.3, y: bottom))
            sign.addLine(to: CGPoint(x: lead + hook, y: top))
            sign.addLine(to: CGPoint(x: lead + hook + content.width + style.size * 0.14, y: top))
            var box = Box(width: lead + hook + content.width + style.size * 0.2, ascent: -top + rule, descent: bottom)
            box.path.addPath(sign.strokedPath(StrokeStyle(lineWidth: rule, lineCap: .round, lineJoin: .round)))
            box.path.addPath(content.path, transform: CGAffineTransform(translationX: lead + hook + style.size * 0.07, y: 0))
            if let indexBox {
                let y = bottom - height * 0.52 - indexBox.descent
                box.path.addPath(indexBox.path, transform: CGAffineTransform(translationX: max(0, lead + style.size * 0.26 - indexBox.width), y: y))
                box.ascent = max(box.ascent, -y + indexBox.ascent)
            }
            return box
        }

        static func accented(_ innerNode: Node, _ accent: Accent, wide: Bool, _ style: Style) -> Box {
            var box = typeset(innerNode, style)
            let rule = style.rule
            let skew = box.italic ? style.size * 0.07 : 0
            let span = wide || box.width > style.size * 0.9 ? box.width : min(max(box.width, style.size * 0.42), style.size * 0.55)
            let center = box.width / 2 + skew
            let above = -(max(box.ascent, style.size * 0.45) + style.size * 0.1)
            var mark = Path()
            var stroke = true
            var rise = style.size * 0.18
            switch accent {
            case .hat:
                mark.move(to: CGPoint(x: center - span / 2, y: above))
                mark.addLine(to: CGPoint(x: center, y: above - style.size * 0.16))
                mark.addLine(to: CGPoint(x: center + span / 2, y: above))
            case .bar:
                let half = wide ? box.width / 2 : span * 0.42
                mark.move(to: CGPoint(x: center - half, y: above - style.size * 0.04))
                mark.addLine(to: CGPoint(x: center + half, y: above - style.size * 0.04))
                rise = style.size * 0.1
            case .vec:
                let half = wide ? box.width / 2 : span * 0.48
                let y = above - style.size * 0.08
                mark.move(to: CGPoint(x: center - half, y: y))
                mark.addLine(to: CGPoint(x: center + half, y: y))
                mark.move(to: CGPoint(x: center + half - style.size * 0.14, y: y - style.size * 0.09))
                mark.addLine(to: CGPoint(x: center + half, y: y))
                mark.addLine(to: CGPoint(x: center + half - style.size * 0.14, y: y + style.size * 0.09))
            case .dot, .ddot:
                stroke = false
                let r = style.size * 0.055
                let xs = accent == .dot ? [center] : [center - style.size * 0.11, center + style.size * 0.11]
                for x in xs { mark.addEllipse(in: CGRect(x: x - r, y: above - style.size * 0.06 - r, width: r * 2, height: r * 2)) }
                rise = style.size * 0.12
            case .tilde:
                let half = span / 2, y = above - style.size * 0.08
                mark.move(to: CGPoint(x: center - half, y: y + style.size * 0.03))
                mark.addCurve(to: CGPoint(x: center + half, y: y - style.size * 0.03),
                              control1: CGPoint(x: center - half * 0.2, y: y - style.size * 0.16),
                              control2: CGPoint(x: center + half * 0.2, y: y + style.size * 0.16))
            case .underline:
                let y = box.descent + style.size * 0.1
                mark.move(to: CGPoint(x: 0, y: y))
                mark.addLine(to: CGPoint(x: box.width, y: y))
                box.path.addPath(mark.strokedPath(StrokeStyle(lineWidth: rule, lineCap: .round)))
                box.descent = y + rule
                return box
            }
            box.path.addPath(stroke ? mark.strokedPath(StrokeStyle(lineWidth: rule, lineCap: .round, lineJoin: .round)) : mark)
            box.ascent = max(box.ascent, -above + rise)
            return box
        }

        /// Content between delimiters that grow to its height.
        static func fenced(_ open: String, _ content: Box, _ close: String, _ style: Style) -> Box {
            let natural = style.size * 0.78
            let half = max(content.ascent - style.axis, content.descent + style.axis, natural / 2) + style.size * 0.08
            var box = Box()
            let left = delimiter(open, center: -style.axis, half: half, style)
            box.append(left)
            box.append(content, dx: open == "." ? 0 : style.size * 0.06)
            let right = delimiter(close, center: -style.axis, half: half, style)
            box.append(right, dx: close == "." ? 0 : style.size * 0.06)
            box.ascent = max(box.ascent, content.ascent)
            box.descent = max(box.descent, content.descent)
            return box
        }

        /// A bracket of the given half-height around the axis, drawn as a stroke so it can be any height.
        static func delimiter(_ kind: String, center: CGFloat, half: CGFloat, _ style: Style) -> Box {
            guard kind != "." else { return Box() }
            let tall = half > style.size * 0.62
            if !tall {
                // Ordinary height: the font's own glyph reads best.
                return glyphs(kind, font: CursorTeX.mathFont(style.size))
            }
            let top = center - half, bottom = center + half, mid = center
            let w: CGFloat = switch kind {
            case "(", ")": max(style.size * 0.3, min(style.size * 0.5, half * 0.22))
            case "{", "}": style.size * 0.4
            case "⟨", "⟩": style.size * 0.32
            case "|", "‖": style.size * (kind == "|" ? 0.2 : 0.32)
            default: style.size * 0.3
            }
            var path = Path()
            let pad = style.size * 0.06
            let x0 = pad, x1 = pad + w
            switch kind {
            case "(":
                path.move(to: CGPoint(x: x1, y: top))
                path.addQuadCurve(to: CGPoint(x: x1, y: bottom), control: CGPoint(x: x0 - w * 0.9, y: mid))
            case ")":
                path.move(to: CGPoint(x: x0, y: top))
                path.addQuadCurve(to: CGPoint(x: x0, y: bottom), control: CGPoint(x: x1 + w * 0.9, y: mid))
            case "[", "⌊", "⌈":
                path.move(to: CGPoint(x: x1, y: top))
                if kind != "⌊" { path.addLine(to: CGPoint(x: x0, y: top)) } else { path.move(to: CGPoint(x: x0, y: top)) }
                path.addLine(to: CGPoint(x: x0, y: bottom))
                if kind != "⌈" { path.addLine(to: CGPoint(x: x1, y: bottom)) }
            case "]", "⌋", "⌉":
                path.move(to: CGPoint(x: x0, y: top))
                if kind != "⌋" { path.addLine(to: CGPoint(x: x1, y: top)) } else { path.move(to: CGPoint(x: x1, y: top)) }
                path.addLine(to: CGPoint(x: x1, y: bottom))
                if kind != "⌉" { path.addLine(to: CGPoint(x: x0, y: bottom)) }
            case "{":
                let m = (x0 + x1) / 2
                path.move(to: CGPoint(x: x1, y: top))
                path.addQuadCurve(to: CGPoint(x: m, y: top + half * 0.14), control: CGPoint(x: m, y: top))
                path.addLine(to: CGPoint(x: m, y: mid - half * 0.12))
                path.addQuadCurve(to: CGPoint(x: x0, y: mid), control: CGPoint(x: m, y: mid))
                path.addQuadCurve(to: CGPoint(x: m, y: mid + half * 0.12), control: CGPoint(x: m, y: mid))
                path.addLine(to: CGPoint(x: m, y: bottom - half * 0.14))
                path.addQuadCurve(to: CGPoint(x: x1, y: bottom), control: CGPoint(x: m, y: bottom))
            case "}":
                let m = (x0 + x1) / 2
                path.move(to: CGPoint(x: x0, y: top))
                path.addQuadCurve(to: CGPoint(x: m, y: top + half * 0.14), control: CGPoint(x: m, y: top))
                path.addLine(to: CGPoint(x: m, y: mid - half * 0.12))
                path.addQuadCurve(to: CGPoint(x: x1, y: mid), control: CGPoint(x: m, y: mid))
                path.addQuadCurve(to: CGPoint(x: m, y: mid + half * 0.12), control: CGPoint(x: m, y: mid))
                path.addLine(to: CGPoint(x: m, y: bottom - half * 0.14))
                path.addQuadCurve(to: CGPoint(x: x0, y: bottom), control: CGPoint(x: m, y: bottom))
            case "⟨":
                path.move(to: CGPoint(x: x1, y: top))
                path.addLine(to: CGPoint(x: x0, y: mid))
                path.addLine(to: CGPoint(x: x1, y: bottom))
            case "⟩":
                path.move(to: CGPoint(x: x0, y: top))
                path.addLine(to: CGPoint(x: x1, y: mid))
                path.addLine(to: CGPoint(x: x0, y: bottom))
            case "‖":
                path.move(to: CGPoint(x: x0 + w * 0.2, y: top))
                path.addLine(to: CGPoint(x: x0 + w * 0.2, y: bottom))
                path.move(to: CGPoint(x: x1 - w * 0.2, y: top))
                path.addLine(to: CGPoint(x: x1 - w * 0.2, y: bottom))
            default: // |, or anything else
                path.move(to: CGPoint(x: (x0 + x1) / 2, y: top))
                path.addLine(to: CGPoint(x: (x0 + x1) / 2, y: bottom))
            }
            var box = Box(width: x1 + pad, ascent: -top + style.rule, descent: bottom + style.rule)
            box.path = path.strokedPath(StrokeStyle(lineWidth: style.rule * 1.1, lineCap: .round, lineJoin: .round))
            return box
        }

        static func grid(_ rows: [[Node]], left: String, right: String, leftAligned: Bool, _ style: Style) -> Box {
            let cells = rows.map { $0.map { typeset($0, style) } }
            let columns = cells.map(\.count).max() ?? 0
            guard columns > 0 else { return Box() }
            var widths = [CGFloat](repeating: 0, count: columns)
            for row in cells { for (index, cell) in row.enumerated() { widths[index] = max(widths[index], cell.width) } }
            let rowGap = style.size * 0.38, columnGap = style.size * (leftAligned ? 1.0 : 0.85)
            let heights = cells.map { row in (row.map(\.ascent).max() ?? style.size * 0.7, row.map(\.descent).max() ?? 0) }
            let total = heights.reduce(0) { $0 + $1.0 + $1.1 } + rowGap * CGFloat(max(0, heights.count - 1))
            var content = Box()
            content.width = widths.reduce(0, +) + columnGap * CGFloat(columns - 1)
            // Centered on the math axis.
            var y = -style.axis - total / 2
            for (rowIndex, row) in cells.enumerated() {
                y += heights[rowIndex].0
                var x: CGFloat = 0
                for (index, cell) in row.enumerated() {
                    let offset = leftAligned ? 0 : (widths[index] - cell.width) / 2
                    content.path.addPath(cell.path, transform: CGAffineTransform(translationX: x + offset, y: y))
                    x += widths[index] + columnGap
                }
                y += heights[rowIndex].1 + rowGap
            }
            content.ascent = style.axis + total / 2
            content.descent = max(0, total / 2 - style.axis)
            guard left != "." || right != "." else { return content }
            return fenced(left, content, right, style)
        }
    }

    // MARK: Fonts

    static func textFont(_ size: CGFloat, italic: Bool, bold: Bool) -> NSFont {
        let name = switch (italic, bold) {
        case (true, true): "STIXTwoText-Italic_Bold-Italic"
        case (true, false): "STIXTwoText-Italic_Medium-Italic"
        case (false, true): "STIXTwoText_Bold"
        case (false, false): "STIXTwoText_Medium"
        }
        if let font = NSFont(name: name, size: size) { return font }
        let fallback = NSFont(name: "Times New Roman", size: size) ?? .systemFont(ofSize: size)
        return italic ? NSFontManager.shared.convert(fallback, toHaveTrait: .italicFontMask) : fallback
    }

    static func mathFont(_ size: CGFloat) -> NSFont {
        NSFont(name: "STIXTwoMath-Regular", size: size) ?? textFont(size, italic: false, bold: false)
    }

    // MARK: Tables

    static let greekLower: [String: String] = [
        "alpha": "α", "beta": "β", "gamma": "γ", "delta": "δ", "epsilon": "ϵ", "varepsilon": "ε", "zeta": "ζ", "eta": "η",
        "theta": "θ", "vartheta": "ϑ", "iota": "ι", "kappa": "κ", "lambda": "λ", "mu": "μ", "nu": "ν", "xi": "ξ",
        "omicron": "ο", "pi": "π", "varpi": "ϖ", "rho": "ρ", "varrho": "ϱ", "sigma": "σ", "varsigma": "ς", "tau": "τ",
        "upsilon": "υ", "phi": "ϕ", "varphi": "φ", "chi": "χ", "psi": "ψ", "omega": "ω", "ell": "ℓ",
    ]
    static let greekUpper: [String: String] = [
        "Gamma": "Γ", "Delta": "Δ", "Theta": "Θ", "Lambda": "Λ", "Xi": "Ξ", "Pi": "Π", "Sigma": "Σ", "Upsilon": "Υ",
        "Phi": "Φ", "Psi": "Ψ", "Omega": "Ω",
    ]
    static let bigOperators: [String: (String, Bool)] = [
        "sum": ("∑", true), "prod": ("∏", true), "coprod": ("∐", true), "bigcup": ("⋃", true), "bigcap": ("⋂", true),
        "bigoplus": ("⨁", true), "bigotimes": ("⨂", true), "bigvee": ("⋁", true), "bigwedge": ("⋀", true),
        "int": ("∫", false), "iint": ("∬", false), "iiint": ("∭", false), "oint": ("∮", false),
    ]
    static let functions: Set<String> = [
        "sin", "cos", "tan", "cot", "sec", "csc", "arcsin", "arccos", "arctan", "atan2", "sinh", "cosh", "tanh", "log",
        "ln", "lg", "exp", "deg", "dim", "ker", "hom", "arg", "gcd", "mod", "bmod", "det", "lim", "limsup", "liminf",
        "max", "min", "sup", "inf", "argmax", "argmin", "Pr", "tr", "rank", "diag", "sgn", "softmax", "relu", "var", "cov",
    ]
    static let limitFunctions: Set<String> = ["lim", "limsup", "liminf", "max", "min", "sup", "inf", "argmax", "argmin", "Pr", "det"]
    static let symbols: [String: (String, Spacing)] = [
        "cdot": ("·", .bin), "times": ("×", .bin), "div": ("÷", .bin), "pm": ("±", .bin), "mp": ("∓", .bin),
        "ast": ("∗", .bin), "star": ("⋆", .bin), "circ": ("∘", .bin), "bullet": ("∙", .bin), "oplus": ("⊕", .bin),
        "otimes": ("⊗", .bin), "odot": ("⊙", .bin), "cup": ("∪", .bin), "cap": ("∩", .bin), "setminus": ("∖", .bin),
        "wedge": ("∧", .bin), "land": ("∧", .bin), "vee": ("∨", .bin), "lor": ("∨", .bin),
        "leq": ("≤", .rel), "le": ("≤", .rel), "geq": ("≥", .rel), "ge": ("≥", .rel), "neq": ("≠", .rel), "ne": ("≠", .rel),
        "approx": ("≈", .rel), "equiv": ("≡", .rel), "sim": ("∼", .rel), "simeq": ("≃", .rel), "cong": ("≅", .rel),
        "propto": ("∝", .rel), "ll": ("≪", .rel), "gg": ("≫", .rel), "to": ("→", .rel), "rightarrow": ("→", .rel),
        "leftarrow": ("←", .rel), "gets": ("←", .rel), "leftrightarrow": ("↔", .rel), "Rightarrow": ("⇒", .rel),
        "Leftarrow": ("⇐", .rel), "Leftrightarrow": ("⇔", .rel), "implies": ("⟹", .rel), "iff": ("⟺", .rel),
        "mapsto": ("↦", .rel), "longrightarrow": ("⟶", .rel), "uparrow": ("↑", .rel), "downarrow": ("↓", .rel),
        "in": ("∈", .rel), "notin": ("∉", .rel), "ni": ("∋", .rel), "subset": ("⊂", .rel), "subseteq": ("⊆", .rel),
        "supset": ("⊃", .rel), "supseteq": ("⊇", .rel), "perp": ("⊥", .rel), "parallel": ("∥", .rel), "mid": ("∣", .rel),
        "coloneqq": ("≔", .rel), "triangleq": ("≜", .rel), "doteq": ("≐", .rel), "models": ("⊨", .rel), "vdash": ("⊢", .rel),
        "infty": ("∞", .ord), "partial": ("∂", .ord), "nabla": ("∇", .ord), "forall": ("∀", .ord), "exists": ("∃", .ord),
        "neg": ("¬", .ord), "lnot": ("¬", .ord), "emptyset": ("∅", .ord), "varnothing": ("∅", .ord), "angle": ("∠", .ord),
        "triangle": ("△", .ord), "square": ("□", .ord), "top": ("⊤", .ord), "bot": ("⊥", .ord), "hbar": ("ℏ", .ord),
        "Re": ("ℜ", .ord), "Im": ("ℑ", .ord), "aleph": ("ℵ", .ord), "prime": ("′", .ord), "degree": ("°", .ord),
        "ldots": ("…", .ord), "dots": ("…", .ord), "cdots": ("⋯", .ord), "vdots": ("⋮", .ord), "ddots": ("⋱", .ord),
        "langle": ("⟨", .open), "rangle": ("⟩", .close), "lfloor": ("⌊", .open), "rfloor": ("⌋", .close),
        "lceil": ("⌈", .open), "rceil": ("⌉", .close), "vert": ("|", .ord), "lvert": ("|", .open), "rvert": ("|", .close),
        "checkmark": ("✓", .ord), "dagger": ("†", .ord), "S": ("§", .ord), "colon": (":", .punct),
    ]
    /// Characters typed as they are, and how they space.
    static let plainSymbols: [Character: (String, Spacing)] = [
        "+": ("+", .bin), "-": ("−", .bin), "−": ("−", .bin), "*": ("∗", .bin), "·": ("·", .bin), "×": ("×", .bin),
        "±": ("±", .bin), "÷": ("÷", .bin), "=": ("=", .rel), "<": ("<", .rel), ">": (">", .rel), "≤": ("≤", .rel),
        "≥": ("≥", .rel), "≠": ("≠", .rel), "≈": ("≈", .rel), "→": ("→", .rel), "←": ("←", .rel), "⇒": ("⇒", .rel),
        "∈": ("∈", .rel), "∝": ("∝", .rel), "~": ("∼", .rel), "≡": ("≡", .rel), ":": (":", .rel),
        "(": ("(", .open), "[": ("[", .open), ")": (")", .close), "]": ("]", .close), "!": ("!", .close),
        ",": (",", .punct), ";": (";", .punct), "|": ("|", .ord), "/": ("/", .ord), "∞": ("∞", .ord), "∂": ("∂", .ord),
        "∇": ("∇", .ord), "∑": ("∑", .op), "∏": ("∏", .op), "∫": ("∫", .op), "∮": ("∮", .op), "°": ("°", .ord),
    ]
    static let blackboard: [Character: String] = [
        "R": "ℝ", "N": "ℕ", "Z": "ℤ", "Q": "ℚ", "C": "ℂ", "P": "ℙ", "H": "ℍ", "E": "𝔼", "A": "𝔸", "B": "𝔹", "D": "𝔻",
        "F": "𝔽", "G": "𝔾", "I": "𝕀", "J": "𝕁", "K": "𝕂", "L": "𝕃", "M": "𝕄", "O": "𝕆", "S": "𝕊", "T": "𝕋", "U": "𝕌",
        "V": "𝕍", "W": "𝕎", "X": "𝕏", "Y": "𝕐", "1": "𝟙",
    ]
    static let calligraphic: [Character: String] = [
        "A": "𝒜", "B": "ℬ", "C": "𝒞", "D": "𝒟", "E": "ℰ", "F": "ℱ", "G": "𝒢", "H": "ℋ", "I": "ℐ", "J": "𝒥", "K": "𝒦",
        "L": "ℒ", "M": "ℳ", "N": "𝒩", "O": "𝒪", "P": "𝒫", "Q": "𝒬", "R": "ℛ", "S": "𝒮", "T": "𝒯", "U": "𝒰", "V": "𝒱",
        "W": "𝒲", "X": "𝒳", "Y": "𝒴", "Z": "𝒵",
    ]
}
