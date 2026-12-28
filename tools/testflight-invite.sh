#!/usr/bin/env bash
# Invite one or more emails to Muxed TestFlight via the App Store Connect API.
# Uses local ~/.appstoreconnect/private_keys/AuthKey_<KEY_ID>.p8 if present; otherwise
# executes over SSH on MAC_HOST (default: erik-mbp).
#
# Usage:
#   tools/testflight-invite.sh alice@example.com bob@example.com
#   BETA_GROUP="Friends" tools/testflight-invite.sh alice@example.com
set -euo pipefail

if [ "$#" -lt 1 ]; then
    echo "Usage: $0 <email1> [email2 ...]" >&2
    exit 1
fi

if [ -f "$HOME/.config/muxed/testflight.env" ]; then
    # shellcheck disable=SC1090
    source "$HOME/.config/muxed/testflight.env"
fi

ASC_KEY_ID="${ASC_KEY_ID:-}"
ASC_ISSUER_ID="${ASC_ISSUER_ID:-}"
ASC_KEY_PATH="${ASC_KEY_PATH:-$HOME/.appstoreconnect/private_keys/AuthKey_${ASC_KEY_ID}.p8}"
APP_ID="${ASC_APP_ID:-6845321894}"
BETA_GROUP="${BETA_GROUP:-Beta Testers}"
MAC_HOST="${MAC_HOST:-erik-mbp}"

run_py() {
    python3 - "${ASC_KEY_ID}" "${ASC_ISSUER_ID}" "${ASC_KEY_PATH}" "${APP_ID}" "${BETA_GROUP}" "$@" <<'PY'
import base64, json, subprocess, sys, time, urllib.error, urllib.parse, urllib.request

key_id, issuer_id, key_path, app_id, group_name = sys.argv[1:6]
emails = sys.argv[6:]

def b64u(b):
    return base64.urlsafe_b64encode(b).rstrip(b"=").decode()

def asc(method, path, body=None):
    hdr = b64u(json.dumps({"alg": "ES256", "kid": key_id, "typ": "JWT"}, separators=(",", ":")).encode())
    now = int(time.time())
    pay = b64u(json.dumps({"iss": issuer_id, "iat": now, "exp": now + 600, "aud": "appstoreconnect-v1"}, separators=(",", ":")).encode())
    der = subprocess.check_output(["openssl", "dgst", "-sha256", "-sign", key_path], input=f"{hdr}.{pay}".encode())
    i = 2 if der[1] < 0x80 else 2 + (der[1] & 0x7f)
    r_len = der[i+1]; r = der[i+2:i+2+r_len].lstrip(b"\x00").rjust(32, b"\x00")
    i = i + 2 + r_len
    s_len = der[i+1]; s = der[i+2:i+2+s_len].lstrip(b"\x00").rjust(32, b"\x00")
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

# 1. Find or create an external beta group for the app
groups = asc("GET", f"/v1/apps/{app_id}/betaGroups").get("data", [])
ext_group = next((g for g in groups if not g["attributes"].get("isInternalGroup")), None)
if ext_group is None:
    ext_group = asc("POST", "/v1/betaGroups", {
        "data": {
            "type": "betaGroups",
            "attributes": {"name": group_name},
            "relationships": {"app": {"data": {"type": "apps", "id": app_id}}},
        }
    })["data"]
    print(f"Created external beta group: {ext_group['attributes']['name']} ({ext_group['id']})")
else:
    print(f"Using external beta group: {ext_group['attributes']['name']} ({ext_group['id']})")

group_id = ext_group["id"]

# 2. Attach latest VALID build to the beta group if not already attached
builds = asc("GET", f"/v1/apps/{app_id}/builds?limit=5").get("data", [])
valid_build = next((b for b in builds if b["attributes"].get("processingState") == "VALID" and not b["attributes"].get("expired")), None)
if valid_build:
    existing_builds = asc("GET", f"/v1/betaGroups/{group_id}/builds?limit=20").get("data", [])
    if not any(b["id"] == valid_build["id"] for b in existing_builds):
        asc("POST", f"/v1/betaGroups/{group_id}/relationships/builds", {
            "data": [{"type": "builds", "id": valid_build["id"]}]
        })
        print(f"Attached build {valid_build['attributes']['version']} ({valid_build['id']}) to group")
    else:
        print(f"Build {valid_build['attributes']['version']} already attached to group")
else:
    print("WARNING: No VALID unexpired build found on app yet")

# 3. Invite / add each email to the beta group (POST /v1/betaTesters handles per-app tester creation cleanly)
for email in emails:
    email = email.strip()
    try:
        created = asc("POST", "/v1/betaTesters", {
            "data": {
                "type": "betaTesters",
                "attributes": {"email": email},
                "relationships": {
                    "betaGroups": {"data": [{"type": "betaGroups", "id": group_id}]}
                },
            }
        })["data"]
        print(f"Invited {email} ({created['id']}) to group {group_id}")
    except RuntimeError as err:
        if "409" in str(err):
            print(f"Already invited or assigned: {email}")
        else:
            raise
PY
}

if [ -f "${ASC_KEY_PATH}" ]; then
    run_py "$@"
else
    SSH_BIN="/usr/bin/ssh"
    [ -x "$SSH_BIN" ] || SSH_BIN="ssh"
    exec "$SSH_BIN" -o ConnectTimeout=8 "${MAC_HOST}" "bash -s -- $(printf '%q ' "$@")" < "$0"
fi
