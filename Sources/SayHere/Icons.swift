import SwiftUI

// MARK: - Say Here's own icon set
// They used to be stock SF Symbols. This set is drawn in the spirit of the logo:
// - A 20×20 grid (shapes drawn in the middle 15 units, filling the view), a uniform stroke width
//   (about 1.4pt), round caps and joins, continuous corners on all rounded rectangles;
// - Each icon has a "signal dot" (the red dot in the logo): the same color as the strokes
//   normally, signal red when selected, with a very faint fill inside the shape;
//   e.g. the door of Home, the knob of a switch, the fn key on a keyboard, the
//   period at the end of text, the landing point of the pointer trail.
// - Strokes, solid dots, signal dots and the selection fill are drawn separately, all following MP's colors in light and dark mode.

enum Icon: String, CaseIterable {
    // Sidebar
    case home, insights, style, dictionary, settings, feedback, help, community
    // Settings pages
    case account, privacy, general, shortcuts, transcription, pointer, permissions, storage, about
    // Small tool icons
    case search, copy, folder, more, close, check, plus, reset, enter, info
    // Insights page, share panel
    case share, download, external, prev, next
    // Invite friends (the sidebar's "Invite, Get $15", the avatar menu)
    case gift
    // The three numbers at the top of the plan page after the trial ends: words spoken, time saved, recordings made
    case words, timeSaved, recordings

    /// Discord logo (path from Simple Icons, 24×24 canvas), scaled into the 20 grid: about 14.9 wide, centered
    private static let discordMark: Path = {
        let k: CGFloat = 0.62
        return SVGPath.parse(discordPath).applying(CGAffineTransform(translationX: 10 - 12 * k, y: 10 - 12 * k).scaledBy(x: k, y: k))
    }()
    private static let discordPath = "M20.317 4.3698a19.7913 19.7913 0 00-4.8851-1.5152.0741.0741 0 00-.0785.0371c-.211.3753-.4447.8648-.6083 1.2495-1.8447-.2762-3.68-.2762-5.4868 0-.1636-.3933-.4058-.8742-.6177-1.2495a.077.077 0 00-.0785-.037 19.7363 19.7363 0 00-4.8852 1.515.0699.0699 0 00-.0321.0277C.5334 9.0458-.319 13.5799.0992 18.0578a.0824.0824 0 00.0312.0561c2.0528 1.5076 4.0413 2.4228 5.9929 3.0294a.0777.0777 0 00.0842-.0276c.4616-.6304.8731-1.2952 1.226-1.9942a.076.076 0 00-.0416-.1057c-.6528-.2476-1.2743-.5495-1.8722-.8923a.077.077 0 01-.0076-.1277c.1258-.0943.2517-.1923.3718-.2914a.0743.0743 0 01.0776-.0105c3.9278 1.7933 8.18 1.7933 12.0614 0a.0739.0739 0 01.0785.0095c.1202.099.246.1981.3728.2924a.077.077 0 01-.0066.1276 12.2986 12.2986 0 01-1.873.8914.0766.0766 0 00-.0407.1067c.3604.698.7719 1.3628 1.225 1.9932a.076.076 0 00.0842.0286c1.961-.6067 3.9495-1.5219 6.0023-3.0294a.077.077 0 00.0313-.0552c.5004-5.177-.8382-9.6739-3.5485-13.6604a.061.061 0 00-.0312-.0286zM8.02 15.3312c-1.1825 0-2.1569-1.0857-2.1569-2.419 0-1.3332.9555-2.4189 2.157-2.4189 1.2108 0 2.1757 1.0952 2.1568 2.419 0 1.3332-.9555 2.4189-2.1569 2.4189zm7.9748 0c-1.1825 0-2.1569-1.0857-2.1569-2.419 0-1.3332.9554-2.4189 2.1569-2.4189 1.2108 0 2.1757 1.0952 2.1568 2.419 0 1.3332-.946 2.4189-2.1568 2.4189Z"

