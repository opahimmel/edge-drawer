# EdgeDrawer

A macOS menu bar app that turns screen edges into drawers for your apps.

Assign an app to an edge. When that app becomes active, its windows slide in
as a drawer along that edge and the active window makes room. Hide the app
and everything snaps back. State is kept per Space. In Finder, `⌘N` opens a
new window in the current folder.

Click the menu bar icon to open the edge overlay: click an edge to add an app,
the card in the middle shows setup status and settings. Right-click the icon
to quit. Note: the UI is in German.

## Requirements

- macOS 26, single display
- System Settings → Desktop & Dock → Mission Control: turn off "When
  switching to an application, switch to a Space with open windows for the
  application" (the card in the overlay shows whether it is off)
- Every edge app except Finder needs one of two modes, otherwise its window
  stays on the Desktop it was opened on and the drawer is empty everywhere
  else (the card lists the apps still missing one):
  - **`⌘N` per Desktop** (toggle on the app's tile): on a Desktop without a
    window of that app, EdgeDrawer presses `⌘N` and the new window stays on
    that Desktop. Good for Terminal. Only for apps where `⌘N` opens a window
    (in Notes it creates a note).
  - **All Desktops** (Dock → right-click its icon → Options → Assign to All
    Desktops): one window shared by every Desktop. While its drawer is open,
    that window is visible on every Desktop, also while swiping between them.
    Needed for single-window apps like Notes.
- A toggle shortcut per app: set it on the app's tile in the overlay, or use
  e.g. a Raycast hotkey that activates / hides the app.

## Install

1. Download the release zip and drag `EdgeDrawer.app` to `/Applications`
   (the login item is tied to that path).
2. Launch it; the overlay opens. Grant Accessibility via "Freigeben …" on
   the card. The app restarts itself afterwards.
3. On the first `⌘N` in Finder, allow Automation access to Finder.

## Permissions

- Accessibility: to move and resize windows.
- Global hotkeys (Carbon, no event tap): your per-app shortcuts, plus `⌘N`
  only while Finder is frontmost at an edge; every other key passes through.
- Apple Events to Finder: to open a window in the current folder.
- No network access, no telemetry.
- Uses the private CGS call `CGSGetActiveSpace`, which may break with macOS
  updates.

## Build from source

```sh
./build.sh                            # ad hoc signed without a Developer ID
EdgeDrawer.app/Contents/MacOS/EdgeDrawer --test   # self-check
```

Ad hoc builds lose the Accessibility grant on every rebuild. `./build.sh
release` needs a Developer ID and a notarytool keychain profile named
`edgedrawer`; it writes `dist/EdgeDrawer-<version>.zip`.

Debug log:

```sh
defaults write de.heydt.edgedrawer debug -bool true
# then see ~/Library/Logs/EdgeDrawer.log
```

## Known limitations

- Main display only.
- `⌘N` is matched by keycode, so layouts that differ from QWERTY (e.g.
  Dvorak) are affected.

## License

MIT
