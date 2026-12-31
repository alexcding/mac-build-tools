import SwiftUI

/// A used amount over its bar.
struct Meter: View {
    let title: String
    let value: String
    let part: Double

    var body: some View {
        VStack(spacing: 6) {
            HStack {
                Text(title).foregroundStyle(.secondary)
                Spacer(minLength: 8)
                Text(value).fontWeight(.semibold).monospacedDigit()
            }.font(.system(size: 12)).lineLimit(1)
            UsageBar(part: part)
        }
        .padding(.horizontal, 14).padding(.vertical, 12).background(.primary.opacity(0.04), in: .rect(cornerRadius: 10))
        .accessibilityElement(children: .combine)
    }
}

struct UsageBar: View {
    let part: Double
    var body: some View {
        GeometryReader { box in
            Capsule().fill(.primary.opacity(0.1))
            Capsule().fill(part > 0.9 ? Color.orange : .accentColor).frame(width: box.size.width * min(max(part, 0), 1))
        }.frame(height: 6).accessibilityHidden(true)
    }
}

/// A figure on a line of its own, with a bar between its name and its value.
struct BarRow: View {
    let title: String
    let value: String
    let part: Double
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 16) {
                Text(title).fontWeight(.medium).frame(width: 150, alignment: .leading)
                UsageBar(part: part)
                Text(value).monospacedDigit().frame(width: 96, alignment: .trailing)
            }.lineLimit(1).frame(height: 44).accessibilityElement(children: .combine)
            Divider()
        }
    }
}

/// How much is kept, large, with what can be done about it.
struct CacheTotal<Actions: View>: View {
    let bytes: Int64
    let detail: String
    @ViewBuilder let actions: Actions
    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(short(bytes)).font(.system(size: 30, weight: .bold))
                Text(detail).foregroundStyle(.secondary).lineLimit(1)
            }.accessibilityElement(children: .combine)
            Spacer(minLength: 12)
            HStack(spacing: 10) { actions }.controlSize(.large).fixedSize()
        }
    }
}

/// Hundredths of a gigabyte say nothing on a large disk.
func short(_ bytes: Int64?) -> String {
    let bytes = bytes ?? 0
    return bytes >= 10 << 30 ? "\(bytes >> 30) GB" : bytes.formatted(.byteCount(style: .memory))
}

func short(_ bytes: Int64, of gigabytes: Int) -> String {
    (Double(bytes) / Double(1 << 30)).formatted(.number.precision(.fractionLength(0...1))) + " of \(gigabytes) GB"
}
