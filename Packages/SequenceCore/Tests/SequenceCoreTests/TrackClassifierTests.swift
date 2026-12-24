import XCTest
@testable import SequenceCore

final class TrackClassifierTests: XCTestCase {
    private let classifier = TrackClassifier()

    func testSpanishAndEnglishCategories() {
        let cases: [(String, TrackCategory)] = [
            // Click
            ("01_Click.wav", .click),
            ("Metrónomo 120bpm.mp3", .click),
            ("Click Track.wav", .click),

            // Guía
            ("02_Guía.wav", .guide),
            ("Guide.mp3", .guide),
            ("Voz Guía.wav", .guide),
            ("Voice Guide.wav", .guide),
            ("MD Cues.wav", .guide),

            // Batería
            ("03_Batería.wav", .drums),
            ("Drums_Full.wav", .drums),
            ("Kick_In.wav", .drums),
            ("Tarola.wav", .drums),

            // Percusión
            ("04_Percusión.wav", .percussion),
            ("Perc.wav", .percussion),
            ("Perc_Shaker.wav", .percussion),
            ("Pandereta.mp3", .percussion),
            ("Congas.wav", .percussion),

            // Loops
            ("05_Loops.wav", .loops),
            ("Drum_Loop_120.wav", .loops),
            ("Loop_Percusión.wav", .loops),
            ("Arpeggio_Seq.wav", .loops),

            // Bajo
            ("06_Bajo.wav", .bass),
            ("Bass.wav", .bass),
            ("Synth_Bass.wav", .bass),
            ("Sub Bass.mp3", .bass),
            ("Bajo_Eléctrico.wav", .bass),

            // Piano
            ("07_Piano.wav", .piano),
            ("Grand Piano.wav", .piano),
            ("Electric_Piano.wav", .piano),
            ("Piano Eléctrico.wav", .piano),
            ("Rhodes.mp3", .piano),

            // Teclas
            ("08_Teclas.wav", .keys),
            ("Keys_Main.wav", .keys),
            ("Synth.wav", .keys),
            ("Synth_Lead_2.wav", .keys),
            ("Organ.wav", .keys),
            ("Órgano_Hammond_B3.wav", .keys),
            ("Sintetizador.mp3", .keys),

            // Guitarras
            ("09_Guitarra_Eléctrica.wav", .guitars),
            ("10_Guitarra_Acústica.wav", .guitars),
            ("EG.wav", .guitars),
            ("EG1_Lead.wav", .guitars),
            ("EG2_Rhythm.wav", .guitars),
            ("AG.wav", .guitars),
            ("AG1_Strum.mp3", .guitars),
            ("Acoustic Guitar.wav", .guitars),

            // Cuerdas
            ("11_Cuerdas.wav", .strings),
            ("Strings_Ensemble.wav", .strings),
            ("Violín_Solo.wav", .strings),
            ("Cello.wav", .strings),

            // Metales
            ("12_Metales.wav", .brass),
            ("Brass_Section.wav", .brass),
            ("Trompeta.wav", .brass),
            ("Saxofón.mp3", .brass),

            // Pads
            ("13_Pads.wav", .pads),
            ("Warm_Pad.wav", .pads),
            ("Atmósfera.wav", .pads),
            ("Shimmer_Swell.wav", .pads),

            // Voces
            ("14_Voces.wav", .vocals),
            ("Coros.wav", .vocals),
            ("BGVS.wav", .vocals),
            ("BGVS_2_Altos.wav", .vocals),
            ("Backing Vocals.mp3", .vocals),
            ("Choir.wav", .vocals),

            // Efectos
            ("15_Efectos.wav", .effects),
            ("FX_Riser.wav", .effects),
            ("Impacto_Transición.wav", .effects),
            ("SFX_Sweep.mp3", .effects),

            // Otros
            ("Pista_Desconocida_99.wav", .other)
        ]

        for (fileName, expected) in cases {
            XCTAssertEqual(
                classifier.classify(fileName: fileName),
                expected,
                "Clasificación inesperada para «\(fileName)»"
            )
        }
    }

    func testDefaultBusMappingMatchesTenOutputLayout() {
        XCTAssertEqual(TrackCategory.click.defaultBusID, .click)
        XCTAssertEqual(TrackCategory.guide.defaultBusID, .guide)
        XCTAssertEqual(TrackCategory.drums.defaultBusID, .drumsAndPercussion)
        XCTAssertEqual(TrackCategory.percussion.defaultBusID, .drumsAndPercussion)
        XCTAssertEqual(TrackCategory.bass.defaultBusID, .bassAndLoops)
        XCTAssertEqual(TrackCategory.loops.defaultBusID, .bassAndLoops)
        XCTAssertEqual(TrackCategory.piano.defaultBusID, .keysPadsAndGuitars)
        XCTAssertEqual(TrackCategory.keys.defaultBusID, .keysPadsAndGuitars)
        XCTAssertEqual(TrackCategory.pads.defaultBusID, .keysPadsAndGuitars)
        XCTAssertEqual(TrackCategory.guitars.defaultBusID, .keysPadsAndGuitars)
        XCTAssertEqual(TrackCategory.vocals.defaultBusID, .vocalsEffectsAndOther)
        XCTAssertEqual(TrackCategory.effects.defaultBusID, .vocalsEffectsAndOther)
        XCTAssertEqual(TrackCategory.strings.defaultBusID, .vocalsEffectsAndOther)
        XCTAssertEqual(TrackCategory.brass.defaultBusID, .vocalsEffectsAndOther)
        XCTAssertEqual(TrackCategory.other.defaultBusID, .vocalsEffectsAndOther)
    }
}
