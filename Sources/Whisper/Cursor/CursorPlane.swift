import SwiftUI

// MARK: - Pictures over the plane

/// Formulas in x and y drawn on a graph: a field's arrows, the paths that follow a field, level curves, the steps of
/// an iteration and a grid carried through a map. They're what a teacher draws for gradients and flows, loss
/// landscapes and optimizers, recurrences and linear maps, and like any formula they follow knobs and t.
extension CursorInkBuilder {
    static let fieldTypes: Set<String> = ["field", "vector_field", "vectors", "quiver", "slope_field", "direction_field"]
    static let trajectoryTypes: Set<String> = ["trajectory", "trajectories", "streamline", "streamlines", "flow_line",
                                                "solution", "ode"]
    static let contourTypes: Set<String> = ["contour", "contours", "level", "levels", "level_set", "level_curve",
                                             "level_curves", "implicit", "isoline", "isolines"]
    static let orbitTypes: Set<String> = ["orbit", "iterate", "iterates", "iteration", "recurrence", "sequence"]
    static let warpTypes: Set<String> = ["warp", "transform", "mapped_grid", "grid_map", "deform", "linear_map"]
    static let planeTypes = fieldTypes.union(trajectoryTypes).union(contourTypes).union(orbitTypes).union(warpTypes)

    func buildPlane(_ spec: CursorShapeSpec, _ frame: CursorAxes) -> [CursorInk] {
        let plane = CursorPlane(frame: frame, plot: plotRect(frame), map: map)
        guard plane.plot.width > 24, plane.plot.height > 24 else { return [] }
        if Self.fieldTypes.contains(spec.type) { return buildField(spec, plane) }
        if Self.trajectoryTypes.contains(spec.type) { return buildTrajectories(spec, plane) }
        if Self.contourTypes.contains(spec.type) { return buildContours(spec, plane) }
        if Self.orbitTypes.contains(spec.type) { return buildOrbit(spec, plane) }
        if Self.warpTypes.contains(spec.type) { return buildWarp(spec, plane) }
        return []
    }

    // MARK: Fields

    /// Arrows on a grid, each showing the field where it sits; or, for a slope (dy/dx = f(x, y)), short dashes.
    /// They bloom out from the middle, and they're drawn light unless given a weight: the field is usually the ground
    /// for what moves through it.
    private func buildField(_ spec: CursorShapeSpec, _ plane: CursorPlane) -> [CursorInk] {
        let plot = plane.plot, frame = plane.frame
        let slope = spec.planeX == nil || spec.planeY == nil
        if slope, spec.planeF == nil { return [] }
        let across = max(3, min(28, spec.steps ?? Int((plot.width / 44).rounded())))
        let down = max(2, min(28, Int((CGFloat(across) * plot.height / plot.width).rounded())))
        let cell = min(plot.width / CGFloat(across), plot.height / CGFloat(down))
        let scale = spec.fieldScale ?? 1
        var arrows: [(center: CGPoint, d: CGVector)] = []
        for i in 0..<across {
            for j in 0..<down {
                let x = frame.x.lo + (Double(i) + 0.5) / Double(across) * (frame.x.hi - frame.x.lo)
                let y = frame.y.lo + (Double(j) + 0.5) / Double(down) * (frame.y.hi - frame.y.lo)
                guard let (u, v) = Self.velocity(spec, x, y) else { continue }
                let p = plane.at(x, y), q = plane.at(x + u * scale, y + v * scale)
                arrows.append((p, CGVector(dx: q.x - p.x, dy: q.y - p.y)))
            }
        }
        let longest = arrows.map { hypot($0.d.dx, $0.d.dy) }.max() ?? 0
        guard longest > 1e-9 else { return [] }
        let middle = CGPoint(x: plot.midX, y: plot.midY)
        arrows.sort { hypot($0.center.x - middle.x, $0.center.y - middle.y) < hypot($1.center.x - middle.x, $1.center.y - middle.y) }

        var ink = blank(spec)
        var path = Path()
        for arrow in arrows {
            let size = hypot(arrow.d.dx, arrow.d.dy)
            guard size > 1e-12 else { continue }
            let length: CGFloat = slope || spec.normalize ? cell * 0.62
                : spec.fieldScale != nil ? min(size, cell * 2.5)
                : cell * 0.86 * size / longest
            guard length >= 1.5 else { continue }
            let ux = arrow.d.dx / size, uy = arrow.d.dy / size
            let a = CGPoint(x: arrow.center.x - ux * length / 2, y: arrow.center.y - uy * length / 2)
            let b = CGPoint(x: arrow.center.x + ux * length / 2, y: arrow.center.y + uy * length / 2)
            path.move(to: a)
            path.addLine(to: b)
            if !slope, length >= 9 { ink.heads.append(CursorArrowHead(tip: b, angle: atan2(uy, ux))) }
        }
        guard !path.isEmpty else { return [] }
        ink.path = path
        ink.fill = .none
        ink.dashed = false
        if spec.json["weight"] == nil {
            ink.width = onBoard ? 1.2 : 1.5
            ink.faint = true
        }
        ink.headScale = 0.5
        ink.clip = plot.insetBy(dx: -2, dy: -2)
        ink.traceCap = 1.1
        finish(&ink)
        labelled(&ink, spec, plane)
        return [ink]
    }

