# Notion

- A page is a list of blocks (paragraphs, headings, lists, to-dos, toggles, etc.). The title is separate from the body.
- `Return` ends the current block and starts a new one; `shift+Return` adds a line break inside the same block. `Return` in the title moves into the body.
- Markdown shortcuts at the start of an empty block convert it: `# `/`## `/`### ` headings, `- ` bullet, `1. ` numbered, `[] ` to-do, `> ` toggle, `" ` quote, three backticks for code, `---` divider.
- Typing `/` opens the block command menu; type a block name and press `Return` to insert it. Press `Escape` to dismiss menus you opened by accident.
- For multi-paragraph or structured content, prefer `paste(text, { format: "md" })` over typing; Notion converts the Markdown into blocks.
- `cmd+a` inside a block selects that block's text; pressing it again selects every block on the page. Never follow a second `cmd+a` with Delete or typing unless you intend to replace the whole page.
- Click into the exact block you want before typing; `typeText` goes wherever the caret is.
- Edits save automatically; there is no Save step. Confirm the result by reading the state.
- Pages open in the sidebar or via `cmd+p` search; prefer search when the sidebar tree is collapsed.
