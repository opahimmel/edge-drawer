// Edge Drawer — belegte App aktiv → Schubfach an ihrer Kante, aktives Fenster macht Platz; App hidden → zurück.
import AppKit
import ApplicationServices
import Carbon.HIToolbox
import ServiceManagement
import os

/// Messpunkte für Instruments (Points of Interest): Aktivierung → Schubfach steht, Hide → zurück. Ohne laufende Aufnahme praktisch gratis.
let sp = OSSignposter(subsystem: "de.heydt.edgedrawer", category: .pointsOfInterest)

@_silgen_name("CGSMainConnectionID") func CGSMainConnectionID() -> Int32
@_silgen_name("CGSGetActiveSpace") func CGSGetActiveSpace(_ cid: Int32) -> UInt64

let finderID = "com.apple.finder"
let minSize: CGFloat = 300 // ponytail: Mindestbreite/-höhe gestauchter Fenster, fix

/// UI-Sprache: Standard Englisch, per Rechtsklick-Menü → Language auf Deutsch umstellbar.
func tr(_ de: String, _ en: String) -> String { UserDefaults.standard.string(forKey: "lang") == "de" ? de : en }

enum Edge: String, CaseIterable {
    case left, right, top
    var title: String { [tr("Links", "Left"), tr("Rechts", "Right"), tr("Oben", "Top")][Edge.allCases.firstIndex(of: self)!] }
    var vertical: Bool { self == .left || self == .right } // Schubfach als Spalte (sonst Streifen)
}

/// Kante → Bundle-IDs in Stapel-Reihenfolge. Ohne gespeicherten Eintrag: Finder links.
var assignments: [String: [String]] {
    get {
        guard let d = UserDefaults.standard.dictionary(forKey: "edges") else { return [Edge.left.rawValue: [finderID]] }
        return d.compactMapValues { $0 as? [String] }
    }
    set { UserDefaults.standard.set(newValue, forKey: "edges") }
}

func edgeOf(_ id: String?) -> Edge? {
    guard let id, let k = assignments.first(where: { $0.value.contains(id) })?.key else { return nil }
    return Edge(rawValue: k)
}

/// Gemerkte Breite (links/rechts) bzw. Höhe (oben) pro Kante.
func storedSize(_ e: Edge) -> CGFloat {
    let v = UserDefaults.standard.double(forKey: "size.\(e.rawValue)")
    return CGFloat(v > 0 ? v : e.vertical ? 420 : 300)
}

/// Offenes Schubfach eines Space: eine Kante, darin die offenen Apps mit ihren Fenstern.
final class Drawer {
    let edge: Edge
    var size: CGFloat
    var slots: [(pid: pid_t, wins: [AXUIElement])] = [] // gemerkt: AX listet versteckte Fenster nicht mehr
    var squeezed: [(win: AXUIElement, orig: CGRect, set: CGRect)] = []
    let size0: CGFloat // Größe beim Auf, für KORR breite
    var across = false // Fenster quer zur Kante (links/rechts: nebeneinander, oben: untereinander), per Ziehen umgeschaltet
    init(_ e: Edge) { edge = e; size = storedSize(e); size0 = size }
    var wins: [AXUIElement] { slots.flatMap(\.wins) }
}
var drawers: [UInt64: Drawer] = [:] // Eintrag vorhanden = Schubfach auf diesem Space offen
var acrossSpaces: Set<UInt64> = [] // ponytail: Anordnung pro Space nur im Speicher, nach Neustart wieder Standard
var lastPid = NSWorkspace.shared.frontmostApplication?.processIdentifier
// @xp:drawer:auto-focus — kurz nach Verstecken/Schließen holt macOS die vorige App nach vorn – meist eine geparkte Kanten-App.
var lastGone = Date.distantPast
var lastGonePid: pid_t? // die gerade versteckte App holt macOS nie selbst zurück → ihr Holen ist immer der User (#13)
let autoFocusWindow = 0.5 // ponytail: fester Wert; gewolltes Holen einer Kanten-App so kurz danach wird ignoriert
let hideLag = 0.04 // didHide kommt bei Raycast-Verstecken teils erst nach dem didActivate der nächsten App
// Korrektur-Zähler (DIAGNOSE.md, Etappe 2): dlog("KORR <art>") – wiederauf, geschluckt, leer, verschoben, restore-fehler, breite
var lastClose: (edge: Edge, at: Date)?
var swallowed: (id: String, at: Date)?

// MARK: Geometrie (pur, getestet in --test)

/// Sichtfläche (ohne Menüleiste/Dock) in AX-Koordinaten (Origin oben links). `primary`/`visible` in NSScreen-Koordinaten (Origin unten links).
func axVisible(primary: CGRect, visible: CGRect) -> CGRect {
    CGRect(x: visible.minX, y: primary.height - visible.maxY, width: visible.width, height: visible.height)
}

/// Schubfach-Fläche in AX-Koordinaten.
func drawerRect(_ e: Edge, primary: CGRect, visible: CGRect, size t: CGFloat) -> CGRect {
    let v = axVisible(primary: primary, visible: visible)
    return switch e {
    case .left: CGRect(x: v.minX, y: v.minY, width: t, height: v.height)
    case .right: CGRect(x: v.maxX - t, y: v.minY, width: t, height: v.height)
    case .top: CGRect(x: v.minX, y: v.minY, width: v.width, height: t)
    }
}

/// Fläche in n gleiche Fächer: Spalte untereinander, Streifen nebeneinander.
func slotRects(_ r: CGRect, vertical: Bool, _ n: Int) -> [CGRect] {
    (0..<n).map { i in
        let k = CGFloat(i), c = CGFloat(n)
        return vertical ? CGRect(x: r.minX, y: r.minY + r.height / c * k, width: r.width, height: r.height / c)
                        : CGRect(x: r.minX + r.width / c * k, y: r.minY, width: r.width / c, height: r.height)
    }
}

/// Schubfach-Fenster um (dx, dy) neben seinem Fach losgelassen → neue Anordnung quer zur Kante? nil = zu kurz gezogen, zurückschnappen.
func dropAcross(_ e: Edge, dx: CGFloat, dy: CGFloat) -> Bool? {
    max(abs(dx), abs(dy)) < 40 ? nil : (abs(dx) > abs(dy)) == e.vertical
}

/// Summe der Abweichungen von Ursprung und Größe in px.
func off(_ a: CGRect, _ b: CGRect) -> CGFloat { abs(a.minX - b.minX) + abs(a.minY - b.minY) + abs(a.width - b.width) + abs(a.height - b.height) }

/// `r` verschoben, bis er in `v` liegt; breiter/höher als `v` → an dessen minX/minY.
func clamped(_ r: CGRect, into v: CGRect) -> CGRect {
    CGRect(x: r.width > v.width ? v.minX : min(max(r.minX, v.minX), v.maxX - r.width),
           y: r.height > v.height ? v.minY : min(max(r.minY, v.minY), v.maxY - r.height), width: r.width, height: r.height)
}

/// Neuer Frame für ein Fenster, das über die Schubfach-Linie `l` ragt; nil = kollidiert nicht.
/// Nur wenn es die Schubfach-Fläche `a` schneidet – sonst liegt es z. B. auf einem Monitor links vom Hauptschirm.
func squeezedFrame(_ f: CGRect, from e: Edge, line l: CGFloat, area a: CGRect) -> CGRect? {
    guard f.intersects(a) else { return nil }
    var r = f
    switch e {
    case .left: guard f.minX < l else { return nil }; r.origin.x = l; r.size.width = max(f.maxX - l, minSize)
    case .right: guard f.maxX > l else { return nil }; r.size.width = max(l - f.minX, minSize); r.origin.x = l - r.width
    case .top: guard f.minY < l else { return nil }; r.origin.y = l; r.size.height = max(f.maxY - l, minSize)
    }
    return r
}

// MARK: AX

func attr(_ e: AXUIElement, _ name: String) -> CFTypeRef? {
    var v: CFTypeRef?
    return AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success ? v : nil
}

func frame(_ w: AXUIElement) -> CGRect? {
    guard let pv = attr(w, kAXPositionAttribute), let sv = attr(w, kAXSizeAttribute),
          CFGetTypeID(pv) == AXValueGetTypeID(), CFGetTypeID(sv) == AXValueGetTypeID() else { return nil }
    var p = CGPoint.zero, s = CGSize.zero
    AXValueGetValue(pv as! AXValue, .cgPoint, &p)
    AXValueGetValue(sv as! AXValue, .cgSize, &s)
    return CGRect(origin: p, size: s)
}

@discardableResult func setPosition(_ w: AXUIElement, _ p: CGPoint) -> AXError {
    var p = p
    return AXUIElementSetAttributeValue(w, kAXPositionAttribute as CFString, AXValueCreate(.cgPoint, &p)!)
}

