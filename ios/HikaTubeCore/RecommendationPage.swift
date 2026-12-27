import Foundation

/// A recommendation page retains its provenance separately from the video list.
/// Unknown metadata stays in the info panel, never in a misleading feed label.
public struct RecommendationPage: Decodable, Sendable {
    public let page: ItemList<Video>
    public let source: String
    public let personalized: Bool
    public let basis: [String]
    public let partial: Bool
    public let notice: String?
    public let emptyReason: String?

    private enum CodingKeys: String, CodingKey {
        case source, personalized, basis, partial, notice, emptyReason
    }

    public init(from decoder: Decoder) throws {
        page = try ItemList<Video>(from: decoder)
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        source = try fields.decode(String.self, forKey: .source)
        personalized = try fields.decodeIfPresent(Bool.self, forKey: .personalized) ?? false
        basis = try fields.decodeIfPresent([String].self, forKey: .basis) ?? []
        partial = try fields.decodeIfPresent(Bool.self, forKey: .partial) ?? false
        notice = try fields.decodeIfPresent(String.self, forKey: .notice)
        emptyReason = try fields.decodeIfPresent(String.self, forKey: .emptyReason)
    }
}
