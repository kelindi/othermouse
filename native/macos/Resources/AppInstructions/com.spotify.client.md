# Spotify

- Focus the search field before typing (click it, or `pressKey("cmd+l")`), then `typeText` the query and `pressKey("Return")`. Without focus, `Return` may act on whatever is selected.
- Play a track by double-clicking its row, or use the Play button on an album, playlist or artist header.
- Playback can take a moment to start. Before retrying a play action, read the state again: a second press may pause what just started.
- Confirm success from the now-playing bar (track title and play/pause state), not from the click.
- `space` toggles play/pause only when no text field has focus.
- Links in the tree may point at `xpui.app.spotify.com`; that is internal. The public equivalent is `open.spotify.com` with the same path.
- Do not follow, like, save, or edit playlists unless the user asked.
