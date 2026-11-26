# Testing the Windows driver

What runs where:

| check | where | command |
|---|---|---|
| framing, JSON-RPC, launch token, Esc stop, key chords, UIA field list → JSON | any OS | `cargo test --manifest-path native/windows/Cargo.toml` |
| Windows code type-checks (x64, ARM64, GNU) | any OS | `cargo check --manifest-path native/windows/Cargo.toml --target x86_64-pc-windows-msvc` (also `aarch64-pc-windows-msvc`, `x86_64-pc-windows-gnu`) |
| TS host: gating, id compaction, rendering, regions, binding errors | any OS | `pnpm vitest run packages/cua/src/host/windows packages/cua/src/kernel/windows` |
| everything that touches Windows | Windows VM | steps below |

## 1. VM

- Windows 11 (x64, or ARM64 under UTM/Parallels on Apple Silicon) or Windows 10. Classic Notepad (Windows 10, Server,
  or Windows 11 with the "Notepad" app removed) gives the most predictable tree; Windows 11 Notepad works too.
- Sign in as a normal (non-admin-elevated) user. UIPI blocks input from a non-elevated driver into elevated windows,
  so never run Notepad "as administrator" for these tests.
- Install Node 22, `npm i -g pnpm@10`, Git, and Rust (`rustup`, default host `x86_64-pc-windows-msvc` or
  `aarch64-pc-windows-msvc`, with the Visual Studio Build Tools "Desktop development with C++" workload).

## 2. Build

In a Developer PowerShell, from the repo root:

```powershell
pnpm install
pnpm build
cargo test  --manifest-path native/windows/Cargo.toml
cargo build --manifest-path native/windows/Cargo.toml --release
native\windows\target\release\tcu-windows-driver.exe --version   # tcu-windows-driver 0.1.0 (TCUComputerUseIPC-1)
```

Cross-building from macOS/Linux instead: `cargo install cargo-xwin`, then
`cargo xwin build --manifest-path native/windows/Cargo.toml --release --target x86_64-pc-windows-msvc` (downloads the
MSVC CRT and Windows SDK; accept their license), and copy
`native/windows/target/x86_64-pc-windows-msvc/release/tcu-windows-driver.exe` into the VM.

## 3. Smoke: pipe, peer check

```powershell
Start-Process native\windows\target\release\tcu-windows-driver.exe   # shared driver on \\.\pipe\tcu-<your SID>
node native\windows\e2e\record.mjs            # ping: TCUComputerUseIPC-1, then the window list as JSON
```

Expected: the list contains every Alt-Tab window with `{id, app, title}` (`app` = lower-case exe name, e.g. `notepad`).
A second `Start-Process` of the driver exits at once (first pipe instance wins).

## 4. Record real fixtures

The renderer fixtures in `packages/cua/src/kernel/windows/fixtures/` were built by hand from Notepad's UIA structure.
Replace them with recordings:

```powershell
notepad                                         # type "hello tcu" into it, leave it unsaved
node native\windows\e2e\record.mjs              # note Notepad's window id
node native\windows\e2e\record.mjs <id> packages\cua\src\kernel\windows\fixtures\notepad-main.json
# press Alt+F4 in Notepad so the "save changes?" dialog is open, then:
node native\windows\e2e\record.mjs <id> packages\cua\src\kernel\windows\fixtures\notepad-dialog.json
$env:TCU_WRITE_FIXTURES = "1"; pnpm vitest run packages/cua/src/host/windows; Remove-Item Env:TCU_WRITE_FIXTURES
```

Check the regenerated `*.expected.txt` by eye: one line per control, the text area as `edit (focused, settable)` or
`document (…settable)` with `Value: hello tcu`, the dialog's Save / Don't Save / Cancel buttons nested under the main
window, `Focused element: …` at the end. The unit tests that index into the tree (`windows.test.ts`) may need their
element numbers updated to the recorded tree. Stop the driver afterwards (`Stop-Process -Name tcu-windows-driver`).

## 5. E2E: Notepad through `cua` (mirrors the Linux gedit run)

```powershell
$env:TCU_WINDOWS_DRIVER = "$PWD\native\windows\target\release\tcu-windows-driver.exe"
$env:TCU_E2E = "1"
pnpm vitest run packages/cua/src/host/windows/windows.e2e.test.ts
```

Close every Notepad window first. `windows.e2e.test.ts` launches Notepad, finds its new window, `getApp({windowId})` (text starts `0 window `), types
into the text area by element index, `setValue`, pastes 120 lines, takes JPEG screenshots before and after
`scroll([300, 300], "down", {pixels: 600})` and checks they differ, clicks by coordinate and types `Z` mid-text,
checks the `selectText` / unknown element / unavailable window errors, then `alt+F4` and "Don't Save" if asked.

While it runs, keep another window (e.g. File Explorer) in front and watch:
- that window stays in front and keeps the keyboard focus (Notepad never comes forward), and
- the mouse cursor does not move.

If either fails, note which step; rerun with `$env:TCU_WINDOWS_INPUT = "foreground"` to confirm the rest of the chain
works with SendInput, and record the finding.

## 6. Occluded screenshot

With Notepad covered by another window: `node -e` or the E2E's `getScreenshot()` must show Notepad's own content, not
the covering window (PrintWindow `PW_RENDERFULLCONTENT`). Also open Notepad's File menu by hand and call
`getScreenshot()`: two regions come back (`Image 1: screenshotId="…"`, `Image 2: …`), and a coordinate click without
`screenshotId` is refused with `Coordinate input requires screenshotId when the window has multiple screenshot regions.`

## 7. Esc kill switch

During a turn (any `cua` call through `tcu mcp`), press the physical Esc key, then make another call in the same turn:
it fails with `The user stopped Computer Use (pressed Esc). It will work again after the next user message.`; the next
user message (new turn id) works again. `SendInput` Esc (e.g. `pressKey("Escape")` in foreground mode) must not stop it.

## Knobs

| env | effect |
|---|---|
| `TCU_WINDOWS_DRIVER` | driver path for the host launcher |
| `TCU_DRIVER_SOCKET` | pipe name override (both sides) |
| `TCU_WINDOWS_INPUT=foreground` | SetForegroundWindow + SendInput instead of posted messages, foreground restored after |
| `TCU_WINDOWS_SCROLL_PX_PER_NOTCH` | pixels per 120-unit wheel notch (default 60) |
