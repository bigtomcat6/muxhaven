#if os(macOS)
import MuxHavenCore
import SwiftUI

/// Geometry translated from official artwork. See NOTICE and the harness-marks design for provenance.
enum HarnessMarkShapes {
    static func shape(for kind: HarnessKind, displayScale: CGFloat = 1) -> AnyShape? {
        switch kind {
        case .shell: nil
        case .claudeCode: AnyShape(ClawdShape(displayScale: displayScale))
        case .codexCLI: AnyShape(CodexMarkShape())
        case .opencode: AnyShape(OpenCodeMarkShape())
        }
    }
}

struct ClawdShape: Shape {
    var displayScale: CGFloat = 1

    // The official CLI's down-arms, open-eyes, both-feet frame. A quadrant is twice as tall as wide.
    private static let pixels: [[Bool]] = [
        "...#############..",
        "...##.#######.##..",
        ".#################",
        "...#############..",
        "...#.#.......#.#..",
    ].map { row in row.map { $0 == "#" } }

    func path(in rect: CGRect) -> Path {
        guard rect.width > 0, rect.height > 0 else { return Path() }
        let box = fittedMarkRect(CGSize(width: 18, height: 10), in: rect)
        let scale = displayScale > 0 && displayScale.isFinite ? displayScale : 1
        // Floor horizontal edges: at 16 pt/1× the discarded columns are empty margin/body,
        // preserving both one-cell eyes and the gaps between the feet.
        func snappedX(_ value: CGFloat) -> CGFloat { (value * scale).rounded(.down) / scale }
        func snappedY(_ value: CGFloat) -> CGFloat { (value * scale).rounded() / scale }
        var path = Path()
        for (row, pixels) in Self.pixels.enumerated() {
            for (column, filled) in pixels.enumerated() where filled {
                let x0 = snappedX(box.minX + CGFloat(column) * box.width / 18)
                let x1 = snappedX(box.minX + CGFloat(column + 1) * box.width / 18)
                let y0 = snappedY(box.minY + CGFloat(row) * box.height / 5)
                let y1 = snappedY(box.minY + CGFloat(row + 1) * box.height / 5)
                if x1 > x0, y1 > y0 {
                    path.addRect(CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0))
                }
            }
        }
        return path
    }
}

private struct OpenCodeMarkShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.addRect(CGRect(x: 0, y: 0, width: 16, height: 20))
        path.addRect(CGRect(x: 4, y: 4, width: 8, height: 12))
        return fittedMarkPath(path, viewBox: CGSize(width: 16, height: 20), in: rect)
    }
}

struct OpenCodeMarkInset: Shape {
    func path(in rect: CGRect) -> Path {
        let path = Path(CGRect(x: 4, y: 8, width: 8, height: 8))
        return fittedMarkPath(path, viewBox: CGSize(width: 16, height: 20), in: rect)
    }
}

