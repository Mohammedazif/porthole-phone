import Foundation

func require(_ condition: Bool, _ message: String) {
    guard condition else {
        FileHandle.standardError.write(Data((message + "\n").utf8))
        exit(1)
    }
}

require(CompanionSwitch(line: "PAIR OTHER", greeted: false) == .otherIPhone, "A saved iPhone hears the PC uses another")
require(CompanionSwitch(line: "WAIT", greeted: false) == .waitingForApproval, "The PC asks the person")
require(CompanionSwitch(line: "PAIR BUSY", greeted: false) == .busy, "The person said Not now")
require(CompanionSwitch(line: "SWITCHED", greeted: true) == .switched, "The PC switched away mid-session")
require(CompanionSwitch(line: "SWITCHED", greeted: false) == nil && CompanionSwitch(line: "WAIT", greeted: true) == nil,
        "Each line counts only where the PC sends it")
for line in ["PAIR REVOKED", "PAIR CODE", "PAIR SAVED", "PAIR CLOSED", "PAIR LOCKED", "DISCONNECTED", "OK", ""] {
    require(CompanionSwitch(line: line, greeted: false) == nil, "\(line) keeps its own meaning")
}
require(CompanionSwitch.claimLine == "USE\n", "The PC expects USE")
require(CompanionSwitch.claims(userOpened: true) && !CompanionSwitch.claims(userOpened: false),
        "Only an iPhone the person opened asks to take over")
require(CompanionSwitch.approvalSeconds > 60, "The iPhone outwaits the PC's minute")
require(!CompanionSwitch.waitingForApproval.waitsForPerson && CompanionSwitch.busy.waitsForPerson &&
        CompanionSwitch.switched.waitsForPerson && CompanionSwitch.otherIPhone.waitsForPerson,
        "Only a pending approval keeps the connection")
require(CompanionSwitch.switched.status(pcName: "DESK") == "DESK switched to another iPhone.", "Switched status")
require(CompanionSwitch.busy.status(pcName: "DESK") == CompanionSwitch.otherIPhone.status(pcName: "DESK"),
        "Busy reads like another iPhone in use")
print("Companion switch tests passed")
