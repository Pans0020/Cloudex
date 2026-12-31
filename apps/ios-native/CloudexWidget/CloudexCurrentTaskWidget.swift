import SwiftUI
import WidgetKit

struct CurrentTaskEntry: TimelineEntry {
    let date: Date
    let snapshot: CurrentTaskSnapshot?
}

struct CurrentTaskProvider: TimelineProvider {
    func placeholder(in context: Context) -> CurrentTaskEntry {
        let now = Date()
        return CurrentTaskEntry(date: now, snapshot: CurrentTaskSnapshot(
            hostName: "Mac", title: String(localized: "发布前检查"),
            activeCount: 2, updatedAt: now, waitingCount: 1))
    }

    func getSnapshot(in context: Context, completion: @escaping (CurrentTaskEntry) -> Void) {
        // Gallery previews must never disclose a user's host or conversation.
        completion(context.isPreview ? placeholder(in: context) : CurrentTaskEntry(date: Date(), snapshot: CurrentTaskSnapshot.load()))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<CurrentTaskEntry>) -> Void) {
        let now = Date()
        let snapshot = CurrentTaskSnapshot.load()
        let refresh = now.addingTimeInterval(15 * 60)
        var entries = [CurrentTaskEntry(date: now, snapshot: snapshot)]
        // WidgetKit may defer its next refresh past midnight. At that point
        // replace the time-only label with the date without requesting a sync.
        if let snapshot, Calendar.current.isDate(snapshot.updatedAt, inSameDayAs: now),
           let midnight = Calendar.current.dateInterval(of: .day, for: now)?.end, midnight <= refresh {
            entries.append(CurrentTaskEntry(date: midnight, snapshot: snapshot))
        }
        completion(Timeline(entries: entries, policy: .after(refresh)))
    }
}

