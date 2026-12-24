import Foundation

/// Clasifica automáticamente pistas de audio por su nombre de archivo (español, inglés y abreviaciones).
public struct TrackClassifier: Sendable {
    public init() {}

    /// Detecta la categoría de una pista a partir de su nombre o nombre de archivo.
    public func classify(fileName: String) -> TrackCategory {
        let baseName = URL(fileURLWithPath: fileName).deletingPathExtension().lastPathComponent
        let normalizedTokens = tokenize(baseName)
        guard !normalizedTokens.isEmpty else {
            return .other
        }

        let joinedPhrase = " " + normalizedTokens.joined(separator: " ") + " "

        // Expandir tokens con prefijos alfabéticos (ej. "eg1" -> "eg", "bgvs2" -> "bgvs", "perc1" -> "perc", "fx2" -> "fx").
        var candidateTokens = Set(normalizedTokens)
        for token in normalizedTokens {
            if let alphaPrefix = strippingTrailingDigits(token), alphaPrefix.count >= 2 {
                candidateTokens.insert(alphaPrefix)
            }
        }

        // 1. Frases compuestas prioritarias para señales de dirección (guía y click).
        for (phrase, category) in Self.cuePhraseRules {
            if joinedPhrase.contains(" \(phrase) ") {
                return category
            }
        }

        // 2. Indicadores explícitos de efectos (ej. "Synth Fx", "Drum SFX", "Efectos de Guitarra", "Vocal FX").
        if !candidateTokens.isDisjoint(with: Self.explicitEffectTokens) {
            return .effects
        }

        // 3. Resto de frases compuestas prioritarias para resolver ambigüedades comunes.
        for (phrase, category) in Self.phraseRules {
            if joinedPhrase.contains(" \(phrase) ") {
                return category
            }
        }

        // 4. Coincidencia por palabra clave con prioridad definida.
        for (keywords, category) in Self.tokenRules {
            if !candidateTokens.isDisjoint(with: keywords) {
                return category
            }
        }

        return .other
    }

    // MARK: - Tokenización

    private func tokenize(_ input: String) -> [String] {
        // Insertar separadores en límites camelCase (ej. "ElectricGuitar" -> "Electric Guitar", "VozGuia" -> "Voz Guia").
        var spaced = ""
        spaced.reserveCapacity(input.count + 8)
        let scalars = Array(input.unicodeScalars)
        for i in scalars.indices {
            let current = scalars[i]
            if i > 0 {
                let prev = scalars[i - 1]
                let isLowerToUpper = CharacterSet.lowercaseLetters.contains(prev)
                    && CharacterSet.uppercaseLetters.contains(current)
                let isAcronymBoundary: Bool
                if i + 1 < scalars.count {
                    isAcronymBoundary = CharacterSet.uppercaseLetters.contains(prev)
                        && CharacterSet.uppercaseLetters.contains(current)
                        && CharacterSet.lowercaseLetters.contains(scalars[i + 1])
                } else {
                    isAcronymBoundary = false
                }
                if isLowerToUpper || isAcronymBoundary {
                    spaced.append(" ")
                }
            }
            spaced.unicodeScalars.append(current)
        }

        let folded = spaced.folding(
            options: [.diacriticInsensitive, .caseInsensitive],
            locale: Locale(identifier: "en_US_POSIX")
        )

        return folded
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
    }

    private func strippingTrailingDigits(_ token: String) -> String? {
        guard let last = token.last, last.isNumber else { return nil }
        let trimmed = token.reversed().drop(while: { $0.isNumber }).reversed()
        let result = String(trimmed)
        return result.isEmpty ? nil : result
    }

    // MARK: - Reglas de clasificación

    private static let cuePhraseRules: [(String, TrackCategory)] = [
        // Guía compuesta (antes que voces o click)
        ("voz guia", .guide),
        ("voice guide", .guide),
        ("vocal guide", .guide),
        ("guia vocal", .guide),
        ("guide track", .guide),
        ("pista guia", .guide),
        ("music director", .guide),
        ("director musical", .guide),

        // Click compuesto
        ("click track", .click),
        ("pista click", .click)
    ]

    /// Tokens explícitos de efectos que prevalecen sobre el instrumento fuente (p. ej. "Synth Fx", "Guitar FX", "Efectos Vocales").
    private static let explicitEffectTokens: Set<String> = [
        "fx", "sfx", "efx", "effect", "effects", "efecto", "efectos"
    ]

