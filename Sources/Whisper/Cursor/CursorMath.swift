import Foundation

// The math behind Cursor's graphs: a small, safe expression language the model writes plots in, and the
// helpers that turn ranges into tick marks and numbers into labels. Expressions only ever do arithmetic.

/// A formula like `(x-1)/4`, `if(x<3, (x-1)/4, (5-x)/4)`, `1 <= x <= 3`, `normal(x, t, 0.5)` or `2x + sin(t)`.
/// Parsed once, evaluated many times in its variables: x (the plot's input), t (the animation's clock), n (which
/// copy of a repeated shape it is: 0, 1, 2…) and, in a formula over the plane (a field, a contour, a map), y.
final class CursorExpr {
    fileprivate indirect enum Node {
        case number(Double)
        case x, y, t, n
        /// A knob the user turns on the board (CursorKnobs).
        case knob(String)
        case negate(Node)
        case not(Node)
        case binary(Character, Node, Node)        // + - * / % ^
        case compare(String, Node, Node)          // < <= > >= == !=
        case and(Node, Node)
        case or(Node, Node)
        case choose(Node, Node, Node)             // condition ? a : b
        case call(String, [Node])
    }

    private let root: Node
    /// Whether it can change once drawn: it uses t (moves while an animation runs) or a knob (moves as it turns).
    let usesT: Bool
    /// Whether it uses t itself, the animation's clock.
    let usesClock: Bool
    /// Whether it uses n, so each copy of a repeated shape is drawn from it differently.
    let usesIndex: Bool

    private init(root: Node, usesT: Bool, usesClock: Bool, usesIndex: Bool) {
        self.root = root
        self.usesT = usesT
        self.usesClock = usesClock
        self.usesIndex = usesIndex
    }

    /// Parses `source`. With `function` set, any single unknown name (x₁, x0, u…) is taken to be the plot's
    /// input x, so the model can write a formula in its own variable. Returns nil for anything malformed.
    static func parse(_ source: String, function: Bool = false, plane: Bool = false) -> CursorExpr? {
        // The knobs on the board decide what a name means, so they're part of what a parse is remembered by.
        let key = (plane ? "p:" : function ? "f:" : "n:") + CursorKnobs.signature + "|" + source
        cacheLock.lock()
        if let cached = cache[key] { cacheLock.unlock(); return cached }
        cacheLock.unlock()
        guard source.count <= 2000, let tokens = CursorLexer.tokens(source) else { return nil }
        var parser = CursorParser(tokens: tokens, aliasUnknown: function && !plane, plane: plane)
        guard var root = parser.parse() else { return nil }
        // In a plot, n counts copies only beside x (x^n, a family of curves): alone (1/n) it's the plot's own variable.
        if function, !plane, parser.usesIndex, !parser.usesX {
            parser = CursorParser(tokens: tokens, aliasUnknown: true, indexed: false)
            guard let again = parser.parse() else { return nil }
            root = again
        }
        let expr = CursorExpr(root: root, usesT: parser.usesT, usesClock: parser.usesClock, usesIndex: parser.usesIndex)
        cacheLock.lock()
        if cache.count > 400 { cache.removeAll() }
        cache[key] = expr
        cacheLock.unlock()
        return expr
    }

    private nonisolated(unsafe) static var cache: [String: CursorExpr] = [:]
    private static let cacheLock = NSLock()

    func callAsFunction(x: Double = 0, y: Double = 0, t: Double = 0, n: Double = 0) -> Double {
        Self.evaluate(root, x, t, n, y)
    }

