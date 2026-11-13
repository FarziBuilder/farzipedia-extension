import SwiftUI

// Colors from the extension's result.css / popup.css.
enum Theme {
    static let parchment = Color(red: 0xf4 / 255, green: 0xe8 / 255, blue: 0xc8 / 255)
    static let parchmentLight = Color(red: 0xfa / 255, green: 0xf3 / 255, blue: 0xe0 / 255)
    static let parchmentDark = Color(red: 0xeb / 255, green: 0xd9 / 255, blue: 0xa8 / 255)
    static let ink = Color(red: 0x2a / 255, green: 0x1f / 255, blue: 0x12 / 255)
    static let inkSoft = Color(red: 0x5a / 255, green: 0x45 / 255, blue: 0x30 / 255)
    static let sepia = Color(red: 0x8b / 255, green: 0x5a / 255, blue: 0x2b / 255)
    static let vermillion = Color(red: 0xa8 / 255, green: 0x3c / 255, blue: 0x1f / 255)
    static let gold = Color(red: 0xc9 / 255, green: 0xa4 / 255, blue: 0x49 / 255)

    static func serif(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight, design: .serif)
    }
}

/// "❦ FarziPedia" with the red initials, as in the extension header.
struct Wordmark: View {
    var size: CGFloat = 30

    var body: some View {
        HStack(spacing: 8) {
            Text("❦").foregroundStyle(Theme.vermillion)
            (Text("F").foregroundColor(Theme.vermillion) + Text("arzi") +
             Text("P").foregroundColor(Theme.vermillion) + Text("edia"))
                .foregroundColor(Theme.ink)
        }
        .font(Theme.serif(size, .bold))
    }
}

/// A hairline that fades out at both ends, with a fleuron in the middle (the website's ornament rule).
struct OrnamentRule: View {
    var glyph = "❧"

    var body: some View {
        HStack(spacing: 12) {
            LinearGradient(colors: [Theme.sepia.opacity(0), Theme.sepia.opacity(0.55)], startPoint: .leading, endPoint: .trailing)
                .frame(height: 1)
            Text(glyph)
                .font(Theme.serif(18))
                .foregroundStyle(Theme.vermillion)
            LinearGradient(colors: [Theme.sepia.opacity(0.55), Theme.sepia.opacity(0)], startPoint: .leading, endPoint: .trailing)
                .frame(height: 1)
        }
        .frame(maxWidth: 240)
    }
}

struct ParchmentBackground: View {
    var body: some View {
        ZStack {
            Theme.parchment
            RadialGradient(colors: [Theme.gold.opacity(0.14), .clear], center: .topLeading, startRadius: 0, endRadius: 500)
            RadialGradient(colors: [Theme.vermillion.opacity(0.08), .clear], center: .bottomTrailing, startRadius: 0, endRadius: 500)
        }
        .ignoresSafeArea()
    }
}

struct WaxButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Theme.serif(18, .semibold))
            .foregroundStyle(Theme.parchmentLight)
            .padding(.vertical, 14)
            .frame(maxWidth: .infinity)
            .background(Theme.vermillion.opacity(configuration.isPressed ? 0.8 : 1), in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(Theme.ink.opacity(0.25)))
    }
}
