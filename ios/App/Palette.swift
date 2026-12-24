import SwiftUI

struct Palette {
    let dark: Bool
    let bg: Color
    let card: Color
    let border: Color
    let ink: Color
    let muted: Color
    let blue: Color
    let secondaryBg: Color
    let rowBg: Color
    let danger: Color
    let green: Color
    let orange: Color
    let teal: Color
    let inputBg: Color
    let cancelBg: Color

    init(colorScheme: ColorScheme) {
        let isDark = (colorScheme == .dark)
        self.dark = isDark
        if isDark {
            bg = Color(hex: 0x0F1420)
            card = Color(hex: 0x182032)
            border = Color.white.opacity(0.13)
            ink = Color(hex: 0xEDF3FF)
            muted = Color(hex: 0x96A8C6)
            blue = Color(hex: 0x4C82F7)
            secondaryBg = Color(hex: 0x223150)
            rowBg = Color(hex: 0x1E2940)
            danger = Color(hex: 0xF26B6B)
            green = Color(hex: 0x34D399)
            orange = Color(hex: 0xFBBF24)
            teal = Color(hex: 0x2DD4BF)
            inputBg = Color(hex: 0x111827)
            cancelBg = Color(hex: 0x232D42)
        } else {
            bg = Color(hex: 0xF2F5FC)
            card = Color.white
            border = Color(hex: 0x1849C6).opacity(0.09)
            ink = Color(hex: 0x14264A)
            muted = Color(hex: 0x516583)
            blue = Color(hex: 0x1849C6)
            secondaryBg = Color(hex: 0xE7EEFF)
            rowBg = Color(hex: 0xF7F9FF)
            danger = Color(hex: 0xC62828)
            green = Color(hex: 0x16A34A)
            orange = Color(hex: 0xD97706)
            teal = Color(hex: 0x007F76)
            inputBg = Color(hex: 0xF7F9FF)
            cancelBg = Color(hex: 0xEDF1FA)
        }
    }
}

extension Color {
    init(hex: UInt32, alpha: Double = 1.0) {
        let r = Double((hex >> 16) & 0xFF) / 255.0
        let g = Double((hex >> 8) & 0xFF) / 255.0
        let b = Double(hex & 0xFF) / 255.0
        self.init(.sRGB, red: r, green: g, blue: b, opacity: alpha)
    }
}

enum FileBadgeKind {
    case symbol(name: String, color: Color)
    case tag(text: String, color: Color)

    static func resolve(for item: HistoryRecord, palette: Palette) -> FileBadgeKind {
        if item.isText {
            let trimmed = (item.textContent ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let color = item.sending ? palette.blue : palette.teal
            if trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://") {
                return .symbol(name: "link", color: color)
            }
            return .symbol(name: "doc.on.clipboard.fill", color: color)
        }
        let ext = (item.title as NSString).pathExtension.lowercased()
        let isDark = palette.dark
        switch ext {
        case "jpg", "jpeg", "png", "heic", "heif", "webp", "gif", "bmp", "svg", "avif", "tif", "tiff", "ico", "raw", "dng":
            return .symbol(name: "photo.fill", color: Color(hex: isDark ? 0xA78BFA : 0x8B5CF6))
        case "mp4", "mov", "mkv", "avi", "webm", "m4v", "flv", "wmv", "3gp":
            return .symbol(name: "film.fill", color: Color(hex: isDark ? 0xFB7185 : 0xE11D48))
        case "mp3", "wav", "m4a", "aac", "flac", "ogg", "opus", "wma", "aiff":
            return .symbol(name: "waveform", color: Color(hex: isDark ? 0xFB923C : 0xEA580C))
        case "pdf":
            return .symbol(name: "doc.richtext.fill", color: Color(hex: isDark ? 0xF87171 : 0xDC2626))
        case "doc", "docx", "pages", "rtf", "txt", "md", "markdown", "odt":
            return .symbol(name: "doc.text.fill", color: Color(hex: isDark ? 0x60A5FA : 0x2563EB))
        case "xls", "xlsx", "csv", "numbers", "ods", "tsv":
            return .symbol(name: "tablecells.fill", color: Color(hex: isDark ? 0x4ADE80 : 0x16A34A))
        case "ppt", "pptx", "key", "odp":
            return .symbol(name: "play.rectangle.on.rectangle.fill", color: Color(hex: isDark ? 0xFBBF24 : 0xD97706))
        case "zip", "rar", "7z", "tar", "gz", "tgz", "bz2", "xz", "zst":
            return .symbol(name: "doc.zipper", color: Color(hex: isDark ? 0xF59E0B : 0xB45309))
        case "apk", "aab", "dmg", "pkg", "ipa", "exe", "msi", "app", "deb", "rpm":
            return .symbol(name: "shippingbox.fill", color: Color(hex: isDark ? 0x2DD4BF : 0x0D9488))
        case "json", "xml", "yaml", "yml", "toml", "ini", "html", "htm", "css", "js", "jsx", "ts", "tsx",
             "py", "java", "kt", "swift", "c", "cpp", "h", "go", "rs", "rb", "php", "sql", "sh", "zsh", "bash", "log", "plist":
            return .symbol(name: "chevron.left.forwardslash.chevron.right", color: Color(hex: isDark ? 0x818CF8 : 0x4F46E5))
        default:
            let slate = Color(hex: isDark ? 0x94A3B8 : 0x64748B)
            let upper = ext.uppercased()
            let asciiAlnum = !upper.isEmpty && upper.count <= 4 && upper.unicodeScalars.allSatisfy {
                ($0.value >= 48 && $0.value <= 57) || ($0.value >= 65 && $0.value <= 90)
            }
            if asciiAlnum {
                return .tag(text: upper, color: slate)
            }
            return .symbol(name: "doc.fill", color: slate)
        }
    }
}

struct FileBadgeView: View {
    let item: HistoryRecord
    let palette: Palette

    var body: some View {
        let kind = FileBadgeKind.resolve(for: item, palette: palette)
        let bgOpacity = palette.dark ? 0.22 : 0.13
        switch kind {
        case .symbol(let name, let color):
            ZStack {
                RoundedRectangle(cornerRadius: 10)
                    .fill(color.opacity(bgOpacity))
                Image(systemName: name)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(color)
            }
            .frame(width: 38, height: 38)
        case .tag(let text, let color):
            ZStack {
                RoundedRectangle(cornerRadius: 10)
                    .fill(color.opacity(bgOpacity))
                Text(text)
                    .font(.system(size: text.count >= 4 ? 9.5 : 11, weight: .bold))
                    .foregroundColor(color)
                    .lineLimit(1)
            }
            .frame(width: 38, height: 38)
        }
    }
}
