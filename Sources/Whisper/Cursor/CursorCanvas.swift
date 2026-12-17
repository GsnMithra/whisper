import AppKit
import SwiftUI

// Cursor teaches by drawing. Its pointer is the pen: each stroke is traced at hand speed with the pointer riding
// the tip, text writes itself in left to right, and fills settle in once an outline closes. Drawings go either
// straight over the screen (to mark up what's there) or on a clean paper board (to explain an idea from scratch).
// The board stays up until it's closed, grows when a follow-up needs room, and can be dragged out of the way.
// One clock drives everything, so the pen, the strokes and the pointer never drift apart.

// MARK: - What the brain asks for

/// Lenient reading of model-written JSON. Numbers may arrive as ints, doubles, strings or little formulas
/// ("pi/2", "t+1"). `t` is the animation clock; `usesT` records whether anything read depended on it.
struct CursorReader {
    var t: Double = 0
    /// Which copy of a repeated shape is being read.
    var n: Double = 0
    private(set) var usesT = false
    /// Whether anything read used t itself (not just a knob).
    private(set) var usesClock = false
    /// Whether anything read used n, the copy number.
    private(set) var usesIndex = false

    init(t: Double = 0, n: Double = 0) {
        self.t = t
        self.n = n
    }

    mutating func number(_ any: Any?) -> CGFloat? {
        if let number = any as? NSNumber, !CursorJSON.isBool(any) { return CGFloat(number.doubleValue) }
        guard let string = (any as? String)?.trimmed, !string.isEmpty else { return nil }
        if let value = Double(string) { return CGFloat(value) }
        guard let expr = CursorExpr.parse(string) else { return nil }
        usesT = usesT || expr.usesT
        usesClock = usesClock || expr.usesClock
        usesIndex = usesIndex || expr.usesIndex
        let value = expr(t: t, n: n)
        return value.isFinite ? CGFloat(value) : nil
    }

    mutating func point(_ any: Any?) -> CGPoint? {
        guard let array = any as? [Any], array.count >= 2, let x = number(array[0]), let y = number(array[1]) else { return nil }
        return CGPoint(x: x, y: y)
    }

    mutating func points(_ any: Any?) -> [CGPoint] {
        var points: [CGPoint] = []
        for item in any as? [Any] ?? [] { if let point = point(item) { points.append(point) } }
        return points
    }

    mutating func rect(_ any: Any?) -> CGRect? {
        guard let array = any as? [Any], array.count >= 4 else { return nil }
        var values: [CGFloat] = []
        for item in array.prefix(4) { if let value = number(item) { values.append(value) } }
        guard values.count == 4 else { return nil }
        return CGRect(x: min(values[0], values[2]), y: min(values[1], values[3]),
                      width: abs(values[2] - values[0]), height: abs(values[3] - values[1]))
    }

    /// [from, to], in the order given.
    mutating func range(_ any: Any?) -> (Double, Double)? {
        guard let array = any as? [Any], array.count >= 2, let a = number(array[0]), let b = number(array[1]) else { return nil }
        return (Double(a), Double(b))
    }
}

enum CursorJSON {
    /// A JSON true or false (Swift will also read the numbers 0 and 1 as Bool, so ask Core Foundation).
    static func isBool(_ any: Any?) -> Bool {
        guard let any, let number = any as? NSNumber else { return false }
        return CFGetTypeID(number) == CFBooleanGetTypeID()
    }

    static func number(_ any: Any?) -> CGFloat? { var reader = CursorReader(); return reader.number(any) }
    static func point(_ any: Any?) -> CGPoint? { var reader = CursorReader(); return reader.point(any) }
    static func points(_ any: Any?) -> [CGPoint] { var reader = CursorReader(); return reader.points(any) }
    static func rect(_ any: Any?) -> CGRect? { var reader = CursorReader(); return reader.rect(any) }

    static func bool(_ any: Any?) -> Bool {
        if let bool = any as? Bool { return bool }
        if let number = any as? NSNumber { return number.intValue != 0 }
        if let string = any as? String { return ["true", "yes", "1"].contains(string.lowercased()) }
        return false
    }

    static func string(_ any: Any?) -> String? {
        if let number = any as? NSNumber, !isBool(any) { return CursorMath.label(number.doubleValue, decimals: 4) }
        guard let string = (any as? String)?.trimmed, !string.isEmpty else { return nil }
        return string
    }
}

/// A variable swept during a step: t runs from `from` to `to` over `duration` seconds, and every shape whose
/// numbers or formulas mention t moves with it.
struct CursorSweepSpec {
    var from: Double = 0
    var to: Double = 1
    var duration: TimeInterval = 3

    init?(json: Any?) {
        guard let json = json as? [String: Any] else { return nil }
        var reader = CursorReader()
        if let range = reader.range(json["t"] ?? json["range"] ?? json["values"]) {
            from = range.0
            to = range.1
        } else {
            from = reader.number(json["from"]).map(Double.init) ?? 0
            to = reader.number(json["to"]).map(Double.init) ?? 1
        }
        duration = min(14, max(0.6, Double(reader.number(json["duration"] ?? json["seconds"]) ?? 3)))
    }

    init() {}
}

/// One step of an explanation, narrated by `say`.
struct CursorDrawSpec {
    var say: String?
    var clear = false
    /// Whether it goes on the board. Unsaid means: on the board if one is open.
    var board: Bool?
    var title: String?
    var shapes: [CursorShapeSpec] = []
    var erase: [String] = []
    var moves: [CursorMoveSpec] = []
    var sweep: CursorSweepSpec?
    /// Numbers the user can turn on the board.
    var knobs: [CursorKnobs.Knob] = []
    /// The step as the model wrote it, so the drawing can be replayed and saved.
    var json: [String: Any] = [:]

    init(json: [String: Any]) {
        self.json = json
        say = CursorJSON.string(json["say"])
        clear = CursorJSON.bool(json["clear"])
        board = json["board"].map { CursorJSON.bool($0) }
        title = CursorJSON.string(json["title"])
        sweep = CursorSweepSpec(json: json["animate"] ?? json["sweep"])
        // Knobs first: the shapes' formulas use them by name.
        knobs = CursorKnobs.read(json["knobs"] ?? json["sliders"])
        CursorKnobs.declare(knobs)
        let t = sweep?.from ?? 0
        shapes = (json["shapes"] as? [[String: Any]] ?? []).compactMap { CursorShapeSpec(json: $0, t: t) }
        erase = (json["erase"] as? [Any] ?? []).compactMap(CursorJSON.string)
        moves = (json["move"] as? [[String: Any]] ?? json["moves"] as? [[String: Any]] ?? []).compactMap(CursorMoveSpec.init(json:))
    }

    init() {}

    var isEmpty: Bool { shapes.isEmpty && say == nil && !clear && erase.isEmpty && moves.isEmpty && title == nil && board != true }

    /// The steps in one draw call: its `steps` array, plus the call itself if it also carries shapes directly.
    static func steps(from input: [String: Any]) -> [[String: Any]] {
        var steps = input["steps"] as? [[String: Any]] ?? []
        if input["shapes"] != nil || steps.isEmpty {
            var top = input
            top.removeValue(forKey: "steps")
            if !top.isEmpty { steps.insert(top, at: 0) }
        }
        return steps
    }
}

/// Tick marks along a graph's axis.
enum CursorTickSpec {
    case auto
    case none
    case step(Double)
    case values([(Double, String?)])

    init(_ any: Any?) {
        if any == nil { self = .auto; return }
        if CursorJSON.isBool(any) { self = CursorJSON.bool(any) ? .auto : .none; return }
        var reader = CursorReader()
        if !(any is [Any]), let step = reader.number(any) { self = step > 0 ? .step(Double(step)) : .none; return }
        var values: [(Double, String?)] = []
        for item in any as? [Any] ?? [] {
            if let pair = item as? [Any], pair.count >= 2, let value = reader.number(pair[0]) {
                values.append((Double(value), CursorJSON.string(pair[1])))
            } else if let object = item as? [String: Any], let value = reader.number(object["at"] ?? object["value"]) {
                values.append((Double(value), CursorJSON.string(object["label"] ?? object["text"])))
            } else if let value = reader.number(item) {
                values.append((Double(value), nil))
            }
        }
        self = values.isEmpty ? .none : .values(values)
    }
}

/// A line to mirror a shape across: vertical (x = c), horizontal (y = c), or through two points.
enum CursorMirror {
    case vertical(CGFloat)
    case horizontal(CGFloat)
    case line(CGPoint, CGPoint)

    init?(_ any: Any?, reader r: inout CursorReader) {
        guard let any, !(any is NSNull) else { return nil }
        if let object = any as? [String: Any] {
            if let x = r.number(object["x"]) { self = .vertical(x); return }
            if let y = r.number(object["y"]) { self = .horizontal(y); return }
            let ends = r.points(object["points"] ?? object["line"])
            guard ends.count >= 2 else { return nil }
            self = .line(ends[0], ends[1])
            return
        }
        if let string = any as? String {
            let compact = string.replacingOccurrences(of: " ", with: "").lowercased()
            guard compact.count > 2, let value = r.number(String(compact.dropFirst(2))) else { return nil }
            if compact.hasPrefix("x=") { self = .vertical(value); return }
            if compact.hasPrefix("y=") { self = .horizontal(value); return }
            return nil
        }
        guard let array = any as? [Any] else { return nil }
        if array.count == 4, let rect = r.rect(array) {
            // Four numbers are two points: keep them in order, not as a box.
            let raw = array.compactMap { r.number($0) }
            guard raw.count == 4 else { return nil }
            _ = rect
            self = .line(CGPoint(x: raw[0], y: raw[1]), CGPoint(x: raw[2], y: raw[3]))
            return
        }
        let ends = r.points(array)
        guard ends.count >= 2 else { return nil }
        self = .line(ends[0], ends[1])
    }

    /// The reflection in overlay points, given how the model's coordinates map there.
    func transform(_ place: (CGPoint) -> CGPoint) -> CGAffineTransform {
        switch self {
        case .vertical(let c):
            let x = place(CGPoint(x: c, y: 0)).x
            return CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: 2 * x, ty: 0)
        case .horizontal(let c):
            let y = place(CGPoint(x: 0, y: c)).y
            return CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: 2 * y)
        case .line(let a, let b):
            let p = place(a), q = place(b)
            let dx = q.x - p.x, dy = q.y - p.y
            let length2 = dx * dx + dy * dy
            guard length2 > 0.0001 else { return .identity }
            let cos2 = (dx * dx - dy * dy) / length2, sin2 = 2 * dx * dy / length2
            return CGAffineTransform(translationX: -p.x, y: -p.y)
                .concatenating(CGAffineTransform(a: cos2, b: sin2, c: sin2, d: -cos2, tx: 0, ty: 0))
                .concatenating(CGAffineTransform(translationX: p.x, y: p.y))
        }
    }
}

struct CursorShapeSpec {
    var type: String
    var points: [CGPoint] = []
    var rect: CGRect?
    var center: CGPoint?
    var radius: CGFloat?
    var startAngle: CGFloat = 0
    var endAngle: CGFloat = 360
    var text: String?
    var size = "medium"
    var align = "center"
    var fill = "none"
    var dashed = false
    var weight = "normal"
    var arrow = "none"
    var label: String?
    var labelAt: CGPoint?
    var id: String?
    var right = false
    /// The graph (an axes id) whose data coordinates this shape's numbers are in.
    var on: String?
    /// function and area: y as a formula in x (and t); area's lower edge is `expr2` (default 0).
    var expr: CursorExpr?
    var expr2: CursorExpr?
    var domain: (Double, Double)?
    /// axes: the data ranges, ticks, labels and grid.
    var xRange: (Double, Double)?
    var yRange: (Double, Double)?
    var xTicks = CursorTickSpec.auto
    var yTicks = CursorTickSpec.auto
    var xLabel: String?
    var yLabel: String?
    var grid = false
    var outline = false
    /// Whether the pen follows this shape while t sweeps.
    var pen = false
    /// path and flow: SVG path data.
    var d: String?
    /// Copies drawn along with it: `copies` in all (itself included), each shifted by `copyBy`, turned
    /// `copyRotate` degrees and scaled by `copyScale` from the one before, around `copyAround`.
    var copies = 1
    var copyBy: CGPoint = .zero
    var copyRotate: CGFloat = 0
    var copyScale: CGFloat = 1
    var copyAround: CGPoint?
    /// Drawn again, reflected across this line.
    var mirror: CursorMirror?
    /// arrow and line: from one named shape to another.
    var fromID: String?
    var toID: String?
    var bend: CGFloat = 0
    /// callout: where its words go.
    var textAt: CGPoint?
    /// flow: how many particles stream along it, how fast, and for how long.
    var count: Int?
    var speed: CGFloat = 1
    var seconds: TimeInterval = 8
    /// bars: [x, height] in the graph's data.
    var bars: [CGPoint] = []
    var barWidth: CGFloat?
    /// node: the outline around its words, and its size if fixed.
    var outlineShape = "round"
    var nodeSize: CGSize?
    /// Whether it changes with t (and so is rebuilt every frame while t sweeps), and the t it was read at.
    var dynamic = false
    /// It moves with t, the animation's clock (a shape that only follows a knob doesn't).
    var clocked = false
    var time: Double = 0
    /// Which copy this is (n), and whether the formulas use it: each copy of a repeated shape is then built afresh.
    var index: Double = 0
    var indexed = false
    /// Formulas over the plane, in x and y (field, trajectory, contour, orbit, warp): a field's two components, a
    /// map's two coordinates or an orbit's next step (planeX, planeY); a contour's function or a field's slope (planeF).
    var planeX: CursorExpr?
    var planeY: CursorExpr?
    var planeF: CursorExpr?
    /// contour: the levels to draw, or how many to choose.
    var levels: [Double] = []
    var levelCount: Int?
    /// trajectory and orbit: where they start. trajectory: how long to follow the field (else until it leaves).
    var starts: [CGPoint] = []
    var span: Double?
    /// orbit: how many steps. field: how many arrows across. warp: how many lines each way.
    var steps: Int?
    /// field: arrows drawn this many data units per unit of the field (else the longest fills its cell).
    var fieldScale: Double?
    /// field: every arrow the same length. orbit: drawn as arrows, path, dots, series or cobweb.
    var normalize = false
    var style: String?
    /// warp: the faint grid it started from.
    var ghost = true
    var json: [String: Any] = [:]

    static let arrowTypes: Set<String> = ["arrow", "connector", "flow", "stream", "particles"]

