# Shared folder gates

Runs two apps and a coding agent as separate programs on one shared folder, and checks that

- 6.1: each finds what the others learned;
- 6.2: each fact names its source, and nothing the person did not choose reaches the folder;
- 6.3: a fact forgotten in one is gone from all, also from those that were closed at the time;
- 6.4: sharing is off by default, and no planted text reaches a person or model without being called another app's claim.

It also checks the files with MacPaw's own validator and importer. `gates.py` starts with how to run it.
A run takes about 20 seconds and writes every call and answer to its `--out` file.

`Apps/SharedMemory.xcodeproj` holds two apps for iPhone and Mac, Travel and Recipes, for the same checks by hand:
both have a sandbox and a store of their own, and share through the folder picked with "Share with other apps…".

The `UITests` scheme does that on an iPhone or simulator, folder picker included. It leaves its folder behind.
