import AppKit
import SwiftUI

/// The Hairline design system: warm paper, near-black ink, 1px rules instead of boxes, no shadows, no accent hue,
/// uppercase labels, Inter Tight set large. Colors follow the system's light or dark appearance.
/// Hairline itself is square; Whisper softens its controls slightly (by request), and the pill stays round.
enum Hairline {
    // MARK: Colors (tokens.json)

    static let paperNS = dynamic(0xEFEEEC, 0x141414)
    static let paperRaisedNS = dynamic(0xF7F6F4, 0x1C1C1C)
    static let inkNS = dynamic(0x262626, 0xEDECEA)
    static let inkMutedNS = dynamic(0x5E5E5C, 0xA3A29F)
    static let ruleNS = dynamic(0x4A4A48, 0x8A8986)
    static let graphiteNS = dynamic(0x6F6E6B, 0x8A8986)
    static let stoneNS = dynamic(0xBDBBB7, 0x3A3937)

    /// Page ground.
    static let paper = Color(nsColor: paperNS)
    /// Rare raised panels: menus, forms.
    static let paperRaised = Color(nsColor: paperRaisedNS)
    /// Primary text, buttons, the pill.
    static let ink = Color(nsColor: inkNS)
    /// Secondary text and captions on paper.
    static let inkMuted = Color(nsColor: inkMutedNS)
    /// 1px hairlines: section rules, input underlines.
    static let rule = Color(nsColor: ruleNS)
    /// Mid-tone blocks and pressed fills. Not for text.
    static let graphite = Color(nsColor: graphiteNS)
    /// Light-tone blocks, row dividers, hover fills. Not for text.
    static let stone = Color(nsColor: stoneNS)

    // MARK: Spacing (tokens.json)

    static let space1: CGFloat = 8
    static let space2: CGFloat = 16
    static let space3: CGFloat = 32
    static let space4: CGFloat = 48
    static let space5: CGFloat = 96

    // MARK: Shape

    /// Buttons, switches, selected blocks, text boxes.
    static let controlRadius: CGFloat = 6

    // MARK: Type

    static let hasInterTight = NSFontManager.shared.availableFontFamilies.contains("Inter Tight")
    private static var family: String { hasInterTight ? "Inter Tight" : "Helvetica Neue" }

    static func font(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        Font.custom(family, size: size).weight(weight)
    }

    static func nsFont(_ size: CGFloat, _ weight: NSFont.Weight = .regular) -> NSFont {
        let descriptor = NSFontDescriptor(fontAttributes: [
            .family: family,
            .traits: [NSFontDescriptor.TraitKey.weight: weight],
        ])
        return NSFont(descriptor: descriptor, size: size) ?? .systemFont(ofSize: size, weight: weight)
    }

    private static func dynamic(_ light: UInt32, _ dark: UInt32) -> NSColor {
        NSColor(name: nil) { appearance in
            let hex = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                           blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
        }
    }
}

// MARK: - Type styles

extension View {
    /// `display`: 900 weight, -0.05em, uppercase. Page titles and big numbers; the type is the image.
    func hairlineDisplay(_ size: CGFloat) -> some View {
        font(Hairline.font(size, .black)).tracking(-size * 0.05).textCase(.uppercase)
    }

    /// Big numbers: the display weight with looser tracking, so commas and digits don't collide.
    func hairlineNumber(_ size: CGFloat) -> some View {
        font(Hairline.font(size, .black)).tracking(-size * 0.02).monospacedDigit()
    }

    /// `headline`: 28/1.0 heavy, -0.03em, uppercase.
    func hairlineHeadline() -> some View {
        font(Hairline.font(28, .heavy)).tracking(-0.84).textCase(.uppercase)
    }

    /// `title`: 20/1.15 bold, -0.02em.
    func hairlineTitle() -> some View {
        font(Hairline.font(20, .bold)).tracking(-0.4)
    }

    /// `body`: 16/24 regular.
    func hairlineBody(_ weight: Font.Weight = .regular) -> some View {
        font(Hairline.font(16, weight)).lineSpacing(5)
    }

    /// `nav`: 11/16, medium, +0.02em, uppercase. Labels, buttons, menus.
    func hairlineNav(_ weight: Font.Weight = .medium) -> some View {
        font(Hairline.font(11, weight)).tracking(0.22).textCase(.uppercase)
    }

    /// `caption`: 12/16 regular.
    func hairlineCaption() -> some View {
        font(Hairline.font(12)).lineSpacing(2)
    }
}

// MARK: - Rules

