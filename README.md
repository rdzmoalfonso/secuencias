# Secuencias

Aplicación nativa para reproducción en vivo de secuencias multipista en macOS, con núcleo multiplataforma (`SequenceCore`) preparado para macOS 14+ y iPadOS 17+, sin dependencias externas ni conexión a internet.

## Estado actual: Entrega 2 (Motor de audio, mezcla y salidas)

Además de la Entrega 1 (**R1** y **R2**), el paquete `Packages/SequenceCore` incluye ahora **R3** y **R4**:

- **Núcleo de audio en tiempo real en C (`CSequenceAudio`) y `AudioEngine` (R3)**:
  - Un único callback de salida y un único reloj en muestras para todas las pistas (`seq_engine_render` y `seq_hal_io_proc` en C11 puro: sin reservas de memoria, sin bloqueos, sin lectura de disco, sin logs, sin Objective-C, sin Swift concurrency y sin ARC).
  - Lectura de disco en un hilo dedicado (`pthread`) mediante `pread` hacia buffers circulares de doble banco sin bloqueos (sin cargar canciones completas en RAM).
  - Salida multicanal directa al dispositivo vía Core Audio HAL en macOS (`CoreAudioHALOutputBackend`), sin mezcla automática a estéreo, con capacidad para 32+ canales (hasta 64 canales discretos).
  - Verificación y solicitud automática de **48 kHz** en la interfaz; si el dispositivo no admite 48 kHz o cambia externamente, bloquea/detiene con aviso claro en español (nunca reproduce a otra velocidad o tono).
  - Precarga del inicio de la canción siguiente en el segundo deck (`waitAtNext` y `continueToNext`).
  - Transporte completo: reproducir, pausar, detener, volver al inicio, saltar a una posición exacta y fade de salida para pistas musicales mientras click y guía continúan. Rampas cortas anti-chasquido (5 ms) en inicio, pausa, salto, mute y tono de prueba.
  - Panel de diagnóstico con conteo atómico de underruns, nivel mínimo de buffer y duración del callback.
  - Desconexión de interfaz: detiene de inmediato y avisa sin pasar nunca a las bocinas de la Mac; al reconectar permanece detenido hasta recibir orden explícita del operador.
  - Prevención de reposo de la Mac mientras el modo en vivo está activo (`SystemSleepPreventionController`).
- **Mezcla y salidas por dispositivo (R4)**:
  - Por pista: volumen, mute, solo y bus (en tiempo real y persistido atómicamente en `LibraryStore`).
  - Buses con volumen, mute y salida mono o estéreo seleccionable en cualquier canal expuesto por la interfaz (sin asumir que todos son analógicos).
  - Ruteo guardado automáticamente por dispositivo (`RoutingStore` / `routing.json`). Al cambiar de interfaz pide revisar la ruta y advierte si algún bus apunta a una salida inexistente.
  - Predeterminados: 10+ salidas (1 click, 2 guía, 3–4 batería/percusión, 5–6 bajo/loops, 7–8 teclas/pads/guitarras, 9–10 voces/efectos/demás) y 2 salidas (click/guía a la izquierda, pistas a la derecha).
  - Tono de prueba de bajo nivel hacia una salida elegida, bloqueado automáticamente durante la reproducción.
- **Pruebas automáticas sobre salida simulada (`SimulatedAudioOutputBackend`, sin sonido por hardware)**:
  - **A1**: 16 pistas estéreo con impulsos alineados a 0 muestras al iniciar y después de 20 saltos.
  - **A2**: cada bus llega exclusivamente a sus canales asignados en 10 salidas (0 fuga).

## Base de Entrega 1 (R1 y R2)

- **Modelos de dominio** (`Song`, `Track`, `TrackCategory`, `BusID`, `TimeSignature`, `MusicalKey`, `Setlist`, `SetlistItem`, `SongTransitionMode`, errores en español).
- **Importación de canciones (R1)**:
  - Importación por carpeta (cada archivo es una pista) sin modificar jamás los archivos originales.
  - Conversión en streaming (por bloques pequeños en disco, sin cargar canciones completas en RAM) a **WAV PCM Float32 de 48 kHz** mediante Apple Core Audio (`AudioToolbox` / `ExtAudioFile`).
  - Formatos obligatorios: **WAV** y **MP3**. Formatos adicionales vía Core Audio: **AIFF**, **M4A** y **FLAC**.
  - **Opus**: intenta abrirse con Core Audio; si falla, rechaza el archivo con un mensaje claro en español y cancela la importación para no dejar canciones incompletas.
  - Detección automática de categorías por nombre en español e inglés, incluyendo abreviaciones (`EG`, `AG`, `BGVS`, `Perc`, `Synth`, `Organ`), con corrección manual por el usuario.
  - Alineación al inicio (muestra 0) y relleno con silencio al final para pistas de distinta duración.
  - Edición y validación de título, tempo, compás, tono, inicio y final.
