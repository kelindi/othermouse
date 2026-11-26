## Local web apps

After changing code, reload with `tab.reload()` and
read state once; check `tab.dev.logs({ levels: ["error", "warn"] })` for console errors. Use `goto` only for a new
URL: going to the current URL reloads and loses form input.