struct CurrentTaskWidgetView: View {
    @Environment(\.widgetFamily) private var family
    @Environment(\.widgetRenderingMode) private var renderingMode
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dynamicTypeSize) private var typeSize
    let entry: CurrentTaskEntry

    private var medium: Bool { family == .systemMedium }
    private var accessory: Bool { family == .accessoryRectangular }
    private var shortLabels: Bool { accessory || typeSize >= .xxLarge }
    private var titleStyle: Font {
        if accessory { return .caption.weight(.semibold) }
        if typeSize.isAccessibilitySize { return medium ? .headline : .subheadline.weight(.semibold) }
        return medium ? .title3.weight(.semibold) : .headline
    }
    private var accent: Color {
        guard renderingMode == .fullColor else { return .primary }
        return scheme == .dark ? Color(red: 0.49, green: 0.83, blue: 0.77) : Color(red: 0.08, green: 0.40, blue: 0.37)
    }
    private var attention: Color {
        guard renderingMode == .fullColor else { return .primary }
        return scheme == .dark ? Color(red: 1, green: 0.72, blue: 0.34) : Color(red: 0.63, green: 0.31, blue: 0.02)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let snapshot = entry.snapshot {
                HStack(spacing: 6) {
                    host(snapshot.hostName)
                    if medium || accessory {
                        Spacer(minLength: 0)
                        lastSync(snapshot.updatedAt).layoutPriority(1)
                    }
                }
                Spacer(minLength: accessory ? 0 : 4)
                Text(verbatim: title(snapshot))
                    .font(titleStyle)
                    .lineLimit(accessory ? 1 : 2)
                    .minimumScaleFactor(0.8)
                    .privacySensitive()
                Spacer(minLength: accessory ? 0 : 5)
                ViewThatFits(in: .horizontal) {
                    counts(snapshot, compact: false).fixedSize(horizontal: true, vertical: false)
                    counts(snapshot, compact: true)
                }
                if family == .systemSmall {
                    lastSync(snapshot.updatedAt).padding(.top, 4)
                }
            } else {
                host("Cloudex")
                if !accessory { Spacer(minLength: 6) }
                Text("打开 Cloudex 同步对话")
                    .font(titleStyle)
                    .lineLimit(accessory ? 2 : 3)
                    .minimumScaleFactor(0.85)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .containerBackground(for: .widget) {
            scheme == .dark ? Color(red: 0.066, green: 0.077, blue: 0.081) : Color(red: 0.96, green: 0.98, blue: 0.97)
        }
        .widgetURL(entry.snapshot?.openURL)
    }

    private func host(_ name: String) -> some View {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return HStack(spacing: 5) {
            if !shortLabels || medium {
                Image(systemName: "server.rack")
                    .foregroundStyle(accent)
                    .widgetAccentable()
                    .accessibilityHidden(true)
            }
            Text(verbatim: trimmed.isEmpty ? "Cloudex" : trimmed)
                .lineLimit(1)
                .truncationMode(.middle)
                .minimumScaleFactor(0.8)
                .privacySensitive(!trimmed.isEmpty && entry.snapshot != nil)
        }
        .font(accessory ? .caption2.weight(.medium) : .caption.weight(.semibold))
    }

    private func title(_ snapshot: CurrentTaskSnapshot) -> String {
        let title = snapshot.title.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        if !title.isEmpty { return title }
        if snapshot.activeCount > 0 || (snapshot.waitingCount ?? 0) > 0 { return String(localized: "未命名对话") }
        return String(localized: "无运行任务")
    }

    private func counts(_ snapshot: CurrentTaskSnapshot, compact: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: medium ? 22 : 10) {
            // Older snapshots only recorded the running count.
            if let waiting = snapshot.waitingCount {
                count(waiting, label: "待处理", symbol: "exclamationmark.bubble.fill", tint: attention, compact: compact)
            }
            count(snapshot.activeCount, label: "运行中", symbol: "waveform", tint: accent, compact: compact)
        }
        .lineLimit(1)
        .minimumScaleFactor(0.8)
    }

    private func count(_ value: Int, label: LocalizedStringKey, symbol: String, tint: Color, compact: Bool) -> some View {
        let number = max(0, value)
        return HStack(alignment: .firstTextBaseline, spacing: 4) {
            if compact || medium { Image(systemName: symbol) }
            Text(number, format: .number.notation(.compactName))
                .font(accessory ? .caption.bold() : medium && !typeSize.isAccessibilitySize ? .title2.bold() : .subheadline.bold())
                .monospacedDigit()
            if !compact { Text(label).foregroundStyle(.primary) }
        }
        .font(medium ? .subheadline : .caption2)
        .foregroundStyle(number > 0 ? tint : Color.secondary)
        .widgetAccentable(number > 0)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(label))
        .accessibilityValue(Text(number, format: .number))
    }

    private func lastSync(_ date: Date) -> some View {
        // A clock alone would make yesterday's snapshot look current.
        let today = Calendar.current.isDate(date, inSameDayAs: entry.date)
        return HStack(spacing: 4) {
            if shortLabels { Image(systemName: "clock") }
            else { Text("上次同步") }
            if today { Text(date, style: .time) }
            else if shortLabels && Calendar.current.isDate(date, equalTo: entry.date, toGranularity: .year) {
                Text(date, format: .dateTime.month(.defaultDigits).day())
            } else { Text(verbatim: date.formatted(date: .numeric, time: medium && !shortLabels ? .shortened : .omitted)) }
        }
        .font(.caption2)
        .monospacedDigit()
        .lineLimit(1)
        .minimumScaleFactor(0.8)
        .foregroundStyle(.primary.opacity(0.64))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("上次同步")
        .accessibilityValue(Text(date, format: .dateTime.month().day().hour().minute()))
    }
}

@main
struct CloudexCurrentTaskWidget: Widget {
    let kind = "CloudexCurrentTask"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: CurrentTaskProvider()) { entry in
            CurrentTaskWidgetView(entry: entry)
        }
        .configurationDisplayName("当前任务")
        .description("查看待处理和运行中的主会话数及上次同步时间。")
        .supportedFamilies([.systemSmall, .systemMedium, .accessoryRectangular])
    }
}
