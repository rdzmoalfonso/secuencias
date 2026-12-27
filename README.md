# Secuencias

Aplicación nativa para reproducción en vivo de secuencias multipista en macOS, con núcleo multiplataforma (`SequenceCore`) preparado para macOS 14+ y iPadOS 17+, sin dependencias externas ni conexión a internet.

## Estado actual: Entrega 3C + Entrega 3B Partes 2 y 3 (Consola remota y frecuencia de salida)

### Frecuencia de salida y convertidor único en C (Entrega 3B, Parte 3)
- **Sin cambios automáticos de frecuencia (`CoreAudioHALOutputBackend`, `SimulatedAudioOutputBackend`, `AudioEngine`, `AppSessionStore`, `MainLiveView`, `AudioRoutingSheet`, `DiagnosticsSheet`)**:
  - Secuencias ya no cambia la frecuencia de muestreo de ninguna interfaz sin acción explícita del usuario.
  - Si la interfaz admite **48 kHz** pero está en otra frecuencia (p. ej. 44.1 kHz), se ofrece el botón **«Cambiar a 48 kHz»** (en la barra de avisos y en *Salidas de audio y tono de prueba*) indicando que el cambio afecta a otras apps que usan ese dispositivo; pulsar **Reproducir** muestra esa opción en lugar de un error confuso.
- **Un solo convertidor en C al final de la mezcla (`SeqAudioEngine.c`)**:
  - Cuando el dispositivo no admite 48 kHz (por ejemplo un parlante Bluetooth que solo ofrece 44.1 kHz), un único convertidor polifásico en C11 (filtro FIR sinc con ventana de Kaiser de 128 coeficientes, β = 10, atenuación > 100 dB por encima de 22.05 kHz, acelerado con NEON en Apple Silicon) procesa todos los canales de salida a la vez al final de la mezcla con memoria reservada de antemano (cero reservas, cero bloqueos, cero disco, cero logs y cero Swift/Objective-C en el callback).
  - Usa avance de fase racional exacto (`uint64_t`, 160/147 para 48 → 44.1 kHz) sin deriva acumulada en canciones largas, acepta cualquier tamaño de bloque (`1, 64, 441, 512, 4096`), mantiene todas las pistas alineadas muestra a muestra (incluida la pista generada **«Indicaciones»**) sin fuga entre canales, y limpia el estado del filtro al saltar o cambiar de canción sin restos del audio anterior.
  - A **48 kHz** el convertidor queda completamente fuera del camino de señal (paso bit a bit intacto).
  - Posición, duración, recortes y fin de canción permanecen siempre en muestras de 48 kHz. La app indica claramente cuándo está convirtiendo para ensayo y, si el dispositivo es **Bluetooth**, avisa que suena con retraso.
  - Si la frecuencia cambia mientras reproduce, se detiene de inmediato con aviso y jamás elige las bocinas de la Mac automáticamente. La escucha previa de voces propias (`CueVoiceRecorder.playPreview`) sigue operando aparte sin alterar la frecuencia del dispositivo.
- **Desplazamiento vertical en consola remota (`RemoteWebClientHTML`)**:
  - `.mixer-tracks-scroll` y el botón **M** usan `touch-action: pan-x pan-y` para permitir deslizar la página hacia arriba o abajo desde nombre, dB, escala o botón **M** (incluso con el teléfono en horizontal), conservando el comportamiento exacto de los faders (`.fader-rail` en `pan-x` y maestro en `none`) y cancelando el clic de **M** si el dedo se deslizó o desplazó la vista.

### Consola por instrumento en el control remoto (Entrega 3B, Parte 2)
- **Consola táctil por pista y maestro (`RemoteWebClientHTML`, `RemoteModels`, `RemoteControlRouter`, `AppSessionStore`)**:
  - Reemplaza los volúmenes por grupo por una **consola vertical por instrumento** de la canción actual en teléfono y iPad: cada canal ofrece **fader vertical (−∞ a +6 dB)** con la misma curva y escala que la Mac, **botón M** de silencio explícito, nombre y color por tipo de instrumento, y **fader MAESTRO** fijo a la derecha.
  - Desplazamiento horizontal y vertical cómodo para el dedo con desambiguación de gestos (`touch-action: pan-x pan-y` en la fila de pistas y botón M, `touch-action: pan-x` en `.fader-rail`, `touch-action: none` en maestro, cancelación al desplazar la fila o la página, bloqueo del scroll vertical al arrastrar un fader y protección contra silencio accidental al deslizar desde M).
  - **Órdenes explícitas por `AppSessionStore`**: `setTrackVolume`, `setTrackMuted` (estado booleano deseado, nunca alternar) y `setMasterVolume`, cada una con `songId` obligatorio (si llega tras cambiar de canción, se rechaza sin tocar la nueva) y validación estricta de UUIDs, rango `[0.0, +6 dB]` y valores finitos. Se eliminó `setBusVolume` (`403 Forbidden`); tampoco se permiten cambios de gain, solo, salida, tipo, setlist, biblioteca, interfaz ni Modo en vivo.
  - **Sincronización bidireccional sin saltos**: los cambios en la Mac se ven en los teléfonos y al revés; con dos teléfonos moviendo el mismo canal gana el último valor y todos lo muestran. El cliente envía de uno en uno por pista (máximo 3 peticiones simultáneas de volumen), conservando solo el valor más reciente y aplicando siempre el final.
  - **Canal «Indicaciones» (`CueTrackSupport`)**: cuando la canción cargada incluye la pista generada «Indicaciones», aparece como un canal más justo junto a la guía. Su volumen y silencio se guardan en `CueStore` (nunca en `library.json`) a través de `AppSessionStore`; si el archivo de indicaciones está en solo lectura (versión futura, ilegible o permisos de solo lectura), responde con un error claro en español sin tocar memoria ni disco.
  - **Revocación síncrona de sesiones**: `revokeAllSessions` y `revokeSession` heredan el aislamiento del llamador e invalidan las sesiones de forma síncrona antes de ceder el actor principal, evitando que órdenes ya en cola en `@MainActor` se ejecuten tras revocar o apagar.
  - **Estado compacto y protecciones intactas**: `/api/state` mantiene una carga ligera incluso con 16 a 64 pistas (< 6 KB con 16 pistas, < 16 KB con 64 pistas), conservando apagado por defecto, código temporal con bloqueo, autenticación obligatoria, validación `Host`/`Origin`, límites de conexiones/tamaño, idempotencia, confirmación por teléfono, aviso de conexión perdida, títulos escapados y cero recursos externos.

