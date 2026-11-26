#!/bin/bash
# Drives MyBox on the jailbroken iPhone over SSH (host alias "iphone-root", TrollStore installed).
#
#   phone.sh install <MyBox.ipa>   copy the IPA over and install it with TrollStore's helper
#   phone.sh container             print the app's data container
#   phone.sh enable | disable      create / remove the marker file that turns the test hooks on
#   phone.sh diag <command?query>  run a test hook, e.g. `diag state` (the phone must be unlocked)
#   phone.sh log [n]               last n lines of the hook log (default 40)
#   phone.sh snap <name> [wait]    picture of the app window, copied to ./shots/<name>.png
#   phone.sh launch                open the app
set -u
SSHIN="${MYBOX_SSH:-ssh -o BatchMode=yes -o ConnectTimeout=12 -o ServerAliveInterval=15 ${MYBOX_PHONE:-iphone-root}}"
SSH="$SSHIN -n"   # no stdin: a waiting ssh must not hang on an open pipe
BID=com.cobradarsh.mybox
ROOT="${MYBOX_ROOT-/rootfs}"    # the real file system, as a RootHide shell sees it; "" on other jailbreaks
OUT="${MYBOX_SHOTS:-./shots}"
META=.com.apple.mobile_container_manager.metadata.plist

container() {
    # Remembered in .phone-container after the first lookup (the scan over all containers can be slow).
    local cache="$(dirname "$0")/../.phone-container"
    if [ -s "$cache" ] && $SSH "test -d '$(cat "$cache")'"; then cat "$cache"; return; fi
    local c
    c=$($SSH "for f in $ROOT/var/mobile/Containers/Data/Application/*/$META; do             if grep -q -a 'com.cobradarsh.mybox' \"\$f\"; then dirname \"\$f\"; break; fi; done")
    [ -n "$c" ] && echo "$c" > "$cache"
    echo "$c"
}

case "${1:-}" in
    install)
        [ -f "${2:-}" ] || { echo "usage: phone.sh install <MyBox.ipa>"; exit 2; }
        $SSHIN "cat > $ROOT/var/tmp/MyBox.ipa" < "$2" || exit 1
        # TrollStore's helper is not a jailbreak binary, so it gets the path as the real file system has it.
        $SSH "HELPER=\$(ls -d $ROOT/var/containers/Bundle/Application/*/TrollStore.app/trollstorehelper | head -1); \
              \"\$HELPER\" install /var/tmp/MyBox.ipa 2>&1 | tail -3; echo helper-exit=\$?; \
              rm -f $ROOT/var/tmp/MyBox.ipa; ls -d $ROOT/var/containers/Bundle/Application/*/MyBox.app"
        ;;
    container) container ;;
    enable)
        C="$(container)"; [ -n "$C" ] || { echo "no data container yet: open the app once first"; exit 1; }
        $SSH "mkdir -p '$C/Library/Caches' && touch '$C/Library/Caches/mb-diag' && chown -R mobile:mobile '$C/Library/Caches/mb-diag' && ls '$C/Library/Caches/'"
        ;;
    disable)
        C="$(container)"; [ -n "$C" ] || exit 1
        $SSH "cd '$C/Library/Caches' && rm -f mb-diag mb-diag.log; ls"
        ;;
    launch) $SSH "uiopen 'mybox://'; echo uiopen-exit=\$?" ;;
    diag) $SSH "uiopen 'mybox://_diag/$2'; echo uiopen-exit=\$?" ;;
    # The app already hides debrid keys in its log; the sed is a second guard so none reaches this PC.
    log) C="$(container)"; $SSH "tail -n ${2:-40} '$C/Library/Caches/mb-diag.log' 2>/dev/null" | sed -E 's/[A-Za-z0-9_-]{30,}/<…>/g' ;;
    snap)
        C="$(container)"; mkdir -p "$OUT"
        $SSH "rm -f '$C/Library/Caches/mb-snap-$2.png'; uiopen 'mybox://_diag/snapshot?name=$2'" >/dev/null
        sleep "${3:-3}"
        $SSH "cat '$C/Library/Caches/mb-snap-$2.png'" > "$OUT/$2.png" && $SSH "rm -f '$C/Library/Caches/mb-snap-$2.png'"
        ls -la "$OUT/$2.png"
        ;;
    *) sed -n '2,10p' "$0"; exit 2 ;;
esac