func setFrame(_ w: AXUIElement, _ r: CGRect) {
    // @xp:ax:enhanced-ui — AXEnhancedUserInterface an (Zen/Firefox) → Größe kommt verzögert oder gar nicht, Gestauchte bleiben schmal. Kurz aus, wie Rectangle.
    var pid: pid_t = 0
    AXUIElementGetPid(w, &pid)
    let app = AXUIElementCreateApplication(pid), eui = "AXEnhancedUserInterface" as CFString
    let on = attr(app, eui as String) as? Bool == true
    if on { AXUIElementSetAttributeValue(app, eui, kCFBooleanFalse) }
    defer { if on { AXUIElementSetAttributeValue(app, eui, kCFBooleanTrue) } }
    var s = r.size
    setPosition(w, r.origin) // pos → size → pos, sonst clampt macOS an Bildschirmrändern
    AXUIElementSetAttributeValue(w, kAXSizeAttribute as CFString, AXValueCreate(.cgSize, &s)!)
    setPosition(w, r.origin)
}

var finderApp: NSRunningApplication? { NSRunningApplication.runningApplications(withBundleIdentifier: finderID).first }

/// AX liefert nur Fenster des aktuellen Space → pro-Space-Verhalten gratis.
func windows(_ pid: pid_t) -> [AXUIElement] {
    guard let v = attr(AXUIElementCreateApplication(pid), kAXWindowsAttribute) else { return [] }
    // ponytail: Info-/Kopierfenster nicht gesondert gefiltert (Schritt 2)
    return (v as? [AXUIElement] ?? []).filter {
        attr($0, kAXSubroleAttribute) as? String == kAXStandardWindowSubrole && attr($0, kAXMinimizedAttribute) as? Bool != true
    }
}

func space() -> UInt64 { CGSGetActiveSpace(CGSMainConnectionID()) }
var primary: NSScreen { NSScreen.screens[0] } // ponytail: nur Hauptdisplay, Multi-Display = Spec Punkt 10

// MARK: Schubfach

/// Innere Kante der Schubfach-Fenster (wie sie wirklich liegen, Apps können Mindestgrößen erzwingen).
func line(_ d: Drawer) -> CGFloat? {
    let fs = d.wins.compactMap(frame)
    return switch d.edge {
    case .left: fs.map(\.maxX).max()
    case .right: fs.map(\.minX).min()
    case .top: fs.map(\.maxY).max()
    }
}

func squeeze(_ pid: pid_t, into d: Drawer) {
    guard let v = attr(AXUIElementCreateApplication(pid), kAXFocusedWindowAttribute), CFGetTypeID(v) == AXUIElementGetTypeID() else { return }
    let win = v as! AXUIElement // nach Typprüfung sicher
    // Schon gestaucht (z. B. beim Zu) → raus, bevor line() die Schubfach-Fenster per AX abfragt (~30 ms).
    guard !d.squeezed.contains(where: { CFEqual($0.0, win) }) else { return }
    // Fokussiertes Fenster kann auf einem anderen Space liegen (App aktiviert ohne Space-Wechsel) → nicht stauchen, dieses Schubfach setzt es sonst nie zurück.
    guard windows(pid).contains(where: { CFEqual($0, win) }) else { return dlog("squeeze: pid=\(pid) Fenster nicht auf Space \(space()) → nicht gestaucht") }
    guard let l = line(d), let f = frame(win),
          let n = squeezedFrame(f, from: d.edge, line: l, area: drawerRect(d.edge, primary: primary.frame, visible: primary.visibleFrame, size: d.size)) else { return }
    dlog("squeeze: pid=\(pid) space=\(space()) \(f) → \(n)")
    d.squeezed.append((win, f, place(win, n)))
}

/// Gestauchtes Fenster setzen. Verweigert die App die Größe (Mindestbreite) und ragt es aus der Sichtfläche → hineinschieben.
/// Liefert den Frame, wie es wirklich liegt.
func place(_ w: AXUIElement, _ r: CGRect) -> CGRect {
    setFrame(w, r)
    guard let g = frame(w) else { return r }
    let c = clamped(g, into: axVisible(primary: primary.frame, visible: primary.visibleFrame))
    if off(c, g) > 1 { dlog("place: ragt raus \(g) → \(c)"); setPosition(w, c.origin) }
    return c
}

/// Fenster in die Fächer legen (außer `skip`, das der User gerade zieht); gestauchte Fenster folgen der Linie.
func layout(_ d: Drawer, skip: AXUIElement? = nil) {
    let wins = d.wins
    let area = drawerRect(d.edge, primary: primary.frame, visible: primary.visibleFrame, size: d.size)
    let rects = slotRects(area, vertical: d.edge.vertical != d.across, wins.count)
    for (w, r) in zip(wins, rects) where skip.map({ !CFEqual($0, w) }) ?? true {
        if let f = frame(w), off(f, r) < 2 { continue } // Resize-Echo stoppen
        setFrame(w, r)
    }
    guard let l = line(d) else { return }
    for i in d.squeezed.indices { // Linie vor dem Original → Original zurück
        let s = d.squeezed[i]
        if let n = squeezedFrame(s.orig, from: d.edge, line: l, area: area) { d.squeezed[i].set = place(s.win, n) }
        else { d.squeezed[i].set = s.orig; setFrame(s.win, s.orig) } // Original nicht in die Sichtfläche schieben
    }
}

/// Schubfach-Fenster gezogen → neue Größe der Kante, übrige Fenster und gestauchte folgen live.
func resized(_ w: AXUIElement) {
    guard let d = drawers[space()], d.wins.contains(where: { CFEqual($0, w) }), let f = frame(w) else { return }
    let t = (d.edge.vertical ? f.width : f.height) * (d.across ? CGFloat(d.wins.count) : 1) // quer: Fächer teilen sich die Tiefe
    guard abs(t - d.size) >= 1 else { return }
    d.size = t
    layout(d, skip: w)
}

/// Schubfach-Fenster wird gezogen → nach dem Loslassen einsortieren. Eigene setFrame-Bewegungen kommen ohne gedrückte Maus.
var dropPending = false
func moved(_ w: AXUIElement) {
    guard NSEvent.pressedMouseButtons & 1 != 0, !dropPending, drawers[space()]?.wins.contains(where: { CFEqual($0, w) }) == true else { return }
    dropPending = true
    awaitDrop(w)
}

func awaitDrop(_ w: AXUIElement) {
    if NSEvent.pressedMouseButtons & 1 != 0 { return DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { awaitDrop(w) } }
    dropPending = false
    guard let d = drawers[space()], let k = d.wins.firstIndex(where: { CFEqual($0, w) }), let i = d.slots.firstIndex(where: { $0.wins.contains { CFEqual($0, w) } }),
          let f = frame(w) else { return }
    let r = slotRects(drawerRect(d.edge, primary: primary.frame, visible: primary.visibleFrame, size: d.size), vertical: d.edge.vertical != d.across, d.wins.count)[k]
    guard abs(f.width - r.width) < 2, abs(f.height - r.height) < 2 else { return } // Größe geändert = Resize, das macht resized()
    if let a = dropAcross(d.edge, dx: f.midX - r.midX, dy: f.midY - r.midY) {
        d.across = a
        if a { acrossSpaces.insert(space()) } else { acrossSpaces.remove(space()) }
        // Reihenfolge innerhalb der App nach Ablageort; ponytail: open() holt die Fenster neu, dann gilt wieder die AX-Reihenfolge
        let col = d.edge.vertical == a
        let pos = { (x: AXUIElement) -> CGFloat in let g = CFEqual(x, w) ? f : frame(x) ?? .zero; return col ? g.midX : g.midY }
        d.slots[i].wins = d.slots[i].wins.enumerated().sorted { (pos($0.element), $0.offset) < (pos($1.element), $1.offset) }.map(\.element)
        dlog("drop: across=\(a)")
    }
    layout(d)
}

/// Fenster geschlossen → übrige füllen neu; letztes Fenster der App zu → App verstecken.
func windowClosed(_ pid: pid_t) {
    guard let d = drawers[space()], let i = d.slots.firstIndex(where: { $0.pid == pid }) else { return }
    let rest = windows(pid)
    dlog("windowClosed: pid=\(pid) rest=\(rest.count)")
    // Verstecken statt nur schließen: sonst bliebe die App fensterlos vorn und Raycast-Toggle würde erst „verstecken“.
    // didHide → hidden() räumt auf wie beim normalen Zu.
    if rest.isEmpty { (lastGone, lastGonePid) = (Date(), pid); NSRunningApplication(processIdentifier: pid)?.hide() } else { d.slots[i].wins = rest; layout(d) }
}

var observers: [pid_t: AXObserver] = [:] // beendete Apps räumt terminated() ab

