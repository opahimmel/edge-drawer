# EdgeDrawer

A macOS menu bar app that turns screen edges into drawers for your apps.
**[Website](https://opahimmel.github.io/edge-drawer/) · [Download](https://github.com/opahimmel/edge-drawer/releases/latest)**

![Finder slides in from the left, the active window makes room](demo.gif)

Assign an app to an edge. When that app becomes active, its windows slide in
as a drawer along that edge and the active window makes room. Hide the app
(`⌘H`, or its shortcut again) and everything snaps back. State is kept per Space. In Finder, `⌘N` opens a
new window in the current folder.

With several drawer windows, drag one sideways and drop it: the windows switch
between stacked along the edge and side by side across it (kept per Space until
quit). Resize any of them to change the drawer depth.

Click the menu bar icon to open the edge overlay: click an edge to add an app.
Right-click the icon for setup status, login start and quit. The UI is in English; switch to German via right-click → Language.

## Before you install

EdgeDrawer is a personal tool, shared as is (MIT). Two things you should know:

**It relies on a private macOS API.** To keep a separate drawer state per
Space (Desktop), EdgeDrawer has to know which Space is active. macOS offers no
public way to ask, so it uses `CGSGetActiveSpace`, an undocumented system call
that many window tools depend on. Apple can change or remove it in any macOS
update, without notice. If that happens, drawers may stop opening or mix up
Spaces. Your files and windows are safe: EdgeDrawer only moves and hides
windows, it never closes them. Quit it and everything stays where it is, then
check the issues for a fix.

**It is tested on one setup.** It is used daily on one Mac: macOS 26, a single
display, Raycast hotkeys. Other setups (Stage Manager, many Spaces, apps that
manage their own windows, macOS 14 and 15, Intel Macs) have seen little or no testing.
Expect rough edges there. There is no support promise, but issues are welcome,
ideally with the debug log (see below).

## Requirements

- macOS 14 or later, Apple silicon or Intel (tested only on macOS 26 with Apple silicon, reports from other systems welcome), single display
- System Settings → Desktop & Dock → Mission Control: turn off "When
  switching to an application, switch to a Space with open windows for the
  application" (the right-click menu shows whether it is off)
- Every edge app except Finder needs Dock → right-click its icon → Options →
  Assign to All Desktops, otherwise its window stays on the Desktop it was
  opened on and the drawer is empty everywhere else (the right-click menu lists
  the apps still missing it). While its drawer is open, that window is visible on every
  Desktop, also while swiping between them.
- A toggle shortcut per app: set it on the app's tile in the overlay, or use
  e.g. a Raycast hotkey that activates / hides the app.

## Install

1. Download the release zip and drag `EdgeDrawer.app` to `/Applications`
   (the login item is tied to that path).
2. Launch it; the menu opens. Click "Grant Accessibility
   access …". The app restarts itself afterwards.
3. On the first `⌘N` in Finder, allow Automation access to Finder.

**Updates:** at launch and once a day EdgeDrawer asks GitHub for the latest
release. If there is a newer one, a dot appears next to the menu bar icon and
the right-click menu links to it. Nothing is downloaded or sent besides that
request. Turn it off with
`defaults write de.heydt.edgedrawer noUpdateCheck -bool true`.

## Permissions

- Accessibility: to move and resize windows.
- Global hotkeys (Carbon, no event tap): your per-app shortcuts, plus `⌘N`
  only while Finder is frontmost at an edge; every other key passes through.
- Listen-only event tap, only while you record a shortcut: it detects key
  combos already taken by another app (e.g. Raycast). Nothing is stored or
  logged, and the tap is removed when recording ends. macOS may ask for Input
  Monitoring; without it, recording still works, only the "taken" hint is
  missing.
- Apple Events to Finder: to open a window in the current folder.
- Network: only the daily update check to GitHub (see Install), no telemetry.
- Uses the private call `CGSGetActiveSpace` (see "Before you install").

## Uninstall

1. Right-click the menu bar icon → turn off "Launch at Login", then quit.
2. Delete `EdgeDrawer.app`.
3. System Settings → Privacy & Security → Accessibility (and Automation):
   remove EdgeDrawer.
4. `defaults delete de.heydt.edgedrawer` removes edges, sizes and shortcuts.

## Build from source

```sh
./build.sh                            # ad hoc signed without a Developer ID
EdgeDrawer.app/Contents/MacOS/EdgeDrawer --test   # self-check
```

Ad hoc builds lose the Accessibility grant on every rebuild. `./build.sh
release` needs a Developer ID and a notarytool keychain profile named
`notarytool-profile`; it writes `dist/EdgeDrawer.zip` and uploads it as a draft release `v<version>` via `gh` (fixed name: the website downloads `releases/latest/download/EdgeDrawer.zip`).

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
