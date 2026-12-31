import Foundation
import Security

/// Información de una nueva versión disponible en GitHub Releases.
public struct AppUpdateInfo: Identifiable, Equatable, Sendable {
    public let id: String
    public let tagName: String
    public let title: String
    public let releaseNotes: String
    public let pageURL: URL
    public let zipAssetURL: URL?
    public let zipAssetAPIURL: URL?
}

/// Resultado de consultar GitHub Releases.
public enum UpdateCheckOutcome: Sendable {
    case upToDate(currentLabel: String)
    case updateAvailable(AppUpdateInfo)
    case failed(String)
}

/// Error descriptivo en español del actualizador integrado.
public struct UpdaterError: Error, LocalizedError, Sendable {
    public let message: String

    public init(message: String) {
        self.message = message
    }

    public var errorDescription: String? {
        message
    }
}

/// Almacena y lee el token opcional de lectura de GitHub en el Llavero (Keychain) de macOS.
public enum UpdaterTokenStore {
    private static let service = "com.secuencias.macos.updater"
    private static let account = "github-token"

    public static func load() -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else {
            return nil
        }
        let value = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (value?.isEmpty == false) ? value : nil
    }

    @discardableResult
    public static func save(_ rawToken: String) -> Bool {
        let clean = rawToken.trimmingCharacters(in: .whitespacesAndNewlines)
        if clean.isEmpty {
            return delete()
        }
        guard let data = clean.data(using: .utf8) else {
            return false
        }
        let baseQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(baseQuery as CFDictionary)

        var addQuery = baseQuery
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        return SecItemAdd(addQuery as CFDictionary, nil) == errSecSuccess
    }

    @discardableResult
    public static func delete() -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let status = SecItemDelete(query as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }
}