/// Frisch gestartete App nimmt WindowCreated teils noch nicht an → alle 0,25 s neu, höchstens 8 Mal (`retry` zählt mit).
func observe(_ pid: pid_t, _ wins: [AXUIElement], retry: Int = 0) {
    let ref = UnsafeMutableRawPointer(bitPattern: Int(pid)) // pid als refcon, Callback ist ein C-Zeiger ohne Captures
    if observers[pid] == nil {
        var o: AXObserver?
        guard AXObserverCreate(pid, { _, el, n, ref in
            let pid = pid_t(Int(bitPattern: ref))
            switch n as String {
            case kAXUIElementDestroyedNotification: windowClosed(pid)
            // Fenster entsteht erst nach der Aktivierung (App ohne Fenster reaktiviert) → jetzt einrasten
            case kAXWindowCreatedNotification:
                if let a = NSWorkspace.shared.frontmostApplication, a.processIdentifier == pid, let e = edgeOf(a.bundleIdentifier) { open(a, at: e) }
            case kAXMovedNotification: moved(el)
            default: resized(el)
            }
        }, &o) == .success, let o else { return }
        let r = AXObserverAddNotification(o, AXUIElementCreateApplication(pid), kAXWindowCreatedNotification as CFString, ref)
        guard r == .success || r == .notificationAlreadyRegistered else {
            dlog("observe: WindowCreated pid=\(pid) fehlgeschlagen (\(r.rawValue)) Versuch \(retry + 1)")
            if retry < 8 { DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { observe(pid, wins, retry: retry + 1) } }
            return
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(o), .defaultMode)
        observers[pid] = o
        // Nachgeholt: App inzwischen vorn mit Fenstern, aber nicht im Schubfach → das verpasste Einrasten jetzt
        if retry > 0, let a = NSWorkspace.shared.frontmostApplication, a.processIdentifier == pid, let e = edgeOf(a.bundleIdentifier),
           drawers[space()]?.slots.contains(where: { $0.pid == pid }) != true, !windows(pid).isEmpty { return open(a, at: e) }
    }
    for w in wins { // doppelt registrieren = harmloser Fehler
        AXObserverAddNotification(observers[pid]!, w, kAXResizedNotification as CFString, ref)
        AXObserverAddNotification(observers[pid]!, w, kAXMovedNotification as CFString, ref)
        AXObserverAddNotification(observers[pid]!, w, kAXUIElementDestroyedNotification as CFString, ref)
    }
}

/// App `a` ins Schubfach an Kante `e` (dient auch als Relayout). Andere Kante offen → die schließt zuerst.
func open(_ a: NSRunningApplication, at e: Edge) {
    let st = sp.beginInterval("open()", id: sp.makeSignpostID())
    defer { sp.endInterval("open()", st) }
    let s = space(), pid = a.processIdentifier
    if let d = drawers[s], d.edge != e { close(d) } // immer nur eine Kante offen
    let wins = windows(pid)
    dlog("open: \(a.bundleIdentifier ?? "?") edge=\(e.rawValue) trusted=\(AXIsProcessTrusted()) wins=\(wins.count) space=\(s) lastPid=\(lastPid ?? -1)")
    observe(pid, wins) // auch bei 0 Fenstern: WindowCreated-Beobachter muss stehen
    guard !wins.isEmpty else { // ponytail: leerer Space → nichts, siehe xp drawer:empty-space
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { // kein WindowCreated-open in 1 s → User sah nichts
            if drawers[s]?.slots.contains(where: { $0.pid == pid }) != true { dlog("KORR leer \(a.bundleIdentifier ?? "?")") }
        }
        return
    }
    if drawers[s] == nil, let c = lastClose, c.edge == e, Date().timeIntervalSince(c.at) < 2 { dlog("KORR wiederauf edge=\(e.rawValue)") }
    let d = drawers[s] ?? Drawer(e)
    if drawers[s] == nil { d.across = acrossSpaces.contains(s) }
    drawers[s] = d
    // @xp:drawer:all-spaces-window — Fenster auf „Allen Schreibtischen“ (Notizen) gehört nur in ein Schubfach: aus denen anderer Spaces raus,
    // sonst bleibt dort die Kante offen, das Fenster wird hier geparkt und das Gestauchte dort nie zurückgesetzt.
    for o in drawers.values where o !== d {
        let n = o.wins.count
        for i in o.slots.indices { o.slots[i].wins.removeAll { w in wins.contains { CFEqual($0, w) } } }
        o.slots.removeAll { $0.wins.isEmpty }
        if o.wins.count < n { dlog("open: \(n - o.wins.count) Fenster aus Schubfach anderer Space übernommen, rest=\(o.slots.count)") }
        if o.slots.isEmpty, n > 0 { close(o) }
    }
    d.slots.removeAll { $0.pid == pid }
    d.slots.append((pid, wins))
    let order = assignments[e.rawValue] ?? []
    let ids = Dictionary(uniqueKeysWithValues: d.slots.map { ($0.pid, NSRunningApplication(processIdentifier: $0.pid)?.bundleIdentifier) })
    d.slots.sort { (ids[$0.pid].flatMap { order.firstIndex(of: $0 ?? "") } ?? .max) < (ids[$1.pid].flatMap { order.firstIndex(of: $0 ?? "") } ?? .max) }
    layout(d)
    if let p = lastPid { squeeze(p, into: d) }
}

/// Fenster offscreen parken. App nur sichtbar lassen, wenn sie auf einem anderen Space im offenen Schubfach liegt
/// (Hide wirkt auf allen Spaces) – sonst echt verstecken: geparkte Fenster holt macOS beim Space-Wechsel zurück auf den Schirm.
func park(_ wins: [AXUIElement], unhide a: NSRunningApplication?) {
    guard let a, drawers.values.contains(where: { $0.slots.contains { $0.pid == a.processIdentifier } }) else {
        dlog("park: hide \(a?.bundleIdentifier ?? "?")")
        _ = a?.hide(); return
    }
    let p = primary.frame
    let corner = CGPoint(x: p.maxX - 1, y: p.height - 1) // AeroSpace-Trick: Ecke unten rechts
    for w in wins { setPosition(w, corner) }
    a.unhide()
    for w in wins { setPosition(w, corner) } // falls Parken im versteckten Zustand nicht griff
}

/// Ganze Kante zu: gestauchte Fenster zurück, alle Schubfach-Fenster parken, Größe merken.
func close(_ d: Drawer) {
    let st = sp.beginInterval("close()", id: sp.makeSignpostID())
    defer { sp.endInterval("close()", st) }
    dlog("close: edge=\(d.edge.rawValue) apps=\(d.slots.count)")
    drawers = drawers.filter { $0.value !== d }
    lastClose = (d.edge, Date())
    for (w, f, n) in d.squeezed {
        if debug, let g = frame(w), off(g, n) > 2 { dlog("KORR verschoben \(n) → \(g)") } // User hat das gestauchte Fenster bewegt
        setFrame(w, f)
        if debug, let g = frame(w), off(g, f) > 2 { dlog("KORR restore-fehler \(f) → \(g)") }
    }
    if abs(d.size - d.size0) >= 1 { dlog("KORR breite edge=\(d.edge.rawValue) \(Int(d.size0)) → \(Int(d.size))") }
    for s in d.slots { park(s.wins, unhide: NSRunningApplication(processIdentifier: s.pid)) }
    UserDefaults.standard.set(Double(d.size), forKey: "size.\(d.edge.rawValue)")
}

/// App versteckt → aus dem Schubfach; letzte App raus → Kante zu.
/// Nicht hier, aber auf einem anderen Space im offenen Schubfach → wieder sichtbar: Hide wirkt global, dort bleibt es offen (wie park()).
func hidden(_ a: NSRunningApplication) {
    let pid = a.processIdentifier
    guard let d = drawers[space()], let i = d.slots.firstIndex(where: { $0.pid == pid }) else {
        if drawers.values.contains(where: { $0.slots.contains { $0.pid == pid } }) { dlog("hidden: \(a.bundleIdentifier ?? "?") anderer Space → unhide"); a.unhide() }
        return
    }
    if d.slots.count == 1 { return close(d) }
    park(d.slots.remove(at: i).wins, unhide: a)
    dlog("hidden: \(a.bundleIdentifier ?? "?") rest=\(d.slots.count)")
    layout(d)
}

/// App beendet (⌘Q, Absturz, Finder-Neustart) → kein didHide. Slot auf allen Spaces raus, sonst bleibt er tot und die Kante schließt nie.
func terminated(_ pid: pid_t) {
    if let o = observers.removeValue(forKey: pid) { CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(o), .defaultMode) }
    for d in drawers.values where d.slots.contains(where: { $0.pid == pid }) {
        d.slots.removeAll { $0.pid == pid }
        dlog("terminated: pid=\(pid) rest=\(d.slots.count)")
        if d.slots.isEmpty { close(d) } else { layout(d) }
    }
}

// MARK: ⌘N

/// ⌘N als Carbon-Hotkey, nur solange Finder an einer Kante vorn ist (⌘⇧N = neuer Ordner bleibt bei Finder).
/// Kein Event-Tap: der hielte jede Taste systemweit an unserem Main-Thread fest, eine hängende App = Tastatur-Lag.
var cmdNRef: EventHotKeyRef?
let cmdNID: UInt32 = 0xFFFF // außerhalb der hotIDs-Indizes
func cmdN(_ on: Bool) {
    guard on != (cmdNRef != nil) else { return }
    if let r = cmdNRef { UnregisterEventHotKey(r); cmdNRef = nil; return }
    RegisterEventHotKey(45, UInt32(cmdKey), EventHotKeyID(signature: 0x45445257, id: cmdNID), GetEventDispatcherTarget(), 0, &cmdNRef) // 45 = kVK_ANSI_N
}

/// Synthetisches ⌘N an die vordere App. Echte ⌘-Down/Up nötig, nur Flags reicht Finder nicht (xp drawer:cmd-n). 55 = ⌘, 45 = N
func pressCmdN() {
    let src = CGEventSource(stateID: .hidSystemState)
    for (key, down) in [(55, true), (45, true), (45, false), (55, false)] as [(CGKeyCode, Bool)] {
        let ev = CGEvent(keyboardEventSource: src, virtualKey: key, keyDown: down)
        ev?.flags = key == 55 && !down ? [] : .maskCommand
        ev?.post(tap: .cghidEventTap)
    }
}

