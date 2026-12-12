Name the i18n profile on the one `configureClient(...)` call (there is no
separate i18n init) and preload its strings before the first render. Assumes
`configureClient(...)` ran at startup — see Installation.

```swift
// at launch: configureClient(clientKey: "pk_live_…", profile: "{{PROFILE}}")
let client = shipeasyClient()!

// fetch the configured profile's strings (re-used within i18nCacheTTL);
// returns whether strings are available, never throws
let ready = await client.loadStrings()

// optional `profile:` — load another profile (e.g. the user's language choice);
// optional `force: true` — bypass the cache TTL
await client.loadStrings(profile: "{{PROFILE}}", force: true)
```