    /// The field at (x, y): its two components, or (1, slope) for a slope field.
    private static func velocity(_ spec: CursorShapeSpec, _ x: Double, _ y: Double) -> (Double, Double)? {
        let u: Double, v: Double
        if let fx = spec.planeX, let fy = spec.planeY {
            u = fx(x: x, y: y, t: spec.time, n: spec.index)
            v = fy(x: x, y: y, t: spec.time, n: spec.index)
        } else if let f = spec.planeF {
            u = 1
            v = f(x: x, y: y, t: spec.time, n: spec.index)
        } else {
            return nil
        }
        return u.isFinite && v.isFinite ? (u, v) : nil
    }

    /// Paths that follow a field from where they start: for `span` of its time (so "span": "t" grows them as t runs),
    /// or else across the graph until they leave it, settle, or come round to where they began.
    private func buildTrajectories(_ spec: CursorShapeSpec, _ plane: CursorPlane) -> [CursorInk] {
        let starts = !spec.starts.isEmpty ? spec.starts : spec.center.map { [$0] } ?? spec.points
        let (sx, sy) = plane.scale
        guard !starts.isEmpty, abs(sx) > 1e-9, abs(sy) > 1e-9 else { return [] }
        let cap = 3 * (plane.plot.width + plane.plot.height)
        var inks: [CursorInk] = []
        for (number, start) in starts.prefix(24).enumerated() {
            var x = Double(start.x), y = Double(start.y)
            var points = [plane.at(x, y)]
            func add(_ point: CGPoint) {
                if let last = points.last, hypot(point.x - last.x, point.y - last.y) < 0.3 { return }
                points.append(point)
            }
            if let span = spec.span {
                // Its own time: fourth-order Runge–Kutta, in small steps.
                guard abs(span) > 1e-9 else { continue }
                let count = 480
                let h = span / Double(count)
                for _ in 0..<count {
                    guard let k1 = Self.velocity(spec, x, y),
                          let k2 = Self.velocity(spec, x + h / 2 * k1.0, y + h / 2 * k1.1),
                          let k3 = Self.velocity(spec, x + h / 2 * k2.0, y + h / 2 * k2.1),
                          let k4 = Self.velocity(spec, x + h * k3.0, y + h * k3.1) else { break }
                    x += h / 6 * (k1.0 + 2 * k2.0 + 2 * k3.0 + k4.0)
                    y += h / 6 * (k1.1 + 2 * k2.1 + 2 * k3.1 + k4.1)
                    guard x.isFinite, y.isFinite, plane.contains(x, y, margin: 0.5) else { break }
                    add(plane.at(x, y))
                }
            } else {
                // Its direction only, a couple of points at a time (a midpoint step), so slow and fast parts are drawn
                // alike. It stops at the graph's edge, where the field dies away, or when it comes back round.
                let stride: CGFloat = 2.5
                var strongest: CGFloat = 0
                var travelled: CGFloat = 0
                func direction(_ x: Double, _ y: Double) -> CGVector? {
                    guard let (u, v) = Self.velocity(spec, x, y) else { return nil }
                    let d = CGVector(dx: CGFloat(u) * sx, dy: CGFloat(v) * sy)
                    let size = hypot(d.dx, d.dy)
                    strongest = max(strongest, size)
                    guard size > 1e-12, size > strongest * 0.002 else { return nil }
                    return CGVector(dx: d.dx / size, dy: d.dy / size)
                }
                while travelled < cap {
                    guard let a = direction(x, y) else { break }
                    let mx = x + Double(a.dx * stride / 2 / sx), my = y + Double(a.dy * stride / 2 / sy)
                    guard let b = direction(mx, my), a.dx * b.dx + a.dy * b.dy > -0.2 else { break }
                    x += Double(b.dx * stride / sx)
                    y += Double(b.dy * stride / sy)
                    travelled += stride
                    guard plane.contains(x, y, margin: 0.01) else { break }
                    let point = plane.at(x, y)
                    add(point)
                    if travelled > 40 * stride, let first = points.first, hypot(point.x - first.x, point.y - first.y) < stride * 1.2 {
                        points.append(first) // round it came: a closed orbit
                        break
                    }
                }
            }
            guard points.count >= 2 else { continue }
            var ink = blank(spec)
            ink.path = Self.polyline(points)
            ink.fill = .none
            ink.clip = plane.plot.insetBy(dx: -4, dy: -4)
            ink.traceCap = 1.2
            finish(&ink)
            if spec.json["arrow"] == nil || spec.arrow == "end" || spec.arrow == "both" {
                ink.heads.append(Self.head(on: ink.path, length: ink.length, atEnd: true))
            }
            if inks.isEmpty {
                labelled(&ink, spec, plane)
            } else {
                ink.echo = number // the rest come with the first, a beat apart
            }
            inks.append(ink)
        }
        return inks
    }

