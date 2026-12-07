<p align="center">
  <img src="FireVoice/Resources/Assets.xcassets/AppIcon.appiconset/fire-voice-128.png" width="88" height="88" alt="">
</p>

<h1 align="center">Fire Voice</h1>

Fire Voice is an open-source dictation app for macOS. Place your cursor in an email, note, or message. Hold the **left Option key** while you speak, then release it to insert the transcript at your cursor. For longer passages, double-tap the key to dictate hands-free.

**Dictation requires your own OpenAI or Soniox API key.** Fire Voice sends audio to the transcription service you choose and stores your key in the macOS Keychain.

## Dictation settings

In **Settings**, choose your activation key, select a provider, and decide whether the dictation panel previews text as you speak. When you finish, Fire Voice sends ⌘V to the original app. The editor pastes at its current cursor or replaces its current selection. In **Dictionary**, add names and specialized terms to help the service recognize them.

When the error indicator appears, open **Settings → Errors** to see what happened. Fire Voice keeps the history on this Mac, with the newest errors first. Entries include the time, source, and a diagnostic message. Audio, transcripts, and API keys are excluded.

Open **Settings → History** to revisit your dictations. Fire Voice stores recognized text locally, where you can copy it even if the original app could not paste it. If transcription fails after audio was recorded, you can listen to the recording and retry with its original provider. A successful retry replaces the error with the transcript and removes the audio file. You can delete individual entries from History.

<p align="center">
  <a href="docs/images/dictation-settings.png">
    <img src="docs/images/dictation-settings.png" width="672" alt="Fire Voice dictation settings in dark mode, with Fn / Globe as the activation key and OpenAI as the transcription provider.">
  </a>
</p>

## Troubleshoot a failure

In **Settings → Errors**, use the copy button beside the failure. If setup is blocked, **Errors…** on the setup screen opens the same history. The report includes the time, the app and macOS versions recorded at the time of the failure, and the diagnostic message. Dictation failures also include a random session ID so support can find the events for that attempt. You can review the copied text before sharing it.

Technical events go to the macOS unified log under the subsystem `local.firevoice.FireVoice`. To inspect recent errors and app launches, run this in Terminal:

```sh
/usr/bin/log show --last 15m --style compact --predicate 'subsystem == "local.firevoice.FireVoice"'
```

For a detailed local capture, start the following command, reproduce the problem, then press Control-C. It creates a private temporary file and prints its path. Review it before sharing.

```sh
firevoice_log=$(mktemp -t FireVoice-diagnostics)
echo "$firevoice_log"
/usr/bin/log stream --level debug --style compact --predicate 'subsystem == "local.firevoice.FireVoice"' > "$firevoice_log"
```

macOS manages technical log retention. Detailed keyboard, audio, provider and insertion events are available during a live capture. Fire Voice does not upload diagnostic reports. Older releases wrote `~/Library/Logs/FireVoice/dictation.log` and a rotated `.1` file. You can remove those files when you no longer need them.

For a crash in a distributed build, use **Xcode → Window → Organizer → Crashes**. Keep the release archive and its matching dSYM files so stack frames can be resolved to source lines. [Apple’s crash reporting guide](https://developer.apple.com/documentation/xcode/acquiring-crash-reports-and-diagnostic-logs)

## Build and run

Fire Voice runs on macOS 13 or later. The build has been tested with Xcode 26.1. Run these commands from the project root.

```sh
xcodebuild -project FireVoice.xcodeproj -scheme FireVoice \
  -configuration Release -derivedDataPath DerivedData build
open DerivedData/Build/Products/Release/FireVoice.app
```

On first launch, allow microphone access and enable Fire Voice in **System Settings → Privacy & Security → Accessibility**. Then open **Settings → Transcription**, choose your provider, enter your API key, and click **Save Key**.

Fire Voice stores your API key in macOS Keychain. If macOS asks for your keychain password, enter it in the system dialog. “Always Allow” lets Fire Voice read that specific key on future launches. Fire Voice does not read passwords or API keys saved by other apps.

## Build a DMG

On a Mac with full Xcode installed and selected, run this from the project root:

```sh
make dmg
```

The command builds a Release app for Apple silicon and Intel and writes `build/FireVoice-<version>-macOS-universal.dmg`. Open the DMG, drag **FireVoice.app** onto **Applications**, then launch it from Applications.

The build uses local ad-hoc signing and requires no Apple Developer account. If you share the DMG, macOS may warn recipients on first launch because the app has not been notarized. [Apple’s guide to opening downloaded apps](https://support.apple.com/en-us/102445)

## License

Fire Voice is licensed under the [GNU General Public License, version 3 only](LICENSE) (`GPL-3.0-only`). Third-party components retain their respective licenses, including the [MIT license for Silero VAD](FireVoice/Resources/VoiceActivity.bundle/LICENSE.txt).
