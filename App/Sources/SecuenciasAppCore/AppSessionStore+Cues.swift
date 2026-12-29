import Foundation
import SequenceCore

/// Estado calculado en vivo para mostrar la indicación actual y siguiente con compases o segundos restantes (E).
public struct LiveCueDisplayState: Equatable, Sendable {
    public let currentCueLabel: String?
    public let currentCueIsMissingAudio: Bool
    public let nextCueLabel: String?
    public let nextCueIsMissingAudio: Bool
    public let countdownText: String?

    public static let empty = LiveCueDisplayState(
        currentCueLabel: nil,
        currentCueIsMissingAudio: false,
        nextCueLabel: nil,
        nextCueIsMissingAudio: false,
        countdownText: nil
    )
}

/// Extensión de `AppSessionStore` para gestión completa de indicaciones, conteos, pulso,
/// generación atómica fuera del hilo principal, deshacer/rehacer y voces personalizadas (A–E).
@MainActor
public extension AppSessionStore {

    // MARK: - Propiedades auxiliares de consola y deshacer

    var canUndoCues: Bool { !cueUndoStack.isEmpty }
    var canRedoCues: Bool { !cueRedoStack.isEmpty }

    /// Lista completa de pistas para la consola en orden de presentación unificado
    /// (Guías importadas -> Indicaciones -> Clicks -> resto en orden original),
    /// incluyendo siempre el canal «Indicaciones» (D4 / F).
    /// No altera `Song.tracks`, `activeTracks` ni el orden del motor.
    var consoleTracksIncludingCues: [Track] {
        let base = !activeTracks.isEmpty ? activeTracks : (currentSong?.tracks ?? [])
        guard let song = currentSong else { return base }
        let cueID = CueTrackSupport.trackID(forSongID: song.id)
        let tracksWithCue: [Track]
        if base.contains(where: { $0.id == cueID }) {
            tracksWithCue = base
        } else {
            let mixState = activeCueDocument?.mixState ?? workspace.cues.document(for: song.id).mixState
            tracksWithCue = base + [CueTrackSupport.makeTrack(for: song, mixState: mixState)]
        }
        return CueTrackSupport.orderedForConsolePresentation(tracksWithCue, songID: song.id)
    }

    /// Devuelve el nombre visible de una indicación.
    func cueDisplayName(for cue: CueEvent) -> String {
        workspace.cues.displayName(for: cue, universalPack: universalCuePack)
    }

    /// Indica si una indicación personalizada no tiene grabación todavía («Falta grabar», C3).
    func isCueMissingRecording(_ cue: CueEvent) -> Bool {
        guard case .custom(let phraseID) = cue.phrase else { return false }
        guard let phrase = voiceLibrary.customPhrase(id: phraseID) else { return true }
        return !phrase.isRecorded
    }

    /// Indica si la pista de indicaciones de una canción quedó vieja (C2).
    func isCueTrackStale(for song: Song) -> Bool {
        if workspace.cues.isSongCueReadOnly(for: song.id) {
            return false
        }
        let doc = (song.id == activeCueDocument?.songID ? activeCueDocument : nil)
            ?? workspace.cues.document(for: song.id)
        return CueTrackRenderer.isTrackStale(
            for: song,
            document: doc,
            cueStore: workspace.cues,
            universalPack: universalCuePack
        )
    }

    /// Recarga el paquete de audios universales desde disco (detecta cambios sin tocar código, C2)
    /// y regenera la pista actual si estamos detenidos y fuera del Modo en vivo.
    func reloadUniversalCuePack(from directoryURL: URL? = nil) async {
        let targetDir = directoryURL ?? universalCuePack?.directoryURL ?? UniversalCuePack.defaultResourceDirectoryURL()
        if let targetDir {
            universalCuePack = try? UniversalCuePack.load(from: targetDir)
        }
        syncCueStateForCurrentSong(resetUndo: false)
        await regenerateCurrentCueTrackIfStaleWhenStopped()
    }

    /// Sincroniza el documento de indicaciones y su plan de avisos con `currentSong`.
    func syncCueStateForCurrentSong(resetUndo: Bool) {
        voiceLibrary = workspace.cues.currentVoiceLibrary()
        guard let song = currentSong else {
            activeCueDocument = nil
            activeCuePlan = nil
            selectedCueID = nil
            syncCueStorageAlerts(for: nil)
            if resetUndo {
                cueUndoStack.removeAll()
                cueRedoStack.removeAll()
            }
            return
        }
        let doc = workspace.cues.document(for: song.id)
        activeCueDocument = doc
        activeCuePlan = CueSchedulePlanner.buildPlan(
            for: song,
            document: doc,
            cueStore: workspace.cues,
            universalPack: universalCuePack
        )
        syncCueStorageAlerts(for: song)
        if resetUndo {
            cueUndoStack.removeAll()
            cueRedoStack.removeAll()
            selectedCueID = nil
        }
    }

