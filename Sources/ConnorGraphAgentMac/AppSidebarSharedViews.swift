import SwiftUI
import AppKit
import ConnorGraphCore
import ConnorGraphMemory
import ConnorGraphSearch
import ConnorGraphAgent
import ConnorGraphStore
import ConnorGraphAppSupport

struct SidebarDisclosure<Content: View>: View {
    var title: String
    var systemImage: String
    @Binding var isExpanded: Bool
    @ViewBuilder var content: Content

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            VStack(alignment: .leading, spacing: AppShellLayout.spaceXS) {
                content
            }
            .padding(.leading, AppShellLayout.spaceM)
            .padding(.top, AppShellLayout.spaceXS)
        } label: {
            Label(title, systemImage: systemImage)
                .font(AppListTypography.rowTitleSelected)
        }
        .disclosureGroupStyle(.automatic)
    }
}

struct SidebarRow: View {
    var title: String
    var systemImage: String
    var count: Int?
    var isSelected: Bool
    var isEnabled: Bool = true
    var showsCountAsBadge = false
    var action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: AppShellLayout.spaceS) {
                Image(systemName: systemImage)
                    .frame(width: 16)
                    .foregroundStyle(iconColor)
                Text(title)
                    .font(isSelected ? AppListTypography.rowTitleSelected : AppListTypography.rowTitle)
                    .lineLimit(1)
                    .foregroundStyle(textColor)
                Spacer(minLength: AppShellLayout.spaceXS)
                if let count {
                    SidebarRowCountText(
                        count: count,
                        isVisible: showsCountAsBadge || isHovering || isSelected,
                        isBadge: showsCountAsBadge
                    )
                }
            }
            .padding(.horizontal, AppShellLayout.spaceS)
            .padding(.vertical, AppShellLayout.spaceS)
            .frame(minHeight: 48)
            .background(selectionBackground, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .accessibilityLabel(title)
        .accessibilityValue(accessibilityCountValue)
        .onHover { isHovering = $0 }
        .animation(.easeOut(duration: 0.12), value: isHovering)
    }

    private var iconColor: Color {
        if !isEnabled { return .secondary.opacity(0.62) }
        return isSelected ? .accentColor : .secondary
    }

    private var textColor: Color {
        isEnabled ? .primary : .secondary
    }

    private var selectionBackground: Color {
        isSelected ? Color.accentColor.opacity(0.14) : .clear
    }

    private var accessibilityCountValue: String {
        count.map { "\($0)" } ?? ""
    }
}

struct SidebarRowCountText: View {
    var count: Int
    var isVisible: Bool
    var isBadge = false

    var body: some View {
        Text("\(count)")
            .font(AppListTypography.rowCaption.monospacedDigit())
            .foregroundStyle(isBadge ? Color.white : Color.secondary)
            .padding(.horizontal, isBadge ? 6 : 0)
            .padding(.vertical, isBadge ? 1 : 0)
            .frame(minWidth: isBadge ? 18 : nil)
            .background(isBadge ? Color.red : Color.clear, in: Capsule())
            .opacity(isVisible ? 1 : 0)
            .accessibilityHidden(true)
    }
}

struct SidebarMutedText: View {
    var text: String

    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .font(AppListTypography.rowSubtitle)
            .foregroundStyle(.secondary)
            .padding(.horizontal, AppShellLayout.spaceM)
            .padding(.vertical, AppShellLayout.spaceS)
    }
}