/// Neues Finder-Fenster im Ordner des vorderen Fensters, danach in die Spalte einsortieren.
/// osascript als eigener Prozess: blockiert den Main-Thread nicht. Ohne Finder-Fenster → neues am Standardort, wie Finders eigenes ⌘N.
func newFinderWindow() {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    p.arguments = ["-e", """
        tell application "Finder"
            try
                make new Finder window to (target of front Finder window)
            on error
                make new Finder window
            end try
        end tell
        """]
    // ponytail: feste Wartezeit, bis AX das neue Fenster listet; kAXWindowCreated (Schritt 2), falls das wackelt
    p.terminationHandler = { p in
        DispatchQueue.main.async {
            dlog("cmdN status=\(p.terminationStatus)")
            // Automation abgelehnt → Finders eigenes ⌘N (Standardort). Hotkey kurz weg, sonst schluckt er das synthetische ⌘N.
            if p.terminationStatus != 0, NSWorkspace.shared.frontmostApplication?.bundleIdentifier == finderID {
                dlog("cmdN: osascript gescheitert → synthetisches ⌘N")
                cmdN(false)
                pressCmdN()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                    cmdN(NSWorkspace.shared.frontmostApplication?.bundleIdentifier == finderID && edgeOf(finderID) != nil)
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                if let f = finderApp, let e = edgeOf(finderID) { open(f, at: e) }
            }
        }
    }
    do { try p.run() } catch { dlog("cmdN: \(error)") }
}

// Debug-Log nach ~/Library/Logs/EdgeDrawer.log, aktivieren: defaults write de.heydt.edgedrawer debug -bool true
var debug: Bool { UserDefaults.standard.bool(forKey: "debug") }
func dlog(_ m: String) {
    guard debug else { return }
    let path = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/EdgeDrawer.log").path
    let line = "\(Date.ISO8601FormatStyle(includingFractionalSeconds: true).format(Date())) \(m)\n"
    if let h = FileHandle(forWritingAtPath: path) { h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); h.closeFile() }
    else { try? line.write(toFile: path, atomically: false, encoding: .utf8) }
}

// MARK: Kurzbefehle (wie Raycast: Carbon-Hotkeys, Tastenname aus dem aktuellen Layout)

/// Bundle-ID → [keyCode, Carbon-Modifier]. Pro App, nicht pro Kante.
var hotkeys: [String: [Int]] {
    get { UserDefaults.standard.dictionary(forKey: "hotkeys") as? [String: [Int]] ?? [:] }
    set { UserDefaults.standard.set(newValue, forKey: "hotkeys") }
}
var hotRefs: [EventHotKeyRef] = []
var hotIDs: [String] = [] // Index = EventHotKeyID.id
var hotFailed: Set<String> = [] // Kombi schon von anderer App belegt

func registerHotkeys(_ on: Bool = true) {
    hotRefs.forEach { UnregisterEventHotKey($0) }
    (hotRefs, hotIDs, hotFailed) = ([], [], [])
    guard on else { return }
    for (id, k) in hotkeys where k.count == 2 {
        var ref: EventHotKeyRef?
        let st = RegisterEventHotKey(UInt32(k[0]), UInt32(k[1]), EventHotKeyID(signature: 0x45445257, id: UInt32(hotIDs.count)), GetEventDispatcherTarget(), 0, &ref)
        if st == noErr, let ref { hotRefs.append(ref); hotIDs.append(id) } else { hotFailed.insert(id); dlog("hotkey: \(id) \(st)") }
    }
}

/// Vorn → verstecken, sonst holen (startet bzw. öffnet ein Fenster wie Dock-Klick). Schubfach macht die Engine über didActivate/didHide.
func toggleApp(_ id: String) {
    dlog("hotkey: \(id)")
    sp.emitEvent("Kurzbefehl", "\(id, privacy: .public)")
    if let a = NSWorkspace.shared.frontmostApplication, a.bundleIdentifier == id { a.hide(); return }
    guard let u = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else { return }
    NSWorkspace.shared.openApplication(at: u, configuration: NSWorkspace.OpenConfiguration())
}

func carbonMods(_ f: NSEvent.ModifierFlags) -> Int {
    (f.contains(.control) ? controlKey : 0) | (f.contains(.option) ? optionKey : 0) | (f.contains(.shift) ? shiftKey : 0) | (f.contains(.command) ? cmdKey : 0)
}

