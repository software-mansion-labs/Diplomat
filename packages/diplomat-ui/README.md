# diplomat-ui

The SwiftUI pieces Diplomat's macOS app and any other macOS app in this repo draw with, as
one library, `DiplomatUI` (macOS 26). No Diplomat domain types: what draws one lives in the
app.

```swift
.package(path: "../diplomat-ui"),                       // Package.swift
.product(name: "DiplomatUI", package: "diplomat-ui"),   // the target's dependencies
```

| | |
|---|---|
| Screen | `ScreenHeader`, `SectionHeader`, `FlowLayout` |
| Cards and rows | `SettingsCard`, `SettingRow`, `SliderSetting`, `GridCard`, `.cardChrome()` |
| Tokens | `StatusPill`, `MarkChip`, `CountPill`, `IconBadge`, `ActionChip` |
| Charts | `SplitBar`, `axisText` |
| Wizards | `WizardTitle`, `WizardBlurb`, `WizardTextField`, `WizardStatusLine`, `EscalationToggle`, `.wizardScroll()` |
| Tooltips | `.tooltip()`, never SwiftUI's `.help`, which crashes (#238) |
| Colours | `Color(hex:)`, `Color.hexRGB` |
| Snapshots | `HeadlessRender.image` and `.window`: a view as a PNG with nothing on screen; `\.isImageRendering`, `\.renderNow` |

It has no tests of its own: the app's headless renders and self-tests draw all of it.
