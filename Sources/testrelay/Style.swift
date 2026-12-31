import SwiftUI

extension Color {
    static let page = Color(nsColor: .textBackgroundColor)
    static let ready = Color(nsColor: .systemGreen)
}

struct Dot: View {
    let color: Color
    var body: some View { Circle().fill(color).frame(width: 7, height: 7).accessibilityHidden(true) }
}

/// Title, one line under it and the page's own buttons.
struct PageHeader<Actions: View>: View {
    let title: String
    let detail: String
    var back: (() -> Void)?
    @ViewBuilder let actions: Actions

    var body: some View {
        HStack(spacing: 10) {
            if let back {
                Button(action: back) { Image(systemName: "chevron.left").frame(width: 12, height: 18) }
                    .help("Back").accessibilityLabel("Back").keyboardShortcut("[", modifiers: .command)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 22, weight: .bold)).lineLimit(1).truncationMode(.middle)
                Text(detail).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }.accessibilityElement(children: .combine).accessibilityAddTraits(.isHeader)
            Spacer(minLength: 12)
            HStack(spacing: 10) { actions }.fixedSize()
        }.controlSize(.large).padding(.horizontal, 28).padding(.vertical, 16)
    }
}

/// A page's scrolling content.
struct PageScroll<Content: View>: View {
    @ViewBuilder let content: Content
    var body: some View {
        ScrollView {
            content.padding(.horizontal, 28).padding(.vertical, 20).frame(maxWidth: .infinity, alignment: .leading)
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// The page on the left, its options in a quiet column on the right.
struct WithOptions<Content: View, Options: View>: View {
    @ViewBuilder let content: Content
    @ViewBuilder let options: Options

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            PageScroll { content }
            Divider()
            SidePane { options }
        }
    }
}

struct SidePane<Content: View>: View {
    @ViewBuilder let content: Content
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) { content }.padding(20).frame(maxWidth: .infinity, alignment: .leading)
        }.frame(width: 252)
    }
}

struct SectionTitle: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View { Text(text).fontWeight(.semibold).accessibilityAddTraits(.isHeader) }
}

struct OptionToggle: View {
    let title: String
    let detail: String
    @Binding var value: Bool

    var body: some View {
        VStack(spacing: 0) {
            Toggle(isOn: $value) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).fontWeight(.medium)
                    Text(detail).font(.callout).foregroundStyle(.secondary)
                }.fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
            }.toggleStyle(.switch).padding(.vertical, 12)
            Divider()
        }
    }
}

/// One small square for each package.
struct Squares: View {
    let count: Int
    var filled = true
    var color = Color.accentColor

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 11, maximum: 11), spacing: 4)], alignment: .leading, spacing: 4) {
            ForEach(0..<min(count, 48), id: \.self) { _ in
                if filled { RoundedRectangle(cornerRadius: 3).fill(color).frame(width: 11, height: 11) }
                else { RoundedRectangle(cornerRadius: 3).strokeBorder(.tertiary, lineWidth: 1.5).frame(width: 11, height: 11) }
            }
        }.accessibilityHidden(true)
    }
}
