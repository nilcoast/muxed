#!/usr/bin/env bash
# One-command TestFlight release pipeline for Muxed (com.nilcoast.muxed).
# Works both directly on macOS AND transparently from Linux (syncs to MAC_HOST and runs remotely).
#
# Usage (from Linux or macOS):
#   tools/release-testflight.sh                  # signed archive + App Store Connect IPA export (no upload)
#   tools/release-testflight.sh --upload         # signed archive + export + upload to TestFlight
#   tools/release-testflight.sh --upload --notes "What changed..."
#   tools/release-testflight.sh --unsigned       # unsigned Release archive check (no Keychain required)
#   BUILD_NUMBER=5 tools/release-testflight.sh --upload
set -euo pipefail

REPO_ROOT="$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)"
MAC_HOST="${MAC_HOST:-erik-mbp}"
MAC_PATH="${MAC_PATH:-~/dev/zj-mobile}"
TEAM_ID="${DEVELOPMENT_TEAM:-W3F78V6W2H}"
MARKETING_VERSION="${MARKETING_VERSION:-1.0.3}"
BUILD_NUMBER="${BUILD_NUMBER:-$(date -u +%Y%m%d%H%M)}"
ASC_APP_ID="${ASC_APP_ID:-6845321894}"
RELEASE_NOTES="${RELEASE_NOTES:-}"

# If invoked on Linux, rsync the workspace to MAC_HOST and re-exec remotely.
if [ "$(uname -s)" != "Darwin" ]; then
    echo "==> [Linux -> ${MAC_HOST}] Syncing repo to ${MAC_HOST}:${MAC_PATH}..."
    rsync -av --delete \
        --exclude 'target/' \
        --exclude '.git/' \
        --exclude 'ios/build/' \
        --exclude 'ios/*.xcodeproj/' \
        --exclude 'ios/Frameworks/' \
        --exclude 'ios/Generated/' \
        "${REPO_ROOT}/" "${MAC_HOST}:${MAC_PATH}/" >/dev/null

    REMOTE_ENV="DEVELOPMENT_TEAM='${TEAM_ID}' MARKETING_VERSION='${MARKETING_VERSION}' BUILD_NUMBER='${BUILD_NUMBER}' ASC_APP_ID='${ASC_APP_ID}' SKIP_FFI='${SKIP_FFI:-0}'"
    if [ -n "${ASC_KEY_ID:-}" ]; then REMOTE_ENV="${REMOTE_ENV} ASC_KEY_ID='${ASC_KEY_ID}'"; fi
    if [ -n "${ASC_ISSUER_ID:-}" ]; then REMOTE_ENV="${REMOTE_ENV} ASC_ISSUER_ID='${ASC_ISSUER_ID}'"; fi
    if [ -n "${ASC_KEY_PATH:-}" ]; then REMOTE_ENV="${REMOTE_ENV} ASC_KEY_PATH='${ASC_KEY_PATH}'"; fi
    if [ -n "${RELEASE_NOTES:-}" ]; then
        NOTES_B64="$(printf '%s' "${RELEASE_NOTES}" | base64 | tr -d '\n')"
        REMOTE_ENV="${REMOTE_ENV} RELEASE_NOTES_B64='${NOTES_B64}'"
    fi

    REMOTE_ARGS=""
    for arg in "$@"; do
        REMOTE_ARGS="${REMOTE_ARGS} $(printf '%q' "$arg")"
    done

    SSH_BIN="/usr/bin/ssh"
    [ -x "$SSH_BIN" ] || SSH_BIN="ssh"
    exec "$SSH_BIN" "${MAC_HOST}" "caffeinate -ims sh -c \"cd ${MAC_PATH} && ${REMOTE_ENV} tools/release-testflight.sh${REMOTE_ARGS}\""
fi

# ---- macOS builder execution ----
IOS_DIR="${REPO_ROOT}/ios"
OUT_DIR="${REPO_ROOT}/target/testflight"
ARCHIVE_PATH="${OUT_DIR}/Muxed.xcarchive"
EXPORT_DIR="${OUT_DIR}/export"
UPLOAD=0
UNSIGNED=0

