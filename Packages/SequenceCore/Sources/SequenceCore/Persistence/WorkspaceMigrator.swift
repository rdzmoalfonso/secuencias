import Foundation

/// Migración segura, atómica, repetible e interrumpible del formato v1 (buses) al formato v2 (por pista) (A7, C2, E8).
/// - Rechaza sin abrir ni sobrescribir archivos con `schemaVersion` mayor que el soportado por esta versión.
/// - Guarda una copia de seguridad de los archivos originales antes de modificar nada.
/// - Si la migración ya estaba completa y aparece un archivo v1 nuevo, lo respalda en una carpeta nueva con fecha y hora
///   sin tocar respaldos anteriores y migra desde ese archivo actual.
/// - Solo reanuda desde el respaldo original si la migración quedó realmente interrumpida y el archivo actual coincide con el respaldado.
/// - Trata `library.json` y `routing.json` por separado: conserva rutas v2, fader maestro y plantillas, y evita duplicar volúmenes de grupo.
/// - Conserva sin cambios cualquier archivo dañado y devuelve avisos claros en español.
public enum WorkspaceMigrator {
    private struct SchemaProbe: Decodable {
        let schemaVersion: Int
    }

    private struct LibraryDocumentPayload: Codable {
        var schemaVersion: Int
        var songs: [Song]
    }

    public static let maxSupportedLibrarySchemaVersion = 2
    public static let maxSupportedRoutingSchemaVersion = 2
    public static let maxSupportedSetlistSchemaVersion = 1

    public static let backupSubpath = "migration-backups/v1-to-v2"
    private static let completionMarkerName = ".migration-v2-complete"

