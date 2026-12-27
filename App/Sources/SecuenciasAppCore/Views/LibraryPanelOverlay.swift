import SwiftUI

/// Biblioteca dibujada dentro de la ventana, pegada a su borde derecho.
/// No usar `.popover`: se centraba en el botón y salía de la ventana cuando no estaba maximizada.
struct LibraryPanelOverlay: View {
    static let idealSize = CGSize(width: 340, height: 420)
    static let margin: CGFloat = 10

    let store: AppSessionStore
    let onClose: () -> Void

    static func panelSize(in available: CGSize) -> CGSize {
        CGSize(
            width: max(0, min(idealSize.width, available.width - margin * 2)),
            height: max(0, min(idealSize.height, available.height - margin * 2))
        )
    }

    var body: some View {
        GeometryReader { proxy in
            let size = Self.panelSize(in: proxy.size)
            ZStack(alignment: .topTrailing) {
                // Un clic fuera cierra el panel sin mover la canción ni los faders.
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture(perform: onClose)
                    .accessibilityHidden(true)

                LibrarySidebarView(store: store)
                    .frame(width: size.width, height: size.height)
                    .background(LiveTheme.canvasBackground)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(LiveTheme.borderStrong, lineWidth: 1)
                    )
                    .shadow(color: .black.opacity(0.55), radius: 16, y: 6)
                    .background {
                        Button("Cerrar biblioteca", action: onClose)
                            .keyboardShortcut(.cancelAction)
                            .opacity(0)
                            .accessibilityHidden(true)
                    }
                    .padding(Self.margin)
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("library-panel")
            }
        }
    }
}
