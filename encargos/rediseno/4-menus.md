# Encargo 4 — Menús y ventanas secundarias (sección 8)

Lee primero `encargos/rediseno/REGLAS.md`. No depende de los encargos 2 y 3.

Archivos, todos en `App/Sources/SecuenciasAppCore/Views/`: `CueEditorSheet.swift`, `AudioRoutingSheet.swift`, `VoiceManagerSheet.swift`, `PulseSetupSheet.swift`, `RemoteControlSheet.swift`, `DiagnosticsSheet.swift`, `SongMetadataEditorSheet.swift`, `LibrarySidebarView.swift` y `SheetComponents.swift` (nuevo).

**Ya existe, no lo rehagas:** «Editar indicación» ya es una lista de filas con menús desplegables que el usuario aprobó. Es el modelo para las demás.

1. Saca a `SheetComponents.swift` lo reutilizable: fila etiqueta/valor, separador, encabezado, pie con una acción principal verde y Cancelar.
2. En «Editar indicación», agrupa Copiar, Duplicar y Eliminar en un menú de tres puntos y oculta lo que no aplica con «Solo conteo». Nada más.
3. Aplica las mismas filas a las otras ventanas sin quitar opciones: lo poco usado va dentro de una sección plegable. Acciones destructivas en rojo y con su confirmación actual.