    // MARK: Level curves

    /// Where f(x, y) takes each level: the given ones, a count chosen evenly through the values on show, or 0 for an
    /// implicit curve. Rings come one after another from the first; with a fill, the part where f is at most the
    /// first level is shaded (a feasible set, the inside of a boundary).
    private func buildContours(_ spec: CursorShapeSpec, _ plane: CursorPlane) -> [CursorInk] {
        guard let f = spec.planeF else { return [] }
        let frame = plane.frame
        let nx = max(24, min(200, Int(plane.plot.width / 5))), ny = max(16, min(200, Int(plane.plot.height / 5)))
        var values = [Double](repeating: .nan, count: (nx + 1) * (ny + 1))
        for j in 0...ny {
            let y = frame.y.lo + (frame.y.hi - frame.y.lo) * Double(j) / Double(ny)
            for i in 0...nx {
                let x = frame.x.lo + (frame.x.hi - frame.x.lo) * Double(i) / Double(nx)
                values[j * (nx + 1) + i] = f(x: x, y: y, t: spec.time, n: spec.index)
            }
        }
        var levels = spec.levels
        if levels.isEmpty {
            if spec.type == "implicit" && spec.levelCount == nil {
                levels = [0]
            } else {
                levels = Self.levels(values.filter(\.isFinite), count: spec.levelCount ?? 7)
            }
        }
        func point(_ grid: CGPoint) -> CGPoint {
            plane.at(frame.x.lo + (frame.x.hi - frame.x.lo) * Double(grid.x) / Double(nx),
                     frame.y.lo + (frame.y.hi - frame.y.lo) * Double(grid.y) / Double(ny))
        }
        var inks: [CursorInk] = []
        for (number, level) in levels.prefix(16).enumerated() {
            var path = Path()
            for (chain, closed) in Self.levelChains(values, nx, ny, level) where chain.count >= 2 {
                path.move(to: point(chain[0]))
                for grid in chain.dropFirst() { path.addLine(to: point(grid)) }
                if closed { path.closeSubpath() }
            }
            var ink = blank(spec)
            if number == 0, ink.fill != .none {
                var region = Path()
                for polygon in Self.belowLevel(values, nx, ny, level) where polygon.count >= 3 {
                    region.addLines(polygon.map(point))
                    region.closeSubpath()
                }
                if !region.isEmpty {
                    ink.region = region
                    ink.sweeps = false
                    ink.stroked = !path.isEmpty
                }
            } else {
                ink.fill = .none
            }
            if path.isEmpty, ink.region == nil { continue }
            ink.path = path.isEmpty ? (ink.region ?? path) : path
            ink.clip = plane.plot.insetBy(dx: -2, dy: -2)
            ink.traceCap = 0.8
            finish(&ink)
            if inks.isEmpty {
                labelled(&ink, spec, plane)
            } else {
                ink.echo = number
                ink.series = true // a ring at a time
            }
            inks.append(ink)
        }
        return inks
    }