    private static func evaluate(_ node: Node, _ x: Double, _ t: Double, _ n: Double, _ y: Double) -> Double {
        switch node {
        case .number(let value): return value
        case .x: return x
        case .y: return y
        case .t: return t
        case .n: return n
        case .knob(let name): return CursorKnobs.value(name) ?? 0
        case .negate(let a): return -evaluate(a, x, t, n, y)
        case .not(let a): return evaluate(a, x, t, n, y) == 0 ? 1 : 0
        case .binary(let op, let a, let b):
            let l = evaluate(a, x, t, n, y), r = evaluate(b, x, t, n, y)
            switch op {
            case "+": return l + r
            case "-": return l - r
            case "*": return l * r
            case "/": return l / r
            case "%": return r == 0 ? .nan : l - r * (l / r).rounded(.down)
            default: return pow(l, r)
            }
        case .compare(let op, let a, let b):
            let l = evaluate(a, x, t, n, y), r = evaluate(b, x, t, n, y)
            let eps = 1e-9 * max(1, abs(l), abs(r))
            let result: Bool = switch op {
            case "<": l < r
            case "<=": l <= r + eps
            case ">": l > r
            case ">=": l + eps >= r
            case "==": abs(l - r) <= eps
            default: abs(l - r) > eps
            }
            return result ? 1 : 0
        case .and(let a, let b): return evaluate(a, x, t, n, y) != 0 && evaluate(b, x, t, n, y) != 0 ? 1 : 0
        case .or(let a, let b): return evaluate(a, x, t, n, y) != 0 || evaluate(b, x, t, n, y) != 0 ? 1 : 0
        case .choose(let c, let a, let b):
            let condition = evaluate(c, x, t, n, y)
            guard !condition.isNaN else { return .nan }
            return condition != 0 ? evaluate(a, x, t, n, y) : evaluate(b, x, t, n, y)
        case .call(let name, let args):
            if name == "if" { // lazy, so the branch not taken can't poison the result with NaN
                let condition = evaluate(args[0], x, t, n, y)
                guard !condition.isNaN else { return .nan }
                return condition != 0 ? evaluate(args[1], x, t, n, y) : (args.count > 2 ? evaluate(args[2], x, t, n, y) : 0)
            }
            let v = args.map { evaluate($0, x, t, n, y) }
            return CursorFunctions.apply(name, v)
        }
    }
}

/// The functions expressions can call, by name, with how many arguments each takes.
private enum CursorFunctions {
    static let arity: [String: ClosedRange<Int>] = [
        "sin": 1...1, "cos": 1...1, "tan": 1...1, "asin": 1...1, "acos": 1...1, "atan": 1...2, "atan2": 2...2,
        "sinh": 1...1, "cosh": 1...1, "tanh": 1...1, "exp": 1...1, "ln": 1...1, "log": 1...2, "log10": 1...1, "log2": 1...1,
        "sqrt": 1...1, "cbrt": 1...1, "abs": 1...1, "floor": 1...1, "ceil": 1...1, "round": 1...1, "sign": 1...1,
        "min": 1...16, "max": 1...16, "pow": 2...2, "hypot": 2...2, "mod": 2...2, "clamp": 3...3, "if": 2...3,
        "step": 1...1, "normal": 1...3, "uniform": 3...3, "box": 3...3, "lerp": 3...3, "sigmoid": 1...1,
        "rand": 1...2, "randn": 1...2,
    ]

    static let aliases: [String: String] = [
        "arcsin": "asin", "arccos": "acos", "arctan": "atan", "sgn": "sign", "where": "if", "ifelse": "if", "iif": "if",
        "heaviside": "step", "gauss": "normal", "gaussian": "normal", "rect": "box", "logistic": "sigmoid",
    ]

