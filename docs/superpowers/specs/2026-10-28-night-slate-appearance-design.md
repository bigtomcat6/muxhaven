# Night Slate Appearance

- **Date:** 2026-10-28.
- **Status:** Approved by the user from an interactive mockup on 2026-10-28; implementation on `feat/night-slate-appearance`.
- **Depends on:** [UI icon and status refinement](2026-10-26-ui-icon-status-refinement-design.md) and the [OpenCode background workaround](../reports/2026-10-27-opencode-background-workaround.md).

## 1. Intent

Offer an optional dark look modeled on a reference screenshot the user supplied: a neutral gray window frame around a cool, dark content card. The existing look, which follows the system Terminal app's default profile, stays the default.

## 2. Palette

Sampled from the reference screenshot.

| Token | Value | Use |
| --- | --- | --- |
| Chrome | `#464646` | Window background behind the sidebar, toolbar and card |
| Page | `#191B27` | Home and Settings card; Night Slate terminal background |
| Raised | `#20202C` | Home group surfaces |
| Raised border | `#242632` | Home group outline |

The terminal scheme uses the page color as its background, `#D6D8E0` as foreground, and a 16-color ANSI palette tuned for that background. Fonts still come from the Terminal profile.

## 3. Behavior

- **Setting:** Settings → Appearance offers *Follow the Terminal app* (default) and *Night Slate*. The choice is saved in `Preferences`; an absent or unknown value reads as the default so older and newer files keep loading.
- **Window:** Night Slate forces the dark appearance app-wide (`NSApp.appearance`; SwiftUI resets an AppKit-assigned window appearance, and a dark `preferredColorScheme` keeps rendering dark after returning to nil). The app delegate sets it before the window exists and on each theme change, never during layout: changing it re-lays out every window, and AppKit raises if that happens mid-layout. The window paints the chrome color as the window background. Terminal transparency is not used: the Night Slate profile is opaque.
- **Frame:** the sidebar, title bar and card margins show the window's chrome color as one flat frame; see the [sidebar frame](2026-10-28-sidebar-frame-design.md) window layout.
- **Card:** the detail column becomes a rounded card (10 pt radius) inset from the trailing and bottom window edges by 6 pt, with 6 pt inner padding so a terminal's square corners stay inside the rounded edge.
- **Card color:** a session page uses its own terminal background (`TerminalProfile.forSession`); Home and Settings use the page color. OpenCode keeps its `#0A0A0A` default surface, so its card is near-black. Notice bars sit inside the card.
- **Terminals:** the theme changes only the base profile. It reaches the Host through the existing `setAppearance` path, which already serves Terminal profile changes; no wire message or Host behavior changes. Colors a program sets remain authoritative.

## 4. Excluded

Tabs (owned by separate OpenCode v2 work), sidebar decluttering, a Host status capsule, a light variant, custom user colors, and theme matching for programs that paint their own backgrounds.

## 5. Verification

- Preferences: default, unknown value and round trip.
- Profile: Night Slate keeps the font, is opaque, and OpenCode still overrides the background.
- Window: chrome color with Night Slate and the window background after leaving it; the model applies the app-wide appearance on each theme change.
- Card color per route.
- Full `swift test`, `swift build`, `swift build --product MuxHavenMac`, and a demo-mode visual check in light and dark system appearance. Demo rendering is simulated and does not establish real provider behavior.
