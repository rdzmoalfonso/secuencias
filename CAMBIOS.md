# Cambios para quien continúe el código

Leer antes de empezar un encargo, junto con las reglas de `AGENTS.md`. Lo más reciente va arriba. Partir siempre de lo último de `main`. No partir del código 0.4.0 ni de los releases `v0.4.0-build.*`: son del 25 de diciembre, anteriores al rediseño.

## 0.5.0 · «Descargar e instalar» no cerraba la app (30 de diciembre)

- Descargaba bien, pero `NSApp.terminate` no cierra una app con una hoja abierta: solo suena el error, y la instalación se quedaba esperando. Ahora `UpdaterSheet` cierra su ventana antes de terminar. Las builds 5, 7 y 8 tienen la falla: la siguiente versión se instala a mano.
- Cada intento usa nombres temporales propios, para que dos instalaciones a la vez no se borren entre sí.
- Comprobado en la Mac con una copia de prueba: búsqueda, descarga, cierre, reemplazo y reapertura reales, de la build 7 a la 8.

## 0.5.0 · Menú general del engrane categorizado (30 de diciembre)

- Se reorganizó `settingsGearMenu` en `App/Sources/SecuenciasAppCore/Views/MainLiveView.swift` usando secciones nativas (`Section`):
  - **Canción actual** (solo en Edición con canción cargada): `Editar canción, BPM y tonalidad…` y `Pulso y tiempo «1»…` (muestra `(Confirmar «1»)…` si falta confirmar el tiempo 1).
  - **Audio y voces** (o **Audio y salidas** en Modo en vivo): `Salidas de audio y tono de prueba…`, `Usar estas salidas para canciones nuevas` (solo Edición con canción e interfaz activa) y `Voces e indicaciones…` (solo Edición).
  - **Conexión y sistema**: `Control remoto` (con estado y teléfonos conectados) y `Diagnóstico` (con underruns y errores de disco).
  - **Aplicación**: `Buscar actualizaciones…`.
- Se actualizaron `gearMenuHelpText` y `gearMenuAccessibilityLabel` para reflejar todas las categorías. No se quitó ninguna opción ni se modificó el comportamiento en Modo en vivo.
- Sin comprobar localmente: este entorno es Linux sin Swift/macOS, así que no se corrieron `swift test` aquí ni se revisó visualmente en macOS. La verificación queda en GitHub Actions (`build-macos.yml`) y prueba manual en la Mac.

## 0.5.0 · Trabajo de Antigravity sobre Consola ajustes 16 (30 de diciembre)

- Entraron de `main` (`5f4653a` a `fc123d0`): actualizador desde GitHub Releases, sus pruebas, compilación y publicación con GitHub Actions, firma con certificado, `.dmg` y `.zip`.
- El actualizador se abre desde el engrane y desde el menú de la app. No se agregó el botón a la barra superior, por el diseño minimalista.
- Versión 0.5.0 para que los releases 0.4.0, que son código viejo, nunca se ofrezcan como actualización.
- Instalación: se copia y verifica la versión nueva junto a la instalada antes de intercambiarlas; si falla, queda la actual. Se vuelve a comprobar que nada suene después de descargar. Si la app instalada tiene certificado, la nueva debe traer el mismo.
- Ya no se copian voces de la app vieja dentro de la nueva (rompía la firma): los audios universales están en git, y el empaquetador falla si falta alguno. Pendiente en `build-macos.yml`: quitar `ALLOW_MISSING_CUE_WAVS` (ya no hace nada) y la nota que dice que los audios no se incluyen; requiere permiso `workflow` de GitHub.
- `build_release_app.sh` no reemplaza una app existente fuera de GitHub Actions; usar `SECUENCIAS_DIST_DIR`.
- Publicada como `v0.5.0-build.7`: las pruebas y el empaquetador pasaron en GitHub Actions. Sin comprobar: una actualización real de punta a punta y el uso con la interfaz de audio.

## Rediseño en curso

Pedido por el usuario el 27 de diciembre. Especificación, imagen y encargos por partes en `encargos/rediseno/`. Respaldo: `App/dist/Consola ajustes 7` (commit `f574a52`).

### Parte 1 · Estilo, barra superior y setlist (probada)

- Paleta nueva en `LiveTheme`; `MusicalStatusView` muestra canción, sección actual, próxima y cuenta mm:ss. En ventanas angostas retira primero el nombre de la canción (`ViewThatFits`).
- Setlist de 40 pt, contraíble y reordenable arrastrando solo en edición.
- Claude corrigió después de Antigravity: el cálculo de `MusicalStatusView` salió de `body` a `currentSnapshot()` porque no compilaba.

### Parte 2 · Onda e indicaciones (probada)

