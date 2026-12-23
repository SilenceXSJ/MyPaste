import AppKit

/// Render clipboard colors against the current surface without rewriting a clip.
enum RichDisplay {
    // Alpha-composite before measuring contrast, including translucent highlights.
    private static func composite(_ color: NSColor, over base: NSColor) -> NSColor {
        guard color.alphaComponent < 1 else { return color }
        let a = color.alphaComponent
        return NSColor(
            srgbRed: a * color.redComponent + (1 - a) * base.redComponent,
            green: a * color.greenComponent + (1 - a) * base.greenComponent,
            blue: a * color.blueComponent + (1 - a) * base.blueComponent, alpha: 1)
    }

    private static func luminance(_ color: NSColor) -> CGFloat {
        func linear(_ value: CGFloat) -> CGFloat {
            value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(color.redComponent) + 0.7152 * linear(color.greenComponent)
            + 0.0722 * linear(color.blueComponent)
    }

    static func ink(_ attributes: [NSAttributedString.Key: Any], surface: NSColor) -> NSColor {
        let foreground =
            attributes[.foregroundColor] as? NSColor ?? (attributes[.link] == nil ? .textColor : .linkColor)
        let highlight = attributes[.backgroundColor] as? NSColor
        // Previews can outlive a change of system appearance.
        return NSColor(name: nil) { appearance in
            var result = NSColor.textColor
            appearance.performAsCurrentDrawingAppearance {
                guard let base = surface.usingColorSpace(.sRGB) else { return }
                let background = highlight?.usingColorSpace(.sRGB).map { composite($0, over: base) } ?? base
                let paper = luminance(background) + 0.05
                func legible(_ color: NSColor) -> Bool {
                    let text = luminance(composite(color, over: background)) + 0.05
                    return max(text, paper) / min(text, paper) >= 4.5
                }
                let fallback: NSColor = 1.05 / paper > paper / 0.05 ? .white : .black
                result = fallback
                guard let ink = foreground.usingColorSpace(.sRGB) else { return }
                if legible(ink) {
                    result = ink
                } else if ink.saturationComponent > 0.1 {
                    // Preserve emphasis such as blue links when the original shade is too faint.
                    for step in 1...9 {
                        if let shade = ink.blended(withFraction: CGFloat(step) / 10, of: fallback)?.usingColorSpace(
                            .sRGB),
                            legible(shade)
                        {
                            result = shade
                            break
                        }
                    }
                }
            }
            return result
        }
    }

    @MainActor static func preview(_ text: NSAttributedString, surface: NSColor, maxFontSize: CGFloat)
        -> NSAttributedString
    {
        let sample = text.attributedSubstring(from: NSRange(location: 0, length: min(640, text.length)))
        let copy = NSMutableAttributedString(attributedString: sample)
        sample.enumerateAttributes(in: NSRange(location: 0, length: sample.length)) { attributes, range, _ in
            copy.addAttribute(.foregroundColor, value: ink(attributes, surface: surface), range: range)
            if let font = attributes[.font] as? NSFont {
                let size = min(maxFontSize, max(12, font.pointSize))
                if size != font.pointSize {
                    copy.addAttribute(.font, value: NSFontManager.shared.convert(font, toSize: size), range: range)
                }
            }
        }
        return copy
    }
}
