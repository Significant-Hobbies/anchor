#if !os(watchOS)
import AnchorCore
import SwiftUI

extension EnvironmentValues {
    @Entry var calendarActivityTags: [String: ActivityCategory] = [:]
}

extension ActivityCategory {
    func calendarSymbol(for title: String) -> String {
        switch self {
        case .meeting: "person.2"
        case .fitness: "figure.run"
        case .meal: "fork.knife"
        case .leisure: "gamecontroller"
        case .rest: "moon"
        case .work: "briefcase"
        case .personal: Self.isPersonalCare(title) ? "shower" : "person"
        case .other: "calendar"
        }
    }

    func calendarTint(in theme: AnchorTheme) -> Color {
        switch self {
        case .meeting: Color(hex: theme.isDark ? 0xC5A6FF : 0x633E9D)
        case .fitness: Color(hex: theme.isDark ? 0x7DDB9F : 0x20683E)
        case .meal: Color(hex: theme.isDark ? 0xF6BD76 : 0x904905)
        case .leisure: Color(hex: theme.isDark ? 0xF29BA9 : 0x99334B)
        case .rest: Color(hex: theme.isDark ? 0xA9B5FA : 0x454F9F)
        case .work: Color(hex: theme.isDark ? 0x89BBF3 : 0x205C98)
        case .personal: Color(hex: theme.isDark ? 0x69D7CA : 0x006961)
        case .other: Color(hex: theme.isDark ? 0xB9C2CB : 0x505964)
        }
    }
}

struct CalendarCardBackground: View {
    @Environment(\.anchorTheme) private var theme
    let category: ActivityCategory

    var body: some View {
        let tint = category.calendarTint(in: theme)
        RoundedRectangle(cornerRadius: Radius.sm)
            .fill(tint.opacity(theme.isDark ? 0.21 : 0.13))
            .overlay(alignment: .leading) {
                Capsule()
                    .fill(tint)
                    .frame(width: 3)
                    .padding(.vertical, Space.xxs)
                    .padding(.leading, 2)
            }
    }
}
#endif
