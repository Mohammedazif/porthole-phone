import Foundation

func require(_ condition: Bool, _ message: String) {
    guard condition else {
        FileHandle.standardError.write(Data((message + "\n").utf8))
        exit(1)
    }
}

require(CableControl.capabilityLine == "CABLE 1\n", "The PC expects CABLE 1")
require(CableControl.parse("CABLE SHOWN 4").map { $0.shown && $0.serial == 4 } == true, "Cable shown")
require(CableControl.parse("CABLE GONE 4").map { !$0.shown && $0.serial == 4 } == true, "Cable gone")
for line in ["CABLE 1", "CABLE SHOWN", "CABLE SHOWN -1", "CABLE SHOWN x", "CABLE SHOWN 4 5", "CABLE YES 4",
             "CABLE  SHOWN 4", "CHECK? 4", ""] {
    require(CableControl.parse(line) == nil, "\(line) isn't a cable notice")
}
require(CableControl.answerLine(mine: true, serial: 7) == "CABLE YES 7\n", "Yes answer")
require(CableControl.answerLine(mine: false, serial: 7) == "CABLE NO 7\n", "No answer")
require(CableControl.stopLine(serial: 7) == "CABLE STOP 7\n", "Stop sharing")
require(CableControl.startLine == "CABLE START\n", "Over Cable")
let pcFingerprint = String(repeating: "ab", count: 32)
require(CableControl.parseHello("PORTHOLE CABLE 1 " + pcFingerprint) == pcFingerprint, "cable hello")
require(CableControl.parseHello("PORTHOLE CABLE 1 " + pcFingerprint.uppercased()) == pcFingerprint, "hello in capitals")
require(CableControl.parseHello("PORTHOLE CABLE 2 " + pcFingerprint) == nil, "unknown cable version")
require(CableControl.parseHello("PORTHOLE CABLE 1 " + pcFingerprint.dropLast()) == nil, "short fingerprint")
require(CableControl.parseHello("PORTHOLE CABLE 1 " + String(repeating: "zz", count: 32)) == nil, "not hex")
require(CableControl.useLine(47733) == "USE 47733\n", "files through the cable")
require(CableControl.routesLine(usb: true, wifi: false) == "ROUTES 1 0\n", "routes")
require(CableControl.routesLine(usb: true, wifi: true) == "ROUTES 1 1\n", "both routes")
require(CableControl.parseRoute("ROUTE USB") == true, "switch to USB")
require(CableControl.parseRoute("ROUTE WIFI") == false, "switch to Wi-Fi")
require(CableControl.parseRoute("ROUTE CABLE") == nil, "unknown route")
require(CableControl.relays[CableControl.relayPort] == 47731, "session relay")
require(CableControl.relays[CableControl.filesRelayPort] == 47733, "files relay")
require(CableControl.parseReady("CABLE READY 1") == true, "iPhone on the cable")
require(CableControl.parseReady("CABLE READY 0") == false, "no iPhone on the cable")
require(CableControl.parseReady("CABLE READY 2") == nil, "unknown ready value")
require(CableControl.parse("CABLE READY 1") == nil, "ready isn't a cable picture")

func decide(captured: Bool, broadcasting: Bool = false, allowed: Bool = false, settled: Bool = true,
            foreground: Bool = true) -> CableControl.Decision {
    CableControl.decide(captured: captured, broadcasting: broadcasting, allowedBefore: allowed,
                        settled: settled, foreground: foreground)
}
// An allowed PC continues at once, in the background too.
require(decide(captured: true, allowed: true, settled: false, foreground: false) == .yes, "Allowed before")
// The first time, the person is asked once Porthole is on screen and the notice settled.
require(decide(captured: true) == .ask, "Asks the first time")
require(decide(captured: true, settled: false) == .wait, "Waits a moment before asking")
require(decide(captured: true, foreground: false) == .wait, "Asks only on screen")
// A Porthole broadcast also counts as captured: only the person can tell.
require(decide(captured: true, broadcasting: true, allowed: true) == .ask, "Broadcasting asks")
// Not captured: another iPhone is on the cable. In the background iOS may not tell.
require(decide(captured: false, allowed: true) == .no, "Not this iPhone")
require(decide(captured: false, foreground: false) == .wait, "Not decided in the background")

let suite = "porthole.cable-tests.\(ProcessInfo.processInfo.processIdentifier)"
let defaults = UserDefaults(suiteName: suite)!
let allowance = CableAllowance(defaults: defaults)
require(!allowance.allowed("ABCD"), "Nothing allowed yet")
allowance.allow("ABCD")
allowance.allow("abcd")
require(allowance.allowed("abcd") && allowance.allowed("ABCD"), "Allowed, case aside")
require(defaults.stringArray(forKey: CableAllowance.key) == ["abcd"], "Kept once")
allowance.allow("ef01")
allowance.forget("ABCD")
require(!allowance.allowed("abcd") && allowance.allowed("EF01"), "Forgetting a PC forgets its answer")
defaults.removePersistentDomain(forName: suite)

// How the phone is held, for the pointer on the USB picture: asked by HELD?.
require(CableControl.heldQuestion == "HELD?", "Held question")
require(CableControl.heldLine(3) == "HELD 3\n", "Held line")
require(CableControl.parse(CableControl.heldQuestion) == nil, "HELD? isn't a cable notice")
print("Cable control tests passed")