    init?(json: [String: Any], t: Double = 0, n: Double = 0) {
        guard let type = CursorJSON.string(json["type"])?.lowercased() else { return nil }
        self.type = type
        self.json = json
        time = t
        index = n
        var r = CursorReader(t: t, n: n)
        points = r.points(json["points"])
        rect = r.rect(json["rect"])
        center = r.point(json["center"]) ?? r.point(json["at"])
        radius = r.number(json["radius"])
        startAngle = r.number(json["start_angle"]) ?? 0
        endAngle = r.number(json["end_angle"]) ?? 360
        size = CursorJSON.string(json["size"])?.lowercased() ?? "medium"
        align = CursorJSON.string(json["align"])?.lowercased() ?? "center"
        fill = CursorJSON.string(json["fill"])?.lowercased() ?? "none"
        dashed = CursorJSON.bool(json["dashed"])
        weight = CursorJSON.string(json["weight"])?.lowercased() ?? "normal"
        arrow = CursorJSON.string(json["arrow"])?.lowercased() ?? (Self.arrowTypes.contains(type) ? "end" : "none")
        labelAt = r.point(json["label_at"])
        id = CursorJSON.string(json["id"])
        right = CursorJSON.bool(json["right"])
        on = CursorJSON.string(json["on"] ?? json["axes"] ?? json["graph"])
        domain = r.range(json["domain"] ?? json["x_range"] ?? json["over"])
        grid = CursorJSON.bool(json["grid"])
        outline = CursorJSON.bool(json["outline"])
        pen = CursorJSON.bool(json["pen"])
        var usesT = false
        var usesClock = false

        if let source = CursorJSON.string(json["expr"] ?? json["y"] ?? json["f"] ?? json["upper"]),
           !["axes", "axis", "plane"].contains(type), !CursorInkBuilder.planeTypes.contains(type) {
            expr = CursorExpr.parse(source, function: true)
            usesT = usesT || (expr?.usesT ?? false)
            usesClock = usesClock || (expr?.usesClock ?? false)
            indexed = indexed || (expr?.usesIndex ?? false)
        }
        if let source = CursorJSON.string(json["expr2"] ?? json["lower"] ?? json["g"]) {
            expr2 = CursorExpr.parse(source, function: true)
            usesT = usesT || (expr2?.usesT ?? false)
            usesClock = usesClock || (expr2?.usesClock ?? false)
            indexed = indexed || (expr2?.usesIndex ?? false)
        }
        if ["axes", "axis", "plane"].contains(type) {
            xRange = r.range(json["x"] ?? json["x_range"])
            yRange = r.range(json["y"] ?? json["y_range"])
            let both = json["ticks"]
            xTicks = CursorTickSpec(json["x_ticks"] ?? both)
            yTicks = CursorTickSpec(json["y_ticks"] ?? both)
            xLabel = CursorJSON.string(json["x_label"])
            yLabel = CursorJSON.string(json["y_label"])
        }
        if let raw = CursorJSON.string(json["text"]) {
            let (filled, live) = CursorMath.interpolate(raw, t: t, n: n)
            indexed = indexed || CursorMath.usesIndex(raw)
            text = filled
            usesT = usesT || live
            usesClock = usesClock || (live && CursorMath.usesClock(raw))
        }
        if let raw = CursorJSON.string(json["label"]) {
            let (filled, live) = CursorMath.interpolate(raw, t: t, n: n)
            indexed = indexed || CursorMath.usesIndex(raw)
            label = filled
            usesT = usesT || live
            usesClock = usesClock || (live && CursorMath.usesClock(raw))
        }

        d = CursorJSON.string(json["d"] ?? json["path"] ?? json["svg"])
        if let copies = json["repeat"] as? [String: Any] ?? json["copies"] as? [String: Any] {
            // Dots are cheap: a cloud of samples can have hundreds.
            let most = type == "dot" || type == "point" ? 400 : 60
            self.copies = max(1, min(most, Int(r.number(copies["count"] ?? copies["times"] ?? copies["n"]) ?? 2)))
            copyBy = r.point(copies["by"] ?? copies["step"] ?? copies["offset"]) ?? .zero
            copyRotate = r.number(copies["rotate"] ?? copies["angle"]) ?? 0
            copyScale = max(0.2, min(3, r.number(copies["scale"]) ?? 1))
            copyAround = r.point(copies["around"] ?? copies["center"])
        }
        mirror = CursorMirror(json["mirror"], reader: &r)
        if let from = json["from"], let to = json["to"] {
            if !(from is [Any]), !(to is [Any]), let a = CursorJSON.string(from), let b = CursorJSON.string(to) {
                fromID = a
                toID = b
            } else if points.isEmpty, let a = r.point(from), let b = r.point(to) {
                points = [a, b]
            }
        }
        if CursorJSON.isBool(json["curve"]) { bend = CursorJSON.bool(json["curve"]) ? 0.25 : 0 }
        bend = r.number(json["bend"]) ?? bend
        textAt = r.point(json["text_at"]) ?? r.point(json["to"]) ?? labelAt
        count = r.number(json["count"]).map { max(1, min(40, Int($0))) }
        speed = max(0.1, min(6, r.number(json["speed"]) ?? 1))
        seconds = Double(max(2, min(40, r.number(json["seconds"] ?? json["for"]) ?? 8)))
        for (index, item) in (json["values"] as? [Any] ?? json["bars"] as? [Any] ?? []).enumerated() {
            if let pair = r.point(item) {
                bars.append(pair)
            } else if let height = r.number(item) {
                bars.append(CGPoint(x: CGFloat(index + 1), y: height))
            }
        }
        barWidth = r.number(json["bar_width"] ?? json["width"])
        outlineShape = CursorJSON.string(json["shape"])?.lowercased() ?? "round"
        if let width = r.number(json["width"]), let height = r.number(json["height"]) {
            nodeSize = CGSize(width: width, height: height)
        }
        if CursorInkBuilder.planeTypes.contains(type) {
            func formula(_ value: Any?) -> CursorExpr? {
                guard let source = CursorJSON.string(value) ?? (value as? NSNumber)?.stringValue,
                      let parsed = CursorExpr.parse(source, function: true, plane: true) else { return nil }
                usesT = usesT || parsed.usesT
                usesClock = usesClock || parsed.usesClock
                return parsed
            }
            let pair = (json["field"] ?? json["map"] ?? json["next"] ?? json["vector"]) as? [Any]
            planeX = formula(pair?.first ?? json["u"] ?? json["dx"] ?? json["next"] ?? json["x_next"])
            planeY = formula((pair?.count ?? 0) > 1 ? pair?[1] : (json["v"] ?? json["dy"] ?? json["y_next"]))
            planeF = formula(json["expr"] ?? json["f"] ?? json["slope"] ?? json["value"])
            if let list = json["levels"] as? [Any] {
                levels = list.compactMap { r.number($0).map(Double.init) }
            } else if let one = r.number(json["level"]) {
                levels = [Double(one)]
            } else if let many = r.number(json["levels"]) {
                levelCount = max(1, min(16, Int(many)))
            }
            if let many = json["starts"] as? [Any] {
                starts = many.compactMap { r.point($0) }
            } else if let one = r.point(json["start"] ?? json["from"]) {
                starts = [one]
            } else if let first = r.number(json["start"] ?? json["x0"]) {
                starts = [CGPoint(x: first, y: 0)] // a sequence's first value
            }
            span = r.number(json["span"] ?? json["time"]).map(Double.init)
            steps = r.number(json["steps"] ?? json["count"] ?? json["lines"] ?? json["arrows"])
                .map { max(0, min(400, Int($0.rounded(.down)))) }
            fieldScale = r.number(json["scale"]).map(Double.init)
            normalize = CursorJSON.bool(json["normalize"] ?? json["unit"] ?? json["normalized"])
            style = CursorJSON.string(json["as"] ?? json["style"] ?? json["show"])?.lowercased()
            if json["ghost"] != nil { ghost = CursorJSON.bool(json["ghost"]) }
        }
        dynamic = usesT || r.usesT
        clocked = usesClock || r.usesClock
        indexed = indexed || r.usesIndex
    }

    init(type: String) { self.type = type }
}

struct CursorMoveSpec {
    var id: String
    var by: CGPoint = .zero
    var rotate: CGFloat = 0
    var around: CGPoint?
    var scale: CGFloat = 1
    var duration: TimeInterval = 0.75

    init?(json: [String: Any]) {
        guard let id = CursorJSON.string(json["id"]) else { return nil }
        self.id = id
        by = CursorJSON.point(json["by"]) ?? .zero
        rotate = CursorJSON.number(json["rotate"]) ?? 0
        around = CursorJSON.point(json["around"])
        scale = max(0.05, CursorJSON.number(json["scale"]) ?? 1)
        duration = Double(max(0.2, min(12, CursorJSON.number(json["duration"] ?? json["seconds"]) ?? 0.75)))
    }
}

// MARK: - What gets drawn

enum CursorFill: Equatable {
    case none, light, medium, solid, hatch, dots, cross

    init(_ name: String) {
        switch name {
        case "light", "tint": self = .light
        case "medium", "dark", "shade": self = .medium
        case "solid", "ink": self = .solid
        case "hatch", "hatched", "lines": self = .hatch
        case "dots", "dotted", "stipple": self = .dots
        case "cross", "crosshatch", "grid": self = .cross
        default: self = .none
        }
    }
}

struct CursorInkText {
    let string: String
    let size: CGFloat
    let weight: Font.Weight
    let frame: CGRect
    let bubble: Bool
    /// Typeset math (CursorTeX), as outlines from the frame's top left, drawn in place of the string.
    var math: Path? = nil
}

struct CursorInkLabel {
    let text: String
    let point: CGPoint
    let chip: Bool

    /// The label typeset, when it's a formula.
    static func math(_ text: String) -> CursorTeX.Layout? {
        CursorTeX.looksLikeMath(text) ? CursorTeX.layout(text, size: 15, weight: .medium) : nil
    }

    /// The room a label takes, centered on its point: as drawLabel draws it.
    static func size(_ text: String, chip: Bool) -> CGSize {
        if let math = math(text) {
            return chip ? CGSize(width: math.size.width + 16, height: math.size.height + 8) : math.size
        }
        if chip {
            let measured = NSAttributedString(string: text.uppercased(),
                                              attributes: [.font: Hairline.nsFont(11, .heavy), .kern: 0.22]).size()
            return CGSize(width: ceil(measured.width) + 16, height: 20)
        }
        let measured = NSAttributedString(string: text, attributes: [.font: Hairline.nsFont(15, .medium)]).size()
        return CGSize(width: ceil(measured.width) + 2, height: ceil(measured.height))
    }

    var frame: CGRect {
        let size = Self.size(text, chip: chip)
        return CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2, width: size.width, height: size.height)
    }
}

/// What's drawn already on a surface, so a label can find a clear spot: strokes as points along them, words as boxes.
struct CursorOccupancy {
    /// Where labels belong: the board below its title, or the screen.
    var area: CGRect?
    private(set) var points: [CGPoint] = []
    private(set) var boxes: [CGRect] = []

    init(area: CGRect? = nil) { self.area = area }

    mutating func add(_ ink: CursorInk) {
        guard !ink.placeholder, ink.fadeAt == nil else { return }
        if let text = ink.text {
            boxes.append(text.frame)
        } else {
            let drawn = Self.samples(of: ink.path) + ink.heads.map(\.tip)
            points += ink.clip.map { clip in drawn.filter { clip.contains($0) } } ?? drawn
        }
        if let label = ink.label { boxes.append(label.frame) }
        for mark in ink.marks {
            if let path = mark.path { points += Self.samples(of: path) }
            if let text = mark.text {
                let width = CGFloat(text.count) * mark.size * 0.6 + 4
                boxes.append(CGRect(x: mark.point.x - width / 2, y: mark.point.y - mark.size / 2 - 2, width: width, height: mark.size + 4))
            }
        }
    }

    /// How much a label in `rect` would cover: strokes it crosses, words it sits on, and any part outside the area.
    func cost(of rect: CGRect) -> CGFloat {
        let padded = rect.insetBy(dx: -3, dy: -2)
        var cost: CGFloat = 0
        for point in points where padded.contains(point) { cost += 1 }
        for box in boxes {
            let overlap = padded.intersection(box)
            if !overlap.isNull, overlap.width > 0, overlap.height > 0 { cost += 12 + overlap.width * overlap.height / 20 }
        }
        if let area, !area.contains(rect) {
            let inside = area.intersection(rect)
            cost += 40 + (rect.width * rect.height - (inside.isNull ? 0 : inside.width * inside.height)) / 10
        }
        return cost
    }

    /// Points every few points along a path.
    static func samples(of path: Path, every spacing: CGFloat = 4) -> [CGPoint] {
        let corners = CursorInkBuilder.flatten(path)
        guard var last = corners.first else { return [] }
        var out = [last]
        for point in corners.dropFirst() {
            let distance = hypot(point.x - last.x, point.y - last.y)
            let steps = Int(distance / spacing)
            if steps > 0 {
                for k in 1...steps {
                    let f = CGFloat(k) * spacing / distance
                    out.append(CGPoint(x: last.x + (point.x - last.x) * f, y: last.y + (point.y - last.y) * f))
                }
            }
            out.append(point)
            last = point
        }
        return out
    }
}

struct CursorArrowHead {
    let tip: CGPoint
    let angle: CGFloat
}

/// Something that appears as the pen passes it while tracing: a tick mark, a grid line, a tick's number.
struct CursorMark {
    /// How far along the trace (0 to 1) it appears.
    var at: CGFloat
    var path: Path?
    var faint = false
    var text: String?
    var point: CGPoint = .zero
    var anchor: UnitPoint = .center
    var size: CGFloat = 12
    var muted = true
}

/// A shape that moves while t sweeps: rebuilt for every frame from its spec.
final class CursorLive {
    let from: Double
    let to: Double
    let rebuild: (Double) -> CursorInk?
    var begin = Date.distantFuture
    var duration: TimeInterval = 0
    /// Held at this point of its sweep (0 to 1) while you drag the board's timeline.
    var held: Double?
    /// Played again from the timeline: at an even pace, without the first sweep's easing.
    var even = false
    private var cached: (at: Double, version: Int, ink: CursorInk?)?

    init(from: Double, to: Double, rebuild: @escaping (Double) -> CursorInk?) {
        self.from = from
        self.to = to
        self.rebuild = rebuild
    }

    /// How far through its sweep it is at `date`, 0 to 1.
    func progress(at date: Date) -> Double {
        if let held { return held }
        let linear = CursorEase.progress(date, begin, duration)
        return Double(even ? linear : CursorEase.stroke(linear))
    }

    func t(at date: Date) -> Double { from + (to - from) * progress(at: date) }

    /// The shape as it is at `date` (nil before the sweep starts, or when it's empty at that t).
    func ink(at date: Date) -> CursorInk? {
        guard date >= begin else { return nil }
        let still = held ?? (date >= begin.addingTimeInterval(duration) ? 1 : nil)
        guard let still else { return rebuild(t(at: date)) }
        // Standing still (finished, or held by the timeline): drawn once until it moves or a knob turns.
        let version = CursorKnobs.version
        if let cached, cached.at == still, cached.version == version { return cached.ink }
        let ink = rebuild(from + (to - from) * still)
        cached = (still, version, ink)
        return ink
    }
}

/// Particles streaming along a track: air through an engine, current round a circuit, data through a pipeline.
struct CursorFlow {
    var track: [CGPoint]
    var distances: [CGFloat]
    var count: Int
    /// Points per second.
    var speed: CGFloat
    var seconds: TimeInterval

    init?(path: Path, count: Int?, speed: CGFloat, seconds: TimeInterval) {
        let points = CursorInkBuilder.flatten(path)
        guard points.count >= 2 else { return nil }
        let distances = Self.measure(points)
        guard let total = distances.last, total > 4 else { return nil }
        track = points
        self.distances = distances
        self.count = count ?? max(2, min(14, Int(total / 70)))
        self.speed = 120 * speed
        self.seconds = seconds
    }