    static func apply(_ name: String, _ v: [Double]) -> Double {
        switch name {
        case "sin": return sin(v[0])
        case "cos": return cos(v[0])
        case "tan": return tan(v[0])
        case "asin": return asin(v[0])
        case "acos": return acos(v[0])
        case "atan": return v.count == 2 ? atan2(v[0], v[1]) : atan(v[0])
        case "atan2": return atan2(v[0], v[1])
        case "sinh": return sinh(v[0])
        case "cosh": return cosh(v[0])
        case "tanh": return tanh(v[0])
        case "exp": return exp(v[0])
        case "ln": return Foundation.log(v[0])
        case "log": return v.count == 2 ? Foundation.log(v[0]) / Foundation.log(v[1]) : Foundation.log(v[0])
        case "log10": return log10(v[0])
        case "log2": return log2(v[0])
        case "sqrt": return sqrt(v[0])
        case "cbrt": return cbrt(v[0])
        case "abs": return abs(v[0])
        case "floor": return floor(v[0])
        case "ceil": return ceil(v[0])
        case "round": return v[0].rounded()
        case "sign": return v[0] > 0 ? 1 : v[0] < 0 ? -1 : 0
        case "min": return v.min() ?? .nan
        case "max": return v.max() ?? .nan
        case "pow": return pow(v[0], v[1])
        case "hypot": return hypot(v[0], v[1])
        case "mod": return v[1] == 0 ? .nan : v[0] - v[1] * (v[0] / v[1]).rounded(.down)
        case "clamp": return min(max(v[0], min(v[1], v[2])), max(v[1], v[2]))
        case "step": return v[0] >= 0 ? 1 : 0
        case "normal": // the bell curve's density at v[0], mean v[1] (0), standard deviation v[2] (1)
            let mean = v.count > 1 ? v[1] : 0, sd = v.count > 2 ? abs(v[2]) : 1
            guard sd > 0 else { return .nan }
            let z = (v[0] - mean) / sd
            return exp(-0.5 * z * z) / (sd * (2 * Double.pi).squareRoot())
        case "uniform": // the density of a uniform distribution on [v[1], v[2]]
            let lo = min(v[1], v[2]), hi = max(v[1], v[2])
            return hi > lo && v[0] >= lo && v[0] <= hi ? 1 / (hi - lo) : 0
        case "box": return v[0] >= min(v[1], v[2]) && v[0] <= max(v[1], v[2]) ? 1 : 0
        case "lerp": return v[0] + (v[1] - v[0]) * v[2]
        case "sigmoid": return 1 / (1 + exp(-v[0]))
        case "rand": return random(v[0], v.count > 1 ? v[1] : 0)
        case "randn": // a standard normal draw (mean 0, sd 1), by Box–Muller from two uniform draws
            let stream = v.count > 1 ? v[1] : 0
            let u = max(random(v[0], stream * 2 + 0.25), 1e-12), w = random(v[0], stream * 2 + 0.75)
            return (-2 * Foundation.log(u)).squareRoot() * cos(2 * Double.pi * w)
        default: return .nan
        }
    }

    /// A number in [0, 1) that looks random but is the same for the same draw k and stream every time, so particles
    /// and noisy data hold still while a knob turns and replay exactly. (SplitMix64 of the two.)
    static func random(_ k: Double, _ stream: Double) -> Double {
        guard k.isFinite, stream.isFinite else { return .nan }
        let a = UInt64(bitPattern: Int64(max(-1e15, min(1e15, k * 1024)).rounded()))
        let b = UInt64(bitPattern: Int64(max(-1e15, min(1e15, stream * 1024)).rounded()))
        var z = a &+ 0x9E37_79B9_7F4A_7C15 &* (b &+ 1)
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        z ^= z >> 31
        return Double(z >> 11) / 9_007_199_254_740_992
    }
}

private enum CursorToken: Equatable {
    case number(Double)
    case name(String)
    case op(String)
}

private enum CursorLexer {
    static func tokens(_ source: String) -> [CursorToken]? {
        var tokens: [CursorToken] = []
        let chars = Array(source)
        var i = 0
        func peek(_ offset: Int = 0) -> Character? { i + offset < chars.count ? chars[i + offset] : nil }
        while i < chars.count {
            let c = chars[i]
            if c.isWhitespace { i += 1; continue }
            if c.isASCII && (c.isNumber || (c == "." && (peek(1)?.isASCII ?? false) && (peek(1)?.isNumber ?? false))) {
                var j = i
                while j < chars.count, chars[j].isASCII, chars[j].isNumber || chars[j] == "." { j += 1 }
                if j < chars.count, chars[j] == "e" || chars[j] == "E" { // an exponent, if digits follow
                    var k = j + 1
                    if k < chars.count, chars[k] == "+" || chars[k] == "-" { k += 1 }
                    if k < chars.count, chars[k].isASCII, chars[k].isNumber {
                        j = k
                        while j < chars.count, chars[j].isASCII, chars[j].isNumber { j += 1 }
                    }
                }
                guard let value = Double(String(chars[i..<j])) else { return nil }
                tokens.append(.number(value))
                i = j
                continue
            }
            if c.isLetter || c == "_" {
                var j = i
                while j < chars.count, chars[j].isLetter || chars[j].isNumber || chars[j] == "_", !"¹²³".contains(chars[j]) { j += 1 }
                tokens.append(.name(String(chars[i..<j])))
                i = j
                continue
            }
            let two = peek(1).map { String([c, $0]) } ?? ""
            if ["<=", ">=", "==", "!=", "&&", "||", "**"].contains(two) {
                tokens.append(.op(two == "**" ? "^" : two))
                i += 2
                continue
            }
            switch c {
            case "+", "-", "*", "/", "%", "^", "(", ")", ",", "<", ">", "!", "?", ":", "|": tokens.append(.op(String(c)))
            case "−", "–": tokens.append(.op("-"))
            case "×", "·", "⋅", "∙": tokens.append(.op("*"))
            case "÷": tokens.append(.op("/"))
            case "≤": tokens.append(.op("<="))
            case "≥": tokens.append(.op(">="))
            case "≠": tokens.append(.op("!="))
            case "=": tokens.append(.op("=="))
            case "∧": tokens.append(.op("&&"))
            case "∨": tokens.append(.op("||"))
            case "√": tokens.append(.op("√"))
            case "∞": tokens.append(.number(.infinity))
            case "[", "{": tokens.append(.op("("))
            case "]", "}": tokens.append(.op(")"))
            case "²": tokens.append(.op("^")); tokens.append(.number(2))
            case "³": tokens.append(.op("^")); tokens.append(.number(3))
            default: return nil
            }
            i += 1
        }
        return tokens
    }
}