### Indicaciones, conteos y pulso (Entrega 3C)

Sobre la consola vertical por instrumento y salidas por pista de la Entrega 3B, Secuencias añade **indicaciones musicales propias y universales, conteos alineados al pulso del click y generación atómica de la pista «Indicaciones»** sin tocar el callback en C ni cortar jamás la música en vivo:

- **Indicaciones y conteos (`CueModels`, `CueStore`, `CueSchedulePlanner`, `CueEditorSheet`)**:
  - Alta en la posición actual (detenida o sonando, fuera del Modo en vivo), más mover, copiar, duplicar, editar y borrar sobre la forma de onda con **deshacer / rehacer**. En **Modo en vivo** toda edición de indicaciones queda bloqueada con explicación.
  - Lista base de **30 indicaciones universales** (*Intro, Verso, Verso 1 a 4, Precoro, Coro, Coro 1 a 4, Puente, Puente 1 y 2, Instrumental, Solo, Interludio, Acapella, Final, Repetir, Última vez, Entra batería, Sale batería, Entra banda, Solo voces, Suave, Sube, Corte, Todos*), **conteos del 1 al 8** según el compás de la canción (1 o 2 compases, solos o tras la indicación, p. ej. *«Coro, 2, 3, 4»*) y **textos propios reutilizables** entre canciones.
  - Cada indicación guarda por separado su `id`, punto musical objetivo (`targetFrame`), anticipación (`leadIn`, 1 compás por defecto, ajustable) y conteo (`countIn`), desacoplados del audio para futuras repeticiones y saltos.
  - Avisa cuando una indicación o conteo no cabe antes de la muestra 0 (ofreciendo menor anticipación sin recortar la voz en silencio) y cuando dos voces se enciman contando su duración real.
- **Detección de pulso (`ClickPulseDetector`, `BeatTimelineResolver`, `PulseSetupSheet`)**:
  - Analiza la pista de Click fuera del hilo principal sin suponer tempo constante: soporta cambios de tempo, golpes faltantes y clicks con **subdivisiones alternando dos tonos** (p. ej. golpes cada 416.67 ms: propone 72 BPM en corcheas o 144 BPM y deja elegir cuál golpe es tiempo y cuál subdivisión).
  - Nunca adivina el tiempo **«1»** del compás sin confirmación del usuario y permite añadir varios marcadores **«1»** si cambia el compás. Si no hay click o la detección no es confiable, ofrece tempo y primer pulso a mano; el ajuste al pulso se puede apagar.
- **Voces universales y personalizadas (`UniversalCuePack`, `CueAudioIO`, `CueVoiceRecorder`, `VoiceManagerSheet`)**:
  - Usa los 30 audios definitivos en `App/Resources/Indicaciones/` (WAV mono 48 kHz 16-bit + `indicaciones.json`). El script `App/Packaging/build_release_app.sh` valida todos los archivos del índice y los copia dentro de `Secuencias.app`.
  - Detecta automáticamente por versión y suma SHA-256 cuando los audios universales cambian sin tocar código, regenerando las pistas desactualizadas al estar detenido y fuera del Modo en vivo mientras la anterior sigue sirviendo.
  - Permite grabar (pidiendo permiso de micrófono solo al pulsar Grabar, eligiendo entrada, convirtiendo sin cambiar la frecuencia del dispositivo en un tap fuera de `@MainActor` y escuchando solo por la salida de Indicaciones mediante un callback de render no aislado con bandera atómica de finalización tras sonar el último bloque, bloqueado mientras suena música) o importar voces propias, recortar silencio, nivelar sin saturar y ajustar `golpe_ms`.
  - Protege `Cues/<id>.json` (con `schemaVersion`) y `Voices/library.json` ante corrupción/truncado/archivo vacío (conservando copia con fecha en `migration-backups/` sin sobrescribir copias previas ni borrar WAVs y avisando), ante versiones futuras del esquema (solo lectura con aviso mientras la música sigue cargando) y ante errores temporales de lectura (sin tratarlos como vacíos ni sobrescribir).
  - Cualquier voz universal (incluidos los números 1–8) puede reemplazarse por una grabación propia y restaurarse sin recolocar indicaciones. Las personalizadas sin audio se graban en la misma hoja «Indicación» (Grabar, Escuchar y Agregar; micrófono y entrada seleccionables, automática por defecto, con nivel en vivo), se administran con clic derecho (escuchar, volver a grabar, importar, cambiar nombre, mostrar en Finder y borrar) y sin audio quedan como **«Falta grabar»** (se ven en pantalla, no suenan y avisan antes de entrar al Modo en vivo sin impedirlo).
