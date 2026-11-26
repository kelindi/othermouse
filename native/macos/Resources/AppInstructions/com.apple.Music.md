# Music

- To find something, use the Search field at the top of the sidebar: `setValue` the query, then `pressKey("Return")`, then read the results.
- Results are split into Apple Music and Library scopes; check which one is selected before concluding something is missing.
- Play a song by double-clicking its row (`click(i, { clickCount: 2 })`). A single click only selects it.
- Albums and playlists have a Play button near the header; prefer it over double-clicking the first track.
- Long lists load lazily. If a list or its rows offer scroll-style Secondary Actions (e.g. "Scroll Down"), use `performSecondaryAction` with the exact listed name; otherwise `scroll` the list by element index.
- Playback controls live in the toolbar (play/pause, previous, next) and the Controls menu; prefer those buttons over global shortcuts.
- After starting playback, confirm in the state that the now-playing area shows the expected track before reporting success.
- Do not change the user's library (add, delete, rate, edit playlists) unless asked.
