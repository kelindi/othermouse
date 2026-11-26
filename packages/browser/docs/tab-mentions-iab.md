## Other Mouse browser

This is a private Chromium that Other Mouse runs for you. Tabs you create are hidden from the user unless the browser is made visible
(`(await browser.capabilities.get("visibility")).set(true)`). Tabs you open close when your turn ends; call
`tab.markHandoff()` to keep one for your next turn, or `tab.markDeliverable()` to leave it open for the user.