    /// Publica en `alerts` cualquier aviso de archivo dañado, versión futura o error de lectura
    /// en `Cues/<id>.json` o `Voices/library.json`, incluyendo el título de la canción y la ruta de respaldo.
    func syncCueStorageAlerts(for song: Song?) {
        var messages: [String] = []
        var hasCritical = false
        var title = "Aviso en archivos de indicaciones o voces"

        if let voiceIssue = workspace.cues.voiceLibraryIssue() {
            messages.append(voiceIssue.formattedMessageES())
            switch voiceIssue.kind {
            case .damaged:
                hasCritical = true
                title = "Biblioteca de voces dañada (copia conservada)"
            case .futureSchemaVersion:
                title = "Biblioteca de voces en modo solo lectura"
            case .unreadable:
                hasCritical = true
                title = "Error al leer biblioteca de voces"
            }
        }

        if let song, let songIssue = workspace.cues.songCueIssue(for: song.id) {
            messages.append(songIssue.formattedMessageES(songTitle: song.title))
            switch songIssue.kind {
            case .damaged:
                hasCritical = true
                title = "Indicaciones dañadas en «\(song.title)» (copia conservada)"
            case .futureSchemaVersion:
                title = "Indicaciones en solo lectura («\(song.title)»)"
            case .unreadable:
                hasCritical = true
                title = "Error al leer indicaciones de «\(song.title)»"
            }
        }

        if !messages.isEmpty {
            upsertAlert(
                OperationalAlert(
                    kind: .cueWarning,
                    severity: hasCritical ? .critical : .warning,
                    title: title,
                    message: messages.joined(separator: " "),
                    isDismissible: true
                )
            )
        }
    }

    /// Devuelve el reporte de canciones del setlist activo que tienen indicaciones «Falta grabar» (C3).
    func missingRecordingsInActiveSetlist() -> [(songTitle: String, phraseNames: [String])] {
        guard let setlist = activeSetlist else { return [] }
        var seenSongIDs = Set<UUID>()
        var setlistSongs: [Song] = []
        for item in setlist.items {
            if seenSongIDs.insert(item.songID).inserted, let s = song(for: item.songID) {
                setlistSongs.append(s)
            }
        }
        return workspace.cues.missingRecordingsReport(for: setlistSongs)
    }

    /// Confirma entrar al Modo en vivo después del aviso de «Falta grabar» (C3).
    func confirmEnterLiveModeWithMissingRecordings() async {
        pendingLiveModeMissingRecordings = nil
        await setLiveMode(true)
    }

    // MARK: - Edición de indicaciones (A1–A5, D1–D3)

    /// Agrega una indicación en la posición actual (detenida o sonando, fuera del Modo en vivo) (A1).
    @discardableResult
    func addCueAtCurrentPosition(
        phrase: CuePhraseSource,
        leadIn: CueLeadIn = .defaultOneBar,
        countIn: CueCountIn = .none,
        note: String? = nil
    ) async -> CueEvent? {
        guard let song = currentSong else { return nil }
        let currentFrame = playbackPosition.currentFrame
        return await addCue(
            atFrame: currentFrame,
            phrase: phrase,
            leadIn: leadIn,
            countIn: countIn,
            note: note,
            in: song
        )
    }

    @discardableResult
    func addCue(
        atFrame rawFrame: Int64,
        phrase: CuePhraseSource,
        leadIn: CueLeadIn = .defaultOneBar,
        countIn: CueCountIn = .none,
        note: String? = nil,
        snapToBeat: Bool = true,
        in targetSong: Song? = nil
    ) async -> CueEvent? {
        guard ensureEditingAllowed(action: "agregar indicaciones") else { return nil }
        guard let song = targetSong ?? currentSong else { return nil }

        // Sin pulso, el conteo iría a un tempo supuesto: leer antes el click y caer en su golpe más cercano.
        let hasNewPulse = await detectPulseIfMissing(for: song)
        var doc = (song.id == activeCueDocument?.songID ? activeCueDocument : nil)
            ?? workspace.cues.document(for: song.id)
        let resolver = BeatTimelineResolver(song: song, beatGrid: doc.beatGrid)
        let snapped = snapToBeat || hasNewPulse ? resolver.snapIfEnabled(rawFrame) : max(0, min(song.durationFrames, rawFrame))
        warnIfCountHasNoPulse(countIn, resolver: resolver)

        let newCue = CueEvent(
            targetFrame: snapped,
            phrase: phrase,
            leadIn: leadIn,
            countIn: countIn,
            note: note
        )

        if song.id == currentSong?.id {
            pushUndoSnapshot(doc.cues)
        }
        doc.cues.append(newCue)
        await commitCueDocumentEdit(doc, for: song, selectCueID: newCue.id)
        return newCue
    }

    func updateCue(_ updatedCue: CueEvent) async {
        guard ensureEditingAllowed(action: "editar indicaciones") else { return }
        guard let song = currentSong else { return }
        var doc = activeCueDocument ?? workspace.cues.document(for: song.id)
        guard let idx = doc.cues.firstIndex(where: { $0.id == updatedCue.id }) else { return }

        pushUndoSnapshot(doc.cues)
        var normalized = updatedCue
        normalized.targetFrame = max(0, min(song.durationFrames, normalized.targetFrame))
        doc.cues[idx] = normalized
        await commitCueDocumentEdit(doc, for: song, selectCueID: normalized.id)
    }

    /// Punto donde quedaría una indicación nueva puesta en `rawFrame` (con el ajuste al pulso si aplica).
    func snappedCueFrame(_ rawFrame: Int64) -> Int64 {
        guard let song = currentSong else { return rawFrame }
        let grid = activeCueDocument?.beatGrid ?? workspace.cues.document(for: song.id).beatGrid
        return BeatTimelineResolver(song: song, beatGrid: grid).snapIfEnabled(rawFrame)
    }

