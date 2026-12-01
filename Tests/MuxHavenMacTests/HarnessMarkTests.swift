#if os(macOS)
import AppKit
import MuxHavenCore
import SwiftUI
import Testing
@testable import MuxHavenMac

@MainActor struct HarnessMarkTests {
    @Test func agentMarksAreDistinctAtSidebarAndTileSizes() throws {
        for size: CGFloat in [16, 20] {
            for scale: CGFloat in [1, 2] {
                for scheme in [ColorScheme.light, .dark] {
                    let images = try [HarnessKind.claudeCode, .codexCLI, .opencode].map {
                        try renderedPixels(HarnessMark(kind: $0, size: size), size: size, scale: scale, scheme: scheme)
                    }
                    #expect(Set(images).count == 3, "Each harness needs its own visible mark at \(size) points, \(scale)×, in \(scheme)")
                    for pixels in images {
                        #expect(stride(from: 3, to: pixels.count, by: 4).contains { pixels[$0] > 0 },
                                "The mark must contain visible pixels")
                    }
                }
            }
        }
    }

    @Test func markShapesExistForEveryAgent() {
        #expect(HarnessMarkShapes.shape(for: .shell) == nil)
        for kind in [HarnessKind.claudeCode, .codexCLI, .opencode] {
            let shape = HarnessMarkShapes.shape(for: kind)
            #expect(shape != nil)
            #expect(shape?.path(in: CGRect(x: 0, y: 0, width: 20, height: 20)).isEmpty == false)
        }
    }

    @Test func vectorMarksAspectFitWithoutFillingTheirCounters() throws {
        let openCode = try #require(HarnessMarkShapes.shape(for: .opencode))
        let path = openCode.path(in: CGRect(x: 0, y: 0, width: 20, height: 20))
        #expect(path.boundingRect == CGRect(x: 2, y: 0, width: 16, height: 20))
        #expect(path.contains(CGPoint(x: 3, y: 10), eoFill: true))
        #expect(path.contains(CGPoint(x: 10, y: 6), eoFill: true) == false)
        #expect(path.contains(CGPoint(x: 10, y: 12), eoFill: true) == false)

        let codex = try #require(HarnessMarkShapes.shape(for: .codexCLI))
        let codexPath = codex.path(in: CGRect(x: 0, y: 0, width: 24, height: 24))
        #expect(codexPath.contains(CGPoint(x: 14, y: 14.5), eoFill: true))
        #expect(codexPath.contains(CGPoint(x: 8.5, y: 9.4), eoFill: true))
        #expect(codexPath.contains(CGPoint(x: 12, y: 12), eoFill: true) == false)
        #expect(codexPath.contains(CGPoint(x: 0, y: 0), eoFill: true) == false)

        let box = CGRect(x: 7, y: 13, width: 40, height: 24)
        for shape in [openCode, codex] {
            let bounds = shape.path(in: box).boundingRect
            #expect(bounds.minX >= box.minX && bounds.maxX <= box.maxX)
            #expect(bounds.minY >= box.minY && bounds.maxY <= box.maxY)
            #expect(abs(bounds.midX - box.midX) < 0.01)
            #expect(abs(bounds.midY - box.midY) < 0.01)
        }
    }

    @Test func clawdRendersOnWholeDevicePixels() {
        for size: CGFloat in [16, 20] {
            for scale: CGFloat in [1, 2] {
                let box = CGRect(x: 0, y: 0, width: size, height: size)
                let path = ClawdShape(displayScale: scale).path(in: box)
                #expect(path.isEmpty == false)
                #expect(box.contains(path.boundingRect))
                path.cgPath.applyWithBlock { element in
                    let count: Int
                    switch element.pointee.type {
                    case .moveToPoint, .addLineToPoint: count = 1
                    case .addQuadCurveToPoint: count = 2
                    case .addCurveToPoint: count = 3
                    case .closeSubpath: count = 0
                    @unknown default: count = 0
                    }
                    for index in 0..<count {
                        let point = element.pointee.points[index]
                        #expect(abs(point.x * scale - (point.x * scale).rounded()) < 0.000001)
                        #expect(abs(point.y * scale - (point.y * scale).rounded()) < 0.000001)
                    }
                }
            }
        }
    }


    @Test func clawdKeepsBothEyesAndSeparatedFeetAtOneTimesSidebarSize() {
        let path = ClawdShape(displayScale: 1).path(in: CGRect(x: 0, y: 0, width: 16, height: 16))
        for eye in [CGPoint(x: 4.5, y: 6), CGPoint(x: 11.5, y: 6)] {
            #expect(path.contains(eye) == false, "Both eyes must remain open")
        }
        for foot in [CGPoint(x: 2.5, y: 11.5), CGPoint(x: 4.5, y: 11.5),
                     CGPoint(x: 11.5, y: 11.5), CGPoint(x: 13.5, y: 11.5)] {
            #expect(path.contains(foot), "All four feet must remain visible")
        }
        for gap in [CGPoint(x: 3.5, y: 11.5), CGPoint(x: 12.5, y: 11.5)] {
            #expect(path.contains(gap) == false, "Each pair of feet must stay separated")
        }
    }

    private func renderedPixels(_ view: some View, size: CGFloat, scale: CGFloat, scheme: ColorScheme) throws -> Data {
        let renderer = ImageRenderer(content: view
            .frame(width: size, height: size)
            .environment(\.colorScheme, scheme)
            .environment(\.displayScale, scale))
        renderer.scale = scale
        let image = try #require(renderer.cgImage)
        let context = try #require(CGContext(
            data: nil, width: image.width, height: image.height,
            bitsPerComponent: 8, bytesPerRow: image.width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let bytes = try #require(context.data)
        return Data(bytes: bytes, count: image.width * image.height * 4)
    }
}
#endif
