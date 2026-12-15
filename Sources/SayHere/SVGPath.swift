import SwiftUI

/// 极简的 SVG 路径（`<path d="…">`）解析，只用来画第三方的标志（Discord），自己的图标照旧在 Icons.swift 里手画。
/// 支持 M L H V C S Q T A Z（大小写都行，小写是相对坐标），数字可以紧挨着写（“.0741.0741”“0 00-4.88”）
enum SVGPath {
    static func parse(_ d: String) -> Path {
        var s = Scanner(Array(d.utf8))
        var path = Path()
        var cur = CGPoint.zero, start = CGPoint.zero
        var lastCtrl: CGPoint?          // 上一段三次曲线的第二个控制点（S 用）
        var lastQuad: CGPoint?          // 上一段二次曲线的控制点（T 用）
        var cmd: UInt8 = 0
        while true {
            s.skipSeparators()
            guard let c = s.peek() else { break }
            if Self.isCommand(c) { cmd = c; s.advance() } else if cmd == 0 { break }
            let rel = cmd >= 97   // 小写
            func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { rel ? CGPoint(x: cur.x + x, y: cur.y + y) : CGPoint(x: x, y: y) }
            switch cmd | 0x20 {   // 转成小写比较
            case UInt8(ascii: "m"):
                guard let x = s.number(), let y = s.number() else { return path }
                cur = p(x, y); start = cur; path.move(to: cur)
                cmd = rel ? UInt8(ascii: "l") : UInt8(ascii: "L")   // M 后面接着的坐标对按 L 算
                lastCtrl = nil; lastQuad = nil
            case UInt8(ascii: "l"):
                guard let x = s.number(), let y = s.number() else { return path }
                cur = p(x, y); path.addLine(to: cur); lastCtrl = nil; lastQuad = nil
            case UInt8(ascii: "h"):
                guard let x = s.number() else { return path }
                cur = CGPoint(x: rel ? cur.x + x : x, y: cur.y); path.addLine(to: cur); lastCtrl = nil; lastQuad = nil
            case UInt8(ascii: "v"):
                guard let y = s.number() else { return path }
                cur = CGPoint(x: cur.x, y: rel ? cur.y + y : y); path.addLine(to: cur); lastCtrl = nil; lastQuad = nil
            case UInt8(ascii: "c"):
                guard let x1 = s.number(), let y1 = s.number(), let x2 = s.number(), let y2 = s.number(),
                      let x = s.number(), let y = s.number() else { return path }
                let c1 = p(x1, y1), c2 = p(x2, y2), e = p(x, y)
                path.addCurve(to: e, control1: c1, control2: c2); cur = e; lastCtrl = c2; lastQuad = nil
            case UInt8(ascii: "s"):
                guard let x2 = s.number(), let y2 = s.number(), let x = s.number(), let y = s.number() else { return path }
                let c1 = lastCtrl.map { CGPoint(x: 2 * cur.x - $0.x, y: 2 * cur.y - $0.y) } ?? cur
                let c2 = p(x2, y2), e = p(x, y)
                path.addCurve(to: e, control1: c1, control2: c2); cur = e; lastCtrl = c2; lastQuad = nil
            case UInt8(ascii: "q"):
                guard let x1 = s.number(), let y1 = s.number(), let x = s.number(), let y = s.number() else { return path }
                let c1 = p(x1, y1), e = p(x, y)
                path.addQuadCurve(to: e, control: c1); cur = e; lastQuad = c1; lastCtrl = nil
            case UInt8(ascii: "t"):
                guard let x = s.number(), let y = s.number() else { return path }
                let c1 = lastQuad.map { CGPoint(x: 2 * cur.x - $0.x, y: 2 * cur.y - $0.y) } ?? cur
                let e = p(x, y)
                path.addQuadCurve(to: e, control: c1); cur = e; lastQuad = c1; lastCtrl = nil
            case UInt8(ascii: "a"):
                guard let rx = s.number(), let ry = s.number(), let rot = s.number(),
                      let large = s.flag(), let sweep = s.flag(), let x = s.number(), let y = s.number() else { return path }
                let e = p(x, y)
                Self.arc(&path, from: cur, to: e, rx: rx, ry: ry, rotation: rot, large: large, sweep: sweep)
                cur = e; lastCtrl = nil; lastQuad = nil
            case UInt8(ascii: "z"):
                path.closeSubpath(); cur = start; lastCtrl = nil; lastQuad = nil
                cmd = 0
            default:
                return path
            }
        }
        return path
    }

    private static func isCommand(_ c: UInt8) -> Bool { "MmLlHhVvCcSsQqTtAaZz".utf8.contains(c) }

