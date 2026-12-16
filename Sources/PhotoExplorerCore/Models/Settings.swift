import Foundation

public enum CatalogSortField: String, Codable, CaseIterable, Sendable {
    case modified
    case name
    case type
    case size
    case quality
    case copyResult

    public var title: String {
        switch self {
        case .modified: return "Дата изменения"
        case .name: return "Имя"
        case .type: return "Тип"
        case .size: return "Размер"
        case .quality: return "Качество"
        case .copyResult: return "Скопировано"
        }
    }
}

public enum SortDirection: String, Codable, Sendable {
    case ascending
    case descending
}

public struct CatalogSort: Hashable, Codable, Sendable {
    public var field: CatalogSortField
    public var direction: SortDirection

    public init(field: CatalogSortField = .modified, direction: SortDirection = .descending) {
        self.field = field
        self.direction = direction
    }

    public func toggled(for field: CatalogSortField) -> CatalogSort {
        if self.field == field {
            return CatalogSort(field: field, direction: direction == .ascending ? .descending : .ascending)
        }
        return CatalogSort(field: field, direction: field == .name || field == .type ? .ascending : .descending)
    }
}

public struct AppSettings: Codable, Hashable, Sendable {
    public var initialFilter: TypeFilter
    public var sort: CatalogSort
    public var compactRows: Bool
    public var showRecentlyDeleted: Bool
    public var includeLiveVideo: Bool
    public var groupBursts: Bool
    public var hideScreenshots: Bool
    public var makeJPEG: Bool
    public var keepHEIC: Bool
    public var destinationBookmark: Data?
    public var destinationID: String?

    public init(
        initialFilter: TypeFilter = .all,
        sort: CatalogSort = CatalogSort(),
        compactRows: Bool = false,
        showRecentlyDeleted: Bool = false,
        includeLiveVideo: Bool = false,
        groupBursts: Bool = false,
        hideScreenshots: Bool = false,
        makeJPEG: Bool = false,
        keepHEIC: Bool = false,
        destinationBookmark: Data? = nil,
        destinationID: String? = nil
    ) {
        self.initialFilter = initialFilter
        self.sort = sort
        self.compactRows = compactRows
        self.showRecentlyDeleted = showRecentlyDeleted
        self.includeLiveVideo = includeLiveVideo
        self.groupBursts = groupBursts
        self.hideScreenshots = hideScreenshots
        self.makeJPEG = makeJPEG
        self.keepHEIC = keepHEIC
        self.destinationBookmark = destinationBookmark
        self.destinationID = destinationID
    }

    public var jobConfiguration: JobConfiguration {
        JobConfiguration(
            filter: initialFilter,
            showRecentlyDeleted: showRecentlyDeleted,
            includeLiveVideo: includeLiveVideo,
            groupBursts: groupBursts,
            hideScreenshots: hideScreenshots,
            makeJPEG: makeJPEG,
            keepHEIC: makeJPEG && keepHEIC,
            liveMode: includeLiveVideo ? .paired : .photo
        )
    }
}

public final class SettingsStore {
    private let defaults: UserDefaults
    private let key = "justPhotoExplorer.settings.v1"

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public func load() -> AppSettings {
        guard let data = defaults.data(forKey: key),
              let decoded = try? JSONDecoder().decode(AppSettings.self, from: data) else {
            return AppSettings()
        }
        var settings = decoded
        if !settings.makeJPEG { settings.keepHEIC = false }
        return settings
    }

    public func save(_ settings: AppSettings) {
        guard let data = try? JSONEncoder().encode(settings) else { return }
        defaults.set(data, forKey: key)
    }

    public func reset() {
        defaults.removeObject(forKey: key)
    }
}