    func moveCue(id: UUID, toFrame rawFrame: Int64, snapToBeat: Bool = true) async {
        guard ensureEditingAllowed(action: "mover indicaciones") else { return }
        guard let song = currentSong else { return }
        var doc = activeCueDocument ?? workspace.cues.document(for: song.id)
        guard let idx = doc.cues.firstIndex(where: { $0.id == id }) else { return }

        let resolver = BeatTimelineResolver(song: song, beatGrid: doc.beatGrid)
        let snapped = snapToBeat ? resolver.snapIfEnabled(rawFrame) : max(0, min(song.durationFrames, rawFrame))
        guard doc.cues[idx].targetFrame != snapped else { return }

        pushUndoSnapshot(doc.cues)
        doc.cues[idx].targetFrame = snapped
        await commitCueDocumentEdit(doc, for: song, selectCueID: id)
    }

    /// Lleva la canción al punto de la indicación (respetando inicio y final) y abre «Editar indicación».
    /// Si está sonando, sigue sonando desde ahí.
    func goToCueAndEdit(id: UUID) async {
        guard ensureEditingAllowed(action: "editar indicaciones"),
              let song = currentSong,
              let cue = activeCueDocument?.cues.first(where: { $0.id == id }) else { return }
        selectedCueID = cue.id
        editingCueEvent = cue
        await seek(toFrame: max(song.trimStartFrame, min(song.trimEndFrame, cue.targetFrame)))
    }

    func copyCue(id: UUID) {
        guard ensureEditingAllowed(action: "copiar indicaciones") else { return }
        guard let cue = activeCueDocument?.cues.first(where: { $0.id == id }) else { return }
        copiedCueEvent = cue
    }

    @discardableResult
    func pasteCopiedCueAtCurrentPosition() async -> CueEvent? {
        guard ensureEditingAllowed(action: "pegar indicaciones") else { return nil }
        guard let copied = copiedCueEvent else { return nil }
        return await addCueAtCurrentPosition(
            phrase: copied.phrase,
            leadIn: copied.leadIn,
            countIn: copied.countIn,
            note: copied.note
        )
    }

    @discardableResult
    func duplicateCue(id: UUID) async -> CueEvent? {
        guard ensureEditingAllowed(action: "duplicar indicaciones") else { return nil }
        guard let song = currentSong,
              let doc = activeCueDocument,
              let original = doc.cues.first(where: { $0.id == id }) else { return nil }

        let resolver = BeatTimelineResolver(song: song, beatGrid: doc.beatGrid)
        let bpb = Double(resolver.beatsPerBar(at: original.targetFrame))
        let nextBarFrame = min(song.durationFrames, resolver.frameByOffsettingBeats(from: original.targetFrame, deltaBeats: bpb))
        let target = nextBarFrame > original.targetFrame
            ? nextBarFrame
            : min(song.durationFrames, original.targetFrame + Int64(LibraryAudioFormat.sampleRate))
        return await addCue(
            atFrame: target,
            phrase: original.phrase,
            leadIn: original.leadIn,
            countIn: original.countIn,
            note: original.note,
            in: song
        )
    }

    func deleteCue(id: UUID) async {
        guard ensureEditingAllowed(action: "borrar indicaciones") else { return }
        guard let song = currentSong else { return }
        var doc = activeCueDocument ?? workspace.cues.document(for: song.id)
        guard let idx = doc.cues.firstIndex(where: { $0.id == id }) else { return }

        pushUndoSnapshot(doc.cues)
        doc.cues.remove(at: idx)
        if selectedCueID == id { selectedCueID = nil }
        if editingCueEvent?.id == id { editingCueEvent = nil }
        await commitCueDocumentEdit(doc, for: song, selectCueID: nil)
    }

    /// Aplica la anticipación sugerida cuando una indicación no cabía antes de la muestra 0 (A5).
    func applySuggestedLeadIn(_ suggested: CueLeadIn, forCueID cueID: UUID) async {
        guard let doc = activeCueDocument,
              var cue = doc.cues.first(where: { $0.id == cueID }) else { return }
        cue.leadIn = suggested
        if case .bars(let b) = suggested, b < 1.0, cue.countIn != .none {
            cue.countIn = .none
        } else if case .beats(let bt) = suggested, bt <= 0, cue.countIn != .none {
            cue.countIn = .none
        }
        await updateCue(cue)
    }

    func undoCues() async {
        guard ensureEditingAllowed(action: "deshacer cambios en indicaciones") else { return }
        guard let song = currentSong, let previous = cueUndoStack.popLast() else { return }
        var doc = activeCueDocument ?? workspace.cues.document(for: song.id)
        cueRedoStack.append(doc.cues)
        doc.cues = previous
        await commitCueDocumentEdit(doc, for: song, selectCueID: nil)
    }

    func redoCues() async {
        guard ensureEditingAllowed(action: "rehacer cambios en indicaciones") else { return }
        guard let song = currentSong, let next = cueRedoStack.popLast() else { return }
        var doc = activeCueDocument ?? workspace.cues.document(for: song.id)
        cueUndoStack.append(doc.cues)
        doc.cues = next
        await commitCueDocumentEdit(doc, for: song, selectCueID: nil)
    }

    private func pushUndoSnapshot(_ snapshot: [CueEvent]) {
        cueUndoStack.append(snapshot)
        if cueUndoStack.count > 50 {
            cueUndoStack.removeFirst()
        }
        cueRedoStack.removeAll()
    }

    // MARK: - Pulso y detección de click (B1–B3)

