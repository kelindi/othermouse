## Audio

You can record what the computer is playing (system audio output, not the microphone) when hearing it matters to the task, such as checking that a video or call has sound.

```javascript
await cua.computer.start_audio_recording({ max_duration_ms: 10000 });
// … play or trigger the sound …
let { filepath, data_url } = await cua.computer.stop_audio_recording();
```

- Recording is not gated by a prompt, and it captures everything the computer plays, including other people's voices. Ask the user before recording unless their request asks for it.
- `max_duration_ms` is 100 to 300000 (default 60000); recording stops by itself at that limit.
- The result is a 24 kHz stereo WAV: `filepath` on disk and the same audio as a `data:` URL.
- Record only for as long as you need, and only while the sound you care about is playing.