- **Pista de indicaciones y canal en consola (`CueTrackRenderer`, `CueTrackSupport`, `LiveMixerView`)**:
  - Al guardar genera fuera del hilo principal y con escritura atómica (`temp` + `fsync` + `rename`) la pista mono PCM Float32 de 48 kHz del largo de la canción (`Cues/<songID>/indicaciones.wav`), reproducida por el motor como una pista más sin modificar pistas importadas ni mezclar en el callback C.
  - Editar mientras suena guarda al momento, muestra **«Se oirá al detener y volver a reproducir»** sin cortar la música y aplica la pista nueva automáticamente al detener. En Modo en vivo nunca se regenera nada: al cambiar a la siguiente canción se usa la precargada tal como está aunque su pista de indicaciones haya quedado vieja; fuera del Modo en vivo se regenera antes de cargar.
  - Canal **«Indicaciones»** en la consola con salida propia (hereda por defecto la de la pista de Guía de esa canción o la predeterminada de Guía), cuenta como guía para el fade y se silencia aparte de la guía original. En Mac y control remoto los canales se presentan en orden unificado (**Guía → Indicaciones → Click → resto de instrumentos** en su orden original, sin alterar `Song.tracks`, el motor ni `library.json`). El fader **MAESTRO** queda fijado a la derecha fuera del desplazamiento horizontal de las pistas.
- **Pantalla en vivo plana de consola (`MainLiveView`, `WaveformTimelineView`, `SetlistSidebarView`, `LiveMixerView`, `LiveLayoutMetrics`)**:
  - Estética plana casi negra (`#0B0B0C`) sin tarjetas, sombras ni degradados; zonas separadas por líneas de 1 pt (blanco al 14 %) y verde (`#4ADE80`) como único acento de interfaz (naranja solo para avisos/pausa, rojo para errores/saturación/borrado; colores por instrumento conservados).
  - **Barra superior delgada fija** (antes de los avisos, sin moverse): a la izquierda transporte solo de iconos sin caja (**Inicio**, **Reproducir / Pausar** en círculo verde de 34 pt, **Siguiente** naranja al armarse y **Fade** verde al activarse), línea vertical, canción actual con estado y lápiz de edición, y canción siguiente discreta (oculta si no hay siguiente); a la derecha estado/nombre de la interfaz, línea vertical, botón **Edición / En vivo** (relleno verde inconfundible en vivo) y menú de engranaje (**Salidas de audio y tono de prueba**, **Control remoto** con estado y número de teléfonos, **Diagnóstico** con underruns y punto rojo ante problemas).
  - **Setlist y Biblioteca planos**: pestañas de texto con línea inferior verde en la activa, selector de setlist compacto con botón `+` y menú de opciones, y filas planas compactas (título, `4/4 · Esperar` editable y duración a la derecha; barra verde de 3 pt y gris suave en la actual; controles de subir/bajar/quitar al pasar el cursor en edición, siempre en menú contextual y accesibilidad).
  - **Forma de onda con regla de tiempo y zoom en modo edición (`WaveformTimelineView`, `WaveformViewport`, `WaveformGenerator`)**: relojes grandes de peso regular con dígitos tabulares (sin rótulos visibles, conservados en ayuda y accesibilidad), indicación actual (26–30 pt) y próxima (20–24 pt) en grande sin recuadro en el centro, regla de tiempo adaptativa (`WaveformTimeRuler`) sobre la onda gris claro, cabezal verde con punto superior, marcadores escalonados y `cueActionsToolbar` plana con iconos, texto, controles compactos de zoom (`Ver todo`, `−`, `+`) y avisos. En **modo edición** permite acercar/alejar (ventana mínima de 4 s) con la rueda del ratón, dos dedos en vertical, pellizco y botones `−`/`+` (anclados al cabezal si es visible o al centro), desplazarse con dos dedos en horizontal, `Mayúsculas`+rueda o la barra delgada inferior de posición, y avanzar por páginas al reproducir con zoom (deteniendo el seguimiento si el usuario se desplaza manualmente hasta volver a reproducir o saltar). Al acercar por primera vez en modo edición (nunca mientras suena, cancelando sin archivos parciales si inicia la reproducción) genera picos de detalle (~20 ms por barra, hasta 60 000 barras) en una caché separada (`<id>.detail.json`) sin alterar la caché de 420 barras (`<id>.json`). En **Modo en vivo** muestra siempre la canción completa sin controles de zoom.
  - **Mezclador plano con Grupo de Dirección y 17 canales a 1440 pt**: sin encabezado (salidas, tono y plantilla de salidas en el engranaje); canales sin caja separados por líneas de 1 pt; **Grupo de Dirección** (Guía, Indicaciones y Click por categoría) con fondo continuo sutilmente más claro y 8 pt de separación antes del primer canal musical; perilla de ganancia sin texto `GAIN` (conservado en ayuda y accesibilidad), fader con capuchón blanco y color del instrumento debajo, dB (12 pt), M/S (13 pt bold), selector de salida con borde fino, nombre en blanco (13 pt; clic o clic derecho para cambiar el tipo de pista) y barra de 4 pt en el color del instrumento; **MAESTRO** en verde, con Mute general (`M`, no se guarda al cerrar), fijado a la derecha tras un separador más marcado.
  - `LiveLayoutMetrics` reserva altura para barras de desplazamiento horizontales fijas (`NSScroller.Style.legacy`), verificada con **17 canales completos** (incluyendo «Indicaciones» y la separación del Grupo de Dirección) más **MAESTRO** sin desplazamiento horizontal a `1440 × 790` (y con desplazamiento horizontal a `1120 × 700`), con 0 y 2 avisos, en edición y en vivo.

