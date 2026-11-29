#!/usr/bin/env bash
# repack-apk.sh — Reempaqueta el APK de Castle Crashers con un librexruntime.so nuevo.
#
# Uso:
#   ./repack-apk.sh <apk-original> <nuevo-librexruntime.so> <apk-salida> [keystore]
#
# Qué hace:
#   1. Extrae el APK original (esto descarta automáticamente el APK Signing
#      Block v2/v3, que vive fuera de las entradas ZIP).
#   2. Borra META-INF/* (firma v1 vieja).
#   3. Sustituye lib/arm64-v8a/librexruntime.so por la .so nueva.
#   4. Re-empaqueta el APK (deflate, igual que el original).
#   5. Lo alinea con zipalign.
#   6. Lo firma con apksigner (v1+v2+v3). Si no se pasa keystore, genera uno
#      (release.keystore junto al script) y lo REUSA en siguientes corridas
#      para que la firma no cambie entre versiones.
#   7. Verifica: firma válida, la .so nueva está dentro (SHA-256), y muestra
#      el SHA-256 del APK resultante.
#
# Requisitos: unzip, zip, zipalign, apksigner, keytool (JDK + Android SDK
# build-tools). En esta VM NO están instalados; corre este script en
# GitHub Actions (ver .github/workflows/build-runtime.yml) o instala:
#   sudo apt install -y openjdk-17-jdk unzip zip
#   sdkmanager "build-tools;34.0.0"   (zipalign y apksigner)
#
# Nota: al cambiar la firma, el usuario DEBE desinstalar el APK viejo e
# instalar el nuevo (Android no permite actualizar con otra firma).

set -euo pipefail

# ---------- parámetros ----------
ORIG_APK="${1:-}"
NEW_SO="${2:-}"
OUT_APK="${3:-}"
KEYSTORE="${4:-$(dirname "$0")/release.keystore}"

# Alias/contraseñas del keystore (cambiables por variables de entorno).
KEY_ALIAS="${KEY_ALIAS:-castlecrashers}"
KEYSTORE_PASS="${KEYSTORE_PASS:-castlecrashers}"
KEY_PASS="${KEY_PASS:-castlecrashers}"

if [[ -z "$ORIG_APK" || -z "$NEW_SO" || -z "$OUT_APK" ]]; then
  echo "Uso: $0 <apk-original> <nuevo-librexruntime.so> <apk-salida> [keystore]" >&2
  exit 2
fi

# ---------- herramientas ----------
for tool in unzip zip zipalign apksigner keytool sha256sum; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "ERROR: falta la herramienta '$tool'." >&2
    echo "Instala JDK 17 + Android SDK build-tools, o corre este script en GitHub Actions." >&2
    exit 1
  fi
done

[[ -f "$ORIG_APK" ]] || { echo "ERROR: no existe el APK original: $ORIG_APK" >&2; exit 1; }
[[ -f "$NEW_SO" ]] || { echo "ERROR: no existe la .so nueva: $NEW_SO" >&2; exit 1; }

NEW_SO_SHA="$(sha256sum "$NEW_SO" | awk '{print $1}')"
NEW_SO_SIZE="$(stat -c%s "$NEW_SO")"
echo "== APK original: $ORIG_APK"
echo "== librexruntime.so nuevo: $NEW_SO ($NEW_SO_SIZE bytes, sha256 $NEW_SO_SHA)"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
UNSIGNED="$WORK/unsigned.apk"
ALIGNED="$WORK/aligned.apk"

# ---------- 1. extraer ----------
echo "== 1/6 extrayendo APK original..."
unzip -q -o "$ORIG_APK" -d "$WORK/extract"

# ---------- 2. borrar firma v1 vieja ----------
echo "== 2/6 borrando firma vieja (META-INF)..."
rm -rf "$WORK/extract/META-INF"

