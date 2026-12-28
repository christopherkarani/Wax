# Wax for Kotlin (in development)

Memory for AI agents, on Android and wherever else Java runs. Everything stays on the device.

```kotlin
val wax = Wax.open(File(context.noBackupFilesDir, "memory.wax"))
wax.remember("The rent is due on the first.")

val answer = wax.recall("when do I have to pay for the flat?")
println(answer.hits.first().text)

// What a language model should read before it answers.
val brief = wax.brief("what do I have to pay this month?", tokens = 1000)
```

Every function waits until it is done, so call them in `withContext(Dispatchers.IO)`, and not on the main
thread. Any number of threads may use a store at once.

## Good to know

- It works from Android 8 on, on 64-bit devices with ARM or Intel processors, also on those with pages of
  16 kB. It needs nothing but the Kotlin library, and Kotlin 2.2 or newer.
- The model that reads the texts is part of the library, which makes an app about 40 MB larger for each kind
  of processor. An app bundle gives every device only its own.
- New texts can be found by their words and meaning at once: `recall` waits a moment for the model to read
  them. Reading many at once goes on in the background while the store is open.
- Closing a store is not needed to keep what is in it. A save is on the disk when `remember` returns, even if
  the system ends the app right after. Open the store once, and keep it for the whole app.
- Android copies what is in `filesDir` to the user's Google account, unless the app says otherwise, and may bring
  back an old copy, with what was forgotten since. It leaves `noBackupFilesDir` alone.

## Build

```sh
cargo build --release --package wax-jni && gradle test   # on this computer
./android.sh                                             # build/wax.aar, for Android apps
./test-android.sh                                        # the same tests on a device or emulator
```

`android.sh` says at the top what it needs. [`demo`](demo) is an app to try it with: `gradle installRelease`
in there puts it on a device. In your own app, copy `wax.aar` into `app/libs` and add
`implementation(files("libs/wax.aar"))`.

On other systems, put the jar and `libwax_jni` where Java looks for them:
`java -Djava.library.path=... -cp wax.jar:...`.