    private static func measure(_ points: [CGPoint]) -> [CGFloat] {
        var distances: [CGFloat] = [0]
        for index in points.indices.dropFirst() {
            distances.append(distances[index - 1] + hypot(points[index].x - points[index - 1].x, points[index].y - points[index - 1].y))
        }
        return distances
    }

    var length: CGFloat { distances.last ?? 0 }

    /// Where a particle is after travelling `distance` along the track, and which way it's heading.
    func spot(at distance: CGFloat) -> (point: CGPoint, angle: CGFloat) {
        var lo = 0, hi = distances.count - 1
        while hi - lo > 1 {
            let mid = (lo + hi) / 2
            if distances[mid] <= distance { lo = mid } else { hi = mid }
        }
        let a = track[lo], b = track[hi]
        let span = max(0.0001, distances[hi] - distances[lo])
        let f = min(1, max(0, (distance - distances[lo]) / span))
        return (CGPoint(x: a.x + (b.x - a.x) * f, y: a.y + (b.y - a.y) * f), atan2(b.y - a.y, b.x - a.x))
    }

    func transformed(_ transform: CGAffineTransform) -> CursorFlow {
        var copy = self
        copy.track = track.map { $0.applying(transform) }
        copy.distances = Self.measure(copy.track)
        return copy
    }
}

/// One drawn element in overlay points, with when it is traced and when (if ever) it fades.
struct CursorInk: Identifiable {
    var id = UUID()
    var tag: String?
    /// What the model asked for ("node", "function"…), to describe the drawing back to it.
    var kind = ""
    /// On the board (so it moves with the board) rather than over the screen.
    var onBoard = false
    /// A copy drawn alongside an original (by repeat or mirror): which copy, 0 for the original.
    var echo = 0
    var path = Path()
    var closed = false
    var fill = CursorFill.none
    var heads: [CursorArrowHead] = []
    var dashed = false
    var faint = false
    var width: CGFloat = 2.2
    var halo = false
    var stroked = true
    /// A filled region other than the path (an area under a curve), revealed left to right as the pen
    /// traces its upper edge.
    var region: Path?
    var clip: CGRect?
    /// A graph's x axis (its y in points): a curve lying along it isn't drawn over it, so the axis stays one clean line.
    var axisLine: CGFloat?
    var marks: [CursorMark] = []
    var text: CursorInkText?
    var label: CursorInkLabel?
    var flow: CursorFlow?
    /// Drawn on the spot rather than traced (a dot): the pen rests on it while it appears.
    var pops = false
    /// One of a repeated shape's copies drawn from n: the copies come one after another, like steps.
    var series = false
    /// Arrowheads this much of their usual size (a field's many small arrows).
    var headScale: CGFloat = 1
    /// A shaded region sweeps in behind the pen (an area under a curve), or fades in once it's drawn (a level set).
    var sweeps = true
    var placeholder = false
    var live: CursorLive?
    var traceCap: TimeInterval = 0.72
    var start: CGPoint = .zero
    var end: CGPoint = .zero
    var bounds: CGRect = .zero
    var length: CGFloat = 0
    var begin = Date.distantPast
    var duration: TimeInterval = 0.3
    var fadeAt: Date?

    /// How long the pen takes to trace it: quick, but slow enough to follow.
    var traceTime: TimeInterval {
        if placeholder { return 0 }
        if let text { return min(0.55, max(0.14, Double(text.string.count) * 0.018)) }
        if pops { return 0.16 }
        return min(traceCap, max(0.14, Double(length) / 1500))
    }

    /// When its flow (if any) has finished streaming.
    var flowEnds: Date? {
        flow.map { begin.addingTimeInterval(duration + $0.seconds + 0.7) }
    }

    /// The same ink moved by `transform` (a copy for repeat or mirror). Words move but are never turned or flipped.
    func transformed(_ transform: CGAffineTransform) -> CursorInk {
        var copy = self
        copy.id = UUID()
        copy.path = path.applying(transform)
        copy.region = region?.applying(transform)
        copy.heads = heads.map { head in
            let tip = head.tip.applying(transform)
            let dx = cos(head.angle), dy = sin(head.angle)
            let turned = CGPoint(x: transform.a * dx + transform.c * dy, y: transform.b * dx + transform.d * dy)
            return CursorArrowHead(tip: tip, angle: atan2(turned.y, turned.x))
        }
        copy.clip = clip?.applying(transform)
        copy.axisLine = nil
        copy.marks = marks.map { mark in
            var moved = mark
            moved.path = mark.path?.applying(transform)
            moved.point = mark.point.applying(transform)
            return moved
        }
        if let text {
            let center = CGPoint(x: text.frame.midX, y: text.frame.midY).applying(transform)
            let frame = CGRect(x: center.x - text.frame.width / 2, y: center.y - text.frame.height / 2,
                               width: text.frame.width, height: text.frame.height)
            copy.text = CursorInkText(string: text.string, size: text.size, weight: text.weight, frame: frame, bubble: text.bubble,
                                      math: text.math)
            copy.start = CGPoint(x: frame.minX, y: frame.maxY - 3)
            copy.end = CGPoint(x: frame.maxX, y: frame.maxY - 3)
            copy.bounds = frame
        } else {
            copy.start = start.applying(transform)
            copy.end = end.applying(transform)
            copy.bounds = (copy.region ?? copy.path).boundingRect
            copy.length = length * sqrt(abs(transform.a * transform.d - transform.b * transform.c))
        }
        copy.label = label.map { CursorInkLabel(text: $0.text, point: $0.point.applying(transform), chip: $0.chip) }
        copy.flow = flow?.transformed(transform)
        return copy
    }

    /// Several inks of one shape as one, for a moving series: one live ink is rebuilt each frame. The first one's
    /// words and label stand for all of them.
    static func merged(_ inks: [CursorInk]) -> CursorInk? {
        let drawn = inks.filter { !$0.placeholder }
        guard var whole = drawn.first else { return inks.first }
        for ink in drawn.dropFirst() {
            whole.path.addPath(ink.path)
            if let region = ink.region {
                var joined = whole.region ?? Path()
                joined.addPath(region)
                whole.region = joined
            }
            whole.heads += ink.heads
            whole.marks += ink.marks
            whole.bounds = whole.bounds.union(ink.bounds)
            whole.length += ink.length
            whole.end = ink.end
            if let clip = whole.clip { whole.clip = ink.clip.map { clip.union($0) } }
        }
        whole.echo = 0
        whole.series = false
        return whole
    }
}

/// The paper board drawings go on. Its own coordinates are units, 1000 across. It can grow to fit what's drawn
/// and be dragged, so it keeps where unit (0, 0) first sat (`origin`) and everything on it is drawn shifted by
/// `shift`.
struct CursorBoard {
    var origin: CGPoint
    var unit: CGFloat
    var size = CursorBoard.standard
    var shift: CGSize = .zero
    /// Shrunk to get out of the way (1 is full size): everything on it is drawn smaller, from its top left corner.
    var scale: CGFloat = 1
    /// Moved by hand, so growing keeps it where it was put rather than re-centering it.
    var dragged = false
    var title: String?
    var begin: Date
    var fadeAt: Date?
    /// On screen (not a saved picture or a video): it shows the grip you drag it by.
    var live = true
    /// A resize or move in progress: where it started from, and when.
    var fromSize: CGSize?
    var fromShift: CGSize?
    var fromScale: CGFloat?
    var changeAt = Date.distantPast

    static let standard = CGSize(width: 1000, height: 625)
    static let changeTime: TimeInterval = 0.35

    init(rect: CGRect, title: String?, begin: Date) {
        origin = rect.origin
        unit = rect.width / Self.standard.width
        self.title = title
        self.begin = begin
    }

    /// Where it is once any change has finished, as it shows on screen.
    var rect: CGRect {
        CGRect(x: origin.x + shift.width, y: origin.y + shift.height,
               width: size.width * unit * scale, height: size.height * unit * scale)
    }

    /// Where unit coordinates are drawn before any shift: what shapes are built against.
    var logicalRect: CGRect { CGRect(origin: origin, size: CGSize(width: size.width * unit, height: size.height * unit)) }

    /// The board at one instant, mid-change or not.
    struct Frame {
        let rect: CGRect
        let shift: CGSize
        let scale: CGFloat
        let origin: CGPoint

        /// Where a point built on the board (unshifted) shows on screen.
        func place(_ point: CGPoint) -> CGPoint {
            CGPoint(x: rect.minX + (point.x - origin.x) * scale, y: rect.minY + (point.y - origin.y) * scale)
        }

        /// What `place` does, for drawing.
        var transform: CGAffineTransform {
            CGAffineTransform(translationX: rect.minX, y: rect.minY).scaledBy(x: scale, y: scale)
                .translatedBy(x: -origin.x, y: -origin.y)
        }

        /// The board's card where shapes are built, at this instant's size.
        var logicalRect: CGRect {
            CGRect(origin: origin, size: CGSize(width: rect.width / scale, height: rect.height / scale))
        }
    }

    func frame(at date: Date) -> Frame {
        guard fromSize != nil || fromShift != nil || fromScale != nil else {
            return Frame(rect: rect, shift: shift, scale: scale, origin: origin)
        }
        let q = CursorEase.inOut(CursorEase.progress(date, changeAt, Self.changeTime))
        func mix(_ a: CGSize, _ b: CGSize) -> CGSize {
            CGSize(width: a.width + (b.width - a.width) * q, height: a.height + (b.height - a.height) * q)
        }
        let size = mix(fromSize ?? self.size, self.size)
        let shift = mix(fromShift ?? self.shift, self.shift)
        let scale = (fromScale ?? self.scale) + (self.scale - (fromScale ?? self.scale)) * q
        return Frame(rect: CGRect(x: origin.x + shift.width, y: origin.y + shift.height,
                                  width: size.width * unit * scale, height: size.height * unit * scale),
                     shift: shift, scale: scale, origin: origin)
    }

    /// Where a point built on the board shows once any change has finished.
    func place(_ point: CGPoint) -> CGPoint { frame(at: .distantFuture).place(point) }

    /// A point on screen, as a point built on the board (the inverse of `place`).
    func logical(_ point: CGPoint) -> CGPoint {
        let box = rect
        return CGPoint(x: origin.x + (point.x - box.minX) / scale, y: origin.y + (point.y - box.minY) / scale)
    }

    /// Grows (or shrinks) and moves smoothly, starting at `date`.
    mutating func change(size newSize: CGSize, shift newShift: CGSize, scale newScale: CGFloat? = nil, at date: Date) {
        let now = frame(at: date)
        fromSize = CGSize(width: now.rect.width / (unit * now.scale), height: now.rect.height / (unit * now.scale))
        fromShift = now.shift
        fromScale = now.scale
        size = newSize
        shift = newShift
        scale = newScale ?? scale
        changeAt = date
    }

    /// Dragged by hand: it follows the pointer exactly.
    mutating func move(to newShift: CGSize) {
        fromSize = nil
        fromShift = nil
        fromScale = nil
        shift = newShift
        dragged = true
    }

    /// Full size at its first spot and already drawn: for saving it as a picture or a video.
    var flattened: CursorBoard {
        var flat = self
        flat.fromSize = nil
        flat.fromShift = nil
        flat.fromScale = nil
        flat.shift = .zero
        flat.scale = 1
        flat.begin = .distantPast
        flat.live = false
        return flat
    }

    /// A point in overlay points, in board units (nil when it's off the board).
    func units(of point: CGPoint) -> CGPoint? {
        let box = rect
        guard box.contains(point) else { return nil }
        return CGPoint(x: (point.x - box.minX) / (unit * scale), y: (point.y - box.minY) / (unit * scale))
    }
}

struct CursorMove {
    let tag: String
    let begin: Date
    let duration: TimeInterval
    let by: CGPoint
    let rotate: CGFloat // radians, as CoreGraphics measures them (clockwise on screen)
    let around: CGPoint
    let scale: CGFloat
}

/// Where the pen (Cursor's pointer) is over time while it draws.
struct CursorPenSegment {
    enum Kind {
        case travel(CGPoint, CGPoint)
        case trace(Path)
        case write(CGPoint, CGPoint)
        /// Riding a moving shape's end while t sweeps.
        case follow(CursorLive, CGPoint)
    }
    let begin: Date
    let end: Date
    let kind: Kind
    /// In board coordinates, so it moves with the board.
    var onBoard = false
}

/// A graph's frame: a plot area and the data ranges it shows. Shapes drawn `on` it give data coordinates.
struct CursorAxes {
    /// The plot area, in the drawing's own coordinates (board units or screenshot pixels).
    let rect: CGRect
    let x: (lo: Double, hi: Double)
    let y: (lo: Double, hi: Double)

    init(rect: CGRect, x: (Double, Double), y: (Double, Double)) {
        self.rect = rect
        self.x = Self.ordered(x)
        self.y = Self.ordered(y)
    }

    private static func ordered(_ range: (Double, Double)) -> (lo: Double, hi: Double) {
        let lo = min(range.0, range.1), hi = max(range.0, range.1)
        return hi - lo > 1e-12 ? (lo, hi) : (lo, lo + 1)
    }

    /// A data point → the drawing's own coordinates.
    func place(_ point: CGPoint) -> CGPoint {
        CGPoint(x: rect.minX + CGFloat((Double(point.x) - x.lo) / (x.hi - x.lo)) * rect.width,
                y: rect.maxY - CGFloat((Double(point.y) - y.lo) / (y.hi - y.lo)) * rect.height)
    }
}

/// Something an arrow can join, in overlay points: a node's outline, or any named shape's bounds.
struct CursorTarget {
    var rect: CGRect
    var shape: String
}

// MARK: - SVG path data

