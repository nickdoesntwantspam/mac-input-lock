#!/bin/bash
# THROWAWAY runner probe for S2 retest bugs A and E. No secrets, no releases.
set -u
OLD=/tmp/old; FIX=/tmp/fix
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
for t in postkey taps distnote tsprobe; do swiftc -O /tmp/$t.swift -o /tmp/$t || exit 1; done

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

echo "===== timestamp probe (global monitor) ====="
grant /tmp/tsprobe
/tmp/tsprobe > /tmp/ts.log 2>&1 &
sleep 3
osascript -e 'tell application "Finder" to activate' >/dev/null 2>&1
/tmp/postkey $KEY_D $FLAG_COC; sleep 1; /tmp/postkey 0 0; sleep 1
wait
cat /tmp/ts.log
grep -c "TSPROBE key=2" /tmp/ts.log | xargs -I{} echo "tsprobe chord events seen: {}"

for NAME in ${PROBE_APPS:-old fix}; do
  APP="/tmp/$NAME/dist/Mac Input Lock.app"; BIN="$APP/Contents/MacOS/MacInputLock"
  BID=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP/Contents/Info.plist")
  echo "===== $NAME: A1 launch untrusted, grant after launch, chord while app inactive ====="
  pkill -x MacInputLock; sleep 1
  revoke "$BIN" "$BID"; defaults write "$BID" SUEnableAutomaticChecks -bool false
  open "$APP"; sleep 4
  grant "$BIN" "$BID"; sleep 4
  chord; S=$(locked); result "$NAME A1-grant-after-launch filteringTaps=$S (1=locked)"
  [[ "$S" == "1" ]] && { chord; result "$NAME A1-unlock-by-chord filteringTaps=$(locked)"; }

  echo "===== $NAME: A2 trusted at launch, chord while app inactive ====="
  pkill -x MacInputLock; sleep 1
  open "$APP"; sleep 4
  chord; S=$(locked); result "$NAME A2-trusted-at-launch filteringTaps=$S (1=locked)"
  [[ "$S" == "1" ]] && { chord; result "$NAME A2-unlock-by-chord filteringTaps=$(locked)"; }

  echo "===== $NAME: E checks ====="
  chord; result "$NAME E-precondition locked filteringTaps=$(locked)"
  /tmp/distnote com.apple.screenIsLocked; sleep 1.5
  result "$NAME E1-after-com.apple.screenIsLocked filteringTaps=$(locked) (0=released)"
  [[ "$(locked)" == "1" ]] && { chord; sleep 1; }

  chord; result "$NAME E-precondition2 locked filteringTaps=$(locked)"
  /tmp/distnote com.apple.screensaver.didstart; sleep 1.5
  result "$NAME E2-after-screensaver.didstart filteringTaps=$(locked) (0=released)"
  [[ "$(locked)" == "1" ]] && { chord; sleep 1; }

  chord; result "$NAME E-precondition3 locked filteringTaps=$(locked)"
  pmset displaysleepnow; sleep 3
  result "$NAME E3-after-real-pmset-displaysleepnow filteringTaps=$(locked) (0=released)"
  caffeinate -u -t 2; sleep 2
  [[ "$(locked)" == "1" ]] && { chord; sleep 1; }
  pkill -x MacInputLock; sleep 1
done
echo "===== SUMMARY ====="
cat /tmp/results.txt


echo "===== late-grant mechanism probe (app bundle via open) ====="
cat > /tmp/late.swift <<'SWIFT'
import AppKit
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let logURL = URL(fileURLWithPath: "/tmp/late.log")
FileManager.default.createFile(atPath: logURL.path, contents: nil)
let fh = try! FileHandle(forWritingTo: logURL)
func p(_ s: String) { fh.seekToEndOfFile(); fh.write("LATE t=\(String(format: "%.1f", ProcessInfo.processInfo.systemUptime)) \(s)\n".data(using: .utf8)!) }
p("start trusted=\(AXIsProcessTrusted())")
_ = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { e in p("ORIG-monitor key=\(e.keyCode)") }
var last = AXIsProcessTrusted(); var re: Any?
Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { _ in
  let now = AXIsProcessTrusted()
  if now != last { p("trust flipped to \(now)"); last = now
    if now { re = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { e in p("REINSTALLED-monitor key=\(e.keyCode)") } } }
}
DispatchQueue.main.asyncAfter(deadline: .now() + 14) { p("end trusted=\(AXIsProcessTrusted())"); exit(0) }
app.run()
SWIFT
L=/tmp/LateProbe.app; mkdir -p $L/Contents/MacOS
swiftc -O /tmp/late.swift -o $L/Contents/MacOS/LateProbe
cat > $L/Contents/Info.plist <<'PL'
<?xml version="1.0" encoding="UTF-8"?><!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>CFBundleIdentifier</key><string>com.example.lateprobe</string><key>CFBundleExecutable</key><string>LateProbe</string><key>CFBundlePackageType</key><string>APPL</string><key>LSUIElement</key><true/></dict></plist>
PL
codesign -s - --force $L
for variant in sqlite-only sqlite-plus-tccd-restart; do
  echo "--- variant $variant"
  revoke $L/Contents/MacOS/LateProbe com.example.lateprobe
  open $L; sleep 3; grant $L/Contents/MacOS/LateProbe com.example.lateprobe
  [[ $variant == sqlite-plus-tccd-restart ]] && { sudo killall tccd; killall tccd 2>/dev/null; }
  sleep 4
  osascript -e 'tell application "Finder" to activate' >/dev/null 2>&1; sleep 1
  /tmp/postkey $KEY_D $FLAG_COC; sleep 9
  cat /tmp/late.log
done
