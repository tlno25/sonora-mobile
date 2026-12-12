import SwiftUI

/// Neutral palette from crates/ui/src/theme.rs. iOS keeps its native typography
/// and control materials while sharing Sonora's colors and original Lucide glyphs.
struct SonoraPalette {
    let dark: Bool
    private func color(_ hex: UInt32) -> Color {
        Color(red: Double((hex >> 16) & 255) / 255, green: Double((hex >> 8) & 255) / 255,
              blue: Double(hex & 255) / 255)
    }
    var background: Color { color(dark ? 0x0b0b0b : 0xfafafa) }
    var sidebar: Color { color(dark ? 0x070707 : 0xededed) }
    var surface: Color { color(dark ? 0x171717 : 0xf5f5f5) }
    var foreground: Color { color(dark ? 0xfafafa : 0x171717) }
    var muted: Color { color(dark ? 0x919191 : 0x5e5e5e) }
    var border: Color { color(dark ? 0x262626 : 0xd4d4d4) }
    var selected: Color { color(dark ? 0x262626 : 0xe5e5e5) }
}

struct SonoraIcon: View {
    let name: String
    var size: CGFloat = 20
    var body: some View {
        Image("sonora_" + name.replacingOccurrences(of: "-", with: "_"))
            .renderingMode(.template).resizable().scaledToFit().frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

struct SonoraGlass: ViewModifier {
    var radius: CGFloat = 20
    var interactive = false
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorScheme) private var colorScheme

    @ViewBuilder func body(content: Content) -> some View {
        if reduceTransparency {
            content.background(SonoraPalette(dark: colorScheme == .dark).surface, in: RoundedRectangle(cornerRadius: radius))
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
    var action: () -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let palette = SonoraPalette(dark: scheme == .dark)
        Button(action: action) {
            Group {
                if compact {
                    VStack(spacing: 4) {
                        SonoraIcon(name: icon)
                        Text(title).font(.caption2).lineLimit(1)
                    }.frame(maxWidth: .infinity)
                } else {
                    HStack(spacing: 12) {
                        SonoraIcon(name: icon)
                        Text(title).font(.subheadline).lineLimit(1)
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
            .accessibilityLabel(title)
            .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

struct SonoraCompactNav: View {
    var selection: String
    var action: (String) -> Void

    private var controls: some View {
        HStack(spacing: 4) {
            SonoraNavButton(title: "Home", icon: "house", selected: selection == "Home" || selection == "Recents", compact: true) { action("Home") }
            SonoraNavButton(title: "Search", icon: "search", selected: selection == "Search", compact: true) { action("Search") }
            SonoraNavButton(title: "Library", icon: "library-big", selected: !["Home","Search","Services","Recents"].contains(selection), compact: true) { action("Songs") }
            SonoraNavButton(title: "Services", icon: "radio", selected: selection == "Services", compact: true) { action("Services") }
        }.padding(6).sonoraGlass(radius: 24)
    }

    var body: some View {
        if #available(iOS 26.0, *) {
            GlassEffectContainer(spacing: 8) { controls }
        } else { controls }
    }
}