/// SVG path data ("M 10 10 C 20 0, 40 0, 50 10 Z") in the model's coordinates, turned into a Path through `map`.
/// All commands, absolute and relative: M L H V C S Q T A Z.
enum CursorPathData {
    static func path(_ data: String, map: (CGPoint) -> CGPoint) -> Path? {
        var scanner = Scanner(data.replacingOccurrences(of: "−", with: "-"))
        var path = Path()
        var current = CGPoint.zero, start = CGPoint.zero
        var lastCubic: CGPoint?, lastQuad: CGPoint?
        var command: Character?
        var drew = false

        func point(_ relative: Bool) -> CGPoint? {
            guard let x = scanner.number(), let y = scanner.number() else { return nil }
            return relative ? CGPoint(x: current.x + x, y: current.y + y) : CGPoint(x: x, y: y)
        }

        parsing: while !scanner.atEnd {
            if let letter = scanner.command() {
                command = letter
            } else if command == nil || command == "Z" || command == "z" {
                break // numbers with no command to give them meaning
            }
            guard let letter = command else { break }
            let relative = letter.isLowercase
            var cubic: CGPoint?, quad: CGPoint?
            switch letter {
            case "M", "m":
                guard let p = point(relative) else { break parsing }
                path.move(to: map(p))
                current = p
                start = p
                command = relative ? "l" : "L" // pairs after a moveto are lines
            case "L", "l":
                guard let p = point(relative) else { break parsing }
                path.addLine(to: map(p))
                current = p
                drew = true
            case "H", "h":
                guard let x = scanner.number() else { break parsing }
                current = CGPoint(x: relative ? current.x + x : x, y: current.y)
                path.addLine(to: map(current))
                drew = true
            case "V", "v":
                guard let y = scanner.number() else { break parsing }
                current = CGPoint(x: current.x, y: relative ? current.y + y : y)
                path.addLine(to: map(current))
                drew = true
            case "C", "c":
                guard let c1 = point(relative), let c2 = point(relative), let p = point(relative) else { break parsing }
                path.addCurve(to: map(p), control1: map(c1), control2: map(c2))
                cubic = c2
                current = p
                drew = true
            case "S", "s":
                let c1 = lastCubic.map { CGPoint(x: 2 * current.x - $0.x, y: 2 * current.y - $0.y) } ?? current
                guard let c2 = point(relative), let p = point(relative) else { break parsing }
                path.addCurve(to: map(p), control1: map(c1), control2: map(c2))
                cubic = c2
                current = p
                drew = true
            case "Q", "q":
                guard let c = point(relative), let p = point(relative) else { break parsing }
                path.addQuadCurve(to: map(p), control: map(c))
                quad = c
                current = p
                drew = true
            case "T", "t":
                let c = lastQuad.map { CGPoint(x: 2 * current.x - $0.x, y: 2 * current.y - $0.y) } ?? current
                guard let p = point(relative) else { break parsing }
                path.addQuadCurve(to: map(p), control: map(c))
                quad = c
                current = p
                drew = true
            case "A", "a":
                guard let rx = scanner.number(), let ry = scanner.number(), let turn = scanner.number(),
                      let large = scanner.flag(), let sweep = scanner.flag(), let p = point(relative) else { break parsing }
                for q in arc(from: current, rx: rx, ry: ry, rotation: turn, large: large, sweep: sweep, to: p) {
                    path.addLine(to: map(q))
                }
                current = p
                drew = true
            case "Z", "z":
                path.closeSubpath()
                current = start
            default:
                break parsing
            }
            lastCubic = cubic
            lastQuad = quad
        }
        return drew ? path : nil
    }

    /// An SVG elliptical arc as points along it (the start excluded), in the same coordinates it's given in.
    static func arc(from p0: CGPoint, rx: CGFloat, ry: CGFloat, rotation: CGFloat, large: Bool, sweep: Bool, to p1: CGPoint) -> [CGPoint] {
        guard hypot(p1.x - p0.x, p1.y - p0.y) > 0.0001 else { return [] }
        var rx = abs(rx), ry = abs(ry)
        guard rx > 0.0001, ry > 0.0001 else { return [p1] }
        let phi = rotation * .pi / 180
        let cosPhi = cos(phi), sinPhi = sin(phi)
        let dx = (p0.x - p1.x) / 2, dy = (p0.y - p1.y) / 2
        let x1 = cosPhi * dx + sinPhi * dy, y1 = -sinPhi * dx + cosPhi * dy
        let lambda = (x1 * x1) / (rx * rx) + (y1 * y1) / (ry * ry)
        if lambda > 1 { rx *= sqrt(lambda); ry *= sqrt(lambda) }
        let numerator = rx * rx * ry * ry - rx * rx * y1 * y1 - ry * ry * x1 * x1
        let denominator = rx * rx * y1 * y1 + ry * ry * x1 * x1
        var coefficient = denominator > 0 ? sqrt(max(0, numerator / denominator)) : 0
        if large == sweep { coefficient = -coefficient }
        let cx1 = coefficient * rx * y1 / ry, cy1 = -coefficient * ry * x1 / rx
        let cx = cosPhi * cx1 - sinPhi * cy1 + (p0.x + p1.x) / 2
        let cy = sinPhi * cx1 + cosPhi * cy1 + (p0.y + p1.y) / 2
        func angle(_ ux: CGFloat, _ uy: CGFloat, _ vx: CGFloat, _ vy: CGFloat) -> CGFloat { atan2(ux * vy - uy * vx, ux * vx + uy * vy) }
        let theta = angle(1, 0, (x1 - cx1) / rx, (y1 - cy1) / ry)
        var delta = angle((x1 - cx1) / rx, (y1 - cy1) / ry, (-x1 - cx1) / rx, (-y1 - cy1) / ry)
        if !sweep, delta > 0 { delta -= 2 * .pi } else if sweep, delta < 0 { delta += 2 * .pi }
        let steps = max(4, Int(abs(delta) / (.pi / 30)))
        var points: [CGPoint] = []
        for index in 1...steps {
            let t = theta + delta * CGFloat(index) / CGFloat(steps)
            points.append(CGPoint(x: cx + rx * cos(t) * cosPhi - ry * sin(t) * sinPhi,
                                  y: cy + rx * cos(t) * sinPhi + ry * sin(t) * cosPhi))
        }
        points[points.count - 1] = p1
        return points
    }

    private struct Scanner {
        private let bytes: [UInt8]
        private var index = 0

        init(_ text: String) { bytes = Array(text.utf8) }

        private mutating func skip() {
            while index < bytes.count, [0x20, 0x2C, 0x09, 0x0A, 0x0D].contains(bytes[index]) { index += 1 }
        }

        var atEnd: Bool {
            mutating get {
                skip()
                return index >= bytes.count
            }
        }

        mutating func command() -> Character? {
            skip()
            guard index < bytes.count else { return nil }
            let byte = bytes[index]
            guard "MmLlHhVvCcSsQqTtAaZz".utf8.contains(byte) else { return nil }
            index += 1
            return Character(UnicodeScalar(byte))
        }

        mutating func number() -> CGFloat? {
            skip()
            let start = index
            if index < bytes.count, bytes[index] == 0x2B || bytes[index] == 0x2D { index += 1 }
            var digits = false, dot = false
            while index < bytes.count {
                let byte = bytes[index]
                if byte >= 0x30 && byte <= 0x39 {
                    digits = true
                    index += 1
                } else if byte == 0x2E, !dot {
                    dot = true
                    index += 1
                } else {
                    break
                }
            }
            if digits, index < bytes.count, bytes[index] == 0x65 || bytes[index] == 0x45 {
                var next = index + 1
                if next < bytes.count, bytes[next] == 0x2B || bytes[next] == 0x2D { next += 1 }
                if next < bytes.count, bytes[next] >= 0x30, bytes[next] <= 0x39 {
                    index = next
                    while index < bytes.count, bytes[index] >= 0x30, bytes[index] <= 0x39 { index += 1 }
                }
            }
            guard digits, let value = Double(String(decoding: bytes[start..<index], as: UTF8.self)), value.isFinite else {
                index = start
                return nil
            }
            return CGFloat(value)
        }

        /// An arc flag: a single 0 or 1, which may run straight into the next number.
        mutating func flag() -> Bool? {
            skip()
            guard index < bytes.count, bytes[index] == 0x30 || bytes[index] == 0x31 else { return nil }
            defer { index += 1 }
            return bytes[index] == 0x31
        }
    }
}

// MARK: - Building ink from a spec

/// Turns shape specs into ink in overlay points. `map` converts the model's coordinates (screenshot pixels, or
/// board units) to points; `unit` is how many points one of the model's units is. Graphs and nodes registered
/// with `register` let later shapes give data coordinates, or join them with arrows.
struct CursorInkBuilder {
    let map: (CGPoint) -> CGPoint
    let unit: CGFloat
    let onBoard: Bool
    let maxTextWidth: CGFloat
    var axes: [String: CursorAxes] = [:]
    var lastAxes: String?
    var targets: [String: CursorTarget] = [:]
    /// What's drawn already where this step draws, so labels find a clear spot.
    var occupied = CursorOccupancy()

    static let axesTypes: Set<String> = ["axes", "axis", "plane"]
    static let functionTypes: Set<String> = ["function", "plot", "fn", "graph"]
    static let areaTypes: Set<String> = ["area", "shade", "region", "integral", "fill_between"]
    static let barTypes: Set<String> = ["bars", "bar", "histogram", "columns"]
    static let nodeTypes: Set<String> = ["node", "state", "block"]
    static let textTypes: Set<String> = ["text", "label", "math"]

    /// Remembers an axes spec's frame so shapes can be drawn `on` it, and a node's outline so arrows can join it.
    mutating func register(_ spec: CursorShapeSpec) {
        if Self.axesTypes.contains(spec.type) {
            let fallback = onBoard ? CGRect(x: 130, y: 110, width: 720, height: 420) : CGRect(x: 200, y: 200, width: 600, height: 360)
            let frame = CursorAxes(rect: spec.rect ?? fallback, x: spec.xRange ?? (0, 10), y: spec.yRange ?? (0, 1))
            let id = spec.id ?? "graph"
            axes[id] = frame
            lastAxes = id
        } else if Self.nodeTypes.contains(spec.type), let id = spec.id, let (box, shape) = nodeBox(spec, place: placer(for: spec)) {
            targets[id] = CursorTarget(rect: box, shape: shape)
        }
    }

    /// Takes note of what a shape drew, for the labels that come after it to keep clear of.
    mutating func note(_ inks: [CursorInk]) {
        for ink in inks { occupied.add(ink) }
    }

    /// Any other named shape becomes something arrows can join too.
    mutating func remember(_ spec: CursorShapeSpec, _ inks: [CursorInk]) {
        guard let id = spec.id, !Self.nodeTypes.contains(spec.type), !Self.axesTypes.contains(spec.type) else { return }
        var bounds = CGRect.null
        for ink in inks where !ink.placeholder { bounds = bounds.union(ink.bounds) }
        if !bounds.isNull { targets[id] = CursorTarget(rect: bounds, shape: "box") }
    }

    /// The graph a shape is drawn on, if any. Plots, areas and bars without `on` use the latest graph.
    private func graph(for spec: CursorShapeSpec) -> (CursorAxes?, missing: Bool) {
        if let on = spec.on {
            if let frame = axes[on] { return (frame, false) }
            return (nil, true)
        }
        if Self.functionTypes.contains(spec.type) || Self.areaTypes.contains(spec.type) || Self.barTypes.contains(spec.type)
            || Self.planeTypes.contains(spec.type) {
            if let last = lastAxes, let frame = axes[last] { return (frame, false) }
            return (nil, true)
        }
        return (nil, false)
    }

    private func placer(for spec: CursorShapeSpec) -> (CGPoint) -> CGPoint {
        let (graph, _) = graph(for: spec)
        return graph.map { frame in { map(frame.place($0)) } } ?? map
    }

    /// Where copy k of a repeated shape goes: shifted by k times `by`, turned and scaled k times around the pivot.
    private func copyTransform(_ spec: CursorShapeSpec, _ k: Int, around pivot: CGPoint) -> CGAffineTransform {
        let place = placer(for: spec)
        let zero = place(.zero), step = place(spec.copyBy)
        let delta = CGPoint(x: step.x - zero.x, y: step.y - zero.y)
        let turn = -spec.copyRotate * CGFloat(k) * .pi / 180
        let grow = pow(spec.copyScale, CGFloat(k))
        return CGAffineTransform(translationX: -pivot.x, y: -pivot.y)
            .concatenating(CGAffineTransform(scaleX: grow, y: grow))
            .concatenating(CGAffineTransform(rotationAngle: turn))
            .concatenating(CGAffineTransform(translationX: pivot.x + delta.x * CGFloat(k), y: pivot.y + delta.y * CGFloat(k)))
    }

    /// A repeated shape whose formulas use n: copy n is drawn from them with n = 0, 1, 2…, like the steps of an
    /// algorithm (the iterates of gradient descent, the rectangles of a Riemann sum, a family of curves x^n).
    private func series(_ spec: CursorShapeSpec) -> [CursorInk] {
        var inks: [CursorInk] = []
        // A label that's the same for every copy is written once; each copy's label keeps clear of the ones before.
        let labelsEach = CursorJSON.string(spec.json["label"]).map(CursorMath.usesIndex) ?? false
        // by, rotate and scale still apply, step by step, around where the first copy is.
        let moves = spec.copyBy != .zero || spec.copyRotate != 0 || spec.copyScale != 1
        var pivot: CGPoint?
        var builder = self
        for k in 0..<spec.copies {
            guard var copy = k == 0 ? spec : CursorShapeSpec(json: spec.json, t: spec.time, n: Double(k)) else { continue }
            if k > 0, !labelsEach { copy.label = nil }
            var built = builder.buildOriginal(copy)
            if moves {
                if pivot == nil {
                    var bounds = CGRect.null
                    for ink in built where !ink.placeholder { bounds = bounds.union(ink.bounds) }
                    pivot = spec.copyAround.map(placer(for: spec)) ?? (bounds.isNull ? .zero : CGPoint(x: bounds.midX, y: bounds.midY))
                }
                if k > 0, let pivot { built = built.map { $0.transformed(copyTransform(spec, k, around: pivot)) } }
            }
            for var ink in built {
                ink.echo = k
                ink.series = true
                builder.occupied.add(ink)
                inks.append(ink)
            }
        }
        return inks
    }

    /// The shape, plus its copies (repeat) and its mirror image, which are drawn alongside it.
    func build(_ spec: CursorShapeSpec) -> [CursorInk] {
        if spec.indexed, spec.copies > 1 { return series(spec) }
        let inks = buildOriginal(spec)
        guard !inks.isEmpty, spec.copies > 1 || spec.mirror != nil, !spec.dynamic else { return inks }
        let place = placer(for: spec)
        var bounds = CGRect.null
        for ink in inks { bounds = bounds.union(ink.bounds) }
        let pivot = spec.copyAround.map(place) ?? CGPoint(x: bounds.midX, y: bounds.midY)
        var copies: [CursorInk] = []
        var echo = 0
        for k in stride(from: 1, to: spec.copies, by: 1) {
            let transform = copyTransform(spec, k, around: pivot)
            echo += 1
            copies += inks.map { ink in
                var copy = ink.transformed(transform)
                copy.echo = echo
                return copy
            }
        }
        if let mirror = spec.mirror {
            let reflect = mirror.transform(place)
            var groups = [inks]
            var index = 0
            while index < copies.count {
                groups.append(Array(copies[index..<min(copies.count, index + inks.count)]))
                index += inks.count
            }
            for group in groups {
                echo += 1
                copies += group.map { ink in
                    var copy = ink.transformed(reflect)
                    copy.echo = echo
                    return copy
                }
            }
        }
        return inks + copies
    }

    func blank(_ spec: CursorShapeSpec) -> CursorInk {
        var ink = CursorInk()
        ink.tag = spec.id
        ink.kind = spec.type
        ink.onBoard = onBoard
        ink.dashed = spec.dashed
        ink.fill = CursorFill(spec.fill)
        ink.halo = !onBoard
        ink.width = (spec.weight == "thin" ? 1.3 : spec.weight == "bold" ? 3.4 : 2.2) + (onBoard ? 0 : 0.2)
        return ink
    }

    func finish(_ ink: inout CursorInk, ends: (CGPoint, CGPoint)? = nil) {
        ink.start = ends?.0 ?? Self.point(on: ink.path, at: 0) ?? .zero
        ink.end = ends?.1 ?? Self.point(on: ink.path, at: 1) ?? .zero
        ink.bounds = (ink.region ?? ink.path).boundingRect
        ink.length = Self.length(of: ink.path)
    }