    private static let phraseRules: [(String, TrackCategory)] = [
        // Bajo compuesto (antes que synth / electric / acoustic)
        ("synth bass", .bass),
        ("sub bass", .bass),
        ("bass synth", .bass),
        ("bajo synth", .bass),
        ("bajo sinte", .bass),
        ("electric bass", .bass),
        ("bajo electrico", .bass),
        ("acoustic bass", .bass),
        ("bajo acustico", .bass),
        ("upright bass", .bass),
        ("bass guitar", .bass),

        // Piano compuesto (antes que electric / acoustic)
        ("electric piano", .piano),
        ("piano electrico", .piano),
        ("grand piano", .piano),
        ("piano de cola", .piano),
        ("upright piano", .piano),
        ("acoustic piano", .piano),
        ("piano acustico", .piano),
        ("rhodes piano", .piano),

        // Loops compuestos (antes que batería / percusión / synth)
        ("drum loop", .loops),
        ("drums loop", .loops),
        ("perc loop", .loops),
        ("percussion loop", .loops),
        ("bateria loop", .loops),
        ("loop bateria", .loops),
        ("loop percusion", .loops),
        ("synth loop", .loops),

        // Guitarras compuestas
        ("electric guitar", .guitars),
        ("guitarra electrica", .guitars),
        ("acoustic guitar", .guitars),
        ("guitarra acustica", .guitars),
        ("el guitar", .guitars),
        ("ac guitar", .guitars),
        ("el gtr", .guitars),
        ("ac gtr", .guitars),
        ("lead guitar", .guitars),
        ("rhythm guitar", .guitars),

        // Voces compuestas
        ("lead vocal", .vocals),
        ("lead vocals", .vocals),
        ("backing vocal", .vocals),
        ("backing vocals", .vocals),
        ("background vocal", .vocals),
        ("background vocals", .vocals),
        ("voz principal", .vocals),
        ("segunda voz", .vocals),

        // Teclas compuestas
        ("hammond b3", .keys),
        ("organ b3", .keys),
        ("b3 organ", .keys),
        ("pipe organ", .keys),
        ("lead synth", .keys),

        // Pads compuestos
        ("warm pad", .pads),
        ("ambient pad", .pads),
        ("shimmer pad", .pads),

        // Efectos compuestos
        ("sound fx", .effects),
        ("sound effects", .effects),
        ("efectos de sonido", .effects),
        ("efecto de sonido", .effects)
    ]

    private static let tokenRules: [(Set<String>, TrackCategory)] = [
        (["click", "clik", "clk", "metronome", "metronomo"], .click),
        (["guide", "guia", "cue", "cues", "md", "director", "talkback"], .guide),
        (["loop", "loops", "groove", "grooves", "beat", "beats", "arp", "arps", "arpeggio", "arpegio", "seq", "sequence", "secuencia", "prog", "programming", "programacion"], .loops),
        (["bass", "bajo", "bajos", "sub", "subbass", "808", "moog"], .bass),
        (["piano", "pianos", "pno", "grand", "rhodes", "wurli", "wurlitzer", "ep", "epiano", "clav", "clavinet"], .piano),
        (["pad", "pads", "atmosphere", "atmosfera", "ambient", "ambiente", "drone", "drones", "shimmer", "swell", "swells", "texture", "textura", "wash"], .pads),
        (["guitar", "guitars", "guitarra", "guitarras", "gtr", "gtrs", "eg", "egs", "ag", "ags", "electric", "electrica", "acoustic", "acustica", "nylon", "ukulele", "ukelele", "banjo", "mandolin", "mandolina", "slide"], .guitars),
        (["perc", "percs", "percussion", "percusion", "shaker", "shakers", "tambourine", "tamb", "pandereta", "pandero", "conga", "congas", "bongo", "bongos", "timbal", "timbales", "cajon", "clap", "claps", "palmas", "cabasa", "guiro", "cowbell", "campana", "triangulo", "triangle", "maracas", "djembe"], .percussion),
        (["drum", "drums", "bateria", "bat", "kit", "kick", "bombo", "snare", "tarola", "caja", "hihat", "hat", "hats", "hh", "overhead", "overheads", "oh", "tom", "toms", "cymbal", "cymbals", "platillo", "platillos", "ride", "crash", "room"], .drums),
        (["keys", "key", "teclas", "teclado", "teclados", "kbd", "kbds", "keyboard", "keyboards", "synth", "synths", "sintetizador", "sinte", "organ", "organo", "hammond", "b3", "bell", "bells", "campanas", "celesta", "marimba", "accordion", "acordeon", "kalimba", "glock", "glockenspiel"], .keys),
        (["strings", "string", "cuerdas", "cuerda", "str", "violin", "violines", "viola", "violas", "cello", "cellos", "violoncello", "contrabajo", "orchestra", "orquesta", "orch", "harp", "arpa"], .strings),
        (["brass", "metales", "horn", "horns", "trumpet", "trumpets", "trompeta", "trompetas", "trombone", "trombones", "trombon", "sax", "saxo", "saxofon", "saxophone", "flute", "flauta", "woodwinds", "vientos", "tuba"], .brass),
        (["vocals", "vocal", "voces", "voz", "vox", "bgv", "bgvs", "coro", "coros", "choir", "chorus", "harmony", "harmonies", "armonia", "armonias", "backing", "soprano", "alto", "altos", "tenor", "tenores", "baritone", "baritono", "singer", "cantante"], .vocals),
        (["effects", "effect", "efectos", "efecto", "fx", "sfx", "efx", "riser", "risers", "impact", "impacts", "impacto", "sweep", "sweeps", "transition", "transicion", "reverse", "whoosh", "boom", "noise", "foley", "subdrop", "drop"], .effects)
    ]
}