    /// Lee el click por su cuenta la primera vez que hace falta, para que voces y conteos sigan su tempo.
    /// Las indicaciones que ya existían se mueven al golpe más cercano. No toca un pulso ya detectado o puesto a mano.
    @discardableResult
    func detectPulseIfMissing(for song: Song) async -> Bool {
        guard !isLiveModeActive, !workspace.cues.isSongCueReadOnly(for: song.id),
              workspace.cues.document(for: song.id).beatGrid.source == .disabled,
              !songIDsWithUnreadableClick.contains(song.id),
              let clickTrack = song.tracks.first(where: { $0.category == .click }) else { return false }
        let grid = try? await ClickPulseDetector.analyzeClickTrackAsync(
            at: workspace.library.audioURL(for: clickTrack),
            clickTrackID: clickTrack.id,
            timeSignature: song.timeSignature,
            tempoBPM: song.tempoBPM
        )
        guard let grid, grid.isReliableDetection else {
            songIDsWithUnreadableClick.insert(song.id)
            return false
        }
        // Mientras se leía pudo cambiar el documento o entrar el Modo en vivo.
        var doc = workspace.cues.document(for: song.id)
        guard !isLiveModeActive, doc.beatGrid.source == .disabled else { return false }
        doc.beatGrid = grid
        let resolver = BeatTimelineResolver(song: song, beatGrid: grid)
        for i in doc.cues.indices { doc.cues[i].targetFrame = resolver.snapIfEnabled(doc.cues[i].targetFrame) }
        guard let saved = try? workspace.cues.saveDocument(doc) else { return false }
        if activeCueDocument?.songID == song.id { activeCueDocument = saved }
        return true
    }

    private func warnIfCountHasNoPulse(_ countIn: CueCountIn, resolver: BeatTimelineResolver) {
        guard countIn.barCount > 0, resolver.effectiveBeatFrames.count < 2 else { return }
        let bpm = Int((resolver.fallbackTempoBPM ?? 120).rounded())
        upsertAlert(
            OperationalAlert(
                kind: .cueWarning,
                severity: .warning,
                title: "El conteo no sigue un click",
                message: "No se pudo leer el pulso de esta canción y se cuenta a \(bpm) BPM. Abre «Pulso» y pon el tempo y el primer tiempo.",
                isDismissible: true
            )
        )
    }

    /// Adelanta (negativo) o atrasa (positivo) una voz en todas las canciones que la usan.
    func setVoiceTimingAdjustment(for phrase: CuePhraseSource, milliseconds: Double) async {
        guard ensureEditingAllowed(action: "ajustar el tiempo de una voz") else { return }
        do {
            try workspace.cues.setTimingAdjustment(for: phrase, milliseconds: milliseconds)
            syncCueStateForCurrentSong(resetUndo: false)
            if let song = currentSong, isCueTrackStale(for: song) { scheduleCueTrackRender(for: song) }
        } catch {
            presentErrorAlert(kind: .cueRenderError, title: "No se pudo ajustar la voz", error: error)
        }
    }

    /// Voz sobre cuatro golpes de click, al tempo de la canción: la palabra debe caer en el tercero.
    func voiceOverClick(for phrase: CuePhraseSource) -> [Float]? {
        guard let asset = workspace.cues.resolveVoiceAsset(for: phrase, universalPack: universalCuePack),
              let url = asset.audioURL, let voice = try? CueAudioIO.readMonoFloat48k(from: url) else { return nil }
        let rate = LibraryAudioFormat.sampleRate
        let grid = activeCueDocument?.beatGrid ?? .empty
        let bpm = currentSong.flatMap { BeatTimelineResolver(song: $0, beatGrid: grid).localBPM(at: $0.durationFrames / 2) } ?? 90
        let beat = Int(rate * 60 / max(40, min(200, bpm)))
        let lead = Int(rate / 2)
        let start = max(0, lead + 2 * beat - Int((asset.golpeMs * rate / 1_000).rounded()))
        var mix = [Float](repeating: 0, count: max(lead + 4 * beat, start + voice.count))
        let gain = CueAudioIO.normalizationGain(for: voice)
        for i in voice.indices { mix[start + i] += voice[i] * gain * 0.8 }
        for hit in 0..<4 {
            for i in 0..<1_440 {
                mix[lead + hit * beat + i] += 0.35 * exp(-Float(i) / 300) * Float(sin(2 * Double.pi * 1_500 * Double(i) / rate))
            }
        }
        return mix.map { max(-1, min(1, $0)) }
    }

    /// Analiza la pista de click de la canción actual fuera del hilo principal y guarda el resultado (B1).
    func analyzeClickPulseForCurrentSong() async {
        guard ensureEditingAllowed(action: "analizar el pulso del click") else { return }
        guard let song = currentSong else { return }
        guard let clickTrack = song.tracks.first(where: { $0.category == .click }) else {
            upsertAlert(
                OperationalAlert(
                    kind: .cueWarning,
                    severity: .info,
                    title: "Esta canción no tiene pista de Click",
                    message: "Puedes indicar el tempo y el primer pulso a mano en el panel de Pulso.",
                    isDismissible: true
                )
            )
            return
        }

        isAnalyzingClickPulse = true
        defer { isAnalyzingClickPulse = false }

        let clickURL = workspace.library.audioURL(for: clickTrack)
        do {
            let detectedGrid = try await ClickPulseDetector.analyzeClickTrackAsync(
                at: clickURL,
                clickTrackID: clickTrack.id,
                timeSignature: song.timeSignature,
                tempoBPM: song.tempoBPM
            )
            var doc = activeCueDocument ?? workspace.cues.document(for: song.id)
            doc.beatGrid = detectedGrid
            let saved = try workspace.cues.saveDocument(doc)
            if currentSong?.id == song.id {
                activeCueDocument = saved
                activeCuePlan = CueSchedulePlanner.buildPlan(
                    for: song,
                    document: saved,
                    cueStore: workspace.cues,
                    universalPack: universalCuePack
                )
                if !saved.cues.isEmpty {
                    scheduleCueTrackRender(for: song)
                }
            }
        } catch {
            presentErrorAlert(kind: .cueRenderError, title: "No se pudo analizar el pulso del click", error: error)
        }
    }

