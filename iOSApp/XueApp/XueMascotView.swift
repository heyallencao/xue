import SwiftUI

struct XueMascotView: View {
    enum Pose {
        case idle, running, wave
    }

    let pose: Pose

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: reduceMotion || scenePhase != .active || pose == .idle)) { timeline in
            let phase = reduceMotion ? 0 : sin(timeline.date.timeIntervalSinceReferenceDate * 10)
            GeometryReader { geometry in
                let unit = min(geometry.size.width, geometry.size.height)
                ZStack {
                    RoundedRectangle(cornerRadius: unit * 0.06)
                        .fill(Color(red: 0.78, green: 0.50, blue: 0.29))
                        .frame(width: unit * 0.17, height: unit * 0.27)
                        .offset(y: unit * 0.31)
                    RoundedRectangle(cornerRadius: unit * 0.20)
                        .fill(LinearGradient(colors: [.white, Color(red: 0.68, green: 0.84, blue: 1)],
                                             startPoint: .topLeading, endPoint: .bottomTrailing))
                        .overlay {
                            RoundedRectangle(cornerRadius: unit * 0.20)
                                .strokeBorder(Color.blue.opacity(0.27), lineWidth: 1)
                        }
                        .frame(width: unit * 0.64, height: unit * 0.68)
                        .offset(y: -unit * 0.09)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .offset(y: pose == .running ? phase * unit * 0.06 : 0)
                .rotationEffect(.degrees(pose == .wave ? phase * 12 : 0))
            }
        }
        .accessibilityHidden(true)
    }
}