/// Servicio aislado para buscar, descargar, verificar e instalar actualizaciones de Secuencias desde GitHub Releases.
public actor UpdaterService {
    public static let repositoryPath = "rdzmoalfonso/secuencias"
    private let latestReleaseURL = URL(string: "https://api.github.com/repos/rdzmoalfonso/secuencias/releases/latest")!
    private let fm = FileManager.default

    private struct GitHubRelease: Decodable {
        let tag_name: String
        let name: String?
        let body: String?
        let html_url: String
        let assets: [GitHubAsset]
    }

    private struct GitHubAsset: Decodable {
        let name: String
        let url: String?
        let browser_download_url: String
    }

    public init() {}

    public nonisolated static var currentVersionString: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "0.4.0"
    }

    public nonisolated static var currentBuildString: String {
        (Bundle.main.infoDictionary?["CFBundleVersion"] as? String) ?? "1"
    }

    public nonisolated static var currentDisplayLabel: String {
        "v\(currentVersionString) (build \(currentBuildString))"
    }

    public func checkForUpdates(token: String? = nil) async -> UpdateCheckOutcome {
        var request = URLRequest(url: latestReleaseURL)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Secuencias/\(Self.currentVersionString)", forHTTPHeaderField: "User-Agent")

        let cleanToken = token?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !cleanToken.isEmpty {
            request.setValue("Bearer \(cleanToken)", forHTTPHeaderField: "Authorization")
        }
        request.timeoutInterval = 12

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                return .failed("Respuesta inválida del servidor de GitHub.")
            }
            if http.statusCode == 404 {
                if cleanToken.isEmpty {
                    return .failed("El repositorio es privado (HTTP 404). Guarda un token de lectura de GitHub con permiso «Contents: Read» para buscar actualizaciones.")
                }
                return .failed("No se encontró un release (HTTP 404). Verifica que el token tenga permiso «Contents: Read» sobre \(Self.repositoryPath).")
            }
            if http.statusCode == 401 || http.statusCode == 403 {
                return .failed("Token de GitHub inválido o sin permisos (HTTP \(http.statusCode)).")
            }
            guard (200...299).contains(http.statusCode) else {
                return .failed("No se pudo comprobar actualizaciones (HTTP \(http.statusCode)).")
            }

            let release = try JSONDecoder().decode(GitHubRelease.self, from: data)
            guard let pageURL = URL(string: release.html_url) else {
                return .failed("URL de release inválida.")
            }

            if Self.isRemoteNewer(
                remoteTag: release.tag_name,
                localVersion: Self.currentVersionString,
                localBuild: Self.currentBuildString
            ) {
                let zipAsset = release.assets.first(where: { $0.name.lowercased().hasSuffix(".zip") })
                let zipURL = zipAsset.flatMap { URL(string: $0.browser_download_url) }
                let zipAPIURL = zipAsset.flatMap { $0.url }.flatMap { URL(string: $0) }

                let info = AppUpdateInfo(
                    id: release.tag_name,
                    tagName: release.tag_name,
                    title: (release.name?.isEmpty == false) ? release.name! : release.tag_name,
                    releaseNotes: (release.body ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
                    pageURL: pageURL,
                    zipAssetURL: zipURL,
                    zipAssetAPIURL: zipAPIURL
                )
                return .updateAvailable(info)
            }

            return .upToDate(currentLabel: Self.currentDisplayLabel)
        } catch {
            return .failed("Error al buscar actualizaciones: \(error.localizedDescription)")
        }
    }

    public func downloadAndPrepareUpdate(
        update: AppUpdateInfo,
        token: String? = nil
    ) async -> Result<(appURL: URL, tempRoot: URL), UpdaterError> {
        let cleanToken = token?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let targetURL: URL?
        if !cleanToken.isEmpty, let apiURL = update.zipAssetAPIURL {
            targetURL = apiURL
        } else {
            targetURL = update.zipAssetURL
        }
        guard let downloadTarget = targetURL else {
            return .failure(UpdaterError(message: "Este release no contiene un archivo .zip descargable."))
        }

        let tempRoot = fm.temporaryDirectory.appendingPathComponent("SecuenciasUpdate-\(UUID().uuidString)", isDirectory: true)
        let zipDest = tempRoot.appendingPathComponent("Secuencias-arm64.zip")
        let extractDir = tempRoot.appendingPathComponent("extracted", isDirectory: true)

        do {
            try fm.createDirectory(at: extractDir, withIntermediateDirectories: true)

            var request = URLRequest(url: downloadTarget)
            request.setValue("Secuencias/\(Self.currentVersionString)", forHTTPHeaderField: "User-Agent")
            if !cleanToken.isEmpty {
                request.setValue("Bearer \(cleanToken)", forHTTPHeaderField: "Authorization")
                request.setValue("application/octet-stream", forHTTPHeaderField: "Accept")
            }
            request.timeoutInterval = 180

            let (downloadedURL, response) = try await URLSession.shared.download(for: request)
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                try? fm.removeItem(at: tempRoot)
                return .failure(UpdaterError(message: "Error descargando la actualización (HTTP \(http.statusCode))."))
            }

            if fm.fileExists(atPath: zipDest.path) {
                try fm.removeItem(at: zipDest)
            }
            try fm.moveItem(at: downloadedURL, to: zipDest)

            // Descomprimir con ditto para preservar enlaces simbólicos, permisos y firmas de código.
            let unzip = runCommand(executable: "/usr/bin/ditto", arguments: ["-x", "-k", zipDest.path, extractDir.path])
            guard unzip.exitCode == 0 else {
                try? fm.removeItem(at: tempRoot)
                return .failure(UpdaterError(message: "No se pudo descomprimir la actualización: \(unzip.stderr)"))
            }

            let newAppURL = extractDir.appendingPathComponent("Secuencias.app", isDirectory: true)
            guard fm.fileExists(atPath: newAppURL.path) else {
                try? fm.removeItem(at: tempRoot)
                return .failure(UpdaterError(message: "El paquete descargado no contiene Secuencias.app."))
            }

            // Quitar atributo de cuarentena antes de verificar la firma.
            _ = runCommand(executable: "/usr/bin/xattr", arguments: ["-cr", newAppURL.path])

            // Verificar integridad de la firma de código antes de reemplazar la app instalada.
            let verify = runCommand(executable: "/usr/bin/codesign", arguments: ["--verify", "--deep", "--strict", newAppURL.path])
            guard verify.exitCode == 0 else {
                try? fm.removeItem(at: tempRoot)
                return .failure(UpdaterError(message: "La verificación de firma falló. Actualización cancelada por seguridad."))
            }

            // Si la app instalada está firmada con un certificado, la nueva debe traer la misma identidad.
            if let installedTeam = teamIdentifier(of: Bundle.main.bundleURL),
               teamIdentifier(of: newAppURL) != installedTeam {
                try? fm.removeItem(at: tempRoot)
                return .failure(UpdaterError(message: "La actualización no está firmada con el mismo certificado que esta app. Instalación cancelada."))
            }

            return .success((appURL: newAppURL, tempRoot: tempRoot))
        } catch {
            try? fm.removeItem(at: tempRoot)
            return .failure(UpdaterError(message: "No se pudo preparar la actualización: \(error.localizedDescription)"))
        }
    }

    public nonisolated static func scheduleReplaceAndRelaunch(newAppURL: URL, tempRoot: URL) -> Bool {
        let currentAppURL = Bundle.main.bundleURL.standardizedFileURL
        let homeApps = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Applications", isDirectory: true)
            .standardizedFileURL.path
        let currentPath = currentAppURL.path

        guard currentPath.hasPrefix("/Applications/") || currentPath.hasPrefix(homeApps + "/") else {
            return false
        }

        // Comprobar el permiso antes de cerrar la app: si no se puede reemplazar, se sigue usando la actual.
        guard FileManager.default.isWritableFile(atPath: currentAppURL.deletingLastPathComponent().path) else {
            return false
        }

        let scriptPath = tempRoot.appendingPathComponent("install_update.sh")
        let script = installScript(
            pid: ProcessInfo.processInfo.processIdentifier,
            installedAppPath: currentPath,
            newAppPath: newAppURL.path,
            tempRootPath: tempRoot.path
        )

        do {
            try script.write(to: scriptPath, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptPath.path)

            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = [scriptPath.path]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            return true
        } catch {
            return false
        }
    }

    /// Copia la versión nueva junto a la instalada, la verifica y solo entonces las intercambia.
    /// Si algo falla, la versión instalada queda en su lugar y se vuelve a abrir.
    nonisolated static func installScript(
        pid: Int32,
        installedAppPath: String,
        newAppPath: String,
        tempRootPath: String,
        openCommand: String = "/usr/bin/open"
    ) -> String {
        func shQuote(_ s: String) -> String {
            "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }

        return """
        #!/bin/sh
        PID=\(pid)
        OLD=\(shQuote(installedAppPath))
        NEW=\(shQuote(newAppPath))
        TMP=\(shQuote(tempRootPath))
        # Nombres propios de cada intento: dos instalaciones a la vez no deben borrarse entre sí.
        STAGE="$OLD.actualizando-$$"
        BACKUP="$OLD.anterior-$$"

        while kill -0 "$PID" 2>/dev/null; do
          sleep 0.2
        done

        rm -rf "$STAGE"
        if /usr/bin/ditto "$NEW" "$STAGE" && /usr/bin/codesign --verify --deep --strict "$STAGE"; then
          rm -rf "$BACKUP"
          if mv "$OLD" "$BACKUP"; then
            if mv "$STAGE" "$OLD"; then
              rm -rf "$BACKUP"
            else
              mv "$BACKUP" "$OLD"
            fi
          fi
        fi
        rm -rf "$STAGE"
        \(openCommand) "$OLD"
        rm -rf "$TMP"
        """
    }

    // MARK: - Comparación de versiones

    /// Soporta tags de CI `v0.4.0-build.12` y tags manuales `v0.4.1`.
    public nonisolated static func isRemoteNewer(
        remoteTag: String,
        localVersion: String,
        localBuild: String
    ) -> Bool {
        let remoteParsed = parseTag(remoteTag)
        let localNums = parseVersionComponents(localVersion)
        let localBuildNum = Int(localBuild) ?? 0

        guard !remoteParsed.version.isEmpty, !localNums.isEmpty else {
            return remoteTag.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "v")) != localVersion
        }

        let maxCount = max(remoteParsed.version.count, localNums.count)
        for index in 0..<maxCount {
            let r = index < remoteParsed.version.count ? remoteParsed.version[index] : 0
            let l = index < localNums.count ? localNums[index] : 0
            if r != l {
                return r > l
            }
        }

        if let remoteBuild = remoteParsed.build {
            return remoteBuild > localBuildNum
        }

        return false
    }

    private nonisolated static func parseTag(_ raw: String) -> (version: [Int], build: Int?) {
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: "v"))

        if let range = cleaned.range(of: "-build.") {
            let versionPart = String(cleaned[..<range.lowerBound])
            let buildPart = String(cleaned[range.upperBound...])
            return (parseVersionComponents(versionPart), Int(buildPart))
        }
        return (parseVersionComponents(cleaned), nil)
    }

    private nonisolated static func parseVersionComponents(_ raw: String) -> [Int] {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: "v"))
            .split(separator: ".")
            .compactMap { Int($0) }
    }

    private func teamIdentifier(of appURL: URL) -> String? {
        let info = runCommand(executable: "/usr/bin/codesign", arguments: ["-dv", appURL.path])
        let prefix = "TeamIdentifier="
        guard let line = info.stderr.split(separator: "\n").first(where: { $0.hasPrefix(prefix) }) else { return nil }
        let value = String(line.dropFirst(prefix.count))
        return value == "not set" ? nil : value
    }

    private func runCommand(executable: String, arguments: [String]) -> (exitCode: Int32, stderr: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let errPipe = Pipe()
        process.standardOutput = FileHandle.nullDevice
        process.standardError = errPipe
        do {
            try process.run()
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            let stderr = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return (process.terminationStatus, stderr)
        } catch {
            return (-1, error.localizedDescription)
        }
    }
}
