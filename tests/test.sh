#!/usr/bin/env bash

set -u

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
SCRIPT="$ROOT_DIR/loops-migrator.sh"
TEST_TMP=$(mktemp -d)
trap 'rm -rf "$TEST_TMP"' EXIT

# shellcheck source=../loops-migrator.sh
source "$SCRIPT"

passed=0
failed=0

pass() { echo "ok - $1"; passed=$((passed + 1)); }
fail() { echo "not ok - $1"; failed=$((failed + 1)); }
run_test() { local name="$1"; shift; if ("$@"); then pass "$name"; else fail "$name"; fi; }

test_source_validation() {
    [[ "$(normalise_source 'https://loops.example/')" == 'https://loops.example' ]] &&
        ! (normalise_source 'http://loops.example' >/dev/null 2>&1)
}

test_relative_media_url() {
    [[ "$(absolute_media_url 'https://loops.example' '/storage/video.mp4')" == \
        'https://loops.example/storage/video.mp4' ]]
}

test_unsafe_media_scheme_rejected() {
    ! absolute_media_url 'https://loops.example' 'file:///etc/passwd' >/dev/null
}

test_extension_whitelist() {
    [[ "$(media_extension 'https://cdn.example/v/file.MP4?x=1' webm)" == mp4 ]] &&
        [[ "$(media_extension 'https://cdn.example/v/file.php?x=.mp4' jpg)" == jpg ]]
}

test_repeated_cursor_rejected() {
    local call_file="$TEST_TMP/calls" records="$TEST_TMP/records" raw="$TEST_TMP/raw" output
    printf '0\n' >"$call_file"
    api_request() {
        local calls
        calls=$(<"$call_file")
        printf '%s\n' "$((calls + 1))" >"$call_file"
        API_HTTP_CODE=200
        API_RESPONSE='{"data":[{"id":"1"}],"meta":{"next_cursor":"same","total_videos":99}}'
    }
    if output=$(fetch_studio_posts 'https://loops.example' "$records" "$raw" 2>&1); then
        return 1
    fi
    [[ "$output" == *'repeated page cursor'* ]]
}

test_full_page_without_cursor_rejected() {
    local records="$TEST_TMP/full-records" raw="$TEST_TMP/full-raw" page_json output
    page_json=$(jq -nc '{data:[range(0;20) | {id:(tostring)}],meta:{total_videos:21}}')
    api_request() { API_HTTP_CODE=200; API_RESPONSE="$page_json"; }
    if output=$(fetch_studio_posts 'https://loops.example' "$records" "$raw" 2>&1); then
        return 1
    fi
    [[ "$output" == *'possibly truncated backup'* ]]
}

test_verify_detects_tampering() {
    local backup="$TEST_TMP/backup" checksum output
    mkdir -p "$backup/videos"
    printf 'original' >"$backup/videos/1.mp4"
    checksum=$(sha256_file "$backup/videos/1.mp4")
    printf '%s\n' '{"format":"loops-migrator","format_version":1}' >"$backup/manifest.json"
    jq -n --arg sha "$checksum" '[{files:{video:{path:"videos/1.mp4",bytes:8,sha256:$sha},thumbnail:null}}]' >"$backup/posts.json"
    do_verify "$backup" >/dev/null
    printf 'changed' >"$backup/videos/1.mp4"
    if output=$(do_verify "$backup" 2>&1); then
        return 1
    fi
    [[ "$output" == *'Integrity mismatch'* ]]
}