    /// Ejecuta la migración v1 -> v2 si es necesaria en `rootURL`.
    @discardableResult
    public static func migrateIfNeeded(in rootURL: URL) throws -> WorkspaceMigrationReport {
        let fm = FileManager.default
        let decoder = AtomicFileStore.makeDecoder()

        let libraryURL = rootURL.appendingPathComponent("library.json")
        let routingURL = rootURL.appendingPathComponent("routing.json")
        let setlistsURL = rootURL.appendingPathComponent("setlists.json")

        // 0) Comprobar versiones futuras ANTES de crear directorios o modificar cualquier archivo.
        try rejectFutureSchemaVersionIfNeeded(
            at: libraryURL,
            fileName: "library.json",
            maxSupported: maxSupportedLibrarySchemaVersion,
            decoder: decoder
        )
        try rejectFutureSchemaVersionIfNeeded(
            at: routingURL,
            fileName: "routing.json",
            maxSupported: maxSupportedRoutingSchemaVersion,
            decoder: decoder
        )
        try rejectFutureSchemaVersionIfNeeded(
            at: setlistsURL,
            fileName: "setlists.json",
            maxSupported: maxSupportedSetlistSchemaVersion,
            decoder: decoder
        )

        try fm.createDirectory(at: rootURL, withIntermediateDirectories: true)
        AtomicFileStore.cleanupOrphanTempFiles(in: rootURL)

        let originalBackupDir = rootURL.appendingPathComponent(backupSubpath, isDirectory: true)
        let originalBackupLibraryURL = originalBackupDir.appendingPathComponent("library.json")
        let originalBackupRoutingURL = originalBackupDir.appendingPathComponent("routing.json")
        let markerURL = originalBackupDir.appendingPathComponent(completionMarkerName)

        let libraryExists = fm.fileExists(atPath: libraryURL.path)
        let routingExists = fm.fileExists(atPath: routingURL.path)
        let originalBackupHasLibrary = fm.fileExists(atPath: originalBackupLibraryURL.path)
        let originalBackupHasRouting = fm.fileExists(atPath: originalBackupRoutingURL.path)
        let hasOriginalBackup = originalBackupHasLibrary || originalBackupHasRouting
        let isMarkedComplete = fm.fileExists(atPath: markerURL.path)

        if !libraryExists && !routingExists && !hasOriginalBackup {
            return .none
        }

        enum FileInspection {
            case missing
            case v1(Data)
            case v2(Data)
            case damaged(String)
        }

        func inspect(_ url: URL, fileName: String) -> FileInspection {
            guard fm.fileExists(atPath: url.path) else { return .missing }
            do {
                let data = try Data(contentsOf: url)
                let probe = try decoder.decode(SchemaProbe.self, from: data)
                if probe.schemaVersion == 2 {
                    return .v2(data)
                }
                return .v1(data)
            } catch {
                return .damaged("El archivo «\(fileName)» está dañado y se conservó sin cambios (\(error.localizedDescription)).")
            }
        }

        let libState = inspect(libraryURL, fileName: "library.json")
        let routeState = inspect(routingURL, fileName: "routing.json")

        var damagedFiles: [String] = []
        var warnings: [String] = []
        if case .damaged(let msg) = libState {
            damagedFiles.append("library.json")
            warnings.append(msg)
        }
        if case .damaged(let msg) = routeState {
            damagedFiles.append("routing.json")
            warnings.append(msg)
        }

        // Si algún archivo está dañado, NO modificar ni sobrescribir nada; conservar y avisar (A7).
        if !damagedFiles.isEmpty {
            return WorkspaceMigrationReport(
                didMigrate: false,
                backupDirectoryURL: hasOriginalBackup ? originalBackupDir : nil,
                migratedSongCount: 0,
                migratedDeviceCount: 0,
                damagedFiles: damagedFiles,
                devicesWithDifferentBusMix: [],
                warningsES: warnings
            )
        }

        let libIsV1: Bool = { if case .v1 = libState { return true }; return false }()
        let routeIsV1: Bool = { if case .v1 = routeState { return true }; return false }()
        let libIsV2: Bool = { if case .v2 = libState { return true }; return false }()
        let routeIsV2: Bool = { if case .v2 = routeState { return true }; return false }()

        // Si ningún archivo actual es v1:
        if !libIsV1 && !routeIsV1 {
            // Si la migración se interrumpió justo después de escribir los v2 y antes del marcador,
            // completar el marcador sin sobrescribir los archivos v2 ya escritos.
            if libIsV2 || routeIsV2 {
                if !isMarkedComplete && hasOriginalBackup {
                    try writeCompletionMarker(to: markerURL)
                }
                for incompleteDir in incompleteTimestampedBackupDirectories(in: rootURL) {
                    try writeCompletionMarker(to: incompleteDir.appendingPathComponent(completionMarkerName))
                }
            }
            return .none
        }

        // Determinar si un archivo v1 actual es idéntico al respaldo original (reanudación legítima)
        // o si corresponde reanudar un respaldo con fecha incompleto de una migración repetida.
        let libConflictsWithOriginalBackup: Bool = {
            guard case .v1(let rawLib) = libState, originalBackupHasLibrary else { return false }
            let backedUp = try? Data(contentsOf: originalBackupLibraryURL)
            return backedUp != rawLib
        }()

        let routeConflictsWithOriginalBackup: Bool = {
            guard case .v1(let rawRoute) = routeState, originalBackupHasRouting else { return false }
            let backedUp = try? Data(contentsOf: originalBackupRoutingURL)
            return backedUp != rawRoute
        }()

        let isOriginalInterruptedResume = !isMarkedComplete
            && hasOriginalBackup
            && !libConflictsWithOriginalBackup
            && !routeConflictsWithOriginalBackup

        let resumedTimestampedBackupDir: URL? = {
            guard !isOriginalInterruptedResume else { return nil }
            for dir in incompleteTimestampedBackupDirectories(in: rootURL) {
                let bLibURL = dir.appendingPathComponent("library.json")
                let bRouteURL = dir.appendingPathComponent("routing.json")
                let hasLib = fm.fileExists(atPath: bLibURL.path)
                let hasRoute = fm.fileExists(atPath: bRouteURL.path)
                guard hasLib || hasRoute else { continue }

                let libMatches: Bool
                switch libState {
                case .v1(let rawLib):
                    if routeIsV2 {
                        // Tras escribir `routing.json` v2 y antes de `library.json` v2:
                        // reanudar SOLO si el respaldo con fecha tiene un `library.json` idéntico al actual.
                        libMatches = hasLib && ((try? Data(contentsOf: bLibURL)) == rawLib)
                    } else {
                        libMatches = !hasLib || ((try? Data(contentsOf: bLibURL)) == rawLib)
                    }
                case .v2, .missing:
                    libMatches = !hasLib
                case .damaged:
                    libMatches = false
                }

                let routeMatches: Bool
                switch routeState {
                case .v1(let rawRoute):
                    if libIsV2 {
                        routeMatches = hasRoute && ((try? Data(contentsOf: bRouteURL)) == rawRoute)
                    } else {
                        routeMatches = !hasRoute || ((try? Data(contentsOf: bRouteURL)) == rawRoute)
                    }
                case .v2:
                    routeMatches = true
                case .missing:
                    routeMatches = !hasRoute
                case .damaged:
                    routeMatches = false
                }

                if libMatches && routeMatches {
                    return dir
                }
            }
            return nil
        }()

        let resumedBackupDir: URL? = isOriginalInterruptedResume ? originalBackupDir : resumedTimestampedBackupDir
        let isInterruptedResume = (resumedBackupDir != nil)

        let needsNewTimestampedBackup = !isInterruptedResume && (
            isMarkedComplete
                || libConflictsWithOriginalBackup
                || routeConflictsWithOriginalBackup
        )

        // 1) Decodificar y validar todos los archivos actuales necesarios ANTES de escribir respaldos o cambios.
        var currentV1Lib: LibraryDocumentPayload?
        var currentV2Lib: LibraryDocumentPayload?
        switch libState {
        case .v1(let rawLib):
            do {
                currentV1Lib = try decoder.decode(LibraryDocumentPayload.self, from: rawLib)
            } catch {
                damagedFiles.append("library.json")
                warnings.append("El archivo «library.json» está dañado y se conservó sin cambios (\(error.localizedDescription)).")
            }
        case .v2(let rawLibV2):
            do {
                currentV2Lib = try decoder.decode(LibraryDocumentPayload.self, from: rawLibV2)
            } catch {
                damagedFiles.append("library.json")
                warnings.append("El archivo «library.json» está dañado y se conservó sin cambios (\(error.localizedDescription)).")
            }
        case .missing, .damaged:
            break
        }

        var currentV1Routing: LegacyRoutingDocumentV1?
        var currentV2Routing: RoutingDocumentV2?
        switch routeState {
        case .v1(let rawRoute):
            do {
                currentV1Routing = try decoder.decode(LegacyRoutingDocumentV1.self, from: rawRoute)
            } catch {
                damagedFiles.append("routing.json")
                warnings.append("El archivo «routing.json» está dañado y se conservó sin cambios (\(error.localizedDescription)).")
            }
        case .v2(let rawRouteV2):
            do {
                currentV2Routing = try decoder.decode(RoutingDocumentV2.self, from: rawRouteV2)
            } catch {
                damagedFiles.append("routing.json")
                warnings.append("El archivo «routing.json» está dañado y se conservó sin cambios (\(error.localizedDescription)).")
            }
        case .missing, .damaged:
            break
        }

        // En caso de interrupción genuina justo después de escribir `routing.json` v2 y antes de `library.json` v2,
        // necesitamos los volúmenes/mutes de grupo del respaldo de esa misma migración para completar `library.json`.
        var interruptedBackupRoutingForFolding: LegacyRoutingDocumentV1?
        if let resumedBackupDir,
           libIsV1,
           routeIsV2,
           currentV1Routing == nil {
            let resumedBackupRoutingURL = resumedBackupDir.appendingPathComponent("routing.json")
            if fm.fileExists(atPath: resumedBackupRoutingURL.path) {
                do {
                    let backupRouteRaw = try Data(contentsOf: resumedBackupRoutingURL)
                    interruptedBackupRoutingForFolding = try decoder.decode(LegacyRoutingDocumentV1.self, from: backupRouteRaw)
                } catch {
                    damagedFiles.append("routing.json")
                    warnings.append("El respaldo de migración «routing.json» está dañado y no se modificó nada (\(error.localizedDescription)).")
                }
            }
        }

        if !damagedFiles.isEmpty {
            return WorkspaceMigrationReport(
                didMigrate: false,
                backupDirectoryURL: resumedBackupDir ?? (hasOriginalBackup ? originalBackupDir : nil),
                migratedSongCount: 0,
                migratedDeviceCount: 0,
                damagedFiles: damagedFiles,
                devicesWithDifferentBusMix: [],
                warningsES: warnings
            )
        }

        // 2) Guardar respaldo de los archivos v1 actuales ANTES de modificar nada.
        //    Nunca sobrescribir ni tocar respaldos existentes.
        let activeBackupDir: URL = resumedBackupDir ?? (
            needsNewTimestampedBackup
                ? makeTimestampedBackupDirectoryURL(in: rootURL)
                : originalBackupDir
        )
        try fm.createDirectory(at: activeBackupDir, withIntermediateDirectories: true)

        if case .v1(let rawLib) = libState {
            let dest = activeBackupDir.appendingPathComponent("library.json")
            if !fm.fileExists(atPath: dest.path) {
                try AtomicFileStore.writeData(rawLib, to: dest)
            }
        }
        if case .v1(let rawRoute) = routeState {
            let dest = activeBackupDir.appendingPathComponent("routing.json")
            if !fm.fileExists(atPath: dest.path) {
                try AtomicFileStore.writeData(rawRoute, to: dest)
            }
        }

        // 3) Determinar si corresponde plegar volúmenes/mutes de grupo v1 en las pistas de `library.json`.
        //    - Solo cuando `library.json` es v1 Y tenemos un `routing.json` v1 correspondiente:
        //      (a) ambos archivos actuales son v1, o
        //      (b) reanudación legítima tras interrupción después de escribir `routing.json` v2.
        //    - NUNCA plegar volúmenes sobre un `library.json` que ya es v2, ni reutilizar un respaldo viejo
        //      sobre un `library.json` v1 nuevo cuando `routing.json` ya es v2.
        let routingForBusFolding: LegacyRoutingDocumentV1? = {
            guard libIsV1 else { return nil }
            if let currentV1Routing {
                return currentV1Routing
            }
            if isInterruptedResume, let interruptedBackupRoutingForFolding {
                return interruptedBackupRoutingForFolding
            }
            return nil
        }()

        var devicesWithDifferentMix: [String] = []
        let primaryProfile: DeviceRoutingProfile? = {
            guard let sourceRouting = routingForBusFolding, !sourceRouting.profilesByDeviceUID.isEmpty else {
                return nil
            }
            if let lastUID = sourceRouting.lastSelectedDeviceUID,
               let selected = sourceRouting.profilesByDeviceUID[lastUID] {
                return selected
            }
            return sourceRouting.profilesByDeviceUID.values
                .sorted { $0.updatedAt > $1.updatedAt }
                .first
        }()

        if let sourceRouting = routingForBusFolding, let primaryProfile {
            for (uid, other) in sourceRouting.profilesByDeviceUID where uid != primaryProfile.deviceUID {
                let differs = BusID.allCases.contains { busID in
                    let a = primaryProfile.state(for: busID)
                    let b = other.state(for: busID)
                    return a.isMuted != b.isMuted || abs(a.volume - b.volume) > 1e-4
                }
                if differs {
                    devicesWithDifferentMix.append(other.deviceName)
                }
            }
            devicesWithDifferentMix.sort { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
            if !devicesWithDifferentMix.isEmpty {
                let others = devicesWithDifferentMix.joined(separator: ", ")
                warnings.append(
                    "Los volúmenes y silencios de grupo se migraron a cada pista desde «\(primaryProfile.deviceName)». Otros dispositivos guardados tenían valores distintos (\(others))."
                )
            }
        }

        // Si `routing.json` es v1 nuevo pero `library.json` ya es v2, avisar si el v1 tenía mezcla de grupo distinta de 0 dB / silencio,
        // explicando que no se volvió a sumar para no duplicar volúmenes.
        if routeIsV1, libIsV2, let v1Routing = currentV1Routing {
            let hasNonUnityBusMix = v1Routing.profilesByDeviceUID.values.contains { profile in
                BusID.allCases.contains { busID in
                    let st = profile.state(for: busID)
                    return st.isMuted || abs(st.volume - MixerGainBounds.unity) > 1e-4
                }
            }
            if hasNonUnityBusMix {
                warnings.append(
                    "Se migró «routing.json» a v2 conservando «library.json» v2 sin volver a aplicar volúmenes ni silencios de grupo para evitar duplicarlos."
                )
            }
        }

        // 4) Migrar `routing.json` únicamente si el archivo actual es v1.
        //    Si `routing.json` ya es v2, se conserva intacto (rutas v2 por canción/pista, fader maestro y plantillas).
        var migratedDeviceCount = 0
        if let v1Routing = currentV1Routing {
            let allSongs = currentV1Lib?.songs ?? currentV2Lib?.songs ?? []
            var devicesByUID: [String: DeviceAudioConfiguration] = [:]
            var songRoutesByDeviceUID: [String: [String: [String: OutputChannelAssignment]]] = [:]

            for (uid, profile) in v1Routing.profilesByDeviceUID {
                var template: [TrackCategory: OutputChannelAssignment] = [:]
                for category in TrackCategory.allCases {
                    template[category] = profile.state(for: category.defaultBusID).outputAssignment
                }

                devicesByUID[uid] = DeviceAudioConfiguration(
                    deviceUID: profile.deviceUID,
                    deviceName: profile.deviceName,
                    lastKnownOutputChannelCount: profile.lastKnownOutputChannelCount,
                    masterVolume: MixerGainBounds.unity,
                    templateByCategory: template,
                    updatedAt: profile.updatedAt
                )

                var songsMap: [String: [String: OutputChannelAssignment]] = [:]
                for song in allSongs {
                    var trackMap: [String: OutputChannelAssignment] = [:]
                    for track in song.tracks {
                        trackMap[track.id.uuidString] = profile.state(for: track.busID).outputAssignment
                    }
                    songsMap[song.id.uuidString] = trackMap
                }
                songRoutesByDeviceUID[uid] = songsMap
            }

            migratedDeviceCount = devicesByUID.count

            let docV2 = RoutingDocumentV2(
                schemaVersion: RoutingDocumentV2.currentSchemaVersion,
                lastSelectedDeviceUID: v1Routing.lastSelectedDeviceUID,
                devicesByUID: devicesByUID,
                songRoutesByDeviceUID: songRoutesByDeviceUID
            )
            try AtomicFileStore.writeJSON(docV2, to: routingURL)
        } else if currentV2Routing != nil {
            // `routing.json` ya es v2: conservar rutas v2 de canciones/pistas existentes, maestro y plantillas sin tocarlo.
        }

        // 5) Migrar `library.json` únicamente si el archivo actual es v1.
        //    Si `library.json` ya es v2, se conserva intacto sin volver a sumar volúmenes de grupo.
        var migratedSongCount = 0
        if var libDoc = currentV1Lib {
            for sIdx in libDoc.songs.indices {
                for tIdx in libDoc.songs[sIdx].tracks.indices {
                    var track = libDoc.songs[sIdx].tracks[tIdx]
                    if let primaryProfile {
                        let busState = primaryProfile.state(for: track.busID)
                        if busState.isMuted {
                            track.isMuted = true
                        }
                        let combinedLinear = max(0.0, track.volume) * max(0.0, busState.volume)
                        if combinedLinear <= MixerGainBounds.maximum {
                            track.volume = MixerGainBounds.clamp(combinedLinear)
                            track.gainDB = MixerGainBounds.defaultGainDB
                        } else {
                            // Si sale del rango del fader (+6 dB), compensa exactamente con el gain (-12..+12 dB).
                            track.volume = MixerGainBounds.maximum
                            let extraLinear = combinedLinear / MixerGainBounds.maximum
                            let extraDB = MixerGainBounds.decibels(fromLinearGain: extraLinear)
                            track.gainDB = MixerGainBounds.clampGainDB(extraDB)
                        }
                    } else {
                        track.volume = MixerGainBounds.clamp(track.volume)
                        track.gainDB = MixerGainBounds.clampGainDB(track.gainDB)
                    }
                    libDoc.songs[sIdx].tracks[tIdx] = track
                }
            }
            migratedSongCount = libDoc.songs.count
            libDoc.schemaVersion = maxSupportedLibrarySchemaVersion
            try AtomicFileStore.writeJSON(libDoc, to: libraryURL)
        }

        // 6) Escribir marca atómica de migración completada (tanto en el respaldo activo como en el original si faltaba).
        try writeCompletionMarker(to: activeBackupDir.appendingPathComponent(completionMarkerName))
        if activeBackupDir.standardizedFileURL != originalBackupDir.standardizedFileURL && !isMarkedComplete {
            try fm.createDirectory(at: originalBackupDir, withIntermediateDirectories: true)
            try writeCompletionMarker(to: markerURL)
        }

        return WorkspaceMigrationReport(
            didMigrate: true,
            backupDirectoryURL: activeBackupDir,
            migratedSongCount: migratedSongCount,
            migratedDeviceCount: migratedDeviceCount,
            damagedFiles: [],
            devicesWithDifferentBusMix: devicesWithDifferentMix,
            warningsES: warnings
        )
    }

    // MARK: - Auxiliares

    private static func rejectFutureSchemaVersionIfNeeded(
        at url: URL,
        fileName: String,
        maxSupported: Int,
        decoder: JSONDecoder
    ) throws {
        guard FileManager.default.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url),
              let probe = try? decoder.decode(SchemaProbe.self, from: data) else {
            return
        }
        if probe.schemaVersion > maxSupported {
            throw SequenceCoreError.unsupportedFutureSchemaVersion(
                fileName: fileName,
                foundVersion: probe.schemaVersion,
                maxSupportedVersion: maxSupported
            )
        }
    }