/// Taste, wie sie im aktuellen Layout beschriftet ist (QWERTZ: keyCode 6 = „Y“).
func keyName(_ code: Int) -> String {
    let special = [36: "↩", 48: "⇥", 49: "Space", 51: "⌫", 117: "⌦", 123: "←", 124: "→", 125: "↓", 126: "↑", 116: "⇞", 121: "⇟", 115: "↖", 119: "↘",
                   122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6", 98: "F7", 100: "F8", 101: "F9", 109: "F10", 103: "F11", 111: "F12"]
    if let s = special[code] { return s }
    guard let src = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
          let p = TISGetInputSourceProperty(src, kTISPropertyUnicodeKeyLayoutData) else { return "#\(code)" }
    let layout = UnsafeRawPointer(CFDataGetBytePtr(Unmanaged<CFData>.fromOpaque(p).takeUnretainedValue())).assumingMemoryBound(to: UCKeyboardLayout.self)
    var dead: UInt32 = 0, n = 0, c = [UniChar](repeating: 0, count: 4)
    UCKeyTranslate(layout, UInt16(code), UInt16(kUCKeyActionDisplay), 0, UInt32(LMGetKbdType()), OptionBits(kUCKeyTranslateNoDeadKeysBit), &dead, 4, &n, &c)
    return String(utf16CodeUnits: c, count: n).uppercased()
}

/// Anzeige in Apple-Reihenfolge ⌃⌥⇧⌘, dann Taste.
func hotkeyLabel(_ k: [Int]) -> String {
    zip([controlKey, optionKey, shiftKey, cmdKey], ["⌃", "⌥", "⇧", "⌘"]).map { k[1] & $0 != 0 ? $1 : "" }.joined() + " " + keyName(k[0])
}

// MARK: Kanten belegen (Overlay)

struct AppEntry { let name: String, id: String, url: URL }

func installedApps() -> [AppEntry] {
    let fm = FileManager.default
    let dirs = ["/Applications", "/Applications/Utilities", "/System/Applications", "/System/Applications/Utilities", NSHomeDirectory() + "/Applications"]
    let urls = dirs.flatMap { (try? fm.contentsOfDirectory(at: URL(fileURLWithPath: $0), includingPropertiesForKeys: nil)) ?? [] }
        .filter { $0.pathExtension == "app" } + [URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app")]
    var seen = Set<String>()
    return urls.compactMap { u in
        guard let id = Bundle(url: u)?.bundleIdentifier, seen.insert(id).inserted else { return nil }
        let n = fm.displayName(atPath: u.path)
        return AppEntry(name: n.hasSuffix(".app") ? String(n.dropLast(4)) : n, id: id, url: u)
    }
}

/// Treffer-Reihenfolge: Namensanfang vor Wortanfang vor irgendwo, dann alphabetisch. Leere Suche = alle.
func rank(_ query: String, _ names: [String]) -> [Int] {
    let q = query.lowercased()
    func score(_ n: String) -> Int? { q.isEmpty || n.hasPrefix(q) ? 0 : n.contains(" " + q) ? 1 : n.contains(q) ? 2 : nil }
    return names.indices.compactMap { i in score(names[i].lowercased()).map { ($0, names[i].lowercased(), i) } }
        .sorted { ($0.0, $0.1) < ($1.0, $1.1) }.map(\.2)
}

final class OverlayWindow: NSWindow {
    var onEscape: () -> Void = {}
    override var canBecomeKey: Bool { true }
    override func keyDown(with e: NSEvent) {
        switch e.keyCode {
        case 53: onEscape()
        case 48: if e.modifierFlags.contains(.shift) { selectPreviousKeyView(nil) } else { selectNextKeyView(nil) } // Tab durch die Buttons
        default: super.keyDown(with: e)
        }
    }
}

/// Klickfläche; `grabsChildren` = Klicks auf Icons/Labels zählen als Klick auf die Fläche.
/// Mit `label` ist sie ein Accessibility-Button (VoiceOver, Tab-fokussierbar, Space/Return klickt); ohne bleibt sie stumme Fläche.
final class Hit: NSView {
    var onClick: () -> Void = {}
    var grabsChildren = true
    var label: String?
    override var acceptsFirstResponder: Bool { label != nil }
    override var canBecomeKeyView: Bool { label != nil }
    override var focusRingMaskBounds: NSRect { bounds }
    override func drawFocusRingMask() { NSBezierPath(roundedRect: bounds, xRadius: 8, yRadius: 8).fill() }
    override func keyDown(with e: NSEvent) {
        if [49, 36, 76].contains(e.keyCode) { onClick() } else { super.keyDown(with: e) } // Space, Return, Enter; Rest (Esc, Tab) nach oben
    }
    override func isAccessibilityElement() -> Bool { label != nil }
    override func accessibilityRole() -> NSAccessibility.Role? { label != nil ? .button : super.accessibilityRole() }
    override func accessibilityLabel() -> String? { label ?? super.accessibilityLabel() }
    override func accessibilityPerformPress() -> Bool { onClick(); return true }
    override func accessibilityChildren() -> [Any]? { label != nil && grabsChildren ? [] : super.accessibilityChildren() } // Blatt-Button: Icon/Name stecken im Label
    override func hitTest(_ p: NSPoint) -> NSView? {
        let v = super.hitTest(p)
        return grabsChildren && v != nil ? self : v
    }
    override func mouseDown(with e: NSEvent) { onClick() }
}

/// Vollbild-Overlay: vier leuchtende Kanten mit App-Icon bzw. „+“; Klick → Suche, Enter belegt. Einstellungen im Rechtsklick-Menü.
final class Picker: NSObject, NSTextFieldDelegate {
    var window: OverlayWindow?
    var apps: [AppEntry] = []
    var editing: Edge?
    var recording: String? // Bundle-ID, deren Kurzbefehl gerade aufgenommen wird
    var monitor: Any?
    var tap: CFMachPort?
    var taken: String? // Kombi, die beim Aufnehmen nie ankam (andere App hat sie global)
    var hits: [Int] = [] // Indizes in apps, gerankt
    var cursor = 0
    let field = NSTextField()
    let rows = NSView()
    let band: CGFloat = 150, rowH: CGFloat = 34, maxRows = 8
    /// Menüleisten-Icon: Linksklick → Overlay, Rechts- bzw. ⌃-Klick → Menü.
    @objc func statusClick(_ b: NSStatusBarButton) {
        guard let ev = NSApp.currentEvent, ev.type == .rightMouseUp || ev.modifierFlags.contains(.control) else { return show() }
        showMenu()
    }

    /// Rechtsklick-Menü: nur was fehlt (Klick öffnet die Systemeinstellung), Login-Start, Beenden. Beim ersten Start zusätzlich die Kurzanleitung.
    func showMenu() {
        let m = NSMenu()
        func add(_ title: String, _ sub: String?, _ tag: Int? = nil) {
            let i = m.addItem(withTitle: title, action: tag == nil ? nil : #selector(fix(_:)), keyEquivalent: "") // ohne Action ausgegraut: nur Hinweis
            i.target = self
            i.tag = tag ?? 0
            i.sub(sub)
        }
        if !UserDefaults.standard.bool(forKey: "onboarded") {
            add(tr("So geht’s", "How it works"), tr("Belegte App aktiv → ihre Fenster kommen als Schubfach an die Kante,\ndas aktive Fenster macht Platz. App verstecken stellt alles zurück.\nIcon anklicken, dann Kante anklicken = App hinzufügen.", "Assigned app active → its windows slide in as a drawer at the edge,\nthe active window makes room. Hiding the app restores everything.\nClick the icon, then click an edge = add app."))
            if AXIsProcessTrusted() { UserDefaults.standard.set(true, forKey: "onboarded") } // ohne Freigabe: Anleitung auch nach dem Neustart wieder zeigen
        }
        if let v = newVersion {
            let i = m.addItem(withTitle: tr("Update auf \(v) laden …", "Download update \(v) …"), action: #selector(openRelease), keyEquivalent: "")
            i.target = self
            i.sub(tr("Installiert: \(appVersion). Neue Version nach /Applications ziehen.", "Installed: \(appVersion). Drag the new version to /Applications."))
        }
        if !AXIsProcessTrusted() { add(tr("⚠︎ Bedienungshilfen freigeben …", "⚠︎ Grant Accessibility access …"), tr("Steht EdgeDrawer schon in der Liste und ist an?\nEintrag mit − entfernen und neu hinzufügen.", "EdgeDrawer already listed and on?\nRemove the entry with − and add it again."), 0) }
        if spaceSwitchOn() { add(tr("⚠︎ Space-Wechsel beim Programmwechsel ausschalten …", "⚠︎ Turn off Space switching on app switch …"), tr("Mission Control: „Beim Programmwechsel Space auswählen,\nder geöffnete Fenster des Programms enthält“", "Mission Control: “When switching to an application, switch\nto a Space with open windows for the application”"), 1) }
        let up = unpinnedApps()
        if !up.isEmpty { add("⚠︎ \(up.joined(separator: ", ")): " + tr("nur auf einem Schreibtisch", "only on one desktop"), tr("Anderswo bleibt das Schubfach leer.\nIm Dock Rechtsklick → Optionen → „Allen Schreibtischen“.", "Elsewhere the drawer stays empty.\nRight-click in the Dock → Options → “All Desktops”.")) }
        // Aus Downloads gestartet → Gatekeeper startet eine Kopie unter Zufallspfad, Login-Start zeigt ins Leere.
        if Bundle.main.bundlePath.contains("/AppTranslocation/") { add(tr("⚠︎ Nicht im Programme-Ordner", "⚠︎ Not in the Applications folder"), tr("EdgeDrawer beenden, nach /Applications ziehen\nund von dort starten, sonst klappt der Login-Start nicht.", "Quit EdgeDrawer, drag it to /Applications\nand launch it from there, otherwise launch at login won’t work.")) }
        let st = SMAppService.mainApp.status
        if st == .requiresApproval { add(tr("⚠︎ Login-Start in Anmeldeobjekten erlauben …", "⚠︎ Allow launch at login in Login Items …"), nil, 2) }
        if m.numberOfItems > 0 { m.addItem(.separator()) }
        let l = m.addItem(withTitle: tr("Beim Login starten", "Launch at Login"), action: #selector(toggleLogin), keyEquivalent: "")
        l.target = self
        l.state = st == .enabled || st == .requiresApproval ? .on : .off
        let langMenu = NSMenu()
        for (code, name) in [("en", "English"), ("de", "Deutsch")] {
            let i = langMenu.addItem(withTitle: name, action: #selector(setLang(_:)), keyEquivalent: "")
            i.target = self
            i.representedObject = code
            i.state = (UserDefaults.standard.string(forKey: "lang") ?? "en") == code ? .on : .off
        }
        m.addItem(withTitle: tr("Sprache", "Language"), action: nil, keyEquivalent: "").submenu = langMenu
        m.addItem(.separator())
        m.addItem(withTitle: tr("EdgeDrawer beenden", "Quit EdgeDrawer"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
            .sub(tr("Wieder starten: Spotlight (⌘ Leertaste) → EdgeDrawer", "Relaunch: Spotlight (⌘ Space) → EdgeDrawer")) // LSUIElement: nach Beenden kein Icon mehr
        guard let b = item.button else { return }
        m.popUp(positioning: nil, at: NSPoint(x: 0, y: b.bounds.height + 4), in: b)
    }

    func show() {
        apps = installedApps()
        editing = nil
        if window == nil {
            let w = OverlayWindow(contentRect: primary.frame, styleMask: .borderless, backing: .buffered, defer: false)
            w.isOpaque = false
            w.backgroundColor = .clear
            w.level = .screenSaver
            w.isReleasedWhenClosed = false
            w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            w.onEscape = { [unowned self] in escape() }
            field.font = .systemFont(ofSize: 16)
            field.placeholderString = tr("Programm suchen …", "Search apps …")
            field.setAccessibilityLabel(tr("Programm suchen", "Search apps"))
            w.autorecalculatesKeyViewLoop = true
            field.delegate = self
            window = w
        }
        window!.setFrame(primary.frame, display: false)
        render()
        window!.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func escape() {
        if recording != nil { stopRecording(); return }
        if editing != nil { editing = nil; render() } else { dismiss() }
    }

    /// Overlay zu, vorige App wieder vorn (hide). Einmal geschlossen = Einrichtung gesehen.
    @objc func dismiss() {
        if recording != nil { stopRecording() }
        window?.orderOut(nil)
        NSApp.hide(nil)
        if AXIsProcessTrusted() { UserDefaults.standard.set(true, forKey: "onboarded") }
    }

    func render() {
        guard let w = window else { return }
        let b = Hit(frame: NSRect(origin: .zero, size: primary.frame.size))
        b.grabsChildren = false
        b.wantsLayer = true
        b.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.25).cgColor // fängt Klicks ab, transparente Fläche ließe sie durch
        b.onClick = { [unowned self] in escape() }
        for e in Edge.allCases { b.addSubview(edgeView(e, in: b.bounds)) }
        if let e = editing { b.addSubview(searchBox(e, in: b.bounds)) }
        w.contentView = b
        if editing != nil { w.makeFirstResponder(field) }
    }

    /// Key fehlt = macOS-Standard „an“. Nur lesen, nie schreiben.
    func spaceSwitchOn() -> Bool {
        UserDefaults.standard.persistentDomain(forName: UserDefaults.globalDomain)?["AppleSpacesSwitchOnActivate"] as? Bool ?? true
    }

    /// Kanten-Apps ohne Dock-Zuweisung „Allen Schreibtischen“, ihr Fenster bleibt sonst auf seinem Space. Finder ausgenommen: hat ⌘N und viele Fenster. Nur lesen.
    func unpinnedApps() -> [String] {
        let b = UserDefaults.standard.persistentDomain(forName: "com.apple.spaces")?["app-bindings"] as? [String: String] ?? [:]
        return assignments.values.joined().filter { $0 != finderID && b[$0.lowercased()] != "AllSpaces" } // Dock speichert die ID kleingeschrieben
            .map { id in NSWorkspace.shared.urlForApplication(withBundleIdentifier: id).map { FileManager.default.displayName(atPath: $0.path) } ?? id }
    }

    @objc func setLang(_ i: NSMenuItem) {
        UserDefaults.standard.set(i.representedObject as? String, forKey: "lang")
        updateStatusIcon()
    }
    @objc func openRelease() { NSWorkspace.shared.open(URL(string: "https://github.com/opahimmel/edge-drawer/releases/latest")!) }

    /// Öffnet die passende Systemeinstellung; Overlay vorher zu, es liegt auf .screenSaver über allem.
    @objc func fix(_ b: NSMenuItem) {
        if window?.isVisible == true { dismiss() }
        switch b.tag {
        case 0:
            AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary)
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
        case 1: NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Desktop-Settings.extension")!)
        default: SMAppService.openSystemSettingsLoginItems()
        }
    }

    /// Login-Start per SMAppService; Häkchen zeigt danach den echten Status.
    @objc func toggleLogin() {
        let s = SMAppService.mainApp
        do { if s.status == .enabled || s.status == .requiresApproval { try s.unregister() } else { try s.register() } } catch { dlog("login: \(error)") }
    }

    func edgeView(_ e: Edge, in r: NSRect) -> NSView {
        let h = r.height - (primary.frame.maxY - primary.visibleFrame.maxY) // alle Kanten beginnen unter der Menüleiste, oben bündig
        let f = switch e {
        case .left: NSRect(x: 0, y: 0, width: band, height: h)
        case .right: NSRect(x: r.width - band, y: 0, width: band, height: h)
        case .top: NSRect(x: band, y: h - band, width: r.width - 2 * band, height: band)
        }
        let v = Hit(frame: f)
        v.grabsChildren = false
        v.onClick = { [unowned self] in add(to: e) }
        v.wantsLayer = true
        let ids = assignments[e.rawValue] ?? []
        let glow = CAGradientLayer()
        glow.frame = v.bounds
        glow.colors = [(ids.isEmpty ? NSColor.white : .controlAccentColor).withAlphaComponent(e == editing ? 0.9 : 0.5).cgColor, NSColor.clear.cgColor]
        (glow.startPoint, glow.endPoint) = switch e {
        case .left: (CGPoint(x: 0, y: 0.5), CGPoint(x: 1, y: 0.5))
        case .right: (CGPoint(x: 1, y: 0.5), CGPoint(x: 0, y: 0.5))
        case .top: (CGPoint(x: 0.5, y: 1), CGPoint(x: 0.5, y: 0))
        }
        v.layer?.addSublayer(glow)
        // Belegte Apps in Reihenfolge, „+“ am Ende; zentriert entlang der Kante
        let n = ids.count + 1
        for k in 0..<n {
            let o = CGFloat(k) - CGFloat(n - 1) / 2
            let c = switch e {
            case .left: CGPoint(x: 70, y: f.height / 2 - o * 146 + 15)
            case .right: CGPoint(x: band - 70, y: f.height / 2 - o * 146 + 15)
            case .top: CGPoint(x: f.width / 2 + o * 150, y: band - 50)
            }
            if k < ids.count {
                let id = ids[k]
                v.addSubview(tile(at: c, edge: e, id: id) { [unowned self] in
                    assignments[e.rawValue] = ids.filter { $0 != id }
                    hotkeys[id] = nil
                    registerHotkeys()
                    render()
                })
                v.addSubview(hotkeyPill(id, at: c))
            } else {
                v.addSubview(tile(at: c, edge: e, id: nil) { [unowned self] in add(to: e) })
            }
        }
        return v
    }

    /// Kachel um Mittelpunkt `c`: App-Icon mit ×-Button (entfernt; Rest der Kachel tut nichts) bzw. „+“ (Klick fügt hinzu); Name zur Bildschirmmitte hin.
    func tile(at c: CGPoint, edge e: Edge, id: String?, onClick: @escaping () -> Void) -> NSView {
        let t = Hit(frame: NSRect(x: c.x - 70, y: c.y - 64, width: 140, height: 106))
        let appName = id.flatMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }
            .map { FileManager.default.displayName(atPath: $0.path).replacingOccurrences(of: ".app", with: "") } ?? id ?? tr("Hinzufügen", "Add")
        if id == nil { t.onClick = onClick; t.label = "\(e.title): " + tr("App hinzufügen", "Add app") } else { t.grabsChildren = false }
        let box = NSView(frame: NSRect(x: 28, y: 22, width: 84, height: 84))
        box.wantsLayer = true
        box.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.55).cgColor
        box.layer?.cornerRadius = 18
        let url = id.flatMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }
        if let url {
            let icon = NSImageView(frame: NSRect(x: 10, y: 10, width: 64, height: 64))
            icon.image = NSWorkspace.shared.icon(forFile: url.path)
            icon.setAccessibilityElement(false)
            box.addSubview(icon)
        } else {
            let plus = NSTextField(labelWithString: id == nil ? "+" : "?") // ? = App nicht mehr installiert
            plus.font = .systemFont(ofSize: 44, weight: .light)
            plus.textColor = .white
            plus.setAccessibilityElement(false)
            plus.alignment = .center
            plus.frame = NSRect(x: 0, y: 12, width: 84, height: 56)
            box.addSubview(plus)
        }
        if id != nil {
            let x = Hit(frame: NSRect(x: 62, y: 62, width: 22, height: 22))
            x.label = tr("\(appName) entfernen", "Remove \(appName)")
            x.onClick = onClick
            x.wantsLayer = true
            x.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.8).cgColor
            x.layer?.cornerRadius = 11
            let mark = NSTextField(labelWithString: "×")
            mark.font = .boldSystemFont(ofSize: 13)
            mark.textColor = .white
            mark.alignment = .center
            mark.frame = NSRect(x: 0, y: 2, width: 22, height: 17)
            x.addSubview(mark)
            box.addSubview(x)
        }
        let name = NSTextField(labelWithString: appName)
        name.textColor = .white
        name.alignment = .center
        name.frame = NSRect(x: 0, y: 0, width: 140, height: 18)
        t.addSubview(box)
        t.addSubview(name)
        return t
    }

    /// Kurzbefehl unter Icon und Name (Icon-Mitte `c`); Klick → aufnehmen.
    func hotkeyPill(_ id: String, at c: CGPoint) -> NSView {
        let w: CGFloat = 96, h: CGFloat = 26
        let p = Hit(frame: NSRect(x: c.x - w / 2, y: c.y - 68 - h, width: w, height: h))
        p.onClick = { [unowned self] in record(id) }
        let appName = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id)
            .map { FileManager.default.displayName(atPath: $0.path).replacingOccurrences(of: ".app", with: "") } ?? id
        p.label = recording == id ? tr("Kurzbefehl für \(appName): Taste drücken", "Shortcut for \(appName): press a key")
            : hotkeys[id].map { tr("Kurzbefehl für \(appName): \(hotkeyLabel($0)), ändern", "Shortcut for \(appName): \(hotkeyLabel($0)), change") } ?? tr("Kurzbefehl für \(appName) festlegen", "Set shortcut for \(appName)")
        p.wantsLayer = true
        p.layer?.cornerRadius = 7
        p.layer?.borderWidth = 1
        p.layer?.borderColor = NSColor.white.withAlphaComponent(0.35).cgColor
        p.layer?.backgroundColor = (recording == id ? NSColor.controlAccentColor : .black.withAlphaComponent(0.55)).cgColor
        let k = hotkeys[id]
        let busy = recording == id ? taken : nil
        if let busy { p.label = tr("\(busy) ist schon von einer anderen App belegt, andere Taste drücken", "\(busy) is already used by another app, press another key") }
        if busy != nil { p.layer?.backgroundColor = NSColor.systemRed.cgColor }
        let t = NSTextField(labelWithString: busy.map { tr("\($0) belegt", "\($0) taken") } ?? (recording == id ? tr("Taste …", "Key …") : k.map(hotkeyLabel) ?? tr("Kurzbefehl", "Shortcut")))
        t.font = k == nil || recording == id ? .systemFont(ofSize: 12) : .systemFont(ofSize: 14, weight: .medium)
        t.textColor = busy != nil ? .white : hotFailed.contains(id) ? .systemRed : k == nil ? .white.withAlphaComponent(0.6) : .white
        t.toolTip = busy != nil ? tr("Andere App hat diese Kombi, andere drücken oder Esc", "Another app uses this combo, press another or Esc") : hotFailed.contains(id) ? tr("Schon von einer anderen App belegt", "Already used by another app") : tr("Klicken zum Ändern, ⌫ löscht, Esc bricht ab", "Click to change, ⌫ clears, Esc cancels")
        t.alignment = .center
        t.frame = NSRect(x: 0, y: (h - 18) / 2, width: w, height: 18)
        p.addSubview(t)
        return p
    }

    /// Nächster Tastendruck mit ⌘/⌃/⌥ wird der Kurzbefehl; ⌫ löscht, Esc bricht ab. Solange sind alle Hotkeys aus, damit vorhandene Kombis aufnehmbar sind.
    func record(_ id: String) {
        stopRecording()
        (editing, recording) = (nil, id)
        registerHotkeys(false)
        // Kombis anderer Apps (Raycast & Co.) schluckt das System, bevor sie hier ankommen. Der HID-Tap sieht sie trotzdem:
        // kam ein Tastendruck dort an, aber nicht im Monitor → belegt, statt still zu warten.
        tap = CGEvent.tapCreate(tap: .cghidEventTap, place: .headInsertEventTap, options: .listenOnly,
                                eventsOfInterest: 1 << CGEventType.keyDown.rawValue, callback: { _, _, ev, _ in
            let f = NSEvent.ModifierFlags(rawValue: UInt(ev.flags.rawValue))
            let k = [Int(ev.getIntegerValueField(.keyboardEventKeycode)), carbonMods(f)]
            if k[1] & (cmdKey | controlKey | optionKey) != 0, let id = picker.recording {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                    guard picker.recording == id else { return } // Monitor hat sie bekommen
                    picker.taken = hotkeyLabel(k); picker.render() // nie loggen: Tap sieht systemweit Tasten
                }
            }
            return Unmanaged.passUnretained(ev)
        }, userInfo: nil)
        if let tap { CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, tap, 0), .commonModes) }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [unowned self] e in
            let m = carbonMods(e.modifierFlags)
            switch (Int(e.keyCode), m) {
            case (53, 0): break
            case (51, 0): hotkeys[id] = nil
            case (_, 0), (_, shiftKey): return nil // ohne ⌘⌃⌥ kein globaler Kurzbefehl → weiter warten
            default: hotkeys[id] = [Int(e.keyCode), m]
            }
            stopRecording()
            return nil
        }
        render()
    }

    func stopRecording() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        if let tap { CFMachPortInvalidate(tap) }
        (monitor, recording, tap, taken) = (nil, nil, nil, nil)
        registerHotkeys()
        render()
    }

    func add(to e: Edge) { if recording != nil { stopRecording() }; editing = e; field.stringValue = ""; refresh(); render() }

    func searchBox(_ e: Edge, in r: NSRect) -> NSView {
        let w: CGFloat = 460, list = rowH * CGFloat(maxRows)
        let h: CGFloat = 16 + 22 + 8 + 30 + 8 + list + 12
        let box = Hit(frame: NSRect(x: (r.width - w) / 2, y: (r.height - h) / 2, width: w, height: h))
        box.grabsChildren = false // Klick auf Rand schließt nicht (sonst reicht NSView ihn ans Backdrop weiter)
        box.wantsLayer = true
        box.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        box.layer?.cornerRadius = 14
        let title = NSTextField(labelWithString: "\(e.title): " + tr("App hinzufügen", "Add app"))
        title.font = .boldSystemFont(ofSize: 15)
        title.frame = NSRect(x: 16, y: h - 38, width: w - 32, height: 22)
        field.frame = NSRect(x: 16, y: h - 76, width: w - 32, height: 30)
        rows.frame = NSRect(x: 8, y: h - 84 - list, width: w - 16, height: list)
        [title, field, rows].forEach(box.addSubview)
        fillRows()
        return box
    }

    func refresh() { hits = Array(rank(field.stringValue, apps.map(\.name)).prefix(maxRows)); cursor = 0 }

    func fillRows() {
        rows.subviews.forEach { $0.removeFromSuperview() }
        for (k, i) in hits.enumerated() {
            let a = apps[i]
            let row = Hit(frame: NSRect(x: 0, y: rows.bounds.height - rowH * CGFloat(k + 1), width: rows.bounds.width, height: rowH))
            row.wantsLayer = true
            row.layer?.cornerRadius = 6
            if k == cursor { row.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.35).cgColor }
            row.label = a.name
            row.onClick = { [unowned self] in choose(a) }
            let icon = NSImageView(frame: NSRect(x: 8, y: 5, width: 24, height: 24))
            icon.image = NSWorkspace.shared.icon(forFile: a.url.path)
            let name = NSTextField(labelWithString: a.name)
            name.frame = NSRect(x: 40, y: 8, width: row.bounds.width - 48, height: 18)
            row.addSubview(icon)
            row.addSubview(name)
            rows.addSubview(row)
        }
    }

    func choose(_ a: AppEntry) {
        guard let e = editing else { return }
        var m = assignments.mapValues { $0.filter { $0 != a.id } } // eine App = eine Kante
        m[e.rawValue, default: []].append(a.id)
        assignments = m
        editing = nil
        render()
    }

    func controlTextDidChange(_ n: Notification) { refresh(); fillRows() }

    func control(_ c: NSControl, textView: NSTextView, doCommandBy sel: Selector) -> Bool {
        switch sel {
        case #selector(NSResponder.moveDown(_:)): cursor = max(0, min(cursor + 1, hits.count - 1))
        case #selector(NSResponder.moveUp(_:)): cursor = max(cursor - 1, 0)
        case #selector(NSResponder.insertNewline(_:)):
            if hits.indices.contains(cursor) { choose(apps[hits[cursor]]) }
            return true
        case #selector(NSResponder.cancelOperation(_:)): escape(); return true
        default: return false
        }
        fillRows()
        return true
    }
}

