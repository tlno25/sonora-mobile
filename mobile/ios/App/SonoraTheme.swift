import SwiftUI
import UIKit

/// Neutral palette from crates/ui/src/theme.rs. iOS keeps its native typography
/// and control materials while sharing Sonora's colors and original Lucide glyphs.
enum SonoraPresets { static let all = themePresets() }

struct SonoraPalette {
    let dark: Bool
    var adaptive: AdaptiveColors? = nil
    private func color(_ hex: UInt32) -> Color {
        Color(red: Double((hex >> 16) & 255) / 255, green: Double((hex >> 8) & 255) / 255,
              blue: Double(hex & 255) / 255)
    }
    var background: Color { color(adaptive?.background ?? (dark ? 0x0b0b0b : 0xfafafa)) }
    var sidebar: Color { color(adaptive?.sidebar ?? (dark ? 0x070707 : 0xededed)) }
    var surface: Color { color(adaptive?.surface ?? (dark ? 0x171717 : 0xf5f5f5)) }
    var foreground: Color { color(adaptive?.foreground ?? (dark ? 0xfafafa : 0x171717)) }
    var muted: Color { color(adaptive?.muted ?? (dark ? 0x919191 : 0x5e5e5e)) }
    var border: Color { color(adaptive?.border ?? (dark ? 0x262626 : 0xd4d4d4)) }
    var selected: Color { color(adaptive?.selected ?? (dark ? 0x262626 : 0xe5e5e5)) }
    var accent: Color { color(adaptive?.accent ?? (dark ? 0xfafafa : 0x171717)) }
}

private struct ArtworkColorsKey: EnvironmentKey { static let defaultValue: AdaptiveColors? = nil }
extension EnvironmentValues {
    var sonoraArtworkColors: AdaptiveColors? {
        get { self[ArtworkColorsKey.self] }
        set { self[ArtworkColorsKey.self] = newValue }
    }
}

enum ArtworkThemeDecoder {
    static func decode(_ image: UIImage?) -> ArtworkTheme? {
        guard let cg = image?.cgImage, let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        var rgba = [UInt8](repeating: 0, count: 64 * 64 * 4)
        let drawn = rgba.withUnsafeMutableBytes { buffer -> Bool in
            guard let ctx = CGContext(data: buffer.baseAddress, width: 64, height: 64, bitsPerComponent: 8,
                bytesPerRow: 256, space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else { return false }
            ctx.interpolationQuality = .medium
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: 64, height: 64))
            return true
        }
        guard drawn else { return nil }
        for i in stride(from: 0, to: rgba.count, by: 4) {
            let alpha = Int(rgba[i+3])
            if alpha > 0 && alpha < 255 {
                for channel in 0..<3 { rgba[i+channel] = UInt8(min(255, Int(rgba[i+channel])*255/alpha)) }
            }
        }
        return artworkTheme(rgba: Data(rgba))
    }
}

private struct SonoraIconPackKey: EnvironmentKey { static let defaultValue = "lucide" }
extension EnvironmentValues {
    var sonoraIconPack: String {
        get { self[SonoraIconPackKey.self] }
        set { self[SonoraIconPackKey.self] = newValue }
    }
}

struct SonoraIcon: View {
    @Environment(\.sonoraIconPack) private var iconPack
    let name: String
    var size: CGFloat = 20
    var body: some View {
        let prefix = ["iconoir", "remix", "solar"].contains(iconPack) && name != "brand" ? iconPack + "_" : ""
        Image("sonora_" + prefix + name.replacingOccurrences(of: "-", with: "_"))
            .renderingMode(.template).resizable().scaledToFit().frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

struct SonoraGlass: ViewModifier {
    var radius: CGFloat = 20
    var interactive = false
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.sonoraArtworkColors) private var colors

    @ViewBuilder func body(content: Content) -> some View {
        if reduceTransparency {
            content.background(SonoraPalette(dark: colorScheme == .dark, adaptive: colors).surface, in: RoundedRectangle(cornerRadius: radius))
        } else {
            if #available(iOS 26.0, *) {
                content.glassEffect(interactive ? .regular.interactive() : .regular,
                                    in: RoundedRectangle(cornerRadius: radius))
            } else {
                content.background(.regularMaterial, in: RoundedRectangle(cornerRadius: radius))
            }
        }
    }
}

extension View {
    func sonoraGlass(radius: CGFloat = 20, interactive: Bool = false) -> some View {
        modifier(SonoraGlass(radius: radius, interactive: interactive))
    }
}

struct SonoraNavButton: View {
    var title: String
    var icon: String
    var selected: Bool
    var compact = false
    var localize = true
    var action: () -> Void
    @Environment(\.colorScheme) private var scheme
    @Environment(\.sonoraArtworkColors) private var colors

    var body: some View {
        let palette = SonoraPalette(dark: scheme == .dark, adaptive: colors)
        Button(action: action) {
            Group {
                if compact {
                    VStack(spacing: 4) {
                        SonoraIcon(name: icon)
                        Text(localize ? NSLocalizedString(title, comment: "Navigation") : title).font(.caption2).lineLimit(1)
                    }.frame(maxWidth: .infinity)
                } else {
                    HStack(spacing: 12) {
                        SonoraIcon(name: icon)
                        Text(localize ? NSLocalizedString(title, comment: "Navigation") : title).font(.subheadline).lineLimit(1)
                        Spacer(minLength: 0)
                    }
                }
            }
            .padding(.horizontal, compact ? 6 : 12)
            .frame(minHeight: 44)
            .foregroundStyle(selected ? palette.foreground : palette.muted)
            .background(selected ? palette.selected : .clear, in: RoundedRectangle(cornerRadius: compact ? 14 : 6))
            .contentShape(Rectangle())
        }.buttonStyle(.plain)
            .accessibilityLabel(localize ? NSLocalizedString(title, comment: "Navigation") : title)
            .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

struct SonoraCompactNav: View {
    var selection: String
    var action: (String) -> Void

    private var controls: some View {
        HStack(spacing: 4) {
            SonoraNavButton(title: "Home", icon: "house", selected: selection == "Home", compact: true) { action("Home") }
            SonoraNavButton(title: "Search", icon: "search", selected: selection == "Search", compact: true) { action("Search") }
            SonoraNavButton(title: "Library", icon: "library-big", selected: !["Home","Search","Services"].contains(selection), compact: true) { action("Library") }
                .accessibilityIdentifier("open-library")
            SonoraNavButton(title: "Services", icon: "radio", selected: selection == "Services", compact: true) { action("Services") }
        }.padding(6).sonoraGlass(radius: 24)
    }

    var body: some View {
        if #available(iOS 26.0, *) {
            GlassEffectContainer(spacing: 8) { controls }
        } else { controls }
    }
}
