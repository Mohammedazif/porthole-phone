# Known Limitations

## Connection

- The iPhone and the PC must be on the same network, or able to reach each other over a VPN.
- iOS decides when Porthole runs in the background. Open Porthole to reconnect or to continue a waiting transfer.
- Screen sharing stops when the iPhone locks.

## Several PCs and iPhones

- A PC works with one active iPhone at a time for screen sharing, mouse and keyboard, clipboard sync, and files sent to the iPhone. Every paired iPhone can still send files to the PC.

## Screen Sharing

- Some apps block their content from being shared.

## Mouse and Keyboard

- AssistiveTouch must be on and Dwell Control off.
- The PC's Bluetooth adapter must support Bluetooth LE peripheral mode.

## Clipboard

- Clipboard sync works while Porthole is open.
- Clipboard history keeps up to 100 items and 16 MiB, for up to 7 days.

## Notifications

- File-offer alerts when Porthole is closed need a build signed with Push Notifications. Other builds show notifications only for files that arrive while Porthole is running.

## Install

- The app is installed by sideloading. It must be signed with the Broadcast, Share, and Widgets extensions and their App Groups.
