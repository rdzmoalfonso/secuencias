import AppKit
import SequenceCore
import SwiftUI

/// Panel izquierdo de biblioteca local e importación de carpetas de canciones (R1 / A6).
public struct LibrarySidebarView: View {
    @Bindable var store: AppSessionStore
    @State private var searchText = ""

    public init(store: AppSessionStore) {
        self.store = store
    }

    public var body: some View {
        VStack(spacing: 10) {
            // Botón principal de importación
            Button {
                presentFolderImportPanel()
            } label: {
                Label("Importar carpeta de canción…", systemImage: "folder.badge.plus")
                    .font(.system(size: 13, weight: .semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
            }
            .buttonStyle(.borderedProminent)
            .tint(LiveTheme.accentCue)
            .disabled(store.isEditingLocked || store.isImporting)

            // Filtro rápido
            TextField("Buscar canción en biblioteca…", text: $searchText)
                .textFieldStyle(.roundedBorder)

            if filteredSongs.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "tray")
                        .font(.system(size: 26))
                        .foregroundStyle(LiveTheme.textMuted)
                    Text(store.songs.isEmpty ? "Tu biblioteca está vacía" : "Sin resultados")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(LiveTheme.textSecondary)
                    if store.songs.isEmpty {
                        Text("Importa una carpeta donde cada archivo sea una pista (WAV, MP3, AIFF, M4A o FLAC). Nunca se modifican los originales.")
                            .font(.system(size: 12))
                            .foregroundStyle(LiveTheme.textMuted)
                            .multilineTextAlignment(.center)
                    }
                }
                .padding(18)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(filteredSongs) { song in
                            songRow(song)
                        }
                    }
                }
            }
        }
        .alert(
            "¿Borrar canción de la biblioteca?",
            isPresented: Binding(
                get: { store.pendingSongDeletion != nil },
                set: { if !$0 { store.pendingSongDeletion = nil } }
            ),
            presenting: store.pendingSongDeletion
        ) { song in
            Button("Cancelar", role: .cancel) {
                store.pendingSongDeletion = nil
            }
            Button("Borrar canción", role: .destructive) {
                Task {
                    await store.confirmDeleteSong(song)
                }
            }
        } message: { song in
            Text("Se eliminará «\(song.title)» de la biblioteca local y de los setlists donde aparezca. Tus archivos originales en disco nunca se modifican.")
        }
    }

    private var filteredSongs: [Song] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return store.songs }
        return store.songs.filter {
            $0.title.localizedCaseInsensitiveContains(query)
                || ($0.musicalKey?.rawValue.localizedCaseInsensitiveContains(query) ?? false)
        }
    }

    private func songRow(_ song: Song) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(song.title)
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(LiveTheme.textPrimary)
                    .lineLimit(1)
                Spacer()
                Text(TimeFormatting.mmss(song.effectiveDurationSeconds))
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(LiveTheme.textSecondary)
            }

            HStack(spacing: 8) {
                Text("\(song.tracks.count) pistas")
                    .font(.system(size: 11))
                    .foregroundStyle(LiveTheme.textMuted)

                if let key = song.musicalKey {
                    Text("Tono \(key.rawValue)")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(LiveTheme.accentCue)
                }
                if let bpm = song.tempoBPM {
                    Text("\(Int(bpm.rounded())) BPM")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(LiveTheme.textSecondary)
                }
                Text(song.timeSignature.description)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(LiveTheme.textMuted)
            }

            if !store.isEditingLocked {
                HStack(spacing: 6) {
                    Button {
                        Task {
                            await store.addSongToActiveSetlist(song.id)
                        }
                    } label: {
                        Label("Agregar al setlist", systemImage: "plus.circle.fill")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Spacer()

                    Button {
                        store.editingMetadataSong = song
                    } label: {
                        Image(systemName: "pencil")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("Editar metadatos e inicio/final")

                    Button(role: .destructive) {
                        store.requestDeleteSong(song)
                    } label: {
                        Image(systemName: "trash")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("Borrar canción de la biblioteca")
                }
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(LiveTheme.elevatedSurface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(LiveTheme.borderSubtle, lineWidth: 1)
        )
    }

    private func presentFolderImportPanel() {
        let panel = NSOpenPanel()
        panel.title = "Importar carpetas de canciones"
        panel.message = "Selecciona una o más carpetas. Cada archivo dentro de la carpeta será una pista convertida a PCM de 48 kHz sin modificar los originales."
        panel.prompt = "Importar"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true

        if panel.runModal() == .OK, !panel.urls.isEmpty {
            let urls = panel.urls
            Task {
                await store.importSongFolders(urls, addToActiveSetlist: false)
            }
        }
    }
}