## Base de la Entrega 3B, Parte 1 (Salidas por pista y consola vertical por instrumento)

Sobre el núcleo `Packages/SequenceCore` y la app macOS en `App/`, Secuencias reemplaza la mezcla por buses por una **consola vertical por instrumento** y **salidas asignables directamente en cada pista**, sin cortes de audio en vivo:

- **Salidas por pista (`SeqAudioEngine.c`, `AudioEngine`, `RoutingStore`, `LiveMixerView`)**:
  - Cada pista elige directamente cualquier salida mono, par estéreo adyacente o **«Sin salida»** del dispositivo activo (mostrando número y nombre real de Core Audio si existe, p. ej. `3`, `3–4 Aux`), sin límite de 6 destinos y permitiendo salidas compartidas.
  - Los 6 buses dejan de intervenir en el sonido: toda la ganancia, el ruteo, el solo, el mute y el fade operan directamente por pista en el callback C11 (cero reservas, cero bloqueos, cero disco, cero Swift/ObjC). Click y Guía nunca bajan con el fade, salgan por donde salgan.
  - Cambio de salida en vivo con rampa anti-chasquido; selección múltiple (clic derecho en el canal) para asignar la misma salida a varias pistas a la vez; las canciones precargadas usan sus propias rutas y volúmenes desde la primera muestra incluso en paso continuo (`continueToNext`).
  - Guardado atómico por canción y por dispositivo, con plantillas por interfaz (**«Usar estas salidas para canciones nuevas»**, con resolución de conflictos si un mismo tipo tiene salidas distintas) y sin tocar canciones existentes.
  - Salidas inexistentes en la interfaz dejan esa pista en silencio con aviso claro (nunca la reenvían a otra salida). Corregir el tipo de instrumento nunca altera una salida ya asignada.
- **Rutas predeterminadas seguras (`DefaultRoutingFactory`) y aviso de superposición**:
  - 1 salida: todo en 1; 2 salidas: 1 Click/Guía, 2 música; 3 salidas: 1 Click/Guía, 2–3 música estéreo; 4–9 salidas: 1 Click, 2 Guía, 3–4 toda la música (nunca asigna automáticamente desde 5 en adelante); 10+ salidas: 1 Click, 2 Guía, 3–4 batería/percusión, 5–6 bajo/loops, 7–8 teclas/pads/guitarras, 9–10 voces/efectos/demás (nunca asigna por encima de 10).
  - Aviso visible en la pantalla principal (también en Modo en vivo, sin tapar controles) cuando Click o Guía comparten salida con música, con botón **«Usar rutas recomendadas»** y vista previa de confirmación fuera del Modo en vivo.
  - Panel **Salidas de audio y tono de prueba (`AudioRoutingSheet`)**: selección de interfaz, nota sobre salidas virtuales/digitales, tabla resumen `Salida → Pistas` de la canción actual y tono de prueba de bajo nivel (-20 dBFS).
- **Consola vertical por instrumento (`LiveMixerView`, `ConsoleMeterStore`)**:
  - Mezclador plano a todo el ancho de la ventana en orden unificado (**Guía → Indicaciones → Click → resto de instrumentos**), con **Grupo de Dirección** diferenciado por categoría con fondo continuo sutil y 8 pt antes del primer canal musical, ancho adaptable por canal (74 a 96 pt según el espacio disponible; en 1440 pt caben 17 canales y el maestro sin desplazamiento horizontal; desplazamiento horizontal en ventanas más angostas o con más pistas) y **fader MAESTRO** verde fijado a la derecha.
  - Cada canal vertical incluye, de arriba abajo: perilla de ganancia (-12 a +12 dB, 0 dB por defecto), **fader vertical** (-∞ a +6 dB; hasta +18 dB combinados en el motor) con capuchón blanco, color del instrumento debajo del capuchón y **medidor post-fader** al lado, escala `0 / -12 / -24 / -48` e indicador de saturación reiniciable al tocar, lectura en dB (12 pt), botones **M** y **S** (13 pt bold), selector compacto de salida con borde fino (`1–2`, `3`, `Sin salida`, con nombre completo en ayuda y accesibilidad) y pie con nombre del instrumento en blanco (13 pt semibold, hasta 2 líneas; clic o clic derecho para cambiar el tipo de pista) y barra de 4 pt en el color del instrumento. Doble clic en perilla o fader vuelve a 0 dB.
  - **Fader maestro vertical** al final de la fila: afecta todas las salidas, se guarda por dispositivo y vale 0 dB por defecto.
  - Medidores post-fader publicados desde el callback con atómicos sin bloqueos y leídos a <= 30 fps en un almacén aislado (`ConsoleMeterStore`, sin redibujar toda la ventana y con costo mínimo si nadie lee).
  - En **Modo en vivo** siguen disponibles faders de pista, fader maestro, **M** y **S**; **GAIN**, salida y tipo quedan bloqueados con explicación.