if [ -n "${RELEASE_NOTES_B64:-}" ] && [ -z "${RELEASE_NOTES}" ]; then
    RELEASE_NOTES="$(python3 -c 'import base64, os, sys; sys.stdout.write(base64.b64decode(os.environ["RELEASE_NOTES_B64"]).decode())')"
fi

while [ "$#" -gt 0 ]; do
    case "$1" in
        --upload) UPLOAD=1 ;;
        --unsigned) UNSIGNED=1 ;;
        --notes)
            shift
            RELEASE_NOTES="${1:-}"
            ;;
    esac
    shift
done

export PATH="$HOME/.rustup/toolchains/stable-aarch64-apple-darwin/bin:$HOME/.cargo/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"

# Load per-machine TestFlight secrets from ~/.config/muxed/testflight.env if present
if [ -f "$HOME/.config/muxed/testflight.env" ]; then
    # shellcheck disable=SC1090
    source "$HOME/.config/muxed/testflight.env"
fi

if [ "${UNSIGNED}" -eq 0 ]; then
    if [ -n "${CI_KEYCHAIN_PATH:-}" ] && [ -n "${CI_KEYCHAIN_PASSWORD:-}" ]; then
        security unlock-keychain -p "${CI_KEYCHAIN_PASSWORD}" "${CI_KEYCHAIN_PATH}"
    elif [ -n "${MAC_KEYCHAIN_PASSWORD:-}" ]; then
        security unlock-keychain -p "${MAC_KEYCHAIN_PASSWORD}" "$HOME/Library/Keychains/login.keychain-db"
    fi
fi

if [ "${SKIP_FFI:-0}" = "1" ] && [ -d "${IOS_DIR}/Frameworks/ZjmFfi.xcframework" ]; then
    echo "==> [1/4] Reusing existing ZjmFfi.xcframework (SKIP_FFI=1)..."
else
    echo "==> [1/4] Building Rust iOS XCFramework (${PROFILE:-release})..."
    PROFILE="${PROFILE:-release}" "${REPO_ROOT}/tools/build-ios-ffi.sh"
fi

echo "==> [2/4] Generating Muxed.xcodeproj (version=${MARKETING_VERSION}, build=${BUILD_NUMBER}, team=${TEAM_ID})..."
cd "${IOS_DIR}"
xcodegen generate

rm -rf "${OUT_DIR}"
mkdir -p "${OUT_DIR}"

AUTH_FLAGS=()
if [ -n "${ASC_KEY_ID:-}" ] && [ -n "${ASC_ISSUER_ID:-}" ]; then
    KEY_FILE="${ASC_KEY_PATH:-$HOME/.appstoreconnect/private_keys/AuthKey_${ASC_KEY_ID}.p8}"
    if [ -f "${KEY_FILE}" ]; then
        AUTH_FLAGS=(
            -authenticationKeyPath "${KEY_FILE}"
            -authenticationKeyID "${ASC_KEY_ID}"
            -authenticationKeyIssuerID "${ASC_ISSUER_ID}"
        )
    fi
fi

echo "==> [3/4] Archiving Release build for generic/platform=iOS..."
SIGN_FLAGS=(-allowProvisioningUpdates)
if [ "${UNSIGNED}" -eq 1 ]; then
    SIGN_FLAGS=(CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="")
elif [ -n "${DIST_PROFILE_NAME:-}" ]; then
    SIGN_FLAGS=(
        CODE_SIGN_STYLE=Manual
        CODE_SIGN_IDENTITY="Apple Distribution"
        PROVISIONING_PROFILE_SPECIFIER="${DIST_PROFILE_NAME}"
    )
    if [ -n "${CI_KEYCHAIN_PATH:-}" ]; then
        SIGN_FLAGS+=(OTHER_CODE_SIGN_FLAGS="--keychain ${CI_KEYCHAIN_PATH}")
    fi
fi

