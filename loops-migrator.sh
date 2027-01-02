#!/usr/bin/env bash
# loops-migrator.sh
# Copyright (c) 2026 Oliver Pifferi
# ---------------------
# Exports, verifies and re-publishes a portable Loops account backup.
# Dependencies: curl, jq, and either shasum or sha256sum.

set -o pipefail

SCRIPT_VERSION="0.4.1"
DEFAULT_SOURCE="${LOOPS_SOURCE:-https://your.loops.tld}"
REQUEST_DELAY="${REQUEST_DELAY:-0.5}"
MAX_RETRIES="${MAX_RETRIES:-3}"
RETRY_BASE_DELAY="${RETRY_BASE_DELAY:-1}"
CONNECT_TIMEOUT="${CONNECT_TIMEOUT:-15}"
REQUEST_TIMEOUT="${REQUEST_TIMEOUT:-180}"

API_TOKEN=""
API_RESPONSE=""
API_HTTP_CODE="000"
DEBUG=0
METADATA_ONLY=0
ALLOW_HTTP=0
FORCE=0
RESTART=0
DRY_RUN=0
ASSUME_YES=0
ALLOW_SAME_INSTANCE=0
SKIP_THUMBNAILS=0
SKIP_INVALID=0
IMPORT_TEMP_DIR=""
UPLOAD_UNCERTAIN=0
AUTH_WRITE=0
NO_BROWSER=0
AUTH_MANUAL=0
OAUTH_LISTENER_PID=""
OAUTH_TEMP_DIR=""
OAUTH_CALLBACK_FILE=""
OAUTH_LOOPBACK_PORT=""