    /// `count` levels spread evenly through the values (most of them: a spike doesn't take every ring), or evenly in
    /// ratio when they span orders of magnitude, as a valley's walls do.
    static func levels(_ values: [Double], count: Int) -> [Double] {
        guard values.count >= 4 else { return [] }
        let sorted = values.sorted()
        func quantile(_ q: Double) -> Double { sorted[min(sorted.count - 1, max(0, Int(q * Double(sorted.count - 1))))] }
        let lo = quantile(0.02), hi = quantile(0.98)
        guard hi > lo else { return [lo] }
        let n = max(1, count)
        if lo > 0, hi / lo > 200 {
            let ratio = pow(hi / lo, 1 / Double(n + 1))
            return (1...n).map { lo * pow(ratio, Double($0)) }
        }
        return (1...n).map { lo + (hi - lo) * Double($0) / Double(n + 1) }
    }

    /// The curves where a grid of values crosses `level` (marching squares), as chains of points in grid units
    /// (i across, j up), each closed when it comes back to where it began.
    static func levelChains(_ v: [Double], _ nx: Int, _ ny: Int, _ level: Double) -> [([CGPoint], Bool)] {
        let w = nx + 1
        var at: [Int: CGPoint] = [:]
        var links: [Int: [Int]] = [:]
        func link(_ a: Int, _ b: Int) {
            links[a, default: []].append(b)
            links[b, default: []].append(a)
        }
        func cross(_ a: Int, _ b: Int, _ pa: CGPoint, _ pb: CGPoint) -> CGPoint {
            let va = v[a] - level, vb = v[b] - level
            let f = va == vb ? 0.5 : CGFloat(va / (va - vb))
            return CGPoint(x: pa.x + (pb.x - pa.x) * f, y: pa.y + (pb.y - pa.y) * f)
        }
        for j in 0..<ny {
            for i in 0..<nx {
                // Corners a (i, j), b (i+1, j), c (i+1, j+1), d (i, j+1). An edge is known by an id: 2k for the one
                // running right from grid point k, 2k + 1 for the one running up from it.
                let a = j * w + i, b = a + 1, c = a + w + 1, d = a + w
                guard v[a].isFinite, v[b].isFinite, v[c].isFinite, v[d].isFinite else { continue }
                let up = [v[a] > level, v[b] > level, v[c] > level, v[d] > level]
                let pa = CGPoint(x: i, y: j), pb = CGPoint(x: i + 1, y: j), pc = CGPoint(x: i + 1, y: j + 1), pd = CGPoint(x: i, y: j + 1)
                var bottom: Int?, right: Int?, top: Int?, left: Int?
                if up[0] != up[1] { bottom = 2 * a; at[2 * a] = cross(a, b, pa, pb) }
                if up[1] != up[2] { right = 2 * b + 1; at[2 * b + 1] = cross(b, c, pb, pc) }
                if up[3] != up[2] { top = 2 * d; at[2 * d] = cross(d, c, pd, pc) }
                if up[0] != up[3] { left = 2 * a + 1; at[2 * a + 1] = cross(a, d, pa, pd) }
                let cut = [bottom, right, top, left].compactMap { $0 }
                if cut.count == 2 {
                    link(cut[0], cut[1])
                } else if cut.count == 4, let bottom, let right, let top, let left {
                    // A saddle: the middle says which corners are cut off.
                    let middle = (v[a] + v[b] + v[c] + v[d]) / 4 > level
                    if middle == up[0] {
                        link(bottom, right)
                        link(top, left)
                    } else {
                        link(bottom, left)
                        link(right, top)
                    }
                }
            }
        }
        var used = Set<Int>()
        var chains: [([CGPoint], Bool)] = []
        func walk(from start: Int) {
            var chain = [start], previous = -1, current = start
            used.insert(start)
            while let next = links[current]?.first(where: { $0 != previous && !used.contains($0) }) {
                used.insert(next)
                chain.append(next)
                previous = current
                current = next
            }
            let closed = chain.count > 2 && (links[current]?.contains(start) ?? false)
            chains.append((chain.compactMap { at[$0] }, closed))
        }
        let edges = links.keys.sorted()
        for edge in edges where links[edge]?.count == 1 && !used.contains(edge) { walk(from: edge) } // open ones from an end
        for edge in edges where !used.contains(edge) { walk(from: edge) } // then loops
        return chains
    }

