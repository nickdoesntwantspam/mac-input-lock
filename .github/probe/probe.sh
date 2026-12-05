#!/bin/bash
# THROWAWAY runner probe for the S2 keep-awake cap (1df7c57). No secrets, no releases.
set -u

DB="/Library/Application Support/com.apple.TCC/TCC.db"
sw_vers; uname -m; csrutil status || true
FLAG_COC=$((0x40000 + 0x80000 + 0x100000)); KEY_D=2

cat > /tmp/postkey.swift <<'SWIFT'
import CoreGraphics
import Foundation
let a = CommandLine.arguments
let kc = UInt16(a[1])!; let flags = UInt64(a.count > 2 ? a[2] : "0")!
let src = CGEventSource(stateID: .hidSystemState)
for down in [true, false] {
  let e = CGEvent(keyboardEventSource: src, virtualKey: kc, keyDown: down)!
  if flags != 0 { e.flags = CGEventFlags(rawValue: flags) }
  e.post(tap: .cghidEventTap)
  usleep(30000)
}
SWIFT
cat > /tmp/taps.swift <<'SWIFT'
import CoreGraphics
import Foundation
// Prints the number of enabled filtering (non listen-only) taps owned by pid argv[1].
let pid = pid_t(CommandLine.arguments[1])!
var count: UInt32 = 0
CGGetEventTapList(0, nil, &count)
var list = [CGEventTapInformation](repeating: CGEventTapInformation(), count: Int(count))
CGGetEventTapList(count, &list, &count)
let mine = list.prefix(Int(count)).filter { $0.tappingProcess == pid && $0.enabled && $0.options == .defaultTap }
print(mine.count)
SWIFT
cat > /tmp/distnote.swift <<'SWIFT'
import Foundation
DistributedNotificationCenter.default().postNotificationName(.init(CommandLine.arguments[1]), object: nil, userInfo: nil, deliverImmediately: true)
usleep(300000)
SWIFT
cat > /tmp/tsprobe.swift <<'SWIFT'
import AppKit
// Global keyDown monitor; logs event.timestamp against the clocks PR #4's filter compares.
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
print("TSPROBE trusted=\(AXIsProcessTrusted())"); fflush(stdout)
let m = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { e in
  let up = ProcessInfo.processInfo.systemUptime
  let raw = clock_gettime_nsec_np(CLOCK_UPTIME_RAW); let cont = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)
  print("TSPROBE key=\(e.keyCode) flags=\(e.modifierFlags.rawValue) repeat=\(e.isARepeat) ts=\(e.timestamp) systemUptime=\(up) age=\(up - e.timestamp) cgts=\(e.cgEvent?.timestamp ?? 0) uptimeRaw=\(raw) monoRaw=\(cont)")
  fflush(stdout)
}
_ = m
DispatchQueue.main.asyncAfter(deadline: .now() + 12) { exit(0) }
app.run()
SWIFT
cat > /tmp/sess.swift <<'SWIFT'
import CoreGraphics
let d = CGSessionCopyCurrentDictionary() as? [String: Any] ?? [:]
print("locked=\(d["CGSSessionScreenIsLocked"] as? Bool ?? false),onConsole=\(d[kCGSessionOnConsoleKey as String] as? Bool ?? false)")
SWIFT
for t in postkey taps distnote tsprobe sess; do swiftc -O /tmp/$t.swift -o /tmp/$t || exit 1; done

grant() { # $1 = binary path, $2 = bundle id (optional)
  for svc in kTCCServiceAccessibility kTCCServiceListenEvent; do
    sudo sqlite3 "$DB" "INSERT OR REPLACE INTO access (service,client,client_type,auth_value,auth_reason,auth_version,indirect_object_identifier,flags,last_modified) VALUES ('$svc','$1',1,2,4,1,'UNUSED',0,strftime('%s','now'));"
    [[ -n "${2:-}" ]] && sudo sqlite3 "$DB" "INSERT OR REPLACE INTO access (service,client,client_type,auth_value,auth_reason,auth_version,indirect_object_identifier,flags,last_modified) VALUES ('$svc','$2',0,2,4,1,'UNUSED',0,strftime('%s','now'));"
  done; true
}
revoke() {
  sudo sqlite3 "$DB" "DELETE FROM access WHERE client IN ('$1','${2:-none}');"; true
}
front() { lsappinfo info -only name "$(lsappinfo front)" 2>/dev/null | tr -d '\n'; }
pidof_mil() { pgrep -x MacInputLock | head -1; }
locked() { local p; p=$(pidof_mil); [[ -z "$p" ]] && { echo NOPROC; return; }; /tmp/taps "$p"; }
chord() { osascript -e 'tell application "Finder" to activate' >/dev/null 2>&1; sleep 1; echo "  front=$(front)"; /tmp/postkey $KEY_D $FLAG_COC; sleep 2; }
result() { echo "RESULT $*" | tee -a /tmp/results.txt; }


count_assert() { pmset -g assertions | grep -c 'Mac Input Lock: keyboard locked for cleaning'; }
milog() { log show --last 5m --info --debug --style compact --predicate 'subsystem == "com.nicholaswilliams.MacInputLock"' 2>/dev/null | grep -E "power|lock\]" | tail -20; }
pmset -g batt || true
for NAME in debug release; do
  APP="/tmp/$NAME/dist/Mac Input Lock.app"; BIN="$APP/Contents/MacOS/MacInputLock"
  BID=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP/Contents/Info.plist")
  echo "===== $NAME: cap override 20 s, simulated sleep ====="
  pkill -x MacInputLock; sleep 1
  grant "$BIN" "$BID"; defaults write "$BID" SUEnableAutomaticChecks -bool false
  MIL_DEBUG_KEEP_AWAKE_CAP_SECONDS=20 MIL_DEBUG_SIMULATED_SLEEP=1 "$BIN" >/tmp/$NAME-app.log 2>&1 &
  sleep 5
  chord; result "$NAME K1-locked filteringTaps=$(locked) assertion=$(count_assert) (expect 1/1)"
  sleep 28
  result "$NAME K2-after-cap filteringTaps=$(locked) assertion=$(count_assert) (debug expects 1/0 = still locked, assertion dropped; release expects 1/1 = override ignored)"
  /tmp/distnote com.nicholaswilliams.MacInputLock.debug.simulateWillSleep; sleep 2
  result "$NAME K3-after-simulated-willSleep filteringTaps=$(locked) assertion=$(count_assert) (debug expects 0/0; release ignores the debug notification: 1/1)"
  [[ "$(locked)" == "1" ]] && { chord; sleep 1; result "$NAME K4-unlock-by-chord filteringTaps=$(locked) assertion=$(count_assert) (expect 0/0)"; }
  echo "--- $NAME os_log ---"; milog
  pkill -x MacInputLock; sleep 1
  result "$NAME K5-after-quit assertion=$(count_assert) (expect 0)"
  echo "$NAME MIL_DEBUG strings: $(strings -a "$BIN" | grep -c MIL_DEBUG)"
done
echo "===== SUMMARY ====="
cat /tmp/results.txt