usage() {
    cat <<'EOF'
Loops Migrator — export, verify and re-publish Loops videos

Usage:
  ./loops-migrator.sh auth   [--source URL] [--token-file FILE]
                           [--write] [--client-name NAME] [--no-browser]
                           [--manual-code] [--force] [--debug]
  ./loops-migrator.sh export [--source URL] [--token TOKEN | --token-file FILE]
                           [--output-dir DIR] [--metadata-only] [--restart]
                           [--force] [--debug]
  ./loops-migrator.sh check  [--source URL] [--token TOKEN | --token-file FILE]
  ./loops-migrator.sh verify --output-dir DIR
  ./loops-migrator.sh import --target URL --input-dir DIR
                           [--token TOKEN | --token-file FILE] [--dry-run]
                           [--skip-thumbnails] [--skip-invalid] [--yes] [--debug]
  ./loops-migrator.sh --version

Options:
  --source URL       Loops instance (default: https://your.loops.tld)
  --target URL       Target Loops instance for import
  --token TOKEN      OAuth 2.0 bearer token
  --token-file FILE  Read the token from FILE; auth writes the new token there
  --write             Also request video creation access for imports (auth only)
  --client-name NAME  OAuth client name (default: Loops Migrator)
  --no-browser        Print the authorization URL without opening it (auth only)
  --manual-code       Use the out-of-band copy/paste flow instead of localhost
  --output-dir DIR   Backup directory (default: ./loops_backup_TIMESTAMP)
  --input-dir DIR    Existing backup directory to import
  --metadata-only    Export JSON metadata without downloading media
  --restart          Discard an unfinished .partial export and start again
  --force            Replace an existing backup or OAuth token file
  --dry-run          Validate an import without uploading anything
  --skip-thumbnails  Import videos without custom thumbnails
  --skip-invalid     Import the valid posts even if others fail validation
  --yes              Skip the import confirmation prompt
  --allow-same-instance  Permit re-publishing to the original source instance
  --allow-http       Allow plain HTTP for a local/test instance
  --debug            Print request methods, URLs and response codes (never tokens)
  -h, --help         Show this help

The token can also be supplied through LOOPS_TOKEN or LOOPS_TOKEN_FILE.
Runtime tuning: REQUEST_DELAY, MAX_RETRIES, RETRY_BASE_DELAY,
CONNECT_TIMEOUT and REQUEST_TIMEOUT.
EOF
}

die() { echo "  x $*" >&2; exit 1; }
warn() { echo "  ! $*" >&2; }
write_failed() { die "Could not write ${1}. Check free space and permissions."; }
rdelay() { sleep "$REQUEST_DELAY"; }

require_option_value() {
    [[ $# -ge 2 ]] || die "${1} requires a non-empty value."
    [[ -n "$2" && "$2" != --* ]] || die "${1} requires a non-empty value."
}

check_deps() {
    local missing_tools=() command_name
    for command_name in curl jq; do
        command -v "$command_name" >/dev/null 2>&1 || missing_tools+=("$command_name")
    done
    if ! command -v shasum >/dev/null 2>&1 && ! command -v sha256sum >/dev/null 2>&1; then
        missing_tools+=("shasum/sha256sum")
    fi
    [[ ${#missing_tools[@]} -eq 0 ]] || die "Missing required tools: ${missing_tools[*]}"
}

validate_runtime_options() {
    [[ "$REQUEST_DELAY" =~ ^[0-9]+([.][0-9]+)?$ ]] || die "REQUEST_DELAY must be a non-negative number."
    [[ "$MAX_RETRIES" =~ ^[0-9]+$ ]] || die "MAX_RETRIES must be a non-negative integer."
    [[ "$RETRY_BASE_DELAY" =~ ^[0-9]+$ ]] || die "RETRY_BASE_DELAY must be a non-negative integer."
    [[ "$CONNECT_TIMEOUT" =~ ^[1-9][0-9]*$ ]] || die "CONNECT_TIMEOUT must be a positive integer."
    [[ "$REQUEST_TIMEOUT" =~ ^[1-9][0-9]*$ ]] || die "REQUEST_TIMEOUT must be a positive integer."
}

normalise_source() {
    local source_url="${1%/}"
    if [[ "$ALLOW_HTTP" -eq 1 ]]; then
        [[ "$source_url" =~ ^https?://[^/]+$ ]] || die "Invalid instance URL: ${1}"
    else
        [[ "$source_url" =~ ^https://[^/]+$ ]] || die "Invalid HTTPS instance URL: ${1}"
    fi
    printf '%s' "$source_url"
}

normalise_output_dir() {
    local output_path="$1"
    [[ -n "$output_path" && "$output_path" != "/" ]] || die "Unsafe output directory: ${output_path:-empty}"
    if [[ "$output_path" != /* ]]; then
        output_path="$(pwd)/${output_path}"
    fi
    printf '%s' "${output_path%/}"
}

file_permission_mode() {
    local target="$1" mode
    mode=$(stat -f '%Lp' "$target" 2>/dev/null)
    if [[ "$mode" =~ ^[0-7]{3,4}$ ]]; then
        printf '%s' "$mode"
        return 0
    fi
    mode=$(stat -c '%a' "$target" 2>/dev/null)
    if [[ "$mode" =~ ^[0-7]{3,4}$ ]]; then
        printf '%s' "$mode"
        return 0
    fi
    return 1
}

read_token_file() {
    local token_path="$1" perms group_perm other_perm
    [[ -f "$token_path" ]] || die "Token file not found: ${token_path}"
    API_TOKEN=$(tr -d '\r\n' <"$token_path")
    [[ -n "$API_TOKEN" ]] || die "Token file is empty: ${token_path}"
    if perms=$(file_permission_mode "$token_path"); then
        group_perm="${perms: -2:1}"
        other_perm="${perms: -1:1}"
        if (( (8#$group_perm & 4) != 0 || (8#$other_perm & 4) != 0 )); then
            warn "Token file ${token_path} is readable by group or others; consider: chmod 600 ${token_path}"
        fi
    fi
}

# Escape a value for a double-quoted string in a curl config or form option.
curl_quote() { printf '%s' "$1" | sed 's/[\\"]/\\&/g'; }

# Pass the bearer token through stdin so it never shows up in the process list.
curl_api() {
    if [[ -z "$API_TOKEN" ]]; then
        curl "$@"
    else
        printf 'header = "Authorization: Bearer %s"\n' "$(curl_quote "$API_TOKEN")" | curl -K - "$@"
        return "${PIPESTATUS[1]}"
    fi
}

oauth_post() {
    local request_url="$1" request_body="$2" response_file headers_file http_code curl_rc
    local attempt=0 retry_delay retry_after

    while true; do
        response_file=$(mktemp) || die "Could not create a temporary OAuth response file."
        headers_file=$(mktemp) || { rm -f "$response_file"; die "Could not create a temporary OAuth headers file."; }
        [[ "$DEBUG" -eq 1 ]] && echo "  -> POST ${request_url}" >&2
        rdelay
        curl_rc=0
        http_code=$(curl -sS --connect-timeout "$CONNECT_TIMEOUT" --max-time "$REQUEST_TIMEOUT" \
            -D "$headers_file" -o "$response_file" -w '%{http_code}' -X POST \
            -H 'Accept: application/json' -H 'Content-Type: application/json' \
            --data-binary @- "$request_url" <<<"$request_body") || curl_rc=$?
        API_RESPONSE=$(<"$response_file")
        API_HTTP_CODE="${http_code:-000}"
        retry_after=$(tr -d '\r' <"$headers_file" | sed -n 's/^[Rr]etry-[Aa]fter:[[:space:]]*//p' | tail -n 1)
        rm -f "$response_file" "$headers_file"
        [[ "$DEBUG" -eq 1 ]] && echo "  <- HTTP ${API_HTTP_CODE}" >&2

        if [[ "$curl_rc" -eq 0 && "$API_HTTP_CODE" != 429 && ! "$API_HTTP_CODE" =~ ^5[0-9][0-9]$ ]]; then
            return 0
        fi
        if [[ "$attempt" -ge "$MAX_RETRIES" ]]; then
            [[ "$curl_rc" -eq 0 ]] && return 0
            die "OAuth request failed after $((MAX_RETRIES + 1)) attempts: POST ${request_url} (curl ${curl_rc})."
        fi

        retry_delay=$((RETRY_BASE_DELAY * (2 ** attempt)))
        if [[ "$API_HTTP_CODE" == 429 && "$retry_after" =~ ^[0-9]+$ ]]; then
            retry_delay="$retry_after"
        fi
        attempt=$((attempt + 1))
        echo "  OAuth request rate-limited or failed; retrying in ${retry_delay}s (attempt $((attempt + 1))/$((MAX_RETRIES + 1))) ..." >&2
        sleep "$retry_delay"
    done
}

generate_oauth_state() {
    od -An -N24 -tx1 /dev/urandom | tr -d '[:space:]'
}

start_oauth_listener() {
    local port_file temp_root waited=0
    temp_root="${TMPDIR:-/tmp}"
    OAUTH_TEMP_DIR=$(mktemp -d "${temp_root%/}/loops-migrator-oauth.XXXXXX") || \
        die "Could not create the OAuth callback directory."
    chmod 700 "$OAUTH_TEMP_DIR" || { cleanup_oauth_listener; die "Could not secure the OAuth callback directory."; }
    OAUTH_CALLBACK_FILE="${OAUTH_TEMP_DIR}/callback.json"
    port_file="${OAUTH_TEMP_DIR}/port"

    python3 - "$OAUTH_CALLBACK_FILE" "$port_file" <<'PY' &
import html
import json
import os
import sys
import tempfile
import time
from http.server import BaseHTTPRequestHandler
from socketserver import TCPServer
from urllib.parse import parse_qs, urlparse

result_path = sys.argv[1]
port_path = sys.argv[2]


def store_result(payload):
    fd, temporary_path = tempfile.mkstemp(dir=os.path.dirname(result_path))
    with os.fdopen(fd, "w", encoding="utf-8") as output:
        json.dump(payload, output)
    os.replace(temporary_path, result_path)


class CallbackHandler(BaseHTTPRequestHandler):
    # Browsers may open speculative connections without ever sending a request.
    timeout = 5

    def do_GET(self):
        parsed = urlparse(self.path)
        query = parse_qs(parsed.query)
        payload = {
            key: query.get(key, [""])[0]
            for key in ("code", "state", "error", "error_description")
        }
        if parsed.path != "/callback" or not (payload["code"] or payload["error"]):
            self.reply(404, "Invalid callback",
                       "This is not the expected Loops OAuth callback.")
            return
        # Answer first: the migrator stops this listener once the result exists.
        try:
            if payload["error"]:
                self.reply(200, "Authorization declined",
                           payload["error_description"] or payload["error"])
            else:
                self.reply(200, "Authorization received",
                           "You can close this window and return to Loops Migrator.")
        finally:
            store_result(payload)

    def reply(self, status, title, message):
        body = ("<!doctype html><meta charset=utf-8><title>{0}</title>"
                "<style>body{{font:18px system-ui;max-width:42rem;margin:10vh auto;padding:2rem}}"
                "h1{{font-size:1.6rem}}</style><h1>{0}</h1><p>{1}</p>").format(
                    html.escape(title), html.escape(message))
        encoded = body.encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(encoded)))
        self.end_headers()
        self.wfile.write(encoded)

    def log_message(self, *_args):
        pass


# The socket is bound before the port is reported, so the redirect URI can
# never reference a port another process has taken. HTTPServer would also look
# up the host name of 127.0.0.1, which can take longer than 15s on macOS.
server = TCPServer(("127.0.0.1", 0), CallbackHandler)
with open(port_path + ".tmp", "w", encoding="ascii") as port_output:
    port_output.write(str(server.server_address[1]))
os.replace(port_path + ".tmp", port_path)

# Keep serving until the real callback arrives; favicon requests and stray
# connections must not use up the listener.
deadline = time.monotonic() + 300
while not os.path.exists(result_path) and time.monotonic() < deadline:
    server.timeout = max(0.1, deadline - time.monotonic())
    server.handle_request()
server.server_close()
PY
    OAUTH_LISTENER_PID=$!
    while [[ ! -s "$port_file" && "$waited" -lt 15 ]]; do
        if ! kill -0 "$OAUTH_LISTENER_PID" >/dev/null 2>&1; then
            break
        fi
        sleep 1
        waited=$((waited + 1))
    done
    if [[ ! -s "$port_file" ]]; then
        cleanup_oauth_listener
        die "Could not start the local OAuth callback. Use --manual-code as a fallback."
    fi
    OAUTH_LOOPBACK_PORT=$(<"$port_file")
    [[ "$OAUTH_LOOPBACK_PORT" =~ ^[0-9]+$ ]] || { cleanup_oauth_listener; die "Invalid local OAuth callback port."; }
    rm -f "$port_file"
}

cleanup_oauth_listener() {
    if [[ -n "$OAUTH_LISTENER_PID" ]] && kill -0 "$OAUTH_LISTENER_PID" >/dev/null 2>&1; then
        kill "$OAUTH_LISTENER_PID" >/dev/null 2>&1 || true
        wait "$OAUTH_LISTENER_PID" >/dev/null 2>&1 || true
    fi
    OAUTH_LISTENER_PID=""
    if [[ -n "$OAUTH_TEMP_DIR" && -d "$OAUTH_TEMP_DIR" && \
        "$(basename "$OAUTH_TEMP_DIR")" == loops-migrator-oauth.* ]]; then
        rm -rf -- "$OAUTH_TEMP_DIR"
    fi
    OAUTH_TEMP_DIR=""
    OAUTH_CALLBACK_FILE=""
    OAUTH_LOOPBACK_PORT=""
}

wait_for_oauth_callback() {
    local waited=0
    while [[ ! -s "$OAUTH_CALLBACK_FILE" && "$waited" -lt 300 ]]; do
        if ! kill -0 "$OAUTH_LISTENER_PID" >/dev/null 2>&1; then
            break
        fi
        sleep 1
        waited=$((waited + 1))
    done
    [[ -s "$OAUTH_CALLBACK_FILE" ]]
}

open_authorization_url() {
    local authorization_url="$1"
    if [[ "$NO_BROWSER" -eq 1 ]]; then
        return 1
    elif command -v open >/dev/null 2>&1; then
        open "$authorization_url" >/dev/null 2>&1
    elif command -v xdg-open >/dev/null 2>&1; then
        xdg-open "$authorization_url" >/dev/null 2>&1
    else
        return 1
    fi
}

write_token_file() {
    local token_path="$1" token_value="$2" token_dir temporary_file
    [[ -n "$token_path" && "$token_path" != "/" ]] || die "Unsafe token file path: ${token_path:-empty}"
    [[ ! -L "$token_path" ]] || die "Refusing to replace a symlinked token file: ${token_path}"
    if [[ -e "$token_path" && "$FORCE" -ne 1 ]]; then
        die "Token file already exists: ${token_path}. Use --force to replace it."
    fi
    token_dir=$(dirname "$token_path")
    mkdir -p "$token_dir" || die "Could not create token directory: ${token_dir}"
    temporary_file=$(mktemp "${token_path}.tmp.XXXXXX") || die "Could not create a temporary token file."
    if ! (umask 077; printf '%s\n' "$token_value" >"$temporary_file"); then
        rm -f "$temporary_file"
        die "Could not write the temporary token file."
    fi
    chmod 600 "$temporary_file" || { rm -f "$temporary_file"; die "Could not secure the token file."; }
    mv "$temporary_file" "$token_path" || { rm -f "$temporary_file"; die "Could not install the token file."; }
}

oauth_scopes() {
    if [[ "$AUTH_WRITE" -eq 1 ]]; then
        printf '%s' 'user:read video:read video:create'
    else
        printf '%s' 'user:read video:read'
    fi
}

do_auth() {
    local source="$1" token_file="$2" client_name="$3" scopes redirect_uri
    local registration_payload client_id client_secret state authorization_url authorization_input
    local authorization_code returned_state token_payload access_token callback_error callback_description
    [[ -n "$token_file" ]] || die "auth requires --token-file FILE or LOOPS_TOKEN_FILE."
    [[ ! -e "$token_file" || "$FORCE" -eq 1 ]] || \
        die "Token file already exists: ${token_file}. Use --force to replace it."

    scopes=$(oauth_scopes)
    if [[ "$AUTH_MANUAL" -eq 1 ]]; then
        redirect_uri='urn:ietf:wg:oauth:2.0:oob'
    else
        command -v python3 >/dev/null 2>&1 || \
            die "python3 is required for the automatic OAuth callback. Install it or use --manual-code."
        # Bind the loopback listener first so the redirect URI references a
        # port that is already reserved and cannot be taken by another process.
        trap 'cleanup_oauth_listener' EXIT
        trap 'exit 130' INT
        trap 'exit 143' TERM
        start_oauth_listener
        redirect_uri="http://127.0.0.1:${OAUTH_LOOPBACK_PORT}/callback"
    fi

    echo "=== Loops OAuth setup ==="
    echo "Instance: ${source}"
    echo "Scopes:   ${scopes}"
    echo ""
    echo "  Registering OAuth client ..."
    registration_payload=$(jq -nc --arg name "$client_name" --arg redirect "$redirect_uri" \
        --arg scopes "$scopes" --arg website 'https://github.com/hr4fn46ud/loops-migrator' \
        '{client_name:$name,redirect_uris:[$redirect],scopes:$scopes,website:$website}')
    oauth_post "${source}/api/v1/apps" "$registration_payload"
    require_api_success "OAuth client registration"
    client_id=$(jq -er '.client_id | select(type == "string" and length > 0)' <<<"$API_RESPONSE" 2>/dev/null) || \
        die "OAuth registration response has no client_id."
    client_secret=$(jq -er '.client_secret | select(type == "string" and length > 0)' <<<"$API_RESPONSE" 2>/dev/null) || \
        die "OAuth registration response has no client_secret."

    state=$(generate_oauth_state)
    [[ -n "$state" ]] || die "Could not generate OAuth state."
    authorization_url="${source}/oauth/authorize?response_type=code&client_id=$(urlencode "$client_id")&redirect_uri=$(urlencode "$redirect_uri")&scope=$(urlencode "$scopes")&state=$(urlencode "$state")"
    echo "  Opening the authorization page in your browser."
    if ! open_authorization_url "$authorization_url"; then
        echo "  Open this URL manually:"
        echo "  ${authorization_url}"
    fi
    echo ""
    if [[ "$AUTH_MANUAL" -eq 1 ]]; then
        echo "Sign in, approve access, then paste the displayed authorization code or redirected URL."
        IFS= read -r -p "Authorization code: " authorization_input
        [[ -n "$authorization_input" ]] || die "No authorization code supplied."
        authorization_code="$authorization_input"
        if [[ "$authorization_input" == *'code='* ]]; then
            authorization_code=$(printf '%s' "$authorization_input" | sed -E 's/^.*[?&]code=([^&]*).*$/\1/')
            returned_state=$(printf '%s' "$authorization_input" | sed -nE 's/^.*[?&]state=([^&]*).*$/\1/p')
            [[ -n "$returned_state" ]] || die "Redirect URL has no OAuth state."
            [[ "$returned_state" == "$state" ]] || die "OAuth state mismatch; refusing the authorization response."
        fi
    else
        echo "Waiting for the browser authorization callback ..."
        if ! wait_for_oauth_callback; then
            cleanup_oauth_listener
            trap - EXIT INT TERM
            die "No OAuth callback received within five minutes. Re-run or use --manual-code."
        fi
        authorization_code=$(jq -r '.code // empty' "$OAUTH_CALLBACK_FILE")
        returned_state=$(jq -r '.state // empty' "$OAUTH_CALLBACK_FILE")
        callback_error=$(jq -r '.error // empty' "$OAUTH_CALLBACK_FILE")
        callback_description=$(jq -r '.error_description // empty' "$OAUTH_CALLBACK_FILE")
        cleanup_oauth_listener
        trap - EXIT INT TERM
        [[ -z "$callback_error" ]] || die "OAuth authorization failed: ${callback_description:-$callback_error}"
        [[ -n "$authorization_code" ]] || die "OAuth callback has no authorization code."
        [[ "$returned_state" == "$state" ]] || die "OAuth state mismatch; refusing the authorization response."
    fi

    echo "  Exchanging authorization code ..."
    # Secret and code go through stdin so they never show up in the process list.
    token_payload=$(printf '%s\n%s' "$client_secret" "$authorization_code" | \
        jq -Rsc --arg client_id "$client_id" --arg redirect "$redirect_uri" --arg scope "$scopes" '
        split("\n") | {grant_type:"authorization_code",client_id:$client_id,client_secret:.[0],
          redirect_uri:$redirect,code:(.[1:] | join("\n")),scope:$scope}') || \
        die "Could not build the OAuth token request."
    oauth_post "${source}/oauth/token" "$token_payload"
    client_secret=''
    token_payload=''
    require_api_success "OAuth token exchange"
    access_token=$(jq -er '.access_token | select(type == "string" and length > 0)' <<<"$API_RESPONSE" 2>/dev/null) || \
        die "OAuth token response has no access_token."

    API_TOKEN="$access_token"
    API_RESPONSE=''
    echo "  Verifying account access ..."
    check_auth "$source"
    write_token_file "$token_file" "$access_token"
    access_token=''
    echo "  Token saved securely to ${token_file}."
}

json_error_message() {
    jq -r '.message // .error.message // .error // .' <<<"$API_RESPONSE" 2>/dev/null || printf '%s' "$API_RESPONSE"
}

api_request() {
    local method="$1" request_url="$2" response_file headers_file http_code curl_rc
    local attempt=0 retry_delay retry_after

    while true; do
        response_file=$(mktemp)
        headers_file=$(mktemp)
        local curl_options=(-sS --connect-timeout "$CONNECT_TIMEOUT" --max-time "$REQUEST_TIMEOUT"
            -D "$headers_file" -o "$response_file" -w '%{http_code}' -X "$method"
            -H 'Accept: application/json')
        [[ "$DEBUG" -eq 1 ]] && echo "  -> ${method} ${request_url}" >&2
        rdelay
        curl_rc=0
        http_code=$(curl_api "${curl_options[@]}" "$request_url") || curl_rc=$?
        API_RESPONSE=$(<"$response_file")
        API_HTTP_CODE="${http_code:-000}"
        retry_after=$(tr -d '\r' <"$headers_file" | sed -n 's/^[Rr]etry-[Aa]fter:[[:space:]]*//p' | tail -n 1)
        rm -f "$response_file" "$headers_file"
        [[ "$DEBUG" -eq 1 ]] && echo "  <- HTTP ${API_HTTP_CODE}" >&2

        if [[ "$curl_rc" -eq 0 && "$API_HTTP_CODE" != 429 && ! "$API_HTTP_CODE" =~ ^5[0-9][0-9]$ ]]; then
            return 0
        fi
        if [[ "$attempt" -ge "$MAX_RETRIES" ]]; then
            [[ "$curl_rc" -eq 0 ]] && return 0
            die "Request failed after $((MAX_RETRIES + 1)) attempts: ${method} ${request_url} (curl ${curl_rc})"
        fi

        retry_delay=$((RETRY_BASE_DELAY * (2 ** attempt)))
        if [[ "$API_HTTP_CODE" == 429 && "$retry_after" =~ ^[0-9]+$ ]]; then
            retry_delay="$retry_after"
        fi
        attempt=$((attempt + 1))
        echo "  Retrying in ${retry_delay}s (attempt $((attempt + 1))/$((MAX_RETRIES + 1))) ..." >&2
        sleep "$retry_delay"
    done
}

require_api_success() {
    local context="$1"
    if [[ ! "$API_HTTP_CODE" =~ ^2[0-9][0-9]$ ]]; then
        die "${context} failed (HTTP ${API_HTTP_CODE}): $(json_error_message)"
    fi
}

urlencode() {
    jq -rn --arg value "$1" '$value | @uri'
}

absolute_media_url() {
    local source="$1" media_url="$2" scheme
    case "$media_url" in
        https://*) printf '%s' "$media_url" ;;
        http://*)
            [[ "$ALLOW_HTTP" -eq 1 ]] || return 1
            printf '%s' "$media_url"
            ;;
        //*)
            scheme="${source%%:*}"
            printf '%s:%s' "$scheme" "$media_url"
            ;;
        /*) printf '%s%s' "$source" "$media_url" ;;
        *) return 1 ;;
    esac
}

safe_id() {
    local cleaned
    cleaned=$(printf '%s' "$1" | tr -cd 'A-Za-z0-9._-')
    [[ -n "$cleaned" ]] || return 1
    printf '%s' "$cleaned"
}

# Loops serves this image while a post has no thumbnail of its own.
is_placeholder_thumbnail() {
    [[ "${1%%\?*}" == */video-placeholder.jpg ]]
}

media_extension() {
    local media_url="$1" fallback="$2" clean_path extension
    clean_path="${media_url%%\?*}"
    clean_path="${clean_path%%\#*}"
    extension="${clean_path##*.}"
    extension=$(printf '%s' "$extension" | tr '[:upper:]' '[:lower:]')
    case "$extension" in
        mp4|m4v|mov|webm|jpg|jpeg|png|webp|gif) printf '%s' "$extension" ;;
        *) printf '%s' "$fallback" ;;
    esac
}

sha256_file() {
    if command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "$1" | awk '{print $1}'
    else
        sha256sum "$1" | awk '{print $1}'
    fi
}

file_size() {
    wc -c <"$1" | tr -d '[:space:]'
}

download_media() {
    local media_url="$1" destination="$2" label="$3"
    local partial_file="${destination}.part" headers_file http_code curl_rc content_type allowed_protocols='=https'
    local attempt=0 retry_delay retry_after

    if [[ -s "$destination" ]]; then
        [[ "$DEBUG" -eq 1 ]] && echo "  Reusing ${label}: ${destination}" >&2
        DOWNLOAD_CONTENT_TYPE=""
        return 0
    fi

    [[ "$ALLOW_HTTP" -eq 1 ]] && allowed_protocols='=http,https'
    mkdir -p "$(dirname "$destination")"
    while true; do
        headers_file=$(mktemp)
        [[ "$DEBUG" -eq 1 ]] && echo "  -> GET media ${media_url}" >&2
        rdelay
        curl_rc=0
        # No total time limit, but give up on transfers that stall completely.
        http_code=$(curl -sS -L --proto "$allowed_protocols" --connect-timeout "$CONNECT_TIMEOUT" --max-time 0 \
            --speed-limit 1 --speed-time "$REQUEST_TIMEOUT" \
            -D "$headers_file" -o "$partial_file" -w '%{http_code} %{content_type}' "$media_url") || curl_rc=$?
        content_type="${http_code#* }"
        http_code="${http_code%% *}"
        retry_after=$(tr -d '\r' <"$headers_file" | sed -n 's/^[Rr]etry-[Aa]fter:[[:space:]]*//p' | tail -n 1)
        rm -f "$headers_file"

        if [[ "$curl_rc" -eq 0 && "$http_code" =~ ^2[0-9][0-9]$ && -s "$partial_file" ]]; then
            case "$content_type" in
                text/*|application/json*|application/xml*|application/xhtml*)
                    rm -f "$partial_file"
                    warn "Could not download ${label}: the server sent ${content_type} instead of media."
                    return 1
                    ;;
            esac
            mv "$partial_file" "$destination"
            DOWNLOAD_CONTENT_TYPE="$content_type"
            return 0
        fi
        if [[ "$attempt" -ge "$MAX_RETRIES" || ( "$curl_rc" -eq 0 && "$http_code" != 429 && ! "$http_code" =~ ^5[0-9][0-9]$ ) ]]; then
            rm -f "$partial_file"
            warn "Could not download ${label} (HTTP ${http_code:-000}, curl ${curl_rc})."
            return 1
        fi

        retry_delay=$((RETRY_BASE_DELAY * (2 ** attempt)))
        if [[ "$http_code" == 429 && "$retry_after" =~ ^[0-9]+$ ]]; then
            retry_delay="$retry_after"
        fi
        attempt=$((attempt + 1))
        echo "  Retrying ${label} in ${retry_delay}s (attempt $((attempt + 1))/$((MAX_RETRIES + 1))) ..." >&2
        sleep "$retry_delay"
    done
}

file_metadata() {
    local relative_path="$1" source_url="$2" absolute_path="$3" content_type="$4"
    jq -nc --arg path "$relative_path" --arg url "$source_url" \
        --arg sha256 "$(sha256_file "$absolute_path")" \
        --argjson bytes "$(file_size "$absolute_path")" --arg content_type "$content_type" '
        {path:$path,source_url:$url,bytes:$bytes,sha256:$sha256}
        + if $content_type == "" then {} else {content_type:$content_type} end'
}

fetch_studio_posts() {
    local source="$1" records_file="$2" raw_pages_dir="$3"
    local cursor="" seen_cursors="" page=0 count next total_so_far=0 encoded request_url reported
    mkdir -p "$raw_pages_dir" || die "Could not create ${raw_pages_dir}."
    : >"$records_file" || write_failed "$records_file"

    while true; do
        page=$((page + 1))
        request_url="${source}/api/v1/studio/posts?limit=20&sort_field=created_at&sort_direction=desc&filter=all"
        if [[ -n "$cursor" ]]; then
            encoded=$(urlencode "$cursor")
            request_url="${request_url}&cursor=${encoded}"
        fi
        api_request GET "$request_url"
        require_api_success "Fetching Studio posts page ${page}"
        jq -e '(.data | type == "array") and
            ((.meta.next_cursor? == null) or (.meta.next_cursor? | type == "string"))' \
            <<<"$API_RESPONSE" >/dev/null || die "Studio page ${page} has an unexpected schema."
        printf '%s\n' "$API_RESPONSE" | jq . >"${raw_pages_dir}/page-$(printf '%04d' "$page").json" || \
            write_failed "$raw_pages_dir"
        jq -c '.data[]' <<<"$API_RESPONSE" >>"$records_file" || write_failed "$records_file"
        count=$(jq '.data | length' <<<"$API_RESPONSE")
        total_so_far=$((total_so_far + count))
        next=$(jq -r '.meta.next_cursor? // empty' <<<"$API_RESPONSE")

        [[ "$count" -eq 0 ]] && break
        if [[ -z "$next" ]]; then
            # Loops always sends next_cursor; an explicit null marks the last page.
            jq -e '.meta | type == "object" and has("next_cursor")' <<<"$API_RESPONSE" >/dev/null && break
            [[ "$count" -lt 20 ]] && break
            die "Studio returned a full page without a next cursor; refusing a possibly truncated backup."
        fi
        grep -qxF -- "$next" <<<"$seen_cursors" && die "Studio returned a repeated page cursor."
        seen_cursors="${seen_cursors}${next}"$'\n'
        cursor="$next"
    done

    reported=$(jq -r '.meta.total_videos? // empty' <<<"$API_RESPONSE")
    if [[ "$reported" =~ ^[0-9]+$ && "$total_so_far" -lt "$reported" ]]; then
        warn "Loops reports ${reported} posts but listed ${total_so_far}. Its counter is cached for up to 7 days,"
        warn "so recent deletions explain a difference; otherwise compare the backup with your Studio."
    fi
}

check_auth() {
    local source="$1"
    api_request GET "${source}/api/v1/account/info/self"
    require_api_success "Authentication check"
    jq -e '.data | type == "object"' <<<"$API_RESPONSE" >/dev/null || die "Account response has an unexpected schema."
    printf 'Authenticated as @%s (account %s) on %s.\n' \
        "$(jq -r '.data.username // "unknown"' <<<"$API_RESPONSE")" \
        "$(jq -r '.data.id // "unknown"' <<<"$API_RESPONSE")" "$source"
}

do_export() {
    local source="$1" output_dir="$2" work_dir
    work_dir="${output_dir}.partial"
    local timestamp previous_dir profile_file config_file studio_records posts_jsonl
    local origin_file origin total index=0 downloaded=0 missing=0 unpublished=0 studio_item post_detail post_status post_id safe_post_id
    local video_url thumbnail_url absolute_url extension relative_path absolute_path content_type
    local video_meta thumbnail_meta files_meta record

    [[ -n "$API_TOKEN" ]] || die "Provide --token, --token-file, LOOPS_TOKEN or LOOPS_TOKEN_FILE."
    if [[ -e "$output_dir" && "$FORCE" -ne 1 ]]; then
        die "Output already exists: ${output_dir}. Choose another directory or use --force."
    fi
    if [[ "$RESTART" -eq 1 && -d "$work_dir" ]]; then
        rm -rf -- "$work_dir"
    fi
    mkdir -p "$work_dir/raw/studio-pages" "$work_dir/raw/posts" "$work_dir/videos" "$work_dir/thumbnails" || \
        die "Could not create ${work_dir}."
    profile_file="$work_dir/profile.json"
    config_file="$work_dir/instance.json"
    studio_records="$work_dir/raw/studio-posts.jsonl"
    posts_jsonl="$work_dir/posts.jsonl"

    echo "=== Loops backup ==="
    echo "Source:  ${source}"
    echo "Staging: ${work_dir}"
    echo ""

    api_request GET "${source}/api/v1/account/info/self"
    require_api_success "Fetching account profile"
    jq -e '.data | type == "object"' <<<"$API_RESPONSE" >/dev/null || die "Account response has an unexpected schema."
    # Never mix a retained partial run with data of another account or instance.
    origin_file="$work_dir/.origin"
    origin=$(printf '%s\t%s' "$source" "$(jq -r '.data.id // empty' <<<"$API_RESPONSE")")
    if [[ -f "$origin_file" && "$(<"$origin_file")" != "$origin" ]]; then
        die "${work_dir} belongs to another account or instance. Use --restart or another --output-dir."
    fi
    printf '%s\n' "$origin" >"$origin_file" || write_failed "$origin_file"
    printf '%s\n' "$API_RESPONSE" | jq . >"$profile_file" || write_failed "$profile_file"
    echo "  Account: @$(jq -r '.data.username // "unknown"' "$profile_file")"

    api_request GET "${source}/api/v1/config"
    require_api_success "Fetching instance configuration"
    printf '%s\n' "$API_RESPONSE" | jq . >"$config_file" || write_failed "$config_file"

    echo "  Fetching Studio posts ..."
    fetch_studio_posts "$source" "$studio_records" "$work_dir/raw/studio-pages"
    total=$(wc -l <"$studio_records" | tr -d '[:space:]')
    : >"$posts_jsonl" || write_failed "$posts_jsonl"
    echo "  Found ${total} uploaded posts."

    while IFS= read -r studio_item || [[ -n "$studio_item" ]]; do
        [[ -n "$studio_item" ]] || continue
        index=$((index + 1))
        post_id=$(jq -r '.id // empty' <<<"$studio_item")
        [[ -n "$post_id" ]] || die "Studio item ${index} has no ID."
        safe_post_id=$(safe_id "$post_id") || die "Unsafe post ID returned by server: ${post_id}"
        post_status=$(jq -r '.status // "unknown"' <<<"$studio_item")
        post_detail='null'

        printf '  [%s/%s] %s (%s)' "$index" "$total" "$post_id" "$post_status"
        if [[ "$post_status" == "published" ]]; then
            api_request GET "${source}/api/v1/video/$(urlencode "$post_id")"
            if [[ "$API_HTTP_CODE" == 404 ]]; then
                printf '\n'
                warn "Post ${post_id} has no public detail page; alt text, language and labels are not exported."
            else
                require_api_success "Fetching details for post ${post_id}"
                jq -e '.data | type == "object"' <<<"$API_RESPONSE" >/dev/null || die "Post ${post_id} detail has an unexpected schema."
                printf '%s\n' "$API_RESPONSE" | jq . >"$work_dir/raw/posts/${safe_post_id}.json" || \
                    write_failed "$work_dir/raw/posts/${safe_post_id}.json"
                post_detail=$(jq -c '.data' <<<"$API_RESPONSE")
            fi
        fi

        video_meta='null'
        thumbnail_meta='null'
        if [[ "$METADATA_ONLY" -ne 1 ]]; then
            video_url=$(jq -r --argjson detail "$post_detail" '$detail.media.src_url // .media.src_url // empty' <<<"$studio_item")
            thumbnail_url=$(jq -r --argjson detail "$post_detail" '$detail.media.thumbnail // .media.thumbnail // empty' <<<"$studio_item")

            if [[ -n "$video_url" ]] && absolute_url=$(absolute_media_url "$source" "$video_url"); then
                extension=$(media_extension "$absolute_url" mp4)
                relative_path="videos/${safe_post_id}.${extension}"
                absolute_path="$work_dir/$relative_path"
                if download_media "$absolute_url" "$absolute_path" "video ${post_id}"; then
                    content_type="$DOWNLOAD_CONTENT_TYPE"
                    video_meta=$(file_metadata "$relative_path" "$absolute_url" "$absolute_path" "$content_type") || \
                        die "Could not record ${relative_path}."
                    downloaded=$((downloaded + 1))
                    printf ' -> %s' "$relative_path"
                else
                    missing=$((missing + 1))
                fi
            elif [[ "$post_status" != "published" ]]; then
                # Processing, scheduled and collab posts have no video URL yet.
                unpublished=$((unpublished + 1))
                printf ' -> not published yet, metadata only'
            else
                missing=$((missing + 1))
                printf ' -> no downloadable video'
            fi

            if [[ -n "$thumbnail_url" ]] && ! is_placeholder_thumbnail "$thumbnail_url" && \
                absolute_url=$(absolute_media_url "$source" "$thumbnail_url"); then
                extension=$(media_extension "$absolute_url" jpg)
                relative_path="thumbnails/${safe_post_id}.${extension}"
                absolute_path="$work_dir/$relative_path"
                if download_media "$absolute_url" "$absolute_path" "thumbnail ${post_id}"; then
                    content_type="$DOWNLOAD_CONTENT_TYPE"
                    thumbnail_meta=$(file_metadata "$relative_path" "$absolute_url" "$absolute_path" "$content_type") || \
                        die "Could not record ${relative_path}."
                else
                    warn "Thumbnail unavailable for post ${post_id}."
                fi
            fi
        fi
        printf '\n'

        files_meta=$(jq -nc --argjson video "$video_meta" --argjson thumbnail "$thumbnail_meta" \
            '{video:$video,thumbnail:$thumbnail}')
        record=$(jq -nc --argjson studio "$studio_item" --argjson post "$post_detail" \
            --argjson files "$files_meta" '{id:($studio.id|tostring),studio:$studio,post:$post,files:$files}') || \
            die "Could not assemble the record for post ${post_id}."
        printf '%s\n' "$record" >>"$posts_jsonl" || write_failed "$posts_jsonl"
    done <"$studio_records"

    jq -s '.' "$posts_jsonl" >"$work_dir/posts.json" || write_failed "$work_dir/posts.json"
    jq -e --argjson total "$total" 'length == $total' "$work_dir/posts.json" >/dev/null || \
        die "posts.json does not contain all ${total} posts. Partial data remains in ${work_dir}."
    rm -f "$posts_jsonl"
    timestamp=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
    jq -n --arg format loops-migrator --arg version "$SCRIPT_VERSION" --arg exported_at "$timestamp" \
        --arg source "$source" --slurpfile account "$profile_file" --slurpfile instance "$config_file" \
        --argjson posts "$total" --argjson downloaded "$downloaded" --argjson missing "$missing" \
        --argjson unpublished "$unpublished" --argjson metadata_only "$METADATA_ONLY" '
        {format:$format,format_version:1,tool_version:$version,exported_at:$exported_at,
         source_instance:$source,account:$account[0].data,instance:$instance[0].app,
         files:{posts:"posts.json",profile:"profile.json",instance:"instance.json"},
         counts:{posts:$posts,videos_downloaded:$downloaded,videos_without_local_copy:$missing,unpublished_without_video:$unpublished},
         metadata_only:($metadata_only == 1)}' >"$work_dir/manifest.json" || write_failed "$work_dir/manifest.json"

    if [[ "$METADATA_ONLY" -ne 1 && "$missing" -gt 0 ]]; then
        die "Backup is incomplete: ${missing} of ${total} videos have no local copy. Partial data remains in ${work_dir}."
    fi

    rm -f "$origin_file"
    if [[ -e "$output_dir" ]]; then
        previous_dir="${output_dir}.previous-$(date -u '+%Y%m%dT%H%M%SZ')"
        mv "$output_dir" "$previous_dir" || die "Could not retain existing backup as ${previous_dir}."
        echo "  Previous backup retained at ${previous_dir}"
    fi
    mv "$work_dir" "$output_dir" || die "Could not finalize backup directory."
    echo ""
    echo "Backup complete: ${output_dir}"
    echo "  Posts: ${total}; videos: ${downloaded}; missing: ${missing}"
    if [[ "$unpublished" -gt 0 ]]; then
        warn "${unpublished} unpublished post(s) saved without video. Export again once they are published."
    fi
}

do_verify() {
    local output_dir="$1" manifest posts
    manifest="$output_dir/manifest.json"
    posts="$output_dir/posts.json"
    local row relative_path expected_sha expected_bytes actual_sha actual_bytes checked=0 failed=0
    [[ -f "$manifest" && -f "$posts" ]] || die "Not a Loops backup directory: ${output_dir}"
    jq -e '.format == "loops-migrator" and .format_version == 1' "$manifest" >/dev/null || die "Unsupported manifest."
    jq -e 'type == "array"' "$posts" >/dev/null || die "Invalid posts.json."

    while IFS= read -r row; do
        relative_path=$(jq -r '.path' <<<"$row")
        expected_sha=$(jq -r '.sha256' <<<"$row")
        expected_bytes=$(jq -r '.bytes' <<<"$row")
        checked=$((checked + 1))
        case "$relative_path" in
            /*|..|../*|*/..|*/../*)
                warn "Missing or unsafe file: ${relative_path}"
                failed=$((failed + 1))
                continue
                ;;
        esac
        if [[ ! -f "$output_dir/$relative_path" ]]; then
            warn "Missing or unsafe file: ${relative_path}"
            failed=$((failed + 1))
            continue
        fi
        actual_sha=$(sha256_file "$output_dir/$relative_path")
        actual_bytes=$(file_size "$output_dir/$relative_path")
        if [[ "$actual_sha" != "$expected_sha" || "$actual_bytes" != "$expected_bytes" ]]; then
            warn "Integrity mismatch: ${relative_path}"
            failed=$((failed + 1))
        fi
    done < <(jq -c '.[] | .files | [.video,.thumbnail][] | select(. != null)' "$posts")

    if ! jq -e --slurpfile posts "$posts" '.counts as $counts | $counts == null or
        ($counts.posts == ($posts[0] | length) and
         $counts.videos_downloaded == ([$posts[0][].files.video | select(. != null)] | length))' \
        "$manifest" >/dev/null; then
        warn "posts.json does not match the counts in manifest.json."
        failed=$((failed + 1))
    fi

    echo "Verified ${checked} media files; ${failed} failures."
    [[ "$failed" -eq 0 ]]
}

# ---------------------------------------------------------------------------
# Import
# ---------------------------------------------------------------------------

import_key() {
    printf '%s\t%s' "$1" "$2"
}

is_post_imported() {
    local state_file="$1" target="$2" post_id="$3"
    [[ -f "$state_file" ]] && grep -qixF -- "$(import_key "$target" "$post_id")" "$state_file"
}

resolve_backup_file() {
    local backup_dir="$1" file_record="$2" label="$3"
    local relative_path expected_sha expected_bytes actual_sha actual_bytes backup_real file_dir_real
    jq -e 'type == "object" and (.path | type == "string") and
        (.sha256 | type == "string") and (.bytes | type == "number")' \
        <<<"$file_record" >/dev/null || { warn "Invalid ${label} record."; return 1; }
    relative_path=$(jq -r '.path' <<<"$file_record")
    case "$relative_path" in
        /*|..|../*|*/..|*/../*) warn "Unsafe ${label} path: ${relative_path}"; return 1 ;;
    esac
    [[ "$relative_path" != *$'\n'* && "$relative_path" != *$'\t'* ]] || {
        warn "Unsafe ${label} path."
        return 1
    }
    [[ -f "$backup_dir/$relative_path" ]] || { warn "Missing ${label}: ${relative_path}"; return 1; }
    [[ ! -L "$backup_dir/$relative_path" ]] || { warn "Refusing symlinked ${label}: ${relative_path}"; return 1; }
    backup_real=$(cd "$backup_dir" && pwd -P) || return 1
    file_dir_real=$(cd "$(dirname "$backup_dir/$relative_path")" && pwd -P) || return 1
    case "${file_dir_real}/" in
        "${backup_real}/"*) ;;
        *) warn "${label} resolves outside the backup: ${relative_path}"; return 1 ;;
    esac
    expected_sha=$(jq -r '.sha256' <<<"$file_record")
    expected_bytes=$(jq -r '.bytes' <<<"$file_record")
    actual_sha=$(sha256_file "$backup_dir/$relative_path")
    actual_bytes=$(file_size "$backup_dir/$relative_path")
    [[ "$actual_sha" == "$expected_sha" && "$actual_bytes" == "$expected_bytes" ]] || {
        warn "Integrity mismatch for ${label}: ${relative_path}"
        return 1
    }
    VERIFIED_PATH="$backup_dir/$relative_path"
}

lowercase() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }

image_dimensions() {
    local image="$1"
    if command -v sips >/dev/null 2>&1; then
        sips -g pixelWidth -g pixelHeight "$image" 2>/dev/null | \
            awk '/pixelWidth/ {w=$2} /pixelHeight/ {h=$2} END {if (w && h) print w "x" h}'
    elif command -v ffprobe >/dev/null 2>&1; then
        ffprobe -v error -select_streams v:0 -show_entries stream=width,height -of csv=s=x:p=0 \
            "$image" 2>/dev/null </dev/null | head -n 1
    elif command -v identify >/dev/null 2>&1; then
        identify -format '%wx%h\n' "$image" 2>/dev/null | head -n 1
    fi
}

# Loops accepts custom thumbnails of exactly 1080 x 1920 pixels only, but
# hands out 720 x 1280 ones itself. Scale 9:16 images; for everything else an
# empty UPLOAD_THUMBNAIL_PATH lets the target generate its own thumbnail.
prepare_upload_thumbnail() {
    local thumbnail_path="$1" dimensions width height scaled
    UPLOAD_THUMBNAIL_PATH=""
    [[ -n "$thumbnail_path" ]] || return 0
    dimensions=$(image_dimensions "$thumbnail_path")
    [[ "$dimensions" =~ ^([1-9][0-9]*)x([1-9][0-9]*) ]] || return 1
    width="${BASH_REMATCH[1]}"
    height="${BASH_REMATCH[2]}"
    if [[ "$width" -eq 1080 && "$height" -eq 1920 && "$thumbnail_path" != *.gif ]]; then
        UPLOAD_THUMBNAIL_PATH="$thumbnail_path"
        return 0
    fi
    # Tolerate rounding of a few pixels, but never distort other formats.
    (( width * 16 - height * 9 <= 64 && height * 9 - width * 16 <= 64 )) || return 1
    scaled="${IMPORT_TEMP_DIR}/thumbnail.jpg"
    rm -f "$scaled"
    if command -v sips >/dev/null 2>&1; then
        sips -s format jpeg -z 1920 1080 "$thumbnail_path" --out "$scaled" >/dev/null 2>&1
    elif command -v ffmpeg >/dev/null 2>&1; then
        ffmpeg -v error -y -i "$thumbnail_path" -frames:v 1 -vf scale=1080:1920 -q:v 2 "$scaled" >/dev/null 2>&1 </dev/null
    elif command -v convert >/dev/null 2>&1; then
        convert "$thumbnail_path" -resize '1080x1920!' "$scaled" >/dev/null 2>&1
    fi
    [[ -s "$scaled" && "$(file_size "$scaled")" -le 5242880 ]] || return 1
    UPLOAD_THUMBNAIL_PATH="$scaled"
}

# Returns 1 for invalid posts and 3 for posts exported without a video.
prepare_import_item() {
    local backup_dir="$1" item="$2" video_record thumbnail_record extension allowed_formats max_mb max_bytes
    IMPORT_ID=$(jq -r '.id // empty' <<<"$item")
    [[ -n "$IMPORT_ID" ]] || { warn "Backup post has no ID."; return 1; }

    video_record=$(jq -c '.files.video // null' <<<"$item")
    [[ "$video_record" != null ]] || return 3
    resolve_backup_file "$backup_dir" "$video_record" "video for post ${IMPORT_ID}" || return 1
    IMPORT_VIDEO_PATH="$VERIFIED_PATH"

    extension="${IMPORT_VIDEO_PATH##*.}"
    extension=$(printf '%s' "$extension" | tr '[:upper:]' '[:lower:]')
    allowed_formats=$(jq -c '.media.allowed_video_formats // ["mp4"]' <<<"$IMPORT_TARGET_CONFIG")
    jq -e --arg extension "$extension" 'index($extension) != null' <<<"$allowed_formats" >/dev/null || {
        warn "Post ${IMPORT_ID} uses .${extension}; target accepts $(jq -r 'join(", ")' <<<"$allowed_formats")."
        return 1
    }
    max_mb=$(jq -r '.media.max_video_size // 40 | tonumber' <<<"$IMPORT_TARGET_CONFIG" 2>/dev/null) || return 1
    [[ "$max_mb" =~ ^[0-9]+([.][0-9]+)?$ ]] || { warn "Target returned an invalid video-size limit."; return 1; }
    max_bytes=$(awk -v mb="$max_mb" 'BEGIN { printf "%.0f", mb * 1024 * 1024 }')
    [[ "$(file_size "$IMPORT_VIDEO_PATH")" -le "$max_bytes" ]] || {
        warn "Post ${IMPORT_ID} exceeds the target limit of ${max_mb} MB."
        return 1
    }

    IMPORT_THUMBNAIL_PATH=""
    thumbnail_record=$(jq -c '.files.thumbnail // null' <<<"$item")
    if [[ "$SKIP_THUMBNAILS" -ne 1 && "$thumbnail_record" != null ]] && \
        ! is_placeholder_thumbnail "$(jq -r '.source_url // ""' <<<"$thumbnail_record")"; then
        resolve_backup_file "$backup_dir" "$thumbnail_record" "thumbnail for post ${IMPORT_ID}" || return 1
        IMPORT_THUMBNAIL_PATH="$VERIFIED_PATH"
        if [[ "$(file_size "$IMPORT_THUMBNAIL_PATH")" -gt 5242880 ]]; then
            warn "Thumbnail for post ${IMPORT_ID} exceeds the target limit of 5 MB and is left out."
            IMPORT_THUMBNAIL_PATH=""
        fi
    fi

    IMPORT_DESCRIPTION=$(jq -r '.post.caption // .studio.caption // ""' <<<"$item")
    IMPORT_ALT_TEXT=$(jq -r '.post.media.alt_text // ""' <<<"$item")
    IMPORT_LANG=$(jq -r '.post.lang // ""' <<<"$item")
    # jq counts characters in every locale; ${#...} counts bytes under LC_ALL=C.
    [[ "$(jq -n --arg text "$IMPORT_DESCRIPTION" '$text | length')" -le 200 ]] || { warn "Post ${IMPORT_ID} caption exceeds 200 characters."; return 1; }
    [[ "$(jq -n --arg text "$IMPORT_ALT_TEXT" '$text | length')" -le 2000 ]] || { warn "Post ${IMPORT_ID} alt text exceeds 2000 characters."; return 1; }

    IMPORT_CAN_DOWNLOAD=$(jq -r 'if (.post.permissions.can_download // .studio.permissions.can_download // false) == true then "true" else "false" end' <<<"$item")
    IMPORT_CAN_COMMENT=$(jq -r 'if (.post.permissions.can_comment // .studio.permissions.can_comment // false) == true then "true" else "false" end' <<<"$item")
    IMPORT_CAN_DUET=$(jq -r 'if (.post.permissions.can_duet // .studio.permissions.can_duet // false) == true then "true" else "false" end' <<<"$item")
    IMPORT_CAN_STITCH=$(jq -r 'if (.post.permissions.can_stitch // .studio.permissions.can_stitch // false) == true then "true" else "false" end' <<<"$item")
    IMPORT_CAN_EMBED=$(jq -r 'if (.post.permissions.can_embed // .studio.permissions.can_embed // false) == true then "true" else "false" end' <<<"$item")
    IMPORT_IS_SENSITIVE=$(jq -r 'if (.post.is_sensitive // .studio.is_sensitive // false) == true then "true" else "false" end' <<<"$item")
    IMPORT_CONTAINS_AI=$(jq -r 'if (.post.meta.contains_ai // false) == true then "true" else "false" end' <<<"$item")
    IMPORT_CONTAINS_AD=$(jq -r 'if (.post.meta.contains_ad // false) == true then "true" else "false" end' <<<"$item")
}

api_upload_video() {
    local target="$1" video_path="$2" thumbnail_path="$3" description="$4" alt_text="$5" lang="$6"
    local can_download="$7" can_comment="$8" can_duet="$9" can_stitch="${10}" can_embed="${11}"
    local is_sensitive="${12}" contains_ai="${13}" contains_ad="${14}"
    local response_file headers_file http_code curl_rc retry_after retry_delay
    local attempt=0
    UPLOAD_UNCERTAIN=0

    while true; do
        response_file=$(mktemp)
        headers_file=$(mktemp)
        # Quoted file names keep curl from splitting paths at ";" or ",".
        local curl_options=(-sS --connect-timeout "$CONNECT_TIMEOUT" --max-time 0
            -D "$headers_file" -o "$response_file" -w '%{http_code}'
            -H 'Accept: application/json' -H 'Expect:'
            -F "video=@\"$(curl_quote "$video_path")\""
            --form-string "description=${description}"
            --form-string "comment_state=$([[ "$can_comment" == true ]] && printf 4 || printf 0)"
            --form-string "can_download=${can_download}"
            --form-string "can_comment=${can_comment}"
            --form-string "can_duet=${can_duet}"
            --form-string "can_stitch=${can_stitch}"
            --form-string "can_embed=${can_embed}"
            --form-string "is_sensitive=${is_sensitive}"
            --form-string "contains_ai=${contains_ai}"
            --form-string "contains_ad=${contains_ad}")
        [[ -n "$thumbnail_path" ]] && curl_options+=(-F "thumbnail=@\"$(curl_quote "$thumbnail_path")\"")
        [[ -n "$alt_text" ]] && curl_options+=(--form-string "alt_text=${alt_text}")
        [[ -n "$lang" ]] && curl_options+=(--form-string "lang=${lang}")

        [[ "$DEBUG" -eq 1 ]] && echo "  -> POST ${target}/api/v1/studio/upload" >&2
        rdelay
        curl_rc=0
        http_code=$(curl_api "${curl_options[@]}" "${target}/api/v1/studio/upload") || curl_rc=$?
        API_RESPONSE=$(<"$response_file")
        API_HTTP_CODE="${http_code:-000}"
        retry_after=$(tr -d '\r' <"$headers_file" | sed -n 's/^[Rr]etry-[Aa]fter:[[:space:]]*//p' | tail -n 1)
        rm -f "$response_file" "$headers_file"
        [[ "$DEBUG" -eq 1 ]] && echo "  <- HTTP ${API_HTTP_CODE}" >&2

        if [[ "$curl_rc" -eq 0 && "$API_HTTP_CODE" =~ ^2[0-9][0-9]$ ]]; then
            return 0
        fi
        if [[ "$curl_rc" -ne 0 && ! "$curl_rc" =~ ^(5|6|7|35)$ ]]; then
            UPLOAD_UNCERTAIN=1
            return 2
        fi
        if [[ "$curl_rc" -eq 0 && "$API_HTTP_CODE" != 429 ]]; then
            [[ "$API_HTTP_CODE" =~ ^5[0-9][0-9]$ ]] && UPLOAD_UNCERTAIN=1
            return 1
        fi
        if [[ "$attempt" -ge "$MAX_RETRIES" ]]; then
            return 1
        fi

        retry_delay=$((RETRY_BASE_DELAY * (2 ** attempt)))
        if [[ "$API_HTTP_CODE" == 429 && "$retry_after" =~ ^[0-9]+$ ]]; then
            retry_delay="$retry_after"
        fi
        attempt=$((attempt + 1))
        echo "  Retrying upload in ${retry_delay}s (attempt $((attempt + 1))/$((MAX_RETRIES + 1))) ..." >&2
        sleep "$retry_delay"
    done
}

write_pending_import() {
    local pending_file="$1" target="$2" post_id="$3" temporary_file
    temporary_file=$(mktemp "${pending_file}.XXXXXX") || return 1
    if ! printf '%s\n' "$(import_key "$target" "$post_id")" >"$temporary_file" || \
        ! mv "$temporary_file" "$pending_file"; then
        rm -f "$temporary_file"
        return 1
    fi
}

do_import() {
    local target="$1" backup_dir="$2" manifest posts state_file pending_file log_file
    manifest="$backup_dir/manifest.json"
    posts="$backup_dir/posts.json"
    state_file="$backup_dir/.imported_posts"
    pending_file="$backup_dir/.import_pending"
    log_file="$backup_dir/import-log.jsonl"
    local backup_source target_config account_name
    local item total index=0 candidate_count=0 skipped_count=0 imported_count=0 failed_count=0 upload_rc
    local invalid_count=0 unavailable_count=0 item_rc item_id answer
    local receipt imported_at

    [[ -n "$API_TOKEN" ]] || die "Provide --token, --token-file, LOOPS_TOKEN or LOOPS_TOKEN_FILE."
    [[ -f "$manifest" && -f "$posts" ]] || die "Not a Loops backup directory: ${backup_dir}"
    jq -e '.format == "loops-migrator" and .format_version == 1' "$manifest" >/dev/null || die "Unsupported manifest."
    jq -e 'type == "array"' "$posts" >/dev/null || die "Invalid posts.json."
    if [[ -s "$pending_file" ]]; then
        die "An earlier upload has an uncertain outcome: $(<"$pending_file"). Inspect the target, then clear the marker manually."
    fi

    backup_source=$(jq -r '.source_instance // empty' "$manifest")
    if [[ "$ALLOW_SAME_INSTANCE" -ne 1 && "$(lowercase "${backup_source%/}")" == "$(lowercase "$target")" ]]; then
        die "Target equals the backup source. Use --allow-same-instance only if duplicate posts are intentional."
    fi

    api_request GET "${target}/api/v1/account/info/self"
    require_api_success "Authenticating against target"
    account_name=$(jq -r '.data.username // "unknown"' <<<"$API_RESPONSE")
    api_request GET "${target}/api/v1/config"
    require_api_success "Fetching target configuration"
    jq -e '.media | type == "object"' <<<"$API_RESPONSE" >/dev/null || die "Target configuration has no media limits."
    target_config="$API_RESPONSE"
    IMPORT_TARGET_CONFIG="$target_config"

    total=$(jq 'length' "$posts")
    echo "=== Loops import ==="
    echo "Backup: ${backup_dir}"
    echo "Target: ${target} (@${account_name})"
    echo "Posts:  ${total}"
    echo ""
    echo "  Validating media and metadata ..."
    while IFS= read -r item; do
        item_id=$(jq -r '.id // empty' <<<"$item")
        if [[ -n "$item_id" ]] && is_post_imported "$state_file" "$target" "$item_id"; then
            skipped_count=$((skipped_count + 1))
            continue
        fi
        item_rc=0
        prepare_import_item "$backup_dir" "$item" || item_rc=$?
        case "$item_rc" in
            0)
                candidate_count=$((candidate_count + 1))
                if [[ "$(file_size "$IMPORT_VIDEO_PATH")" -lt 256000 ]]; then
                    warn "Post ${IMPORT_ID} is smaller than 250 KB; Loops 1.0.0-beta.15 and older refuse such videos."
                fi
                ;;
            3)
                unavailable_count=$((unavailable_count + 1))
                warn "Post ${item_id} was exported without a video and is left out."
                ;;
            *) invalid_count=$((invalid_count + 1)) ;;
        esac
    done < <(jq -c 'reverse[]' "$posts")
    if [[ "$invalid_count" -gt 0 && "$SKIP_INVALID" -ne 1 ]]; then
        die "Import validation failed for ${invalid_count} post(s). Nothing was uploaded. Use --skip-invalid to import the others."
    fi
    [[ "$((candidate_count + skipped_count))" -gt 0 || "$total" -eq 0 ]] || die "The backup contains no importable videos."

    echo "  ${candidate_count} post(s) will be re-published; ${skipped_count} already recorded for this target."
    [[ "$((unavailable_count + invalid_count))" -eq 0 ]] || \
        echo "  ${unavailable_count} post(s) without video and ${invalid_count} invalid post(s) are left out."
    echo "  Original IDs, URLs, timestamps and engagement cannot be restored."
    echo "  Successful uploads may federate as new posts."
    if [[ "$DRY_RUN" -eq 1 ]]; then
        echo "Dry run complete: ${candidate_count} post(s) passed local and target-limit validation."
        return 0
    fi
    if [[ "$ASSUME_YES" -ne 1 ]]; then
        [[ -t 0 ]] || die "Import needs confirmation. Re-run with --yes in non-interactive mode."
        read -r -p "Continue with re-publication? [y/N] " answer
        [[ "$answer" =~ ^[Yy]$ ]] || { echo "Import cancelled."; return 0; }
    fi

    IMPORT_TEMP_DIR=$(mktemp -d) || die "Could not create a temporary directory."
    trap 'rm -rf -- "$IMPORT_TEMP_DIR"' EXIT
    # Without a writable state the next run would upload every post again.
    touch "$state_file" "$log_file" || \
        die "Cannot record the import state in ${backup_dir}. Nothing was uploaded; make the backup directory writable."
    while IFS= read -r item; do
        index=$((index + 1))
        item_id=$(jq -r '.id // empty' <<<"$item")
        if [[ -n "$item_id" ]] && is_post_imported "$state_file" "$target" "$item_id"; then
            echo "  [${index}/${total}] Skipped ${item_id} (already imported)"
            continue
        fi
        item_rc=0
        prepare_import_item "$backup_dir" "$item" || item_rc=$?
        if [[ "$item_rc" -eq 3 || ( "$item_rc" -ne 0 && "$SKIP_INVALID" -eq 1 ) ]]; then
            echo "  [${index}/${total}] Left out ${item_id:-post without ID}"
            continue
        fi
        [[ "$item_rc" -eq 0 ]] || die "Post validation changed during import."
        prepare_upload_thumbnail "$IMPORT_THUMBNAIL_PATH" || \
            warn "Thumbnail of ${IMPORT_ID} cannot be brought to 1080 x 1920; the target generates its own."
        printf '  [%s/%s] Uploading %s ... ' "$index" "$total" "$IMPORT_ID"
        if ! write_pending_import "$pending_file" "$target" "$IMPORT_ID"; then
            echo "not started"
            die "Cannot write ${pending_file}. Post ${IMPORT_ID} was not uploaded."
        fi
        upload_rc=0
        api_upload_video "$target" "$IMPORT_VIDEO_PATH" "$UPLOAD_THUMBNAIL_PATH" \
            "$IMPORT_DESCRIPTION" "$IMPORT_ALT_TEXT" "$IMPORT_LANG" "$IMPORT_CAN_DOWNLOAD" \
            "$IMPORT_CAN_COMMENT" "$IMPORT_CAN_DUET" "$IMPORT_CAN_STITCH" "$IMPORT_CAN_EMBED" \
            "$IMPORT_IS_SENSITIVE" "$IMPORT_CONTAINS_AI" "$IMPORT_CONTAINS_AD" || upload_rc=$?
        if [[ "$upload_rc" -eq 0 ]]; then
            if ! printf '%s\n' "$(import_key "$target" "$IMPORT_ID")" >>"$state_file"; then
                echo "uploaded, but not recorded"
                die "Cannot write ${state_file}. Post ${IMPORT_ID} exists on the target; the pending marker was retained. Record it as described in the README before the next run."
            fi
            : >"$pending_file" || die "Cannot clear ${pending_file}. Post ${IMPORT_ID} was uploaded and recorded; clear the marker manually."
            imported_at=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
            if jq -e . <<<"$API_RESPONSE" >/dev/null 2>&1; then
                receipt=$(jq -nc --arg target "$target" --arg source_id "$IMPORT_ID" \
                    --arg imported_at "$imported_at" --argjson response "$API_RESPONSE" \
                    '{target:$target,source_id:$source_id,imported_at:$imported_at,response:$response}')
            else
                receipt=$(jq -nc --arg target "$target" --arg source_id "$IMPORT_ID" \
                    --arg imported_at "$imported_at" --arg response "$API_RESPONSE" \
                    '{target:$target,source_id:$source_id,imported_at:$imported_at,response:$response}')
            fi
            printf '%s\n' "$receipt" >>"$log_file" || warn "Could not add post ${IMPORT_ID} to ${log_file}."
            imported_count=$((imported_count + 1))
            echo "uploaded; processing on target"
        else
            failed_count=$((failed_count + 1))
            if [[ "$UPLOAD_UNCERTAIN" -eq 1 ]]; then
                echo "outcome uncertain"
                die "Upload outcome for ${IMPORT_ID} is uncertain. The pending marker was retained to prevent an automatic duplicate."
            fi
            : >"$pending_file"
            echo "failed (HTTP ${API_HTTP_CODE}): $(json_error_message)"
            if [[ "$API_HTTP_CODE" == 401 || "$API_HTTP_CODE" == 403 ]]; then
                die "The target refused the upload: missing video:create scope, uploads disabled for the account, or its daily upload limit is reached. Run the same command again later to resume."
            fi
        fi
    done < <(jq -c 'reverse[]' "$posts")

    echo ""
    echo "Import complete: ${imported_count} uploaded, ${skipped_count} skipped, ${failed_count} failed."
    [[ "$failed_count" -eq 0 ]]
}

main() {
    local command_name="${1:-}" source="$DEFAULT_SOURCE" token="${LOOPS_TOKEN:-}"
    local token_file="${LOOPS_TOKEN_FILE:-}" output_dir="" input_dir="" target=""
    local client_name="Loops Migrator"
    case "$command_name" in
        auth|export|check|verify|import) shift ;;
        --version) echo "loops-migrator ${SCRIPT_VERSION}"; return 0 ;;
        -h|--help|'') usage; return 0 ;;
        *) usage >&2; return 1 ;;
    esac

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --source) require_option_value "$@"; source="$2"; shift 2 ;;
            --target) require_option_value "$@"; target="$2"; shift 2 ;;
            --token) require_option_value "$@"; token="$2"; shift 2 ;;
            --token-file) require_option_value "$@"; token_file="$2"; shift 2 ;;
            --client-name) require_option_value "$@"; client_name="$2"; shift 2 ;;
            --write) AUTH_WRITE=1; shift ;;
            --no-browser) NO_BROWSER=1; shift ;;
            --manual-code) AUTH_MANUAL=1; shift ;;
            --output-dir) require_option_value "$@"; output_dir="$2"; shift 2 ;;
            --input-dir) require_option_value "$@"; input_dir="$2"; shift 2 ;;
            --metadata-only) METADATA_ONLY=1; shift ;;
            --allow-http) ALLOW_HTTP=1; shift ;;
            --force) FORCE=1; shift ;;
            --restart) RESTART=1; shift ;;
            --dry-run) DRY_RUN=1; shift ;;
            --yes) ASSUME_YES=1; shift ;;
            --skip-thumbnails) SKIP_THUMBNAILS=1; shift ;;
            --skip-invalid) SKIP_INVALID=1; shift ;;
            --allow-same-instance) ALLOW_SAME_INSTANCE=1; shift ;;
            --debug) DEBUG=1; shift ;;
            -h|--help) usage; return 0 ;;
            *) die "Unknown option: $1" ;;
        esac
    done

    check_deps
    validate_runtime_options
    if [[ "$command_name" == auth ]]; then
        [[ -z "$token" ]] || die "auth creates a new token; do not supply --token or LOOPS_TOKEN."
        if [[ -z "$token_file" ]]; then
            [[ -n "${HOME:-}" ]] || die "HOME is not set; provide --token-file FILE."
            token_file="${HOME}/.config/loops-migrator-token"
        fi
        source=$(normalise_source "$source") || exit 1
        do_auth "$source" "$token_file" "$client_name"
        return 0
    fi
    [[ "$AUTH_WRITE" -eq 0 ]] || die "--write is only valid with auth."
    [[ "$NO_BROWSER" -eq 0 ]] || die "--no-browser is only valid with auth."
    [[ "$AUTH_MANUAL" -eq 0 ]] || die "--manual-code is only valid with auth."
    [[ "$client_name" == "Loops Migrator" ]] || die "--client-name is only valid with auth."
    if [[ -n "$token" && -n "$token_file" ]]; then
        die "Use either --token/LOOPS_TOKEN or --token-file/LOOPS_TOKEN_FILE, not both."
    fi
    API_TOKEN="$token"
    [[ -z "$token_file" ]] || read_token_file "$token_file"
    [[ "$API_TOKEN" != *[[:space:]]* ]] || die "The token must not contain whitespace."

    case "$command_name" in
        check)
            source=$(normalise_source "$source") || exit 1
            [[ -n "$API_TOKEN" ]] || die "Provide a bearer token."
            check_auth "$source"
            ;;
        export)
            source=$(normalise_source "$source") || exit 1
            [[ -n "$output_dir" ]] || output_dir="loops_backup_$(date -u '+%Y%m%dT%H%M%SZ')"
            output_dir=$(normalise_output_dir "$output_dir") || exit 1
            do_export "$source" "$output_dir"
            ;;
        verify)
            [[ -n "$output_dir" ]] || die "verify requires --output-dir DIR."
            output_dir=$(normalise_output_dir "$output_dir") || exit 1
            do_verify "$output_dir"
            ;;
        import)
            [[ -n "$target" ]] || die "import requires --target URL."
            [[ -n "$input_dir" ]] || die "import requires --input-dir DIR."
            target=$(normalise_source "$target") || exit 1
            input_dir=$(normalise_output_dir "$input_dir") || exit 1
            do_import "$target" "$input_dir"
            ;;
    esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
