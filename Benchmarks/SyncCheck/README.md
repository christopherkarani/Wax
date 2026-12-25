# SyncCheck

Checks `Memory.Config.sync = .iCloud()` through a real iCloud account on a Mac and an iPhone. It reads the iCloud zone directly as well, so memories saved with `keepOnDevice` are looked for past Wax's own code.

You need an Apple developer team, and both devices signed in to the same iCloud account. Building registers the bundle ID and its iCloud container with your team. A container cannot be deleted later, so choose a bundle ID you want to keep.

```bash
xcodebuild -project SyncCheck.xcodeproj -scheme SyncCheck -destination 'platform=macOS' \
  -allowProvisioningUpdates DEVELOPMENT_TEAM=<team> PRODUCT_BUNDLE_IDENTIFIER=<your id> build
```

Run these steps in order, as launch arguments on both devices, and keep the output of the last one:

1. `seed settle report`
2. `settle`
3. `offline edit`
4. `settle`, on one device and then the other
5. `settle report`

On an iPhone, `xcrun devicectl device process launch --console` passes arguments and prints the output. Then compare the two logs:

```bash
python3 check.py mac.log iphone.log
```