- La onda se dibuja dos veces, gris y verde, y la verde se recorta con un contenedor aislado que sigue al cabezal. Cabezal blanco.
- Franja propia de indicaciones (`CueMarkerLayout.computeStrip`): dos filas, abreviaturas y grupos «+N». `IsolatedLiveCueRow` ya no existe.
- Claude corrigió después de Antigravity: errores de compilación, y acciones de las etiquetas que podían usar una copia vieja de la indicación.
- No usar `ViewThatFits` ni calcular huellas SHA en vistas que siguen la posición: costaban unos 12 puntos de CPU al reproducir. Ver `MusicalStatusDensity`.

### Parte 3 · Mezclador, En vivo y separador (probada con audio simulado)

- Los canales ocupan todo el ancho hasta el maestro. En vivo oculta ganancia, salida y selección; reaparecen en Edición.
- Separador arrastrable entre onda y mezclador (`WaveformMixerSplitterView`), guardado en `secuencias.layout.waveformSplitRatio`; doble clic lo restablece.
- Claude corrigió después de Antigravity: canales en puntos enteros (`trackStripWidths`), pie más alto para nombres de dos renglones y la ventana de prueba a 2560, que se recortaba al tamaño de la pantalla.
- Dos pruebas anteriores se actualizaron por el cambio pedido: tope de 96 pt por canal y recorrido del fader en Edición con 2 avisos (ahora mínimo 90 pt; en En vivo, 180 pt).
- Sin comprobar: el arrastre del separador con ratón real y el audio en una interfaz física.

### Clic en las indicaciones de la franja (28 de diciembre)

- El clic, el doble clic, el arrastre y el menú los recibía siempre la última etiqueta. Causa: `.help`, `.onHover` y `.contextMenu` iban después de `.position`, que ocupa toda la franja. `.position` va siempre al final.
- Los clics simulados en las pruebas no lo detectan: comprobar con ratón real en la app compilada.

### Voces y conteos a tiempo con el click (28 de diciembre)

- Causa principal: el click solo se analizaba al pulsar «Analizar click» en «Pulso». Sin eso, el conteo iba a 120 BPM. Ahora `detectPulseIfMissing(for:)` lo analiza al cargar la canción o al agregar una indicación, y mueve al golpe más cercano las indicaciones que ya existían. No toca un pulso ya detectado o manual, ni actúa en Modo en vivo.
- Si el click va rápido, el tempo escrito en la canción o el acento de cada compás deciden si cada golpe es un tiempo.
- `detectGolpeMs` busca el comienzo de la primera vocal, no el 30 % del pico. `indicaciones.json` se recalculó igual (el «Dos» quedó en 112 ms, aprobado de oído). Las grabaciones propias se recalculan una sola vez (`realignRecordingsIfNeeded`), salvo las ajustadas a mano.
- `CueVoiceLibrary.timingAdjustmentsMs`: ajuste a mano por voz, −300 a +300 ms, en todas las canciones. Control `VoiceTimingControl` en «Editar indicación» y en «Voces», con escucha sobre click. Una versión anterior de la app borra estos ajustes si guarda las voces.
- El aviso de encime sale desde 60 ms, o desde 150 ms entre una palabra y su propio conteo.

### Doble clic en una indicación (28 de diciembre)

- `goToCueAndEdit(id:)`: lleva la canción al punto de la indicación y abre «Editar indicación». Si está sonando, sigue desde ahí. En Modo en vivo no hace nada. «Editar indicación…» del clic derecho no mueve la canción.

### Canales sin casilla

- Se quitó la casilla de la esquina de cada canal, a petición del usuario. Elegir varias pistas para darles la misma salida sigue en el clic derecho del canal.

### Biblioteca dentro de la ventana

- `LibraryPanelOverlay` sustituye al `.popover`, que salía por el borde derecho cuando la ventana no estaba maximizada. No volver al popover.
- Un clic fuera o Escape la cierra. Mientras está abierta, la rueda no hace zoom en la onda (`isGestureInputEnabled`).

### Ventana «Editar canción» (diseño del usuario)

- `SongMetadataEditorSheet` se rehízo con filas planas y menús. `SongMetadataDraft` valida y solo envía lo modificado: un tiempo sin tocar conserva su muestra exacta, porque el texto está redondeado a centésimas.
- `Song.author` es nuevo y opcional. Las canciones guardadas antes abren igual. Una versión anterior de la app también las abre, pero si guarda la biblioteca borra los autores.
- Inicio y final se escriben como `MM:SS.cc`; también se aceptan segundos sueltos.
- Para la parte 4 del rediseño: esta ventana ya está hecha, no volver a cambiarla.

## 26 de diciembre de 2026 · hechos por Claude

