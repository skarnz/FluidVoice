#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

INSTALL=false
IDENTITY="${FLUIDVOICE_SIGN_IDENTITY:-}"
DERIVED_DATA="${FLUIDVOICE_DERIVED_DATA:-$REPO_ROOT/DerivedData/LocalRelease}"
DEFAULT_CERT_NAME="FluidVoice Local Dev"
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"

usage() {
  cat <<'EOF'
Usage: scripts/build-local-release.sh [options]

Builds a certificate-signed Release build of FluidVoice.app with Hardened Runtime,
valid CTranscribe.framework symlinks, and Audio Input entitlements so macOS TCC
permissions (Microphone, Accessibility, Screen Recording) stay anchored across builds.

Options:
  --install               Install built app to /Applications/FluidVoice.app
  --identity "<name>"     Code signing identity to use (overrides FLUIDVOICE_SIGN_IDENTITY)
  --derived-data <path>   Custom DerivedData directory (default: DerivedData/LocalRelease)
  -h, --help              Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --install)
      INSTALL=true
      shift
      ;;
    --identity)
      if [[ $# -lt 2 || -z "$2" ]]; then
        echo "ERROR: --identity requires a non-empty signing identity name." >&2
        exit 1
      fi
      IDENTITY="$2"
      shift 2
      ;;
    --derived-data)
      if [[ $# -lt 2 || -z "$2" ]]; then
        echo "ERROR: --derived-data requires a directory path." >&2
        exit 1
      fi
      DERIVED_DATA="$2"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "ERROR: Unknown option: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
done

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/fluidvoice-local-release.XXXXXX")"
cleanup() {
  rm -rf "$WORK_DIR"
}
trap cleanup EXIT

find_existing_identity() {
  local valid_identities all_identities match

  valid_identities="$(security find-identity -v -p codesigning 2>/dev/null || true)"
  match="$(printf '%s\n' "$valid_identities" | sed -n 's/.*"\(FluidVoice Local Dev\)".*/\1/p' | head -n 1)"
  if [[ -n "$match" ]]; then
    printf '%s\n' "$match"
    return 0
  fi

  match="$(printf '%s\n' "$valid_identities" | sed -n 's/.*"\(Apple Development: [^"]*\)".*/\1/p' | head -n 1)"
  if [[ -n "$match" ]]; then
    printf '%s\n' "$match"
    return 0
  fi

  # Also check untrusted/self-signed "FluidVoice Local Dev" already present in keychain
  # so we reuse the same keypair instead of minting duplicates.
  all_identities="$(security find-identity -p codesigning 2>/dev/null || true)"
  match="$(printf '%s\n' "$all_identities" | sed -n 's/.*"\(FluidVoice Local Dev\)".*/\1/p' | head -n 1)"
  if [[ -n "$match" ]]; then
    printf '%s\n' "$match"
    return 0
  fi

  return 1
}

create_local_dev_identity() {
  local openssl_bin login_keychain cert_dir p12_pass
  if [[ -x /usr/bin/openssl ]]; then
    openssl_bin="/usr/bin/openssl"
  else
    openssl_bin="openssl"
  fi

  if [[ -f "$HOME/Library/Keychains/login.keychain-db" ]]; then
    login_keychain="$HOME/Library/Keychains/login.keychain-db"
  else
    login_keychain="$HOME/Library/Keychains/login.keychain"
  fi

  cert_dir="$WORK_DIR/cert"
  mkdir -p "$cert_dir"
  chmod 700 "$cert_dir"

  cat > "$cert_dir/openssl.cnf" <<EOF
[req]
distinguished_name = dn
x509_extensions = v3_codesign
prompt = no

[dn]
CN = $DEFAULT_CERT_NAME

[v3_codesign]
basicConstraints = critical,CA:FALSE
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
subjectKeyIdentifier = hash
authorityKeyIdentifier = keyid,issuer
EOF

  echo "==> Generating 10-year self-signed Code Signing certificate: $DEFAULT_CERT_NAME" >&2
  "$openssl_bin" req -x509 -newkey rsa:2048 -nodes \
    -keyout "$cert_dir/key.pem" \
    -out "$cert_dir/cert.pem" \
    -days 3650 \
    -config "$cert_dir/openssl.cnf" >/dev/null 2>&1

  p12_pass="$("$openssl_bin" rand -hex 24)"
  if "$openssl_bin" pkcs12 -help 2>&1 | grep -q -- '-legacy'; then
    "$openssl_bin" pkcs12 -export -legacy \
      -inkey "$cert_dir/key.pem" \
      -in "$cert_dir/cert.pem" \
      -out "$cert_dir/identity.p12" \
      -passout "pass:$p12_pass" >/dev/null 2>&1
  else
    "$openssl_bin" pkcs12 -export \
      -inkey "$cert_dir/key.pem" \
      -in "$cert_dir/cert.pem" \
      -out "$cert_dir/identity.p12" \
      -passout "pass:$p12_pass" >/dev/null 2>&1
  fi

  echo "==> Importing $DEFAULT_CERT_NAME into login keychain ($login_keychain)" >&2
  security import "$cert_dir/identity.p12" \
    -k "$login_keychain" \
    -P "$p12_pass" \
    -T /usr/bin/codesign \
    -T /usr/bin/security >/dev/null

  if ! security add-trusted-cert -p codeSign -k "$login_keychain" "$cert_dir/cert.pem" >/dev/null 2>&1; then
    echo "NOTE: Could not automatically mark '$DEFAULT_CERT_NAME' as trusted in Keychain (interactive confirmation may be required)." >&2
    echo "      If macOS warns about trust, open Keychain Access -> login -> '$DEFAULT_CERT_NAME' -> Trust -> Code Signing: Always Trust." >&2
  fi

  if ! security find-identity -p codesigning 2>/dev/null | grep -Fq "\"$DEFAULT_CERT_NAME\""; then
    echo "ERROR: Created '$DEFAULT_CERT_NAME' but could not find it via security find-identity." >&2
    exit 1
  fi

  printf '%s\n' "$DEFAULT_CERT_NAME"
}

if [[ -z "$IDENTITY" ]]; then
  if ! IDENTITY="$(find_existing_identity)"; then
    IDENTITY="$(create_local_dev_identity)"
  fi
fi

if [[ -z "$IDENTITY" || "$IDENTITY" == "-" ]]; then
  echo "ERROR: Refusing unsigned or ad-hoc ('-') code signing. A stable certificate identity is required so TCC permissions persist." >&2
  exit 1
fi

echo "==> Using signing identity: $IDENTITY"
echo "==> DerivedData path: $DERIVED_DATA"

echo "==> Building Fluid (Release)..."
xcodebuild build \
  -project "$REPO_ROOT/Fluid.xcodeproj" \
  -scheme Fluid \
  -configuration Release \
  -destination 'platform=macOS' \
  -derivedDataPath "$DERIVED_DATA" \
  CODE_SIGN_STYLE=Manual \
  CODE_SIGN_IDENTITY="$IDENTITY" \
  CODE_SIGNING_ALLOWED=YES \
  DEVELOPMENT_TEAM="" \
  ENABLE_HARDENED_RUNTIME=YES

APP_PATH="$DERIVED_DATA/Build/Products/Release/FluidVoice.app"
if [[ ! -d "$APP_PATH" ]]; then
  echo "ERROR: Built app not found at $APP_PATH" >&2
  exit 1
fi

# Extract effective entitlements from Xcode's build output (or fall back to Fluid.entitlements)
# and ensure com.apple.security.device.audio-input = true is present even without a Team ID.
EFFECTIVE_ENTITLEMENTS="$WORK_DIR/FluidVoice.effective.entitlements"
codesign -d --entitlements - --xml "$APP_PATH" > "$EFFECTIVE_ENTITLEMENTS" 2>/dev/null || true
if ! plutil -lint "$EFFECTIVE_ENTITLEMENTS" >/dev/null 2>&1; then
  cp "$REPO_ROOT/Fluid.entitlements" "$EFFECTIVE_ENTITLEMENTS"
fi
/usr/libexec/PlistBuddy -c "Set :com.apple.security.device.audio-input true" "$EFFECTIVE_ENTITLEMENTS" >/dev/null 2>&1 \
  || /usr/libexec/PlistBuddy -c "Add :com.apple.security.device.audio-input bool true" "$EFFECTIVE_ENTITLEMENTS" >/dev/null
plutil -lint "$EFFECTIVE_ENTITLEMENTS" >/dev/null
if [[ "$(/usr/libexec/PlistBuddy -c 'Print :com.apple.security.device.audio-input' "$EFFECTIVE_ENTITLEMENTS" 2>/dev/null || true)" != "true" ]]; then
  echo "ERROR: Effective entitlements are missing com.apple.security.device.audio-input = true." >&2
  exit 1
fi

# Repair CTranscribe.framework symlinks (Xcode's XCFramework copy flattens version symlinks)
# and strip stale upstream _CodeSignature before re-signing inside-out.
CTRANSCRIBE_FRAMEWORK="$APP_PATH/Contents/Frameworks/CTranscribe.framework"
if [[ ! -d "$CTRANSCRIBE_FRAMEWORK/Versions/A" ]]; then
  echo "ERROR: Expected $CTRANSCRIBE_FRAMEWORK/Versions/A to exist." >&2
  exit 1
fi
rm -rf \
  "$CTRANSCRIBE_FRAMEWORK/Versions/Current" \
  "$CTRANSCRIBE_FRAMEWORK/CTranscribe" \
  "$CTRANSCRIBE_FRAMEWORK/Resources" \
  "$CTRANSCRIBE_FRAMEWORK/Versions/A/_CodeSignature"
ln -s A "$CTRANSCRIBE_FRAMEWORK/Versions/Current"
ln -s Versions/Current/CTranscribe "$CTRANSCRIBE_FRAMEWORK/CTranscribe"
ln -s Versions/Current/Resources "$CTRANSCRIBE_FRAMEWORK/Resources"

MEDIAREMOTE_FRAMEWORK="$APP_PATH/Contents/Frameworks/MediaRemoteAdapter.framework"
if [[ ! -d "$MEDIAREMOTE_FRAMEWORK" ]]; then
  echo "ERROR: Missing embedded framework at $MEDIAREMOTE_FRAMEWORK" >&2
  exit 1
fi

FLUIDVOICE_CLI="$APP_PATH/Contents/Helpers/fluidvoice"
if [[ ! -x "$FLUIDVOICE_CLI" ]]; then
  echo "ERROR: Missing helper binary at $FLUIDVOICE_CLI" >&2
  exit 1
fi

echo "==> Signing nested binaries and app bundle inside-out..."
codesign --force --sign "$IDENTITY" --options runtime --timestamp=none "$CTRANSCRIBE_FRAMEWORK"
codesign --force --sign "$IDENTITY" --options runtime --timestamp=none "$MEDIAREMOTE_FRAMEWORK"
codesign --force --sign "$IDENTITY" --options runtime --timestamp=none "$FLUIDVOICE_CLI"
codesign --force --sign "$IDENTITY" --options runtime --timestamp=none \
  --entitlements "$EFFECTIVE_ENTITLEMENTS" \
  "$APP_PATH"

echo "==> Verifying signature and certificate-anchored designated requirement..."
codesign --verify --deep --strict --verbose=2 "$APP_PATH"

DR_OUTPUT="$(codesign -dr - "$APP_PATH" 2>&1)"
echo "$DR_OUTPUT"
if printf '%s\n' "$DR_OUTPUT" | grep -qi 'cdhash'; then
  echo "ERROR: Designated requirement fell back to cdhash (ad-hoc). Refusing to accept non-certificate-anchored build." >&2
  exit 1
fi
if ! printf '%s\n' "$DR_OUTPUT" | grep -qi 'certificate'; then
  echo "ERROR: Designated requirement is not certificate-anchored." >&2
  exit 1
fi

# Confirm Audio Input entitlement is sealed into the final signature.
VERIFIED_ENTITLEMENTS="$WORK_DIR/FluidVoice.verified.entitlements"
codesign -d --entitlements - --xml "$APP_PATH" > "$VERIFIED_ENTITLEMENTS" 2>/dev/null
if [[ "$(/usr/libexec/PlistBuddy -c 'Print :com.apple.security.device.audio-input' "$VERIFIED_ENTITLEMENTS" 2>/dev/null || true)" != "true" ]]; then
  echo "ERROR: Final signed app is missing com.apple.security.device.audio-input = true." >&2
  exit 1
fi

echo "==> Build succeeded and verified: $APP_PATH"

if [[ "$INSTALL" == true ]]; then
  INSTALL_PATH="/Applications/FluidVoice.app"
  echo "==> Stopping any running FluidVoice instance..."
  pkill -x FluidVoice 2>/dev/null || true
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    if ! pgrep -x FluidVoice >/dev/null 2>&1; then
      break
    fi
    sleep 0.25
  done

  echo "==> Installing to $INSTALL_PATH..."
  if [[ -d "$INSTALL_PATH" ]]; then
    rm -rf "$INSTALL_PATH"
  fi
  ditto "$APP_PATH" "$INSTALL_PATH"
  xattr -cr "$INSTALL_PATH"

  if [[ -x "$LSREGISTER" ]]; then
    "$LSREGISTER" -f "$INSTALL_PATH"
  else
    echo "WARNING: lsregister not found at $LSREGISTER; skipping LaunchServices registration." >&2
  fi

  codesign --verify --deep --strict --verbose=1 "$INSTALL_PATH"
  echo "==> Installed and registered: $INSTALL_PATH"
fi
