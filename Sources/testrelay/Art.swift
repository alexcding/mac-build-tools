import SwiftUI

/// The one quiet picture of an otherwise empty page, with what to do next.
struct Hero<Art: View, Actions: View>: View {
    let title: String
    let detail: String
    /// On a scrolling page, whose height it has to ask for. Elsewhere it takes the room it is given.
    var scrolls = true
    @ViewBuilder let art: Art
    @ViewBuilder let actions: Actions

    var body: some View {
        VStack(spacing: 0) {
            art.accessibilityHidden(true).padding(.bottom, 28)
            Text(title).font(.system(size: 17, weight: .semibold)).padding(.bottom, 5).accessibilityAddTraits(.isHeader)
            Text(detail).foregroundStyle(.secondary).multilineTextAlignment(.center).lineSpacing(2)
                .frame(maxWidth: 340).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) { actions }.padding(.top, 18)
        }
        // A little above the middle, where the eye rests.
        .padding(.bottom, 50).frame(maxWidth: .infinity, maxHeight: scrolls ? nil : .infinity)
        .modifier(PageHeight(on: scrolls))
    }
}

private struct PageHeight: ViewModifier {
    let on: Bool
    func body(content: Content) -> some View {
        // Outside a scroll view this is the window's height, which is more than any page has.
        if on { content.containerRelativeFrame(.vertical) { height, _ in max(340, height - 40) } } else { content }
    }
}

private extension Color {
    static let hairline = Color(nsColor: .tertiaryLabelColor)
}

/// A main branch and the worktrees that share its packages.
struct BranchArt: View {
    private let stops = [60.0, 150, 240]

    private func tile(_ filled: Bool) -> some View {
        LazyVGrid(columns: Array(repeating: GridItem(.fixed(8), spacing: 4), count: 4), spacing: 4) {
            ForEach(0..<8, id: \.self) { _ in
                RoundedRectangle(cornerRadius: 2).fill(filled ? Color.accentColor.opacity(0.4) : .primary.opacity(0.07)).frame(width: 8, height: 8)
            }
        }
        .frame(width: 44).padding(9)
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.hairline.opacity(0.7)))
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            Canvas { context, _ in
                var lines = Path()
                lines.move(to: CGPoint(x: 14, y: 10))
                lines.addLine(to: CGPoint(x: stops[2] - 24, y: 10))
                for x in stops {
                    lines.move(to: CGPoint(x: x - 24, y: 10))
                    lines.addQuadCurve(to: CGPoint(x: x, y: 34), control: CGPoint(x: x, y: 10))
                    lines.addLine(to: CGPoint(x: x, y: 56))
                }
                context.stroke(lines, with: .color(.hairline), lineWidth: 1)
                context.stroke(Path(ellipseIn: CGRect(x: 5, y: 5.5, width: 9, height: 9)), with: .color(.secondary), lineWidth: 1.5)
            }
            ForEach(stops, id: \.self) { x in tile(x < stops[2]).offset(x: x - 31, y: 56) }
        }.frame(width: 286, height: 96)
    }
}

/// This Mac's screen, or one of many identical fresh ones.
struct ScreenArt: View {
    let tart: Bool

    private var window: some View {
        VStack(alignment: .leading, spacing: 7) {
            ForEach([48.0, 34, 42], id: \.self) { width in
                HStack(spacing: 6) {
                    Image(systemName: "checkmark").font(.system(size: 7, weight: .bold)).foregroundStyle(Color.accentColor.opacity(0.6))
                    Capsule().fill(.primary.opacity(0.1)).frame(width: width, height: 4)
                }
            }
        }
        .padding(10).frame(width: 88, alignment: .leading)
        .background(Color.page, in: .rect(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.hairline.opacity(0.7)))
    }

    private var screen: some View {
        RoundedRectangle(cornerRadius: 9).fill(Color.page)
            .overlay(RoundedRectangle(cornerRadius: 9).fill(Color.accentColor.opacity(0.05)))
            .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Color.hairline))
            .frame(width: 154, height: 96)
    }

    var body: some View {
        if tart {
            ZStack {
                screen.scaleEffect(0.84).offset(y: -20).opacity(0.4)
                screen.scaleEffect(0.92).offset(y: -10).opacity(0.7)
                screen.overlay { window }
            }.padding(.top, 14)
        } else {
            VStack(spacing: 0) {
                screen.overlay { window }
                Rectangle().fill(Color.hairline.opacity(0.7)).frame(width: 1, height: 12)
                Rectangle().fill(Color.hairline).frame(width: 44, height: 1)
            }
        }
    }
}

/// How many of a project's worktrees are ready.
struct ReadyRing: View {
    let ready: Int
    let total: Int

    var body: some View {
        ZStack {
            Circle().stroke(.quaternary, lineWidth: 2)
            Circle().trim(from: 0, to: total == 0 ? 0 : Double(ready) / Double(total))
                .stroke(Color.ready.opacity(0.75), style: StrokeStyle(lineWidth: 2, lineCap: .round)).rotationEffect(.degrees(-90))
        }.frame(width: 16, height: 16).help("\(ready) of \(total) worktrees ready")
            .accessibilityElement(children: .ignore).accessibilityLabel("\(ready) of \(total) worktrees ready")
    }
}