xcodebuild \
    -project Muxed.xcodeproj \
    -scheme Muxed \
    -configuration Release \
    -destination "generic/platform=iOS" \
    -archivePath "${ARCHIVE_PATH}" \
    MARKETING_VERSION="${MARKETING_VERSION}" \
    CURRENT_PROJECT_VERSION="${BUILD_NUMBER}" \
    DEVELOPMENT_TEAM="${TEAM_ID}" \
    "${SIGN_FLAGS[@]}" \
    ${AUTH_FLAGS[@]+"${AUTH_FLAGS[@]}"} \
    archive

if [ "${UNSIGNED}" -eq 1 ]; then
    echo "==> [4/4] Unsigned Release archive verified: ${ARCHIVE_PATH}"
    exit 0
fi

if [ -n "${DIST_PROFILE_NAME:-}" ]; then
cat > "${OUT_DIR}/ExportOptions.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>method</key>
    <string>app-store-connect</string>
    <key>teamID</key>
    <string>${TEAM_ID}</string>
    <key>signingStyle</key>
    <string>manual</string>
    <key>signingCertificate</key>
    <string>Apple Distribution</string>
    <key>provisioningProfiles</key>
    <dict>
        <key>com.nilcoast.muxed</key>
        <string>${DIST_PROFILE_NAME}</string>
    </dict>
    <key>uploadSymbols</key>
    <true/>
    <key>stripSwiftSymbols</key>
    <true/>
</dict>
</plist>
EOF
else
cat > "${OUT_DIR}/ExportOptions.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>method</key>
    <string>app-store-connect</string>
    <key>teamID</key>
    <string>${TEAM_ID}</string>
    <key>signingStyle</key>
    <string>automatic</string>
    <key>uploadSymbols</key>
    <true/>
    <key>stripSwiftSymbols</key>
    <true/>
</dict>
</plist>
EOF
fi

echo "==> Exporting App Store Connect IPA..."
xcodebuild \
    -exportArchive \
    -archivePath "${ARCHIVE_PATH}" \
    -exportOptionsPlist "${OUT_DIR}/ExportOptions.plist" \
    -exportPath "${EXPORT_DIR}" \
    ${AUTH_FLAGS[@]+"${AUTH_FLAGS[@]}"}

IPA_PATH="$(find "${EXPORT_DIR}" -maxdepth 1 -name '*.ipa' | head -1)"
echo "==> Exported IPA: ${IPA_PATH}"

if [ "${UPLOAD}" -eq 1 ]; then
    echo "==> [4/4] Uploading ${IPA_PATH} to TestFlight (v${MARKETING_VERSION} build ${BUILD_NUMBER})..."
    if [ -n "${ASC_KEY_ID:-}" ] && [ -n "${ASC_ISSUER_ID:-}" ]; then
        xcrun altool --upload-app \
            -f "${IPA_PATH}" \
            -t ios \
            --apiKey "${ASC_KEY_ID}" \
            --apiIssuer "${ASC_ISSUER_ID}"

        echo "==> Finalizing TestFlight build ${BUILD_NUMBER} on App Store Connect..."
        KEY_FILE="${ASC_KEY_PATH:-$HOME/.appstoreconnect/private_keys/AuthKey_${ASC_KEY_ID}.p8}"
        python3 - "${ASC_KEY_ID}" "${ASC_ISSUER_ID}" "${KEY_FILE}" "${ASC_APP_ID}" "${BUILD_NUMBER}" "${RELEASE_NOTES}" <<'PY'
import base64, json, subprocess, sys, time, urllib.error, urllib.request

key_id, issuer_id, key_path, app_id, build_num, notes = sys.argv[1:7]

def b64u(b):
    return base64.urlsafe_b64encode(b).rstrip(b"=").decode()

