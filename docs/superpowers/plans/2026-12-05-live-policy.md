# Live transcription policy

| Live transcription | Hold | Hands-free |
| --- | --- | --- |
| Never | Recorded | Recorded |
| Hands-free only | Recorded | Live |
| Always | Live | Live |

1. Keep the provider and Live policy as independent settings. Snapshot both at the first key press. Existing installations default to Always. Each provider owns one API credential and implements two operations, opening a streaming session and transcribing a finished WAV recording.
2. OpenAI uses `gpt-live-transcribe` over Realtime and `gpt-transcribe` for file uploads. Soniox uses `stt-rt-v6` over WebSocket and `stt-async-v6` for file jobs. Pass the same Russian and English language hints and dictionary to each model.
3. Give each dictation a single consumer of microphone audio. In recorded mode it writes a private temporary WAV and starts the upload after stop. When a held recording becomes hands-free and the policy enables Live, stream its recorded prefix followed by subsequent microphone audio through one live session. Discard local files after use. Escape cancels the current operation and discards late results.
4. Keep insertion, selection replacement and shortcut handling shared. Cover policy persistence, mode routing, promotion, cancellation and provider request formats with fixtures. The user runs the checks.