# ---------- 3. sustituir la .so ----------
echo "== 3/6 sustituyendo lib/arm64-v8a/librexruntime.so..."
OLD_SO="$WORK/extract/lib/arm64-v8a/librexruntime.so"
[[ -f "$OLD_SO" ]] || { echo "ERROR: el APK no trae lib/arm64-v8a/librexruntime.so" >&2; exit 1; }
OLD_SO_SHA="$(sha256sum "$OLD_SO" | awk '{print $1}')"
echo "   .so vieja: $(stat -c%s "$OLD_SO") bytes, sha256 $OLD_SO_SHA"
cp "$NEW_SO" "$OLD_SO"
echo "   .so nueva instalada."

# ---------- 4. re-empaquetar ----------
echo "== 4/6 re-empaquetando (deflate, como el original)..."
( cd "$WORK/extract" && zip -q -r -X "$UNSIGNED" . -x "META-INF/*" )
echo "   APK sin firmar: $(stat -c%s "$UNSIGNED") bytes"

# ---------- 5. alinear ----------
echo "== 5/6 alineando con zipalign..."
zipalign -f -p 4 "$UNSIGNED" "$ALIGNED"
zipalign -c -v 4 "$ALIGNED" >/dev/null && echo "   zipalign OK."

# ---------- 6. keystore y firma ----------
if [[ ! -f "$KEYSTORE" ]]; then
  echo "== 6/6 generando keystore nuevo: $KEYSTORE"
  keytool -genkeypair -v \
    -keystore "$KEYSTORE" -alias "$KEY_ALIAS" \
    -keyalg RSA -keysize 2048 -validity 10000 \
    -storepass "$KEYSTORE_PASS" -keypass "$KEY_PASS" \
    -dname "CN=CastleCrashers Fix, OU=THC, O=THC, L=Puebla, ST=Puebla, C=MX"
  echo "   IMPORTANTE: guarda este keystore. Las próximas versiones deben"
  echo "   firmarse con EL MISMO keystore o el usuario tendrá que desinstalar."
else
  echo "== 6/6 usando keystore existente: $KEYSTORE"
fi

echo "   firmando con apksigner..."
apksigner sign \
  --ks "$KEYSTORE" --ks-key-alias "$KEY_ALIAS" \
  --ks-pass "pass:$KEYSTORE_PASS" --key-pass "pass:$KEY_PASS" \
  --v1-signing-enabled true --v2-signing-enabled true \
  --out "$OUT_APK" "$ALIGNED"

# ---------- 7. verificación ----------
echo "== verificación =="
apksigner verify -v "$OUT_APK" 2>&1 | sed 's/^/   /'

# La .so nueva está dentro y coincide por SHA-256.
INSIDE_SHA="$(unzip -p "$OUT_APK" lib/arm64-v8a/librexruntime.so | sha256sum | awk '{print $1}')"
if [[ "$INSIDE_SHA" == "$NEW_SO_SHA" ]]; then
  echo "   .so dentro del APK: OK (sha256 coincide con la .so nueva)"
else
  echo "   ERROR: la .so dentro del APK NO coincide con la .so nueva." >&2
  echo "   dentro: $INSIDE_SHA" >&2
  echo "   nueva:  $NEW_SO_SHA" >&2
  exit 1
fi

# Paquete y versión no cambiaron (si aapt2 está disponible).
if command -v aapt2 >/dev/null 2>&1; then
  echo "   paquete/versión:"
  aapt2 dump badging "$OUT_APK" 2>/dev/null | grep -E "^package:" | sed 's/^/   /'
else
  echo "   (aapt2 no disponible; paquete/versión no se pudieron comprobar aquí)"
fi

APK_SHA="$(sha256sum "$OUT_APK" | awk '{print $1}')"
APK_SIZE="$(stat -c%s "$OUT_APK")"
echo
echo "== LISTO =="
echo "APK: $OUT_APK"
echo "Tamaño: $APK_SIZE bytes"
echo "SHA-256: $APK_SHA"
echo
echo "Recuerda: al cambiar la firma, el usuario debe DESINSTALAR el APK viejo"
echo "e instalar este nuevo. Luego re-importa los datos del juego y prueba el"
echo "guardado (ver REPORTE_REEMPAQUETAR.md)."
