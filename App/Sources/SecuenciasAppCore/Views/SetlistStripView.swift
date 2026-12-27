import Observation
import SequenceCore
import SwiftUI

/// Formato puro de posición y metadatos de cada canción en la franja del setlist.
/// Omite cualquier dato que la canción no tenga y nunca inventa valores.
public enum SetlistItemFormatting {
    /// Número de posición en dos dígitos (`"01"`, `"02"`, …, `"10"`).
    public static func positionNumber(forIndex index: Int) -> String {
        String(format: "%02d", max(0, index) + 1)
    }

    /// Cadena de metadatos reales disponibles (`"G# · 72 BPM · 08:16"`), omitiendo los ausentes.
    public static func metadataLine(for song: Song?) -> String {
        guard let song else { return "" }
        var parts: [String] = []
        if let key = song.musicalKey, !key.rawValue.isEmpty {
            parts.append(key.rawValue)
        }
        if let bpm = song.tempoBPM, bpm.isFinite, bpm > 0 {
            parts.append("\(Int(bpm.rounded())) BPM")
        }
        let duration = song.effectiveDurationSeconds
        if duration.isFinite, duration > 0 {
            parts.append(TimeFormatting.mmss(duration))
        }
        return parts.joined(separator: " · ")
    }
}

/// Cálculo puro de índices de origen y destino al reordenar canciones del setlist mediante arrastrar y soltar.
public enum SetlistReorderHelper {
    public static func moveIndices(
        itemIDs: [UUID],
        draggingID: UUID,
        targetID: UUID
    ) -> (fromIndex: Int, toIndex: Int)? {
        guard draggingID != targetID,
              let fromIndex = itemIDs.firstIndex(of: draggingID),
              let toIndex = itemIDs.firstIndex(of: targetID) else {
            return nil
        }
        return (fromIndex, toIndex)
    }
}

/// Franja horizontal compacta del setlist: selector a la izquierda, canciones en línea (o solo la activa
/// cuando está contraída) y botón de contraer/expandir a la derecha guardado con `@AppStorage`.
public struct SetlistStripView: View {
    public static let collapsedStorageKey = "secuencias.setlist.collapsed"
    public static let expandedHeight: CGFloat = 40
    public static let collapsedHeight: CGFloat = 36

    @Bindable var store: AppSessionStore
    let onOpenLibrary: () -> Void

    @AppStorage(SetlistStripView.collapsedStorageKey) private var isCollapsed = false
    @State private var isCreateSetlistPresented = false
    @State private var newSetlistName = ""
    @State private var newSetlistTransitionMode: SongTransitionMode = .waitAtNext
    @State private var isRenameSetlistPresented = false
    @State private var renameSetlistText = ""
    @State private var isCollapseHovered = false
    @State private var dropTargetState = SetlistDropTargetState()

    public init(store: AppSessionStore, onOpenLibrary: @escaping () -> Void) {
        self.store = store
        self.onOpenLibrary = onOpenLibrary
    }

    private var stripHeight: CGFloat {
        isCollapsed ? Self.collapsedHeight : Self.expandedHeight
    }

