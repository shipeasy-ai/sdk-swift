Translate and format with the configured client. `t`, `locale` and `format` are
synchronous — safe in a SwiftUI `body`. Assumes `configureClient(...)` ran at
startup — see Installation.

```swift
let client = shipeasyClient()!

// key; returns the key itself until strings load or when the key is missing
Text(client.t("checkout.cta"))

// optional `fallback:` — shown instead of the key until strings load, when the
// key is unpublished, or when the fetch failed; same {{var}} + ICU rendering
Text(client.t("checkout.cta", fallback: "Buy {{item}}", ["item": product.name]))

// variables fill {{name}} placeholders; a numeric `count` picks the plural form
// (key.one / key.few / key.many / key.other) and expands ICU plural blocks
Text(client.t("cart.items", ["count": cart.count, "name": user.name]))

// ICU select / selectordinal / number / date work in values and fallbacks
Text(client.t("reply", fallback: "{gender, select, female {She} male {He} other {They}} replied",
              ["gender": user.gender]))
Text(client.t("rank", fallback: "{n, selectordinal, one {#st} two {#nd} few {#rd} other {#th}}",
              ["n": rank]))
Text(client.t("due", fallback: "Due {d, date}", ["d": task.dueAt]))

// optional `profile:` — translate from a profile other than the configured one
Text(client.t("checkout.cta", profile: "{{PROFILE}}"))

// formatters bound to the profile's locale; never throw
let f = client.format()
Text(f.date(order.placedAt))                 // short numeric date
Text(f.currency(order.total, code: "EUR"))   // money in ISO 4217 `code`
Text(f.list(order.items.map(\.name)))        // "a, b and c"
Text(f.relative(order.placedAt))             // "yesterday", "3 days ago"
```