    /// Where the values are at most `level`, as polygons in grid units: whole cells merged into runs along each row,
    /// and the cut ones clipped where the level crosses their edges.
    static func belowLevel(_ v: [Double], _ nx: Int, _ ny: Int, _ level: Double) -> [[CGPoint]] {
        let w = nx + 1
        var polygons: [[CGPoint]] = []
        for j in 0..<ny {
            var run: Int?
            for i in 0...nx {
                var whole = false
                if i < nx {
                    let a = j * w + i
                    let corners = [a, a + 1, a + w + 1, a + w]
                    let values = corners.map { v[$0] }
                    if values.allSatisfy(\.isFinite) {
                        let below = values.map { $0 <= level }
                        if below.allSatisfy({ $0 }) {
                            whole = true
                        } else if below.contains(true) {
                            let spots = [CGPoint(x: i, y: j), CGPoint(x: i + 1, y: j), CGPoint(x: i + 1, y: j + 1), CGPoint(x: i, y: j + 1)]
                            var polygon: [CGPoint] = []
                            for k in 0..<4 {
                                let m = (k + 1) % 4
                                if below[k] { polygon.append(spots[k]) }
                                if below[k] != below[m] {
                                    let f = CGFloat((values[k] - level) / (values[k] - values[m]))
                                    polygon.append(CGPoint(x: spots[k].x + (spots[m].x - spots[k].x) * f,
                                                           y: spots[k].y + (spots[m].y - spots[k].y) * f))
                                }
                            }
                            polygons.append(polygon)
                        }
                    }
                }
                if whole {
                    if run == nil { run = i }
                } else if let first = run {
                    polygons.append([CGPoint(x: first, y: j), CGPoint(x: i, y: j), CGPoint(x: i, y: j + 1), CGPoint(x: first, y: j + 1)])
                    run = nil
                }
            }
        }
        return polygons
    }

    // MARK: Iterations