- **Biblioteca local y Setlists (R2)**:
  - Crear, renombrar, duplicar, reordenar y borrar con confirmación explícita.
  - Guardado automático y atómico (`write` en archivo temporal + `fsync` + `rename`) resistente a cierres forzados (A5).
  - Recuperación automática del último setlist activo al reabrir, siempre en estado detenido.
  - Comportamiento configurable al terminar cada canción: *Esperar en la siguiente* (predeterminado) o *Continuar con la siguiente*.
  - Importación por lotes aislada por canción: un archivo dañado o no compatible se informa sin afectar a las demás canciones (A6).

## Estructura del repositorio

```text
Secuencias/
├── README.md
└── Packages/
    └── SequenceCore/
        ├── Package.swift
        ├── Sources/
        │   ├── CSequenceAudio/
        │   └── SequenceCore/
        │       ├── Audio/
        │       ├── Import/
        │       ├── Models/
        │       └── Persistence/
        └── Tests/SequenceCoreTests/
```

## Comandos de compilación y pruebas

Ejecutar desde la raíz del repositorio (`Secuencias/`):

### Compilación (Debug)

```bash
swift build --package-path Packages/SequenceCore
```

### Compilación Release (arm64)

```bash
swift build --package-path Packages/SequenceCore -c release --arch arm64
```

### Pruebas automáticas

```bash
swift test --package-path Packages/SequenceCore
```

### En entornos con aislamiento estricto de terminal (sin acceso a `/var/folders` ni `~/Library`)

```bash
mkdir -p /tmp/clang-module-cache /tmp/swiftpm-cache /tmp/swiftpm-config /tmp/swiftpm-security

TMPDIR=/tmp CLANG_MODULE_CACHE_PATH=/tmp/clang-module-cache SWIFTPM_MODULECACHE_OVERRIDE=/tmp/clang-module-cache \
  swift build --package-path Packages/SequenceCore --build-system native --scratch-path /tmp/sequencecore-build \
  --disable-sandbox --cache-path /tmp/swiftpm-cache --config-path /tmp/swiftpm-config --security-path /tmp/swiftpm-security \
  -Xswiftc -module-cache-path -Xswiftc /tmp/clang-module-cache

TMPDIR=/tmp CLANG_MODULE_CACHE_PATH=/tmp/clang-module-cache SWIFTPM_MODULECACHE_OVERRIDE=/tmp/clang-module-cache \
  swift build --package-path Packages/SequenceCore -c release --arch arm64 --build-system native --scratch-path /tmp/sequencecore-build \
  --disable-sandbox --cache-path /tmp/swiftpm-cache --config-path /tmp/swiftpm-config --security-path /tmp/swiftpm-security \
  -Xswiftc -module-cache-path -Xswiftc /tmp/clang-module-cache

TMPDIR=/tmp CLANG_MODULE_CACHE_PATH=/tmp/clang-module-cache SWIFTPM_MODULECACHE_OVERRIDE=/tmp/clang-module-cache \
  swift test --package-path Packages/SequenceCore --build-system native --scratch-path /tmp/sequencecore-build \
  --disable-sandbox --cache-path /tmp/swiftpm-cache --config-path /tmp/swiftpm-config --security-path /tmp/swiftpm-security \
  -Xswiftc -module-cache-path -Xswiftc /tmp/clang-module-cache
```

## Pendiente para entregas posteriores

- **Entrega 3**: Aplicación SwiftUI en vivo para macOS (`App/`, R5) y empaquetado distribuible para MacBook Air M1 sin Xcode.
- **Entrega 4**: Control remoto en red local (R6) y verificación A7/A8.
- **Validación en equipo real del culto** (MacBook Air M1 + Behringer UMC1820): A3, A4 y A9.
