# Secuencias

Aplicación nativa para reproducción en vivo de secuencias multipista en macOS, con núcleo multiplataforma (`SequenceCore`) preparado para macOS 14+ y iPadOS 17+, sin dependencias externas ni conexión a internet.

## Estado actual: Entrega 4 (Aplicación macOS, pantalla en vivo y control remoto en red local)

Sobre el núcleo `Packages/SequenceCore` (Entregas 1, 2 y 4: **R1**, **R2**, **R3**, **R4** y **R6**), el repositorio incluye la aplicación SwiftUI nativa para macOS en `App/` implementando **R5** y el control remoto en red local (**R6** / **A7** / **A8**) conectado al motor de audio en tiempo real:

### Aplicación macOS (`App/` — R5 e integración R1–R4)
- **Pantalla en vivo de alto contraste (`MainLiveView`)**:
  - **Canción actual y siguiente** visibles en todo momento, con título grande, tempo (BPM), compás, tono, cantidad de pistas, comportamiento al terminar y estado de precarga de la siguiente canción.
  - **Tiempo transcurrido (`MM:SS`) y restante (`-MM:SS`)** en dígitos monoespaciados grandes.
  - **Forma de onda interactiva (`WaveformTimelineView`)**: generada en streaming desde los archivos PCM 48 kHz en bloques pequeños (`WaveformGenerator`, sin cargar canciones completas en RAM) y cacheada en disco por canción; muestra zonas de recorte inicio/final, indicador superior de Click/Guía, cabezal en vivo y búsqueda por clic o arrastre.
  - **Botones grandes de operación en vivo**: **Reproducir / Pausar**, **Inicio**, **Fade** (baja suavemente las pistas musicales mientras Click y Guía continúan) y **Siguiente**.
  - **Atajos de teclado en vivo**: **`Espacio`** para reproducir o pausar y **`F`** para activar/restaurar el fade de pistas musicales (ventana única `Window` y un solo monitor de teclado; ignorados automáticamente al escribir en campos de texto, con hojas modales/alertas abiertas o durante una carga de canción).
  - **Modo en vivo (`MODO EN VIVO`)**: bloquea toda edición destructiva o estructural (importación, metadatos, setlists, reordenamiento, categorías y asignación de salidas) y activa la prevención de reposo de la Mac (`SystemSleepPreventionController`). Tras una desconexión, con el motor detenido, seleccionar una interfaz de audio sigue disponible incluso en Modo en vivo.
  - **Protección contra cortes accidentales durante la reproducción**:
    - Cambiar de canción mientras otra está sonando exige una **segunda pulsación** sobre la misma canción (con aviso visual claro y expiración automática de 5 s). Cuando está detenida o pausada, cambia con una sola pulsación. Las cargas rápidas seguidas se serializan para mantener siempre sincronizados pantalla y motor.
    - Mientras hay música sonando (o en transición a pausa/detención), se rechazan con aviso en español las ediciones que cortarían o desligarían la canción actual (quitar el elemento actual, crear/duplicar/borrar el setlist activo, cambiar de setlist, borrar de biblioteca la canción que suena, cambiar inicio/final de la canción actual o cambiar a otra interfaz de audio). Las ediciones que no afectan la canción actual (como agregar, reordenar o quitar otras canciones) siguen permitidas y actualizan la canción siguiente precargada.
    - Con un setlist vacío o sin canción actual, Reproducir (botón, menú y barra espaciadora) nunca dispara una canción anterior del motor.
    - Si hay música sonando o el Modo en vivo está activo, cerrar la ventana o salir (`Cmd+Q`) pide confirmación en español con **«Cancelar»** como opción por defecto, sin bloquear el apagado ni el cierre de sesión del sistema.
  - **Mezclador integrado (`LiveMixerView`)**: pestañas de **Buses (6)** (volumen continuo en tiempo real al arrastrar con persistencia en disco separada y guardado garantizado al cerrar, mute, dB, salida asignada y aviso si falta un canal) y **Pistas** (volumen continuo protegido contra saltos por polling, mute, solo, categoría, bus e indicador de pista de dirección o error de lectura).
- **Gestión completa de Biblioteca, Setlists, Salidas y Diagnóstico**:
  - Importación por carpeta (individual o por lotes, A6) fuera del hilo principal con barra de progreso y reporte claro de archivos incompatibles o dañados sin afectar a las demás canciones.
  - Edición de metadatos de canción (título, tempo, compás, tono, inicio y final) y corrección de categorías/buses de pista.
  - Gestión completa de setlists: crear, renombrar, duplicar, reordenar, borrar **con confirmación explícita**, cambiar modo de transición (*Esperar en la siguiente* / *Continuar con la siguiente*) y recuperación automática del último setlist siempre detenido (R2 / A5).
  - Panel **Salidas de audio y ruteo de buses (`AudioRoutingSheet`)**: permite elegir cualquier interfaz reconocida por macOS y cualquier canal expuesto (sin asumir que todos son analógicos, compatible con interfaces multicanal como Behringer UMC1820 con 10 salidas de línea + canales digitales/ADAT), muestra avisos de revisión/salidas inexistentes y ofrece **Tono de prueba de bajo nivel (-20 dBFS)** por salida, bloqueado durante la reproducción.
  - Panel **Diagnóstico (`DiagnosticsSheet`)**: muestra underruns, muestras perdidas, llenado mínimo de buffer, duración de callbacks (µs), reloj de 48 kHz, estado de conexión de interfaz, prevención de reposo y errores de lectura de disco por pista.