test_missing_option_value_rejected() {
    local output
    output=$("$SCRIPT" export --source --token token 2>&1)
    [[ $? -ne 0 && "$output" == *'--source requires a non-empty value'* ]]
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

test_auth_flow_registers_exchanges_and_saves_token() {
    local token_file="$TEST_TMP/auth-token" call_file="$TEST_TMP/oauth-calls"
    local registration_file="$TEST_TMP/registration.json" exchange_file="$TEST_TMP/exchange.json"
    local checked_file="$TEST_TMP/auth-checked" jq_args_file="$TEST_TMP/auth-jq-args" output mode
    printf '0\n' >"$call_file"
    output=$( (
        REQUEST_DELAY=0
        AUTH_WRITE=1
        AUTH_MANUAL=1
        NO_BROWSER=1
        FORCE=0
        oauth_post() {
            local count
            count=$(<"$call_file")
            count=$((count + 1))
            printf '%s\n' "$count" >"$call_file"
            API_HTTP_CODE=200
            if [[ "$count" -eq 1 ]]; then
                printf '%s\n' "$2" >"$registration_file"
                API_RESPONSE='{"client_id":"client-id","client_secret":"client-secret"}'
            else
                printf '%s\n' "$2" >"$exchange_file"
                API_RESPONSE='{"access_token":"access-token","token_type":"Bearer"}'
            fi
        }
        check_auth() {
            [[ "$1" == 'https://loops.example' && "$API_TOKEN" == 'access-token' ]] || return 1
            touch "$checked_file"
        }
        jq() { printf '%s\n' "$@" >>"$jq_args_file"; command jq "$@"; }
        do_auth 'https://loops.example' "$token_file" 'Loops Migrator Test' <<<'authorization-code'
    ) 2>&1) || return 1
    mode=$(file_permission_mode "$token_file")
    [[ "$(<"$token_file")" == 'access-token' ]] &&
        [[ "$mode" == 600 ]] &&
        [[ -e "$checked_file" ]] &&
        jq -e '.client_name == "Loops Migrator Test" and .redirect_uris == ["urn:ietf:wg:oauth:2.0:oob"] and .scopes == "user:read video:read video:create"' "$registration_file" >/dev/null &&
        jq -e '.grant_type == "authorization_code" and .client_secret == "client-secret" and .code == "authorization-code" and .scope == "user:read video:read video:create"' "$exchange_file" >/dev/null &&
        ! grep -qE 'client-secret|authorization-code' "$jq_args_file" &&
        [[ "$output" == *'/oauth/authorize?'* ]] &&
        [[ "$output" != *'client-secret'* && "$output" != *'access-token'* ]]
}

test_oauth_scopes_match_loops_server() {
    AUTH_WRITE=0
    [[ "$(oauth_scopes)" == 'user:read video:read' ]] || return 1
    AUTH_WRITE=1
    [[ "$(oauth_scopes)" == 'user:read video:read video:create' ]]
}

test_loopback_oauth_callback_captures_code_and_state() {
    local response result
    command -v python3 >/dev/null 2>&1 || return 1
    start_oauth_listener
    [[ "$OAUTH_LOOPBACK_PORT" =~ ^[0-9]+$ ]] || { cleanup_oauth_listener; return 1; }
    response=$(curl -sS "http://127.0.0.1:${OAUTH_LOOPBACK_PORT}/callback?code=callback-code&state=callback-state") || {
        cleanup_oauth_listener
        return 1
    }
    wait_for_oauth_callback || { cleanup_oauth_listener; return 1; }
    jq -e '.code == "callback-code" and .state == "callback-state" and .error == ""' \
        "$OAUTH_CALLBACK_FILE" >/dev/null && [[ "$response" == *'Authorization received'* ]]
    result=$?
    cleanup_oauth_listener
    return "$result"
}

test_auth_refuses_existing_token_without_force() {
    local token_file="$TEST_TMP/existing-token" output
    printf 'old-token\n' >"$token_file"
    if output=$( (
        AUTH_WRITE=0
        FORCE=0
        do_auth 'https://loops.example' "$token_file" 'Loops Migrator'
    ) 2>&1); then
        return 1
    fi
    [[ "$output" == *'Token file already exists'* ]] && [[ "$(<"$token_file")" == 'old-token' ]]
}

test_complete_export_builds_manifest() {
    local backup="$TEST_TMP/complete"
    (
        API_TOKEN='secret-not-for-export'
        REQUEST_DELAY=0
        api_request() {
            API_HTTP_CODE=200
            case "$2" in
                */account/info/self)
                    API_RESPONSE='{"data":{"id":"7","username":"alice"}}'
                    ;;
                */api/v1/config)
                    API_RESPONSE='{"app":{"software":"loops","version":"test"}}'
                    ;;
                */studio/posts*)
                    API_RESPONSE='{"data":[{"id":"42","status":"published","caption":"hello","media":{"src_url":"https://cdn.example/42.mp4","thumbnail":"https://cdn.example/42.jpg"}}],"meta":{"next_cursor":null,"total_videos":1}}'
                    ;;
                */video/42)
                    API_RESPONSE='{"data":{"id":"42","caption":"hello","lang":"en","media":{"src_url":"https://cdn.example/42.mp4","thumbnail":"https://cdn.example/42.jpg"}}}'
                    ;;
                *) return 1 ;;
            esac
        }
        download_media() {
            mkdir -p "$(dirname "$2")"
            printf 'fixture' >"$2"
            DOWNLOAD_CONTENT_TYPE='application/octet-stream'
        }
        do_export 'https://loops.example' "$backup" >/dev/null
    ) || return 1
    jq -e '.format == "loops-migrator" and .counts.posts == 1 and .counts.videos_downloaded == 1' \
        "$backup/manifest.json" >/dev/null &&
        jq -e '.[0].post.lang == "en" and .[0].files.video.sha256' "$backup/posts.json" >/dev/null &&
        [[ -s "$backup/videos/42.mp4" ]] &&
        ! grep -R -q -- 'secret-not-for-export' "$backup"
}

