import Foundation

/// Путь внутри DCIM, разбитый на точные компоненты.
/// Компоненты сравниваются по байтам UTF-8, без нормализации Unicode и регистра.
public struct PathComponents: Hashable, Sendable, Comparable, Codable, CustomStringConvertible {
    public let components: [String]

    public init(_ components: [String], validating: Bool = true) throws {
        if validating {
            for component in components {
                try Self.validate(component: component)
            }
        }
        self.components = components
    }

    public init(validating components: [String]) throws {
        try self.init(components, validating: true)
    }

    /// Внутренний инициализатор для путей, уже прошедших проверку.
    public init(unchecked components: [String]) {
        self.components = components
    }

    public static let root = PathComponents(unchecked: [])

    public static func validate(component: String) throws {
        guard !component.isEmpty else { throw PathError.emptyComponent }
        guard component != ".", component != ".." else { throw PathError.relativeComponent }
        guard !component.contains("/") else { throw PathError.separatorInComponent }
        guard !component.contains("\0") else { throw PathError.nulInComponent }
    }

    public enum PathError: Error, Equatable, CustomStringConvertible {
        case emptyComponent
        case relativeComponent
        case separatorInComponent
        case nulInComponent

        public var description: String {
            switch self {
            case .emptyComponent: return "Пустой компонент пути."
            case .relativeComponent: return "Недопустимый компонент пути."
            case .separatorInComponent: return "Разделитель внутри компонента пути."
            case .nulInComponent: return "Нулевой байт внутри компонента пути."
            }
        }
    }

    public var isRoot: Bool { components.isEmpty }
    public var name: String { components.last ?? "" }
    public var parent: PathComponents? {
        guard !components.isEmpty else { return nil }
        return PathComponents(unchecked: Array(components.dropLast()))
    }

    public var string: String { components.joined(separator: "/") }

    /// Ключ для базы. Имена не могут содержать "/", поэтому разделитель однозначен.
    /// Написание компонентов сохраняется по байтам UTF-8.
    public var storageKey: String {
        components.joined(separator: "/")
    }

    public init(storageKey: String) {
        if storageKey.isEmpty {
            self.components = []
        } else {
            self.components = storageKey.components(separatedBy: "/")
        }
    }

    public func appending(_ name: String) throws -> PathComponents {
        try Self.validate(component: name)
        return PathComponents(unchecked: components + [name])
    }

    public func appending(unchecked name: String) -> PathComponents {
        PathComponents(unchecked: components + [name])
    }

    public func appending(path: PathComponents) -> PathComponents {
        PathComponents(unchecked: components + path.components)
    }

    public func isDescendant(of other: PathComponents) -> Bool {
        guard components.count > other.components.count else { return false }
        return Array(components.prefix(other.components.count)) == other.components
    }

    public func relativePath(from base: PathComponents) -> PathComponents? {
        guard components.count >= base.components.count else { return nil }
        guard Array(components.prefix(base.components.count)) == base.components else { return nil }
        return PathComponents(unchecked: Array(components.dropFirst(base.components.count)))
    }

    public func sanitizedFileName(fallback: String = "Без имени") -> String {
        let candidate = name
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return candidate.isEmpty ? fallback : candidate
    }

    public var description: String { isRoot ? "DCIM" : string }

    public static func < (lhs: PathComponents, rhs: PathComponents) -> Bool {
        let left = lhs.components.map { Array($0.utf8) }
        let right = rhs.components.map { Array($0.utf8) }
        for index in 0..<min(left.count, right.count) {
            if left[index] != right[index] {
                return left[index].lexicographicallyPrecedes(right[index])
            }
        }
        return left.count < right.count
    }
}