### Indicaciones con ordinales
- El número hablado se confundía con el conteo. Ahora son «Segundo/Tercer/Cuarto verso», «Segundo/Tercer/Cuarto coro», «Segundo puente» y «Tercer puente» (`puente-3`, nueva). No volver a poner números en los nombres.
- `verso-1`, `coro-1` y `puente-1` están retiradas de la lista y suenan como «Verso», «Coro» y «Puente». Los identificadores no cambiaron: las canciones guardadas se regeneran solas al cargarlas.
- Voz: Leticia (ElevenLabs), la misma del resto del paquete.

### Ventana en cuatro franjas
- Distribución pedida por el usuario, de arriba a abajo y a todo el ancho: controles e indicadores (`topStatusBar`), canciones (`SetlistStripView`, antes `SetlistSidebarView`), onda (`WaveformTimelineView`) y faders. Los avisos siguen al pie. Ya no hay columna izquierda; la biblioteca se abre con el botón «Biblioteca».
- Entre canciones solo existen «Esperar» y «Continuar». No hay fundido automático ni cruce entre canciones en el motor: no mostrarlos en la interfaz hasta que existan.
- `acknowledgeCueMusicOverlap()` («Enterado») cierra el aviso de salidas compartidas por canción y sesión. Las vistas usan `unacknowledgedCueMusicOverlap`. El aviso vuelve si cambian las salidas o pistas en conflicto.
- `reloadCurrentSongPreservingPosition` corre una a la vez (`cueReloadTask`). No quitarlo: dos recargas juntas dejaban la canción al inicio al pausar.

### Avisos al pie
- `MainLiveView.noticesFooter`: todos los avisos (alertas, cruce de salidas y confirmar cambio de canción) van debajo del mezclador, no arriba. Petición del usuario.

### Lo borrado dejaba sonando su conteo
- La pista nueva de indicaciones se aplica al **pausar o detener** (antes solo al detener) y `startPlayback()` espera la que esté en proceso. No quitar esa espera: sin ella se reproduce la pista vieja. En Modo en vivo no se espera nada.
- Hoja: una indicación nueva cerca del inicio empieza con opciones que caben, y los avisos de «no cabe» son uno solo con «Ajustar para que quepa».

### Hoja de indicación e indicaciones numeradas
- `CueEditorSheet` ahora es una lista de filas con menús desplegables (diseño propuesto por el usuario). No volver a la cuadrícula de botones.
- Nuevas universales: `verso-1` a `verso-4`, `coro-1` a `coro-4`, `puente-1` y `puente-2`. Sus audios se unieron a partir de las voces ya existentes. Al empaquetar hay que copiar también `App/Resources/Indicaciones`.

### Grabación de indicaciones y menú
- `CueVoiceRecorder.swift`: se guarda cada entrada por separado y se elige una al detener. **No volver a pasar de varios canales a mono con `AVAudioConverter`**: con más de 2 canales entrega silencio (probado con 6, como la MiniFuse 4).
- `makeCaptureTapBlock(storage:)` cambió de firma y `stopRecording()` devuelve `CueVoiceTake?`.
- `Views/CueVoiceControls.swift` (nuevo): selector de micrófono y entrada, medidor y menú de clic derecho. Lo comparten `CueEditorSheet` y `VoiceManagerSheet`.
- `AppSessionStore+Cues.swift`: `renameCustomPhrase` y `deleteCustomPhrase`. Borrar quita también la indicación de todas las canciones y vacía Deshacer.

### Ajustes de uso
- Mute del maestro: `setMasterMuted`. Vive solo en la sesión; no se guarda ni cambia el nivel del fader.
- `BeatTimelineResolver.snapIfEnabled` no ajusta fuera del tramo con click. `addCue` y `moveCue` aceptan `snapToBeat`.
- «Vamp» y «Otra vez» salieron de la lista (`retiredCueIDs`), pero sus definiciones y audios se conservan para canciones que ya las usan.
- La rueda acerca y aleja la forma de onda; el gesto horizontal o Mayúsculas + rueda la desplaza.
- Los avisos se dibujan dentro de la ventana, no en un popover.
- Todo botón con `.buttonStyle(.plain)` necesita `.contentShape(Rectangle())` dentro de su etiqueta; en los menús, el recuadro completo va dentro de la etiqueta.

## Reglas del proyecto
- Los audios universales de `App/Resources/Indicaciones` sí están en git (repositorio privado). Las grabaciones propias del usuario no: viven en su biblioteca.
- No tocar la biblioteca real del usuario; probar con una copia mediante `--data-dir`.
- `App/Packaging/build_release_app.sh` reemplaza `App/dist/Secuencias.app`; para entregar versiones de prueba, usar una carpeta nueva.