    func setClickSubdivisionMode(_ mode: ClickSubdivisionMode) async {
        guard ensureEditingAllowed(action: "cambiar la subdivisión del click") else { return }
        guard let song = currentSong else { return }
        var doc = activeCueDocument ?? workspace.cues.document(for: song.id)
        doc.beatGrid = ClickPulseDetector.applyingSubdivision(mode, to: doc.beatGrid)
        await commitCueDocumentEdit(doc, for: song, selectCueID: selectedCueID)
    }

    /// Marca un golpe (o la posición actual) como tiempo «1» del compás (B2). Permite añadir más «1» si cambia el compás.
    func confirmDownbeatMarker(at rawFrame: Int64? = nil, timeSignature: TimeSignature? = nil) async {
        guard ensureEditingAllowed(action: "marcar el tiempo 1 del compás") else { return }
        guard let song = currentSong else { return }
        var doc = activeCueDocument ?? workspace.cues.document(for: song.id)
        let targetRaw = rawFrame ?? playbackPosition.currentFrame
        let resolver = BeatTimelineResolver(song: song, beatGrid: doc.beatGrid)
        let snapped = resolver.nearestBeatFrame(to: targetRaw) ?? max(0, min(song.durationFrames, targetRaw))

        // Reemplazar si ya hay un marcador «1» muy cerca (< 50 ms), de lo contrario agregar otro «1» más adelante.
        let tolerance: Int64 = Int64(0.05 * LibraryAudioFormat.sampleRate)
        if let existingIdx = doc.beatGrid.downbeatMarkers.firstIndex(where: { abs($0.frame - snapped) <= tolerance }) {
            doc.beatGrid.downbeatMarkers[existingIdx].frame = snapped
            doc.beatGrid.downbeatMarkers[existingIdx].timeSignature = timeSignature
        } else {
            doc.beatGrid.downbeatMarkers.append(DownbeatMarker(frame: snapped, timeSignature: timeSignature))
            doc.beatGrid.downbeatMarkers.sort { $0.frame < $1.frame }
        }
        await commitCueDocumentEdit(doc, for: song, selectCueID: selectedCueID)
    }

    func removeDownbeatMarker(id: UUID) async {
        guard ensureEditingAllowed(action: "quitar una marca de compás") else { return }
        guard let song = currentSong else { return }
        var doc = activeCueDocument ?? workspace.cues.document(for: song.id)
        doc.beatGrid.downbeatMarkers.removeAll { $0.id == id }
        await commitCueDocumentEdit(doc, for: song, selectCueID: selectedCueID)
    }

    /// Configura tempo y primer pulso a mano (B3).
    func setManualBeatGrid(tempoBPM: Double, firstBeatFrame: Int64, snapEnabled: Bool = true) async {
        guard ensureEditingAllowed(action: "ajustar el pulso manual") else { return }
        guard let song = currentSong else { return }
        var doc = activeCueDocument ?? workspace.cues.document(for: song.id)
        doc.beatGrid = ClickPulseDetector.makeManualBeatGrid(
            tempoBPM: tempoBPM,
            firstBeatFrame: firstBeatFrame,
            durationFrames: song.durationFrames,
            confirmFirstBeatAsDownbeat: true,
            timeSignature: song.timeSignature,
            snapToBeatEnabled: snapEnabled
        )
        await commitCueDocumentEdit(doc, for: song, selectCueID: selectedCueID)
    }

    func setSnapToBeatEnabled(_ enabled: Bool) async {
        guard ensureEditingAllowed(action: "cambiar el ajuste al pulso") else { return }
        guard let song = currentSong else { return }
        var doc = activeCueDocument ?? workspace.cues.document(for: song.id)
        doc.beatGrid.snapToBeatEnabled = enabled
        do {
            let saved = try workspace.cues.saveDocument(doc)
            activeCueDocument = saved
        } catch {
            presentErrorAlert(kind: .cueRenderError, title: "No se pudo guardar el ajuste al pulso", error: error)
        }
    }

    // MARK: - Voces personalizadas y reemplazos universales (C3–C6)

    @discardableResult
    func createCustomCuePhrase(name: String) -> CustomCuePhrase? {
        guard ensureEditingAllowed(action: "crear indicaciones personalizadas") else { return nil }
        do {
            let created = try workspace.cues.createCustomPhrase(name: name)
            voiceLibrary = workspace.cues.currentVoiceLibrary()
            return created
        } catch {
            presentErrorAlert(kind: .cueRenderError, title: "No se pudo crear la indicación", error: error)
            return nil
        }
    }

    @discardableResult
    func saveCustomPhraseRecording(phraseID: UUID, samples48kMono: [Float], golpeMs: Double? = nil) async -> Bool {
        guard ensureEditingAllowed(action: "guardar grabaciones de indicaciones") else { return false }
        do {
            _ = try workspace.cues.saveCustomPhraseAudio(
                phraseID: phraseID,
                samples48kMono: samples48kMono,
                golpeMs: golpeMs
            )
            voiceLibrary = workspace.cues.currentVoiceLibrary()
            syncCueStateForCurrentSong(resetUndo: false)
            await regenerateCurrentCueTrackIfStaleWhenStopped()
            return true
        } catch {
            presentErrorAlert(kind: .cueRenderError, title: "No se pudo guardar la grabación", error: error)
            return false
        }
    }

