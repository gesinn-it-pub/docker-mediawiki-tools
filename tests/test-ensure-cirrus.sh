#!/bin/bash
## Test for ensure_cirrus in tools/initialize-wiki.sh with stubbed php/curl/wait-for-it.sh (no MediaWiki, no
## Elasticsearch needed). The stub models the search indices as a file of "name uuid" lines and behaves like
## CirrusSearch: a configuration drift makes UpdateSearchIndexConfig.php stop with "cannot correct" until it runs
## with --startOver, which recreates the indices with new uuids.
##
## Usage: bash tests/test-ensure-cirrus.sh

set -u
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$ROOT/tools/initialize-wiki.sh"
tmp="$(mktemp -d)"
fail=0
trap 'rm -rf "$tmp"' EXIT

check() { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: expected '$2', got '$3'"; fail=1; fi; }

mkdir -p "$tmp/bin" "$tmp/wiki/extensions/Cirrussearch/maintenance" "$tmp/data"
touch "$tmp/wiki/LocalSettings.php"   # the container has been started before: only ensure_cirrus runs

cat > "$tmp/bin/php" <<'EOF'
#!/bin/bash
# $1 = maintenance script, rest = options. State and switches live in $STUB.
script=$(basename "$1"); shift
echo "$script $*" >> "$STUB/calls"
flock -n -s "$WIKI_INIT_LOCK_FILE" true && echo "$script" >> "$STUB/unlocked"
[ -e "$STUB/leave-child" ] && { sleep 20 > /dev/null 2>&1 & echo $! >> "$STUB/children"; }
[ -e "$STUB/hang" ] && { echo $$ > "$STUB/hanging"; exec sleep 20; }
[ -e LocalSettings.TMP.php ] && echo "tmp-present $script" >> "$STUB/calls"
case "$script" in
UpdateSearchIndexConfig.php)
    if [ -e "$STUB/es-down" ]; then echo "Connection refused"; exit 1; fi
    if [ -e "$STUB/drift" ] && [[ " $* " != *" --startOver "* ]]; then
        echo "Validating analyzers...cannot correct"; exit 1
    fi
    if [[ " $* " == *" --startOver "* ]] || [ ! -s "$STUB/indices" ]; then
        rm -f "$STUB/drift"
        n=$(( $(cat "$STUB/uuid-counter" 2>/dev/null || echo 0) + 1 )); echo $n > "$STUB/uuid-counter"
        printf 'wiki_content_first uuid%s\nwiki_general_first uuid%s\nmw_cirrus_metastore_first meta\n' $n $n > "$STUB/indices"
    fi ;;
ForceSearchIndex.php)
    if [ -e "$STUB/fill-fails" ]; then echo "fill aborted"; exit 1; fi ;;
esac
exit 0
EOF
cat > "$tmp/bin/curl" <<'EOF'
#!/bin/bash
case "$*" in
*_cluster/health*) exit 0 ;;
*_cat/indices*) cat "$STUB/indices" 2>/dev/null; exit 0 ;;
esac
exit 1
EOF
printf '#!/bin/sh\nexit 0\n' > "$tmp/bin/wait-for-it.sh"
chmod +x "$tmp/bin/"*

export STUB="$tmp/stub" CIRRUS_MARKER="$tmp/data/.cirrus-indexed" ELASTICSEARCH_HOST=es
export WIKI_INIT_LOCK_FILE="$tmp/wiki-init.lock"
free() { flock -n "$WIKI_INIT_LOCK_FILE" true && echo free || echo held; }
mkdir -p "$STUB"

# start: runs the script like a container start; resets the call log, keeps indices and marker
start() { : > "$STUB/calls"; (cd "$tmp/wiki" && PATH="$tmp/bin:$PATH" bash "$SCRIPT" > "$STUB/out" 2>&1); }
count() { grep -c -- "$1" "$STUB/calls" || true; }

