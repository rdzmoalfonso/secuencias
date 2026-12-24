import Foundation

/// Categoría funcional de una pista dentro de una secuencia multipista.
public enum TrackCategory: String, Codable, CaseIterable, Sendable, Hashable {
    case click
    case guide
    case drums
    case percussion
    case loops
    case bass
    case piano
    case keys
    case guitars
    case strings
    case brass
    case pads
    case vocals
    case effects
    case other

    /// Nombre visible en español para la interfaz de usuario.
    public var displayNameES: String {
        switch self {
        case .click: return "Click"
        case .guide: return "Guía"
        case .drums: return "Batería"
        case .percussion: return "Percusión"
        case .loops: return "Loops"
        case .bass: return "Bajo"
        case .piano: return "Piano"
        case .keys: return "Teclas"
        case .guitars: return "Guitarras"
        case .strings: return "Cuerdas"
        case .brass: return "Metales"
        case .pads: return "Pads"
        case .vocals: return "Voces"
        case .effects: return "Efectos"
        case .other: return "Otros"
        }
    }

    /// Bus predeterminado asociado según la asignación base de 10 salidas (R4).
    public var defaultBusID: BusID {
        switch self {
        case .click:
            return .click
        case .guide:
            return .guide
        case .drums, .percussion:
            return .drumsAndPercussion
        case .bass, .loops:
            return .bassAndLoops
        case .piano, .keys, .pads, .guitars:
            return .keysPadsAndGuitars
        case .vocals, .effects, .strings, .brass, .other:
            return .vocalsEffectsAndOther
        }
    }

    /// Indica si la pista pertenece a las señales de dirección (click o guía) que permanecen activas durante un fade musical.
    public var isCueSignal: Bool {
        self == .click || self == .guide
    }
}