    @discardableResult
    func renameCustomPhrase(id: UUID, to newName: String) async -> Bool {
        guard ensureEditingAllowed(action: "cambiar el nombre de una indicación") else { return false }
        do {
            _ = try workspace.cues.renameCustomPhrase(id: id, newName: newName)
            syncCueStateForCurrentSong(resetUndo: false)
            return true
        } catch {
            presentErrorAlert(kind: .cueRenderError, title: "No se pudo cambiar el nombre", error: error)
            return false
        }
    }

    private func songsUsingCustomPhrase(_ id: UUID) -> [Song] {
        songs.filter { song in
            workspace.cues.document(for: song.id).cues.contains { $0.phrase == .custom(phraseID: id) }
        }
    }

    func songTitlesUsingCustomPhrase(_ id: UUID) -> [String] {
        songsUsingCustomPhrase(id).map(\.title)
    }

    /// Borra una indicación propia, su audio y sus apariciones en todas las canciones.
    @discardableResult
    func deleteCustomPhrase(id: UUID) async -> Bool {
        guard ensureEditingAllowed(action: "borrar indicaciones personalizadas") else { return false }
        let affected = songsUsingCustomPhrase(id)
        do {
            // Comprobar todo antes de tocar nada: así no queda borrada a medias.
            if let locked = affected.first(where: { workspace.cues.isSongCueReadOnly(for: $0.id) }) {
                throw SequenceCoreError.invalidMetadata("Las indicaciones de «\(locked.title)» son de solo lectura; no se borró nada.")
            }
            for song in affected {
                var doc = workspace.cues.document(for: song.id)
                doc.cues.removeAll { $0.phrase == .custom(phraseID: id) }
                _ = try workspace.cues.saveDocument(doc)
            }
            try workspace.cues.deleteCustomPhrase(id: id)
        } catch {
            syncCueStateForCurrentSong(resetUndo: false)
            presentErrorAlert(kind: .cueRenderError, title: "No se pudo borrar la indicación", error: error)
            return false
        }
        // Deshacer podría traer de vuelta una indicación cuya voz ya no existe.
        syncCueStateForCurrentSong(resetUndo: true)
        for song in affected where song.id == currentSong?.id || song.id == nextSong?.id {
            scheduleCueTrackRender(for: song)
            await waitForPendingCueRender()
        }
        return true
    }

    func importCustomPhraseAudio(phraseID: UUID, from url: URL, trimSilence: Bool = true) async {
        guard ensureEditingAllowed(action: "importar audio de indicación") else { return }
        do {
            _ = try workspace.cues.importCustomPhraseAudio(
                phraseID: phraseID,
                from: url,
                trimSilence: trimSilence
            )
            voiceLibrary = workspace.cues.currentVoiceLibrary()
            syncCueStateForCurrentSong(resetUndo: false)
            await regenerateCurrentCueTrackIfStaleWhenStopped()
        } catch {
            presentErrorAlert(kind: .cueRenderError, title: "No se pudo importar el audio", error: error)
        }
    }

    func updateCustomPhraseGolpeMs(phraseID: UUID, golpeMs: Double) async {
        guard ensureEditingAllowed(action: "ajustar golpe_ms") else { return }
        do {
            _ = try workspace.cues.updateCustomPhraseGolpeMs(phraseID: phraseID, golpeMs: golpeMs)
            voiceLibrary = workspace.cues.currentVoiceLibrary()
            syncCueStateForCurrentSong(resetUndo: false)
            await regenerateCurrentCueTrackIfStaleWhenStopped()
        } catch {
            presentErrorAlert(kind: .cueRenderError, title: "No se pudo actualizar golpe_ms", error: error)
        }
    }

    func saveUniversalVoiceOverride(universalID: String, samples48kMono: [Float], golpeMs: Double? = nil) async {
        guard ensureEditingAllowed(action: "reemplazar una voz universal") else { return }
        do {
            _ = try workspace.cues.setUniversalVoiceOverride(
                universalID: universalID,
                samples48kMono: samples48kMono,
                golpeMs: golpeMs
            )
            voiceLibrary = workspace.cues.currentVoiceLibrary()
            syncCueStateForCurrentSong(resetUndo: false)
            await regenerateCurrentCueTrackIfStaleWhenStopped()
        } catch {
            presentErrorAlert(kind: .cueRenderError, title: "No se pudo reemplazar la voz universal", error: error)
        }
    }

    func importUniversalVoiceOverride(universalID: String, from url: URL, trimSilence: Bool = true) async {
        guard ensureEditingAllowed(action: "importar un reemplazo de voz universal") else { return }
        do {
            _ = try workspace.cues.importUniversalVoiceOverride(
                universalID: universalID,
                from: url,
                trimSilence: trimSilence
            )
            voiceLibrary = workspace.cues.currentVoiceLibrary()
            syncCueStateForCurrentSong(resetUndo: false)
            await regenerateCurrentCueTrackIfStaleWhenStopped()
        } catch {
            presentErrorAlert(kind: .cueRenderError, title: "No se pudo importar la voz", error: error)
        }
    }

    func updateUniversalOverrideGolpeMs(universalID: String, golpeMs: Double) async {
        guard ensureEditingAllowed(action: "ajustar golpe_ms del reemplazo") else { return }
        do {
            _ = try workspace.cues.updateUniversalOverrideGolpeMs(universalID: universalID, golpeMs: golpeMs)
            voiceLibrary = workspace.cues.currentVoiceLibrary()
            syncCueStateForCurrentSong(resetUndo: false)
            await regenerateCurrentCueTrackIfStaleWhenStopped()
        } catch {
            presentErrorAlert(kind: .cueRenderError, title: "No se pudo ajustar golpe_ms", error: error)
        }
    }