- **Migración automática segura v1 → v2 (`WorkspaceMigrator`)**:
  - Respalda los archivos originales en `migration-backups/v1-to-v2/` antes de modificar nada; si después de completar la migración aparece un archivo v1 nuevo, guarda otro respaldo con fecha y hora sin tocar los anteriores y migra desde el archivo actual.
  - Trata `library.json` y `routing.json` por separado para conservar rutas v2, maestro y plantillas sin duplicar volúmenes de grupo; conserva intacto y avisa cualquier archivo dañado; rechaza sin abrir ni sobrescribir archivos con `schemaVersion` de una versión futura.
  - Si alguna carpeta de `Songs/` no está en el catálogo al abrir, no se borra: se mueve a `recovered-audio/<fecha>/` dentro de los datos de la app y se muestra un aviso claro.
  - Cada pista hereda la salida de su grupo anterior en cada dispositivo guardado (que también queda como plantilla del dispositivo) y suma el volumen/mute del grupo del último dispositivo seleccionado (compensando con GAIN si supera +6 dB) para que suene igual tras migrar, avisando si otro dispositivo tenía mezcla distinta.
- **Control remoto (`LocalRemoteServer`, `RemoteControlRouter`, `RemoteWebClientHTML`)**:
  - Límite por dirección elevado a **8 de las 16 conexiones globales** (`maxConnectionsPerRemoteAddress = 8`), y la página web limita a **3** las peticiones simultáneas de volumen dejando siempre cupo para reproducir, pausar y estado.
  - Consola vertical por instrumento (fader −∞ a +6 dB, botón **M** explícito, nombre y color por tipo, canal **«Indicaciones»** junto a la guía y fader **MAESTRO** al final) con `setTrackVolume`, `setTrackMuted` y `setMasterVolume` (`setBusVolume` eliminada).

### Aplicación macOS (`App/` — R5 e integración R1–R4)
- **Pantalla en vivo de alto contraste (`MainLiveView`)**:
  - **Canción actual y siguiente** visibles en todo momento, con título grande, tempo (BPM), compás, tono, cantidad de pistas, comportamiento al terminar y estado de precarga de la siguiente canción.
  - **Tiempo transcurrido (`MM:SS`) y restante (`-MM:SS`)** en SF Pro con dígitos tabulares (`.monospacedDigit()`).
  - **Forma de onda interactiva (`WaveformTimelineView`, `WaveformViewport`, `WaveformGenerator`)**: generada en streaming desde los archivos PCM 48 kHz en bloques pequeños (sin cargar canciones completas en RAM) con caché estándar de 420 barras (`<id>.json`) y caché separada de detalle a ~20 ms por barra (`<id>.detail.json`, hasta 60 000 barras, calculada solo al acercar en modo edición y nunca mientras suena); muestra regla de tiempo adaptativa, zonas de recorte inicio/final, indicador superior de Click/Guía, cabezal en vivo, búsqueda por clic o arrastre, zoom/desplazamiento con trackpad/rueda/botones y barra inferior de posición en modo edición, y vista completa fija en Modo en vivo.
  - **Barra superior fija de operación en vivo**: ubicada a todo el ancho en la parte superior y antes de los avisos (nunca cambia de lugar cuando aparece o desaparece un aviso), con transporte de iconos sin caja (**Inicio**, **Reproducir / Pausar** en círculo verde de 34 pt, **Siguiente** con segunda pulsación en naranja y **Fade** con curva `FadeCurveIcon` verde al activarse), canción actual y siguiente, interfaz de audio, botón **Edición / En vivo** y menú de engranaje (**Salidas de audio y tono de prueba**, **Control remoto** y **Diagnóstico**).
  - **Atajos de teclado en vivo**: **`Espacio`** para reproducir o pausar y **`F`** para activar/restaurar el fade de pistas musicales (ventana única `Window` y un solo monitor de teclado; ignorados automáticamente al escribir en campos de texto, con hojas modales/alertas abiertas o durante una carga de canción).
  - **Modo en vivo (`MODO EN VIVO`)**: bloquea toda edición destructiva o estructural (importación, metadatos, setlists, reordenamiento, categorías y asignación de salidas) y activa la prevención de reposo de la Mac (`SystemSleepPreventionController`). Tras una desconexión, con el motor detenido, seleccionar una interfaz de audio sigue disponible incluso en Modo en vivo.
  - **Protección contra cortes accidentales durante la reproducción**:
    - Cambiar de canción mientras otra está sonando exige una **segunda pulsación** sobre la misma canción (con aviso visual claro y expiración automática de 5 s). Cuando está detenida o pausada, cambia con una sola pulsación. Las cargas rápidas seguidas se serializan para mantener siempre sincronizados pantalla y motor.
    - Mientras hay música sonando (o en transición a pausa/detención), se rechazan con aviso en español las ediciones que cortarían o desligarían la canción actual (quitar el elemento actual, crear/duplicar/borrar el setlist activo, cambiar de setlist, borrar de biblioteca la canción que suena, cambiar inicio/final de la canción actual o cambiar a otra interfaz de audio). Las ediciones que no afectan la canción actual (como agregar, reordenar o quitar otras canciones) siguen permitidas y actualizan la canción siguiente precargada.
    - Con un setlist vacío o sin canción actual, Reproducir (botón, menú y barra espaciadora) nunca dispara una canción anterior del motor.
    - Si hay música sonando o el Modo en vivo está activo, cerrar la ventana o salir (`Cmd+Q`) pide confirmación en español con **«Cancelar»** como opción por defecto, sin bloquear el apagado ni el cierre de sesión del sistema.
  - **Mezclador integrado (`LiveMixerView`)**: consola vertical a todo el ancho por pista (perilla GAIN -12..+12 dB, fader vertical -∞..+6 dB con envío continuo <= 50 ms y guardado aparte, medidor post-fader aislado <= 30 fps con indicador de saturación, M, S, selector directo de salida con asignación múltiple y tipo de instrumento sobre color) más fader maestro vertical por dispositivo.