    var glyph: Glyph {
        switch self {
        case .home:
            let house = Path { p in
                p.move(to: pt(4.6, 8.7)); p.addLine(to: pt(10, 4.1)); p.addLine(to: pt(15.4, 8.7))
                p.addLine(to: pt(15.4, 14.2)); p.addQuadCurve(to: pt(13.2, 16.4), control: pt(15.4, 16.4))
                p.addLine(to: pt(6.8, 16.4)); p.addQuadCurve(to: pt(4.6, 14.2), control: pt(4.6, 16.4))
                p.closeSubpath()
            }
            return Glyph(stroke: house, dot: circle(10, 12.1, 1.75), tint: house)
        case .insights:
            // A polyline going up, its newest point is the signal dot; when selected, a faint fill under the line
            let pts = [pt(3.6, 14.6), pt(7.3, 10.4), pt(10.5, 12.6), pt(14.6, 6.8)]
            let trend = Path { p in p.addLines(pts) }
            var s = trend
            s.addPath(line(3.6, 17.0, 16.4, 17.0))
            let area = Path { p in p.addLines(pts); p.addLine(to: pt(14.6, 17.0)); p.addLine(to: pt(3.6, 17.0)); p.closeSubpath() }
            return Glyph(stroke: s, dot: circle(14.6, 6.8, 1.9), tint: area)
        case .style:
            // Style: a fountain pen nib, the slit in the middle running to the tip, the breather
            // hole is the signal dot; when selected, a faint fill inside the nib
            let nib = Path { p in
                p.move(to: pt(10, 16.9))
                p.addLine(to: pt(5.5, 10.4)); p.addQuadCurve(to: pt(6.6, 7.2), control: pt(5.0, 8.4))
                p.addLine(to: pt(8.1, 3.6)); p.addLine(to: pt(11.9, 3.6))
                p.addLine(to: pt(13.4, 7.2)); p.addQuadCurve(to: pt(14.5, 10.4), control: pt(15.0, 8.4))
                p.closeSubpath()
            }
            var s = nib
            s.addPath(line(10, 16.9, 10, 12.0))
            return Glyph(stroke: s, dot: circle(10, 10.1, 1.5), tint: nib)
        case .dictionary:
            // A tag (dictionary entry), the string hole is the signal dot
            let tag = Path { p in
                p.move(to: pt(9.4, 3.4)); p.addLine(to: pt(14.4, 3.4))
                p.addQuadCurve(to: pt(16.6, 5.6), control: pt(16.6, 3.4)); p.addLine(to: pt(16.6, 10.4))
                p.addQuadCurve(to: pt(15.9, 12.1), control: pt(16.6, 11.4)); p.addLine(to: pt(11.3, 16.7))
                p.addQuadCurve(to: pt(8.7, 16.7), control: pt(10.0, 18.0)); p.addLine(to: pt(3.3, 11.3))
                p.addQuadCurve(to: pt(3.3, 8.7), control: pt(2.0, 10.0)); p.addLine(to: pt(7.7, 4.1))
                p.addQuadCurve(to: pt(9.4, 3.4), control: pt(8.4, 3.4))
                p.closeSubpath()
            }
            // A tilted tag looks bigger than the other icons, so scale it down a bit overall
            let k: CGFloat = 0.88, t = CGAffineTransform(translationX: 10 * (1 - k), y: 10 * (1 - k)).scaledBy(x: k, y: k)
            return Glyph(stroke: tag.applying(t), dot: circle(12.9, 7.1, 1.5).applying(t), tint: tag.applying(t))
        case .settings:
            var s = line(3.6, 6.8, 10.1, 6.8)
            s.addPath(line(14.7, 6.8, 16.4, 6.8))
            s.addPath(circle(12.4, 6.8, 2.3))
            s.addPath(line(3.6, 13.2, 5.3, 13.2))
            s.addPath(line(9.9, 13.2, 16.4, 13.2))
            return Glyph(stroke: s, dot: circle(7.6, 13.2, 2.3))
        case .feedback:
            let bubble = Path { p in
                p.move(to: pt(7.2, 3.9)); p.addLine(to: pt(12.8, 3.9))
                p.addQuadCurve(to: pt(16.6, 7.7), control: pt(16.6, 3.9)); p.addLine(to: pt(16.6, 10.1))
                p.addQuadCurve(to: pt(12.8, 13.9), control: pt(16.6, 13.9)); p.addLine(to: pt(9.6, 13.9))
                p.addLine(to: pt(6.3, 16.6)); p.addLine(to: pt(6.7, 13.85))
                p.addQuadCurve(to: pt(3.4, 10.1), control: pt(3.4, 13.7)); p.addLine(to: pt(3.4, 7.7))
                p.addQuadCurve(to: pt(7.2, 3.9), control: pt(3.4, 3.9))
                p.closeSubpath()
            }
            // A sentence inside: a short dash + the signal dot
            var s = bubble
            s.addPath(line(6.9, 8.9, 9.9, 8.9))
            return Glyph(stroke: s, dot: circle(12.9, 8.9, 1.4), tint: bubble)
        case .help:
            var s = circle(10, 10, 6.9)
            s.addPath(Path { p in
                p.move(to: pt(7.9, 8.1))
                p.addQuadCurve(to: pt(10, 5.9), control: pt(7.9, 5.9))
                p.addQuadCurve(to: pt(12.1, 7.9), control: pt(12.1, 5.9))
                p.addQuadCurve(to: pt(10.8, 9.7), control: pt(12.1, 9.1))
                p.addQuadCurve(to: pt(10, 11.0), control: pt(10, 10.1))
            })
            return Glyph(stroke: s, dot: circle(10, 13.7, 1.15), tint: circle(10, 10, 6.9))
        case .gift:
            // Gift box: body, lid, a vertical ribbon, two bow loops on top; the knot is the signal dot
            let body = rr(4.4, 9.4, 15.6, 16.6, 1.6)
            var s = body
            s.addPath(rr(3.4, 6.8, 16.6, 9.4, 1.2))
            s.addPath(line(10, 9.4, 10, 16.6))
            s.addPath(Path { p in
                p.move(to: pt(10, 6.8))
                p.addCurve(to: pt(6.3, 4.9), control1: pt(8.4, 6.8), control2: pt(6.3, 6.5))
                p.addCurve(to: pt(10, 6.8), control1: pt(6.3, 3.0), control2: pt(9.0, 3.4))
                p.addCurve(to: pt(13.7, 4.9), control1: pt(11.0, 3.4), control2: pt(13.7, 3.0))
                p.addCurve(to: pt(10, 6.8), control1: pt(13.7, 6.5), control2: pt(11.6, 6.8))
            })
            return Glyph(stroke: s, dot: circle(10, 6.8, 1.45), tint: body)
        case .community:
            // Join Community: Discord's official logo (shape unchanged, no signal dot,
            // black / white only; see IconView and Discord's brand guidelines).
            // The logo fills the 24×24 canvas horizontally; scaled to about the size of the other icons and centered in the grid
            return Glyph(stroke: Path(), solid: Self.discordMark)
        case .account:
            let shoulders = Path { p in
                p.move(to: pt(4.3, 16.4))
                p.addCurve(to: pt(10, 11.7), control1: pt(4.6, 13.3), control2: pt(6.9, 11.7))
                p.addCurve(to: pt(15.7, 16.4), control1: pt(13.1, 11.7), control2: pt(15.4, 13.3))
            }
            var s = shoulders
            s.addPath(circle(10, 7.0, 2.9))
            return Glyph(stroke: s, tint: circle(10, 7.0, 2.9))
        case .general:
            let pill = rr(2.8, 5.7, 17.2, 14.3, 4.3)
            return Glyph(stroke: pill, dot: circle(12.9, 10, 2.3), tint: pill)
        case .shortcuts:
            // Keyboard: the bottom-left key is fn (the signal dot), with a space bar next to it
            let board = rr(2.6, 5.0, 17.4, 15.0, 2.8)
            var s = board
            s.addPath(line(8.3, 12.0, 14.4, 12.0))
            var keys = Path()
            for x in [5.6, 8.4, 11.6, 14.4] as [CGFloat] { keys.addPath(circle(x, 8.4, 0.8)) }
            return Glyph(stroke: s, solid: keys, dot: circle(5.6, 12.0, 1.3), tint: board)
        case .transcription:
            var s = line(3.6, 5.6, 16.4, 5.6)
            s.addPath(line(3.6, 10, 16.4, 10))
            s.addPath(line(3.6, 14.4, 10.4, 14.4))
            return Glyph(stroke: s, dot: circle(13.9, 14.4, 1.55))
        case .pointer:
            // Mouse arrow + the point it's pointing at (the signal dot)
            let arrow = Path { p in
                p.move(to: pt(4.6, 4.2)); p.addLine(to: pt(4.6, 15.4)); p.addLine(to: pt(7.6, 12.6))
                p.addLine(to: pt(9.7, 16.8)); p.addLine(to: pt(11.6, 15.9)); p.addLine(to: pt(9.5, 11.7))
                p.addLine(to: pt(13.6, 11.5)); p.closeSubpath()
            }
            return Glyph(stroke: arrow, dot: circle(14.9, 5.2, 1.6), tint: arrow)
        case .permissions:
            let shield = Path { p in
                p.move(to: pt(10, 3.3)); p.addLine(to: pt(15.4, 5.3)); p.addLine(to: pt(15.4, 9.6))
                p.addQuadCurve(to: pt(10, 16.8), control: pt(15.4, 14.6))
                p.addQuadCurve(to: pt(4.6, 9.6), control: pt(4.6, 14.6))
                p.addLine(to: pt(4.6, 5.3)); p.closeSubpath()
            }
            var s = shield
            s.addPath(line(10, 10.7, 10, 12.4))
            return Glyph(stroke: s, dot: circle(10, 9.0, 1.5), tint: shield)
        case .privacy:
            // Data and Privacy: a check mark in a shield (distinct from the "Permissions"
            // shield with a keyhole)
            let shield = Path { p in
                p.move(to: pt(10, 3.3)); p.addLine(to: pt(15.4, 5.3)); p.addLine(to: pt(15.4, 9.6))
                p.addQuadCurve(to: pt(10, 16.8), control: pt(15.4, 14.6))
                p.addQuadCurve(to: pt(4.6, 9.6), control: pt(4.6, 14.6))
                p.addLine(to: pt(4.6, 5.3)); p.closeSubpath()
            }
            var s = shield
            s.addPath(Path { p in p.move(to: pt(7.5, 10.1)); p.addLine(to: pt(9.3, 11.9)); p.addLine(to: pt(12.6, 8.4)) })
            return Glyph(stroke: s, tint: shield)
        case .storage:
            let top = rr(3.6, 4.0, 16.4, 9.3, 2.3), bottom = rr(3.6, 10.7, 16.4, 16.0, 2.3)
            var s = top
            s.addPath(bottom)
            var t = top
            t.addPath(bottom)
            return Glyph(stroke: s, solid: circle(13.3, 13.35, 1.0), dot: circle(13.3, 6.65, 1.0), tint: t)
        case .about:
            var s = circle(10, 10, 6.9)
            s.addPath(line(10, 9.3, 10, 13.6))
            return Glyph(stroke: s, dot: circle(10, 6.6, 1.15), tint: circle(10, 10, 6.9))
        case .search:
            var s = circle(8.9, 8.9, 5.0)
            s.addPath(line(12.6, 12.6, 16.2, 16.2))
            return Glyph(stroke: s)
        case .copy:
            var s = rr(3.6, 6.8, 13.2, 16.4, 2.4)
            s.addPath(Path { p in
                p.move(to: pt(6.8, 6.4)); p.addLine(to: pt(6.8, 6.0))
                p.addQuadCurve(to: pt(9.2, 3.6), control: pt(6.8, 3.6)); p.addLine(to: pt(14.0, 3.6))
                p.addQuadCurve(to: pt(16.4, 6.0), control: pt(16.4, 3.6)); p.addLine(to: pt(16.4, 10.8))
                p.addQuadCurve(to: pt(14.0, 13.2), control: pt(16.4, 13.2)); p.addLine(to: pt(13.6, 13.2))
            })
            return Glyph(stroke: s)
        case .folder:
            let f = Path { p in
                p.move(to: pt(3.4, 6.3)); p.addQuadCurve(to: pt(5.5, 4.2), control: pt(3.4, 4.2))
                p.addLine(to: pt(7.9, 4.2)); p.addLine(to: pt(9.7, 6.0)); p.addLine(to: pt(14.5, 6.0))
                p.addQuadCurve(to: pt(16.6, 8.1), control: pt(16.6, 6.0)); p.addLine(to: pt(16.6, 13.7))
                p.addQuadCurve(to: pt(14.5, 15.8), control: pt(16.6, 15.8)); p.addLine(to: pt(5.5, 15.8))
                p.addQuadCurve(to: pt(3.4, 13.7), control: pt(3.4, 15.8)); p.closeSubpath()
            }
            return Glyph(stroke: f)
        case .more:
            var d = circle(4.8, 10, 1.3)
            d.addPath(circle(10, 10, 1.3))
            d.addPath(circle(15.2, 10, 1.3))
            return Glyph(stroke: Path(), solid: d)
        case .close:
            var s = line(5.6, 5.6, 14.4, 14.4)
            s.addPath(line(14.4, 5.6, 5.6, 14.4))
            return Glyph(stroke: s)
        case .check:
            return Glyph(stroke: Path { p in p.move(to: pt(4.6, 10.4)); p.addLine(to: pt(8.3, 14.1)); p.addLine(to: pt(15.4, 6.2)) })
        case .plus:
            var s = line(10, 4.4, 10, 15.6)
            s.addPath(line(4.4, 10, 15.6, 10))
            return Glyph(stroke: s)
        case .reset:
            // ↺: starts at the top left, goes down, around the bottom and the right back to the top, arrow pointing left
            let c = pt(10, 10.6), r: CGFloat = 5.6
            var s = Path { p in
                for (i, deg) in stride(from: 205.0, through: -86.0, by: -7.0).enumerated() {
                    let a = deg * .pi / 180, q = pt(c.x + r * cos(a), c.y + r * sin(a))
                    if i == 0 { p.move(to: q) } else { p.addLine(to: q) }
                }
            }
            let e = pt(c.x + r * cos(-86 * .pi / 180), c.y + r * sin(-86 * .pi / 180))
            s.addPath(Path { p in p.move(to: pt(e.x + 2.3, e.y - 2.3)); p.addLine(to: e); p.addLine(to: pt(e.x + 2.3, e.y + 2.3)) })
            return Glyph(stroke: s)
        case .enter:
            var s = Path { p in p.move(to: pt(15.4, 4.6)); p.addLine(to: pt(15.4, 9.8)); p.addQuadCurve(to: pt(13.2, 12.0), control: pt(15.4, 12.0)); p.addLine(to: pt(4.8, 12.0)) }
            s.addPath(Path { p in p.move(to: pt(8.0, 8.8)); p.addLine(to: pt(4.8, 12.0)); p.addLine(to: pt(8.0, 15.2)) })
            return Glyph(stroke: s)
        case .info:
            var s = circle(10, 10, 7.0)
            s.addPath(line(10, 9.3, 10, 13.6))
            return Glyph(stroke: s, solid: circle(10, 6.6, 1.15))
        case .share:
            // Box + an upward arrow (the system's "Share" symbol), the box open at the top
            var s = Path { p in
                p.move(to: pt(7.4, 8.2)); p.addLine(to: pt(6.4, 8.2)); p.addQuadCurve(to: pt(4.4, 10.2), control: pt(4.4, 8.2))
                p.addLine(to: pt(4.4, 14.6)); p.addQuadCurve(to: pt(6.4, 16.6), control: pt(4.4, 16.6))
                p.addLine(to: pt(13.6, 16.6)); p.addQuadCurve(to: pt(15.6, 14.6), control: pt(15.6, 16.6))
                p.addLine(to: pt(15.6, 10.2)); p.addQuadCurve(to: pt(13.6, 8.2), control: pt(15.6, 8.2)); p.addLine(to: pt(12.6, 8.2))
            }
            s.addPath(line(10, 3.2, 10, 11.6))
            s.addPath(Path { p in p.move(to: pt(7.3, 5.9)); p.addLine(to: pt(10, 3.2)); p.addLine(to: pt(12.7, 5.9)) })
            return Glyph(stroke: s)
        case .download:
            var s = line(10, 3.6, 10, 12.2)
            s.addPath(Path { p in p.move(to: pt(6.8, 9.0)); p.addLine(to: pt(10, 12.2)); p.addLine(to: pt(13.2, 9.0)) })
            s.addPath(Path { p in
                p.move(to: pt(4.2, 12.6)); p.addLine(to: pt(4.2, 14.4)); p.addQuadCurve(to: pt(6.2, 16.4), control: pt(4.2, 16.4))
                p.addLine(to: pt(13.8, 16.4)); p.addQuadCurve(to: pt(15.8, 14.4), control: pt(15.8, 16.4)); p.addLine(to: pt(15.8, 12.6))
            })
            return Glyph(stroke: s)
        case .external:
            // ↗: open in the browser
            var s = line(9.0, 11.0, 15.4, 4.6)
            s.addPath(Path { p in p.move(to: pt(10.6, 4.6)); p.addLine(to: pt(15.4, 4.6)); p.addLine(to: pt(15.4, 9.4)) })
            s.addPath(Path { p in
                p.move(to: pt(8.6, 5.6)); p.addLine(to: pt(6.4, 5.6)); p.addQuadCurve(to: pt(4.4, 7.6), control: pt(4.4, 5.6))
                p.addLine(to: pt(4.4, 13.6)); p.addQuadCurve(to: pt(6.4, 15.6), control: pt(4.4, 15.6))
                p.addLine(to: pt(12.4, 15.6)); p.addQuadCurve(to: pt(14.4, 13.6), control: pt(14.4, 15.6)); p.addLine(to: pt(14.4, 11.4))
            })
            return Glyph(stroke: s)
        case .prev:
            return Glyph(stroke: Path { p in p.move(to: pt(12.2, 4.6)); p.addLine(to: pt(6.8, 10)); p.addLine(to: pt(12.2, 15.4)) })
        case .next:
            return Glyph(stroke: Path { p in p.move(to: pt(7.8, 4.6)); p.addLine(to: pt(13.2, 10)); p.addLine(to: pt(7.8, 15.4)) })
        case .words:
            // Words spoken: a speech bubble (tail at the bottom left) with two lines of text
            // inside; the period at the end of the second line is the signal dot
            let bubble = Path { p in
                p.move(to: pt(5.6, 3.8)); p.addLine(to: pt(14.4, 3.8))
                p.addQuadCurve(to: pt(16.6, 6.0), control: pt(16.6, 3.8)); p.addLine(to: pt(16.6, 11.4))
                p.addQuadCurve(to: pt(14.4, 13.6), control: pt(16.6, 13.6)); p.addLine(to: pt(8.4, 13.6))
                p.addLine(to: pt(5.0, 16.4)); p.addLine(to: pt(5.2, 13.6))
                p.addQuadCurve(to: pt(3.4, 11.4), control: pt(3.4, 13.6)); p.addLine(to: pt(3.4, 6.0))
                p.addQuadCurve(to: pt(5.6, 3.8), control: pt(3.4, 3.8))
                p.closeSubpath()
            }
            var s = bubble
            s.addPath(line(6.6, 7.4, 13.4, 7.4))
            s.addPath(line(6.6, 10.2, 10.2, 10.2))
            return Glyph(stroke: s, dot: circle(12.6, 10.2, 1.1), tint: bubble)
        case .timeSaved:
            // Time saved: a stopwatch (dial, button on top), the hand pointing to the top right, the pivot is the signal dot
            let dial = circle(10, 11.0, 6.0)
            var s = dial
            s.addPath(line(8.4, 3.4, 11.6, 3.4))
            s.addPath(line(10, 3.4, 10, 5.0))
            s.addPath(line(10, 11.0, 12.8, 8.2))
            s.addPath(line(15.0, 5.6, 15.9, 6.5))
            return Glyph(stroke: s, dot: circle(10, 11.0, 1.35), tint: dial)
        case .recordings:
            // Recordings made: a record button (an outer ring; the dot in the middle is the signal dot)
            let ring = circle(10, 10, 6.4)
            return Glyph(stroke: ring, dot: circle(10, 10, 3.0), tint: ring)
        }
    }
}