// MARK: Update-Hinweis

let appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
var newVersion: String?
/// Tag wie "v1.2.0" gegen installierte Version, numerisch (1.10 > 1.9). Kein Zahlen-Tag → nie neuer.
func isNewer(_ tag: String, than cur: String) -> Bool {
    let t = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
    return t.first?.isNumber == true && t.compare(cur, options: .numeric) == .orderedDescending
}
/// Fragt GitHub nach dem neuesten Release; nur Hinweis, installiert nichts.
/// ponytail: nur Benachrichtigung; Selbst-Installation (Download, Signatur prüfen, tauschen) erst wenn Nutzer danach fragen.
func checkUpdate() {
    if UserDefaults.standard.bool(forKey: "noUpdateCheck") { return } // abschalten: defaults write de.heydt.edgedrawer noUpdateCheck -bool true
    URLSession.shared.dataTask(with: URL(string: "https://api.github.com/repos/opahimmel/edge-drawer/releases/latest")!) { d, _, _ in
        guard let d, let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any], let tag = j["tag_name"] as? String,
              isNewer(tag, than: appVersion) else { return }
        DispatchQueue.main.async { newVersion = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag; updateStatusIcon() }
    }.resume()
}

// MARK: Start

if CommandLine.arguments.contains("--test") {
    // 1440×900, Menüleiste 33px, Dock unten 70px → AX-Sichtfläche (0, 33, 1440, 797)
    let P = CGRect(x: 0, y: 0, width: 1440, height: 900), V = CGRect(x: 0, y: 70, width: 1440, height: 797)
    precondition(drawerRect(.left, primary: P, visible: V, size: 400) == CGRect(x: 0, y: 33, width: 400, height: 797))
    precondition(drawerRect(.right, primary: P, visible: V, size: 400) == CGRect(x: 1040, y: 33, width: 400, height: 797))
    precondition(drawerRect(.top, primary: P, visible: V, size: 300) == CGRect(x: 0, y: 33, width: 1440, height: 300))
    let full = CGRect(x: 0, y: 33, width: 1440, height: 797)
    precondition(dropAcross(.left, dx: 300, dy: 20) == true && dropAcross(.left, dx: 20, dy: 300) == false)
    precondition(dropAcross(.top, dx: 20, dy: 300) == true && dropAcross(.left, dx: 10, dy: 10) == nil)
    precondition(axVisible(primary: P, visible: V) == full)
    let L = drawerRect(.left, primary: P, visible: V, size: 400), R = drawerRect(.right, primary: P, visible: V, size: 400)
    let T = drawerRect(.top, primary: P, visible: V, size: 300)
    precondition(squeezedFrame(full, from: .left, line: 400, area: L) == CGRect(x: 400, y: 33, width: 1040, height: 797))
    precondition(squeezedFrame(full, from: .right, line: 1040, area: R) == CGRect(x: 0, y: 33, width: 1040, height: 797))
    precondition(squeezedFrame(full, from: .top, line: 333, area: T) == CGRect(x: 0, y: 333, width: 1440, height: 497))
    precondition(squeezedFrame(CGRect(x: 500, y: 0, width: 100, height: 100), from: .left, line: 400, area: L) == nil)
    precondition(squeezedFrame(CGRect(x: 0, y: 0, width: 300, height: 100), from: .left, line: 400, area: L)!.width == minSize)
    // Monitor links vom Hauptschirm (x < 0): minX < Linie, schneidet die Schubfach-Fläche aber nicht
    precondition(squeezedFrame(CGRect(x: -1920, y: 0, width: 1920, height: 1080), from: .left, line: 400, area: L) == nil)
    precondition(squeezedFrame(CGRect(x: -100, y: 33, width: 600, height: 500), from: .left, line: 400, area: L) == CGRect(x: 400, y: 33, width: 300, height: 500))
    // App verweigert die Breite → zurück in die Sichtfläche; zu breit → an deren Rand links
    precondition(clamped(CGRect(x: 400, y: 33, width: 1200, height: 797), into: full) == CGRect(x: 240, y: 33, width: 1200, height: 797))
    precondition(clamped(CGRect(x: -50, y: 10, width: 500, height: 300), into: full) == CGRect(x: 0, y: 33, width: 500, height: 300))
    precondition(clamped(CGRect(x: 400, y: 0, width: 1600, height: 900), into: full) == CGRect(x: 0, y: 33, width: 1600, height: 900))
    precondition(clamped(CGRect(x: 400, y: 100, width: 500, height: 300), into: full) == CGRect(x: 400, y: 100, width: 500, height: 300))
    precondition(slotRects(CGRect(x: 0, y: 0, width: 400, height: 800), vertical: true, 2)[1] == CGRect(x: 0, y: 400, width: 400, height: 400))
    precondition(slotRects(CGRect(x: 0, y: 0, width: 400, height: 800), vertical: false, 2)[1] == CGRect(x: 200, y: 0, width: 200, height: 800))
    precondition(off(CGRect(x: 0, y: 0, width: 10, height: 10), CGRect(x: 1, y: 2, width: 13, height: 6)) == 10)
    precondition(rank("fi", ["Wifi", "Finder", "Figma", "Mail"]) == [2, 1, 0])
    precondition(rank("code", ["Xcode", "Visual Studio Code"]) == [1, 0])
    precondition(rank("", ["b", "a"]) == [1, 0])
    precondition(isNewer("v1.10.0", than: "1.9.2") && !isNewer("v1.1.0", than: "1.1.0") && !isNewer("garbage", than: "1.1.0"))
    precondition(hotkeyLabel([49, cmdKey | controlKey]) == "⌃⌘ Space")
    print("ok")
    exit(0)
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
// Hängende App darf den Main-Thread nicht ewig blockieren. Nicht kürzer: frisch gestartete Apps brauchen legitim bis ~0,4 s (gemessen).
AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 1.0)