- **Seguridad de hilos y eventos del motor**:
  - Todas las operaciones potencialmente bloqueantes (`loadSong`, `preloadNextSong`, `activatePreloadedNextSong`, `play`, `seek`, selección de interfaz) se ejecutan en una cola serie dedicada (`AudioEngineController`) fuera del hilo principal.
  - Encuesta periódica del motor a ~20 Hz (`pollEngineTransitions`) con alertas operativas en español para desconexión (nunca cambia a las bocinas de la Mac), reconexión (espera orden del operador), frecuencia distinta de 48 kHz, salidas inexistentes, error de lectura de pista y error al cargar canción (conservando la canción anterior cargada).
- **Control remoto en red local (`RemoteControlSheet` / `LocalRemoteServer` — R6, A7, A8)**:
  - **Apagado por defecto** y ejecutado en su propia cola de red (`Network.framework`), totalmente aislado del motor y del callback de audio (si falla el Wi-Fi o se desconecta un teléfono, el audio en la Mac sigue sin interrupciones).
  - **Vinculación segura**: código criptográfico de 6 dígitos con vencimiento automático, bloqueo por intentos fallidos, límite de equipos vinculados (8) y sesiones revocables individualmente o todas a la vez.
  - **Cliente web sin internet**: servido directamente desde la Mac en español (sin recursos externos), con estado en vivo, transporte explícito (**Reproducir**, **Pausar**, **Inicio**, **Fade**), selección de canción con confirmación individual por teléfono (y cancelación en servidor) y volumen por bus.

### Cómo usar el control remoto en el culto

1. **Encender el control remoto**: en la barra superior de **Secuencias** (en la Mac), abre **Control remoto** y pulsa **Encender control remoto**. Verás la dirección local (por ejemplo `http://192.168.1.20:8080`) y un **código de 6 dígitos** temporal.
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

- **R1 (Importación)**: conversión en streaming a WAV PCM Float32 de 48 kHz (WAV, MP3 obligatorios; AIFF, M4A, FLAC y prueba con Opus vía Core Audio), clasificación automática en español/inglés y abreviaturas (`EG`, `AG`, `BGVS`, `Perc`, `Synth`, `Organ`), alineación con silencio y edición de metadatos.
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

1. **Copiar la app**: copia la carpeta completa `App/dist/Secuencias.app` (mediante memoria USB, AirDrop o disco externo) a la carpeta `/Applications` (Aplicaciones) de la MacBook Air M1.
2. **Quitar marca de cuarentena (si se copió desde AirDrop o internet)**: si macOS avisa que la app proviene de un desarrollador no identificado o bloquea su apertura, realiza una de estas dos opciones:
   - **Desde Finder / Ajustes del Sistema**: haz clic derecho sobre `Secuencias.app` → **Abrir**; si macOS la bloquea, abre **Ajustes del Sistema → Privacidad y seguridad**, baja hasta la sección Seguridad y pulsa **Abrir de todos modos** junto a *Secuencias*.
   - **O desde Terminal** (una sola vez tras copiarla):
     ```bash
     xattr -cr /Applications/Secuencias.app
     codesign --force --deep --sign - /Applications/Secuencias.app
     ```
3. **Configurar interfaz de audio**: conecta la Behringer UMC1820 (o cualquier interfaz USB compatible), abre **Secuencias**, entra en **Salidas de audio y tono de prueba** en la barra superior, selecciona la interfaz (la app verificará y solicitará 48 kHz automáticamente), revisa la asignación de cada bus y pulsa **Confirmar ruta**.
4. **En el culto**: activa **MODO EN VIVO** antes de comenzar para bloquear cualquier edición accidental e impedir que la MacBook entre en reposo.

> Los datos locales (biblioteca convertida a 48 kHz, setlists, ruteo por interfaz y caché de formas de onda) se guardan automáticamente en `~/Library/Application Support/Secuencias`.

## Pendiente para entregas posteriores

- **Validación en equipo real del culto** (MacBook Air M1 + Behringer UMC1820): A3 (60 min con 16 pistas estéreo y cero underruns), A4 (desconexión/reconexión física) y A9 (setlist real completo dos veces seguidas con la consola del servicio).
