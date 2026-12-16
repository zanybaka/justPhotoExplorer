// ADR/019. Добавьте этот файл в target и передайте данные native/designs.json.
// Базовые цвета UKColors работают независимо от этого файла.
import AppKit
import SwiftUI

public struct UKDesign: Sendable {
    private struct Catalog: Decodable {
        let version: Int
        let designs: [String: Record]
    }

    private struct Record: Decodable {
        let label, tone, backdrop, navigationMaterial: String
        let roles: [String: String]
        let palettes: [String: [String: [[String: String]]]]
    }

    public let label, backdrop, tone: String
    public let colors, roles: [String: String]
    public let frostedNavigation: Bool

    /// При неизвестном выборе или повреждённых данных сохраните базовую палитру окна.
    public init?(data: Data, key: String, theme: String, tone: String? = nil, dim: Int = 0) {
        guard let catalog = try? JSONDecoder().decode(Catalog.self, from: data),
              catalog.version == 1, let record = catalog.designs[key],
              !record.label.isEmpty, !record.backdrop.isEmpty,
              ["solid", "frosted"].contains(record.navigationMaterial),
              ["light", "dark"].contains(theme),
              ["neutral", "slate"].contains(tone ?? record.tone),
              let steps = record.palettes[tone ?? record.tone]?[theme],
              steps.count == 5, steps.indices.contains(dim) else { return nil }

        let colors = steps[dim]
        let required = ["text", "text-muted", "accent", "on-accent", "line", "selected", "focus"]
        guard required.allSatisfy({ colors[$0] != nil }),
              ["work", "navigation", "tools", "popup"].allSatisfy({ record.roles[$0] != nil }),
              record.roles.values.allSatisfy({ colors[$0] != nil }),
              colors.values.allSatisfy({ value in
                  value.utf8.count == 7 && value.first == "#" &&
                  value.dropFirst().allSatisfy { $0.isASCII && $0.isHexDigit }
              }) else { return nil }
        self.label = record.label
        self.backdrop = record.backdrop
        self.tone = tone ?? record.tone
        self.roles = record.roles
        self.colors = colors
        self.frostedNavigation = record.navigationMaterial == "frosted"
    }

    /// Принимает имя смыслового цвета или области окна.
    public func nsColor(_ name: String) -> NSColor? {
        guard let hex = colors[roles[name] ?? name],
              let rgb = UInt32(hex.dropFirst(), radix: 16) else { return nil }
        return NSColor(srgbRed: CGFloat(rgb >> 16) / 255,
                       green: CGFloat((rgb >> 8) & 255) / 255,
                       blue: CGFloat(rgb & 255) / 255, alpha: 1)
    }

    public func color(_ name: String) -> Color? {
        nsColor(name).map { Color(nsColor: $0) }
    }

    public func navigationMaterial(reduceTransparency: Bool,
                                   increaseContrast: Bool) -> NSVisualEffectView.Material? {
        frostedNavigation && !reduceTransparency && !increaseContrast ? .sidebar : nil
    }
}
