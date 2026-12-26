import Foundation

extension Window {
    func search(_ query: SearchQuery) -> WindowMatch {
        WindowMatch(
            app: application.nameSearch.match(query, in: application.localizedName ?? ""),
            title: titleSearch.match(query, in: tracked.title))
    }
}
