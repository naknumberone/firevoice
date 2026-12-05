## Build a DMG

On a Mac with full Xcode installed and selected, run this from the project root:

```sh
make dmg
```

The command builds a Release app for Apple silicon and Intel and writes `build/FireVoice-<version>-macOS-universal.dmg`. Open the DMG, drag **FireVoice.app** onto **Applications**, then launch it from Applications.

The build uses local ad-hoc signing and requires no Apple Developer account. If you share the DMG, macOS may warn recipients on first launch because the app has not been notarized. [Apple’s guide to opening downloaded apps](https://support.apple.com/en-us/102445)