- **Gestión completa de Biblioteca, Setlists, Salidas y Diagnóstico**:
  - Importación por carpeta (individual o por lotes, A6) fuera del hilo principal con barra de progreso y reporte claro de archivos incompatibles o dañados sin afectar a las demás canciones.
  - Edición de metadatos de canción (título, tempo, compás, tono, inicio y final) y corrección de categorías/buses de pista.
  - Gestión completa de setlists: crear, renombrar, duplicar, reordenar, borrar **con confirmación explícita**, cambiar modo de transición (*Esperar en la siguiente* / *Continuar con la siguiente*) y recuperación automática del último setlist siempre detenido (R2 / A5).
  - Panel **Salidas de audio y tono de prueba (`AudioRoutingSheet`)**: permite elegir cualquier interfaz reconocida por macOS, muestra el aviso sobre salidas virtuales/digitales, presenta la tabla resumen `Salida → Pistas` de la canción actual y ofrece **Tono de prueba de bajo nivel (-20 dBFS)** por salida, bloqueado durante la reproducción.
  - Panel **Diagnóstico (`DiagnosticsSheet`)**: muestra underruns, muestras perdidas, llenado mínimo de buffer, duración de callbacks (µs), reloj de 48 kHz, estado de conexión de interfaz, prevención de reposo y errores de lectura de disco por pista.
- **Seguridad de hilos y eventos del motor**:
  - Todas las operaciones potencialmente bloqueantes (`loadSong`, `preloadNextSong`, `activatePreloadedNextSong`, `play`, `seek`, selección de interfaz) se ejecutan en una cola serie dedicada (`AudioEngineController`) fuera del hilo principal.
  - Encuesta periódica del motor a ~20 Hz (`pollEngineTransitions`) con alertas operativas en español para desconexión (nunca cambia a las bocinas de la Mac), reconexión (espera orden del operador), frecuencia distinta de 48 kHz, salidas inexistentes, error de lectura de pista y error al cargar canción (conservando la canción anterior cargada).
- **Control remoto en red local (`RemoteControlSheet` / `LocalRemoteServer` — R6, A7, A8)**:
  - **Apagado por defecto** y ejecutado en su propia cola de red (`Network.framework`), totalmente aislado del motor y del callback de audio (si falla el Wi-Fi o se desconecta un teléfono, el audio en la Mac sigue sin interrupciones).
  - **Vinculación segura**: código criptográfico de 6 dígitos con vencimiento automático, bloqueo por intentos fallidos, límite de equipos vinculados (8) y sesiones revocables individualmente o todas a la vez.
  - **Cliente web sin internet**: servido directamente desde la Mac en español (sin recursos externos), con estado en vivo, transporte explícito (**Reproducir**, **Pausar**, **Inicio**, **Fade**), selección de canción con confirmación individual por teléfono (y cancelación en servidor) y consola táctil por pista (**fader vertical −∞ a +6 dB**, **M** explícito y **fader MAESTRO**, incluyendo el canal **«Indicaciones»**).

### Cómo usar el control remoto en el culto

1. **Encender el control remoto**: en la barra superior de **Secuencias** (en la Mac), abre el menú de engranaje → **Control remoto** y pulsa **Encender control remoto**. Verás la dirección local (por ejemplo `http://192.168.1.20:8080`) y un **código de 6 dígitos** temporal.
2. **Vincular un iPad o teléfono**:
   - Conecta el iPad o teléfono a la **misma red Wi-Fi** que la Mac (no hace falta internet).
   - Abre Safari o Chrome e ingresa la dirección mostrada en la Mac.
   - Escribe el **código de 6 dígitos** (y opcionalmente un nombre como *iPad Dirección*) y pulsa **Vincular equipo**.
   - Si el código venció o se bloqueó tras varios intentos fallidos, pulsa **Nuevo código** en la Mac.
3. **Desvincular equipos o apagar**:
   - Desde la Mac: en el panel **Control remoto**, pulsa **Desvincular** junto a un equipo específico, **Desvincular todos** para cerrar todas las sesiones manteniendo el servidor encendido, o **Apagar control remoto** para cerrar el puerto y desvincular a todos de inmediato.
   - Desde el iPad o teléfono: pulsa **Desvincular** en la esquina superior derecha.
4. **Si no conecta o muestra «Sin conexión»**:
   - El audio en la Mac **nunca se detiene** aunque se pierda el Wi-Fi; cuando el teléfono queda sin respuesta por más de 3 s, muestra **Sin conexión**, atenúa los controles y avisa que lo mostrado puede ser anterior.
   - Verifica que la Mac y el teléfono estén en la **misma red Wi-Fi** (evita redes de invitados con *aislamiento de clientes / AP isolation* o datos móviles activos).
   - Comprueba que la dirección IP y el puerto coincidan exactamente con los mostrados en la Mac (`http://...`, no `https://`).
   - Revisa en macOS **Ajustes del Sistema → Red → Firewall** que **Secuencias** tenga permiso para recibir conexiones entrantes en red local (o en **Privacidad y seguridad → Red local** si macOS lo solicita).
   - Si el panel de la Mac indica que no se detectó dirección Wi-Fi/Ethernet, conecta la Mac al router del culto y vuelve a abrir el panel; si ya hay 8 equipos vinculados, desvincula alguno para vincular uno nuevo.

