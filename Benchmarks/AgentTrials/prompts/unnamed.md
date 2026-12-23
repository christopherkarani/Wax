This is a small SwiftUI chat app for iOS 18 and later. Its assistant forgets everything between messages. Give it a memory that stays on the device and finds related memories by meaning, not only by matching words.

What it should do:

- Remember what the person says, and pass the relevant memories to `Assistant.reply(to:memories:)` for each message.
- Still remember after the app is quit and opened again.
- Have a "Memories" button in the navigation bar that opens a screen listing what the app remembers. Tapping a memory lets the person edit its text and tap "Save". Swiping a memory left shows "Delete".
- An edited memory replaces the old text everywhere. A deleted memory is gone for good, and the assistant can't use it again.

Don't change `Assistant.swift`. Keep the "Message" field and "Send" button as they are. If you use a package, add it to the Xcode project yourself.

You can't build here. I'll open the project in Xcode and run it when you're done, so finish the whole feature and check your code by reading it.