    func restoreUniversalVoice(universalID: String) async {
        guard ensureEditingAllowed(action: "restaurar una voz universal") else { return }
        do {
            try workspace.cues.restoreUniversalVoice(universalID: universalID)
            voiceLibrary = workspace.cues.currentVoiceLibrary()
            syncCueStateForCurrentSong(resetUndo: false)
            await regenerateCurrentCueTrackIfStaleWhenStopped()
        } catch {
            presentErrorAlert(kind: .cueRenderError, title: "No se pudo restaurar la voz original", error: error)
        }
    }

    /// Escucha una grabación propia exclusivamente por la salida de Indicaciones, bloqueada mientras suena una canción (C6).
    func previewCueAudio(samples48kMono: [Float], onFinished: (@MainActor @Sendable () -> Void)? = nil) {
        guard !isPlaybackActiveOrStarting else {
            upsertAlert(
                OperationalAlert(
                    kind: .cueWarning,
                    severity: .warning,
                    title: "No disponible durante la reproducción",
                    message: "Detén la canción antes de escuchar grabaciones de indicaciones.",
                    isDismissible: true
                )
            )
            onFinished?()
            return
        }
        guard let device = snapshot.activeDevice else {
            upsertAlert(
                OperationalAlert(
                    kind: .cueWarning,
                    severity: .warning,
                    title: "Sin interfaz seleccionada",
                    message: "Selecciona una interfaz en «Salidas y Audio» para escuchar por la salida de indicaciones. Nunca se usarán las bocinas de la Mac por su cuenta.",
                    isDismissible: true
                )
            )
            onFinished?()
            return
        }

        let cueAssignment: OutputChannelAssignment
        if let song = currentSong {
            let cueTrack = CueTrackSupport.makeTrack(for: song)
            cueAssignment = outputAssignment(for: cueTrack)
        } else {
            cueAssignment = DefaultRoutingFactory.defaultAssignment(
                for: TrackCategory.guide,
                outputChannelCount: device.outputChannelCount
            )
        }

        do {
            try cueVoiceRecorder.playPreview(
                samples48kMono: samples48kMono,
                device: device,
                assignment: cueAssignment,
                isSimulatedAudio: launchConfiguration.useSimulatedAudio,
                onFinished: onFinished
            )
        } catch {
            presentErrorAlert(kind: .cueWarning, title: "No se pudo reproducir la escucha previa", error: error)
            onFinished?()
        }
    }

    // MARK: - Guardado atómico y generación fuera del hilo principal (D1–D3)

    private func commitCueDocumentEdit(
        _ doc: SongCueDocument,
        for song: Song,
        selectCueID: UUID?
    ) async {
        do {
            let saved = try workspace.cues.saveDocument(doc)
            if currentSong?.id == song.id {
                activeCueDocument = saved
                selectedCueID = selectCueID
                activeCuePlan = CueSchedulePlanner.buildPlan(
                    for: song,
                    document: saved,
                    cueStore: workspace.cues,
                    universalPack: universalCuePack
                )
            }
            scheduleCueTrackRender(for: song)
        } catch {
            presentErrorAlert(kind: .cueRenderError, title: "No se pudieron guardar las indicaciones", error: error)
        }
    }

