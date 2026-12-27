import SequenceCore
import SwiftUI

/// Franja de canciones: setlist activo a la izquierda, canciones en fila y, entre ellas, qué pasa al terminar cada una.
public struct SetlistStripView: View {
    @Bindable var store: AppSessionStore
    let onOpenLibrary: () -> Void
    @State private var isCreateSetlistPresented = false
    @State private var newSetlistName = ""
    @State private var newSetlistTransitionMode: SongTransitionMode = .waitAtNext
    @State private var isRenameSetlistPresented = false
    @State private var renameSetlistText = ""

    public init(store: AppSessionStore, onOpenLibrary: @escaping () -> Void) {
        self.store = store
        self.onOpenLibrary = onOpenLibrary
    }

    public var body: some View {
        HStack(spacing: 0) {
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
                    .menuStyle(.button)
                    .buttonStyle(.plain)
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
            .frame(width: 190)

            Rectangle()
                .fill(LiveTheme.borderSubtle)
                .frame(width: 1)

            if let setlist = store.activeSetlist {
                songRow(setlist)
            } else {
                HStack(spacing: 12) {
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

    private func songRow(_ setlist: Setlist) -> some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 0) {
                    ForEach(Array(setlist.items.enumerated()), id: \.element.id) { index, item in
                        SetlistSongCard(store: store, index: index, item: item, totalCount: setlist.items.count)
                            .id(item.id)
                        if index < setlist.items.count - 1 {
                            TransitionMenu(store: store, item: item)
                        }
                    }
                    if !store.isEditingLocked {
                        Button(action: onOpenLibrary) {
                            Label("Agregar canción", systemImage: "plus")
                                .font(LiveTypography.bodySmallSemibold)
                                .foregroundStyle(LiveTheme.textSecondary)
                                .padding(.horizontal, 14)
                                .frame(maxHeight: .infinity)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("Abrir la biblioteca para agregar canciones a este setlist")
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
            }
            .onAppear { scrollToCurrent(proxy) }
            .onChange(of: store.currentSetlistItemID) { _, _ in
                withAnimation(.easeOut(duration: 0.2)) { scrollToCurrent(proxy) }
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func scrollToCurrent(_ proxy: ScrollViewProxy) {
        if let id = store.currentSetlistItemID { proxy.scrollTo(id, anchor: .center) }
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

// MARK: - Qué pasa entre una canción y la siguiente

private struct TransitionMenu: View {
    let store: AppSessionStore
    let item: SetlistItem

    var body: some View {
        let continues = item.transitionMode == .continueToNext
        let label = VStack(spacing: 2) {
            Image(systemName: continues ? "arrow.right" : "pause")
                .font(.system(size: 12, weight: .bold))
                .frame(height: 14)
            Text(continues ? "Continuar" : "Esperar")
                .font(LiveTypography.microMedium)
        }
        .foregroundStyle(continues ? LiveTheme.accentPlay : LiveTheme.textSecondary)
        .frame(width: 66)
        .frame(maxHeight: .infinity)
        .contentShape(Rectangle())

        if store.isEditingLocked {
            label.help(item.transitionMode.displayNameES)
        } else {
            Menu {
                ForEach(SongTransitionMode.allCases, id: \.self) { mode in
                    Button {
                        Task { await store.setItemTransitionMode(mode, forItem: item.id) }
                    } label: {
                        if mode == item.transitionMode {
                            Label(mode.displayNameES, systemImage: "checkmark")
                        } else {
                            Text(mode.displayNameES)
                        }
                    }
                }
            } label: {
                label
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize(horizontal: true, vertical: false)
            .help("Al terminar esta canción: \(item.transitionMode.displayNameES)")
            .accessibilityLabel("Al terminar la canción: \(item.transitionMode.displayNameES)")
        }
    }
}

// MARK: - Tarjeta de canción

private struct SetlistSongCard: View {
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

    private var status: (text: String, color: Color)? {
        if isArmedSwitch { return ("Confirmar", LiveTheme.accentWarning) }
        if isCurrent {
            switch store.engineState.transportState {
            case .playing: return ("Sonando", LiveTheme.accentPlay)
            case .paused, .pausing: return ("En pausa", LiveTheme.accentPause)
            case .stopped, .stopping: return ("Lista", LiveTheme.textMuted)
            }
        }
        if isNext {
            return store.engineState.isNextSongPreloaded
                ? ("Siguiente", LiveTheme.textSecondary)
                : ("Cargando…", LiveTheme.accentWarning)
        }
        return nil
    }

    private var detail: String {
        guard let song else { return "" }
        var parts: [String] = []
        if let key = song.musicalKey { parts.append(key.rawValue) }
        parts.append(TimeFormatting.mmss(song.effectiveDurationSeconds))
        return parts.joined(separator: " · ")
    }

    var body: some View {
        Button {
            Task { await store.requestSelectSetlistItem(item.id) }
        } label: {
            card
        }
        .buttonStyle(.plain)
        .overlay(alignment: .topTrailing) {
            if isHovered, !store.isEditingLocked { editButtons }
        }
        .onHover { isHovered = $0 }
        .help(rowHelpText)
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
        .contextMenu {
            Button("Seleccionar canción") {
                Task {
                    await store.requestSelectSetlistItem(item.id)
                }
            }

            if !store.isEditingLocked {
                if let song {
                    Button("Editar canción…") { store.editingMetadataSong = song }
                }
                Divider()

                Button(
                    item.transitionMode == .waitAtNext
                        ? "Al terminar: cambiar a «Continuar»"
                        : "Al terminar: cambiar a «Esperar»"
                ) {
                    toggleTransitionMode()
                }

                Divider()

                Button("Mover antes") {
                    Task {
                        await store.moveSetlistItem(fromIndex: index, toIndex: max(0, index - 1))
                    }
                }
                .disabled(index == 0)

                Button("Mover después") {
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

    private var card: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(songTitle)
                .font(isCurrent ? LiveTypography.bodyBold : LiveTypography.bodySemibold)
                .foregroundStyle(LiveTheme.textPrimary)
                .lineLimit(1)
                .truncationMode(.tail)
            HStack(spacing: 6) {
                Text(detail)
                    .font(LiveTypography.microNumericMedium)
                    .foregroundStyle(LiveTheme.textSecondary)
                Spacer(minLength: 4)
                if let status {
                    Text(status.text)
                        .font(LiveTypography.microBold)
                        .foregroundStyle(status.color)
                }
            }
            .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .frame(width: 196)
        .frame(maxHeight: .infinity)
        .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(rowBackground))
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(borderColor, lineWidth: isCurrent || isArmedSwitch ? 1.5 : 1)
        )
        .contentShape(Rectangle())
    }

    private var borderColor: Color {
        if isArmedSwitch { return LiveTheme.accentWarning }
        return isCurrent ? LiveTheme.accentPlay : LiveTheme.borderSubtle
    }

    private var editButtons: some View {
        HStack(spacing: 0) {
            editButton("chevron.left", "Mover \(songTitle) antes", isDisabled: index == 0) {
                await store.moveSetlistItem(fromIndex: index, toIndex: max(0, index - 1))
            }
            editButton("chevron.right", "Mover \(songTitle) después", isDisabled: index >= totalCount - 1) {
                await store.moveSetlistItem(fromIndex: index, toIndex: min(totalCount - 1, index + 1))
            }
            if let song {
                editButton("pencil", "Editar los datos de \(songTitle)") { store.editingMetadataSong = song }
            }
            editButton("xmark", "Quitar \(songTitle) del setlist", color: LiveTheme.accentDanger) {
                await store.removeSetlistItem(item.id)
            }
        }
        .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(LiveTheme.elevatedSurface))
        .padding(3)
    }

    private func editButton(
        _ symbol: String,
        _ title: String,
        color: Color = LiveTheme.textSecondary,
        isDisabled: Bool = false,
        action: @escaping @MainActor () async -> Void
    ) -> some View {
        Button {
            Task { await action() }
        } label: {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(color.opacity(isDisabled ? 0.4 : 1))
                .frame(width: 24, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .help(title)
        .accessibilityLabel(title)
    }

    private func toggleTransitionMode() {
        let nextMode: SongTransitionMode = item.transitionMode == .waitAtNext ? .continueToNext : .waitAtNext
        Task {
            await store.setItemTransitionMode(nextMode, forItem: item.id)
        }
    }
}
