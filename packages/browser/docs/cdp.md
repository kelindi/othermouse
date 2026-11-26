## Raw DevTools Protocol

`(await tab.capabilities.get("cdp")).call(method, params)` sends one Chrome DevTools Protocol command to the tab;
`events({ methods, afterSequence })` reads recorded events. Some methods are refused and name the API to use instead
(for example `Page.navigate` → `tab.goto(url)`). Do not use CDP to read or change things the user did not ask about.