/// The layers of an icon (all in the 20×20 grid)
struct Glyph {
    var stroke: Path
    var solid = Path()   // Solid, same color as the strokes
    var dot = Path()     // Signal dot: turns signal red when selected
    var tint = Path()    // A very faint fill when selected
}

private func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: y) }
private func line(_ x0: CGFloat, _ y0: CGFloat, _ x1: CGFloat, _ y1: CGFloat) -> Path {
    Path { p in p.move(to: pt(x0, y0)); p.addLine(to: pt(x1, y1)) }
}
private func circle(_ x: CGFloat, _ y: CGFloat, _ r: CGFloat) -> Path {
    Path(ellipseIn: CGRect(x: x - r, y: y - r, width: r * 2, height: r * 2))
}
private func rr(_ x0: CGFloat, _ y0: CGFloat, _ x1: CGFloat, _ y1: CGFloat, _ r: CGFloat) -> Path {
    Path(roundedRect: CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0), cornerRadius: r, style: .continuous)
}

/// Scale the paths in the 20×20 grid up to the view size (centered)
private struct GridShape: Shape {
    var path: Path
    func path(in r: CGRect) -> Path {
        let s = min(r.width, r.height) / 15   // Most shapes are drawn within 2.5…17.5: those 15 units fill the view
        return path.applying(CGAffineTransform(a: s, b: 0, c: 0, d: s, tx: r.midX - 10 * s, ty: r.midY - 10 * s))
    }
}

