import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Warm Editorial Studio 공용 타이포그래피 토큰.
/// 제목은 세리프(한글·일본어 명조 대체 지정), 본문은 산세리프(번역이 한 단계 크다), 메타는 고정폭 숫자.
enum Typography {
    /// 원문·번역 본문. 글꼴 가족이 비었거나 설치돼 있지 않으면 시스템 산세리프로 쓴다.
    @MainActor
    static func body(family: String, size: CGFloat) -> Font {
        #if os(macOS)
        if family.isEmpty { return .system(size: size) }
        return NSFontManager.shared.font(withFamily: family, traits: [], weight: 5, size: size).map { Font($0) } ?? .system(size: size)
        #else
        // UIKit은 없는 가족에 nil 대신 대체 글꼴을 돌려주므로 빈 문자열을 먼저 가른다.
        if family.isEmpty { return .system(size: size) }
        return Font(UIFont(descriptor: UIFontDescriptor(fontAttributes: [.family: family]), size: size))
        #endif
    }

    /// "듣는 중"처럼 본문 옆에 붙는 짧은 표시
    static let label = Font.system(size: 13, weight: .medium)
    /// 하단 상태 줄과 보조 안내
    static let caption = Font.system(size: 12)
    /// 메타(날짜·시각·출처·화자·근거 번호)
    static let meta = Font.system(size: 12, weight: .medium).monospacedDigit()
    /// 플로팅 번역 창 최신 문단
    static let readingLead = Font.system(size: 15, weight: .medium)
    /// 플로팅 번역 창 이전 문단
    static let readingSecondary = Font.system(size: 13.5)

    private static let heading12 = makeHeading(size: 12)
    private static let heading13 = makeHeading(size: 13)
    private static let heading15 = makeHeading(size: 15)

    /// 시스템 세리프에 일본어·한국어 명조를 대체 글꼴로 지정한다.
    /// 지정하지 않으면 한자는 명조, 가나 일부는 고딕으로 섞여 나온다.
    static func heading(size: CGFloat = 13) -> Font {
        switch size {
        case 12: heading12
        case 13: heading13
        case 15: heading15
        default: makeHeading(size: size)
        }
    }

    private static func makeHeading(size: CGFloat) -> Font {
        #if os(macOS)
        let serif = NSFont.systemFont(ofSize: size, weight: .semibold).fontDescriptor.withDesign(.serif)!
        let cascade = ["HiraMinProN-W6", "AppleMyungjo"].map { NSFontDescriptor(name: $0, size: size) }
        return Font(NSFont(descriptor: serif.addingAttributes([.cascadeList: cascade]), size: size)!)
        #else
        let serif = UIFont.systemFont(ofSize: size, weight: .semibold).fontDescriptor.withDesign(.serif)!
        let cascade = ["HiraMinProN-W6", "AppleMyungjo"].map { UIFontDescriptor(name: $0, size: size) }
        return Font(UIFont(descriptor: serif.addingAttributes([.cascadeList: cascade]), size: size))
        #endif
    }
}

/// Warm Editorial Studio 공용 컬러 토큰.
/// 화지 아이보리(라이트) / 웜 옵시디언(다크) 바탕 위에 Deep Pine Teal · Warm Amber Ochre · Vermilion Ink를 쓴다.
/// 글자색 대비는 라이트·다크 모두 5.5:1 이상이고, 보정본(틸)·1차 번역(호박색)은 적록 색각 이상에서도 구분된다.
enum Palette {
    static let primary = dynamic(light: 0x0F6A5F, dark: 0x5EC7B6)
    static let background = dynamic(light: 0xF4F1EA, dark: 0x141412)
    static let surface = dynamic(light: 0xFAF8F3, dark: 0x1B1B18)
    static let surfaceElevated = dynamic(light: 0xEFECE3, dark: 0x252420)
    static let foreground = dynamic(light: 0x1C1B18, dark: 0xECE9E1)
    static let mutedForeground = dynamic(light: 0x5E5B52, dark: 0xA19C90)
    static let rule = dynamic(light: 0xDFD9CE, dark: 0x312F29)
    static let translating = mutedForeground
    static let draft = dynamic(light: 0x9E4F0E, dark: 0xEAA952)
    static let refined = primary
    static let onAir = dynamic(light: 0xC23626, dark: 0xF07264)

    private static func dynamic(light: UInt32, dark: UInt32) -> Color {
        #if os(macOS)
        Color(nsColor: NSColor(name: nil) { appearance in
            let hex = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(
                srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
                green: CGFloat((hex >> 8) & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255,
                alpha: 1
            )
        })
        #else
        Color(uiColor: UIColor { traits in
            let hex = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(
                red: CGFloat((hex >> 16) & 0xFF) / 255,
                green: CGFloat((hex >> 8) & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255,
                alpha: 1
            )
        })
        #endif
    }
}

/// Warm Editorial Studio 공용 모션 토큰.
/// UI 전환은 300ms 이내로 유지하고, 호출부에서 accessibilityReduceMotion을 반영한다.
enum Motion {
    static func snappy(_ duration: Double) -> Animation {
        .timingCurve(0.23, 1, 0.32, 1, duration: duration)
    }

    static func gentle(_ duration: Double) -> Animation {
        .easeOut(duration: duration)
    }
}

/// borderless·plain 커스텀 버튼에 즉각적인 프레스 피드백을 제공한다.
struct EditorialPressButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(!reduceMotion && configuration.isPressed ? 0.97 : 1)
            .opacity(reduceMotion && configuration.isPressed ? 0.85 : 1)
            .animation(reduceMotion ? Motion.gentle(0.12) : Motion.snappy(0.14), value: configuration.isPressed)
    }
}

/// 모든 시트·폼의 섹션 헤더를 세리프 12pt로 통일한다.
func editorialSectionHeader(_ title: String) -> some View {
    Text(title)
        .font(Typography.heading(size: 12))
        .foregroundStyle(Palette.mutedForeground)
}

extension View {
    /// 시트·폼·리스트 화면에 공통 Warm Editorial Studio 바탕과 강조색을 입힌다.
    func editorialSheetChrome() -> some View {
        tint(Palette.primary)
            .scrollContentBackground(.hidden)
            .background(Palette.background)
    }

    /// 출처·화자·근거 문단 번호에 쓰는 hairline 태그.
    func editorialTag(foreground: Color = Palette.mutedForeground) -> some View {
        font(Typography.meta)
            .foregroundStyle(foreground)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(Palette.surfaceElevated, in: RoundedRectangle(cornerRadius: 4))
            .overlay {
                RoundedRectangle(cornerRadius: 4)
                    .strokeBorder(Palette.rule, lineWidth: 1)
            }
    }

    /// AI 제안·수정 제안·재전사 초안처럼 검토가 필요한 상태를 드러내는 배지.
    func editorialStatusBadge(color: Color) -> some View {
        font(Typography.meta)
            .foregroundStyle(color)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(color.opacity(0.11), in: RoundedRectangle(cornerRadius: 4))
            .overlay {
                RoundedRectangle(cornerRadius: 4)
                    .strokeBorder(color.opacity(0.32), lineWidth: 1)
            }
    }
}