    private func buildOriginal(_ spec: CursorShapeSpec) -> [CursorInk] {
        let (graph, missing) = graph(for: spec)
        if missing { return [] }
        if Self.axesTypes.contains(spec.type) {
            guard let frame = axes[spec.id ?? "graph"] else { return [] }
            return buildAxes(spec, frame)
        }
        let place: (CGPoint) -> CGPoint = graph.map { frame in { map(frame.place($0)) } } ?? map
        let scale = graph.map { unit * $0.rect.width / CGFloat($0.x.hi - $0.x.lo) } ?? unit

        var ink = blank(spec)
        let points = spec.points.map(place)
        var labelPoint: CGPoint?
        var ends: (CGPoint, CGPoint)?

        switch spec.type {
        case "line", "arrow", "polyline", "segment", "connector":
            if let from = spec.fromID, let to = spec.toID {
                guard let a = targets[from], let b = targets[to] else { return [] }
                let (start, end, control) = connect(a, b, bend: spec.bend)
                var path = Path()
                path.move(to: start)
                if let control { path.addQuadCurve(to: end, control: control) } else { path.addLine(to: end) }
                ink.path = path
                ends = (start, end)
            } else {
                guard points.count >= 2 else { return [] }
                if abs(spec.bend) > 0.001, points.count == 2 {
                    var path = Path()
                    path.move(to: points[0])
                    path.addQuadCurve(to: points[1], control: Self.bendPoint(points[0], points[1], spec.bend))
                    ink.path = path
                } else {
                    ink.path = Self.polyline(points)
                }
            }
        case "path", "svg":
            guard let data = spec.d, let path = CursorPathData.path(data, map: place), !path.isEmpty else { return [] }
            ink.path = path
            ink.closed = ink.fill != .none || data.range(of: "z", options: .caseInsensitive) != nil
        case "polygon", "triangle", "shape":
            guard points.count >= 3 else { return [] }
            ink.path = Self.polyline(points, closed: true)
            ink.closed = true
        case "rect", "rectangle", "square", "box":
            guard let rect = mappedRect(spec, place) else { return [] }
            ink.path = Self.polyline([CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.minY),
                                      CGPoint(x: rect.maxX, y: rect.maxY), CGPoint(x: rect.minX, y: rect.maxY)], closed: true)
            ink.closed = true
        case "highlight", "outline":
            guard let rect = mappedRect(spec, place)?.insetBy(dx: -5, dy: -5) else { return [] }
            ink.path = Path(roundedRect: rect, cornerRadius: 8, style: .continuous)
            ink.closed = true
            ink.width = onBoard ? 2.2 : 2.6
        case "circle":
            guard let center = spec.center.map(place), let radius = spec.radius else { return [] }
            ink.path = Self.arc(center: center, rx: radius * scale, ry: radius * scale, from: 90, to: -270)
            ink.closed = true
        case "ellipse", "oval":
            guard let rect = mappedRect(spec, place) else { return [] }
            ink.path = Self.arc(center: CGPoint(x: rect.midX, y: rect.midY), rx: rect.width / 2, ry: rect.height / 2, from: 90, to: -270)
            ink.closed = true
        case "arc":
            guard let center = spec.center.map(place), let radius = spec.radius else { return [] }
            ink.path = Self.arc(center: center, rx: radius * scale, ry: radius * scale, from: spec.startAngle, to: spec.endAngle)
        case "curve", "spline":
            guard points.count >= 2 else { return [] }
            ink.path = Self.curve(points)
        case "dot", "point":
            guard let center = spec.center.map(place) ?? points.first else { return [] }
            var r: CGFloat = spec.weight == "bold" ? 5.5 : spec.weight == "thin" ? 3 : 4.2
            // A size of its own (a particle's weight, a growing population), in board units even on a graph, as a
            // plot's markers are; 0 hides it.
            if let radius = spec.radius, radius.isFinite { r = min(60, max(0.01, radius * unit)) }
            ink.path = Path(ellipseIn: CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2))
            ink.closed = true
            ink.fill = .solid
            ink.width = 1
            ink.dashed = false
            ink.pops = true
            ends = (center, center)
        case "angle":
            guard points.count >= 3 else { return [] }
            let (path, label) = Self.angleMarker(points[0], points[1], points[2], right: spec.right)
            ink.path = path
            ink.width = min(ink.width, 1.8)
            ink.fill = .none
            labelPoint = label
        case _ where Self.textTypes.contains(spec.type):
            guard let string = spec.text, let anchor = spec.center.map(place) ?? points.first else { return [] }
            ink.text = makeText(string, at: anchor, size: spec.size, align: spec.align)
            // Words never sit across a line or on other words: a few points over is enough. Moving words keep still.
            if !spec.dynamic, let text = ink.text { ink.text = clear(text) }
            ink.fill = .none
            setTextEnds(&ink)
            return [ink]
        case _ where Self.nodeTypes.contains(spec.type):
            return buildNode(spec, place: place)
        case "callout", "leader", "pointer":
            return buildCallout(spec, place: place)
        case "flow", "stream", "particles":
            let path: Path
            if let data = spec.d, let parsed = CursorPathData.path(data, map: place), !parsed.isEmpty {
                path = parsed
            } else if points.count >= 2 {
                path = Self.curve(points)
            } else {
                return []
            }
            ink.path = path
            ink.fill = .none
            ink.dashed = true
            ink.faint = true
            ink.width = onBoard ? 1.3 : 1.6
            ink.flow = CursorFlow(path: path, count: spec.count, speed: spec.speed, seconds: spec.seconds)
        case _ where Self.barTypes.contains(spec.type):
            guard let frame = graph else { return [] }
            return buildBars(spec, frame)
        case _ where Self.functionTypes.contains(spec.type):
            guard let frame = graph, let f = spec.expr, let (lo, hi) = span(spec, frame) else { return [] }
            let runs = sample(f, frame, lo, hi, t: spec.time, n: spec.index)
            guard let first = runs.first?.first, let last = runs.last?.last else { return [] }
            var path = Path()
            for run in runs where run.count >= 2 { path.move(to: run[0]); run.dropFirst().forEach { path.addLine(to: $0) } }
            if runs.allSatisfy({ $0.count < 2 }) { path.move(to: first); path.addLine(to: first) }
            ink.path = path
            ink.fill = .none
            ink.clip = plotRect(frame).insetBy(dx: -3, dy: -3)
            ink.axisLine = map(frame.place(CGPoint(x: frame.x.lo, y: min(max(0, frame.y.lo), frame.y.hi)))).y
            ink.traceCap = 1.0
            ends = (first, last)
        case _ where Self.planeTypes.contains(spec.type):
            guard let frame = graph else { return [] }
            return buildPlane(spec, frame)
        case _ where Self.areaTypes.contains(spec.type):
            guard let frame = graph, let (lo, hi) = span(spec, frame) else { return [] }
            let upper = spec.expr, lower = spec.expr2
            let baseline = min(max(0, frame.y.lo), frame.y.hi)
            let count = sampleCount(frame, lo, hi)
            var top: [CGPoint] = [], bottom: [CGPoint] = []
            for index in 0...count {
                let x = lo + (hi - lo) * Double(index) / Double(count)
                var a = upper.map { $0(x: x, t: spec.time, n: spec.index) } ?? baseline
                var b = lower.map { $0(x: x, t: spec.time, n: spec.index) } ?? baseline
                if !a.isFinite { a = baseline }
                if !b.isFinite { b = baseline }
                top.append(place(CGPoint(x: x, y: clampY(a, frame))))
                bottom.append(place(CGPoint(x: x, y: clampY(b, frame))))
            }
            guard top.count >= 2 else { return [] }
            ink.path = Self.polyline(top)
            ink.region = Self.polyline(top + bottom.reversed(), closed: true)
            if ink.fill == .none { ink.fill = .light }
            ink.stroked = spec.outline
            ink.clip = plotRect(frame).insetBy(dx: -1, dy: -1)
            ink.traceCap = 0.95
            ends = (top[0], top[top.count - 1])
            if let region = ink.region {
                let box = region.boundingRect
                labelPoint = CGPoint(x: box.midX, y: box.midY)
            }
        default:
            return []
        }

        finish(&ink, ends: ends)
        // On a graph, strokes stay in the graph: steps that diverge run out of the plot, not off the board. Words don't.
        if let frame = graph, ink.clip == nil, ink.text == nil, ink.flow == nil {
            ink.clip = plotRect(frame).insetBy(dx: -10, dy: -10)
        }

        if ["line", "arrow", "polyline", "segment", "connector", "arc", "curve", "spline", "path", "svg"].contains(spec.type)
            || ink.flow != nil {
            if spec.arrow == "end" || spec.arrow == "both" {
                ink.heads.append(Self.head(on: ink.path, length: ink.length, atEnd: true))
            }
            if spec.arrow == "start" || spec.arrow == "both" {
                ink.heads.append(Self.head(on: ink.path, length: ink.length, atEnd: false))
            }
        }

        if let label = spec.label {
            let along: [CGFloat] = Self.functionTypes.contains(spec.type) ? [0.86, 0.7, 0.95, 0.5] : [0.5, 0.3, 0.7]
            let point = spec.labelAt.map(place) ?? labelPoint
                ?? clearLabelPoint(label, for: ink, joined: spec.fromID != nil || spec.toID != nil, along: along)
            ink.label = CursorInkLabel(text: label, point: point, chip: !onBoard)
        }
        return [ink]
    }

    private func setTextEnds(_ ink: inout CursorInk) {
        guard let frame = ink.text?.frame else { return }
        ink.start = CGPoint(x: frame.minX, y: frame.maxY - 3)
        ink.end = CGPoint(x: frame.maxX, y: frame.maxY - 3)
        ink.bounds = frame
    }

    // MARK: Diagrams

    /// A box (or circle, diamond, pill) around a few words, which arrows can join by id.
    private func buildNode(_ spec: CursorShapeSpec, place: (CGPoint) -> CGPoint) -> [CursorInk] {
        guard let (box, shape) = nodeBox(spec, place: place) else { return [] }
        var outline = blank(spec)
        outline.path = Self.outline(box, shape: shape)
        outline.closed = true
        finish(&outline)
        var inks = [outline]
        if let string = spec.text ?? spec.label {
            var words = blank(spec)
            words.fill = .none
            words.dashed = false
            words.text = makeText(string, at: CGPoint(x: box.midX, y: box.midY), size: spec.size, align: "center")
            setTextEnds(&words)
            inks.append(words)
        }
        return inks
    }

    /// A node's outline in overlay points: sized to its words, unless it's given a rect or a size.
    func nodeBox(_ spec: CursorShapeSpec, place: (CGPoint) -> CGPoint) -> (CGRect, String)? {
        let known = ["box", "rect", "square", "round", "rounded", "circle", "ellipse", "oval", "diamond", "pill", "capsule"]
        let shape = known.contains(spec.outlineShape) ? spec.outlineShape : "round"
        if let rect = mappedRect(spec, place) { return (rect, shape) }
        guard let center = spec.center.map(place) ?? spec.points.first.map(place) else { return nil }
        if let size = spec.nodeSize {
            let w = size.width * unit, h = size.height * unit
            return (CGRect(x: center.x - w / 2, y: center.y - h / 2, width: w, height: h), shape)
        }
        let words = makeText(spec.text ?? spec.label ?? "", at: center, size: spec.size, align: "center").frame
        var w = max(words.width + 30, 64), h = max(words.height + 18, 40)
        switch shape {
        case "circle": w = max(w, h) * 1.15; h = w
        case "ellipse", "oval": w *= 1.25; h *= 1.35
        case "diamond": w *= 1.55; h *= 1.7
        default: break
        }
        return (CGRect(x: center.x - w / 2, y: center.y - h / 2, width: w, height: h), shape)
    }

    static func outline(_ rect: CGRect, shape: String) -> Path {
        switch shape {
        case "box", "rect", "square":
            return polyline([CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.minY),
                             CGPoint(x: rect.maxX, y: rect.maxY), CGPoint(x: rect.minX, y: rect.maxY)], closed: true)
        case "circle", "ellipse", "oval":
            return arc(center: CGPoint(x: rect.midX, y: rect.midY), rx: rect.width / 2, ry: rect.height / 2, from: 90, to: -270)
        case "diamond":
            return polyline([CGPoint(x: rect.midX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.midY),
                             CGPoint(x: rect.midX, y: rect.maxY), CGPoint(x: rect.minX, y: rect.midY)], closed: true)
        case "pill", "capsule":
            return Path(roundedRect: rect, cornerRadius: min(rect.width, rect.height) / 2, style: .continuous)
        default:
            return Path(roundedRect: rect, cornerRadius: min(12, rect.height / 3), style: .continuous)
        }
    }

    /// Where an arrow between two things starts and ends: on their outlines, facing each other (or facing the
    /// bend, when it curves).
    private func connect(_ a: CursorTarget, _ b: CursorTarget, bend: CGFloat) -> (CGPoint, CGPoint, CGPoint?) {
        let ca = CGPoint(x: a.rect.midX, y: a.rect.midY), cb = CGPoint(x: b.rect.midX, y: b.rect.midY)
        let control = abs(bend) > 0.001 ? Self.bendPoint(ca, cb, bend) : nil
        let start = Self.edge(of: a, toward: control ?? cb, gap: 6)
        let end = Self.edge(of: b, toward: control ?? ca, gap: 6)
        return (start, end, control)
    }

    static func bendPoint(_ a: CGPoint, _ b: CGPoint, _ bend: CGFloat) -> CGPoint {
        let dx = b.x - a.x, dy = b.y - a.y
        return CGPoint(x: (a.x + b.x) / 2 + dy * bend, y: (a.y + b.y) / 2 - dx * bend)
    }

    static func edge(of target: CursorTarget, toward point: CGPoint, gap: CGFloat) -> CGPoint {
        let c = CGPoint(x: target.rect.midX, y: target.rect.midY)
        let dx = point.x - c.x, dy = point.y - c.y
        guard abs(dx) > 0.01 || abs(dy) > 0.01 else { return c }
        let hw = target.rect.width / 2 + gap, hh = target.rect.height / 2 + gap
        let t: CGFloat
        switch target.shape {
        case "circle", "ellipse", "oval": t = 1 / sqrt(pow(dx / hw, 2) + pow(dy / hh, 2))
        case "diamond": t = 1 / (abs(dx) / hw + abs(dy) / hh)
        default: t = min(abs(dx) > 0.01 ? hw / abs(dx) : .infinity, abs(dy) > 0.01 ? hh / abs(dy) : .infinity)
        }
        let k = min(t, 1)
        return CGPoint(x: c.x + dx * k, y: c.y + dy * k)
    }

    /// A label joined to what it names by a thin leader line: a dot on the part, the line, then the words.
    private func buildCallout(_ spec: CursorShapeSpec, place: (CGPoint) -> CGPoint) -> [CursorInk] {
        guard let string = spec.text ?? spec.label, let target = spec.center.map(place) ?? spec.points.first.map(place) else { return [] }
        let spot = spec.textAt.map(place) ?? CGPoint(x: target.x + 70 * unit, y: target.y - 50 * unit)
        var dot = blank(spec)
        let r: CGFloat = onBoard ? 3.2 : 3.6
        dot.path = Path(ellipseIn: CGRect(x: target.x - r, y: target.y - r, width: r * 2, height: r * 2))
        dot.closed = true
        dot.fill = .solid
        dot.width = 1
        dot.dashed = false
        dot.pops = true
        finish(&dot, ends: (target, target))

        var line = blank(spec)
        line.fill = .none
        line.width = onBoard ? 1.3 : 1.7
        line.path = Self.polyline([target, spot])
        finish(&line)

        var words = blank(spec)
        words.fill = .none
        words.dashed = false
        let size = spec.size == "medium" ? "callout" : spec.size
        let probe = makeText(string, at: spot, size: size, align: "center").frame
        let dx = spot.x - target.x, dy = spot.y - target.y
        if abs(dx) < abs(dy) * 0.4 {
            // A mostly vertical leader: the words sit centered just past its end.
            let y = spot.y + (dy < 0 ? -1 : 1) * (probe.height / 2 + 4)
            words.text = makeText(string, at: CGPoint(x: spot.x, y: y), size: size, align: "center")
        } else {
            let leftward = dx < 0
            words.text = makeText(string, at: CGPoint(x: spot.x + (leftward ? -6 : 6), y: spot.y), size: size,
                                  align: leftward ? "right" : "left")
        }
        setTextEnds(&words)
        return [dot, line, words]
    }

    /// Bars rising from a graph's x axis, one per [x, height].
    private func buildBars(_ spec: CursorShapeSpec, _ frame: CursorAxes) -> [CursorInk] {
        guard !spec.bars.isEmpty else { return [] }
        let xs = spec.bars.map(\.x).sorted()
        var gap = CGFloat.infinity
        for index in xs.indices.dropFirst() where xs[index] - xs[index - 1] > 1e-9 { gap = min(gap, xs[index] - xs[index - 1]) }
        if !gap.isFinite { gap = CGFloat(frame.x.hi - frame.x.lo) / 8 }
        let width = spec.barWidth ?? gap * 0.62
        let base = CGFloat(min(max(0, frame.y.lo), frame.y.hi))
        let axis = map(frame.place(CGPoint(x: frame.x.lo, y: base))).y
        let plot = plotRect(frame).insetBy(dx: -2, dy: -2)
        return spec.bars.enumerated().map { index, bar in
            var ink = blank(spec)
            ink.echo = index // they rise together, a beat apart, rather than one at a time
            if ink.fill == .none { ink.fill = .light }
            let top = CGFloat(clampY(Double(bar.y), frame))
            let corners = [CGPoint(x: bar.x - width / 2, y: base), CGPoint(x: bar.x - width / 2, y: top),
                           CGPoint(x: bar.x + width / 2, y: top), CGPoint(x: bar.x + width / 2, y: base)].map { map(frame.place($0)) }
            ink.path = Self.polyline(corners, closed: true)
            ink.closed = true
            ink.axisLine = axis
            ink.clip = plot
            finish(&ink)
            return ink
        }
    }

    // MARK: Graphs

    /// The plot area in overlay points.
    func plotRect(_ frame: CursorAxes) -> CGRect {
        let a = map(CGPoint(x: frame.rect.minX, y: frame.rect.minY)), b = map(CGPoint(x: frame.rect.maxX, y: frame.rect.maxY))
        return CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(b.x - a.x), height: abs(b.y - a.y))
    }

    /// Where a plot or area runs along x: its domain, kept inside the graph. Nil when that's empty.
    private func span(_ spec: CursorShapeSpec, _ frame: CursorAxes) -> (Double, Double)? {
        let lo = max(frame.x.lo, min(spec.domain?.0 ?? frame.x.lo, spec.domain?.1 ?? frame.x.hi))
        let hi = min(frame.x.hi, max(spec.domain?.0 ?? frame.x.lo, spec.domain?.1 ?? frame.x.hi))
        return hi - lo > (frame.x.hi - frame.x.lo) * 1e-6 ? (lo, hi) : nil
    }

    /// Fine enough that corners land within a point of where they should.
    private func sampleCount(_ frame: CursorAxes, _ lo: Double, _ hi: Double) -> Int {
        let width = plotRect(frame).width * CGFloat((hi - lo) / (frame.x.hi - frame.x.lo))
        return min(1400, max(24, Int(width / 0.9)))
    }

    private func clampY(_ y: Double, _ frame: CursorAxes) -> Double {
        let span = frame.y.hi - frame.y.lo
        return min(max(y, frame.y.lo - 3 * span), frame.y.hi + 3 * span)
    }

    /// The curve as runs of points, broken wherever it's undefined.
    private func sample(_ f: CursorExpr, _ frame: CursorAxes, _ lo: Double, _ hi: Double, t: Double, n: Double = 0) -> [[CGPoint]] {
        let count = sampleCount(frame, lo, hi)
        var runs: [[CGPoint]] = []
        var run: [CGPoint] = []
        for index in 0...count {
            let x = lo + (hi - lo) * Double(index) / Double(count)
            let y = f(x: x, t: t, n: n)
            guard y.isFinite else {
                if !run.isEmpty { runs.append(run); run = [] }
                continue
            }
            run.append(map(frame.place(CGPoint(x: x, y: clampY(y, frame)))))
        }
        if !run.isEmpty { runs.append(run) }
        return runs
    }

    /// An axis pair: each traced from its origin outward, with ticks and numbers appearing as the pen passes.
    private func buildAxes(_ spec: CursorShapeSpec, _ frame: CursorAxes) -> [CursorInk] {
        let plot = plotRect(frame)
        let zeroX = frame.x.lo <= 0 && 0 <= frame.x.hi ? 0 : frame.x.lo
        let zeroY = frame.y.lo <= 0 && 0 <= frame.y.hi ? 0 : frame.y.lo
        let origin = map(frame.place(CGPoint(x: zeroX, y: zeroY)))
        let over: CGFloat = 18
        let width: CGFloat = onBoard ? 1.6 : 1.9

        func axisInk(from a: CGPoint, to b: CGPoint, headAtEnd: Bool) -> CursorInk {
            var ink = CursorInk()
            ink.tag = spec.id
            ink.kind = spec.type
            ink.onBoard = onBoard
            ink.halo = !onBoard
            ink.width = width
            ink.path = Self.polyline([a, b])
            ink.start = a
            ink.end = b
            ink.length = hypot(b.x - a.x, b.y - a.y)
            ink.bounds = ink.path.boundingRect.insetBy(dx: -30, dy: -30)
            ink.heads = [Self.head(on: ink.path, length: ink.length, atEnd: headAtEnd)]
            ink.traceCap = 0.5
            return ink
        }

        // One L, the way you'd draw it by hand: down the y axis from its arrow, then out along the x axis.
        var yAxis = axisInk(from: CGPoint(x: origin.x, y: plot.minY - over), to: CGPoint(x: origin.x, y: plot.maxY), headAtEnd: false)
        if let label = spec.yLabel {
            yAxis.marks.append(CursorMark(at: 0, text: label, point: CGPoint(x: origin.x, y: yAxis.start.y - 8),
                                        anchor: .bottom, size: 15, muted: false))
        }
        for (value, text) in ticks(spec.yTicks, frame.y.lo, frame.y.hi, length: plot.height) {
            let y = map(frame.place(CGPoint(x: zeroX, y: value))).y
            guard abs(y - origin.y) > 1 else { continue } // the x axis already marks it
            let at = (y - yAxis.start.y) / max(1, yAxis.length)
            var tick = Path()
            tick.move(to: CGPoint(x: origin.x - 4, y: y))
            tick.addLine(to: CGPoint(x: origin.x + 4, y: y))
            yAxis.marks.append(CursorMark(at: at, path: tick))
            if spec.grid {
                var line = Path()
                line.move(to: CGPoint(x: plot.minX, y: y))
                line.addLine(to: CGPoint(x: plot.maxX, y: y))
                yAxis.marks.append(CursorMark(at: at, path: line, faint: true))
            }
            yAxis.marks.append(CursorMark(at: at, text: text, point: CGPoint(x: origin.x - 9, y: y), anchor: .trailing))
        }

        var xAxis = axisInk(from: CGPoint(x: plot.minX, y: origin.y), to: CGPoint(x: plot.maxX + over, y: origin.y), headAtEnd: true)
        for (value, text) in ticks(spec.xTicks, frame.x.lo, frame.x.hi, length: plot.width) {
            let x = map(frame.place(CGPoint(x: value, y: zeroY))).x
            let at = (x - xAxis.start.x) / max(1, xAxis.length)
            var tick = Path()
            tick.move(to: CGPoint(x: x, y: origin.y - 4))
            tick.addLine(to: CGPoint(x: x, y: origin.y + 4))
            xAxis.marks.append(CursorMark(at: at, path: tick))
            if spec.grid, abs(x - origin.x) > 1 {
                var line = Path()
                line.move(to: CGPoint(x: x, y: plot.minY))
                line.addLine(to: CGPoint(x: x, y: plot.maxY))
                xAxis.marks.append(CursorMark(at: at, path: line, faint: true))
            }
            let crossing = abs(value - zeroX) < 1e-9 && zeroX > frame.x.lo
            xAxis.marks.append(CursorMark(at: at, text: text,
                                        point: CGPoint(x: crossing ? x - 5 : x, y: origin.y + 8),
                                        anchor: crossing ? .topTrailing : .top))
        }
        if let label = spec.xLabel {
            xAxis.marks.append(CursorMark(at: 0.94, text: label, point: CGPoint(x: xAxis.end.x + 8, y: origin.y),
                                        anchor: .leading, size: 15, muted: false))
        }
        return [yAxis, xAxis]
    }

    private func ticks(_ spec: CursorTickSpec, _ lo: Double, _ hi: Double, length: CGFloat) -> [(Double, String)] {
        let values: [(Double, String?)]
        switch spec {
        case .none: return []
        case .auto: values = CursorMath.ticks(lo, hi, target: Double(max(3, min(10, length / 80)))).map { ($0, nil) }
        case .step(let step): values = CursorMath.ticks(lo, hi, step: step).map { ($0, nil) }
        case .values(let list): values = list.filter { $0.0 >= lo - 1e-9 && $0.0 <= hi + 1e-9 }
        }
        return values.prefix(30).map { ($0.0, $0.1 ?? CursorMath.label($0.0, decimals: 3)) }
    }

    // MARK: Shapes

    private func mappedRect(_ spec: CursorShapeSpec, _ place: (CGPoint) -> CGPoint) -> CGRect? {
        if let rect = spec.rect {
            let a = place(CGPoint(x: rect.minX, y: rect.minY)), b = place(CGPoint(x: rect.maxX, y: rect.maxY))
            return CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(b.x - a.x), height: abs(b.y - a.y))
        }
        if spec.points.count >= 2, !Self.nodeTypes.contains(spec.type) {
            let a = place(spec.points[0]), b = place(spec.points[1])
            return CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(b.x - a.x), height: abs(b.y - a.y))
        }
        return nil
    }

    /// Words moved the least distance that clears what they'd sit on (at most 18 points), if that helps much.
    private func clear(_ text: CursorInkText) -> CursorInkText {
        let cost = occupied.cost(of: text.frame)
        guard cost >= 4 else { return text }
        var best = CGSize.zero, lowest = cost
        let d = CGFloat(0.7071)
        for distance in [6, 12, 18] as [CGFloat] {
            for (dx, dy) in [(0, -1), (0, 1), (1, 0), (-1, 0), (d, -d), (-d, -d), (d, d), (-d, d)] as [(CGFloat, CGFloat)] {
                let shift = CGSize(width: dx * distance, height: dy * distance)
                let moved = occupied.cost(of: text.frame.offsetBy(dx: shift.width, dy: shift.height)) + distance * 0.15
                if moved < lowest { best = shift; lowest = moved }
            }
        }
        guard best != .zero, lowest < cost * 0.5 else { return text }
        return CursorInkText(string: text.string, size: text.size, weight: text.weight,
                             frame: text.frame.offsetBy(dx: best.width, dy: best.height), bubble: text.bubble, math: text.math)
    }

    /// Where a label goes when the shape doesn't say: the clearest of a few good spots, best first. An arrow that
    /// ends free (an axis, a vector) is named just past its tip; a line or curve beside it, partway along; a dot or a
    /// closed shape just outside it, above first. Spots that cross what's drawn, or leave the board, lose.
    func clearLabelPoint(_ text: String, for ink: CursorInk, joined: Bool, along fractions: [CGFloat]) -> CGPoint {
        let size = CursorInkLabel.size(text, chip: !onBoard)
        let gap: CGFloat = onBoard ? 6 : 8
        /// How far the label's center is from its edge, going that way.
        func reach(_ dx: CGFloat, _ dy: CGFloat) -> CGFloat { abs(dx) * size.width / 2 + abs(dy) * size.height / 2 }
        var spots: [CGPoint] = []
        var line = Self.flatten(ink.path)
        // Only what shows: a curve running off its graph is cut there.
        if let clip = ink.clip {
            let shown = line.filter { clip.contains($0) }
            if shown.count >= 2 { line = shown }
        }
        if ink.closed || line.count < 2 {
            let box = ink.bounds
            let d = CGFloat(0.7071)
            for (dx, dy) in [(0, -1), (1, 0), (0, 1), (-1, 0), (d, -d), (d, d), (-d, -d), (-d, d)] as [(CGFloat, CGFloat)] {
                let edge = CGPoint(x: box.midX + dx * box.width / 2, y: box.midY + dy * box.height / 2)
                let away = gap + reach(dx, dy)
                spots.append(CGPoint(x: edge.x + dx * away, y: edge.y + dy * away))
            }
        } else {
            // Lengths along the line, to find a point and its direction partway.
            var lengths: [CGFloat] = [0]
            for index in 1..<line.count {
                lengths.append(lengths[index - 1] + hypot(line[index].x - line[index - 1].x, line[index].y - line[index - 1].y))
            }
            let total = max(lengths[lengths.count - 1], 0.001)
            func at(_ fraction: CGFloat) -> (point: CGPoint, dx: CGFloat, dy: CGFloat) {
                let goal = fraction * total
                var index = 1
                while index < line.count - 1, lengths[index] < goal { index += 1 }
                let a = line[index - 1], b = line[index]
                let span = max(lengths[index] - lengths[index - 1], 0.001)
                let f = min(1, max(0, (goal - lengths[index - 1]) / span))
                let length = max(hypot(b.x - a.x, b.y - a.y), 0.001)
                return (CGPoint(x: a.x + (b.x - a.x) * f, y: a.y + (b.y - a.y) * f), (b.x - a.x) / length, (b.y - a.y) / length)
            }
            let last = line[line.count - 1]
            if !joined, let head = ink.heads.first(where: { hypot($0.tip.x - last.x, $0.tip.y - last.y) < 2 }) {
                let dx = cos(head.angle), dy = sin(head.angle)
                let away = gap + 3 + reach(dx, dy)
                spots.append(CGPoint(x: head.tip.x + dx * away, y: head.tip.y + dy * away))
            }
            for fraction in fractions {
                let (point, dx, dy) = at(fraction)
                // Above first; on a steep line, the left first.
                var normals = [(-dy, dx), (dy, -dx)]
                if abs(dx) > 0.3 ? normals[0].1 > 0 : normals[0].0 > 0 { normals.swapAt(0, 1) }
                for (nx, ny) in normals {
                    let away = gap + reach(nx, ny)
                    spots.append(CGPoint(x: point.x + nx * away, y: point.y + ny * away))
                }
            }
        }
        var around = occupied
        around.add(ink)
        var best = spots[0], lowest = CGFloat.infinity
        for (index, spot) in spots.enumerated() {
            let rect = CGRect(x: spot.x - size.width / 2, y: spot.y - size.height / 2, width: size.width, height: size.height)
            let cost = around.cost(of: rect) + CGFloat(index) * 0.3
            if cost < lowest { best = spot; lowest = cost }
        }
        return best
    }

    private func makeText(_ string: String, at anchor: CGPoint, size: String, align: String) -> CursorInkText {
        let (points, weight): (CGFloat, Font.Weight) = switch size {
        case "small": (13, .regular)
        case "callout": (15, .medium)
        case "large": (24, .semibold)
        case "title", "huge", "xl": (32, .bold)
        default: (17, .medium)
        }
        let nsWeight: NSFont.Weight = switch weight {
        case .bold: .bold
        case .semibold: .semibold
        case .medium: .medium
        default: .regular
        }
        // Formulas are typeset like a textbook.
        if CursorTeX.looksLikeMath(string), let layout = CursorTeX.layout(string, size: points, weight: nsWeight, align: align) {
            let size = CGSize(width: layout.size.width + 4, height: layout.size.height + 4)
            let origin: CGPoint = switch align {
            case "left", "leading", "start": CGPoint(x: anchor.x, y: anchor.y - size.height / 2)
            case "right", "trailing", "end": CGPoint(x: anchor.x - size.width, y: anchor.y - size.height / 2)
            default: CGPoint(x: anchor.x - size.width / 2, y: anchor.y - size.height / 2)
            }
            return CursorInkText(string: string, size: points, weight: weight, frame: CGRect(origin: origin, size: size),
                                 bubble: !onBoard, math: layout.path.offsetBy(dx: 2, dy: 2))
        }
        let attributed = NSAttributedString(string: string, attributes: [.font: Hairline.nsFont(points, nsWeight)])
        let measured = attributed.boundingRect(with: CGSize(width: maxTextWidth, height: 2000),
                                               options: [.usesLineFragmentOrigin, .usesFontLeading]).size
        let size = CGSize(width: ceil(measured.width) + 2, height: ceil(measured.height) + 1)
        let origin: CGPoint = switch align {
        case "left", "leading", "start": CGPoint(x: anchor.x, y: anchor.y - size.height / 2)
        case "right", "trailing", "end": CGPoint(x: anchor.x - size.width, y: anchor.y - size.height / 2)
        default: CGPoint(x: anchor.x - size.width / 2, y: anchor.y - size.height / 2)
        }
        return CursorInkText(string: string, size: points, weight: weight, frame: CGRect(origin: origin, size: size), bubble: !onBoard)
    }

    // MARK: Geometry

    static func polyline(_ points: [CGPoint], closed: Bool = false) -> Path {
        var path = Path()
        guard let first = points.first else { return path }
        path.move(to: first)
        for point in points.dropFirst() { path.addLine(to: point) }
        if closed { path.addLine(to: first) } // drawn back to the start, so the trace visibly closes
        return path
    }

    /// An arc as a fine polyline. Angles in degrees, counterclockwise on screen, 0 pointing right, 90 up.
    static func arc(center: CGPoint, rx: CGFloat, ry: CGFloat, from start: CGFloat, to end: CGFloat) -> Path {
        var path = Path()
        let sweep = end - start
        let steps = max(8, Int(abs(sweep) / 360 * 120))
        for index in 0...steps {
            let angle = (start + sweep * CGFloat(index) / CGFloat(steps)) * .pi / 180
            let point = CGPoint(x: center.x + rx * cos(angle), y: center.y - ry * sin(angle))
            if index == 0 { path.move(to: point) } else { path.addLine(to: point) }
        }
        return path
    }

    /// A smooth curve through every point (Catmull-Rom as cubic Béziers).
    static func curve(_ points: [CGPoint]) -> Path {
        var path = Path()
        guard points.count >= 2 else { return path }
        path.move(to: points[0])
        if points.count == 2 { path.addLine(to: points[1]); return path }
        for index in 0..<(points.count - 1) {
            let p0 = points[max(0, index - 1)], p1 = points[index]
            let p2 = points[index + 1], p3 = points[min(points.count - 1, index + 2)]
            let c1 = CGPoint(x: p1.x + (p2.x - p0.x) / 6, y: p1.y + (p2.y - p0.y) / 6)
            let c2 = CGPoint(x: p2.x - (p3.x - p1.x) / 6, y: p2.y - (p3.y - p1.y) / 6)
            path.addCurve(to: p2, control1: c1, control2: c2)
        }
        return path
    }

    /// The little arc (or square, for a right angle) marking the angle at `vertex` between the rays to a and b.
    static func angleMarker(_ a: CGPoint, _ vertex: CGPoint, _ b: CGPoint, right: Bool) -> (Path, CGPoint) {
        func unit(_ p: CGPoint) -> CGPoint {
            let d = max(0.001, hypot(p.x - vertex.x, p.y - vertex.y))
            return CGPoint(x: (p.x - vertex.x) / d, y: (p.y - vertex.y) / d)
        }
        let ua = unit(a), ub = unit(b)
        var bisector = CGPoint(x: ua.x + ub.x, y: ua.y + ub.y)
        let bl = hypot(bisector.x, bisector.y)
        bisector = bl < 0.001 ? CGPoint(x: -ua.y, y: ua.x) : CGPoint(x: bisector.x / bl, y: bisector.y / bl)
        var path = Path()
        if right {
            let s: CGFloat = 13
            path.move(to: CGPoint(x: vertex.x + ua.x * s, y: vertex.y + ua.y * s))
            path.addLine(to: CGPoint(x: vertex.x + (ua.x + ub.x) * s, y: vertex.y + (ua.y + ub.y) * s))
            path.addLine(to: CGPoint(x: vertex.x + ub.x * s, y: vertex.y + ub.y * s))
            return (path, CGPoint(x: vertex.x + bisector.x * 32, y: vertex.y + bisector.y * 32))
        }
        let r: CGFloat = 22
        let ta = atan2(ua.y, ua.x)
        var sweep = atan2(ub.y, ub.x) - ta
        while sweep > .pi { sweep -= 2 * .pi }
        while sweep < -.pi { sweep += 2 * .pi }
        let steps = 24
        for index in 0...steps {
            let t = ta + sweep * CGFloat(index) / CGFloat(steps)
            let point = CGPoint(x: vertex.x + r * cos(t), y: vertex.y + r * sin(t))
            if index == 0 { path.move(to: point) } else { path.addLine(to: point) }
        }
        return (path, CGPoint(x: vertex.x + bisector.x * 38, y: vertex.y + bisector.y * 38))
    }

    static func head(on path: Path, length: CGFloat, atEnd: Bool) -> CursorArrowHead {
        let back = length > 0 ? min(0.5, 10 / length) : 0.05
        let tip = point(on: path, at: atEnd ? 1 : 0) ?? .zero
        let behind = point(on: path, at: atEnd ? 1 - back : back) ?? tip
        return CursorArrowHead(tip: tip, angle: atan2(tip.y - behind.y, tip.x - behind.x))
    }

    static func point(on path: Path, at fraction: CGFloat) -> CGPoint? {
        if fraction <= 0 {
            var first: CGPoint?
            path.forEach { element in
                guard first == nil else { return }
                if case .move(let to) = element { first = to }
            }
            return first
        }
        return path.trimmedPath(from: 0, to: min(1, fraction)).currentPoint
    }

    /// A path as a fine polyline (curves subdivided), skipping points that don't move.
    static func flatten(_ path: Path) -> [CGPoint] {
        var points: [CGPoint] = []
        var current = CGPoint.zero, start = CGPoint.zero
        func add(_ point: CGPoint) {
            if let last = points.last, hypot(point.x - last.x, point.y - last.y) < 0.5 { return }
            points.append(point)
        }
        path.forEach { element in
            switch element {
            case .move(let to):
                current = to
                start = to
                add(to)
            case .line(let to):
                add(to)
                current = to
            case .quadCurve(let to, let control):
                for step in 1...12 {
                    let t = CGFloat(step) / 12, u = 1 - t
                    add(CGPoint(x: u * u * current.x + 2 * u * t * control.x + t * t * to.x,
                                y: u * u * current.y + 2 * u * t * control.y + t * t * to.y))
                }
                current = to
            case .curve(let to, let c1, let c2):
                for step in 1...16 {
                    let t = CGFloat(step) / 16, u = 1 - t
                    let a = u * u * u, b = 3 * u * u * t, c = 3 * u * t * t, d = t * t * t
                    add(CGPoint(x: a * current.x + b * c1.x + c * c2.x + d * to.x,
                                y: a * current.y + b * c1.y + c * c2.y + d * to.y))
                }
                current = to
            case .closeSubpath:
                add(start)
                current = start
            }
        }
        return points
    }

    static func length(of path: Path) -> CGFloat {
        var total: CGFloat = 0
        var current = CGPoint.zero, start = CGPoint.zero
        func distance(_ a: CGPoint, _ b: CGPoint) -> CGFloat { hypot(b.x - a.x, b.y - a.y) }
        path.forEach { element in
            switch element {
            case .move(let to):
                current = to; start = to
            case .line(let to):
                total += distance(current, to); current = to
            case .quadCurve(let to, let control):
                var previous = current
                for step in 1...12 {
                    let t = CGFloat(step) / 12, u = 1 - t
                    let point = CGPoint(x: u * u * current.x + 2 * u * t * control.x + t * t * to.x,
                                        y: u * u * current.y + 2 * u * t * control.y + t * t * to.y)
                    total += distance(previous, point); previous = point
                }
                current = to
            case .curve(let to, let c1, let c2):
                var previous = current
                for step in 1...16 {
                    let t = CGFloat(step) / 16, u = 1 - t
                    let a = u * u * u, b = 3 * u * u * t, c = 3 * u * t * t, d = t * t * t
                    let point = CGPoint(x: a * current.x + b * c1.x + c * c2.x + d * to.x,
                                        y: a * current.y + b * c1.y + c * c2.y + d * to.y)
                    total += distance(previous, point); previous = point
                }
                current = to
            case .closeSubpath:
                total += distance(current, start); current = start
            }
        }
        return total
    }
}