private struct CursorParser {
    let tokens: [CursorToken]
    let aliasUnknown: Bool
    /// Whether n is the copy number (otherwise it's a name like any other).
    let indexed: Bool
    /// A formula over the plane: y is a variable beside x.
    let plane: Bool
    var index = 0
    var usesT = false
    var usesClock = false
    var usesIndex = false
    var usesX = false
    var alias: String?
    var depth = 0

    init(tokens: [CursorToken], aliasUnknown: Bool, indexed: Bool = true, plane: Bool = false) {
        self.tokens = tokens
        self.aliasUnknown = aliasUnknown
        self.indexed = indexed
        self.plane = plane
    }

    mutating func parse() -> CursorExpr.Node? {
        guard !tokens.isEmpty, let node = choice(), index == tokens.count else { return nil }
        return node
    }

    private var current: CursorToken? { index < tokens.count ? tokens[index] : nil }

    private mutating func take(_ op: String) -> Bool {
        if current == .op(op) { index += 1; return true }
        return false
    }

    private mutating func takeWord(_ word: String) -> Bool {
        if current == .name(word) { index += 1; return true }
        return false
    }

    private mutating func choice() -> CursorExpr.Node? {
        depth += 1
        defer { depth -= 1 }
        guard depth < 60, let condition = or() else { return nil }
        guard take("?") else { return condition }
        guard let a = choice(), take(":"), let b = choice() else { return nil }
        return .choose(condition, a, b)
    }

    private mutating func or() -> CursorExpr.Node? {
        guard var left = and() else { return nil }
        while take("||") || takeWord("or") {
            guard let right = and() else { return nil }
            left = .or(left, right)
        }
        return left
    }

    private mutating func and() -> CursorExpr.Node? {
        guard var left = comparison() else { return nil }
        while take("&&") || takeWord("and") {
            guard let right = comparison() else { return nil }
            left = .and(left, right)
        }
        return left
    }

    /// Comparisons chain the way they're written in math: 1 <= x <= 3 means 1 <= x and x <= 3.
    private mutating func comparison() -> CursorExpr.Node? {
        guard var left = sum() else { return nil }
        var result: CursorExpr.Node?
        while case .op(let op)? = current, ["<", "<=", ">", ">=", "==", "!="].contains(op) {
            index += 1
            guard let right = sum() else { return nil }
            let link = CursorExpr.Node.compare(op, left, right)
            result = result.map { .and($0, link) } ?? link
            left = right
        }
        return result ?? left
    }

    private mutating func sum() -> CursorExpr.Node? {
        guard var left = product() else { return nil }
        while true {
            if take("+") {
                guard let right = product() else { return nil }
                left = .binary("+", left, right)
            } else if take("-") {
                guard let right = product() else { return nil }
                left = .binary("-", left, right)
            } else {
                return left
            }
        }
    }

    private mutating func product() -> CursorExpr.Node? {
        guard var left = unary() else { return nil }
        while true {
            if take("*") {
                guard let right = unary() else { return nil }
                left = .binary("*", left, right)
            } else if take("/") {
                guard let right = unary() else { return nil }
                left = .binary("/", left, right)
            } else if take("%") {
                guard let right = unary() else { return nil }
                left = .binary("%", left, right)
            } else if startsImplicitProduct {
                // 2x, 3(x+1), (x-1)(x+2), 2 sin(x)
                guard let right = power() else { return nil }
                left = .binary("*", left, right)
            } else {
                return left
            }
        }
    }

