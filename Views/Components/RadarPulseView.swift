import SwiftUI

public struct RadarPulseView: View {
    private let cycleDuration: TimeInterval = 2.2

    public init() {}

    public var body: some View {
        TimelineView(.animation) { context in
            let elapsed = context.date.timeIntervalSinceReferenceDate
            let phase1 = (elapsed / cycleDuration).truncatingRemainder(dividingBy: 1.0)
            let phase2 = ((elapsed + cycleDuration * 0.5) / cycleDuration).truncatingRemainder(dividingBy: 1.0)

            ZStack {
                Circle()
                    .stroke(Color(hex: "0D9488").opacity(0.45 * (1.0 - phase1)), lineWidth: 2)
                    .frame(width: 100, height: 100)
                    .scaleEffect(1.0 + 1.15 * phase1)

                Circle()
                    .stroke(Color(hex: "0D9488").opacity(0.45 * (1.0 - phase2)), lineWidth: 2)
                    .frame(width: 100, height: 100)
                    .scaleEffect(1.0 + 1.15 * phase2)

                Circle()
                    .fill(Color(hex: "CCFBF1"))
                    .frame(width: 100, height: 100)

                Image(systemName: "paperplane.fill")
                    .font(.system(size: 40))
                    .foregroundColor(Color(hex: "0D9488"))
            }
            .frame(width: 220, height: 220)
        }
    }
}

extension Color {
    init(hex: String) {
        let scanner = Scanner(string: hex)
        var rgbValue: UInt64 = 0
        scanner.scanHexInt64(&rgbValue)

        let r = Double((rgbValue & 0xFF0000) >> 16) / 255.0
        let g = Double((rgbValue & 0x00FF00) >> 8) / 255.0
        let b = Double(rgbValue & 0x0000FF) / 255.0
        self.init(red: r, green: g, blue: b)
    }
}