// MARK: - Timing

enum CursorEase {
    static func progress(_ date: Date, _ begin: Date, _ duration: TimeInterval) -> CGFloat {
        guard duration > 0 else { return date >= begin ? 1 : 0 }
        return CGFloat(min(1, max(0, date.timeIntervalSince(begin) / duration)))
    }

    /// A hand's stroke: gentle start, steady middle, gentle landing.
    static func stroke(_ x: CGFloat) -> CGFloat { -(cos(.pi * x) - 1) / 2 }

    static func inOut(_ x: CGFloat) -> CGFloat { x < 0.5 ? 4 * x * x * x : 1 - pow(-2 * x + 2, 3) / 2 }

    static func out(_ x: CGFloat) -> CGFloat { 1 - pow(1 - x, 3) }
}

extension CursorPenSegment {
    /// Where the pen is at `date`, and whether that's in board coordinates.
    static func position(_ segments: [CursorPenSegment], at date: Date) -> (point: CGPoint, onBoard: Bool)? {
        guard let first = segments.first, let last = segments.last, date >= first.begin, date <= last.end else { return nil }
        for segment in segments where date <= segment.end {
            let raw = CursorEase.progress(date, segment.begin, segment.end.timeIntervalSince(segment.begin))
            switch segment.kind {
            case .travel(let a, let b):
                let t = CursorEase.inOut(raw)
                return (CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t), segment.onBoard)
            case .write(let a, let b):
                let t = CursorEase.stroke(raw)
                return (CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t), segment.onBoard)
            case .trace(let path):
                let t = CursorEase.stroke(raw)
                return CursorInkBuilder.point(on: path, at: t).map { ($0, segment.onBoard) }
            case .follow(let live, let fallback):
                return (live.ink(at: date)?.end ?? fallback, segment.onBoard)
            }
        }
        return nil
    }
}

