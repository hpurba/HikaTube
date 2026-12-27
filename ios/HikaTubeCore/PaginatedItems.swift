import Foundation

/// Accumulates visible results while preventing duplicate rows and continuation loops.
public struct PaginatedItems<Item: Identifiable> where Item.ID: Hashable {
    public private(set) var items: [Item] = []
    public private(set) var nextPageToken: String?
    public private(set) var repeatedTokenDetected = false
    private var itemIDs: Set<Item.ID> = []
    private var completedTokens: Set<String> = []

    public init() { }

    public mutating func append(_ newItems: [Item], nextPageToken: String?, requestedToken: String? = nil) {
        for item in newItems where itemIDs.insert(item.id).inserted { items.append(item) }
        if let requestedToken { completedTokens.insert(requestedToken) }
        let next = nextPageToken.flatMap { $0.isEmpty ? nil : $0 }
        if let next, completedTokens.contains(next) {
            self.nextPageToken = nil
            repeatedTokenDetected = true
        } else {
            self.nextPageToken = next
        }
    }
}