private struct CodexMarkShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: 16.0005, y: 13.5992))
        path.addCurve(to: CGPoint(x: 16.9009, y: 14.4996),
                      control1: CGPoint(x: 16.4972, y: 13.5995), control2: CGPoint(x: 16.9007, y: 14.0029))
        path.addCurve(to: CGPoint(x: 16.0005, y: 15.4),
                      control1: CGPoint(x: 16.9009, y: 14.9965), control2: CGPoint(x: 16.4974, y: 15.3997))
        path.addLine(to: CGPoint(x: 13.0005, y: 15.4))
        path.addCurve(to: CGPoint(x: 12.1002, y: 14.4996),
                      control1: CGPoint(x: 12.5035, y: 15.4), control2: CGPoint(x: 12.1002, y: 14.9967))
        path.addCurve(to: CGPoint(x: 13.0005, y: 13.5992),
                      control1: CGPoint(x: 12.1004, y: 14.0027), control2: CGPoint(x: 12.5036, y: 13.5992))
        path.addLine(to: CGPoint(x: 16.0005, y: 13.5992))
        path.closeSubpath()
        path.move(to: CGPoint(x: 8.03765, y: 8.72811))
        path.addCurve(to: CGPoint(x: 9.27203, y: 9.03671),
                      control1: CGPoint(x: 8.46377, y: 8.47284), control2: CGPoint(x: 9.01638, y: 8.61074))
        path.addLine(to: CGPoint(x: 10.6177, y: 11.2789))
        path.addCurve(to: CGPoint(x: 10.6177, y: 12.7203),
                      control1: CGPoint(x: 10.8836, y: 11.7221), control2: CGPoint(x: 10.8834, y: 12.277))
        path.addLine(to: CGPoint(x: 9.27203, y: 14.9625))
        path.addCurve(to: CGPoint(x: 8.03765, y: 15.2711),
                      control1: CGPoint(x: 9.01633, y: 15.3887), control2: CGPoint(x: 8.46385, y: 15.5267))
        path.addCurve(to: CGPoint(x: 7.72906, y: 14.0367),
                      control1: CGPoint(x: 7.61143, y: 15.0153), control2: CGPoint(x: 7.47333, y: 14.4629))
        path.addLine(to: CGPoint(x: 8.95074, y: 11.9996))
        path.addLine(to: CGPoint(x: 7.72906, y: 9.96249))
        path.addCurve(to: CGPoint(x: 8.03765, y: 8.72811),
                      control1: CGPoint(x: 7.47341, y: 9.53628), control2: CGPoint(x: 7.61146, y: 8.98382))
        path.closeSubpath()
        path.move(to: CGPoint(x: 9.3316, y: 2.03768))
        path.addCurve(to: CGPoint(x: 14.356, y: 3.20174),
                      control1: CGPoint(x: 11.1644, y: 1.54688), control2: CGPoint(x: 13.0268, y: 2.04668))
        path.addCurve(to: CGPoint(x: 19.2935, y: 4.70663),
                      control1: CGPoint(x: 16.0859, y: 2.86512), control2: CGPoint(x: 17.9511, y: 3.36418))
        path.addCurve(to: CGPoint(x: 20.7964, y: 9.64217),
                      control1: CGPoint(x: 20.6356, y: 6.04882), control2: CGPoint(x: 21.1326, y: 7.91288))
        path.addCurve(to: CGPoint(x: 21.9625, y: 14.6685),
                      control1: CGPoint(x: 21.9527, y: 10.9716), control2: CGPoint(x: 22.4534, y: 12.8349))
        path.addCurve(to: CGPoint(x: 18.439, y: 18.439),
                      control1: CGPoint(x: 21.4711, y: 16.5025), control2: CGPoint(x: 20.1051, y: 17.8657))
        path.addCurve(to: CGPoint(x: 14.6695, y: 21.9615),
                      control1: CGPoint(x: 17.8658, y: 20.1047), control2: CGPoint(x: 16.503, y: 21.47))
        path.addCurve(to: CGPoint(x: 9.64312, y: 20.7955),
                      control1: CGPoint(x: 12.8356, y: 22.4528), control2: CGPoint(x: 10.9727, y: 21.9519))
        path.addCurve(to: CGPoint(x: 4.70757, y: 19.2926),
                      control1: CGPoint(x: 7.91371, y: 21.1319), control2: CGPoint(x: 6.04993, y: 20.635))
        path.addCurve(to: CGPoint(x: 3.20269, y: 14.357),
                      control1: CGPoint(x: 3.36558, y: 17.9505), control2: CGPoint(x: 2.86659, y: 16.0866))
        path.addCurve(to: CGPoint(x: 2.03863, y: 9.33065),
                      control1: CGPoint(x: 2.04693, y: 13.0273), control2: CGPoint(x: 1.54757, y: 11.1638))
        path.addCurve(to: CGPoint(x: 5.56011, y: 5.55917),
                      control1: CGPoint(x: 2.52997, y: 7.49759), control2: CGPoint(x: 3.89436, y: 6.13282))
        path.addCurve(to: CGPoint(x: 9.3316, y: 2.03768),
                      control1: CGPoint(x: 6.13382, y: 3.8935), control2: CGPoint(x: 7.49837, y: 2.52891))
        path.closeSubpath()
        path.move(to: CGPoint(x: 13.2623, y: 4.63534))
        path.addCurve(to: CGPoint(x: 9.79742, y: 3.77596),
                      control1: CGPoint(x: 12.3606, y: 3.80149), control2: CGPoint(x: 11.067, y: 3.4361))
        path.addCurve(to: CGPoint(x: 7.22515, y: 6.25253),
                      control1: CGPoint(x: 8.52745, y: 4.11626), control2: CGPoint(x: 7.58924, y: 5.0796))
        path.addCurve(to: CGPoint(x: 6.25445, y: 7.22323),
                      control1: CGPoint(x: 7.08145, y: 6.71575), control2: CGPoint(x: 6.71753, y: 7.07928))
        path.addCurve(to: CGPoint(x: 3.77789, y: 9.79647),
                      control1: CGPoint(x: 5.08133, y: 7.58702), control2: CGPoint(x: 4.11844, y: 8.52622))
        path.addCurve(to: CGPoint(x: 4.63531, y: 13.2623),
                      control1: CGPoint(x: 3.43759, y: 11.0667), control2: CGPoint(x: 3.80148, y: 12.3606))
        path.addCurve(to: CGPoint(x: 4.99078, y: 14.5885),
                      control1: CGPoint(x: 4.96467, y: 13.6184), control2: CGPoint(x: 5.09776, y: 14.1154))
        path.addCurve(to: CGPoint(x: 5.98101, y: 18.0191),
                      control1: CGPoint(x: 4.71939, y: 15.7864), control2: CGPoint(x: 5.05109, y: 17.0891))
        path.addCurve(to: CGPoint(x: 9.41168, y: 19.0084),
                      control1: CGPoint(x: 6.91085, y: 18.949), control2: CGPoint(x: 8.21345, y: 19.2801))
        path.addLine(to: CGPoint(x: 9.58941, y: 18.9791))
        path.addCurve(to: CGPoint(x: 10.5982, y: 19.2496),
                      control1: CGPoint(x: 9.94695, y: 18.9432), control2: CGPoint(x: 10.3065, y: 19.0397))
        path.addLine(to: CGPoint(x: 10.7378, y: 19.3639))
        path.addLine(to: CGPoint(x: 10.9117, y: 19.5142))
        path.addCurve(to: CGPoint(x: 14.2037, y: 20.2223),
                      control1: CGPoint(x: 11.8015, y: 20.2407), control2: CGPoint(x: 13.0127, y: 20.5413))
        path.addCurve(to: CGPoint(x: 16.775, y: 17.7457),
                      control1: CGPoint(x: 15.4733, y: 19.8818), control2: CGPoint(x: 16.4111, y: 18.9191))
        path.addCurve(to: CGPoint(x: 17.7466, y: 16.775),
                      control1: CGPoint(x: 16.9189, y: 17.2824), control2: CGPoint(x: 17.2832, y: 16.9186))
        path.addLine(to: CGPoint(x: 17.9634, y: 16.6998))
        path.addCurve(to: CGPoint(x: 20.2242, y: 14.2027),
                      control1: CGPoint(x: 19.0376, y: 16.2923), control2: CGPoint(x: 19.9051, y: 15.3936))
        path.addCurve(to: CGPoint(x: 19.3648, y: 10.7369),
                      control1: CGPoint(x: 20.5641, y: 12.9328), control2: CGPoint(x: 20.1989, y: 11.6385))
        path.addCurve(to: CGPoint(x: 19.0093, y: 9.41073),
                      control1: CGPoint(x: 19.0353, y: 10.3806), control2: CGPoint(x: 18.9021, y: 9.88399))
        path.addLine(to: CGPoint(x: 19.0533, y: 9.18514))
        path.addCurve(to: CGPoint(x: 18.0201, y: 5.98006),
                      control1: CGPoint(x: 19.2372, y: 8.0514), control2: CGPoint(x: 18.8917, y: 6.85176))
        path.addCurve(to: CGPoint(x: 14.5884, y: 4.98983),
                      control1: CGPoint(x: 17.0901, y: 5.05003), control2: CGPoint(x: 15.7865, y: 4.71826))
        path.addCurve(to: CGPoint(x: 13.2623, y: 4.63534),
                      control1: CGPoint(x: 14.1153, y: 5.09712), control2: CGPoint(x: 13.6186, y: 4.96467))
        path.closeSubpath()

        return fittedMarkPath(path, viewBox: CGSize(width: 24, height: 24), in: rect)
    }
}

private func fittedMarkRect(_ viewBox: CGSize, in rect: CGRect) -> CGRect {
    let scale = min(rect.width / viewBox.width, rect.height / viewBox.height)
    let size = CGSize(width: viewBox.width * scale, height: viewBox.height * scale)
    return CGRect(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2,
                  width: size.width, height: size.height)
}

private func fittedMarkPath(_ path: Path, viewBox: CGSize, in rect: CGRect) -> Path {
    guard rect.width > 0, rect.height > 0 else { return Path() }
    let box = fittedMarkRect(viewBox, in: rect)
    let scale = box.width / viewBox.width
    return path.applying(CGAffineTransform(a: scale, b: 0, c: 0, d: scale, tx: box.minX, ty: box.minY))
}
#endif
