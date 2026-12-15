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
  xcodebuild archive "$@"
}

verify_calendar_settings() {
  [ -n "$calendar_client_id" ] || return 0
  python3 - "$1" "$calendar_client_id" "$calendar_callback_scheme" <<'PY'
import plistlib
import sys

path, client_id, callback_scheme = sys.argv[1:]
with open(path, "rb") as plist:
    info = plistlib.load(plist)
schemes = {
    scheme
    for url_type in info.get("CFBundleURLTypes", [])
    for scheme in url_type.get("CFBundleURLSchemes", [])
}
if info.get("GoogleOAuthClientID") != client_id or callback_scheme not in schemes:
    sys.exit("Google Calendar client ID or callback scheme is missing from the exported app.")
print("   Google Calendar client ID and callback scheme: ok")
PY
}