make_import_fixture() {
    local backup="$1" video_one video_two sha_one sha_two bytes_one bytes_two
    mkdir -p "$backup/videos"
    video_one="$backup/videos/1.mp4"
    video_two="$backup/videos/2.mp4"
    dd if=/dev/zero of="$video_one" bs=1000 count=300 2>/dev/null
    dd if=/dev/zero of="$video_two" bs=1000 count=300 2>/dev/null
    sha_one=$(sha256_file "$video_one")
    sha_two=$(sha256_file "$video_two")
    bytes_one=$(file_size "$video_one")
    bytes_two=$(file_size "$video_two")
    printf '%s\n' '{"format":"loops-migrator","format_version":1,"source_instance":"https://source.example"}' >"$backup/manifest.json"
    jq -n --arg sha_one "$sha_one" --arg sha_two "$sha_two" \
        --argjson bytes_one "$bytes_one" --argjson bytes_two "$bytes_two" '[
        {id:"2",studio:{caption:"newest"},post:null,
         files:{video:{path:"videos/2.mp4",bytes:$bytes_two,sha256:$sha_two},thumbnail:null}},
        {id:"1",studio:{caption:"oldest",permissions:{can_comment:true}},
         post:{caption:"oldest",lang:"en",is_sensitive:true,
               media:{alt_text:"description"},
               permissions:{can_download:true,can_comment:true,can_duet:false,can_stitch:true,can_embed:false},
               meta:{contains_ai:true,contains_ad:false}},
         files:{video:{path:"videos/1.mp4",bytes:$bytes_one,sha256:$sha_one},thumbnail:null}}
    ]' >"$backup/posts.json"
}

mock_import_api() {
    API_HTTP_CODE=200
    case "$2" in
        */api/v1/config) API_RESPONSE='{"media":{"max_video_size":40,"allowed_video_formats":["mp4"]}}' ;;
        *) API_RESPONSE='{"data":{"id":"9","username":"target-user"}}' ;;
    esac
}

test_import_dry_run_has_no_side_effects() {
    local backup="$TEST_TMP/import-dry" upload_marker="$TEST_TMP/uploaded"
    make_import_fixture "$backup"
    (
        API_TOKEN=token
        REQUEST_DELAY=0
        DRY_RUN=1
        api_request() { mock_import_api "$@"; }
        api_upload_video() { touch "$upload_marker"; }
        do_import 'https://target.example' "$backup" >/dev/null
    ) || return 1
    [[ ! -e "$backup/.imported_posts" && ! -e "$backup/.import_pending" && ! -e "$upload_marker" ]]
}

test_import_preserves_metadata_and_oldest_first() {
    local backup="$TEST_TMP/import-complete" upload_log="$TEST_TMP/upload-log"
    make_import_fixture "$backup"
    (
        API_TOKEN=token
        REQUEST_DELAY=0
        ASSUME_YES=1
        api_request() { mock_import_api "$@"; }
        api_upload_video() {
            printf '%s|%s|%s|%s|%s|%s|%s\n' \
                "$(basename "$2")" "$4" "$5" "$6" "$7" "$8" "${12}" >>"$upload_log"
            API_HTTP_CODE=200
            API_RESPONSE='{"data":[],"error":{"code":"ok"}}'
            UPLOAD_UNCERTAIN=0
        }
        do_import 'https://target.example' "$backup" >/dev/null
    ) || return 1
    [[ "$(sed -n '1p' "$upload_log")" == '1.mp4|oldest|description|en|true|true|true' ]] &&
        [[ "$(sed -n '2p' "$upload_log")" == '2.mp4|newest|||false|false|false' ]] &&
        [[ "$(wc -l <"$backup/.imported_posts" | tr -d '[:space:]')" -eq 2 ]] &&
        [[ "$(wc -l <"$backup/import-log.jsonl" | tr -d '[:space:]')" -eq 2 ]] &&
        [[ ! -s "$backup/.import_pending" ]]
}

