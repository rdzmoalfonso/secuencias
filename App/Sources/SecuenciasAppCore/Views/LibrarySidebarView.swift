import AppKit
import SequenceCore
import SwiftUI

/// Panel izquierdo plano de biblioteca local e importación de carpetas de canciones (R1 / A6).
public struct LibrarySidebarView: View {
    @Bindable var store: AppSessionStore
    @State private var searchText = ""

    public init(store: AppSessionStore) {
        self.store = store
    }

    public var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 6) {
                // Botón principal de importación
                Button {
                    presentFolderImportPanel()
                } label: {
                    Label("Importar carpeta de canción…", systemImage: "folder.badge.plus")
                        .font(LiveTypography.bodySmallSemibold)
                        .foregroundStyle(store.isEditingLocked || store.isImporting ? LiveTheme.textMuted : LiveTheme.accentPlay)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(
                                    store.isEditingLocked || store.isImporting
                                        ? LiveTheme.borderSubtle
                                        : LiveTheme.accentPlay.opacity(0.65),
                                    lineWidth: 1
                                )
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(store.isEditingLocked || store.isImporting)
                .help(store.isEditingLocked ? "Importación bloqueada en Modo en vivo" : "Importar una o más carpetas de pistas a 48 kHz")

                // Filtro rápido
                TextField("Buscar canción en biblioteca…", text: $searchText)
                    .textFieldStyle(.roundedBorder)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 7)

            Rectangle()
                .fill(LiveTheme.borderSubtle)
                .frame(height: 1)

            if filteredSongs.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "tray")
                        .font(.system(size: 22))
                        .foregroundStyle(LiveTheme.textMuted)
                    Text(store.songs.isEmpty ? "Tu biblioteca está vacía" : "Sin resultados")
                        .font(LiveTypography.bodySemibold)
                        .foregroundStyle(LiveTheme.textSecondary)
                    if store.songs.isEmpty {
                        Text("Importa una carpeta donde cada archivo sea una pista (WAV, MP3, AIFF, M4A o FLAC). Nunca se modifican los originales.")
                            .font(LiveTypography.microRegular)
                            .foregroundStyle(LiveTheme.textMuted)
                            .multilineTextAlignment(.center)
                    }
                }
                .padding(14)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(filteredSongs) { song in
                            songRow(song)
                            Rectangle()
                                .fill(LiveTheme.borderSubtle.opacity(0.45))
                                .frame(height: 1)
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
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(song.title)
                    .font(LiveTypography.bodySemibold)
                    .foregroundStyle(LiveTheme.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
                Text(TimeFormatting.mmss(song.effectiveDurationSeconds))
                    .font(LiveTypography.microNumericMedium)
                    .foregroundStyle(LiveTheme.textSecondary)
            }

            HStack(spacing: 6) {
                Text("\(song.tracks.count) pistas")
                    .font(LiveTypography.microNumeric)
                    .foregroundStyle(LiveTheme.textMuted)

                if let key = song.musicalKey {
                    Text("· \(key.rawValue)")
                        .font(LiveTypography.microSemibold)
                        .foregroundStyle(LiveTheme.textSecondary)
                }
                if let bpm = song.tempoBPM {
                    Text("· \(Int(bpm.rounded())) BPM")
                        .font(LiveTypography.microNumericMedium)
                        .foregroundStyle(LiveTheme.textSecondary)
                }
                Text("· \(song.timeSignature.description)")
                    .font(LiveTypography.microNumeric)
                    .foregroundStyle(LiveTheme.textMuted)

                Spacer(minLength: 4)

                if !store.isEditingLocked {
                    Button {
                        Task {
                            await store.addSongToActiveSetlist(song.id)
                        }
                    } label: {
                        Image(systemName: "plus.circle")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(LiveTheme.accentPlay)
                            .frame(width: 22, height: 22)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Agregar al setlist")
                    .accessibilityLabel("Agregar \(song.title) al setlist")

                    Button {
                        store.editingMetadataSong = song
                    } label: {
                        Image(systemName: "pencil")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(LiveTheme.textSecondary)
                            .frame(width: 22, height: 22)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Editar metadatos e inicio/final")
                    .accessibilityLabel("Editar metadatos de \(song.title)")

                    Button(role: .destructive) {
                        store.requestDeleteSong(song)
                    } label: {
                        Image(systemName: "trash")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(LiveTheme.accentDanger)
                            .frame(width: 22, height: 22)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Borrar canción de la biblioteca")
                    .accessibilityLabel("Borrar \(song.title) de la biblioteca")
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .contextMenu {
            if !store.isEditingLocked {
                Button("Agregar al setlist") {
                    Task {
                        await store.addSongToActiveSetlist(song.id)
                    }
                }
                Button("Editar metadatos e inicio/final…") {
                    store.editingMetadataSong = song
                }
                Divider()
                Button("Borrar canción de la biblioteca…", role: .destructive) {
                    store.requestDeleteSong(song)
                }
            } else {
                Text("Edición bloqueada en Modo en vivo")
            }
        }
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