struct IconView: View {
    var icon: Icon
    var size: CGFloat = 18
    var selected = false
    var color: Color = MP.muted
    /// Stroke width (pt): by default derived from the size, about 1.4pt at 18pt, about 1.25pt at 14pt
    var weight: CGFloat? = nil

    var body: some View {
        let g = icon.glyph
        // Someone else's logo (Discord) is black / white only per its guidelines, not following our gray or ink
        let color = icon == .community ? MP.dyn(0x000000, 0xFFFFFF) : color
        ZStack {
            GridShape(path: g.tint).fill(color.opacity(selected ? 0.13 : 0))
            GridShape(path: g.stroke).stroke(color, style: StrokeStyle(lineWidth: weight ?? max(1.2, size * 0.078), lineCap: .round, lineJoin: .round))
            GridShape(path: g.solid).fill(color)
            GridShape(path: g.dot).fill(selected ? MP.red : color)
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

// MARK: - Icon overview (for checking --main-preview icons screenshots)

struct IconGallery: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 26) {
            ForEach([CGFloat(18), 40], id: \.self) { size in
                VStack(alignment: .leading, spacing: 14) {
                    row(size: size, selected: false)
                    row(size: size, selected: true)
                }
            }
            // How they actually look in the sidebar
            HStack(alignment: .top, spacing: 40) {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach([Icon.home, .insights, .style, .dictionary, .settings, .community, .feedback, .help], id: \.self) { i in
                        sample(i, selected: i == .home)
                    }
                }
                .frame(width: 200)
                VStack(alignment: .leading, spacing: 2) {
                    ForEach([Icon.account, .privacy, .general, .shortcuts, .transcription, .pointer, .permissions, .storage, .about], id: \.self) { i in
                        sample(i, selected: i == .shortcuts)
                    }
                }
                .frame(width: 200)
            }
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(MP.chrome)
        .foregroundStyle(MP.ink)
    }

    private func row(size: CGFloat, selected: Bool) -> some View {
        HStack(spacing: size < 30 ? 18 : 22) {
            ForEach(Icon.allCases, id: \.self) { i in
                IconView(icon: i, size: size, selected: selected, color: selected ? MP.ink : MP.muted)
            }
        }
    }

    private func sample(_ i: Icon, selected: Bool) -> some View {
        HStack(spacing: 13) {
            IconView(icon: i, size: 21, selected: selected, color: selected ? MP.ink : MP.muted, weight: 1.45)
            Text(i.rawValue).font(.system(size: 15.5, weight: selected ? .semibold : .regular))
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14).frame(height: 44)
        .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(selected ? MP.soft : .clear))
    }
}
