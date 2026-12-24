#!/bin/zsh
set -euo pipefail

# Empaqueta Secuencias.app en Release arm64 (mínimo macOS 14) listo para copiar a una MacBook Air M1 sin Xcode.
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
DIST_DIR="$APP_DIR/dist"
APP_BUNDLE="$DIST_DIR/Secuencias.app"
SCRATCH_DIR="${SECUENCIAS_SCRATCH_PATH:-/tmp/secuencias-app-release-build}"

mkdir -p /tmp/clang-module-cache /tmp/swiftpm-cache /tmp/swiftpm-config /tmp/swiftpm-security "$DIST_DIR"

echo "==> Compilando Secuencias (Release arm64, mínimo macOS 14)..."
TMPDIR=/tmp \
CLANG_MODULE_CACHE_PATH=/tmp/clang-module-cache \
SWIFTPM_MODULECACHE_OVERRIDE=/tmp/clang-module-cache \
swift build \
  --package-path "$APP_DIR" \
  -c release \
  --arch arm64 \
  --build-system native \
  --scratch-path "$SCRATCH_DIR" \
  --disable-sandbox \
  --cache-path /tmp/swiftpm-cache \
  --config-path /tmp/swiftpm-config \
  --security-path /tmp/swiftpm-security \
  -Xswiftc -module-cache-path -Xswiftc /tmp/clang-module-cache

BIN_PATH="$(TMPDIR=/tmp \
CLANG_MODULE_CACHE_PATH=/tmp/clang-module-cache \
SWIFTPM_MODULECACHE_OVERRIDE=/tmp/clang-module-cache \
swift build \
  --package-path "$APP_DIR" \
  -c release \
  --arch arm64 \
  --build-system native \
  --scratch-path "$SCRATCH_DIR" \
  --disable-sandbox \
  --cache-path /tmp/swiftpm-cache \
  --config-path /tmp/swiftpm-config \
  --security-path /tmp/swiftpm-security \
  --show-bin-path)/Secuencias"

if [[ ! -f "$BIN_PATH" ]]; then
  echo "ERROR: No se encontró el binario compilado en $BIN_PATH" >&2
  exit 1
fi

echo "==> Ensamblando paquete $APP_BUNDLE..."
rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources"

cp "$BIN_PATH" "$APP_BUNDLE/Contents/MacOS/Secuencias"
chmod +x "$APP_BUNDLE/Contents/MacOS/Secuencias"
cp "$SCRIPT_DIR/Info.plist" "$APP_BUNDLE/Contents/Info.plist"
printf 'APPL????' > "$APP_BUNDLE/Contents/PkgInfo"

echo "==> Generando icono original AppIcon.icns..."
TMPDIR=/tmp \
CLANG_MODULE_CACHE_PATH=/tmp/clang-module-cache \
swift -module-cache-path /tmp/clang-module-cache \
  "$SCRIPT_DIR/generate_icon.swift" "$APP_BUNDLE/Contents/Resources/AppIcon.icns"

echo "==> Firmando ad-hoc para ejecución local en macOS Apple Silicon..."
if codesign --force --deep --sign - "$APP_BUNDLE" 2>/dev/null; then
  echo "Firma ad-hoc aplicada correctamente."
else
  echo "Aviso: codesign no pudo ejecutarse en este entorno; aplica 'codesign --force --deep --sign - Secuencias.app' al copiar si macOS lo solicita."
fi

echo "==> Verificación del binario:"
file "$APP_BUNDLE/Contents/MacOS/Secuencias"
echo "Listo: $APP_BUNDLE"