def asc(method, path, body=None):
    hdr = b64u(json.dumps({"alg": "ES256", "kid": key_id, "typ": "JWT"}, separators=(",", ":")).encode())
    now = int(time.time())
    pay = b64u(json.dumps({"iss": issuer_id, "iat": now, "exp": now + 600, "aud": "appstoreconnect-v1"}, separators=(",", ":")).encode())
    der = subprocess.check_output(["openssl", "dgst", "-sha256", "-sign", key_path], input=f"{hdr}.{pay}".encode())
    i = 2 if der[1] < 0x80 else 2 + (der[1] & 0x7f)
    r_len = der[i + 1]; r = der[i + 2 : i + 2 + r_len].lstrip(b"\x00").rjust(32, b"\x00")
    i = i + 2 + r_len
    s_len = der[i + 1]; s = der[i + 2 : i + 2 + s_len].lstrip(b"\x00").rjust(32, b"\x00")
    tok = f"{hdr}.{pay}.{b64u(r + s)}"
    data = json.dumps(body).encode() if body is not None else None
    headers = {"Authorization": f"Bearer {tok}"}
    if data is not None:
        headers["Content-Type"] = "application/json"
    req = urllib.request.Request("https://api.appstoreconnect.apple.com" + path, data=data, headers=headers, method=method)
    try:
        with urllib.request.urlopen(req, timeout=20) as resp:
            raw = resp.read()
            return json.loads(raw) if raw else {}
    except urllib.error.HTTPError as e:
        raise RuntimeError(f"ASC {method} {path} -> {e.code}: {e.read().decode()}")

build_id = None
for attempt in range(1, 37):
    builds = asc("GET", f"/v1/builds?filter[app]={app_id}&filter[version]={build_num}&limit=5").get("data", [])
    if builds:
        b = builds[0]
        state = b["attributes"].get("processingState")
        print(f"Build {build_num} found (id={b['id']}, state={state})")
        if state == "VALID":
            build_id = b["id"]
            break
        if state in ("FAILED", "INVALID"):
            raise RuntimeError(f"App Store Connect rejected build {build_num}: state={state}")
    else:
        print(f"[{attempt}/36] Waiting for build {build_num} to appear on App Store Connect...")
    time.sleep(10)

if not build_id:
    raise RuntimeError(f"Timed out waiting for build {build_num} to reach VALID state")

if notes.strip():
    locs = asc("GET", f"/v1/builds/{build_id}/betaBuildLocalizations").get("data", [])
    en_loc = next((l for l in locs if l["attributes"].get("locale") == "en-US"), None)
    if en_loc:
        asc("PATCH", f"/v1/betaBuildLocalizations/{en_loc['id']}", {
            "data": {
                "type": "betaBuildLocalizations",
                "id": en_loc["id"],
                "attributes": {"whatsNew": notes},
            }
        })
        print(f"Updated en-US TestFlight notes on build {build_num}")
    else:
        asc("POST", "/v1/betaBuildLocalizations", {
            "data": {
                "type": "betaBuildLocalizations",
                "attributes": {"locale": "en-US", "whatsNew": notes},
                "relationships": {"build": {"data": {"type": "builds", "id": build_id}}},
            }
        })
        print(f"Created en-US TestFlight notes on build {build_num}")

groups = asc("GET", f"/v1/apps/{app_id}/betaGroups").get("data", [])
ext_ids = [g["id"] for g in groups if not g["attributes"].get("isInternalGroup")]
if ext_ids:
    asc("POST", f"/v1/builds/{build_id}/relationships/betaGroups", {
        "data": [{"type": "betaGroups", "id": gid} for gid in ext_ids]
    })
    print(f"Attached build {build_num} to {len(ext_ids)} external beta group(s)")
    try:
        asc("POST", "/v1/betaAppReviewSubmissions", {
            "data": {
                "type": "betaAppReviewSubmissions",
                "relationships": {"build": {"data": {"type": "builds", "id": build_id}}},
            }
        })
        print(f"Submitted build {build_num} for Beta App Review")
    except RuntimeError as err:
        if "409" not in str(err):
            raise
PY
    else
        echo "ERROR: Set ASC_KEY_ID and ASC_ISSUER_ID in ~/.config/muxed/testflight.env on ${MAC_HOST} to upload." >&2
        exit 1
    fi
else
    echo "==> [4/4] Signed Archive + IPA complete: ${IPA_PATH}"
fi