    /// The steps of an iteration from `start`: next is [x', y'] in x, y and n (the step number), or one formula in x
    /// for a sequence. Two dimensions are drawn as an arrow per step (an optimizer's path) unless asked for a path
    /// or dots; a sequence as its values against n ("series"), or as a cobweb between y = f(x) and y = x.
    private func buildOrbit(_ spec: CursorShapeSpec, _ plane: CursorPlane) -> [CursorInk] {
        guard let step = spec.planeX, let start = spec.starts.first ?? spec.center ?? spec.points.first else { return [] }
        let flat = spec.planeY == nil
        let count = max(0, min(400, spec.steps ?? (flat ? 12 : 8)))
        var x = Double(start.x), y = Double(start.y)
        var states = [(x, y)]
        for k in 0..<count {
            let nextX = step(x: x, y: y, t: spec.time, n: Double(k))
            let nextY = spec.planeY.map { $0(x: x, y: y, t: spec.time, n: Double(k)) } ?? y
            guard nextX.isFinite, nextY.isFinite, abs(nextX) < 1e12, abs(nextY) < 1e12 else { break }
            x = nextX
            y = nextY
            states.append((x, y))
        }
        let style = spec.style ?? (flat ? "series" : "arrows")

        func line(_ points: [CGPoint], head: Bool) -> CursorInk? {
            guard points.count >= 2 else { return nil }
            var ink = blank(spec)
            ink.path = Self.polyline(points)
            ink.fill = .none
            ink.clip = plane.plot.insetBy(dx: -6, dy: -6)
            finish(&ink)
            guard ink.length > 0.5 else { return nil }
            if head { ink.heads.append(Self.head(on: ink.path, length: ink.length, atEnd: true)) }
            return ink
        }
        func dot(_ point: CGPoint) -> CursorInk {
            var ink = blank(spec)
            let r: CGFloat = spec.weight == "bold" ? 5 : 3.6
            ink.path = Path(ellipseIn: CGRect(x: point.x - r, y: point.y - r, width: 2 * r, height: 2 * r))
            ink.closed = true
            ink.fill = .solid
            ink.width = 1
            ink.dashed = false
            ink.pops = true
            ink.clip = plane.plot.insetBy(dx: -6, dy: -6)
            finish(&ink, ends: (point, point))
            return ink
        }
        // The first is traced; the rest follow it a step at a time.
        func steps(_ inks: [CursorInk]) -> [CursorInk] {
            var inks = inks
            for index in inks.indices {
                if index == 0 {
                    labelled(&inks[index], spec, plane)
                } else {
                    inks[index].echo = index
                    inks[index].series = true
                }
            }
            return inks
        }

        if flat {
            let values = states.map(\.0)
            if style == "cobweb" {
                // Up to the curve, across to the diagonal, up to the curve again…
                let floor = min(max(0, plane.frame.y.lo), plane.frame.y.hi)
                var points = [plane.at(values[0], floor)]
                for k in 0..<(values.count - 1) {
                    points.append(plane.at(values[k], values[k + 1]))
                    points.append(plane.at(values[k + 1], values[k + 1]))
                }
                guard var ink = line(points, head: false) else { return [] }
                ink.traceCap = 1.6
                labelled(&ink, spec, plane)
                return [ink]
            }
            let points = values.enumerated().map { plane.at(Double($0.offset), $0.element) }
            var inks: [CursorInk] = []
            if var joined = line(points, head: false) {
                joined.width = min(joined.width, 1.3)
                joined.faint = true
                joined.traceCap = 1.2
                inks.append(joined)
            }
            return steps(inks + points.map(dot))
        }

        let points = states.map { plane.at($0.0, $0.1) }
        switch style {
        case "path", "line", "polyline":
            guard var ink = line(points, head: true) else { return [] }
            ink.traceCap = 1.4
            return steps([ink])
        case "dots", "points":
            return steps(points.map(dot))
        default:
            var inks: [CursorInk] = []
            for k in 0..<(points.count - 1) {
                if let ink = line([points[k], points[k + 1]], head: true) { inks.append(ink) }
            }
            return steps(inks)
        }
    }

    // MARK: Maps