let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
/// Menüleisten-Icon: normal Schubfach-Symbol, ohne Bedienungshilfen-Freigabe Warnsymbol.
func updateStatusIcon() {
    let ok = AXIsProcessTrusted()
    let label = ok ? "EdgeDrawer" : tr("EdgeDrawer – Bedienungshilfen fehlen", "EdgeDrawer – Accessibility access missing")
    let img = NSImage(systemSymbolName: ok ? "sidebar.left" : "exclamationmark.triangle", accessibilityDescription: label)
    img?.isTemplate = true
    item.button?.image = img
    item.button?.toolTip = label
    item.button?.setAccessibilityLabel(label)
    item.button?.title = ok && newVersion != nil ? "•" : "" // Punkt neben dem Icon: Update da, Rechtsklick zeigt es
    item.button?.imagePosition = .imageLeading
    if ok, let v = newVersion { item.button?.toolTip = tr("EdgeDrawer – Update \(v) verfügbar (Rechtsklick)", "EdgeDrawer – Update \(v) available (right-click)") }
}
updateStatusIcon()
let picker = Picker()
checkUpdate()
let updateTimer = Timer(timeInterval: 86400, repeats: true) { _ in checkUpdate() }
RunLoop.main.add(updateTimer, forMode: .common)
item.button?.target = picker
item.button?.action = #selector(Picker.statusClick(_:))
item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
var trusted = AXIsProcessTrusted()
// Läuft immer: Freigabe erteilt → Neustart (greift für laufende AX-Verbindungen nicht zuverlässig); entzogen → Schubfächer zu, Warnung.
let trustTimer = Timer(timeInterval: 1, repeats: true) { _ in
    let now = AXIsProcessTrusted()
    guard now != trusted else { return }
    trusted = now
    if now {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        p.arguments = ["-n", Bundle.main.bundlePath]
        do { try p.run() } catch { dlog("restart: \(error)") }
        NSApp.terminate(nil)
        return
    }
    dlog("Freigabe entzogen: drawers=\(drawers.count)")
    drawers.values.forEach { close($0) } // ohne Freigabe scheitert AX vermutlich, egal
    drawers = [:]
    updateStatusIcon()
}
RunLoop.main.add(trustTimer, forMode: .common) // auch bei offenem Menü

