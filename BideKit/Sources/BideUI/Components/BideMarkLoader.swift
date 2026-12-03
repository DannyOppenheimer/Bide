import SwiftUI

/// Indeterminate loading indicator built from the horizontal mark.
///
/// Each loop the tail retracts into the anchor dot, gathering the other dots as
/// it passes, the anchor swells as it absorbs them, and then the three dots
/// spring back out in a staggered ripple before the mark rests in full. The
/// anchor alternates between the far-left and far-right dots, loop by loop;
/// the switch happens while the mark rests in full, which looks the same
/// from either end.
/// With Reduce Motion on it shows the still mark gently fading in and out.
public struct BideMarkLoader: View {

    private let dotDiameter: CGFloat
    private let color: Color

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(dotDiameter: CGFloat = 8, color: Color = BideColor.primaryText) {
        self.dotDiameter = dotDiameter
        self.color = color
    }

    /// Length of one collapse-and-pop loop, in seconds.
    static let cycle: Double = 1.8

    public var body: some View {
        TimelineView(.animation) { context in
            let elapsed = context.date.timeIntervalSinceReferenceDate
            let phase = elapsed.truncatingRemainder(dividingBy: Self.cycle) / Self.cycle
            let loop = Int((elapsed / Self.cycle).rounded(.down))

            Group {
                if reduceMotion {
                    BideMark(.horizontal, dotDiameter: dotDiameter, color: color)
                        .opacity(0.55 + 0.45 * (0.5 + 0.5 * cos(phase * 2 * .pi)))
                } else {
                    BideMarkLoaderShape(
                        frame: .init(phase: phase),
                        dotDiameter: dotDiameter,
                        anchorsRight: Self.anchorsRight(onLoop: loop)
                    )
                    .fill(color)
                }
            }
            // Matches the resting horizontal mark, so swapping the loader for
            // a still mark (or text) doesn't shift the layout.
            .frame(width: dotDiameter * 7, height: dotDiameter, alignment: .leading)
        }
        .accessibilityElement()
        .accessibilityLabel("Loading")
    }

    /// Even loops collapse into the far-left dot, odd loops into the far-right.
    static func anchorsRight(onLoop loop: Int) -> Bool {
        loop % 2 != 0
    }
}

/// The loader's pose at one moment of its loop.
struct BideMarkLoaderFrame {

    /// Distance of each trailing dot from the anchor, in multiples of the dot spacing.
    var offsets: [Double]
    /// Scale applied to each trailing dot.
    var scales: [Double]
    /// Scale applied to the anchor dot.
    var anchorScale: Double

    /// Loop timeline, as fractions of the cycle.
    private static let collapseEnd = 0.30
    private static let holdEnd = 0.44
    private static let popEnd = 0.82
    /// Delay between successive dots springing out, as a fraction of the cycle.
    private static let stagger = 0.06

    init(offsets: [Double], scales: [Double], anchorScale: Double) {
        self.offsets = offsets
        self.scales = scales
        self.anchorScale = anchorScale
    }

    init(phase: Double) {
        switch phase {
        case ..<Self.collapseEnd:
            // The tail slides home and picks up each dot it reaches.
            let reach = 3 * (1 - Self.easeInOut(phase / Self.collapseEnd))
            offsets = (1...3).map { min(Double($0), reach) }
            scales = [1, 1, 1]
            anchorScale = 1

        case ..<Self.holdEnd:
            // Everything is inside the anchor; it swells and settles once.
            let t = (phase - Self.collapseEnd) / (Self.holdEnd - Self.collapseEnd)
            offsets = [0, 0, 0]
            scales = [1, 1, 1]
            anchorScale = 1 + 0.28 * sin(t * .pi)

        case ..<Self.popEnd:
            // Dots spring out nearest first, overshooting slightly before settling.
            let span = Self.popEnd - Self.holdEnd - 2 * Self.stagger
            let springs = (0..<3).map { index -> Double in
                let start = Self.holdEnd + Double(index) * Self.stagger
                return Self.spring(min(max((phase - start) / span, 0), 1))
            }
            offsets = springs.enumerated().map { Double($0.offset + 1) * $0.element }
            scales = springs.map { 0.55 + 0.45 * min($0, 1) }
            anchorScale = 1

        default:
            offsets = [1, 2, 3]
            scales = [1, 1, 1]
            anchorScale = 1
        }
    }

    /// Cubic ease-in-out on 0...1.
    static func easeInOut(_ x: Double) -> Double {
        x < 0.5 ? 4 * x * x * x : 1 - pow(-2 * x + 2, 3) / 2
    }

    /// Damped spring on 0...1: leaves fast, overshoots about 9%, lands on exactly 1.
    static func spring(_ x: Double) -> Double {
        guard x < 1 else { return 1 }
        return 1 - exp(-6 * x) * cos(2.5 * .pi * x)
    }
}

/// Draws one `BideMarkLoaderFrame` in the mark's proportions.
struct BideMarkLoaderShape: Shape {

    var frame: BideMarkLoaderFrame
    var dotDiameter: CGFloat
    /// Collapses into the far-right dot instead of the far-left one.
    var anchorsRight = false

    private var spacing: CGFloat { dotDiameter * 2 }
    /// Bar thickness scaled from the source SVG proportions, as in `BideMarkShape`.
    private var barThickness: CGFloat { max(1, dotDiameter * 0.24) }

    func path(in rect: CGRect) -> Path {
        let anchor = CGPoint(x: rect.minX + dotDiameter / 2, y: rect.midY)
        var path = Path()

        let reach = spacing * CGFloat(frame.offsets.max() ?? 0)
        if reach > 0.5 {
            path.addRect(
                CGRect(
                    x: anchor.x,
                    y: anchor.y - barThickness / 2,
                    width: reach,
                    height: barThickness
                )
            )
        }
        for (offset, scale) in zip(frame.offsets, frame.scales) {
            let centre = CGPoint(x: anchor.x + spacing * CGFloat(offset), y: anchor.y)
            path.addPath(dot(at: centre, scale: scale))
        }
        // Drawn last so it covers the bar's end and the dots gathered inside it.
        path.addPath(dot(at: anchor, scale: frame.anchorScale))

        guard anchorsRight else { return path }
        // Mirrored about the mark's own centre, whose span is fixed by the dot
        // spacing, so the far-left dot lands exactly on the far-right one.
        let centreX = anchor.x + spacing * 1.5
        return path.applying(
            CGAffineTransform(translationX: 2 * centreX, y: 0).scaledBy(x: -1, y: 1)
        )
    }

    private func dot(at centre: CGPoint, scale: Double) -> Path {
        let size = dotDiameter * CGFloat(scale)
        return Path(
            ellipseIn: CGRect(x: centre.x - size / 2, y: centre.y - size / 2, width: size, height: size)
        )
    }
}

#Preview("Loader") {
    VStack(alignment: .leading, spacing: 40) {
        BideMarkLoader(dotDiameter: 12)
        BideMarkLoader(dotDiameter: 6, color: BideColor.secondaryText)
        HStack(spacing: 10) {
            BideMarkLoader(dotDiameter: 5, color: BideColor.secondaryText)
            Text("Working out how long it takes")
                .font(BideFont.body)
                .foregroundStyle(BideColor.secondaryText)
        }
    }
    .padding(40)
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .bideBackground()
}