    /// A grid carried through a map (x, y) → [X, Y]: a matrix turning the plane, a shear, a nonlinear warp, a
    /// change of coordinates. The grid it started from stays behind faintly. To watch it happen, the map can move
    /// with t ("lerp(x, 2*x + y, t)").
    private func buildWarp(_ spec: CursorShapeSpec, _ plane: CursorPlane) -> [CursorInk] {
        guard let fx = spec.planeX, let fy = spec.planeY else { return [] }
        let frame = plane.frame
        // The grid reaches past the graph, so whatever the map brings in from outside is drawn too.
        let xSpan = frame.x.hi - frame.x.lo, ySpan = frame.y.hi - frame.y.lo
        let xs = Self.gridValues(frame.x.lo - xSpan / 2, frame.x.hi + xSpan / 2, inside: frame.x, lines: spec.steps)
        let ys = Self.gridValues(frame.y.lo - ySpan / 2, frame.y.hi + ySpan / 2, inside: frame.y, lines: spec.steps)
        guard let xFirst = xs.first, let xLast = xs.last, let yFirst = ys.first, let yLast = ys.last else { return [] }
        let samples = 64
        var path = Path(), ghost = Path()
        func run(_ point: (Double) -> (Double, Double)) {
            var started = false
            for s in 0...samples {
                let (x, y) = point(Double(s) / Double(samples))
                let a = fx(x: x, y: y, t: spec.time, n: spec.index), b = fy(x: x, y: y, t: spec.time, n: spec.index)
                guard a.isFinite, b.isFinite, abs(a) < 1e9, abs(b) < 1e9 else { started = false; continue }
                let p = plane.at(a, b)
                if started { path.addLine(to: p) } else { path.move(to: p); started = true }
            }
        }
        for x in xs {
            run { (x, yFirst + (yLast - yFirst) * $0) }
            if x >= frame.x.lo - 1e-9, x <= frame.x.hi + 1e-9 {
                ghost.move(to: plane.at(x, frame.y.lo))
                ghost.addLine(to: plane.at(x, frame.y.hi))
            }
        }
        for y in ys {
            run { (xFirst + (xLast - xFirst) * $0, y) }
            if y >= frame.y.lo - 1e-9, y <= frame.y.hi + 1e-9 {
                ghost.move(to: plane.at(frame.x.lo, y))
                ghost.addLine(to: plane.at(frame.x.hi, y))
            }
        }
        guard !path.isEmpty else { return [] }
        var ink = blank(spec)
        ink.path = path
        ink.fill = .none
        if spec.json["weight"] == nil { ink.width = onBoard ? 1.3 : 1.6 }
        ink.clip = plane.plot.insetBy(dx: -1, dy: -1)
        ink.traceCap = 1.2
        if spec.ghost, !ghost.isEmpty { ink.marks.append(CursorMark(at: 0, path: ghost, faint: true)) }
        finish(&ink)
        labelled(&ink, spec, plane)
        return [ink]
    }

    /// Grid lines from `lo` to `hi`: whole numbers when there are few enough, else round steps; `lines` across the
    /// graph's own range when given.
    static func gridValues(_ lo: Double, _ hi: Double, inside range: (lo: Double, hi: Double), lines: Int?) -> [Double] {
        let step: Double
        if let lines, lines >= 2 {
            step = (range.hi - range.lo) / Double(lines - 1)
        } else if hi - lo <= 40 {
            step = 1
        } else {
            let raw = (range.hi - range.lo) / 8
            let power = pow(10, floor(log10(raw)))
            step = [1, 2, 5, 10].map { $0 * power }.first { $0 >= raw } ?? 10 * power
        }
        guard step > 0, (hi - lo) / step < 120 else { return [] }
        let anchor = lines != nil ? range.lo : 0
        let first = anchor + ceil((lo - anchor) / step - 1e-9) * step
        return Swift.stride(from: first, through: hi + step * 1e-6, by: step).map { $0 }
    }

    /// Its label: where it's asked for (in the graph's data), else a clear spot along it.
    private func labelled(_ ink: inout CursorInk, _ spec: CursorShapeSpec, _ plane: CursorPlane) {
        guard let label = spec.label else { return }
        let point = spec.labelAt.map(plane.place) ?? clearLabelPoint(label, for: ink, joined: false, along: [0.9, 0.7, 0.5])
        ink.label = CursorInkLabel(text: label, point: point, chip: !onBoard)
    }
}

/// A graph's data and where it's drawn.
struct CursorPlane {
    let frame: CursorAxes
    /// The plot area, in overlay points.
    let plot: CGRect
    let map: (CGPoint) -> CGPoint

    /// A point in the graph's data → overlay points.
    func at(_ x: Double, _ y: Double) -> CGPoint { map(frame.place(CGPoint(x: x, y: y))) }

    func place(_ point: CGPoint) -> CGPoint { at(Double(point.x), Double(point.y)) }

    /// Overlay points per unit of data along x and along y (negative where the axis runs up the screen).
    var scale: (x: CGFloat, y: CGFloat) {
        let o = at(frame.x.lo, frame.y.lo), a = at(frame.x.lo + 1, frame.y.lo), b = at(frame.x.lo, frame.y.lo + 1)
        return (a.x - o.x, b.y - o.y)
    }

    func contains(_ x: Double, _ y: Double, margin: Double = 0) -> Bool {
        let mx = (frame.x.hi - frame.x.lo) * margin, my = (frame.y.hi - frame.y.lo) * margin
        return x >= frame.x.lo - mx && x <= frame.x.hi + mx && y >= frame.y.lo - my && y <= frame.y.hi + my
    }
}