test_import_resume_is_target_scoped() {
    local state_file="$TEST_TMP/state"
    import_key 'https://one.example' 42 >"$state_file"
    printf '\n' >>"$state_file"
    is_post_imported "$state_file" 'https://one.example' 42 &&
        ! is_post_imported "$state_file" 'https://two.example' 42
}

test_same_instance_import_is_rejected() {
    local backup="$TEST_TMP/same-instance" output
    make_import_fixture "$backup"
    if output=$(API_TOKEN=token do_import 'https://source.example' "$backup" 2>&1); then
        return 1
    fi
    [[ "$output" == *'Target equals the backup source'* ]]
}

test_uncertain_upload_retains_pending_marker() {
    local backup="$TEST_TMP/uncertain" output
    make_import_fixture "$backup"
    if output=$( (
        API_TOKEN=token
        REQUEST_DELAY=0
        ASSUME_YES=1
        api_request() { mock_import_api "$@"; }
        api_upload_video() {
            API_HTTP_CODE=000
            API_RESPONSE=''
            UPLOAD_UNCERTAIN=1
            return 2
        }
        do_import 'https://target.example' "$backup"
    ) 2>&1); then
        return 1
    fi
    [[ "$output" == *'outcome for 1 is uncertain'* ]] &&
        grep -qxF "$(import_key 'https://target.example' 1)" "$backup/.import_pending"
}

test_symlinked_backup_path_is_rejected() {
    local backup="$TEST_TMP/symlink-backup" outside="$TEST_TMP/outside" record
    mkdir -p "$backup" "$outside"
    printf 'private' >"$outside/file.mp4"
    ln -s "$outside" "$backup/videos"
    record=$(jq -nc --arg sha "$(sha256_file "$outside/file.mp4")" \
        --argjson bytes "$(file_size "$outside/file.mp4")" \
        '{path:"videos/file.mp4",sha256:$sha,bytes:$bytes}')
    ! resolve_backup_file "$backup" "$record" video >/dev/null 2>&1
}

test_upload_retries_rate_limit() {
    local video="$TEST_TMP/upload.mp4" counter_file="$TEST_TMP/upload-count"
    dd if=/dev/zero of="$video" bs=1000 count=300 2>/dev/null
    printf '0\n' >"$counter_file"
    (
        API_TOKEN=token
        REQUEST_DELAY=0
        MAX_RETRIES=2
        RETRY_BASE_DELAY=0
        sleep() { :; }
        curl() {
            local output_file='' header_file='' previous='' argument count
            for argument in "$@"; do
                [[ "$previous" == '-o' ]] && output_file="$argument"
                [[ "$previous" == '-D' ]] && header_file="$argument"
                previous="$argument"
            done
            count=$(<"$counter_file")
            count=$((count + 1))
            printf '%s\n' "$count" >"$counter_file"
            if [[ "$count" -eq 1 ]]; then
                printf 'Retry-After: 0\r\n' >"$header_file"
                printf '{"message":"slow down"}' >"$output_file"
                printf '429'
            else
                : >"$header_file"
                printf '{"ok":true}' >"$output_file"
                printf '200'
            fi
        }
        api_upload_video 'https://target.example' "$video" '' caption '' en \
            false true false false false false false false
    ) >/dev/null 2>&1 || return 1
    [[ "$(<"$counter_file")" -eq 2 ]]
}

test_upload_timeout_is_not_retried() {
    local video="$TEST_TMP/timeout.mp4" counter_file="$TEST_TMP/timeout-count"
    dd if=/dev/zero of="$video" bs=1000 count=300 2>/dev/null
    printf '0\n' >"$counter_file"
    (
        API_TOKEN=token
        REQUEST_DELAY=0
        curl() {
            local count
            count=$(<"$counter_file")
            printf '%s\n' "$((count + 1))" >"$counter_file"
            return 28
        }
        api_upload_video 'https://target.example' "$video" '' caption '' en \
            false true false false false false false false
        return 1
    ) >/dev/null 2>&1
    [[ "$(<"$counter_file")" -eq 1 ]]
}

