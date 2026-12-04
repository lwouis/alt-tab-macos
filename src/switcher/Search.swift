import Foundation

final class Search {
    static func relevance(for window: Window, query: SearchQuery) -> Double {
        guard !query.isEmpty else { return 0 }
        if window.lastSearchQuery == query.raw { return window.swBestSimilarity }
        let appName = window.application.localizedName ?? ""
        let title = window.title
        let appResult = SearchTestable.tierMatch(query: query, text: appName)
        let titleResult = SearchTestable.tierMatch(query: query, text: title)
        window.swAppMatchSpan = appResult?.span
        window.swTitleMatchSpan = titleResult?.span
        let appScore = Double(appResult?.score ?? 0)
        let titleScore = Double(titleResult?.score ?? 0)
        window.swBestSimilarity = max(appScore * 1.02, titleScore)
        window.lastSearchQuery = query.raw
        return window.swBestSimilarity
    }
}

