# Slack

- Never send a message the user did not ask you to send. Draft first, confirm the destination, then send.
- Put text into the message composer with `setValue` rather than `typeText`: typed newlines can send a partial message.
- Before sending, find out which key sends: by default `Return` sends and `shift+Return` adds a newline, but users can swap this (Preferences > Advanced). Check if unsure.
- Confirm the channel or DM name in the header before sending; the composer belongs to whatever conversation is open.
- Use `cmd+k` (quick switcher) to jump to a channel or person, then read the state to confirm you landed in the right one.
- Messages in threads go in the thread pane's own composer, not the main channel composer; check "Also send to channel" is in the state you want.
- After sending, verify the message appears in the conversation exactly once.
- Search with the top search bar; results open in a separate view, so return to the conversation before composing.