    private var startsImplicitProduct: Bool {
        switch current {
        case .number?: return true
        case .name(let name)? : return !["and", "or", "not"].contains(name)
        case .op(let op)?: return op == "(" || op == "√"
        default: return false
        }
    }

    private mutating func unary() -> CursorExpr.Node? {
        if take("-") { return unary().map { .negate($0) } }
        if take("+") { return unary() }
        if take("!") || takeWord("not") { return unary().map { .not($0) } }
        return power()
    }

    /// Right-associative: 2^3^2 is 2^9, and -x^2 is -(x^2).
    private mutating func power() -> CursorExpr.Node? {
        guard let base = primary() else { return nil }
        guard take("^") else { return base }
        guard let exponent = unary() else { return nil }
        return .binary("^", base, exponent)
    }

    private mutating func primary() -> CursorExpr.Node? {
        guard let token = current else { return nil }
        index += 1
        switch token {
        case .number(let value):
            return .number(value)
        case .op("("):
            guard let inner = choice(), take(")") else { return nil }
            return inner
        case .op("|"):
            guard let inner = sum(), take("|") else { return nil }
            return .call("abs", [inner])
        case .op("√"):
            return power().map { .call("sqrt", [$0]) }
        case .name(let raw):
            let lower = raw.lowercased()
            if current == .op("(") {
                let name = CursorFunctions.aliases[lower] ?? lower
                guard let arity = CursorFunctions.arity[name] else { return nil }
                index += 1
                var args: [CursorExpr.Node] = []
                if !take(")") {
                    repeat {
                        guard let arg = choice() else { return nil }
                        args.append(arg)
                    } while take(",")
                    guard take(")") else { return nil }
                }
                guard arity.contains(args.count) else { return nil }
                return .call(name, args)
            }
            // The plane's second coordinate, in a field, a contour or a map.
            if plane, lower == "y" { return .y }
            // Which copy this is, in a repeated shape: 0, 1, 2…
            if indexed, raw == "n" {
                usesIndex = true
                return .n
            }
            // A knob on the board, by its name.
            if lower != "x", lower != "t", let knob = CursorKnobs.resolve(raw) {
                usesT = true
                return .knob(knob)
            }
            switch lower {
            case "x":
                usesX = true
                return .x
            case "t":
                usesT = true
                usesClock = true
                return .t
            case "pi", "π": return .number(.pi)
            case "tau", "τ": return .number(2 * .pi)
            case "e": return .number(M_E)
            case "inf", "infinity", "∞": return .number(.infinity)
            case "true": return .number(1)
            case "false": return .number(0)
            default:
                // The plot's own variable under another name (x₁, x0, u…), as long as it's the only one.
                guard aliasUnknown, alias == nil || alias == raw else { return nil }
                alias = raw
                usesX = true
                return .x
            }
        default:
            return nil
        }
    }
}

// MARK: - Numbers on a graph

enum CursorMath {
    /// A number as a short label: 2, 0.25, −1.5, 1e+06. Uses a real minus sign.
    static func label(_ value: Double, decimals: Int = 2) -> String {
        guard value.isFinite else { return value.isNaN ? "–" : (value > 0 ? "∞" : "−∞") }
        if abs(value) >= 1e6 || (abs(value) < 1e-3 && value != 0) {
            return String(format: "%.2g", value).replacingOccurrences(of: "-", with: "−")
        }
        let scale = pow(10, Double(decimals))
        let rounded = (value * scale).rounded() / scale
        var text = String(format: "%.\(decimals)f", rounded == 0 ? 0 : rounded)
        if text.contains(".") {
            while text.hasSuffix("0") { text.removeLast() }
            if text.hasSuffix(".") { text.removeLast() }
        }
        return text.replacingOccurrences(of: "-", with: "−")
    }

    /// Tick positions for a range: round steps (1, 2, 2.5 or 5 times a power of ten), about `target` of them.
    static func ticks(_ lo: Double, _ hi: Double, target: Double = 6) -> [Double] {
        guard hi > lo, (hi - lo).isFinite else { return [] }
        let step = niceStep((hi - lo) / target)
        return ticks(lo, hi, step: step)
    }