    /// Programa la generación atómica fuera del hilo principal, coalesciendo ediciones seguidas (D1, D2, D3).
    func scheduleCueTrackRender(for song: Song) {
        guard !isLiveModeActive else { return } // D1: nunca generar nada en Modo en vivo.

        if cueRenderTask != nil {
            cueRenderQueued = true
            return
        }

        isRenderingCueTrack = true
        cueRenderTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.isRenderingCueTrack = false
                self.cueRenderTask = nil
            }
            var keepGoing = true
            while keepGoing && !Task.isCancelled {
                self.cueRenderQueued = false
                guard !self.isLiveModeActive else { break }
                guard let latestSong = self.song(for: song.id) else { break }
                let doc = self.workspace.cues.document(for: latestSong.id)

                do {
                    let result = try await CueTrackRenderer.renderTrackAsync(
                        for: latestSong,
                        document: doc,
                        cueStore: self.workspace.cues,
                        universalPack: self.universalCuePack
                    )
                    guard !Task.isCancelled else { break }

                    if self.currentSong?.id == latestSong.id {
                        self.activeCueDocument = self.workspace.cues.document(for: latestSong.id)
                        self.activeCuePlan = result.plan
                        self.removeAlert(kind: .cueRenderError)

                        if self.isPlaybackActiveOrStarting {
                            // D3: Nunca cortar la música; avisar y aplicar la nueva pista al detener.
                            self.hasPendingCueReloadOnStop = true
                            self.upsertAlert(
                                OperationalAlert(
                                    kind: .cuePendingReload,
                                    severity: .info,
                                    title: "Cambio guardado",
                                    message: "Se aplicará al pausar o detener.",
                                    isDismissible: true
                                )
                            )
                        } else if !self.isLiveModeActive {
                            await self.reloadCurrentSongPreservingPosition()
                        }
                    } else if self.nextSong?.id == latestSong.id {
                        // D3: La canción precargada debe usar la pista vigente.
                        await self.preloadUpcomingSongForCurrentItem()
                    }
                } catch {
                    self.presentErrorAlert(
                        kind: .cueRenderError,
                        title: "Error al generar la pista de indicaciones (se conserva la anterior)",
                        error: error
                    )
                }

                keepGoing = self.cueRenderQueued
            }
        }
    }

    /// Espera a que termine cualquier render en curso (útil para pruebas deterministas y cierre ordenado).
    func waitForPendingCueRender() async {
        while let task = cueRenderTask {
            await task.value
        }
    }

    /// Si se editó una indicación mientras sonaba, aplica la pista nueva al detener sin haber cortado la música (D3).
    func applyPendingCueTrackReloadIfNeeded() async {
        guard hasPendingCueReloadOnStop,
              !isLiveModeActive,
              !isPlaybackActiveOrStarting,
              currentSong != nil else {
            return
        }
        await waitForPendingCueRender()
        guard !isPlaybackActiveOrStarting, !isLiveModeActive else { return }
        await reloadCurrentSongPreservingPosition(onlyIfPending: true)
    }

    func regenerateCurrentCueTrackIfStaleWhenStopped() async {
        guard !isLiveModeActive, !isPlaybackActiveOrStarting, let song = currentSong else { return }
        if isCueTrackStale(for: song) {
            scheduleCueTrackRender(for: song)
            await waitForPendingCueRender()
        }
    }

    /// Una sola recarga a la vez: el sondeo y «Pausar» pueden pedirla juntos, y la segunda leería la posición
    /// ya en cero y dejaría la canción al inicio. Quien llega después espera y, si ya no falta nada, termina.
    private func reloadCurrentSongPreservingPosition(onlyIfPending: Bool = false) async {
        while let running = cueReloadTask {
            await running.value
        }
        if onlyIfPending, !hasPendingCueReloadOnStop { return }
        let task = Task { @MainActor in
            await self.performCurrentSongReload()
            self.cueReloadTask = nil
        }
        cueReloadTask = task
        await task.value
        await refreshEnginePoll()
    }

    private func performCurrentSongReload() async {
        guard let song = currentSong, let item = currentSetlistItem else { return }
        guard !isPlaybackActiveOrStarting else { return }
        // La posición se pide al motor: la de la pantalla puede ser de un sondeo atrasado.
        let engineSnapshot = await engineController.pollState().snapshot
        let savedFrame = engineSnapshot.activeSongID == song.id ? engineSnapshot.currentFrame : playbackPosition.currentFrame
        guard currentSong?.id == song.id, !isPlaybackActiveOrStarting else { return }
        let playbackSong = workspace.playbackSong(for: song)
        do {
            try await engineController.loadSong(
                playbackSong,
                library: workspace.library,
                transitionMode: item.transitionMode
            )
            if savedFrame > song.trimStartFrame && savedFrame < song.trimEndFrame {
                _ = await engineController.seek(toFrame: savedFrame, waitForPrefillTimeoutMs: 1_500)
            }
            hasPendingCueReloadOnStop = false
            removeAlert(kind: .cuePendingReload)
        } catch {
            presentErrorAlert(kind: .cueRenderError, title: "No se pudo aplicar la nueva pista de indicaciones", error: error)
        }
    }

    // MARK: - Cálculo en vivo de indicación actual y siguiente (E)

    /// Calcula qué indicación está sonando/vigente y cuál viene después con los compases o segundos que faltan (E).
    func liveCueDisplayState(at currentFrame: Int64) -> LiveCueDisplayState {
        guard let song = currentSong,
              let doc = activeCueDocument,
              !doc.cues.isEmpty else {
            return .empty
        }

        let sorted = doc.cues.sorted { $0.targetFrame < $1.targetFrame }
        let resolver = BeatTimelineResolver(song: song, beatGrid: doc.beatGrid)

        // Indicación actual: la última cuyo punto musical ya pasó (o está dentro de 20 ms).
        let tolerance: Int64 = Int64(0.02 * song.sampleRate)
        let currentCue = sorted.last(where: { $0.targetFrame <= currentFrame + tolerance })
        let nextCue = sorted.first(where: { $0.targetFrame > currentFrame + tolerance })

        let currentLabel = currentCue.map { cueDisplayName(for: $0) }
        let currentMissing = currentCue.map { isCueMissingRecording($0) } ?? false
        let nextLabel = nextCue.map { cueDisplayName(for: $0) }
        let nextMissing = nextCue.map { isCueMissingRecording($0) } ?? false

        var countdown: String?
        if let nextCue {
            let deltaFrames = max(Int64(0), nextCue.targetFrame - currentFrame)
            let seconds = Double(deltaFrames) / song.sampleRate
            if let beatsRem = resolver.beatsRemaining(from: currentFrame, to: nextCue.targetFrame),
               beatsRem > 0,
               !resolver.effectiveBeatFrames.isEmpty {
                let bpb = Double(resolver.beatsPerBar(at: nextCue.targetFrame))
                let barsRem = beatsRem / bpb
                if barsRem >= 1.0 {
                    let roundedBars = Int(barsRem.rounded(.up))
                    countdown = roundedBars == 1 ? "en 1 compás" : "en \(roundedBars) compases"
                } else {
                    let roundedBeats = max(1, Int(beatsRem.rounded(.up)))
                    countdown = roundedBeats == 1 ? "en 1 tiempo" : "en \(roundedBeats) tiempos"
                }
            } else {
                let roundedSec = max(1, Int(seconds.rounded(.up)))
                countdown = "en \(roundedSec) s"
            }
        }

        return LiveCueDisplayState(
            currentCueLabel: currentLabel,
            currentCueIsMissingAudio: currentMissing,
            nextCueLabel: nextLabel,
            nextCueIsMissingAudio: nextMissing,
            countdownText: countdown
        )
    }
}
