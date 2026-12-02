import Foundation

// Build the date headers only when the articles change, not when navigation
// chrome, sync counts or a refresh indicator publishes another Store update.
struct ArticleListSnapshot {
    let ids: [String]
    let rows: [ArticleListRow]
    let unreadCount: Int

    init(entries: [Entry], calendar: Calendar = .current) {
        var ids: [String] = [], rows: [ArticleListRow] = []
        var lastDay: Date?, unread = 0
        ids.reserveCapacity(entries.count)
        rows.reserveCapacity(entries.count)
        for entry in entries {
            ids.append(entry.id)
            if !entry.isRead { unread += 1 }
            let day = calendar.startOfDay(for: entry.date)
            if lastDay != day {
                rows.append(.day(ArticleDayHeader(day: day, firstEntryID: entry.id)))
                lastDay = day
            }
            rows.append(.article(entry))
        }
        self.ids = ids; self.rows = rows; self.unreadCount = unread
    }
}

enum ArticleListRow: Identifiable, Equatable {
    enum ID: Hashable { case day(String), article(String) }
    case day(ArticleDayHeader), article(Entry)

    var id: ID {
        switch self {
        // An undated article can repeat an earlier day at the end of the list.
        case .day(let header): return .day(header.firstEntryID)
        // Hiding the first article of a day must not replace the other cells.
        case .article(let entry): return .article(entry.id)
        }
    }
}

struct ArticleDayHeader: Equatable {
    let day: Date
    let firstEntryID: String
    var title: String {
        if Calendar.current.isDateInToday(day) { return "今天" }
        if Calendar.current.isDateInYesterday(day) { return "昨天" }
        let parts = Calendar.current.dateComponents([.month, .day], from: day)
        return "\(parts.month ?? 1) 月 \(parts.day ?? 1) 日"
    }
}