// Beenden (Menü, pkill, Update) → alle Schubfächer zu, sonst bleiben Gestauchte schmal: Originalgröße kennt nur dieser Prozess.
func closeAll() { drawers.values.forEach { close($0) }; drawers = [:] }
NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { _ in closeAll() }
signal(SIGTERM, SIG_IGN)
let termSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
termSource.setEventHandler { closeAll(); exit(0) }
termSource.resume()

let nc = NSWorkspace.shared.notificationCenter
nc.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { n in
    guard let a = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
    dlog("activate: \(a.bundleIdentifier ?? "?")")
    cmdN(a.bundleIdentifier == finderID && edgeOf(finderID) != nil)
    if let e = edgeOf(a.bundleIdentifier) {
        if let w = swallowed, w.id == a.bundleIdentifier, Date().timeIntervalSince(w.at) < 2 { dlog("KORR geschluckt \(w.id)"); swallowed = nil }
        // Kurz warten, damit ein nachzüglerndes didHide noch lastGone setzt, bevor entschieden wird.
        let t = Date()
        let iv = sp.beginInterval("auf", id: sp.makeSignpostID(), "\(a.bundleIdentifier ?? "?", privacy: .public)") // inkl. hideLag-Wartezeit
        DispatchQueue.main.asyncAfter(deadline: .now() + hideLag) {
            guard t.timeIntervalSince(lastGone) > autoFocusWindow || a.processIdentifier == lastGonePid else {
                // Von macOS nachgeschoben, nicht vom User: Fokus zurück ans Arbeitsfenster statt Schubfach öffnen.
                dlog("autoFocus: \(a.bundleIdentifier ?? "?") ignoriert → lastPid=\(lastPid ?? -1)")
                sp.endInterval("auf", iv, "autoFocus")
                swallowed = (a.bundleIdentifier ?? "?", Date())
                if let p = lastPid { NSRunningApplication(processIdentifier: p)?.activate() }
                return
            }
            open(a, at: e)
            sp.endInterval("auf", iv)
        }
        return
    }
    guard a.processIdentifier != getpid() else { return }
    lastPid = a.processIdentifier
    // Schubfach offen → neu aktives Fenster macht ebenfalls Platz
    if let d = drawers[space()] { sp.withIntervalSignpost("squeeze") { squeeze(a.processIdentifier, into: d) } }
}
var quietHide: pid_t? // dieses Hide kam von uns, nicht vom User → kein lastGone, sonst verschluckt autoFocus die nächste Kanten-App
// Kanten-App ohne Schubfach (wins=0 auf diesem Space) verliert den Fokus → verstecken. Sonst bleibt sie sichtbar,
// und ihr Fenster auf einem anderen Space blitzt beim Swipen auf. Kanten-App sichtbar ⇔ in einem Schubfach.
nc.addObserver(forName: NSWorkspace.didDeactivateApplicationNotification, object: nil, queue: .main) { n in
    guard let a = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication, edgeOf(a.bundleIdentifier) != nil, !a.isHidden,
          !drawers.values.contains(where: { $0.slots.contains { $0.pid == a.processIdentifier } }) else { return }
    dlog("deactivate: \(a.bundleIdentifier ?? "?") ohne Schubfach → hide")
    quietHide = a.processIdentifier
    a.hide()
}
nc.addObserver(forName: NSWorkspace.didHideApplicationNotification, object: nil, queue: .main) { n in
    guard let a = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
    dlog("hide: \(a.bundleIdentifier ?? "?")")
    if quietHide == a.processIdentifier { quietHide = nil } else if edgeOf(a.bundleIdentifier) != nil { (lastGone, lastGonePid) = (Date(), a.processIdentifier) }
    sp.withIntervalSignpost("zu", id: sp.makeSignpostID(), "\(a.bundleIdentifier ?? "?", privacy: .public)") { hidden(a) }
}
nc.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { n in
    guard let a = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
    if edgeOf(a.bundleIdentifier) != nil { (lastGone, lastGonePid) = (Date(), nil) } // wie bei didHide: danach nachgeschobene Kanten-App ignorieren
    terminated(a.processIdentifier)
}

var hotSpec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
InstallEventHandler(GetEventDispatcherTarget(), { _, ev, _ in
    var hk = EventHotKeyID()
    GetEventParameter(ev, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &hk)
    if hk.id == cmdNID { newFinderWindow() } else if hotIDs.indices.contains(Int(hk.id)) { toggleApp(hotIDs[Int(hk.id)]) }
    return noErr
}, 1, &hotSpec, nil, nil)
registerHotkeys()
cmdN(NSWorkspace.shared.frontmostApplication?.bundleIdentifier == finderID && edgeOf(finderID) != nil)
if !UserDefaults.standard.bool(forKey: "onboarded") || !AXIsProcessTrusted() { DispatchQueue.main.async { picker.showMenu() } }

app.run()

// @xp:build:universal
extension NSMenuItem {
    /// subtitle gibt es erst ab macOS 14.4; davor als Tooltip.
    func sub(_ s: String?) { if #available(macOS 14.4, *) { subtitle = s } else { toolTip = s } }
}