- **Revisión y pruebas sin emitir sonido por hardware**:
  - Argumentos de arranque:
    - `--simulated-audio` (y opcional `--simulated-channels <N>`): abre la app con `SimulatedAudioOutputBackend` y reloj silencioso sin tocar salidas reales.
    - `--data-dir <ruta>`: usa una carpeta de biblioteca/setlists/ruteo independiente.
    - `--live-mode`: arranca con Modo en vivo activado (siempre en estado detenido).
    - `--verify-launch`: verificación rápida de arranque sin ventana ni sonido (sale con código 0).

## Base del núcleo (`Packages/SequenceCore` — Entregas 1 y 2)

- **R1 (Importación — incluye Corrección 2)**:
  - Conversión en streaming a WAV PCM Float32 de 48 kHz (WAV, MP3 obligatorios; AIFF, M4A —incluyendo HE-AAC `aach`/`aacp`—, FLAC y Opus vía Core Audio), clasificación automática en español/inglés y abreviaturas (`EG`, `AG`, `BGVS`, `Perc`, `Synth`, `Organ`), alineación con silencio y edición de metadatos.
  - **Alineación MP3 sin doble recorte (`AudioFileIntegrityValidator`, `StreamingAudioDecoder`)**: consulta `kAudioFilePropertyPacketTableInfo` para comprobar qué recorta realmente Core Audio (además de sus 529 muestras internas de decodificador) y recorta en streaming únicamente el retardo inicial (`encoderDelay`) y el relleno final (`encoderPadding`) faltantes declarados en etiquetas `LAME`/`Lavc`/`Lavf`/`GOGO`, escalados desde la frecuencia original (44.1 / 48 kHz) a 48 kHz. Los MP3 sin etiqueta LAME/Lavc se importan sin inventar recorte.
  - **Validación estricta en streaming para MP3, Ogg Opus y M4A HE-AAC**:
    - MP3: rechaza bytes inválidos al inicio (conserva tolerancia de hasta 4096 bytes exclusivamente para relleno a cero `0x00` inmediatamente tras una etiqueta ID3v2 real), rechaza archivos sin trama MPEG confirmada y exige que las tramas válidas cubran prácticamente todo el flujo de audio (descontando ID3, APE, Lyrics y Xing/Info).
    - Ogg Opus: valida página por página en streaming la firma `OggS`, número de secuencia consecutivo por flujo, CRC-32 de página y marca de fin de flujo (`EOS`) en la última página antes de decodificar, rechazando archivos truncados, con huecos intermedios o corruptos.
    - M4A HE-AAC: contempla el reloj base a la mitad de la frecuencia real (`mvhd` y `PacketTableInfo`) para aceptar archivos HE-AAC sanos (p. ej. `afconvert -f m4af -d aach`) sin relajar la detección de cajas truncadas ni de audio faltante.
- **R2 (Setlists y persistencia)**: guardado automático y atómico (`write` + `fsync` + `rename`) resistente a cierres forzados (A5), recuperación siempre detenida.
- **R3 (Motor de audio en tiempo real)**: un único callback en C11 puro (`CSequenceAudio`), un único reloj en muestras, hilo lector dedicado con `pread` y buffers circulares sin bloqueo, salida multicanal directa vía Core Audio HAL (`CoreAudioHALOutputBackend`) para 32+ canales a 48 kHz, precarga de siguiente canción, rampas anti-chasquido y prevención de reposo.
- **R4 (Mezcla y salidas)**: mezcla por pista y por bus, ruteo persistido por dispositivo (`routing.json`), predeterminados para 10+ salidas y 2 salidas, validación de canales y tono de prueba.

## Estructura del repositorio

```text
Secuencias/
├── README.md
├── Packages/
│   └── SequenceCore/
│       ├── Package.swift
│       ├── Sources/
│       │   ├── CSequenceAudio/
│       │   └── SequenceCore/
│       └── Tests/SequenceCoreTests/
└── App/
    ├── Package.swift
    ├── Packaging/
    │   ├── Info.plist
    │   ├── generate_icon.swift
    │   └── build_release_app.sh
    ├── Sources/
    │   ├── SecuenciasAppCore/
    │   └── Secuencias/
    ├── Tests/SecuenciasAppTests/
    └── dist/
        └── Secuencias.app   (generado al empaquetar Release arm64)
```

## Comandos de compilación, pruebas y empaquetado

Ejecutar desde la raíz del repositorio (`Secuencias/`):

### 1. Compilar y probar en entorno estándar

```bash
swift test --package-path Packages/SequenceCore
swift test --package-path App
swift build --package-path App -c release --arch arm64
```

### 2. Empaquetar `Secuencias.app` (Release arm64, mínimo macOS 14)

```bash
./App/Packaging/build_release_app.sh
```

Genera `App/dist/Secuencias.app` listo para copiar a la MacBook Air M1 sin necesidad de Xcode.

### 3. En entornos con aislamiento estricto de terminal (sin acceso a `/var/folders` ni `~/Library`)