test_oauth_post_retries_rate_limit() {
    # run_test executes this whole function in a subshell, so curl and the
    # API_* globals can safely be overridden here.
    local counter_file="$TEST_TMP/oauth-429-count"
    printf '0\n' >"$counter_file"
    REQUEST_DELAY=0
    MAX_RETRIES=2
    RETRY_BASE_DELAY=0
    curl() {
        local count headers_file response_file i
        headers_file=""
        response_file=""
        for ((i = 1; i <= $#; i++)); do
            [[ "${!i}" == -D ]] && { headers_file="${*:i+1:1}"; continue; }
            [[ "${!i}" == -o ]] && { response_file="${*:i+1:1}"; continue; }
        done
        count=$(<"$counter_file")
        printf '%s\n' "$((count + 1))" >"$counter_file"
        if [[ "$count" -eq 0 ]]; then
            printf 'HTTP/1.1 429 Too Many Requests\r\nRetry-After: 1\r\n\r\n' >"$headers_file"
            printf '{"message":"Too many attempts."}' >"$response_file"
            printf '429'
        else
            : >"$headers_file"
            printf '{"access_token":"late-token"}' >"$response_file"
            printf '200'
        fi
        return 0
    }
    oauth_post 'https://loops.example/oauth/token' '{"grant_type":"authorization_code"}'
    [[ "$API_HTTP_CODE" == 200 ]] || return 1
    [[ "$API_RESPONSE" == *'late-token'* ]] || return 1
    [[ "$(<"$counter_file")" -eq 2 ]]
}

test_read_token_file_warns_on_open_permissions() {
    local token_file="$TEST_TMP/open-perm-token" log="$TEST_TMP/open-perm-log"
    printf 'secret-token\n' >"$token_file"
    chmod 644 "$token_file"
    API_TOKEN=""
    read_token_file "$token_file" 2>"$log"
    [[ "$(<"$log")" == *'readable by group or others'* && "$API_TOKEN" == 'secret-token' ]] || return 1
    chmod 600 "$token_file"
    read_token_file "$token_file" 2>"$log"
    [[ ! -s "$log" ]]
}

test_invalid_arguments_stop_before_any_work() {
    local work="$TEST_TMP/invalid-arguments" output
    mkdir -p "$work"
    output=$(cd "$work" && "$BASH" "$SCRIPT" export --source http://loops.example --token t --output-dir x 2>&1) && return 1
    [[ "$output" == *'Invalid HTTPS instance URL'* && "$output" != *'Loops backup'* ]] || return 1
    output=$(cd "$work" && "$BASH" "$SCRIPT" export --source https://loops.example --token t --output-dir / 2>&1) && return 1
    [[ "$output" == *'Unsafe output directory'* && "$output" != *'Loops backup'* && -z "$(ls -A "$work")" ]]
}

test_export_fails_when_index_cannot_be_written() {
    local backup="$TEST_TMP/unwritable-index" output
    # A directory in place of posts.json makes the write fail, even for root.
    mkdir -p "$backup.partial/posts.json"
    api_request() {
        API_HTTP_CODE=200
        case "$2" in
            */studio/posts*) API_RESPONSE='{"data":[{"id":"1","status":"published"}],"meta":{"next_cursor":null}}' ;;
            *) API_RESPONSE='{"data":{"id":"7"},"app":{}}' ;;
        esac
    }
    METADATA_ONLY=1
    output=$(API_TOKEN=token do_export 'https://loops.example' "$backup" 2>&1) && return 1
    [[ "$output" == *'Could not write'*'posts.json'* && "$output" != *'Backup complete'* && ! -e "$backup" ]]
}

test_import_without_marker_uploads_nothing() {
    local backup="$TEST_TMP/no-marker" uploads="$TEST_TMP/no-marker-uploads" output
    make_import_fixture "$backup"
    api_request() { mock_import_api "$@"; }
    api_upload_video() { echo upload >>"$uploads"; API_HTTP_CODE=200; API_RESPONSE='{}'; }
    mktemp() {
        case "${1:-}" in *.import_pending.*) return 1 ;; esac
        command mktemp "$@"
    }
    API_TOKEN=token
    ASSUME_YES=1
    output=$(do_import 'https://target.example' "$backup" 2>&1) && return 1
    [[ "$output" == *'was not uploaded'* && ! -e "$uploads" ]]
}

test_import_stops_when_state_cannot_be_recorded() {
    local backup="$TEST_TMP/no-state" uploads="$TEST_TMP/no-state-uploads" output
    make_import_fixture "$backup"
    mkdir "$backup/.imported_posts"
    api_request() { mock_import_api "$@"; }
    api_upload_video() { echo upload >>"$uploads"; API_HTTP_CODE=200; API_RESPONSE='{}'; }
    API_TOKEN=token
    ASSUME_YES=1
    output=$(do_import 'https://target.example' "$backup" 2>&1) && return 1
    [[ "$output" == *'pending marker was retained'* && "$(wc -l <"$uploads" | tr -d '[:space:]')" -eq 1 ]] &&
        grep -qxF "$(import_key 'https://target.example' 1)" "$backup/.import_pending"
}

test_full_last_page_with_stale_counter_is_accepted() {
    local records="$TEST_TMP/stale-records" page_json output
    page_json=$(jq -nc '{data:[range(0;20) | {id:(tostring)}],meta:{next_cursor:null,total_videos:21}}')
    api_request() { API_HTTP_CODE=200; API_RESPONSE="$page_json"; }
    output=$(fetch_studio_posts 'https://loops.example' "$records" "$TEST_TMP/stale-raw" 2>&1) || return 1
    [[ "$output" == *'reports 21 posts but listed 20'* && "$(wc -l <"$records")" -eq 20 ]]
}

test_listener_survives_stray_requests() {
    local result
    start_oauth_listener
    curl -s -o /dev/null "http://127.0.0.1:${OAUTH_LOOPBACK_PORT}/favicon.ico"
    curl -s -o /dev/null "http://127.0.0.1:${OAUTH_LOOPBACK_PORT}/callback"
    curl -s -o /dev/null "http://127.0.0.1:${OAUTH_LOOPBACK_PORT}/callback?code=real&state=s"
    wait_for_oauth_callback && jq -e '.code == "real"' "$OAUTH_CALLBACK_FILE" >/dev/null
    result=$?
    cleanup_oauth_listener
    return "$result"
}

test_listener_starts_without_name_lookup() {
    local result
    mkdir -p "$TEST_TMP/slow-dns"
    printf 'import socket, time\nsocket.getfqdn = lambda name="": time.sleep(60)\n' >"$TEST_TMP/slow-dns/sitecustomize.py"
    export PYTHONPATH="$TEST_TMP/slow-dns"
    SECONDS=0
    (start_oauth_listener && cleanup_oauth_listener) 2>/dev/null
    result=$?
    [[ "$result" -eq 0 && "$SECONDS" -lt 10 ]]
}

test_token_is_not_passed_as_argument() {
    local args_file="$TEST_TMP/curl-args" stdin_file="$TEST_TMP/curl-stdin"
    curl() { printf '%s\n' "$@" >"$args_file"; cat >"$stdin_file"; return 7; }
    API_TOKEN='se"cret'
    curl_api https://loops.example
    [[ $? -eq 7 ]] && ! grep -q 'cret' "$args_file" &&
        [[ "$(<"$stdin_file")" == 'header = "Authorization: Bearer se\"cret"' ]]
}

test_invalid_post_can_be_skipped() {
    local backup="$TEST_TMP/skip-invalid" uploads="$TEST_TMP/skip-uploads" output
    make_import_fixture "$backup"
    printf 'x' >>"$backup/videos/1.mp4"
    api_request() { mock_import_api "$@"; }
    api_upload_video() { basename "$2" >>"$uploads"; API_HTTP_CODE=200; API_RESPONSE='{}'; }
    API_TOKEN=token
    ASSUME_YES=1
    output=$(do_import 'https://target.example' "$backup" 2>&1) && return 1
    [[ "$output" == *'Nothing was uploaded'* && ! -e "$uploads" ]] || return 1
    SKIP_INVALID=1
    (do_import 'https://target.example' "$backup") >/dev/null 2>&1 || return 1
    [[ "$(<"$uploads")" == '2.mp4' ]]
}

test_caption_limit_counts_characters() {
    local backup="$TEST_TMP/caption" item
    make_import_fixture "$backup"
    IMPORT_TARGET_CONFIG='{}'
    item=$(jq -c '.[0] | .studio.caption = ("ü" * 200)' "$backup/posts.json")
    (LC_ALL=C; prepare_import_item "$backup" "$item") || return 1
    item=$(jq -c '.[0] | .studio.caption = ("ü" * 201)' "$backup/posts.json")
    ! prepare_import_item "$backup" "$item" 2>/dev/null
}

test_partial_export_of_other_account_is_rejected() {
    local backup="$TEST_TMP/other-account" output
    mkdir -p "$backup.partial"
    printf 'https://loops.example\t8\n' >"$backup.partial/.origin"
    api_request() { API_HTTP_CODE=200; API_RESPONSE='{"data":{"id":"7","username":"alice"}}'; }
    output=$(API_TOKEN=token do_export 'https://loops.example' "$backup" 2>&1) && return 1
    [[ "$output" == *'belongs to another account'* ]]
}

test_verify_detects_missing_posts() {
    local backup="$TEST_TMP/verify-counts"
    mkdir -p "$backup"
    printf '%s\n' '{"format":"loops-migrator","format_version":1,"counts":{"posts":2,"videos_downloaded":0}}' >"$backup/manifest.json"
    printf '[]\n' >"$backup/posts.json"
    ! do_verify "$backup" >/dev/null 2>&1
}

run_test 'full last page with a stale counter is accepted' test_full_last_page_with_stale_counter_is_accepted
run_test 'OAuth listener survives stray requests' test_listener_survives_stray_requests
run_test 'OAuth listener starts without a host name lookup' test_listener_starts_without_name_lookup
run_test 'token is not passed as a curl argument' test_token_is_not_passed_as_argument
run_test 'invalid posts can be skipped explicitly' test_invalid_post_can_be_skipped
run_test 'caption limit counts characters' test_caption_limit_counts_characters
run_test 'partial export of another account is rejected' test_partial_export_of_other_account_is_rejected
run_test 'verification detects missing posts' test_verify_detects_missing_posts
run_test 'source URL validation requires HTTPS' test_source_validation
run_test 'instance-relative media URL is resolved' test_relative_media_url
run_test 'unsafe media URL scheme is rejected' test_unsafe_media_scheme_rejected
run_test 'media extensions are whitelisted' test_extension_whitelist
run_test 'repeated pagination cursor is rejected' test_repeated_cursor_rejected
run_test 'full page without cursor is rejected' test_full_page_without_cursor_rejected
run_test 'verification detects changed files' test_verify_detects_tampering
run_test 'missing option value is rejected' test_missing_option_value_rejected
run_test 'OAuth flow registers, exchanges and securely saves a token' test_auth_flow_registers_exchanges_and_saves_token
run_test 'OAuth scopes match Loops Server read and create capabilities' test_oauth_scopes_match_loops_server
run_test 'OAuth loopback callback captures code and state' test_loopback_oauth_callback_captures_code_and_state
run_test 'OAuth flow refuses to overwrite a token without force' test_auth_refuses_existing_token_without_force
run_test 'complete export builds a token-free manifest' test_complete_export_builds_manifest
run_test 'import dry run has no side effects' test_import_dry_run_has_no_side_effects
run_test 'import preserves metadata and uploads oldest first' test_import_preserves_metadata_and_oldest_first
run_test 'import resume state is scoped to target' test_import_resume_is_target_scoped
run_test 'same-instance import is rejected by default' test_same_instance_import_is_rejected
run_test 'uncertain upload retains duplicate-prevention marker' test_uncertain_upload_retains_pending_marker
run_test 'symlinked backup paths are rejected' test_symlinked_backup_path_is_rejected
run_test 'upload retries a definite rate limit' test_upload_retries_rate_limit
run_test 'upload timeout is not blindly retried' test_upload_timeout_is_not_retried
run_test 'OAuth request retries a definite rate limit' test_oauth_post_retries_rate_limit
run_test 'token file with open permissions triggers a warning' test_read_token_file_warns_on_open_permissions
run_test 'invalid arguments stop before any work' test_invalid_arguments_stop_before_any_work
run_test 'export fails when its index cannot be written' test_export_fails_when_index_cannot_be_written
run_test 'import without a pending marker uploads nothing' test_import_without_marker_uploads_nothing
run_test 'import stops when its state cannot be recorded' test_import_stops_when_state_cannot_be_recorded

echo "${passed} passed, ${failed} failed"
[[ "$failed" -eq 0 ]]