/// A 1px line. `rule` for section rules, `stone` for dividers between rows.
struct HairlineRule: View {
    var color: Color = Hairline.rule
    var vertical = false

    var body: some View {
        Rectangle().fill(color).frame(width: vertical ? 1 : nil, height: vertical ? nil : 1)
    }
}

/// A section: an uppercase label (and optional index and trailing detail) over a full-width rule.
struct HairlineSection<Trailing: View, Content: View>: View {
    var index: Int?
    let title: String
    @ViewBuilder var trailing: Trailing
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                if let index {
                    Text(String(format: "%02d", index))
                        .font(Hairline.font(11, .medium).monospacedDigit())
                        .foregroundStyle(Hairline.inkMuted)
                }
                Text(title).hairlineNav(.semibold)
                Spacer(minLength: 12)
                trailing
            }
            .padding(.bottom, Hairline.space1)
            HairlineRule()
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

extension HairlineSection where Trailing == EmptyView {
    init(index: Int? = nil, title: String, @ViewBuilder content: () -> Content) {
        self.init(index: index, title: title, trailing: { EmptyView() }, content: content)
    }
}

extension HairlineSection where Trailing == SectionDetail {
    init(index: Int? = nil, title: String, detail: String, @ViewBuilder content: () -> Content) {
        self.init(index: index, title: title, trailing: { SectionDetail(text: detail) }, content: content)
    }
}

/// Muted uppercase text on the right of a section label: a count, a status.
struct SectionDetail: View {
    let text: String

    var body: some View {
        Text(text).hairlineNav().foregroundStyle(Hairline.inkMuted)
    }
}

// MARK: - Buttons

/// `primary`: ink fill, paper text. `secondary`: text with a rule underline. `quiet`: muted text, ink on hover.
struct HairlineButtonStyle: ButtonStyle {
    enum Kind { case primary, secondary, quiet }
    var kind: Kind = .primary

    func makeBody(configuration: Configuration) -> some View {
        HairlineButtonBody(configuration: configuration, kind: kind)
    }
}

private struct HairlineButtonBody: View {
    let configuration: ButtonStyle.Configuration
    let kind: HairlineButtonStyle.Kind
    @Environment(\.isEnabled) private var isEnabled
    @State private var hovering = false

    var body: some View {
        switch kind {
        case .primary:
            configuration.label
                .hairlineNav(.semibold)
                .lineLimit(1)
                .foregroundStyle(isEnabled ? Hairline.paper : Hairline.inkMuted)
                .padding(.horizontal, Hairline.space2)
                .frame(minHeight: 32)
                .background(RoundedRectangle(cornerRadius: Hairline.controlRadius, style: .continuous).fill(fill))
                .contentShape(Rectangle())
                .onHover { hovering = $0 }
                .animation(.easeOut(duration: 0.12), value: hovering)
        case .secondary:
            configuration.label
                .hairlineNav(.semibold)
                .lineLimit(1)
                .foregroundStyle(isEnabled ? Hairline.ink : Hairline.inkMuted)
                .padding(.bottom, 3)
                .overlay(alignment: .bottom) {
                    Rectangle().fill(isEnabled ? Hairline.ink : Hairline.stone).frame(height: 1)
                }
                .opacity(configuration.isPressed ? 0.55 : 1)
                .frame(minHeight: 28)
                .contentShape(Rectangle())
        case .quiet:
            configuration.label
                .hairlineNav(.medium)
                .lineLimit(1)
                .foregroundStyle(hovering && isEnabled ? Hairline.ink : Hairline.inkMuted)
                .opacity(configuration.isPressed ? 0.55 : isEnabled ? 1 : 0.5)
                .frame(minHeight: 24)
                .contentShape(Rectangle())
                .onHover { hovering = $0 }
        }
    }

    private var fill: Color {
        if !isEnabled { return Hairline.stone }
        if configuration.isPressed { return Hairline.graphite }
        return hovering ? Hairline.ink.opacity(0.86) : Hairline.ink
    }
}

extension View {
    func hairlineButton(_ kind: HairlineButtonStyle.Kind = .primary) -> some View {
        buttonStyle(HairlineButtonStyle(kind: kind))
    }
}

// MARK: - Fields

/// A text field drawn as an underline: `rule` at rest, a 2px `ink` line while focused.
struct HairlineField: View {
    let placeholder: String
    @Binding var text: String
    var secure = false
    var multiline = false
    var size: CGFloat = 16
    var onSubmit: () -> Void = {}
    @FocusState private var focused: Bool

