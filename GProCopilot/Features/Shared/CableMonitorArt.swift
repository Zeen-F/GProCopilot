import SwiftUI

/// A small, scalable display illustration for the device summary.
struct CableMonitorArt: View {
    var width: CGFloat = 144

    var body: some View {
        let k = width / 160
        ZStack(alignment: .top) {
            Ellipse().fill(.black.opacity(0.16))
                .frame(width: 89 * k, height: 4 * k).blur(radius: 3 * k)
                .offset(y: 111 * k)
            RoundedRectangle(cornerRadius: 2 * k)
                .fill(LinearGradient(colors: [.black, Color(white: 0.39), Color(white: 0.22)],
                                     startPoint: .top, endPoint: .bottom))
                .frame(width: 19 * k, height: 21 * k)
                .offset(y: 91 * k)
            Capsule().fill(LinearGradient(colors: [Color(white: 0.46), Color(white: 0.13)],
                                          startPoint: .top, endPoint: .bottom))
                .frame(width: 70 * k, height: 4 * k)
                .offset(y: 109 * k)
            RoundedRectangle(cornerRadius: 5 * k, style: .continuous)
                .fill(LinearGradient(colors: [Color(white: 0.21), Color(white: 0.055)],
                                     startPoint: .topLeading, endPoint: .bottomTrailing))
                .frame(width: width, height: 96 * k)
                .overlay(alignment: .top) {
                    wallpaper
                        .frame(width: 154 * k, height: 87 * k)
                        .clipShape(RoundedRectangle(cornerRadius: 2.6 * k))
                        .padding(.top, 3 * k)
                }
                .overlay(alignment: .bottomTrailing) {
                    Capsule().fill(Color(white: 0.86)).frame(width: 3 * k, height: k)
                        .padding(.bottom, 2.3 * k).padding(.trailing, 9 * k)
                }
                .shadow(color: .black.opacity(0.16), radius: 5 * k, y: 4 * k)
        }
        .frame(width: width, height: 114 * k, alignment: .top)
        .accessibilityHidden(true)
    }

    private var wallpaper: some View {
        ZStack {
            LinearGradient(colors: [Color(red: 0.09, green: 0.26, blue: 0.69),
                                    Color(red: 0.27, green: 0.65, blue: 0.98),
                                    Color(red: 0.67, green: 0.93, blue: 1)],
                           startPoint: .topLeading, endPoint: .trailing)
            MonitorWave(layer: 0).fill(LinearGradient(
                colors: [.cyan, Color(red: 0.08, green: 0.27, blue: 0.81)],
                startPoint: .leading, endPoint: .trailing))
            MonitorWave(layer: 1).fill(LinearGradient(
                colors: [Color(red: 0.74, green: 0.97, blue: 1), .cyan, .blue],
                startPoint: .topTrailing, endPoint: .bottomLeading))
            MonitorWave(layer: 2).fill(LinearGradient(
                colors: [Color(red: 0.018, green: 0.12, blue: 0.46), Color(red: 0.11, green: 0.42, blue: 0.96)],
                startPoint: .leading, endPoint: .trailing))
        }
    }
}

private struct MonitorWave: Shape {
    var layer: Int
    func path(in rect: CGRect) -> Path {
        func point(_ x: Double, _ y: Double) -> CGPoint { CGPoint(x: x * rect.width, y: y * rect.height) }
        var path = Path()
        switch layer {
        case 0:
            path.move(to: point(0, 0.14))
            path.addCurve(to: point(1, 0.75), control1: point(0.3, 0.12), control2: point(0.37, 1.1))
        case 1:
            path.move(to: point(0, 0.94))
            path.addCurve(to: point(1, 0.07), control1: point(0.46, 1.04), control2: point(0.65, 0.04))
        default:
            path.move(to: point(0, 0.50))
            path.addCurve(to: point(1, 0.62), control1: point(0.38, 1.42), control2: point(0.65, 0.38))
        }
        path.addLine(to: point(1, 1))
        path.addLine(to: point(0, 1))
        path.closeSubpath()
        return path
    }
}
