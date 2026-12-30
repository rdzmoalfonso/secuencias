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
if [[ -n "${VERSION:-}" ]]; then
  /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" "$APP_BUNDLE/Contents/Info.plist"
fi
if [[ -n "${BUILD_NUMBER:-}" ]]; then
  /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $BUILD_NUMBER" "$APP_BUNDLE/Contents/Info.plist"
fi
printf 'APPL????' > "$APP_BUNDLE/Contents/PkgInfo"

INDICACIONES_SRC="$APP_DIR/Resources/Indicaciones"
INDICACIONES_DST="$APP_BUNDLE/Contents/Resources/Indicaciones"
echo "==> Validando y copiando índice/audios de indicaciones..."
if [[ ! -f "$INDICACIONES_SRC/indicaciones.json" ]]; then
  echo "ERROR: Falta $INDICACIONES_SRC/indicaciones.json" >&2
  exit 1
fi
ALLOW_MISSING="${ALLOW_MISSING_CUE_WAVS:-0}"
TMPDIR=/tmp \
CLANG_MODULE_CACHE_PATH=/tmp/clang-module-cache \
swift -module-cache-path /tmp/clang-module-cache -e '
import Foundation
let dir = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let allowMissing = CommandLine.arguments[2] == "1"
let indexURL = dir.appendingPathComponent("indicaciones.json")
struct Entry: Decodable { let id: String; let archivo: String }
struct Catalog: Decodable { let version: Int; let indicaciones: [Entry] }
let data = try Data(contentsOf: indexURL)
let catalog = try JSONDecoder().decode(Catalog.self, from: data)
guard !catalog.indicaciones.isEmpty else {
    fputs("ERROR: indicaciones.json no contiene entradas.\n", stderr)
    exit(1)
}
var missing: [String] = []
for entry in catalog.indicaciones {
    let wavURL = dir.appendingPathComponent(entry.archivo)
    if !FileManager.default.fileExists(atPath: wavURL.path) {
        missing.append(entry.archivo)
    }
}
if !missing.isEmpty {
    if allowMissing {
        print("Aviso: se empaqueta sin \(missing.count) archivos WAV locales (solo indicaciones.json): \(missing.prefix(5).joined(separator: ", "))\(missing.count > 5 ? ", ..." : "")")
    } else {
        fputs("ERROR: Faltan archivos WAV declarados en indicaciones.json: \(missing.joined(separator: ", "))\n", stderr)
        exit(1)
    }
} else {
    print("Índice validado: versión \(catalog.version), \(catalog.indicaciones.count) archivos presentes.")
}
' "$INDICACIONES_SRC" "$ALLOW_MISSING"
mkdir -p "$INDICACIONES_DST"
cp -R "$INDICACIONES_SRC/." "$INDICACIONES_DST/"

echo "==> Generando icono original AppIcon.icns..."
TMPDIR=/tmp \
CLANG_MODULE_CACHE_PATH=/tmp/clang-module-cache \
swift -module-cache-path /tmp/clang-module-cache \
  "$SCRIPT_DIR/generate_icon.swift" "$APP_BUNDLE/Contents/Resources/AppIcon.icns"

SIGNING_IDENTITY="${SIGNING_IDENTITY:-}"
KEYCHAIN_PATH="${KEYCHAIN_PATH:-}"
if [[ -n "$SIGNING_IDENTITY" ]]; then
  echo "==> Firmando con certificado estable: $SIGNING_IDENTITY"
  SIGN_ARGS=(--force --deep --timestamp=none --sign "$SIGNING_IDENTITY")
  if [[ -n "$KEYCHAIN_PATH" ]]; then
    SIGN_ARGS+=(--keychain "$KEYCHAIN_PATH")
  fi
  codesign "${SIGN_ARGS[@]}" "$APP_BUNDLE"
  codesign --verify --deep --strict "$APP_BUNDLE"
else
  echo "==> Firmando ad-hoc para ejecución local en macOS Apple Silicon..."
  if codesign --force --deep --sign - "$APP_BUNDLE" 2>/dev/null; then
    codesign --verify --deep --strict "$APP_BUNDLE"
    echo "Firma ad-hoc aplicada correctamente."
  else
    echo "Aviso: codesign no pudo ejecutarse en este entorno; aplica 'codesign --force --deep --sign - Secuencias.app' al copiar si macOS lo solicita."
  fi
fi

echo "==> Empaquetando ZIP..."
rm -f "$DIST_DIR/Secuencias-arm64.zip" "$DIST_DIR/Secuencias-arm64.dmg"
(cd "$DIST_DIR" && ditto -c -k --sequesterRsrc --keepParent "Secuencias.app" "Secuencias-arm64.zip")

echo "==> Empaquetando DMG..."
DMG_STAGE="$DIST_DIR/dmg_stage"
rm -rf "$DMG_STAGE"
mkdir -p "$DMG_STAGE"
cp -R "$APP_BUNDLE" "$DMG_STAGE/"
ln -s /Applications "$DMG_STAGE/Applications"
hdiutil create -volname "Secuencias" -srcfolder "$DMG_STAGE" -ov -format UDZO "$DIST_DIR/Secuencias-arm64.dmg" >/dev/null
rm -rf "$DMG_STAGE"

echo "==> Verificación del binario:"
file "$APP_BUNDLE/Contents/MacOS/Secuencias"
echo "==> Artefactos generados:"
ls -lh "$DIST_DIR"