    var body: some View {
        Group {
            if secure {
                SecureField("", text: $text, prompt: prompt)
            } else if multiline {
                TextField("", text: $text, prompt: prompt, axis: .vertical).lineLimit(1...6)
            } else {
                TextField("", text: $text, prompt: prompt)
            }
        }
        .textFieldStyle(.plain)
        .font(Hairline.font(size))
        .foregroundStyle(Hairline.ink)
        .focused($focused)
        .onSubmit(onSubmit)
        .padding(.vertical, 8)
        .overlay(alignment: .bottom) {
            Rectangle().fill(focused ? Hairline.ink : Hairline.rule).frame(height: focused ? 2 : 1)
        }
        .animation(.easeOut(duration: 0.12), value: focused)
    }

    private var prompt: Text { Text(placeholder).foregroundColor(Hairline.inkMuted) }
}

/// A multi-line text box: one of the few boxes, since an underline can't hold a paragraph.
struct HairlineTextBox: View {
    @Binding var text: String
    var minHeight: CGFloat = 96
    @FocusState private var focused: Bool

    var body: some View {
        TextEditor(text: $text)
            .font(Hairline.font(16))
            .foregroundStyle(Hairline.ink)
            .scrollContentBackground(.hidden)
            .focused($focused)
            .padding(10)
            .frame(minHeight: minHeight)
            .background(RoundedRectangle(cornerRadius: Hairline.controlRadius, style: .continuous)
                .fill(Hairline.paperRaised))
            .overlay(RoundedRectangle(cornerRadius: Hairline.controlRadius, style: .continuous)
                .strokeBorder(focused ? Hairline.ink : Hairline.rule, lineWidth: focused ? 2 : 1))
    }
}

// MARK: - Choices

/// The only round thing besides the pill: a status dot. Filled = on / selected / ready.
struct StatusDot: View {
    var filled: Bool
    var size: CGFloat = 9

    var body: some View {
        Circle()
            .fill(filled ? Hairline.ink : Color.clear)
            .overlay(Circle().strokeBorder(Hairline.ink, lineWidth: 1))
            .frame(width: size, height: size)
    }
}

/// A switch: a softened rectangle with a square knob. Label on the left, switch on the right.
struct HairlineSwitchStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        Button { configuration.isOn.toggle() } label: {
            HStack(alignment: .center, spacing: Hairline.space2) {
                configuration.label.frame(maxWidth: .infinity, alignment: .leading)
                HairlineSwitch(isOn: configuration.isOn)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(configuration.isOn ? "On" : "Off")
    }
}

struct HairlineSwitch: View {
    let isOn: Bool

    var body: some View {
        ZStack(alignment: isOn ? .trailing : .leading) {
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .fill(isOn ? Hairline.ink : Color.clear)
                .overlay(RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .strokeBorder(isOn ? Hairline.ink : Hairline.rule, lineWidth: 1))
            RoundedRectangle(cornerRadius: 2, style: .continuous)
                .fill(isOn ? Hairline.paper : Hairline.rule)
                .frame(width: 12, height: 12)
                .padding(3)
        }
        .frame(width: 34, height: 18)
        .animation(.easeOut(duration: 0.15), value: isOn)
    }
}

/// One choice in a list of choices: a dot, a title and an optional detail line.
struct HairlineOption: View {
    let title: String
    var detail: String?
    let selected: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: 14) {
                StatusDot(filled: selected).padding(.top, 6)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(Hairline.font(16, selected ? .semibold : .regular))
                    if let detail {
                        Text(detail).hairlineCaption().foregroundStyle(Hairline.inkMuted)
                    }
                }
                Spacer(minLength: 0)
            }
            .foregroundStyle(Hairline.ink)
            .padding(.vertical, 12)
            .padding(.horizontal, 12)
            .background(hovering && !selected ? Hairline.stone.opacity(0.3) : Color.clear)
            .padding(.horizontal, -12)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// A pop-up choice shown as its current value with an arrow, underlined like a field.
struct HairlineMenu<Value: Hashable>: View {
    let options: [(value: Value, title: String)]
    @Binding var selection: Value

    var body: some View {
        Menu {
            Picker("", selection: $selection) {
                ForEach(options, id: \.value) { option in Text(option.title).tag(option.value) }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            HStack(spacing: 10) {
                Text(options.first(where: { $0.value == selection })?.title ?? "")
                    .font(Hairline.font(16))
                    .lineLimit(1)
                Spacer(minLength: 8)
                Text("↓").font(Hairline.font(14, .medium)).foregroundStyle(Hairline.inkMuted)
            }
            .foregroundStyle(Hairline.ink)
            .padding(.vertical, 8)
            .overlay(alignment: .bottom) { HairlineRule() }
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
    }
}
