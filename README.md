<p align="center">
  <img src="FireVoice/Resources/Assets.xcassets/AppIcon.appiconset/fire-voice-128.png" width="88" height="88" alt="">
</p>

<h1 align="center">Fire Voice</h1>

Fire Voice is an open-source dictation app for macOS. Place your cursor in an email, note, or message. Hold the **left Option key** while you speak, then release it to insert the transcript at your cursor. For longer passages, double-tap the key to dictate hands-free.

**Dictation requires your own OpenAI or Soniox API key.** Fire Voice sends audio to the transcription service you choose and stores your key in the macOS Keychain.

## Dictation settings

In **Dictation**, choose your activation key, select a provider, and decide whether text appears as you speak or after you finish. In **Dictionary**, add names and specialized terms to help the service recognize them.

<p align="center">
  <a href="docs/images/dictation-settings.png">
    <img src="docs/images/dictation-settings.png" width="672" alt="Fire Voice dictation settings in dark mode, with Fn / Globe as the activation key and OpenAI as the transcription provider.">
  </a>
</p>

## Build and run

Fire Voice runs on macOS 13 or later. The build has been tested with Xcode 26.1. Run these commands from the project root.

```sh
xcodebuild -project FireVoice.xcodeproj -scheme FireVoice \
  -configuration Release -derivedDataPath DerivedData build
open DerivedData/Build/Products/Release/FireVoice.app
```

On first launch, allow microphone access and enable Fire Voice in **System Settings → Privacy & Security → Accessibility**. Then open **Dictation → Transcription**, choose your provider, enter your API key, and click **Save Key**.

## Build a DMG

On a Mac with full Xcode installed and selected, run this from the project root:

```sh
make dmg
```

The command builds a Release app for Apple silicon and Intel and writes `build/FireVoice-<version>-macOS-universal.dmg`. Open the DMG, drag **FireVoice.app** onto **Applications**, then launch it from Applications.

The build uses local ad-hoc signing and requires no Apple Developer account. If you share the DMG, macOS may warn recipients on first launch because the app has not been notarized. [Apple’s guide to opening downloaded apps](https://support.apple.com/en-us/102445)