    private static func writeCompletionMarker(to markerURL: URL) throws {
        let markerData = Data("migrated-v1-to-v2\n".utf8)
        try AtomicFileStore.writeData(markerData, to: markerURL)
    }

    /// Devuelve los directorios de respaldo con fecha (`v1-to-v2-*`) que aún no tienen marca de completado,
    /// ordenados del más reciente al más antiguo.
    private static func incompleteTimestampedBackupDirectories(in rootURL: URL) -> [URL] {
        let fm = FileManager.default
        let backupsRoot = rootURL.appendingPathComponent("migration-backups", isDirectory: true)
        guard let entries = try? fm.contentsOfDirectory(
            at: backupsRoot,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        return entries
            .filter { url in
                guard url.lastPathComponent.hasPrefix("v1-to-v2-") else { return false }
                let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                guard isDir else { return false }
                let completeMarker = url.appendingPathComponent(completionMarkerName)
                return !fm.fileExists(atPath: completeMarker.path)
            }
            .sorted { lhs, rhs in
                lhs.lastPathComponent.compare(rhs.lastPathComponent, options: .numeric) == .orderedDescending
            }
    }

    private static func makeTimestampedBackupDirectoryURL(in rootURL: URL) -> URL {
        let fm = FileManager.default
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone.current
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = formatter.string(from: Date())
        let backupsRoot = rootURL.appendingPathComponent("migration-backups", isDirectory: true)
        var candidate = backupsRoot.appendingPathComponent("v1-to-v2-\(stamp)", isDirectory: true)
        var suffix = 2
        while fm.fileExists(atPath: candidate.path) {
            candidate = backupsRoot.appendingPathComponent("v1-to-v2-\(stamp)-\(suffix)", isDirectory: true)
            suffix += 1
        }
        return candidate
    }
}