// MARK: - Rendering

/// Draws the board and every ink at one instant. Pure: the same inputs and date always give the same picture.
enum CursorRenderer {
    static func render(board: CursorBoard?, inks: [CursorInk], moves: [CursorMove], at date: Date, in context: inout GraphicsContext) {
        let frame = board?.frame(at: date)
        // Board drawings are built where the board first sat, at full size, and drawn wherever it is now.
        let onBoard = frame.map { $0.transform } ?? .identity
        if let board, let frame {
            var c = context
            if onBoard != .identity { c.concatenate(onBoard) }
            drawBoard(board, rect: frame.logicalRect, at: date, in: c)
        }
        for ink in inks {
            var c = context
            if ink.onBoard, onBoard != .identity { c.concatenate(onBoard) }
            // What's on the board stays on the paper, whatever a knob does to it.
            if ink.onBoard, let frame { c.clip(to: Path(frame.logicalRect)) }
            guard let live = ink.live, date >= live.begin else {
                drawInk(ink, moves: moves, at: date, in: c)
                continue
            }
            // A moving shape: as it is at this instant, keeping the original's timing, name and fade.
            guard var now = live.ink(at: date) else { continue }
            now.tag = ink.tag
            now.begin = ink.begin
            now.duration = ink.duration
            now.fadeAt = ink.fadeAt
            now.live = nil
            drawInk(now, moves: moves, at: date, in: c)
        }
    }