```bash
mkdir -p /tmp/clang-module-cache /tmp/swiftpm-cache /tmp/swiftpm-config /tmp/swiftpm-security

# Pruebas del núcleo SequenceCore
TMPDIR=/tmp CLANG_MODULE_CACHE_PATH=/tmp/clang-module-cache SWIFTPM_MODULECACHE_OVERRIDE=/tmp/clang-module-cache \
  swift test --package-path Packages/SequenceCore --build-system native --scratch-path /tmp/sequencecore-build \
  --disable-sandbox --cache-path /tmp/swiftpm-cache --config-path /tmp/swiftpm-config --security-path /tmp/swiftpm-security \
  -Xswiftc -module-cache-path -Xswiftc /tmp/clang-module-cache

# Pruebas de la aplicación macOS (salida simulada, sin sonido)
TMPDIR=/tmp CLANG_MODULE_CACHE_PATH=/tmp/clang-module-cache SWIFTPM_MODULECACHE_OVERRIDE=/tmp/clang-module-cache \
  swift test --package-path App --build-system native --scratch-path /tmp/secuencias-app-build \
  --disable-sandbox --cache-path /tmp/swiftpm-cache --config-path /tmp/swiftpm-config --security-path /tmp/swiftpm-security \
  -Xswiftc -module-cache-path -Xswiftc /tmp/clang-module-cache

# Empaquetado Release arm64 (Secuencias.app)
./App/Packaging/build_release_app.sh
```

### 4. Abrir la app en modo simulado (sin emitir sonido ni tocar la biblioteca real)

```bash
./App/dist/Secuencias.app/Contents/MacOS/Secuencias --simulated-audio --simulated-channels 18 --data-dir /tmp/secuencias-demo
```

## Cómo copiar y abrir `Secuencias.app` en la MacBook Air M1 sin Xcode

La aplicación está compilada de forma nativa para **Apple Silicon (`arm64`)** en modo **Release**, con compatibilidad mínima **macOS 14** y sin dependencias externas (solo frameworks incluidos en macOS).

1. **Copiar la app**: copia la carpeta completa `App/dist/Secuencias.app` (mediante memoria USB, AirDrop o disco externo) a la carpeta `/Applications` (Aplicaciones) de la MacBook Air M1. Hazlo antes de abrirla: desde otra carpeta puede quedarse rebotando en el Dock sin abrir.
2. **Quitar marca de cuarentena (si se copió desde AirDrop o internet)**: si macOS avisa que la app proviene de un desarrollador no identificado o bloquea su apertura, realiza una de estas dos opciones:
   - **Desde Finder / Ajustes del Sistema**: haz clic derecho sobre `Secuencias.app` → **Abrir**; si macOS la bloquea, abre **Ajustes del Sistema → Privacidad y seguridad**, baja hasta la sección Seguridad y pulsa **Abrir de todos modos** junto a *Secuencias*.
   - **O desde Terminal** (una sola vez tras copiarla):
     ```bash
     xattr -cr /Applications/Secuencias.app
     codesign --force --deep --sign - /Applications/Secuencias.app
     ```
3. **Configurar interfaz de audio**: conecta la Behringer UMC1820 (o cualquier interfaz USB compatible), abre **Secuencias**, entra en **Salidas de audio y tono de prueba** en la barra superior, selecciona la interfaz (si admite 48 kHz y está en otra frecuencia, pulsa **«Cambiar a 48 kHz»**; si solo admite 44.1 kHz, p. ej. un parlante Bluetooth para ensayo, la app convertirá al final de la mezcla con aviso), revisa la asignación de cada pista y pulsa **Confirmar ruta**.
4. **En el culto**: activa **MODO EN VIVO** antes de comenzar para bloquear cualquier edición accidental e impedir que la MacBook entre en reposo.

> Los datos locales (biblioteca convertida a 48 kHz, setlists, ruteo por interfaz y caché de formas de onda) se guardan automáticamente en `~/Library/Application Support/Secuencias`.

### Compatibilidad entre versiones y cómo volver a una versión anterior con el respaldo

- **Las versiones anteriores (v1) no abren los datos nuevos (v2)**: tras actualizar a la consola por pista, `library.json` y `routing.json` se migran al formato v2. No abras una versión anterior de Secuencias sobre la misma carpeta de datos migrada; además, si alguna vez intentas abrir datos de una versión futura más reciente, Secuencias avisará y no los abrirá ni los sobrescribirá.
- **Cómo volver a una versión anterior usando el respaldo automático**:
  1. Cierra **Secuencias** por completo.
  2. Abre en Finder la carpeta `~/Library/Application Support/Secuencias`.
  3. Copia tu carpeta completa a un lugar seguro antes de hacer cambios (por precaución).
  4. Entra en `~/Library/Application Support/Secuencias/migration-backups/v1-to-v2/` y copia `library.json` y `routing.json` (los originales v1) de vuelta a `~/Library/Application Support/Secuencias/`, reemplazando las versiones v2.
  5. Abre la versión anterior de Secuencias. *(Nota: las canciones que hayas importado después de la migración a v2 no figurarán en el `library.json` respaldado, pero sus archivos de audio seguirán en `Songs/` o en `recovered-audio/` sin borrarse).*

## Pendiente para entregas posteriores

Lista completa y al día en [`PENDIENTES.md`](PENDIENTES.md).

- **Validación en equipo real del culto** (MacBook Air M1 + Behringer UMC1820): A3 (60 min con 16 pistas estéreo y cero underruns), A4 (desconexión/reconexión física) y A9 (setlist real completo dos veces seguidas con la consola del servicio).
