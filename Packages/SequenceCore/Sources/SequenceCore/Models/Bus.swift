import Foundation

/// Identificador de bus de mezcla predeterminado (base para R4).
public enum BusID: String, Codable, CaseIterable, Sendable, Hashable {
    case click
    case guide
    case drumsAndPercussion
    case bassAndLoops
    case keysPadsAndGuitars
    case vocalsEffectsAndOther

    /// Nombre visible en español del bus.
    public var displayNameES: String {
        switch self {
        case .click:
            return "Click"
        case .guide:
            return "Guía"
        case .drumsAndPercussion:
            return "Batería y percusión"
        case .bassAndLoops:
            return "Bajo y loops"
        case .keysPadsAndGuitars:
            return "Teclas, pads y guitarras"
        case .vocalsEffectsAndOther:
            return "Voces, efectos y demás"
        }
    }

    /// Indica si el bus es mono por defecto (click y guía) o estéreo.
    public var isDefaultStereo: Bool {
        switch self {
        case .click, .guide:
            return false
        case .drumsAndPercussion, .bassAndLoops, .keysPadsAndGuitars, .vocalsEffectsAndOther:
            return true
        }
    }
}