    public var body: some View {
        HStack(spacing: 0) {
            // Encabezado compacto: selector de setlist (+ y opciones solo en Edición)
            setlistSelectorSection
                .padding(.horizontal, 10)
                .frame(width: store.isEditingLocked ? 124 : 168)
                .animation(.easeInOut(duration: 0.15), value: store.isEditingLocked)

            Rectangle()
                .fill(LiveTheme.borderSubtle)
                .frame(width: 1)

            // Contenido central: todas las canciones (expandido) o solo la activa (contraído)
            if let setlist = store.activeSetlist {
                if isCollapsed {
                    collapsedActiveSongView(setlist)
                } else {
                    expandedSongRow(setlist)
                }
            } else {
                emptySetlistsView
            }

            Rectangle()
                .fill(LiveTheme.borderSubtle)
                .frame(width: 1)

            // Botón de contraer / expandir a la derecha
            collapseToggleButton
        }
        .frame(height: stripHeight)
        .background(LiveTheme.canvasBackground)
        .animation(.easeInOut(duration: 0.16), value: isCollapsed)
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

    // MARK: - Selector de setlist (izquierda)

    private var setlistSelectorSection: some View {
        HStack(spacing: 4) {
            if store.engineState.transportState.isActivelyPlaying {
                HStack(spacing: 6) {
                    Text(store.activeSetlist?.name ?? "Sin setlist")
                        .font(LiveTypography.bodySemibold)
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
                            .font(LiveTypography.bodySemibold)
                            .foregroundStyle(LiveTheme.textPrimary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(LiveTheme.textSecondary)
                        Spacer(minLength: 0)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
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
                        .frame(width: 22, height: 24)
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
                        .frame(width: 22, height: 24)
                        .contentShape(Rectangle())
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("Opciones de setlist")
                .accessibilityLabel("Opciones de setlist")
            }
        }
    }

    // MARK: - Vista expandida (desplazamiento horizontal + reordenar arrastrando)

    private func expandedSongRow(_ setlist: Setlist) -> some View {
        let itemIDs = setlist.items.map(\.id)
        return ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 0) {
                    ForEach(Array(setlist.items.enumerated()), id: \.element.id) { index, item in
                        SetlistSongRowItem(
                            store: store,
                            dropTargetState: dropTargetState,
                            index: index,
                            item: item,
                            totalCount: setlist.items.count,
                            setlistItemIDs: itemIDs,
                            isDragEnabled: !store.isEditingLocked
                        )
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
                                .padding(.horizontal, 12)
                                .frame(maxHeight: .infinity)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("Abrir la biblioteca para agregar canciones a este setlist")
                        .accessibilityIdentifier("setlist-add-song-button")
                    }
                }
                .padding(.horizontal, 6)
            }
            .onAppear { scrollToCurrent(proxy) }
            .onChange(of: store.currentSetlistItemID) { _, _ in
                withAnimation(.easeOut(duration: 0.18)) { scrollToCurrent(proxy) }
            }
            .onChange(of: isCollapsed) { _, collapsed in
                if !collapsed {
                    withAnimation(.easeOut(duration: 0.18)) { scrollToCurrent(proxy) }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Vista contraída (solo canción activa visible junto al menú de setlist)

    @ViewBuilder
    private func collapsedActiveSongView(_ setlist: Setlist) -> some View {
        if let activeIndex = setlist.items.firstIndex(where: { $0.id == store.currentSetlistItemID })
            ?? (setlist.items.isEmpty ? nil : 0) {
            let activeItem = setlist.items[activeIndex]
            HStack(spacing: 8) {
                SetlistSongRowItem(
                    store: store,
                    dropTargetState: dropTargetState,
                    index: activeIndex,
                    item: activeItem,
                    totalCount: setlist.items.count,
                    setlistItemIDs: setlist.items.map(\.id),
                    isDragEnabled: false
                )

                Spacer(minLength: 8)

                if setlist.items.count > 1 {
                    Text("\(activeIndex + 1) / \(setlist.items.count)")
                        .font(LiveTypography.microNumericMedium)
                        .foregroundStyle(LiveTheme.textMuted)
                        .padding(.trailing, 10)
                        .help("Canción \(activeIndex + 1) de \(setlist.items.count) en el setlist")
                }
            }
            .padding(.leading, 6)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        } else {
            HStack(spacing: 10) {
                Text("Setlist vacío")
                    .font(LiveTypography.bodySmallRegular)
                    .foregroundStyle(LiveTheme.textMuted)
                if !store.isEditingLocked {
                    Button(action: onOpenLibrary) {
                        Label("Agregar canción", systemImage: "plus")
                            .font(LiveTypography.bodySmallSemibold)
                            .foregroundStyle(LiveTheme.textSecondary)
                            .padding(.horizontal, 8)
                            .frame(maxHeight: .infinity)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Abrir la biblioteca para agregar canciones a este setlist")
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        }
    }

    private var emptySetlistsView: some View {
        HStack(spacing: 12) {
            Text("Sin setlists creados")
                .font(LiveTypography.bodySmallSemibold)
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

    private var collapseToggleButton: some View {
        Button {
            withAnimation(.easeInOut(duration: 0.16)) {
                isCollapsed.toggle()
            }
        } label: {
            Image(systemName: isCollapsed ? "chevron.down" : "chevron.up")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(isCollapseHovered ? LiveTheme.textPrimary : LiveTheme.textSecondary)
                .frame(width: 34)
                .frame(maxHeight: .infinity)
                .background(isCollapseHovered ? LiveTheme.hoverRowSurface : Color.clear)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.15)) {
                isCollapseHovered = hovering
            }
        }
        .help(isCollapsed ? "Expandir setlist para ver todas las canciones" : "Contraer setlist y mostrar solo la canción activa")
        .accessibilityLabel(isCollapsed ? "Expandir setlist" : "Contraer setlist")
        .accessibilityIdentifier("setlist-collapse-button")
    }

    private func scrollToCurrent(_ proxy: ScrollViewProxy) {
        if let id = store.currentSetlistItemID {
            proxy.scrollTo(id, anchor: .center)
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
        .background(LiveTheme.panelBackground)
        .preferredColorScheme(.dark)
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
        .background(LiveTheme.panelBackground)
        .preferredColorScheme(.dark)
    }
}

// MARK: - Qué pasa entre una canción y la siguiente (compacto en una línea)

private struct TransitionMenu: View {
    let store: AppSessionStore
    let item: SetlistItem

    @State private var isHovered = false

    var body: some View {
        let continues = item.transitionMode == .continueToNext
        let label = HStack(spacing: 3) {
            Image(systemName: continues ? "arrow.right" : "pause")
                .font(.system(size: 10, weight: .bold))
            Text(continues ? "Continuar" : "Esperar")
                .font(LiveTypography.microMedium)
                .lineLimit(1)
        }
        .foregroundStyle(
            continues
                ? LiveTheme.accentPlay
                : (isHovered && !store.isEditingLocked ? LiveTheme.textPrimary : LiveTheme.textMuted)
        )
        .padding(.horizontal, 7)
        .frame(maxHeight: .infinity)
        .background(
            isHovered && !store.isEditingLocked ? LiveTheme.hoverRowSurface : Color.clear
        )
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
            .onHover { hovering in
                withAnimation(.easeInOut(duration: 0.14)) {
                    isHovered = hovering
                }
            }
            .help("Al terminar esta canción: \(item.transitionMode.displayNameES)")
            .accessibilityLabel("Al terminar la canción: \(item.transitionMode.displayNameES)")
        }
    }
}

/// Estado observable aislado en el hilo principal para resaltar un único destino de soltado a la vez.
@MainActor
@Observable
private final class SetlistDropTargetState {
    var targetedItemID: UUID?
}

// MARK: - Elemento compacto de canción en la franja horizontal

private struct SetlistSongRowItem: View {
    @Bindable var store: AppSessionStore
    let dropTargetState: SetlistDropTargetState
    let index: Int
    let item: SetlistItem
    let totalCount: Int
    let setlistItemIDs: [UUID]
    let isDragEnabled: Bool

    @State private var isHovered = false

    private var isDropTargeted: Bool {
        dropTargetState.targetedItemID == item.id
    }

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

    private var positionNumber: String {
        SetlistItemFormatting.positionNumber(forIndex: index)
    }

    private var metadataLine: String {
        SetlistItemFormatting.metadataLine(for: song)
    }

    private var rowBackground: Color {
        if isDropTargeted && isDragEnabled {
            return LiveTheme.accentGreen.opacity(0.12)
        }
        if isArmedSwitch {
            return LiveTheme.accentWarning.opacity(0.16)
        }
        if isCurrent {
            return LiveTheme.selectedRowSurface
        }
        if isHovered {
            return LiveTheme.hoverRowSurface
        }
        return .clear
    }

    private var bottomAccentColor: Color? {
        if isArmedSwitch { return LiveTheme.accentWarning }
        if isCurrent { return LiveTheme.accentGreen }
        return nil
    }

    private var status: (text: String, color: Color)? {
        if isArmedSwitch { return ("Confirmar", LiveTheme.accentWarning) }
        if isCurrent {
            switch store.engineState.transportState {
            case .playing: return ("Sonando", LiveTheme.accentPlay)
            case .paused, .pausing: return ("En pausa", LiveTheme.accentPause)
            case .stopped, .stopping: return nil
            }
        }
        if isNext {
            return store.engineState.isNextSongPreloaded
                ? ("Siguiente", LiveTheme.textSecondary)
                : ("Cargando…", LiveTheme.accentWarning)
        }
        return nil
    }

    private var rowHelpText: String {
        var parts = ["\(positionNumber) \(songTitle)"]
        if !metadataLine.isEmpty {
            parts.append(metadataLine)
        }
        if let song {
            parts.append(song.timeSignature.description)
        }
        parts.append(item.transitionMode.displayNameES)
        if isNext {
            parts.append(store.engineState.isNextSongPreloaded ? "Siguiente (lista)" : "Siguiente (cargando)")
        }
        if isDragEnabled {
            parts.append("Arrastra para reordenar")
        }
        return parts.joined(separator: " • ")
    }

    var body: some View {
        Button {
            Task { await store.requestSelectSetlistItem(item.id) }
        } label: {
            rowLabel
        }
        .buttonStyle(.plain)
        .modifier(
            SetlistItemDragModifier(
                isEnabled: isDragEnabled,
                itemID: item.id,
                setlistItemIDs: setlistItemIDs,
                store: store,
                dropTargetState: dropTargetState
            )
        )
        .overlay(alignment: .trailing) {
            if isHovered, !store.isEditingLocked {
                editButtons
                    .padding(.trailing, 4)
            }
        }
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.14)) {
                isHovered = hovering
            }
        }
        .onChange(of: store.isEditingLocked) { _, locked in
            if locked {
                dropTargetState.targetedItemID = nil
            }
        }
        .help(rowHelpText)
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
        .accessibilityLabel(accessibilitySummary)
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

    private var accessibilitySummary: String {
        var parts = ["\(positionNumber) \(songTitle)"]
        if !metadataLine.isEmpty { parts.append(metadataLine) }
        if let status { parts.append(status.text) }
        return parts.joined(separator: ", ")
    }

    private var rowLabel: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(positionNumber)
                .font(LiveTypography.bodySmallNumeric)
                .foregroundStyle(isCurrent ? LiveTheme.textPrimary : LiveTheme.textMuted)

            Text(songTitle)
                .font(isCurrent ? LiveTypography.bodySemibold : LiveTypography.bodyRegular)
                .foregroundStyle(isCurrent || isHovered ? LiveTheme.textPrimary : LiveTheme.textSecondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: 210, alignment: .leading)

            if !metadataLine.isEmpty {
                Text(metadataLine)
                    .font(LiveTypography.microNumericMedium)
                    .foregroundStyle(isCurrent ? LiveTheme.textSecondary : LiveTheme.textMuted)
                    .lineLimit(1)
            }

            if let status {
                Text(status.text)
                    .font(LiveTypography.microBold)
                    .foregroundStyle(status.color)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(status.color.opacity(0.14))
                    )
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 12)
        .frame(maxHeight: .infinity)
        .background(rowBackground)
        .overlay(alignment: .bottom) {
            if let accent = bottomAccentColor {
                Rectangle()
                    .fill(accent)
                    .frame(height: 2.5)
            }
        }
        .overlay(alignment: .leading) {
            if isDropTargeted && isDragEnabled {
                Rectangle()
                    .fill(LiveTheme.accentGreen)
                    .frame(width: 2)
            }
        }
        .contentShape(Rectangle())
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
        .background(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(LiveTheme.controlBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .strokeBorder(LiveTheme.borderSubtle, lineWidth: 1)
        )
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
                .frame(width: 22, height: 22)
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

/// Modificador de arrastrar y soltar activo únicamente en Modo edición.
private struct SetlistItemDragModifier: ViewModifier {
    let isEnabled: Bool
    let itemID: UUID
    let setlistItemIDs: [UUID]
    let store: AppSessionStore
    let dropTargetState: SetlistDropTargetState

    func body(content: Content) -> some View {
        if isEnabled {
            let payload = itemID.uuidString
            let targetID = itemID
            let allIDs = setlistItemIDs
            let targetStore = store
            let targetDropState = dropTargetState
            content
                .draggable(payload)
                .dropDestination(for: String.self) { droppedIDs, _ in
                    guard let raw = droppedIDs.first,
                          let sourceID = UUID(uuidString: raw),
                          let move = SetlistReorderHelper.moveIndices(
                              itemIDs: allIDs,
                              draggingID: sourceID,
                              targetID: targetID
                          ) else {
                        return false
                    }
                    Task { @MainActor in
                        targetDropState.targetedItemID = nil
                        await targetStore.moveSetlistItem(fromIndex: move.fromIndex, toIndex: move.toIndex)
                    }
                    return true
                } isTargeted: { targeted in
                    Task { @MainActor in
                        if targeted {
                            targetDropState.targetedItemID = targetID
                        } else if targetDropState.targetedItemID == targetID {
                            targetDropState.targetedItemID = nil
                        }
                    }
                }
        } else {
            content
        }
    }
}