    static func ticks(_ lo: Double, _ hi: Double, step: Double) -> [Double] {
        guard step > 0, hi > lo, (hi - lo) / step <= 200 else { return [] }
        var values: [Double] = []
        var index = (lo / step - 1e-9).rounded(.up)
        while index * step <= hi + step * 1e-9 {
            let value = index * step
            values.append(abs(value) < step * 1e-9 ? 0 : value)
            index += 1
        }
        return values
    }

    static func niceStep(_ raw: Double) -> Double {
        guard raw > 0, raw.isFinite else { return 1 }
        let power = pow(10, floor(log10(raw)))
        let fraction = raw / power
        let nice: Double = fraction <= 1 ? 1 : fraction <= 2 ? 2 : fraction <= 2.5 ? 2.5 : fraction <= 5 ? 5 : 10
        return nice * power
    }

    /// Fills `{…}` in a label with its value, so text can read "x₁ = 2.5" while t sweeps. Returns the text and
    /// whether it depends on t.
    /// Whether a {formula} in `text` uses t, the animation's clock (not just a knob).
    /// Whether a label's {…} parts use n, so each copy of a repeated shape says something different. (A TeX
    /// argument like x^{n+1} is never filled in, so it doesn't count.)
    static func usesIndex(_ text: String) -> Bool {
        guard text.contains("{") else { return false }
        return interpolate(text, t: 0, n: 0).0 != interpolate(text, t: 0, n: 1).0
    }

    static func usesClock(_ text: String) -> Bool {
        var rest = Substring(text)
        while let open = rest.firstIndex(of: "{"), let close = rest[open...].firstIndex(of: "}") {
            if CursorExpr.parse(String(rest[rest.index(after: open)..<close]))?.usesClock == true { return true }
            rest = rest[rest.index(after: close)...]
        }
        return false
    }

