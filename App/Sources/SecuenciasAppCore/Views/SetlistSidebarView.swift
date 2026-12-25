import SequenceCore
import SwiftUI

/// Panel izquierdo de gestión y operación en vivo de setlists (R2 / R5).
public struct SetlistSidebarView: View {
    @Bindable var store: AppSessionStore
    @State private var isCreateSetlistPresented = false
    @State private var newSetlistName = ""
    @State private var newSetlistTransitionMode: SongTransitionMode = .waitAtNext
    @State private var isRenameSetlistPresented = false
    @State private var renameSetlistText = ""

    public init(store: AppSessionStore) {
        self.store = store
    }

    public var body: some View {
        VStack(spacing: 10) {
            // Selector de setlist y acciones (Punto 7: etiqueta fuera de Menu para mostrar siempre el nombre)
            HStack(alignment: .bottom, spacing: 6) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("SETLIST ACTIVO")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(LiveTheme.textMuted)

                    if store.engineState.transportState.isActivelyPlaying {
                        HStack(spacing: 6) {
                            Text(store.activeSetlist?.name ?? "Sin setlist")
                                .font(.system(size: 14, weight: .bold))
                                .foregroundStyle(LiveTheme.textPrimary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                            Spacer(minLength: 4)
                            Image(systemName: "waveform")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(LiveTheme.accentPlay)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        Menu {
                            if store.setlists.isEmpty {
                                Text("No hay setlists")
                            } else {
                                ForEach(store.setlists) { setlist in
                                    Button {
                                        Task {
                                            await store.selectSetlist(id: setlist.id)
                                        }
                                    } label: {
                                        if setlist.id == store.activeSetlistID {
                                            Label(setlist.name, systemImage: "checkmark")
                                        } else {
                                            Text(setlist.name)
                                        }
                                    }
                                }
                            }
                        } label: {
                            Text(store.activeSetlist?.name ?? "Sin setlist")
                                .font(.system(size: 14, weight: .bold))
                                .foregroundStyle(LiveTheme.textPrimary)
                                .lineLimit(1)
                        }
                        .menuStyle(.borderlessButton)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(LiveTheme.elevatedSurface)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(LiveTheme.borderSubtle, lineWidth: 1)
                )

                if !store.isEditingLocked {
                    Button {
                        newSetlistName = ""
                        newSetlistTransitionMode = .waitAtNext
                        isCreateSetlistPresented = true
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 13, weight: .bold))
                            .frame(width: 32, height: 34)
                    }
                    .buttonStyle(.bordered)
                    .help("Crear nuevo setlist")

                    Menu {
                        Button("Renombrar setlist…") {
                            renameSetlistText = store.activeSetlist?.name ?? ""
                            isRenameSetlistPresented = true
                        }
                        .disabled(store.activeSetlist == nil)

                        Button("Duplicar setlist") {
                            Task {
                                _ = await store.duplicateActiveSetlist()
                            }
                        }
                        .disabled(store.activeSetlist == nil)

                        Divider()

                        Menu("Al terminar canción (predeterminado)") {
                            ForEach(SongTransitionMode.allCases, id: \.self) { mode in
                                Button(mode.displayNameES) {
                                    Task {
                                        await store.setActiveSetlistDefaultTransitionMode(mode, applyToExistingItems: false)
                                    }
                                }
                            }
                            Divider()
                            Button("Aplicar «Esperar en la siguiente» a todas") {
                                Task {
                                    await store.setActiveSetlistDefaultTransitionMode(.waitAtNext, applyToExistingItems: true)
                                }
                            }
                            Button("Aplicar «Continuar con la siguiente» a todas") {
                                Task {
                                    await store.setActiveSetlistDefaultTransitionMode(.continueToNext, applyToExistingItems: true)
                                }
                            }
                        }
                        .disabled(store.activeSetlist == nil)

                        Divider()

                        Button("Borrar setlist…", role: .destructive) {
                            store.requestDeleteActiveSetlist()
                        }
                        .disabled(store.activeSetlist == nil)
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .font(.system(size: 14, weight: .semibold))
                            .frame(width: 32, height: 34)
                    }
                    .menuStyle(.borderlessButton)
                    .help("Opciones de setlist")
                }
            }

            // Lista ordenada de canciones del setlist
            if let setlist = store.activeSetlist {
                if setlist.items.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "music.note.list")
                            .font(.system(size: 28))
                            .foregroundStyle(LiveTheme.textMuted)
                        Text("Este setlist está vacío")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(LiveTheme.textSecondary)
                        Text("Cambia a la pestaña «Biblioteca» para importar carpetas y agregar canciones.")
                            .font(.system(size: 12))
                            .foregroundStyle(LiveTheme.textMuted)
                            .multilineTextAlignment(.center)
                    }
                    .padding(20)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 8) {
                            ForEach(Array(setlist.items.enumerated()), id: \.element.id) { index, item in
                                setlistItemRow(index: index, item: item, totalCount: setlist.items.count)
                            }
                        }
                    }
                }
            } else {
                VStack(spacing: 10) {
                    Text("Sin setlists creados")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(LiveTheme.textSecondary)
                    if !store.isEditingLocked {
                        Button("Crear primer setlist") {
                            newSetlistName = "Culto domingo"
                            newSetlistTransitionMode = .waitAtNext
                            isCreateSetlistPresented = true
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .sheet(isPresented: $isCreateSetlistPresented) {
            createSetlistSheet
        }
        .sheet(isPresented: $isRenameSetlistPresented) {
            renameSetlistSheet
        }
        .alert(
            "¿Borrar setlist?",
            isPresented: Binding(
                get: { store.pendingSetlistDeletion != nil },
                set: { if !$0 { store.pendingSetlistDeletion = nil } }
            ),
            presenting: store.pendingSetlistDeletion
        ) { confirmation in
            Button("Cancelar", role: .cancel) {
                store.pendingSetlistDeletion = nil
            }
            Button("Borrar setlist", role: .destructive) {
                Task {
                    await store.confirmDeleteSetlist(confirmation)
                }
            }
        } message: { confirmation in
            Text("Se eliminará el setlist «\(confirmation.setlistName)» (\(confirmation.itemCount) canciones). Las canciones permanecerán en tu biblioteca local.")
        }
    }

    // MARK: - Fila de canción en setlist

    private func setlistItemRow(index: Int, item: SetlistItem, totalCount: Int) -> some View {
        let song = store.song(for: item.songID)
        let isCurrent = (item.id == store.currentSetlistItemID)
        let isNext = (item.id == store.nextSetlistItem?.id)
        let isArmedSwitch = (store.pendingSongSwitch?.targetItemID == item.id)

        let borderColor: Color
        if isArmedSwitch {
            borderColor = LiveTheme.accentWarning
        } else if isCurrent {
            borderColor = store.engineState.transportState.isActivelyPlaying ? LiveTheme.accentPlay : LiveTheme.accentCue
        } else if isNext {
            borderColor = LiveTheme.accentCue.opacity(0.45)
        } else {
            borderColor = LiveTheme.borderSubtle
        }

        let fillColor: Color
        if isArmedSwitch {
            fillColor = LiveTheme.accentWarning.opacity(0.20)
        } else if isCurrent {
            fillColor = LiveTheme.elevatedSurface
        } else {
            fillColor = LiveTheme.panelBackground
        }

        return VStack(alignment: .leading, spacing: 6) {
            Button {
                Task {
                    await store.requestSelectSetlistItem(item.id)
                }
            } label: {
                HStack(spacing: 10) {
                    Text("\(index + 1)")
                        .font(.system(size: 13, weight: .bold, design: .monospaced))
                        .foregroundStyle(isCurrent ? LiveTheme.textPrimary : LiveTheme.textMuted)
                        .frame(width: 24, height: 24)
                        .background(
                            Circle()
                                .fill(isCurrent ? (store.engineState.transportState.isActivelyPlaying ? LiveTheme.accentPlay : LiveTheme.accentCue) : LiveTheme.canvasBackground)
                        )

                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(song?.title ?? "Canción no encontrada")
                                .font(.system(size: 14, weight: isCurrent ? .bold : .semibold))
                                .foregroundStyle(LiveTheme.textPrimary)
                                .lineLimit(1)

                            Spacer(minLength: 4)

                            if isArmedSwitch {
                                Text("PULSA OTRA VEZ")
                                    .font(.system(size: 9, weight: .black))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Capsule().fill(LiveTheme.accentWarning))
                                    .foregroundStyle(.black)
                            } else if isCurrent {
                                Text("AHORA")
                                    .font(.system(size: 9, weight: .black))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(
                                        Capsule().fill(
                                            store.engineState.transportState.isActivelyPlaying
                                                ? LiveTheme.accentPlay
                                                : LiveTheme.accentCue
                                        )
                                    )
                                    .foregroundStyle(.black)
                            } else if isNext {
                                HStack(spacing: 3) {
                                    Circle()
                                        .fill(store.engineState.isNextSongPreloaded ? LiveTheme.accentPlay : LiveTheme.accentWarning)
                                        .frame(width: 6, height: 6)
                                    Text("SIGUIENTE")
                                        .font(.system(size: 9, weight: .bold))
                                }
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(LiveTheme.accentCue.opacity(0.20)))
                                .foregroundStyle(LiveTheme.accentCue)
                            }
                        }

                        HStack(spacing: 8) {
                            if let song {
                                if let key = song.musicalKey {
                                    Text(key.rawValue)
                                        .font(.system(size: 11, weight: .bold))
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
                                Spacer()
                                Text(TimeFormatting.mmss(song.effectiveDurationSeconds))
                                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                                    .foregroundStyle(LiveTheme.textSecondary)
                            }
                        }
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            // Controles de transición y orden (ocultos o de solo lectura en Modo en vivo)
            HStack(spacing: 6) {
                if store.isEditingLocked {
                    Label(
                        item.transitionMode == .continueToNext ? "Continúa automáticamente" : "Espera en la siguiente",
                        systemImage: item.transitionMode == .continueToNext ? "arrow.right.circle.fill" : "pause.circle"
                    )
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(item.transitionMode == .continueToNext ? LiveTheme.accentWarning : LiveTheme.textMuted)
                } else {
                    Button {
                        let nextMode: SongTransitionMode = item.transitionMode == .waitAtNext ? .continueToNext : .waitAtNext
                        Task {
                            await store.setItemTransitionMode(nextMode, forItem: item.id)
                        }
                    } label: {
                        Label(
                            item.transitionMode == .continueToNext ? "Continuar" : "Esperar",
                            systemImage: item.transitionMode == .continueToNext ? "arrow.right.circle.fill" : "pause.circle"
                        )
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(item.transitionMode == .continueToNext ? LiveTheme.accentWarning : LiveTheme.textSecondary)
                    }
                    .buttonStyle(.plain)
                    .help("Cambiar acción al terminar esta canción")

                    Spacer()

                    Button {
                        Task {
                            await store.moveSetlistItem(fromIndex: index, toIndex: max(0, index - 1))
                        }
                    } label: {
                        Image(systemName: "arrow.up")
                            .font(.system(size: 10, weight: .bold))
                    }
                    .buttonStyle(.plain)
                    .disabled(index == 0)
                    .foregroundStyle(index == 0 ? LiveTheme.textMuted : LiveTheme.textSecondary)
                    .help("Subir en el setlist")

                    Button {
                        Task {
                            await store.moveSetlistItem(fromIndex: index, toIndex: min(totalCount - 1, index + 1))
                        }
                    } label: {
                        Image(systemName: "arrow.down")
                            .font(.system(size: 10, weight: .bold))
                    }
                    .buttonStyle(.plain)
                    .disabled(index >= totalCount - 1)
                    .foregroundStyle(index >= totalCount - 1 ? LiveTheme.textMuted : LiveTheme.textSecondary)
                    .help("Bajar en el setlist")

                    Button {
                        Task {
                            await store.removeSetlistItem(item.id)
                        }
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(LiveTheme.accentDanger.opacity(0.85))
                    }
                    .buttonStyle(.plain)
                    .help("Quitar del setlist")
                }
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(fillColor)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(borderColor, lineWidth: isCurrent || isArmedSwitch ? 1.8 : 1)
        )
    }

    // MARK: - Hojas de crear / renombrar setlist

    private var createSetlistSheet: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Nuevo setlist")
                .font(.title3.bold())

            TextField("Nombre del setlist (p. ej. Culto domingo)", text: $newSetlistName)
                .textFieldStyle(.roundedBorder)

            Picker("Al terminar cada canción:", selection: $newSetlistTransitionMode) {
                ForEach(SongTransitionMode.allCases, id: \.self) { mode in
                    Text(mode.displayNameES).tag(mode)
                }
            }

            HStack {
                Spacer()
                Button("Cancelar") {
                    isCreateSetlistPresented = false
                }
                Button("Crear") {
                    let name = newSetlistName
                    let mode = newSetlistTransitionMode
                    Task {
                        if await store.createSetlist(name: name, defaultTransitionMode: mode) {
                            isCreateSetlistPresented = false
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(newSetlistName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 380)
    }

    private var renameSetlistSheet: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Renombrar setlist")
                .font(.title3.bold())

            TextField("Nuevo nombre", text: $renameSetlistText)
                .textFieldStyle(.roundedBorder)

            HStack {
                Spacer()
                Button("Cancelar") {
                    isRenameSetlistPresented = false
                }
                Button("Guardar") {
                    let name = renameSetlistText
                    Task {
                        if await store.renameActiveSetlist(to: name) {
                            isRenameSetlistPresented = false
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(renameSetlistText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 360)
    }
}