# 1. First start: indices missing, they are created and filled, the marker is written.
start; check "first start exits 0" 0 $?
check "first start fills (2 passes)" 2 "$(count ForceSearchIndex.php)"
check "first start writes the marker" "$(cat "$STUB/indices" | grep -v metastore | tr -s ' ' | tr '\n' ';')" "$(cat "$CIRRUS_MARKER")"

# 2. Second start: nothing to do.
start; check "second start exits 0" 0 $?
check "second start does not fill" 0 "$(count ForceSearchIndex.php)"
check "second start does not rebuild" 0 "$(count --startOver)"

# 3. Configuration drift (image update): rebuilt from scratch, filled, marker follows the new indices.
touch "$STUB/drift"
start; check "drift start exits 0" 0 $?
check "drift: rebuilt exactly once" 1 "$(count --startOver)"
check "drift: filled (2 passes)" 2 "$(count ForceSearchIndex.php)"
check "drift: marker matches the new indices" "$(cat "$STUB/indices" | grep -v metastore | tr -s ' ' | tr '\n' ';')" "$(cat "$CIRRUS_MARKER")"
check "drift: search updates disabled while the index config runs" 2 "$(count 'tmp-present UpdateSearchIndexConfig.php')"
check "drift: search updates enabled while filling" 0 "$(count 'tmp-present ForceSearchIndex.php')"
test -e "$tmp/wiki/LocalSettings.TMP.php"; check "drift: LocalSettings.TMP.php removed" 1 $?

# 4. Idempotent after the rebuild.
start; check "start after the rebuild exits 0" 0 $?
check "start after the rebuild does not fill" 0 "$(count ForceSearchIndex.php)"
check "start after the rebuild does not rebuild" 0 "$(count --startOver)"

# 5. A real failure (Elasticsearch trouble) must not drop the indices: the start fails.
touch "$STUB/es-down"; before=$(cat "$STUB/indices")
start; rc=$?
check "failure other than drift fails the start" 1 "$([ $rc -ne 0 ] && echo 1 || echo 0)"
check "failure: no rebuild" 0 "$(count --startOver)"
check "failure: indices untouched" "$before" "$(cat "$STUB/indices")"
test -e "$tmp/wiki/LocalSettings.TMP.php"; check "failure: LocalSettings.TMP.php removed" 1 $?
rm -f "$STUB/es-down"

# 6. An aborted fill leaves no marker, the next start fills again.
touch "$STUB/drift" "$STUB/fill-fails"
start; rc=$?
check "aborted fill fails the start" 1 "$([ $rc -ne 0 ] && echo 1 || echo 0)"
test -e "$CIRRUS_MARKER"; check "aborted fill leaves no marker" 1 $?
rm -f "$STUB/fill-fails"
start; check "next start exits 0" 0 $?
check "next start fills again" 2 "$(count ForceSearchIndex.php)"
test -e "$CIRRUS_MARKER"; check "next start writes the marker" 0 $?

# 7. The initialization lock is held for the whole run and never stays behind.
touch "$STUB/drift"
start; check "start with drift exits 0" 0 $?
check "lock held during every maintenance script" "" "$(cat "$STUB/unlocked" 2>/dev/null)"
check "lock free after a successful start" free "$(free)"
touch "$STUB/es-down"; start; rm -f "$STUB/es-down"
check "lock free after a failed start" free "$(free)"
touch "$STUB/leave-child"; rm -f "$CIRRUS_MARKER"; start; rm -f "$STUB/leave-child"
check "lock free although a child process is still running" free "$(free)"
kill $(cat "$STUB/children") 2>/dev/null
touch "$STUB/hang"
(cd "$tmp/wiki" && PATH="$tmp/bin:$PATH" exec setsid bash "$SCRIPT" > "$STUB/out" 2>&1) & init=$!
for _ in $(seq 50); do [ -s "$STUB/hanging" ] && break; sleep 0.1; done
check "lock held while the start script runs" held "$(free)"
kill -KILL -- "-$init"; wait "$init" 2>/dev/null
check "lock free after the start was killed with SIGKILL" free "$(free)"
rm -f "$STUB/hang"

exit $fail
