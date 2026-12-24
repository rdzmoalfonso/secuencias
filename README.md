# Secuencias

Aplicación nativa para reproducción en vivo de secuencias multipista en macOS, con núcleo multiplataforma (`SequenceCore`) preparado para macOS 14+ y iPadOS 17+, sin dependencias externas ni conexión a internet.

## Estado actual: Entrega 1 (Base, importación y setlists)

Esta entrega incluye únicamente la base del proyecto y el paquete `Packages/SequenceCore` cubriendo **R1** y **R2**:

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
        ├── Sources/SequenceCore/
        │   ├── Models/
        │   ├── Import/
        │   └── Persistence/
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

- **Entrega 2**: Motor de audio multicanal en tiempo real (R3) y mezcla/ruteo por dispositivo (R4), con pruebas A1 y A2.
- **Entrega 3**: Aplicación SwiftUI en vivo para macOS (`App/`, R5) y empaquetado distribuible para MacBook Air M1 sin Xcode.
- **Entrega 4**: Control remoto en red local (R6) y verificación A7/A8.
- **Validación en equipo real del culto** (MacBook Air M1 + Behringer UMC1820): A3, A4 y A9.
