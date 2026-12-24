import Foundation
import SequenceCore

/// Configuración de arranque de la aplicación macOS, permitiendo ejecución con salida simulada
/// y carpeta de datos separada para pruebas o revisión sin emitir sonido por hardware.
public struct AppLaunchConfiguration: Equatable, Sendable {
    public var useSimulatedAudio: Bool
    public var simulatedChannelCount: Int
    public var dataDirectoryURL: URL
    public var startInLiveMode: Bool
    public var verifyLaunchAndExit: Bool

    public init(
        useSimulatedAudio: Bool = false,
        simulatedChannelCount: Int = 10,
        dataDirectoryURL: URL = AppLaunchConfiguration.defaultDataDirectoryURL(),
        startInLiveMode: Bool = false,
        verifyLaunchAndExit: Bool = false
    ) {
        self.useSimulatedAudio = useSimulatedAudio
        self.simulatedChannelCount = max(1, min(32, simulatedChannelCount))
        self.dataDirectoryURL = dataDirectoryURL
        self.startInLiveMode = startInLiveMode
        self.verifyLaunchAndExit = verifyLaunchAndExit
    }

    public static func defaultDataDirectoryURL() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return base.appendingPathComponent("Secuencias", isDirectory: true)
    }

    public static func parse(
        arguments: [String] = ProcessInfo.processInfo.arguments,
        defaultDataURL: URL = AppLaunchConfiguration.defaultDataDirectoryURL()
    ) -> AppLaunchConfiguration {
        var config = AppLaunchConfiguration(dataDirectoryURL: defaultDataURL)
        var index = 1
        while index < arguments.count {
            let arg = arguments[index]
            switch arg {
            case "--simulated-audio", "--simulated-output", "--simulado":
                config.useSimulatedAudio = true
            case "--simulated-channels":
                if index + 1 < arguments.count, let count = Int(arguments[index + 1]) {
                    config.simulatedChannelCount = max(1, min(32, count))
                    config.useSimulatedAudio = true
                    index += 1
                }
            case "--data-dir", "--workspace":
                if index + 1 < arguments.count {
                    let path = arguments[index + 1]
                    if !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        config.dataDirectoryURL = URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true)
                    }
                    index += 1
                }
            case "--live-mode":
                config.startInLiveMode = true
            case "--verify-launch":
                config.verifyLaunchAndExit = true
            default:
                if arg.hasPrefix("--data-dir=") {
                    let path = String(arg.dropFirst("--data-dir=".count))
                    if !path.isEmpty {
                        config.dataDirectoryURL = URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true)
                    }
                } else if arg.hasPrefix("--simulated-channels=") {
                    if let count = Int(arg.dropFirst("--simulated-channels=".count)) {
                        config.simulatedChannelCount = max(1, min(32, count))
                        config.useSimulatedAudio = true
                    }
                }
            }
            index += 1
        }
        return config
    }

    /// Crea un catálogo realista de interfaces simuladas (sin sonido ni hardware real) para pruebas.
    public func makeSimulatedDevices() -> [AudioOutputDeviceInfo] {
        let primaryChannels = simulatedChannelCount
        let primaryNames = (1...primaryChannels).map { ch in
            if primaryChannels >= 18 && ch > 10 {
                return "Digital / ADAT \(ch)"
            }
            return "Salida \(ch)"
        }
        let primary = AudioOutputDeviceInfo(
            uid: "sim-primary-\(primaryChannels)ch",
            name: "Interfaz Simulada (\(primaryChannels) salidas)",
            manufacturer: "Simulación",
            outputChannelCount: primaryChannels,
            channelNames: primaryNames,
            nominalSampleRate: LibraryAudioFormat.sampleRate,
            supportedSampleRates: [44_100, 48_000, 96_000],
            isBuiltIn: false
        )

        var list: [AudioOutputDeviceInfo] = [primary]

        if primaryChannels != 18 {
            let names18 = (1...18).map { ch in
                ch <= 10 ? "Línea \(ch)" : (ch <= 12 ? "S/PDIF \(ch - 10)" : "ADAT \(ch - 12)")
            }
            list.append(
                AudioOutputDeviceInfo(
                    uid: "sim-multichannel-18ch",
                    name: "Interfaz Multicanal Simulada (18 salidas)",
                    manufacturer: "Simulación",
                    outputChannelCount: 18,
                    channelNames: names18,
                    nominalSampleRate: LibraryAudioFormat.sampleRate,
                    supportedSampleRates: [44_100, 48_000, 96_000],
                    isBuiltIn: false
                )
            )
        }

        if primaryChannels != 2 {
            list.append(
                AudioOutputDeviceInfo(
                    uid: "sim-stereo-2ch",
                    name: "Interfaz Estéreo Simulada (2 salidas)",
                    manufacturer: "Simulación",
                    outputChannelCount: 2,
                    channelNames: ["Izquierda (1)", "Derecha (2)"],
                    nominalSampleRate: LibraryAudioFormat.sampleRate,
                    supportedSampleRates: [44_100, 48_000],
                    isBuiltIn: false
                )
            )
        }

        return list
    }
}
