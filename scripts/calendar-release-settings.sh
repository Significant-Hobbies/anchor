#!/bin/bash

# A native Google OAuth client ID is a public app identifier. Its callback
# scheme must be registered in the same bundle that uses the client ID.
calendar_client_id="${ANCHOR_GOOGLE_CALENDAR_CLIENT_ID:-}"
calendar_callback_scheme=""
if [ -n "$calendar_client_id" ]; then
  if [[ ! "$calendar_client_id" =~ ^[0-9]+-[A-Za-z0-9_-]+\.apps\.googleusercontent\.com$ ]]; then
    echo "✘ ANCHOR_GOOGLE_CALENDAR_CLIENT_ID must be a native Google OAuth client ID." >&2
    exit 2
  fi
  calendar_callback_scheme="com.googleusercontent.apps.${calendar_client_id%%.apps.googleusercontent.com}"
fi

archive_anchor() {
  if [ -n "$calendar_client_id" ]; then
    set -- "$@" "GOOGLE_OAUTH_CLIENT_ID=$calendar_client_id" \
      "GOOGLE_OAUTH_URL_SCHEME=$calendar_callback_scheme"
  fi
  if [ "${ANCHOR_HOSTED_QUALIFICATION:-0}" = "1" ]; then
    set -- "$@" 'SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) ANCHOR_HOSTED_QUALIFICATION'
  fi
  xcodebuild archive "$@"
}

verify_calendar_settings() {
  python3 - "$1" "$calendar_client_id" <<'PY'
import plistlib
import re
import sys

path, expected_client_id = sys.argv[1:]
with open(path, "rb") as plist:
    info = plistlib.load(plist)
client_id = info.get("GoogleOAuthClientID", "")
schemes = {
    scheme
    for url_type in info.get("CFBundleURLTypes", [])
    for scheme in url_type.get("CFBundleURLSchemes", [])
}
if expected_client_id and client_id != expected_client_id:
    sys.exit("The exported app does not contain the requested Google Calendar client ID.")
if client_id:
    if not re.fullmatch(r"[0-9]+-[A-Za-z0-9_-]+\.apps\.googleusercontent\.com", client_id):
        sys.exit("The exported app has an invalid Google Calendar client ID.")
    callback_scheme = ".".join(reversed(client_id.split(".")))
    if callback_scheme not in schemes:
        sys.exit("The exported app is missing its Google Calendar callback scheme.")
    print("   Google Calendar client ID and callback scheme: ok")
elif any(scheme.startswith("com.googleusercontent.apps.") for scheme in schemes):
    sys.exit("The exported app registers a Google callback scheme without a client ID.")
else:
    print("   Google Calendar: not configured")
PY
}
