import SequenceCore
import SwiftUI

/// Panel izquierdo plano de gestión y operación en vivo de setlists (R2 / R5).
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
        VStack(spacing: 0) {
            // Encabezado compacto: nombre del setlist (menú para cambiarlo), + y opciones
            HStack(spacing: 4) {
                if store.engineState.transportState.isActivelyPlaying {
                    HStack(spacing: 6) {
                        Text(store.activeSetlist?.name ?? "Sin setlist")
                            .font(LiveTypography.bodyBold)
                            .foregroundStyle(LiveTheme.textPrimary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Image(systemName: "waveform")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(LiveTheme.accentPlay)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .help("El setlist no puede cambiarse mientras está sonando una canción")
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
                        HStack(spacing: 5) {
                            Text(store.activeSetlist?.name ?? "Sin setlist")
                                .font(LiveTypography.bodyBold)
                                .foregroundStyle(LiveTheme.textPrimary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                            Image(systemName: "chevron.down")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(LiveTheme.textMuted)
                            Spacer(minLength: 0)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .help("Cambiar setlist activo")
                    .accessibilityLabel("Setlist activo: \(store.activeSetlist?.name ?? "Sin setlist")")
                }

                if !store.isEditingLocked {
                    Button {
                        newSetlistName = ""
                        newSetlistTransitionMode = .waitAtNext
                        isCreateSetlistPresented = true
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(LiveTheme.textSecondary)
                            .frame(width: 24, height: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Crear nuevo setlist")
                    .accessibilityLabel("Crear nuevo setlist")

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
                        Image(systemName: "ellipsis")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(LiveTheme.textSecondary)
                            .frame(width: 24, height: 24)
                            .contentShape(Rectangle())
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .help("Opciones de setlist")
                    .accessibilityLabel("Opciones de setlist")
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)

            Rectangle()
                .fill(LiveTheme.borderSubtle)
                .frame(height: 1)

            // Lista ordenada de canciones del setlist (filas planas y compactas)
            if let setlist = store.activeSetlist {
                if setlist.items.isEmpty {
                    VStack(spacing: 6) {
                        Image(systemName: "music.note.list")
                            .font(.system(size: 22))
                            .foregroundStyle(LiveTheme.textMuted)
                        Text("Este setlist está vacío")
                            .font(LiveTypography.bodySemibold)
                            .foregroundStyle(LiveTheme.textSecondary)
                        Text("Cambia a «Biblioteca» para importar carpetas y agregar canciones.")
                            .font(LiveTypography.microRegular)
                            .foregroundStyle(LiveTheme.textMuted)
                            .multilineTextAlignment(.center)
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(Array(setlist.items.enumerated()), id: \.element.id) { index, item in
                                SetlistItemRowView(
                                    store: store,
                                    index: index,
                                    item: item,
                                    totalCount: setlist.items.count
                                )
                                Rectangle()
                                    .fill(LiveTheme.borderSubtle.opacity(0.45))
                                    .frame(height: 1)
                            }
                        }
                    }
                }
            } else {
                VStack(spacing: 8) {
                    Text("Sin setlists creados")
                        .font(LiveTypography.bodySemibold)
                        .foregroundStyle(LiveTheme.textSecondary)
                    if !store.isEditingLocked {
                        Button("Crear primer setlist") {
                            newSetlistName = "Culto domingo"
                            newSetlistTransitionMode = .waitAtNext
                            isCreateSetlistPresented = true
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(LiveTheme.accentPlay)
                        .controlSize(.small)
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
                .tint(LiveTheme.accentPlay)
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
                .tint(LiveTheme.accentPlay)
                .disabled(renameSetlistText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 360)
    }
}

// MARK: - Fila plana y compacta de canción en setlist

private struct SetlistItemRowView: View {
    @Bindable var store: AppSessionStore
    let index: Int
    let item: SetlistItem
    let totalCount: Int

    @State private var isHovered = false

    private var song: Song? {
        store.song(for: item.songID)
    }

    private var isCurrent: Bool {
        item.id == store.currentSetlistItemID
    }

    private var isNext: Bool {
        item.id == store.nextSetlistItem?.id
    }

    private var isArmedSwitch: Bool {
        store.pendingSongSwitch?.targetItemID == item.id
    }

    private var songTitle: String {
        song?.title ?? "Canción no encontrada"
    }

    private var leftBarColor: Color {
        if isArmedSwitch {
            return LiveTheme.accentWarning
        }
        if isCurrent {
            return LiveTheme.accentPlay
        }
        return .clear
    }

    private var rowBackground: Color {
        if isArmedSwitch {
            return LiveTheme.accentWarning.opacity(0.18)
        }
        if isCurrent {
            return LiveTheme.selectedRowSurface
        }
        if isHovered {
            return LiveTheme.hoverRowSurface
        }
        return .clear
    }

    private var rowHelpText: String {
        var parts = [songTitle]
        if let song {
            if let key = song.musicalKey { parts.append("Tono \(key.rawValue)") }
            if let bpm = song.tempoBPM { parts.append("\(Int(bpm.rounded())) BPM") }
            parts.append(song.timeSignature.description)
            parts.append(TimeFormatting.mmss(song.effectiveDurationSeconds))
        }
        parts.append(item.transitionMode.displayNameES)
        if isNext {
            parts.append(store.engineState.isNextSongPreloaded ? "Siguiente (lista)" : "Siguiente (cargando)")
        }
        return parts.joined(separator: " • ")
    }

    var body: some View {
        HStack(spacing: 0) {
            // Barra izquierda de 3 pt para canción actual (verde) o cambio armado (naranja)
            Rectangle()
                .fill(leftBarColor)
                .frame(width: 3)

            HStack(alignment: .center, spacing: 6) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        Text(songTitle)
                            .font(isCurrent ? LiveTypography.bodyBold : LiveTypography.bodySemibold)
                            .foregroundStyle(LiveTheme.textPrimary)
                            .lineLimit(1)
                            .truncationMode(.tail)

                        if isArmedSwitch {
                            Text("CONFIRMAR")
                                .font(LiveTypography.microBold)
                                .foregroundStyle(.black)
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1)
                                .background(LiveTheme.accentWarning)
                        } else if isNext {
                            HStack(spacing: 3) {
                                Circle()
                                    .fill(store.engineState.isNextSongPreloaded ? LiveTheme.accentPlay : LiveTheme.accentWarning)
                                    .frame(width: 5, height: 5)
                                Text("Sig.")
                                    .font(LiveTypography.microMedium)
                                    .foregroundStyle(LiveTheme.textMuted)
                            }
                            .accessibilityLabel(store.engineState.isNextSongPreloaded ? "Siguiente canción lista" : "Siguiente canción cargando")
                        }
                    }

                    // Subtítulo compacto: «4/4 · Esperar» (acción editable al clic en edición)
                    HStack(spacing: 4) {
                        if let song {
                            Text(song.timeSignature.description)
                                .font(LiveTypography.microNumeric)
                                .foregroundStyle(LiveTheme.textMuted)
                            Text("·")
                                .font(LiveTypography.microMedium)
                                .foregroundStyle(LiveTheme.textMuted)
                        }

                        if store.isEditingLocked {
                            Text(item.transitionMode == .continueToNext ? "Continuar" : "Esperar")
                                .font(LiveTypography.microMedium)
                                .foregroundStyle(item.transitionMode == .continueToNext ? LiveTheme.accentWarning : LiveTheme.textMuted)
                                .lineLimit(1)
                        } else {
                            Button {
                                toggleTransitionMode()
                            } label: {
                                Text(item.transitionMode == .continueToNext ? "Continuar" : "Esperar")
                                    .font(LiveTypography.microMedium)
                                    .foregroundStyle(item.transitionMode == .continueToNext ? LiveTheme.accentWarning : LiveTheme.textSecondary)
                                    .lineLimit(1)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .help("Cambiar acción al terminar esta canción (\(item.transitionMode.displayNameES))")
                            .accessibilityLabel("Acción al terminar \(songTitle): \(item.transitionMode.displayNameES)")
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .onTapGesture {
                    Task {
                        await store.requestSelectSetlistItem(item.id)
                    }
                }

                // Derecha: duración (o controles Subir/Bajar/Quitar al pasar el cursor en modo edición)
                ZStack(alignment: .trailing) {
                    if let song {
                        Text(TimeFormatting.mmss(song.effectiveDurationSeconds))
                            .font(LiveTypography.microNumericMedium)
                            .foregroundStyle(LiveTheme.textSecondary)
                            .opacity((!store.isEditingLocked && isHovered) ? 0 : 1)
                    }

                    if !store.isEditingLocked {
                        HStack(spacing: 2) {
                            Button {
                                Task {
                                    await store.moveSetlistItem(fromIndex: index, toIndex: max(0, index - 1))
                                }
                            } label: {
                                Image(systemName: "arrow.up")
                                    .font(.system(size: 11, weight: .bold))
                                    .foregroundStyle(index == 0 ? LiveTheme.textMuted.opacity(0.45) : LiveTheme.textSecondary)
                                    .frame(width: 20, height: 22)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .disabled(index == 0)
                            .help("Subir en el setlist")
                            .accessibilityLabel("Subir \(songTitle) en el setlist")

                            Button {
                                Task {
                                    await store.moveSetlistItem(fromIndex: index, toIndex: min(totalCount - 1, index + 1))
                                }
                            } label: {
                                Image(systemName: "arrow.down")
                                    .font(.system(size: 11, weight: .bold))
                                    .foregroundStyle(index >= totalCount - 1 ? LiveTheme.textMuted.opacity(0.45) : LiveTheme.textSecondary)
                                    .frame(width: 20, height: 22)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .disabled(index >= totalCount - 1)
                            .help("Bajar en el setlist")
                            .accessibilityLabel("Bajar \(songTitle) en el setlist")

                            Button {
                                Task {
                                    await store.removeSetlistItem(item.id)
                                }
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 11, weight: .bold))
                                    .foregroundStyle(LiveTheme.accentDanger)
                                    .frame(width: 20, height: 22)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .help("Quitar del setlist")
                            .accessibilityLabel("Quitar \(songTitle) del setlist")
                        }
                        .opacity(isHovered ? 1 : 0)
                        .allowsHitTesting(isHovered)
                    }
                }
                .fixedSize()
            }
            .padding(.leading, 8)
            .padding(.trailing, 10)
            .padding(.vertical, 6)
        }
        .background(rowBackground)
        .contentShape(Rectangle())
        .onHover { hovering in
            isHovered = hovering
        }
        .help(rowHelpText)
        .contextMenu {
            Button("Seleccionar canción") {
                Task {
                    await store.requestSelectSetlistItem(item.id)
                }
            }

            if !store.isEditingLocked {
                Divider()

                Button(
                    item.transitionMode == .waitAtNext
                        ? "Al terminar: cambiar a «Continuar»"
                        : "Al terminar: cambiar a «Esperar»"
                ) {
                    toggleTransitionMode()
                }

                Divider()

                Button("Subir en el setlist") {
                    Task {
                        await store.moveSetlistItem(fromIndex: index, toIndex: max(0, index - 1))
                    }
                }
                .disabled(index == 0)

                Button("Bajar en el setlist") {
                    Task {
                        await store.moveSetlistItem(fromIndex: index, toIndex: min(totalCount - 1, index + 1))
                    }
                }
                .disabled(index >= totalCount - 1)

                Divider()

                Button("Quitar del setlist", role: .destructive) {
                    Task {
                        await store.removeSetlistItem(item.id)
                    }
                }
            } else {
                Divider()
                Text("Edición bloqueada en Modo en vivo")
            }
        }
    }

    private func toggleTransitionMode() {
        let nextMode: SongTransitionMode = item.transitionMode == .waitAtNext ? .continueToNext : .waitAtNext
        Task {
            await store.setItemTransitionMode(nextMode, forItem: item.id)
        }
    }
}
