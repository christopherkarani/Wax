# WaxLockCheck

Checks on a real iPhone that `Memory` keeps working while the phone is locked, and that iOS does not end a suspended app over the store's file lock. The simulator enforces neither, so it cannot answer this.

## Build

Needs Xcode, [XcodeGen](https://github.com/yonaskolb/XcodeGen), an Apple Development certificate, and an iPhone with a passcode and Developer Mode on.

```bash
cd Examples/WaxLockCheck
xcodegen generate
xcodebuild -project WaxLockCheck.xcodeproj -scheme WaxLockCheck -configuration Release \
  -destination 'generic/platform=iOS' -derivedDataPath /tmp/wax-lock-check \
  -allowProvisioningUpdates DEVELOPMENT_TEAM=<team> WAX_BUNDLE_ID=<your bundle id> build
export WAX_LOCK_CHECK_APP=/tmp/wax-lock-check/Build/Products/Release-iphoneos/WaxLockCheck.app
```

## Run

| Command | Passes when |
| --- | --- |
| `./run.sh <device> <bundle id> locked` | At least 20 rounds ran while the phone was sealed, and the three default stores saved and recalled in every one. The `.complete` control store must refuse every one, which proves the phone was really locked. |
| `./run.sh <device> <bundle id> suspend whileOpen 3` | iOS ended the app with `0xdead10cc` in its crash log. This is the control: it shows that the setup can catch the problem. |
| `./run.sh <device> <bundle id> suspend automatic 20` | The app survived 20 suspensions. |
| `./run.sh <device> <bundle id> suspend automatic 20 --busy` | The same while the app saves ten times a second. |

Before the suspend checks, set Settings > Display & Brightness > Auto-Lock to Never, because apps can't be launched on a locked phone. Set it back afterwards.

`xcrun devicectl list devices` shows the device. Each run reinstalls the app, and keeps its raw log, and any crash logs of this app, in `results/`.
