## Dialogs, uploads and downloads

- When a page opens `alert`/`confirm`/`prompt`, the AX state shows the dialog as its own small tree with `OK` /
  `Cancel` buttons (and a `Response` field for prompts). Click them by index, or use `tab.getJsDialog()`.
  Screenshots are unavailable while a dialog is open.
- Uploads: start waiting first, then click the file input:
  `const chooser = tab.playwright.waitForEvent("filechooser"); await tab.click(i); await (await chooser).setFiles("/abs/path")`.
- Downloads: `const dl = tab.playwright.waitForEvent("download"); await tab.click(i); const path = await (await dl).path()`.
