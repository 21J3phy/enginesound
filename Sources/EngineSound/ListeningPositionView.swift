import EngineKit
import SwiftUI

/// The car from above, with its Sound sources marked and the Listening position as a dot that can be dragged.
struct ListeningPositionView: View {
    @ObservedObject var model: AppModel
    let info: EngineInfo

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            GeometryReader { geo in
                Canvas { context, size in
                    draw(&context, size)
                }
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0)
                    .onChanged { drag in
                        let scale = Self.scale(for: geo.size, info: info, reach: model.listenerReach)
                        guard scale > 0 else { return }
                        // Forward is up the screen and the car's left is the screen's left.
                        model.moveListener(x: Double(geo.size.height / 2 - drag.location.y) / scale,
                                           y: Double(geo.size.width / 2 - drag.location.x) / scale)
                    }
                    .onEnded { _ in model.settleListenerView() })
            }
            .clipped()
            .frame(minHeight: 150)
            .background(Theme.inset, in: RoundedRectangle(cornerRadius: 4))
            .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Theme.line, lineWidth: 1))

            HStack(spacing: 10) {
                key(Theme.exhaust, "Exhaust")
                key(Theme.intake, "Intake")
                key(Theme.mechanical, "Mechanical")
                Spacer(minLength: 0)
            }
            Text(summary)
                .font(Theme.digits(11))
                .foregroundStyle(Theme.dim)
            HStack(spacing: 8) {
                Text("Height").font(Theme.body(11)).foregroundStyle(Theme.dim)
                TrackSlider(value: Binding(get: { model.listener.z }, set: { model.setListenerHeight($0) }),
                            range: ListenerPosition.heights)
                    .frame(height: 18)
                Text(model.units == .metric ? String(format: "%.2f m", model.listener.z)
                                             : String(format: "%.1f ft", model.units.distance(metres: model.listener.z)))
                    .font(Theme.digits(11))
                    .foregroundStyle(Theme.text)
                    .frame(width: 44, alignment: .trailing)
            }
        }
    }

    private func key(_ colour: Color, _ name: String) -> some View {
        HStack(spacing: 4) {
            Circle().fill(colour).frame(width: 6, height: 6)
            Text(name).font(Theme.body(10.5)).foregroundStyle(Theme.dim)
        }
    }

    private var summary: String {
        let p = model.listener
        let hx = info.carLength / 2
        func length(_ metres: Double) -> String { distance(metres, "%.1f") }
        let along = p.x < -hx ? "\(length(-hx - p.x)) behind"
            : p.x > hx ? "\(length(p.x - hx)) ahead" : "alongside"
        let across = abs(p.y) < 0.05 ? "on the centre line" : "\(length(abs(p.y))) \(p.y > 0 ? "left" : "right")"
        return "\(along) · \(across) · \(length(p.distance(carLength: info.carLength, carWidth: info.carWidth))) from the car"
    }

    /// A length in the chosen units, with its unit.
    private func distance(_ metres: Double, _ format: String) -> String {
        String(format: format, model.units.distance(metres: metres)) + " " + model.units.distanceUnit
    }

    /// Points per metre that fit the car and `reach` metres around it in the view.
    private static func scale(for size: CGSize, info: EngineInfo, reach: Double) -> Double {
        let tall = info.carLength + 2 * reach, wide = info.carWidth + 2 * reach
        guard tall > 0, wide > 0 else { return 0 }
        return min(Double(size.height) / tall, Double(size.width) / wide)
    }

    private func draw(_ context: inout GraphicsContext, _ size: CGSize) {
        let reach = model.listenerReach
        let scale = Self.scale(for: size, info: info, reach: reach)
        guard scale > 0 else { return }
        let centre = CGPoint(x: size.width / 2, y: size.height / 2)
        func point(_ x: Double, _ y: Double) -> CGPoint {
            CGPoint(x: centre.x - CGFloat(y * scale), y: centre.y - CGFloat(x * scale))
        }
        /// The line of points `d` metres from the car's outline.
        func ring(_ d: Double) -> Path {
            let w = CGFloat((info.carWidth + 2 * d) * scale), h = CGFloat((info.carLength + 2 * d) * scale)
            let rect = CGRect(x: centre.x - w / 2, y: centre.y - h / 2, width: w, height: h)
            return Path(roundedRect: rect, cornerRadius: CGFloat(d * scale), style: .circular)
        }

        // Lines of equal distance from the car; the nearest and farthest the listener may go are dashed.
        context.stroke(ring(ListenerPosition.nearest), with: .color(Theme.line), style: StrokeStyle(lineWidth: 1, dash: [2, 2]))
        for d in [2.0, 5.0, ListenerPosition.farthest] where d <= reach {
            let limit = d == ListenerPosition.farthest
            context.stroke(ring(d), with: .color(Theme.line), style: StrokeStyle(lineWidth: 1, dash: limit ? [3, 3] : []))
            context.draw(Text(distance(d, "%.0f")).font(Theme.label(8)).foregroundColor(Theme.faint),
                         at: CGPoint(x: centre.x, y: centre.y + CGFloat((info.carLength / 2 + d) * scale) - 6), anchor: .center)
        }

        // The car, nose up, with the glass area to show which way it faces.
        let w = CGFloat(info.carWidth * scale), h = CGFloat(info.carLength * scale)
        let corner = CGFloat(min(info.carWidth, info.carLength) * 0.22 * scale)
        let outline = Path(roundedRect: CGRect(x: centre.x - w / 2, y: centre.y - h / 2, width: w, height: h), cornerRadius: corner)
        context.fill(outline, with: .color(Theme.panel))
        context.stroke(outline, with: .color(Theme.dim), lineWidth: 1.2)
        let cabin = CGRect(x: centre.x - w * 0.36, y: centre.y - h * 0.12, width: w * 0.72, height: h * 0.42)
        context.stroke(Path(roundedRect: cabin, cornerRadius: corner * 0.6), with: .color(Theme.faint), lineWidth: 1)
        var nose = Path()
        nose.move(to: CGPoint(x: centre.x - w * 0.18, y: centre.y - h / 2 - 5))
        nose.addLine(to: CGPoint(x: centre.x, y: centre.y - h / 2 - 10))
        nose.addLine(to: CGPoint(x: centre.x + w * 0.18, y: centre.y - h / 2 - 5))
        context.stroke(nose, with: .color(Theme.faint), lineWidth: 1)

        func marker(_ position: [Double], _ colour: Color, square: Bool = false) {
            guard position.count >= 2 else { return }
            let p = point(position[0], position[1])
            let rect = CGRect(x: p.x - 3, y: p.y - 3, width: 6, height: 6)
            context.fill(square ? Path(rect) : Path(ellipseIn: rect), with: .color(colour))
            context.stroke(square ? Path(rect) : Path(ellipseIn: rect), with: .color(Theme.background), lineWidth: 1)
        }
        marker(info.enginePosition, Theme.mechanical, square: true)
        info.intakeOutlets.forEach { marker($0, Theme.intake) }
        info.exhaustOutlets.forEach { marker($0, Theme.exhaust) }

        // The listener, with a line to the middle of the car.
        let listener = point(model.listener.x, model.listener.y)
        var sight = Path()
        sight.move(to: listener)
        sight.addLine(to: centre)
        context.stroke(sight, with: .color(Theme.accent.opacity(0.35)), style: StrokeStyle(lineWidth: 1, dash: [2, 3]))
        context.stroke(Path(ellipseIn: CGRect(x: listener.x - 9, y: listener.y - 9, width: 18, height: 18)), with: .color(Theme.accent.opacity(0.5)), lineWidth: 1)
        context.fill(Path(ellipseIn: CGRect(x: listener.x - 5, y: listener.y - 5, width: 10, height: 10)), with: .color(Theme.accent))
    }
}
