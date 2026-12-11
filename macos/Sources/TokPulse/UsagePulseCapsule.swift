import SwiftUI

struct UsagePulseCapsule: View {
    let title: String
    let value: String
    let subtitle: String
    let secondary: String
    let tokenTotal: Int64

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var updatedAt = Date()

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.system(size: 11.5, weight: .semibold)).foregroundStyle(.white)
                Text(subtitle).font(.system(size: 10.5)).foregroundStyle(.white.opacity(0.84))
            }
            Spacer(minLength: 0)
            VStack(alignment: .trailing, spacing: 3) {
                Text(value).font(.system(size: 24, weight: .semibold, design: .rounded)).foregroundStyle(.white)
                Text(secondary).font(.system(size: 10)).foregroundStyle(.white.opacity(0.80))
            }
            .monospacedDigit()
        }
        .lineLimit(1)
        .minimumScaleFactor(0.80)
        .shadow(color: .black.opacity(0.7), radius: 2, y: 1)
        .padding(.horizontal, 13)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, minHeight: 66)
        .background { surface }
        .clipShape(.rect(cornerRadius: 15))
        .overlay {
            RoundedRectangle(cornerRadius: 15).strokeBorder(.white.opacity(0.24), lineWidth: 1)
                .allowsHitTesting(false)
        }
        .accessibilityElement(children: .combine)
        .onChange(of: tokenTotal) { updatedAt = .now }
    }

    private var surface: some View {
        ZStack {
            LinearGradient(colors: [Color(red: 0.15, green: 0.08, blue: 0.27), Color(red: 0.071, green: 0.058, blue: 0.10)],
                           startPoint: .leading, endPoint: .trailing)
            TimelineView(.animation(minimumInterval: 1.0 / 24, paused: reduceMotion)) { timeline in
                let time = (timeline.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 8))
                let phase = reduceMotion ? 0 : time * .pi / 2
                let burst = reduceMotion ? 0 : max(0, 1 - timeline.date.timeIntervalSince(updatedAt) / 1.8)
                PulseFlow(phase: phase, burst: burst)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

private struct PulseFlow: View {
    let phase: Double
    let burst: Double

    private struct Particle {
        var position: Double
        var spread: Double
        var brightness: Double
        var diameter: Double
    }

    private static let particles: [Particle] = {
        var seed: UInt64 = 71
        func next() -> Double {
            seed = 2_862_933_555_777_941_757 &* seed &+ 3_037_000_493
            return Double(seed >> 40) / 16_777_216
        }
        return (0..<540).map { _ in
            Particle(position: next(), spread: next() * 2 - 1, brightness: next(), diameter: 0.55 + next() * 1.15)
        }
    }()

    var body: some View {
        Canvas { context, size in
            let width = size.width * 0.79
            let center = size.height * 0.52
            let purple = Color(red: 0.60, green: 0.38, blue: 1)
            let lavender = Color(red: 0.84, green: 0.68, blue: 1)
            let pink = Color(red: 0.77, green: 0.43, blue: 0.97)
            let beam = 0.31 + 0.20 * sin(phase * 0.5)
            func ridge(_ t: Double) -> Double {
                center + (9 + 4 * burst) * sin(t * 8 - phase) + 4 * sin(t * 15 + phase)
            }

            for band in -1...1 {
                var path = Path()
                for step in 0...24 {
                    let t = Double(step) / 24
                    let y = ridge(t) + Double(band) * (6 + 2 * cos(phase + t * 4))
                    let point = CGPoint(x: t * width, y: y)
                    if step == 0 { path.move(to: point) } else { path.addLine(to: point) }
                }
                let gradient = Gradient(stops: [
                    .init(color: purple.opacity(0.13), location: 0),
                    .init(color: purple.opacity(0.46), location: max(0.08, beam - 0.15)),
                    .init(color: pink.opacity(0.48 + burst * 0.16), location: beam),
                    .init(color: purple.opacity(0.12), location: min(0.86, beam + 0.25)),
                    .init(color: .clear, location: 1)
                ])
                context.stroke(path, with: .linearGradient(gradient, startPoint: .zero, endPoint: CGPoint(x: width, y: 0)),
                               style: StrokeStyle(lineWidth: band == 0 ? 6 : 3.5, lineCap: .round, lineJoin: .round))
            }

            var dim = Path(), bright = Path(), highlights = Path()
            for particle in Self.particles {
                let t = particle.position
                let x = t * width + (2 + 4 * burst) * sin(phase + particle.spread * 3 + t * 8)
                let y = ridge(t) + particle.spread * size.height * (0.31 - 0.15 * t)
                let energy = (1 - t) * particle.brightness * (1 - abs(particle.spread) * 0.29)
                    + 0.28 * max(0, 1 - abs(t - beam) * 5)
                let dot = CGRect(x: x, y: y, width: particle.diameter, height: particle.diameter)
                if energy > 0.72 { highlights.addEllipse(in: dot) }
                else if energy > 0.46 { bright.addEllipse(in: dot) }
                else if energy > 0.14 { dim.addEllipse(in: dot) }
            }
            context.fill(dim, with: .color(purple.opacity(0.38)))
            context.fill(bright, with: .color(lavender.opacity(0.65)))
            context.fill(highlights, with: .color(lavender.opacity(0.92)))
        }
    }
}