    static func interpolate(_ text: String, t: Double, n: Double = 0) -> (String, Bool) {
        guard text.contains("{") else { return (text, false) }
        // In a formula, braces are mostly TeX's (\frac{a}{b}, x^{2}, \hat{x}): only a live value in t is filled in,
        // and never one that's a command's or a script's argument.
        let tex = CursorTeX.looksLikeMath(text)
        var result = ""
        var usesT = false
        var rest = Substring(text)
        while let open = rest.firstIndex(of: "{"), let close = rest[open...].firstIndex(of: "}") {
            result += rest[..<open]
            let source = String(rest[rest.index(after: open)..<close])
            let argument = tex && (["^", "_", "}", "]"].contains(result.last.map(String.init) ?? "")
                                   || result.range(of: #"\\[A-Za-z]+\s*$"#, options: .regularExpression) != nil)
            if !argument, let expr = CursorExpr.parse(source), !tex || expr.usesT || expr.usesIndex {
                usesT = usesT || expr.usesT
                result += label(expr(t: t, n: n))
            } else {
                result += rest[open...close]
            }
            rest = rest[rest.index(after: close)...]
        }
        return (result + rest, usesT)
    }
}


/// Numbers you turn on the board: gravity, a spring's k, a learning rate, a gain. Formulas use them by name, and
/// whatever uses one is drawn again as it turns, so a what-if is something you try rather than read about.
enum CursorKnobs {
    struct Knob: Equatable, Identifiable {
        let name: String
        let low: Double
        let high: Double
        let start: Double
        var value: Double
        var id: String { name }

        /// Steps it turns in: about a thousandth of its range, on a round number.
        var decimals: Int { max(0, min(4, 2 - Int(floor(log10(max(1e-9, high - low)))))) }
    }

    /// At most this many on a board: room for each to be turned.
    static let most = 3

    private nonisolated(unsafe) static var knobs: [String: Knob] = [:]
    private nonisolated(unsafe) static var order: [String] = []
    private nonisolated(unsafe) static var turns = 0
    private nonisolated(unsafe) static var names = ""
    private static let lock = NSLock()

    /// Names that already mean something in a formula.
    private static let taken: Set<String> = ["x", "t", "e", "pi", "π", "tau", "τ", "inf", "infinity", "∞", "true", "false"]

    /// Bumped whenever a knob turns, so drawings kept at an old value are drawn again.
    static var version: Int { locked { turns } }
    /// The knobs' names, for remembering parses by.
    static var signature: String { locked { names } }
    /// Every knob, in the order they were added.
    static var all: [Knob] { locked { order.compactMap { knobs[$0] } } }

    /// The knob a name in a formula means: the same name, or the same but for case.
    static func resolve(_ name: String) -> String? {
        locked {
            if knobs[name] != nil { return name }
            return order.first { $0.lowercased() == name.lowercased() }
        }
    }

    static func value(_ name: String) -> Double? { locked { knobs[name]?.value } }

    /// Knobs as a step writes them: {"g": [1, 20, 9.8]} (low, high, start), {"g": {"range": [1, 20], "value": 9.8}},
    /// or a list of {"name", "range", "value"}.
    static func read(_ json: Any?) -> [Knob] {
        var entries: [(String, Any)] = []
        if let object = json as? [String: Any] {
            entries = object.sorted { $0.key < $1.key }.map { ($0.key, $0.value) }
        } else if let list = json as? [[String: Any]] {
            entries = list.compactMap { item in CursorJSON.string(item["name"] ?? item["id"]).map { ($0, item as Any) } }
        }
        var result: [Knob] = []
        for (rawName, spec) in entries {
            let name = rawName.trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty, name.count <= 12, !taken.contains(name.lowercased()), name != "n",
                  name.first.map({ $0.isLetter }) == true, name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }) else { continue }
            var numbers: [Double] = []
            if let list = spec as? [Any] {
                numbers = list.compactMap(number)
            } else if let object = spec as? [String: Any] {
                if let range = object["range"] as? [Any] { numbers = range.compactMap(number) }
                if numbers.count < 2 { numbers = [object["min"], object["max"]].compactMap { number($0) } }
                if let value = number(object["value"] ?? object["start"]) { numbers = Array(numbers.prefix(2)) + [value] }
            }
            guard numbers.count >= 2, numbers[0] != numbers[1] else { continue }
            let low = min(numbers[0], numbers[1]), high = max(numbers[0], numbers[1])
            let start = min(high, max(low, numbers.count > 2 ? numbers[2] : (low + high) / 2))
            result.append(Knob(name: name, low: low, high: high, start: start, value: start))
            if result.count == most { break }
        }
        return result
    }

    private static func number(_ any: Any?) -> Double? {
        if let number = any as? NSNumber { return number.doubleValue }
        if let string = any as? String { return Double(string.trimmingCharacters(in: .whitespaces)) }
        return nil
    }

    /// Adds a step's knobs. One that's already there keeps the value it was turned to, unless its range changed.
    static func declare(_ list: [Knob]) {
        guard !list.isEmpty else { return }
        locked {
            for knob in list {
                if let old = knobs[knob.name], old.low == knob.low, old.high == knob.high { continue }
                // Never refused: the step's formulas are read with it. The board shows the newest few.
                if knobs[knob.name] == nil { order.append(knob.name) }
                knobs[knob.name] = knob
            }
            changed()
        }
    }

    /// A new drawing: only these knobs, at their starting values.
    static func start(with list: [Knob]) {
        locked {
            knobs = [:]
            order = []
            for knob in list.prefix(most) where knobs[knob.name] == nil {
                knobs[knob.name] = knob
                order.append(knob.name)
            }
            changed()
        }
    }

    /// Turns a knob, rounded to its steps. Returns the knob as it now is.
    @discardableResult
    static func turn(_ name: String, to value: Double) -> Knob? {
        locked {
            guard var knob = knobs[name] else { return nil }
            let scale = pow(10, Double(knob.decimals))
            let rounded = (min(knob.high, max(knob.low, value)) * scale).rounded() / scale
            guard rounded != knob.value else { return knob }
            knob.value = rounded
            knobs[name] = knob
            turns += 1
            return knob
        }
    }

    static func reset() { start(with: []) }

    /// How a knob's name is shown: a Greek letter's name as the letter.
    static func symbol(_ name: String) -> String {
        CursorTeX.greekLower[name] ?? CursorTeX.greekUpper[name] ?? name
    }

    private static func changed() {
        names = order.sorted().joined(separator: ",")
        turns += 1
    }

    private static func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }
}