    /// SVG 的椭圆弧（端点写法）换成几段三次曲线（SVG 规范附录 B.2.4 的换算）
    private static func arc(_ path: inout Path, from p0: CGPoint, to p1: CGPoint, rx rx0: CGFloat, ry ry0: CGFloat,
                            rotation deg: CGFloat, large: Bool, sweep: Bool) {
        guard p0 != p1 else { return }
        var rx = abs(rx0), ry = abs(ry0)
        guard rx > 0, ry > 0 else { path.addLine(to: p1); return }
        let phi = deg * .pi / 180, cosP = cos(phi), sinP = sin(phi)
        let dx = (p0.x - p1.x) / 2, dy = (p0.y - p1.y) / 2
        let x1 = cosP * dx + sinP * dy, y1 = -sinP * dx + cosP * dy
        let lambda = (x1 * x1) / (rx * rx) + (y1 * y1) / (ry * ry)
        if lambda > 1 { rx *= sqrt(lambda); ry *= sqrt(lambda) }
        let num = rx * rx * ry * ry - rx * rx * y1 * y1 - ry * ry * x1 * x1
        let den = rx * rx * y1 * y1 + ry * ry * x1 * x1
        var k = sqrt(max(0, num / den))
        if large == sweep { k = -k }
        let cx1 = k * rx * y1 / ry, cy1 = -k * ry * x1 / rx
        let cx = cosP * cx1 - sinP * cy1 + (p0.x + p1.x) / 2
        let cy = sinP * cx1 + cosP * cy1 + (p0.y + p1.y) / 2
        func angle(_ ux: CGFloat, _ uy: CGFloat, _ vx: CGFloat, _ vy: CGFloat) -> CGFloat {
            let a = atan2(ux * vy - uy * vx, ux * vx + uy * vy)
            return a
        }
        let t1 = angle(1, 0, (x1 - cx1) / rx, (y1 - cy1) / ry)
        var dt = angle((x1 - cx1) / rx, (y1 - cy1) / ry, (-x1 - cx1) / rx, (-y1 - cy1) / ry)
        if !sweep, dt > 0 { dt -= 2 * .pi } else if sweep, dt < 0 { dt += 2 * .pi }
        let segments = max(1, Int(ceil(abs(dt) / (.pi / 2))))
        let step = dt / CGFloat(segments)
        let alpha = 4.0 / 3.0 * tan(step / 4)
        func point(_ t: CGFloat) -> CGPoint {
            CGPoint(x: cx + rx * cos(t) * cosP - ry * sin(t) * sinP, y: cy + rx * cos(t) * sinP + ry * sin(t) * cosP)
        }
        func deriv(_ t: CGFloat) -> CGPoint {
            CGPoint(x: -rx * sin(t) * cosP - ry * cos(t) * sinP, y: -rx * sin(t) * sinP + ry * cos(t) * cosP)
        }
        var t = t1
        for i in 0..<segments {
            let tn = t + step
            let a = point(t), b = i == segments - 1 ? p1 : point(tn)
            let da = deriv(t), db = deriv(tn)
            path.addCurve(to: b, control1: CGPoint(x: a.x + alpha * da.x, y: a.y + alpha * da.y),
                          control2: CGPoint(x: b.x - alpha * db.x, y: b.y - alpha * db.y))
            t = tn
        }
    }

    /// 按字节读路径字符串：数字、弧线里的 0/1 标志、分隔符（空格、逗号）
    private struct Scanner {
        let b: [UInt8]
        var i = 0
        init(_ b: [UInt8]) { self.b = b }
        func peek() -> UInt8? { i < b.count ? b[i] : nil }
        mutating func advance() { i += 1 }
        mutating func skipSeparators() {
            while let c = peek(), c == 32 || c == 44 || c == 9 || c == 10 || c == 13 { i += 1 }
        }
        mutating func flag() -> Bool? {
            skipSeparators()
            guard let c = peek(), c == 48 || c == 49 else { return nil }
            i += 1
            return c == 49
        }
        mutating func number() -> CGFloat? {
            skipSeparators()
            let from = i
            if let c = peek(), c == 43 || c == 45 { i += 1 }   // + -
            var digits = false, dot = false
            while let c = peek() {
                if c >= 48 && c <= 57 { digits = true; i += 1 }
                else if c == 46, !dot { dot = true; i += 1 }   // 第二个小数点是下一个数的开头
                else { break }
            }
            if digits, let c = peek(), c == 101 || c == 69 {   // e / E
                var j = i + 1
                if j < b.count, b[j] == 43 || b[j] == 45 { j += 1 }
                if j < b.count, b[j] >= 48, b[j] <= 57 {
                    i = j
                    while let c = peek(), c >= 48 && c <= 57 { i += 1 }
                }
            }
            guard digits, let str = String(bytes: b[from..<i], encoding: .ascii), let v = Double(str) else { i = from; return nil }
            return CGFloat(v)
        }
    }
}
