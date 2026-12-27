import SwiftUI

// MARK: - Bottom system graph (Activity Monitor parity)
//
// Collapsible strip docked at the bottom of the Processes page: one Canvas
// drawing system CPU % (accent) and Memory used % (secondary) over the last
// 60 s from Engine.history (PerfHistory ring buffers, 60 samples ≈ 1 s each).
// Empty series draw nothing rather than invented data. Right side carries the
// live legend ('CPU  x%' / 'Mem  y%'); the chevron collapses to a 28pt bar.

struct BottomSystemGraph: View {
    @Environment(Engine.self) private var engine
    @State private var collapsed = false

    /// Graph area height; the full open strip is 28 (bar) + 1 (hairline) + this.
    private let graphHeight: CGFloat = 96

    var body: some View {
        VStack(spacing: 0) {
            bar
            if !collapsed {
                hairline
                graph.frame(height: graphHeight)
            }
        }
        .background(Win11Tokens.surface)
        .overlay(alignment: .top) { hairline }
    }

    // MARK: Bar (chevron + legend), 28pt in both states

    private var bar: some View {
        HStack(spacing: 8) {
            Button(action: { collapsed.toggle() }) {
                Image(systemName: collapsed ? "chevron.up" : "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(Win11Tokens.secondary)
                    .frame(width: 20, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(collapsed ? "Expand system graph" : "Collapse system graph")

            Spacer()

            HStack(spacing: 14) {
                legend(color: accentLine, label: "CPU", value: WinFormat.percent0(liveCPU))
                legend(color: secondaryLine, label: "Mem", value: WinFormat.percent0(liveMem))
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 28)
    }

    private func legend(color: Color, label: String, value: String) -> some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(label)
                .font(.system(size: 11))
                .foregroundStyle(Win11Tokens.secondary)
            Text(value)
                .font(.system(size: 11, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(Color.primary)
        }
    }

    // MARK: Graph (single Canvas, two polylines with area fills)

    private var graph: some View {
        Canvas { context, size in
            draw(engine.history.cpu.elements, line: accentLine, in: context, size: size)
            draw(engine.history.memoryPercent.elements, line: secondaryLine, in: context, size: size)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .accessibilityLabel("System CPU and memory usage over the last 60 seconds")
    }

    private var hairline: some View {
        Rectangle().fill(Win11Tokens.hairline).frame(height: 1)
    }

    /// Fixed 0…100 % scale (Activity Monitor behavior); values clamp into range.
    /// Samples are right-aligned so the newest tick sits at the right edge;
    /// an empty series simply draws nothing (honest, never fabricated).
    private func draw(_ samples: [Double], line: Color,
                      in context: GraphicsContext, size: CGSize) {
        guard size.width > 1, size.height > 1, !samples.isEmpty else { return }
        let capacity = max(1, engine.history.cpu.capacity)
        let clamped = samples.map { min(100.0, max(0.0, $0)) }
        let slot = size.width / CGFloat(capacity)
        let x0 = size.width - CGFloat(clamped.count) * slot

        func point(_ i: Int) -> CGPoint {
            CGPoint(x: x0 + (CGFloat(i) + 0.5) * slot,
                    y: size.height - CGFloat(clamped[i]) / 100.0 * size.height)
        }

        var path = Path()
        if clamped.count == 1 {
            let y = point(0).y
            path.move(to: CGPoint(x: 0, y: y))
            path.addLine(to: CGPoint(x: size.width, y: y))
        } else {
            path.move(to: point(0))
            for i in 1..<clamped.count { path.addLine(to: point(i)) }
        }

        // Area fill to the baseline first, stroke on top (AM-style).
        var area = path
        area.addLine(to: CGPoint(x: size.width, y: size.height))
        area.addLine(to: CGPoint(x: 0, y: size.height))
        area.closeSubpath()
        context.fill(area, with: .color(line.opacity(0.12)))
        context.stroke(path, with: .color(line), lineWidth: 1.5)
    }

    // MARK: Live legend values (latest sample, else current snapshot; nil → dash)

    private var liveCPU: Double? { engine.history.cpu.latest ?? engine.cpuTotalPercent }
    private var liveMem: Double? {
        engine.history.memoryPercent.latest ?? engine.memory.map(WinMemory.percentOfUsed)
    }

    // MARK: Colors (dark/light aware through existing tokens)

    private var accentLine: Color { Fluent.accent }
    private var secondaryLine: Color { Win11Tokens.secondary }
}