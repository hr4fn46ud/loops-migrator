#!/usr/bin/env bash
# Runs the real script against a local mock of the Loops API.

set -u

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
WORK=$(mktemp -d)
trap 'kill "$SERVER_PID" 2>/dev/null; rm -rf "$WORK"' EXIT

failed=0
check() {
    local name="$1"
    shift
    if "$@" >/dev/null; then echo "ok - $name"; else echo "not ok - $name"; failed=$((failed + 1)); fi
}
migrator() { "$BASH" "$ROOT_DIR/loops-migrator.sh" "$@" --allow-http; }

python3 "$ROOT_DIR/tests/mock_server.py" "$WORK/port" "$WORK/uploads.jsonl" &
SERVER_PID=$!
for _ in 1 2 3 4 5 6 7 8 9 10; do [[ -s "$WORK/port" ]] && break; sleep 1; done
PORT=$(<"$WORK/port")
SOURCE="http://127.0.0.1:${PORT}"
TARGET="http://localhost:${PORT}"
BACKUP="$WORK/back;up, 1"
printf '%s\n' 'tok"en\1' >"$WORK/token"
chmod 600 "$WORK/token"
export LOOPS_TOKEN_FILE="$WORK/token" REQUEST_DELAY=0 RETRY_BASE_DELAY=0
unset LOOPS_TOKEN

migrator export --source "$SOURCE" --output-dir "$BACKUP" >"$WORK/export.log" 2>&1
check 'export finishes despite a scheduled post' test "$?" -eq 0
check 'export counts videos and unpublished posts' jq -e \
    '.counts == {posts:21,videos_downloaded:20,videos_without_local_copy:0,unpublished_without_video:1}' \
    "$BACKUP/manifest.json"
check 'post without public detail page is kept' jq -e \
    '[.[] | select(.id == "2")][0] | .post == null and .files.video != null' "$BACKUP/posts.json"
check 'placeholder thumbnail is not exported' jq -e \
    '[.[] | select(.id == "4")][0].files.thumbnail == null' "$BACKUP/posts.json"
check 'backup passes verification' migrator verify --output-dir "$BACKUP"

migrator import --target "$TARGET" --input-dir "$BACKUP" --dry-run >"$WORK/dry.log" 2>&1
check 'dry run succeeds' test "$?" -eq 0
check 'dry run uploads nothing' test ! -e "$WORK/uploads.jsonl"

migrator import --target "$TARGET" --input-dir "$BACKUP" --yes >"$WORK/import.log" 2>&1
check 'import succeeds' test "$?" -eq 0
check 'all videos arrive, oldest first' jq -se \
    'map(.caption) == [range(1; 21) | "Post \(.)"]' "$WORK/uploads.jsonl"
check 'language and comment state are transferred' jq -se \
    '.[0].lang == "de" and .[0].comments == "4"' "$WORK/uploads.jsonl"
check 'non-portrait thumbnail is left to the target' jq -se '.[2].thumbnail == null' "$WORK/uploads.jsonl"
if command -v sips >/dev/null 2>&1 || command -v ffmpeg >/dev/null 2>&1 || command -v convert >/dev/null 2>&1; then
    check 'portrait thumbnail is scaled to 1080 x 1920' jq -se \
        '.[0].thumbnail == [1080,1920]' "$WORK/uploads.jsonl"
fi

migrator import --target "$TARGET" --input-dir "$BACKUP" --yes >"$WORK/again.log" 2>&1
check 'second import succeeds' test "$?" -eq 0
check 'second import uploads nothing' test "$(wc -l <"$WORK/uploads.jsonl" | tr -d '[:space:]')" -eq 20
check 'token never reaches backup or logs' test -z "$(grep -rlF 'tok"en' "$BACKUP" "$WORK"/*.log)"

download_error=$(
    # shellcheck source=../loops-migrator.sh
    source "$ROOT_DIR/loops-migrator.sh"
    ALLOW_HTTP=1
    download_media "$SOURCE/media/login-page.mp4" "$WORK/login.mp4" 'login page' 2>&1
)
check 'HTML page is not saved as a video' test -n "$download_error" -a ! -e "$WORK/login.mp4"

[[ "$failed" -eq 0 ]] || { cat "$WORK"/*.log; exit 1; }
