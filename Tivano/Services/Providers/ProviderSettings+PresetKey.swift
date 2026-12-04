import Foundation

extension ProviderSettings {
    func presetAPIKey(_ preset: BuiltInPresetKind) -> String {
        let matches = byokEndpoints.filter { $0.presetKind == preset || $0.id == preset.rawValue }
        let endpoint = matches.first(where: \.isEnabled)
            ?? matches.first
            ?? BYOKCatalog.defaultEndpoints().first { $0.presetKind == preset || $0.id == preset.rawValue }
            ?? BYOKCatalog.endpointTemplates().first { $0.presetKind == preset || $0.id == preset.rawValue }
        guard var endpoint else { return "" }
        if endpoint.presetKind == nil {
            endpoint.presetKind = preset
        }
        return byokAPIKey(for: endpoint).trimmed
    }
}