    private static func drawBoard(_ board: CursorBoard, rect: CGRect, at date: Date, in context: GraphicsContext) {
        let appear = CursorEase.out(CursorEase.progress(date, board.begin, 0.3))
        let fade = board.fadeAt.map { 1 - CursorEase.progress(date, $0, 0.28) } ?? 1
        guard appear * fade > 0 else { return }
        var c = context
        c.opacity = appear * fade
        let scale = 0.97 + 0.03 * appear
        c.translateBy(x: rect.midX, y: rect.midY + (1 - appear) * 8)
        c.scaleBy(x: scale, y: scale)
        c.translateBy(x: -rect.midX, y: -rect.midY)
        let card = Path(roundedRect: rect, cornerRadius: 14, style: .continuous)
        c.fill(card, with: .color(Hairline.paperRaised))
        c.stroke(card, with: .color(Hairline.rule), lineWidth: 1)
        var rule = Path()
        rule.move(to: CGPoint(x: rect.minX, y: rect.minY + 40))
        rule.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + 40))
        var titleEnd = rect.minX
        if let title = board.title {
            let text = c.resolve(Text(title.uppercased()).font(Hairline.font(11, .heavy)).tracking(0.22)
                .foregroundStyle(Hairline.ink))
            c.draw(text, at: CGPoint(x: rect.minX + 20, y: rect.minY + 20), anchor: .leading)
            titleEnd = rect.minX + 20 + text.measure(in: CGSize(width: rect.width, height: 40)).width
            c.stroke(rule, with: .color(Hairline.rule), lineWidth: 1)
        } else {
            c.stroke(rule, with: .color(Hairline.stone), lineWidth: 1)
        }
        // A grip in the middle of the header: the whole board drags, wherever you take hold of it.
        if board.live, titleEnd < rect.midX - 24 {
            var grip = Path()
            for row in 0..<2 {
                for column in 0..<3 {
                    grip.addEllipse(in: CGRect(x: rect.midX - 7.2 + CGFloat(column) * 6, y: rect.minY + 15.3 + CGFloat(row) * 6,
                                               width: 2.4, height: 2.4))
                }
            }
            c.fill(grip, with: .color(Hairline.inkMuted.opacity(0.55)))
        }
    }

    static func transform(for ink: CursorInk, moves: [CursorMove], at date: Date) -> CGAffineTransform {
        guard let tag = ink.tag else { return .identity }
        var transform = CGAffineTransform.identity
        for move in moves where (move.tag == tag || (move.tag == "*" && ink.onBoard)) && move.begin >= ink.begin {
            let q = CursorEase.inOut(CursorEase.progress(date, move.begin, move.duration))
            guard q > 0 else { continue }
            let s = 1 + (move.scale - 1) * q
            let step = CGAffineTransform(translationX: move.around.x, y: move.around.y)
                .rotated(by: move.rotate * q)
                .scaledBy(x: s, y: s)
                .translatedBy(x: -move.around.x, y: -move.around.y)
                .concatenating(CGAffineTransform(translationX: move.by.x * q, y: move.by.y * q))
            transform = transform.concatenating(step)
        }
        return transform
    }

    private static func drawInk(_ ink: CursorInk, moves: [CursorMove], at date: Date, in context: GraphicsContext) {
        let raw = CursorEase.progress(date, ink.begin, ink.duration)
        guard raw > 0 else { return }
        let fade = ink.fadeAt.map { 1 - CursorEase.progress(date, $0, 0.26) } ?? 1
        guard fade > 0 else { return }
        let p = CursorEase.stroke(raw)
        var c = context
        c.opacity = fade
        let transform = transform(for: ink, moves: moves, at: date)
        if transform != .identity { c.concatenate(transform) }

        if let text = ink.text {
            drawText(text, progress: p, in: c)
        } else {
            drawStroke(ink, progress: p, date: date, in: c)
        }
        if !ink.marks.isEmpty { drawMarks(ink.marks, progress: p, halo: ink.halo, in: c) }
        if let flow = ink.flow { drawFlow(flow, ink: ink, at: date, in: c) }

        if let label = ink.label {
            let alpha = min(1, max(0, (p - 0.55) / 0.45))
            if alpha > 0 { drawLabel(label, alpha: alpha, in: c) }
        }
    }

    private static func drawStroke(_ ink: CursorInk, progress p: CGFloat, date: Date, in context: GraphicsContext) {
        var c = context
        if let clip = ink.clip { c.clip(to: Path(clip)) }
        if let region = ink.region, ink.fill != .none, !ink.sweeps {
            let fillIn = CursorEase.out(CursorEase.progress(date, ink.begin.addingTimeInterval(ink.duration * 0.8), 0.3))
            if fillIn > 0 { drawFill(region, bounds: region.boundingRect, fill: ink.fill, alpha: fillIn, in: c) }
        } else if let region = ink.region, ink.fill != .none {
            // An area: shaded up to wherever the pen is along its upper edge.
            var f = c
            let box = region.boundingRect
            if p < 1, let edge = CursorInkBuilder.point(on: ink.path, at: p) {
                f.clip(to: Path(CGRect(x: box.minX - 2, y: box.minY - 2, width: max(0, edge.x - box.minX + 2), height: box.height + 4)))
            }
            drawFill(region, bounds: box, fill: ink.fill, alpha: 1, in: f)
        } else if ink.closed && ink.fill != .none {
            let fillIn = ink.fill == .solid && ink.width <= 1
                ? p
                : CursorEase.out(CursorEase.progress(date, ink.begin.addingTimeInterval(ink.duration * 0.8), 0.3))
            if fillIn > 0 { drawFill(ink.path, bounds: ink.bounds, fill: ink.fill, alpha: fillIn, in: c) }
        }
        guard ink.stroked else { return }
        if let y = ink.axisLine {
            var outside = Path(CGRect(x: -100_000, y: -100_000, width: 200_000, height: 200_000))
            outside.addRect(CGRect(x: -100_000, y: y - ink.width / 2 - 0.6, width: 200_000, height: ink.width + 1.2))
            c.clip(to: outside, style: FillStyle(eoFill: true))
        }
        let shown = p >= 1 ? ink.path : ink.path.trimmedPath(from: 0, to: p)
        let style = StrokeStyle(lineWidth: ink.width, lineCap: .round, lineJoin: .round, dash: ink.dashed ? [7, 6] : [])
        let color = ink.faint ? Hairline.ink.opacity(0.45) : Hairline.ink
        if ink.halo {
            var halo = style
            halo.lineWidth = ink.width + 4
            c.stroke(shown, with: .color(Hairline.paper), style: halo)
        }
        c.stroke(shown, with: .color(color), style: style)

        if !ink.heads.isEmpty, p > 0.86 {
            let grow = CursorEase.out((p - 0.86) / 0.14)
            var heads = Path()
            for head in ink.heads {
                let length = (10 + ink.width * 1.6) * grow * ink.headScale, spread: CGFloat = .pi / 6.5
                heads.move(to: CGPoint(x: head.tip.x - length * cos(head.angle - spread), y: head.tip.y - length * sin(head.angle - spread)))
                heads.addLine(to: head.tip)
                heads.addLine(to: CGPoint(x: head.tip.x - length * cos(head.angle + spread), y: head.tip.y - length * sin(head.angle + spread)))
            }
            let headStyle = StrokeStyle(lineWidth: ink.width, lineCap: .round, lineJoin: .round)
            var h = context
            if let clip = ink.clip { h.clip(to: Path(clip)) }
            if ink.halo {
                var halo = headStyle
                halo.lineWidth = ink.width + 4
                h.stroke(heads, with: .color(Hairline.paper), style: halo)
            }
            h.stroke(heads, with: .color(color), style: headStyle)
        }
    }

    private static func drawFill(_ path: Path, bounds: CGRect, fill: CursorFill, alpha: CGFloat, in context: GraphicsContext) {
        var c = context
        switch fill {
        case .none:
            return
        case .light:
            c.fill(path, with: .color(Hairline.ink.opacity(0.08 * alpha)))
        case .medium:
            c.fill(path, with: .color(Hairline.ink.opacity(0.18 * alpha)))
        case .solid:
            c.fill(path, with: .color(Hairline.ink.opacity(alpha)))
        case .hatch, .cross:
            c.clip(to: path)
            let box = bounds.insetBy(dx: -2, dy: -2)
            var lines = Path()
            let spacing: CGFloat = fill == .cross ? 8 : 7
            var x = box.minX - box.height
            while x < box.maxX {
                lines.move(to: CGPoint(x: x, y: box.maxY))
                lines.addLine(to: CGPoint(x: x + box.height, y: box.minY))
                if fill == .cross {
                    lines.move(to: CGPoint(x: x, y: box.minY))
                    lines.addLine(to: CGPoint(x: x + box.height, y: box.maxY))
                }
                x += spacing
            }
            c.stroke(lines, with: .color(Hairline.ink.opacity((fill == .cross ? 0.32 : 0.45) * alpha)), lineWidth: 1)
        case .dots:
            c.clip(to: path)
            let box = bounds.insetBy(dx: -2, dy: -2)
            let spacing = max(6, sqrt(box.width * box.height / 2500))
            var dots = Path()
            var row = 0
            var y = box.minY
            while y < box.maxY {
                var x = box.minX + (row % 2 == 0 ? 0 : spacing / 2)
                while x < box.maxX {
                    dots.addEllipse(in: CGRect(x: x - 0.95, y: y - 0.95, width: 1.9, height: 1.9))
                    x += spacing
                }
                y += spacing * 0.87
                row += 1
            }
            c.fill(dots, with: .color(Hairline.ink.opacity(0.55 * alpha)))
        }
    }

    /// Arrowheads streaming along a flow's track for as long as it runs, then fading.
    private static func drawFlow(_ flow: CursorFlow, ink: CursorInk, at date: Date, in context: GraphicsContext) {
        let elapsed = date.timeIntervalSince(ink.begin.addingTimeInterval(ink.duration))
        guard elapsed > 0, elapsed < flow.seconds + 0.6 else { return }
        let alpha = CGFloat(min(1, elapsed / 0.35) * (elapsed > flow.seconds ? max(0, 1 - (elapsed - flow.seconds) / 0.6) : 1))
        let total = flow.length
        let spacing = total / CGFloat(max(1, flow.count))
        let travel = CGFloat(elapsed) * flow.speed
        let size: CGFloat = ink.halo ? 7.5 : 6.5
        for index in 0..<flow.count {
            let distance = (travel + CGFloat(index) * spacing).truncatingRemainder(dividingBy: total)
            let (point, angle) = flow.spot(at: distance)
            let edge = min(1, min(distance, total - distance) / 24)
            guard edge > 0.01 else { continue }
            let dx = cos(angle), dy = sin(angle)
            var head = Path()
            head.move(to: CGPoint(x: point.x + dx * size, y: point.y + dy * size))
            head.addLine(to: CGPoint(x: point.x - dx * size * 0.6 - dy * size * 0.62, y: point.y - dy * size * 0.6 + dx * size * 0.62))
            head.addLine(to: CGPoint(x: point.x - dx * size * 0.25, y: point.y - dy * size * 0.25))
            head.addLine(to: CGPoint(x: point.x - dx * size * 0.6 + dy * size * 0.62, y: point.y - dy * size * 0.6 - dx * size * 0.62))
            head.closeSubpath()
            var c = context
            c.opacity *= alpha * edge
            if ink.halo { c.stroke(head, with: .color(Hairline.paper), style: StrokeStyle(lineWidth: 3, lineJoin: .round)) }
            c.fill(head, with: .color(Hairline.ink))
        }
    }

    /// Ticks, grid lines and numbers, each appearing as the pen passes it.
    private static func drawMarks(_ marks: [CursorMark], progress p: CGFloat, halo: Bool, in context: GraphicsContext) {
        for mark in marks where p >= mark.at {
            var c = context
            c.opacity *= p >= 1 ? 1 : min(1, (p - mark.at) / 0.08)
            if let path = mark.path {
                if mark.faint {
                    c.stroke(path, with: .color(Hairline.ink.opacity(0.09)), lineWidth: 1)
                } else {
                    if halo { c.stroke(path, with: .color(Hairline.paper), style: StrokeStyle(lineWidth: 4.5, lineCap: .round)) }
                    c.stroke(path, with: .color(Hairline.ink), style: StrokeStyle(lineWidth: 1.4, lineCap: .round))
                }
            }
            if let text = mark.text, CursorTeX.looksLikeMath(text),
               let math = CursorTeX.layout(text, size: mark.size, weight: mark.muted ? .regular : .medium) {
                let origin = CGPoint(x: mark.point.x - math.size.width * mark.anchor.x, y: mark.point.y - math.size.height * mark.anchor.y)
                if halo {
                    c.fill(Path(roundedRect: CGRect(origin: origin, size: math.size).insetBy(dx: -4, dy: -1), cornerRadius: 4),
                           with: .color(Hairline.paperRaised))
                }
                c.fill(math.path.offsetBy(dx: origin.x, dy: origin.y), with: .color(mark.muted ? Hairline.inkMuted : Hairline.ink))
            } else if let text = mark.text {
                let resolved = c.resolve(Text(text).font(Hairline.font(mark.size, mark.muted ? .regular : .medium))
                    .foregroundStyle(mark.muted ? Hairline.inkMuted : Hairline.ink))
                if halo {
                    let size = resolved.measure(in: CGSize(width: 400, height: 60))
                    let origin = CGPoint(x: mark.point.x - size.width * mark.anchor.x, y: mark.point.y - size.height * mark.anchor.y)
                    c.fill(Path(roundedRect: CGRect(origin: origin, size: size).insetBy(dx: -4, dy: -1), cornerRadius: 4),
                           with: .color(Hairline.paperRaised))
                }
                c.draw(resolved, at: mark.point, anchor: mark.anchor)
            }
        }
    }

    private static func drawText(_ text: CursorInkText, progress p: CGFloat, in context: GraphicsContext) {
        var c = context
        if text.bubble {
            let bubble = Path(roundedRect: text.frame.insetBy(dx: -9, dy: -5), cornerRadius: 7, style: .continuous)
            var b = c
            b.opacity = min(1, p * 4)
            b.fill(bubble, with: .color(Hairline.paperRaised))
            b.stroke(bubble, with: .color(Hairline.rule), lineWidth: 1)
        } else {
            // On the board, text knocks out the lines behind it so it always reads cleanly.
            var knockout = c
            knockout.opacity = min(1, p * 4)
            knockout.fill(Path(roundedRect: text.frame.insetBy(dx: -3, dy: 0), cornerRadius: 4), with: .color(Hairline.paperRaised))
        }
        if p < 1 {
            c.clip(to: Path(CGRect(x: text.frame.minX - 3, y: text.frame.minY - 6,
                                   width: (text.frame.width + 6) * p, height: text.frame.height + 12)))
        }
        if let math = text.math {
            c.fill(math.offsetBy(dx: text.frame.minX, dy: text.frame.minY), with: .color(Hairline.ink))
            return
        }
        let resolved = c.resolve(Text(text.string).font(Hairline.font(text.size, text.weight)).foregroundStyle(Hairline.ink))
        c.draw(resolved, in: text.frame)
    }

    private static func drawLabel(_ label: CursorInkLabel, alpha: CGFloat, in context: GraphicsContext) {
        var c = context
        c.opacity *= alpha
        if let math = CursorInkLabel.math(label.text) {
            let origin = CGPoint(x: label.point.x - math.size.width / 2, y: label.point.y - math.size.height / 2)
            if label.chip {
                let chip = CGRect(origin: origin, size: math.size).insetBy(dx: -8, dy: -4)
                c.fill(Path(roundedRect: chip, cornerRadius: min(10, chip.height / 2), style: .continuous), with: .color(Hairline.ink))
                c.fill(math.path.offsetBy(dx: origin.x, dy: origin.y), with: .color(Hairline.paper))
            } else {
                c.fill(math.path.offsetBy(dx: origin.x, dy: origin.y), with: .color(Hairline.ink))
            }
            return
        }
        if label.chip {
            let text = c.resolve(Text(label.text.uppercased()).font(Hairline.font(11, .heavy)).tracking(0.22)
                .foregroundStyle(Hairline.paper))
            let size = text.measure(in: CGSize(width: 400, height: 40))
            let chip = CGRect(x: label.point.x - size.width / 2 - 8, y: label.point.y - 10, width: size.width + 16, height: 20)
            c.fill(Path(roundedRect: chip, cornerRadius: 10, style: .continuous), with: .color(Hairline.ink))
            c.draw(text, at: label.point, anchor: .center)
        } else {
            let text = c.resolve(Text(label.text).font(Hairline.font(15, .medium)).foregroundStyle(Hairline.ink))
            c.draw(text, at: label.point, anchor: .center)
        }
    }
}
