// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (c) 2026 Razvan Cremenescu

import SwiftUI
import AppKit
import Combine

enum InitialZoom: String, CaseIterable, Identifiable, Codable {
    case fit, actual, fill
    var id: String { rawValue }
    var label: String {
        switch self {
        case .fit: return t("Incadrare in fereastra")
        case .actual: return t("Marime reala (100%)")
        case .fill: return t("Umple fereastra")
        }
    }
}

/// Keys the canvas handles itself while it has focus.
enum CanvasKey {
    case apply, cancel, previous, next
    /// The before/after key went down (true) or up (false).
    case compare(Bool)
}

final class CanvasNSView: NSView, NSDraggingSource {
    var image: NSImage? { didSet { needsDisplay = true } }
    var panEnabled: Bool = true {
        didSet { window?.invalidateCursorRects(for: self) }
    }
    var blurDrawEnabled: Bool = false {
        didSet {
            if !blurDrawEnabled {
                blurDragStart = nil
                blurDragCurrent = nil
            }
            window?.invalidateCursorRects(for: self)
            needsDisplay = true
        }
    }
    var blurShape: BlurShape = .rect
    var onAddBlurRegion: ((CGRect) -> Void)?
    private var blurDragStart: CGPoint?
    private var blurDragCurrent: CGPoint?

    // MARK: Subject cutout / sticker interaction
    var showCheckerboard: Bool = false {
        didSet { if oldValue != showCheckerboard { needsDisplay = true } }
    }
    var subjectMode: CutoutBrushMode? = nil {
        didSet {
            if oldValue != subjectMode {
                hoveredSubjectLabel = 0
                subjectPickDownPoint = nil
                subjectPickDownLabel = 0
                subjectDragStarted = false
                activeStrokePoints = []
                if subjectMode == nil { brushCursorPoint = nil }
                window?.invalidateCursorRects(for: self)
                needsDisplay = true
            }
        }
    }
    var subjectOverlay: SubjectOverlay? = nil {
        didSet {
            if oldValue !== subjectOverlay {
                hoveredSubjectLabel = 0
                subjectPulseTimer?.invalidate()
                subjectPulseTimer = nil
                if let o = subjectOverlay, Date().timeIntervalSince(o.createdAt) < 0.9 {
                    startSubjectPulse()
                }
                needsDisplay = true
            }
        }
    }
    var selectedSubjectLabels: IndexSet = IndexSet() {
        didSet { if oldValue != selectedSubjectLabels { needsDisplay = true } }
    }
    /// Brush diameter in screen points.
    var cutoutBrushSize: CGFloat = 36 {
        didSet { if abs(oldValue - cutoutBrushSize) > 0.1 { needsDisplay = true } }
    }
    var onClickSubject: ((NormPoint, Bool) -> Void)?
    var onAddCutoutStroke: (([NormPoint], Double, Bool) -> Void)?
    var onDragSticker: (() -> URL?)?

    private var hoveredSubjectLabel: Int = 0
    private var optionHeld: Bool = false
    private var subjectPickDownPoint: CGPoint?
    private var subjectPickDownWindowPoint: CGPoint?
    private var subjectPickDownLabel: Int = 0
    private var subjectDragStarted: Bool = false
    private var brushCursorPoint: CGPoint?
    private var activeStrokePoints: [NormPoint] = []
    private var activeStrokeRadiusNorm: Double = 0.02
    private var subjectPulseTimer: Timer?

    private func startSubjectPulse() {
        let timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { [weak self] t in
            guard let self, let o = self.subjectOverlay else {
                t.invalidate()
                return
            }
            let elapsed = Date().timeIntervalSince(o.createdAt)
            self.needsDisplay = true
            if elapsed >= 0.85 {
                t.invalidate()
                self.subjectPulseTimer = nil
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        subjectPulseTimer = timer
    }

    func draggingSession(_ session: NSDraggingSession,
                         sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        return .copy
    }

    deinit {
        subjectPulseTimer?.invalidate()
    }
    /// When non-nil, draw a crop overlay and forward drags to the crop edit state.
    var cropEditState: CropEditState? {
        didSet {
            cropStateObservation?.cancel()
            cropStateObservation = nil
            if let s = cropEditState {
                // Re-draw on ANY change to the crop state (rect or aspect).
                // Without this, picking a new aspect ratio mutates `rect`
                // via applyAspect but the canvas doesn't know to redraw.
                cropStateObservation = s.objectWillChange.sink { [weak self] _ in
                    DispatchQueue.main.async { self?.needsDisplay = true }
                }
            }
            needsDisplay = true
        }
    }
    private var cropStateObservation: AnyCancellable?
    /// Where the image (and so the crop overlay) is drawn within canvas bounds.
    private var imageDrawRect: CGRect = .zero

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }
    override var acceptsFirstResponder: Bool { true }

    var onUserInteract: (() -> Void)?

    /// Return true when the key was handled; unhandled keys go up the
    /// responder chain as usual.
    var onKey: ((CanvasKey) -> Bool)?

    /// Screen points per canvas point. The crop handles are drawn and
    /// hit-tested in canvas coordinates, so without this they shrink to
    /// nothing on a large photo fitted to the window and grow huge at 800%.
    private var screenScale: CGFloat {
        let m = enclosingScrollView?.magnification ?? 1
        return m > 0 ? m : 1
    }

    override func keyDown(with event: NSEvent) {
        if let key = canvasKey(for: event, down: true), onKey?(key) == true { return }
        super.keyDown(with: event)
    }

    override func keyUp(with event: NSEvent) {
        if event.charactersIgnoringModifiers == "\\", onKey?(.compare(false)) == true { return }
        super.keyUp(with: event)
    }

    private func canvasKey(for event: NSEvent, down: Bool) -> CanvasKey? {
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        guard mods.isEmpty else { return nil }
        switch event.keyCode {
        case 36, 76: return .apply           // Return, keypad Enter
        case 53:     return .cancel          // Escape
        case 123:    return .previous        // left arrow
        case 124:    return .next            // right arrow
        default:
            if event.charactersIgnoringModifiers == "\\" {
                // Key repeat would flicker between the two images.
                return event.isARepeat ? nil : .compare(true)
            }
            return nil
        }
    }

    /// Commits the in-progress rotation (clockwise-positive degrees) to the
    /// model — called ONCE when the gesture ends, so Core Image renders only
    /// the final angle, not every intermediate frame.
    var onRotateCommit: ((CGFloat) -> Void)?

    /// In-progress trackpad rotation (clockwise-positive degrees), applied as
    /// a cheap context transform in draw() for a fluid live preview. Reset to
    /// 0 once committed.
    private var liveRotateDegrees: CGFloat = 0

    private weak var rotationRecognizer: NSRotationGestureRecognizer?

    /// Enable/disable the trackpad rotate gesture (only on in the Rotate tool).
    var rotationEnabled: Bool = false {
        didSet {
            if rotationRecognizer == nil { installRotationGesture() }
            rotationRecognizer?.isEnabled = rotationEnabled
        }
    }

    private func installRotationGesture() {
        let r = NSRotationGestureRecognizer(target: self,
                                            action: #selector(handleRotation(_:)))
        r.isEnabled = rotationEnabled
        addGestureRecognizer(r)
        rotationRecognizer = r
    }

    /// Idiomatic AppKit two-finger rotate. The recognizer reports `rotation`
    /// as the ABSOLUTE angle (radians) accumulated since the gesture began,
    /// positive = counterclockwise. Our model angle is clockwise-positive, so
    /// `liveRotateDegrees = -rotation°`. We only redraw (cheap context
    /// transform, no Core Image) during the gesture and commit the final angle
    /// once on .ended — so preview and committed render use the SAME value and
    /// can't disagree.
    @objc private func handleRotation(_ g: NSRotationGestureRecognizer) {
        let deg = -CGFloat(g.rotation) * 180.0 / .pi   // CW-positive degrees
        switch g.state {
        case .began:
            onUserInteract?()
            liveRotateDegrees = deg
            needsDisplay = true
        case .changed:
            liveRotateDegrees = deg
            needsDisplay = true
        case .ended:
            liveRotateDegrees = 0
            needsDisplay = true
            if abs(deg) > 0.0001 { onRotateCommit?(deg) }
        case .cancelled, .failed:
            liveRotateDegrees = 0
            needsDisplay = true
        default:
            break
        }
    }

    private var trackingArea: NSTrackingArea?
    private var lastDragWindowPoint: NSPoint?
    private var isDragging = false

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let ta = trackingArea { removeTrackingArea(ta) }
        let ta = NSTrackingArea(
            rect: .zero,
            options: [.activeInKeyWindow, .mouseEnteredAndExited,
                      .mouseMoved, .cursorUpdate, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(ta)
        trackingArea = ta
    }

    override func flagsChanged(with event: NSEvent) {
        let opt = event.modifierFlags.contains(.option)
        if opt != optionHeld {
            optionHeld = opt
            if subjectMode == .pick { needsDisplay = true }
        }
        super.flagsChanged(with: event)
    }

    /// Movement within the tracking area: re-evaluate cursor so the user sees
    /// the right shape (resize arrows, openHand, crosshair) as they hover
    /// across handles, edges, and the interior of the crop rect.
    override func mouseMoved(with event: NSEvent) {
        if isDragging { return }
        let p = convert(event.locationInWindow, from: nil)
        optionHeld = event.modifierFlags.contains(.option)
        if let crop = cropEditState {
            if let handle = cropHandleHitTest(at: p, crop: crop) {
                cursorForCropHandle(handle).set()
                return
            }
        }
        if let mode = subjectMode {
            updateSubjectHover(at: p, mode: mode)
            return
        }
        if panEnabled {
            NSCursor.openHand.set()
        } else if blurDrawEnabled {
            NSCursor.crosshair.set()
        } else {
            NSCursor.arrow.set()
        }
    }

    override func cursorUpdate(with event: NSEvent) {
        // Mid-drag: the cursor was selected at mouseDown and should stay.
        if isDragging { return }
        let p = convert(event.locationInWindow, from: nil)

        // In crop mode, show the handle-appropriate resize cursor when
        // hovering over a handle or the interior. This wins over pan cursor.
        if let crop = cropEditState {
            if let handle = cropHandleHitTest(at: p, crop: crop) {
                cursorForCropHandle(handle).set()
                return
            }
        }
        if let mode = subjectMode {
            updateSubjectHover(at: p, mode: mode)
            return
        }

        if panEnabled {
            NSCursor.openHand.set()
        } else if blurDrawEnabled {
            NSCursor.crosshair.set()
        } else {
            NSCursor.arrow.set()
        }
    }

    override func mouseEntered(with event: NSEvent) {
        cursorUpdate(with: event)
    }

    override func mouseExited(with event: NSEvent) {
        if hoveredSubjectLabel != 0 {
            hoveredSubjectLabel = 0
            needsDisplay = true
        }
        if brushCursorPoint != nil {
            brushCursorPoint = nil
            needsDisplay = true
        }
        if !isDragging { NSCursor.arrow.set() }
    }

    private func normalizedPoint(for canvasPoint: CGPoint, clamp: Bool = false) -> NormPoint? {
        guard imageDrawRect.width > 0, imageDrawRect.height > 0 else { return nil }
        var nx = (canvasPoint.x - imageDrawRect.minX) / imageDrawRect.width
        var ny = (canvasPoint.y - imageDrawRect.minY) / imageDrawRect.height
        if clamp {
            nx = max(0, min(1, nx))
            ny = max(0, min(1, ny))
        } else if nx < 0 || nx > 1 || ny < 0 || ny > 1 {
            return nil
        }
        return NormPoint(x: Double(nx), y: Double(ny))
    }

    private func updateSubjectHover(at p: CGPoint, mode: CutoutBrushMode) {
        switch mode {
        case .pick:
            brushCursorPoint = nil
            let nextLabel: Int
            if let np = normalizedPoint(for: p), let o = subjectOverlay {
                nextLabel = o.analysis.label(at: np)
            } else {
                nextLabel = 0
            }
            if nextLabel != hoveredSubjectLabel {
                hoveredSubjectLabel = nextLabel
                needsDisplay = true
            }
            if nextLabel != 0 {
                NSCursor.pointingHand.set()
            } else {
                NSCursor.arrow.set()
            }
        case .add, .erase:
            if hoveredSubjectLabel != 0 { hoveredSubjectLabel = 0 }
            brushCursorPoint = p
            needsDisplay = true
            NSCursor.crosshair.set()
        }
    }

    /// Cursor for a crop handle. macOS 14 exposes resizeUpDown / resizeLeftRight
    /// as public NSCursors. The diagonal cursors aren't in the public API but
    /// the AppKit class exposes them as private class methods that have been
    /// stable for years — we resolve them via NSSelectorFromString and fall
    /// back to crosshair if they're ever removed.
    private func cursorForCropHandle(_ h: CropHandle) -> NSCursor {
        switch h {
        case .interior:           return NSCursor.openHand
        case .topMid, .bottomMid: return NSCursor.resizeUpDown
        case .midLeft, .midRight: return NSCursor.resizeLeftRight
        case .topLeft, .bottomRight:
            return Self.diagonalCursorNWSE ?? NSCursor.crosshair
        case .topRight, .bottomLeft:
            return Self.diagonalCursorNESW ?? NSCursor.crosshair
        }
    }

    private static let diagonalCursorNWSE: NSCursor? =
        privateCursor("_windowResizeNorthWestSouthEastCursor")
    private static let diagonalCursorNESW: NSCursor? =
        privateCursor("_windowResizeNorthEastSouthWestCursor")

    private static func privateCursor(_ name: String) -> NSCursor? {
        let sel = NSSelectorFromString(name)
        let obj: AnyObject = NSCursor.self
        guard obj.responds(to: sel) else { return nil }
        // Call the (class) method via NSObject's perform on the metaclass.
        let unmanaged: Unmanaged<AnyObject>? = obj.perform(sel)
        return unmanaged?.takeUnretainedValue() as? NSCursor
    }

    override func mouseDown(with event: NSEvent) {
        // Take focus so the canvas keys (arrows, Return, Escape, \\) work
        // after clicking the image.
        if window?.firstResponder !== self { window?.makeFirstResponder(self) }
        // Crop mode: intercept clicks if they hit the crop UI.
        if let crop = cropEditState {
            let p = convert(event.locationInWindow, from: nil)
            if let handle = cropHandleHitTest(at: p, crop: crop) {
                activeCropHandle = handle
                dragStartCropRect = crop.rect
                dragStartCanvasPoint = p
                // Closed-hand for interior drag, directional resize for handles.
                if handle == .interior {
                    NSCursor.closedHand.set()
                } else {
                    cursorForCropHandle(handle).set()
                }
                isDragging = true
                return
            }
        }
        // Subject cutout tool: pick/drag sticker or brush add/erase.
        if let mode = subjectMode, imageDrawRect.width > 0, imageDrawRect.height > 0 {
            let p = convert(event.locationInWindow, from: nil)
            optionHeld = event.modifierFlags.contains(.option)
            switch mode {
            case .pick:
                if let np = normalizedPoint(for: p) {
                    subjectPickDownPoint = p
                    subjectPickDownWindowPoint = event.locationInWindow
                    subjectPickDownLabel = subjectOverlay?.analysis.label(at: np) ?? 0
                    subjectDragStarted = false
                    isDragging = true
                }
                return
            case .add, .erase:
                guard let np = normalizedPoint(for: p, clamp: true) else { return }
                let long = max(imageDrawRect.width, imageDrawRect.height)
                let radiusCanvas = (cutoutBrushSize / screenScale) * 0.5
                activeStrokeRadiusNorm = Double(max(0.001, radiusCanvas / long))
                activeStrokePoints = [np]
                brushCursorPoint = p
                isDragging = true
                NSCursor.crosshair.set()
                needsDisplay = true
                return
            }
        }
        // Blur draw mode: start a normalized selection rect inside the image.
        if blurDrawEnabled, imageDrawRect.width > 0, imageDrawRect.height > 0 {
            let p = convert(event.locationInWindow, from: nil)
            let clamped = CGPoint(
                x: max(imageDrawRect.minX, min(imageDrawRect.maxX, p.x)),
                y: max(imageDrawRect.minY, min(imageDrawRect.maxY, p.y))
            )
            blurDragStart = clamped
            blurDragCurrent = clamped
            isDragging = true
            NSCursor.crosshair.set()
            needsDisplay = true
            return
        }
        guard panEnabled else { return }
        isDragging = true
        NSCursor.closedHand.set()
        lastDragWindowPoint = event.locationInWindow
    }

    override func mouseDragged(with event: NSEvent) {
        // Crop drag — takes priority.
        if let crop = cropEditState, let handle = activeCropHandle {
            let p = convert(event.locationInWindow, from: nil)
            applyCropDrag(handle: handle, currentCanvasPoint: p, crop: crop)
            return
        }
        // Subject cutout tool drag: start sticker drag or continue brush stroke.
        if let mode = subjectMode {
            let p = convert(event.locationInWindow, from: nil)
            switch mode {
            case .pick:
                if !subjectDragStarted,
                   let downWin = subjectPickDownWindowPoint,
                   subjectPickDownLabel != 0,
                   selectedSubjectLabels.contains(subjectPickDownLabel) {
                    let dist = hypot(event.locationInWindow.x - downWin.x,
                                     event.locationInWindow.y - downWin.y)
                    if dist >= 6, let url = onDragSticker?() {
                        subjectDragStarted = true
                        subjectPickDownPoint = nil
                        subjectPickDownWindowPoint = nil
                        isDragging = false
                        let item = NSDraggingItem(pasteboardWriter: url as NSURL)
                        if let img = image {
                            let sz = min(120, max(48, img.size.width * screenScale * 0.25))
                            let aspect = img.size.height > 0 ? img.size.width / img.size.height : 1
                            let previewSize = aspect >= 1
                                ? NSSize(width: sz, height: sz / aspect)
                                : NSSize(width: sz * aspect, height: sz)
                            let previewOrigin = NSPoint(x: p.x - previewSize.width / 2,
                                                        y: p.y - previewSize.height / 2)
                            item.setDraggingFrame(NSRect(origin: previewOrigin, size: previewSize),
                                                  contents: img)
                        }
                        beginDraggingSession(with: [item], event: event, source: self)
                    }
                }
                return
            case .add, .erase:
                guard !activeStrokePoints.isEmpty,
                      let np = normalizedPoint(for: p, clamp: true) else { return }
                if let last = activeStrokePoints.last {
                    let dx = np.x - last.x
                    let dy = np.y - last.y
                    if hypot(dx, dy) >= 0.0025 {
                        activeStrokePoints.append(np)
                    }
                }
                brushCursorPoint = p
                needsDisplay = true
                return
            }
        }
        if blurDrawEnabled, blurDragStart != nil {
            let p = convert(event.locationInWindow, from: nil)
            let clamped = CGPoint(
                x: max(imageDrawRect.minX, min(imageDrawRect.maxX, p.x)),
                y: max(imageDrawRect.minY, min(imageDrawRect.maxY, p.y))
            )
            blurDragCurrent = clamped
            needsDisplay = true
            return
        }
        guard panEnabled,
              let last = lastDragWindowPoint,
              let scroll = enclosingScrollView else { return }
        NSCursor.closedHand.set()
        let current = event.locationInWindow
        let dx = current.x - last.x
        let dy = current.y - last.y
        let mag = scroll.magnification == 0 ? 1 : scroll.magnification

        // See sign rationale in commit history. y is flipped between window
        // (up positive) and the clipView (down positive after isFlipped doc).
        var origin = scroll.contentView.bounds.origin
        origin.x -= dx / mag
        origin.y += dy / mag

        // scroll(to:) on NSClipView bypasses constrainBoundsRect, so call it
        // manually for clamping.
        let proposed = NSRect(origin: origin, size: scroll.contentView.bounds.size)
        let clamped = scroll.contentView.constrainBoundsRect(proposed)
        scroll.contentView.scroll(to: clamped.origin)
        scroll.reflectScrolledClipView(scroll.contentView)
        lastDragWindowPoint = current
        onUserInteract?()
    }

    override func mouseUp(with event: NSEvent) {
        if let mode = subjectMode {
            switch mode {
            case .pick:
                let down = subjectPickDownPoint
                let didDrag = subjectDragStarted
                subjectPickDownPoint = nil
                subjectPickDownWindowPoint = nil
                subjectPickDownLabel = 0
                subjectDragStarted = false
                isDragging = false
                if !didDrag, down != nil {
                    let p = convert(event.locationInWindow, from: nil)
                    if let np = normalizedPoint(for: p) {
                        let only = event.modifierFlags.contains(.option)
                        onClickSubject?(np, only)
                    }
                }
                return
            case .add, .erase:
                let pts = activeStrokePoints
                let radius = activeStrokeRadiusNorm
                activeStrokePoints = []
                isDragging = false
                needsDisplay = true
                if !pts.isEmpty {
                    onAddCutoutStroke?(pts, radius, mode == .erase)
                }
                NSCursor.crosshair.set()
                return
            }
        }
        if blurDrawEnabled, let start = blurDragStart, let end = blurDragCurrent {
            blurDragStart = nil
            blurDragCurrent = nil
            isDragging = false
            needsDisplay = true
            if imageDrawRect.width > 0, imageDrawRect.height > 0 {
                let minX = min(start.x, end.x)
                let minY = min(start.y, end.y)
                let maxX = max(start.x, end.x)
                let maxY = max(start.y, end.y)
                let norm = CGRect(
                    x: (minX - imageDrawRect.minX) / imageDrawRect.width,
                    y: (minY - imageDrawRect.minY) / imageDrawRect.height,
                    width: (maxX - minX) / imageDrawRect.width,
                    height: (maxY - minY) / imageDrawRect.height
                )
                if norm.width > 0.005, norm.height > 0.005 {
                    onAddBlurRegion?(norm)
                }
            }
            NSCursor.crosshair.set()
            return
        }
        if activeCropHandle != nil {
            activeCropHandle = nil
            isDragging = false
            NSCursor.crosshair.set()
            return
        }
        isDragging = false
        lastDragWindowPoint = nil
        if panEnabled, let win = window,
           NSPointInRect(win.mouseLocationOutsideOfEventStream, convert(bounds, to: nil)) {
            NSCursor.openHand.set()
        } else {
            NSCursor.arrow.set()
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let img = image else { return }
        let imgSize = img.size
        let rect = NSRect(
            x: (bounds.width - imgSize.width) / 2,
            y: (bounds.height - imgSize.height) / 2,
            width: imgSize.width,
            height: imgSize.height
        )
        imageDrawRect = rect

        // Transparent cutout backing: subtle light checkerboard clipped to the image rect.
        if showCheckerboard {
            drawCheckerboard(in: rect)
        }

        // Draw the image with a drop shadow cast by its own (possibly rotated)
        // silhouette. We must NOT fill a white rectangle behind it: when the
        // image is rotated by a free angle its bounding box has transparent
        // corners, and a white backing would show through as white triangles.
        // Applying the shadow to the image draw makes the shadow follow the
        // real, tilted shape and leaves the corners transparent (canvas shows
        // through).
        if let ctx = NSGraphicsContext.current?.cgContext {
            ctx.saveGState()
            // Live trackpad-rotate preview: rotate the drawing context around
            // the image center by the in-progress delta. This is a cheap GPU
            // transform — no Core Image re-render per frame — so the gesture
            // stays fluid. The real EditStack render happens once on gesture
            // end. (Corners may clip transiently for big angles; fine for a
            // preview.)
            if abs(liveRotateDegrees) > 0.0001 {
                // This view is flipped (y-down), so a positive CGContext
                // rotation appears clockwise on screen — matching the Core
                // Image renderer's clockwise-positive convention. So preview
                // and final render rotate the same way for the same value.
                ctx.translateBy(x: rect.midX, y: rect.midY)
                ctx.rotate(by: liveRotateDegrees * .pi / 180.0)
                ctx.translateBy(x: -rect.midX, y: -rect.midY)
            }
            ctx.setShadow(offset: CGSize(width: 0, height: -3),
                          blur: 12,
                          color: NSColor.black.withAlphaComponent(0.45).cgColor)
            img.draw(in: rect,
                     from: .zero,
                     operation: .sourceOver,
                     fraction: 1.0,
                     respectFlipped: true,
                     hints: [.interpolation: NSImageInterpolation.high.rawValue])
            ctx.restoreGState()
        } else {
            img.draw(in: rect,
                     from: .zero,
                     operation: .sourceOver,
                     fraction: 1.0,
                     respectFlipped: true,
                     hints: [.interpolation: NSImageInterpolation.high.rawValue])
        }

        if let crop = cropEditState {
            drawCropOverlay(crop: crop, in: rect)
        }
        if let mode = subjectMode {
            drawSubjectOverlay(mode: mode, in: rect)
        }
        if blurDrawEnabled, let start = blurDragStart, let end = blurDragCurrent {
            let dragRect = CGRect(
                x: min(start.x, end.x),
                y: min(start.y, end.y),
                width: abs(end.x - start.x),
                height: abs(end.y - start.y)
            )
            if dragRect.width > 1, dragRect.height > 1 {
                let path = (blurShape == .ellipse)
                    ? NSBezierPath(ovalIn: dragRect)
                    : NSBezierPath(roundedRect: dragRect, xRadius: min(dragRect.width, dragRect.height) * 0.06, yRadius: min(dragRect.width, dragRect.height) * 0.06)
                NSColor.white.withAlphaComponent(0.18).setFill()
                path.fill()
                path.lineWidth = 1.5
                path.setLineDash([5, 4], count: 2, phase: 0)
                NSColor.white.withAlphaComponent(0.95).setStroke()
                path.stroke()
            }
        }
    }

    private static let checkerboardPatternColor: NSColor = {
        let cell: CGFloat = 12
        let size = NSSize(width: cell * 2, height: cell * 2)
        let img = NSImage(size: size)
        img.lockFocus()
        NSColor(white: 0.90, alpha: 1).setFill()
        NSRect(origin: .zero, size: size).fill()
        NSColor(white: 0.78, alpha: 1).setFill()
        NSRect(x: 0, y: 0, width: cell, height: cell).fill()
        NSRect(x: cell, y: cell, width: cell, height: cell).fill()
        img.unlockFocus()
        return NSColor(patternImage: img)
    }()

    private func drawCheckerboard(in rect: CGRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.saveGState()
        // Keep checkerboard cells readable on screen regardless of image magnification.
        let scale = max(0.05, screenScale)
        ctx.clip(to: rect)
        ctx.translateBy(x: rect.minX, y: rect.minY)
        ctx.scaleBy(x: 1.0 / scale, y: 1.0 / scale)
        Self.checkerboardPatternColor.setFill()
        let scaledRect = CGRect(x: 0, y: 0, width: rect.width * scale, height: rect.height * scale)
        scaledRect.fill()
        ctx.restoreGState()
    }

    private func drawSubjectOverlay(mode: CutoutBrushMode, in imgRect: CGRect) {
        switch mode {
        case .pick:
            guard let overlay = subjectOverlay else { return }
            // Brief lift pulse when subjects are first detected.
            let elapsed = Date().timeIntervalSince(overlay.createdAt)
            if elapsed < 0.85 {
                let t = elapsed / 0.85
                let alpha = CGFloat(sin(t * .pi)) * 0.34
                if alpha > 0.01 {
                    let labels = selectedSubjectLabels.isEmpty ? overlay.analysis.allInstances : selectedSubjectLabels
                    for label in labels {
                        if let tint = overlay.addTints[label] {
                            tint.draw(in: imgRect, from: .zero, operation: .sourceOver,
                                      fraction: alpha, respectFlipped: true,
                                      hints: [.interpolation: NSImageInterpolation.high.rawValue])
                        }
                    }
                }
            }
            // Hover highlight.
            if hoveredSubjectLabel != 0 {
                let isSelected = selectedSubjectLabels.contains(hoveredSubjectLabel)
                let showRemove = isSelected && !optionHeld
                let tint = showRemove ? overlay.removeTints[hoveredSubjectLabel]
                                      : overlay.addTints[hoveredSubjectLabel]
                tint?.draw(in: imgRect, from: .zero, operation: .sourceOver,
                           fraction: 0.28, respectFlipped: true,
                           hints: [.interpolation: NSImageInterpolation.high.rawValue])
            }
        case .add, .erase:
            // Live stroke preview.
            if !activeStrokePoints.isEmpty {
                let long = max(imgRect.width, imgRect.height)
                let radius = max(1, CGFloat(activeStrokeRadiusNorm) * long)
                let strokeColor = (mode == .erase)
                    ? NSColor.systemRed.withAlphaComponent(0.45)
                    : NSColor.controlAccentColor.withAlphaComponent(0.45)
                let pts = activeStrokePoints.map {
                    CGPoint(x: imgRect.minX + CGFloat($0.x) * imgRect.width,
                            y: imgRect.minY + CGFloat($0.y) * imgRect.height)
                }
                if pts.count == 1 {
                    let dot = NSBezierPath(ovalIn: CGRect(x: pts[0].x - radius, y: pts[0].y - radius,
                                                          width: radius * 2, height: radius * 2))
                    strokeColor.setFill()
                    dot.fill()
                } else {
                    let path = NSBezierPath()
                    path.move(to: pts[0])
                    for pt in pts.dropFirst() { path.line(to: pt) }
                    path.lineWidth = radius * 2
                    path.lineCapStyle = .round
                    path.lineJoinStyle = .round
                    strokeColor.setStroke()
                    path.stroke()
                }
            }
            // Circular brush ring at the pointer position (constant size in screen points).
            if let cursor = brushCursorPoint {
                let d = cutoutBrushSize / screenScale
                let ringRect = CGRect(x: cursor.x - d / 2, y: cursor.y - d / 2, width: d, height: d)
                let ring = NSBezierPath(ovalIn: ringRect)
                ring.lineWidth = 2.0 / screenScale
                NSColor.black.withAlphaComponent(0.55).setStroke()
                ring.stroke()
                ring.lineWidth = 1.0 / screenScale
                (mode == .erase ? NSColor.systemRed : NSColor.white).setStroke()
                ring.stroke()
            }
        }
    }

    private func drawCropOverlay(crop: CropEditState, in imgRect: CGRect) {
        // Crop rect in canvas coords (the image inside CanvasNSView is drawn
        // 1:1, so crop pixel coords map directly into imgRect with offset).
        let cr = canvasRect(forImageRect: crop.rect, in: imgRect)

        // Dim mask outside the crop.
        let outside = NSBezierPath(rect: imgRect)
        outside.append(NSBezierPath(rect: cr).reversed)
        NSColor(white: 0, alpha: 0.5).setFill()
        outside.fill()

        // Everything below is sized in SCREEN points and converted, so the
        // handles look and grab the same at any zoom.
        let k = 1 / screenScale

        // Crop border.
        let borderColor = NSColor.white
        borderColor.setStroke()
        let border = NSBezierPath(rect: cr)
        border.lineWidth = 1.5 * k
        border.stroke()

        // Rule-of-thirds guides.
        NSColor(white: 1, alpha: 0.4).setStroke()
        let thirds = NSBezierPath()
        thirds.lineWidth = 0.75 * k
        for i in 1...2 {
            let x = cr.minX + cr.width * CGFloat(i) / 3.0
            thirds.move(to: NSPoint(x: x, y: cr.minY))
            thirds.line(to: NSPoint(x: x, y: cr.maxY))
            let y = cr.minY + cr.height * CGFloat(i) / 3.0
            thirds.move(to: NSPoint(x: cr.minX, y: y))
            thirds.line(to: NSPoint(x: cr.maxX, y: y))
        }
        thirds.stroke()

        // Corner handles (bigger) and edge mid handles (smaller).
        NSColor.white.setFill()
        NSColor.black.withAlphaComponent(0.6).setStroke()
        let corners: [CropHandle] = [.topLeft, .topRight, .bottomLeft, .bottomRight]
        let edges:   [CropHandle] = [.topMid, .bottomMid, .midLeft, .midRight]
        for h in corners {
            let center = handleCenter(h, in: cr)
            let s: CGFloat = 12 * k
            let r = NSRect(x: center.x - s / 2, y: center.y - s / 2,
                           width: s, height: s)
            let p = NSBezierPath(roundedRect: r, xRadius: 2 * k, yRadius: 2 * k)
            p.fill()
            p.lineWidth = 1 * k
            p.stroke()
        }
        for h in edges {
            let center = handleCenter(h, in: cr)
            // Edge handles drawn as a small pill perpendicular to their axis.
            let isHorizontal = (h == .topMid || h == .bottomMid)
            let w: CGFloat = (isHorizontal ? 24 : 8) * k
            let hgt: CGFloat = (isHorizontal ? 8 : 24) * k
            let r = NSRect(x: center.x - w / 2, y: center.y - hgt / 2,
                           width: w, height: hgt)
            let p = NSBezierPath(roundedRect: r, xRadius: 3 * k, yRadius: 3 * k)
            p.fill()
            p.lineWidth = 1 * k
            p.stroke()
        }
    }

    private func canvasRect(forImageRect ir: CGRect, in imgRect: CGRect) -> CGRect {
        // ir is in image-pixel coords (origin top-left of image, y-down).
        return CGRect(x: imgRect.minX + ir.minX,
                      y: imgRect.minY + ir.minY,
                      width: ir.width,
                      height: ir.height)
    }

    private func handleCenter(_ h: CropHandle, in r: CGRect) -> CGPoint {
        switch h {
        case .topLeft:     return CGPoint(x: r.minX, y: r.minY)
        case .topMid:      return CGPoint(x: r.midX, y: r.minY)
        case .topRight:    return CGPoint(x: r.maxX, y: r.minY)
        case .midLeft:     return CGPoint(x: r.minX, y: r.midY)
        case .midRight:    return CGPoint(x: r.maxX, y: r.midY)
        case .bottomLeft:  return CGPoint(x: r.minX, y: r.maxY)
        case .bottomMid:   return CGPoint(x: r.midX, y: r.maxY)
        case .bottomRight: return CGPoint(x: r.maxX, y: r.maxY)
        case .interior:    return CGPoint(x: r.midX, y: r.midY)
        }
    }

    private var activeCropHandle: CropHandle?
    private var dragStartCropRect: CGRect = .zero
    private var dragStartCanvasPoint: CGPoint = .zero

    private func cropHandleHitTest(at point: CGPoint, crop: CropEditState) -> CropHandle? {
        let cr = canvasRect(forImageRect: crop.rect, in: imageDrawRect)
        // Test corners first (priority over edges), then edges.
        let hitR: CGFloat = 18 / screenScale
        let order: [CropHandle] = [.topLeft, .topRight, .bottomLeft, .bottomRight,
                                    .topMid, .bottomMid, .midLeft, .midRight]
        for h in order {
            let c = handleCenter(h, in: cr)
            if abs(point.x - c.x) <= hitR && abs(point.y - c.y) <= hitR {
                return h
            }
        }
        if cr.contains(point) { return .interior }
        return nil
    }

    private func applyCropDrag(handle: CropHandle, currentCanvasPoint p: CGPoint,
                                crop: CropEditState) {
        let dx = p.x - dragStartCanvasPoint.x
        let dy = p.y - dragStartCanvasPoint.y
        let imgSize = crop.imageSize
        let minSize: CGFloat = min(16 / screenScale, imgSize.width, imgSize.height)

        var r = dragStartCropRect
        let aspect = crop.aspect.ratio(imageSize: imgSize)

        switch handle {
        case .interior:
            r.origin.x += dx
            r.origin.y += dy
            r.origin.x = max(0, min(imgSize.width - r.width, r.origin.x))
            r.origin.y = max(0, min(imgSize.height - r.height, r.origin.y))

        case .topLeft, .topRight, .bottomLeft, .bottomRight:
            // Anchor = opposite corner.
            let anchor: CGPoint
            switch handle {
            case .topLeft:     anchor = CGPoint(x: r.maxX, y: r.maxY)
            case .topRight:    anchor = CGPoint(x: r.minX, y: r.maxY)
            case .bottomLeft:  anchor = CGPoint(x: r.maxX, y: r.minY)
            case .bottomRight: anchor = CGPoint(x: r.minX, y: r.minY)
            default: anchor = .zero
            }
            // Free corner = drag-point + delta.
            var freeX: CGFloat
            var freeY: CGFloat
            switch handle {
            case .topLeft:     freeX = r.minX + dx; freeY = r.minY + dy
            case .topRight:    freeX = r.maxX + dx; freeY = r.minY + dy
            case .bottomLeft:  freeX = r.minX + dx; freeY = r.maxY + dy
            case .bottomRight: freeX = r.maxX + dx; freeY = r.maxY + dy
            default: freeX = 0; freeY = 0
            }
            // Clamp to image bounds.
            freeX = max(0, min(imgSize.width, freeX))
            freeY = max(0, min(imgSize.height, freeY))

            var w = abs(freeX - anchor.x)
            var h = abs(freeY - anchor.y)

            if let aspect, aspect > 0 {
                // Pick whichever candidate keeps the user feeling natural:
                // the one whose ratio is closer to or above the target wins.
                let wFromH = h * aspect
                if wFromH > w { w = wFromH } else { h = w / aspect }
                // Also clamp so anchored corner doesn't push past image bounds.
                // Determine sign of expansion from anchor.
                let dirX: CGFloat = freeX >= anchor.x ? 1 : -1
                let dirY: CGFloat = freeY >= anchor.y ? 1 : -1
                let maxW = dirX > 0 ? imgSize.width - anchor.x : anchor.x
                let maxH = dirY > 0 ? imgSize.height - anchor.y : anchor.y
                if w > maxW { w = maxW; h = w / aspect }
                if h > maxH { h = maxH; w = h * aspect }
                w = max(minSize, w)
                h = max(minSize, h)
                let signX: CGFloat = dirX
                let signY: CGFloat = dirY
                let newFreeX = anchor.x + signX * w
                let newFreeY = anchor.y + signY * h
                r = CGRect(x: min(anchor.x, newFreeX),
                           y: min(anchor.y, newFreeY),
                           width: w, height: h)
            } else {
                w = max(minSize, w)
                h = max(minSize, h)
                r = CGRect(x: min(anchor.x, freeX),
                           y: min(anchor.y, freeY),
                           width: w, height: h)
            }

        case .topMid:
            let newMinY = max(0, min(r.maxY - minSize, r.minY + dy))
            r = CGRect(x: r.minX, y: newMinY,
                       width: r.width, height: r.maxY - newMinY)
        case .bottomMid:
            let newMaxY = max(r.minY + minSize, min(imgSize.height, r.maxY + dy))
            r = CGRect(x: r.minX, y: r.minY,
                       width: r.width, height: newMaxY - r.minY)
        case .midLeft:
            let newMinX = max(0, min(r.maxX - minSize, r.minX + dx))
            r = CGRect(x: newMinX, y: r.minY,
                       width: r.maxX - newMinX, height: r.height)
        case .midRight:
            let newMaxX = max(r.minX + minSize, min(imgSize.width, r.maxX + dx))
            r = CGRect(x: r.minX, y: r.minY,
                       width: newMaxX - r.minX, height: r.height)
        }

        crop.rect = r
        needsDisplay = true
    }
}

/// ClipView that clamps the scroll origin so the image always intersects
/// the viewport by at least `minOverlap` on each axis. Applies uniformly to
/// trackpad scroll, mouse drag pan, and programmatic scrolls.
final class CanvasClipView: NSClipView {
    /// Image rect in document (canvas) coordinates. Set by the canvas.
    var imageRect: CGRect = .zero

    override func constrainBoundsRect(_ proposedBounds: NSRect) -> NSRect {
        var bounds = super.constrainBoundsRect(proposedBounds)
        guard imageRect.width > 0, imageRect.height > 0,
              bounds.width > 0, bounds.height > 0 else {
            return bounds
        }
        // We want a consistent visible overlap regardless of zoom, so express
        // the minimum overlap in screen points and convert to doc-points.
        let mag = enclosingScrollView?.magnification ?? 1.0
        let minOverlapScreen: CGFloat = 80
        let minOverlapDoc = minOverlapScreen / max(mag, 0.0001)
        let minSide = min(imageRect.width, imageRect.height)
        // Cap at half the smaller side so it never exceeds image dimensions.
        let overlap = min(minOverlapDoc, minSide * 0.5)

        let maxX = imageRect.maxX - overlap
        let minX = imageRect.minX + overlap - bounds.width
        let maxY = imageRect.maxY - overlap
        let minY = imageRect.minY + overlap - bounds.height

        // If image fits entirely (viewport bigger than image with the overlap
        // requirement), keep image visible by clamping origin so image rect is
        // wholly inside the viewport.
        bounds.origin.x = (minX <= maxX) ? max(minX, min(maxX, bounds.origin.x)) : bounds.origin.x
        bounds.origin.y = (minY <= maxY) ? max(minY, min(maxY, bounds.origin.y)) : bounds.origin.y
        return bounds
    }
}

final class CanvasScrollView: NSScrollView {
    var onResize: (() -> Void)?
    private var lastReportedSize: NSSize = .zero

    private func reportIfChanged() {
        if frame.size != lastReportedSize, frame.size.width > 0, frame.size.height > 0 {
            lastReportedSize = frame.size
            onResize?()
        }
    }

    override func tile() {
        super.tile()
        reportIfChanged()
    }

    override func layout() {
        super.layout()
        reportIfChanged()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        reportIfChanged()
    }

    override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        reportIfChanged()
    }
}

struct ImageCanvasView: NSViewRepresentable {
    let image: NSImage
    @Binding var zoom: CGFloat
    let initialZoomMode: InitialZoom
    let tool: EditorTool
    let documentID: UUID
    let viewportSize: CGSize
    /// Bumped by the toolbar's "View" menu to force a re-fit on demand.
    let forceFitNonce: Int
    /// When true, every viewport resize re-applies the current zoom mode
    /// even if the user has manually panned/zoomed.
    let alwaysRefitOnResize: Bool
    /// Active crop editing state, or nil if not in crop mode.
    let cropEditState: CropEditState?
    var blurShape: BlurShape = .rect
    var onAddBlurRegion: ((CGRect) -> Void)? = nil
    var showCheckerboard: Bool = false
    var subjectMode: CutoutBrushMode? = nil
    var subjectOverlay: SubjectOverlay? = nil
    var selectedSubjectLabels: IndexSet = IndexSet()
    var cutoutBrushSize: CGFloat = 36
    var onClickSubject: ((NormPoint, Bool) -> Void)? = nil
    var onAddCutoutStroke: (([NormPoint], Double, Bool) -> Void)? = nil
    var onDragSticker: (() -> URL?)? = nil
    /// Called with an incremental clockwise-positive degree delta from the
    /// trackpad two-finger rotate gesture (only while the Rotate tool is on).
    var onRotate: ((CGFloat) -> Void)? = nil
    /// Keys pressed while the canvas has focus.
    var onKey: ((CanvasKey) -> Bool)? = nil

    final class Coordinator {
        /// The latest version of the view struct. AppKit callbacks that
        /// outlive one SwiftUI update (resize, end of pinch) read it from here;
        /// capturing `self` in makeNSView froze them on the first image, zoom
        /// mode and crop state forever.
        var parent: ImageCanvasView
        var fittedDocumentID: UUID?
        var lastDocumentID: UUID?
        var userInteracted = false
        var lastViewportSize: CGSize = .zero
        var lastForceFitNonce: Int = 0
        var magnifyObserver: NSObjectProtocol?

        init(parent: ImageCanvasView) { self.parent = parent }
    }

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = CanvasScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        // Pinch-zoom competes physically with the two-finger rotate gesture
        // (fingers that rotate also pinch slightly), so turn magnification off
        // while the Rotate tool is active. Re-enabled in updateNSView.
        scroll.allowsMagnification = (tool != .rotate)
        scroll.minMagnification = 0.02
        scroll.maxMagnification = 32
        scroll.backgroundColor = NSColor(white: 0.12, alpha: 1.0)
        scroll.drawsBackground = true
        scroll.borderType = .noBorder

        // Replace the default clipView with our clamping one.
        let clamping = CanvasClipView()
        clamping.drawsBackground = true
        clamping.backgroundColor = scroll.backgroundColor
        scroll.contentView = clamping

        let canvas = CanvasNSView()
        canvas.image = image
        canvas.panEnabled = (tool == .hand)
        canvas.blurDrawEnabled = (tool == .blur)
        canvas.blurShape = blurShape
        canvas.onAddBlurRegion = onAddBlurRegion
        canvas.showCheckerboard = showCheckerboard
        canvas.subjectMode = subjectMode
        canvas.subjectOverlay = subjectOverlay
        canvas.selectedSubjectLabels = selectedSubjectLabels
        canvas.cutoutBrushSize = cutoutBrushSize
        canvas.onClickSubject = onClickSubject
        canvas.onAddCutoutStroke = onAddCutoutStroke
        canvas.onDragSticker = onDragSticker
        canvas.rotationEnabled = (tool == .rotate)
        canvas.onRotateCommit = onRotate
        canvas.onKey = onKey
        canvas.cropEditState = cropEditState
        let cFrame = Self.canvasFrame(for: image, in: scroll.contentView.bounds.size)
        canvas.frame = cFrame
        Self.updateImageRect(clipView: clamping, canvasFrame: cFrame, image: image)
        canvas.onUserInteract = { [weak coord = context.coordinator] in
            coord?.userInteracted = true
        }
        scroll.documentView = canvas

        scroll.contentView.postsBoundsChangedNotifications = true
        scroll.contentView.postsFrameChangedNotifications = true

        let coord = context.coordinator
        coord.magnifyObserver = NotificationCenter.default.addObserver(
            forName: NSScrollView.didEndLiveMagnifyNotification,
            object: scroll,
            queue: .main
        ) { [weak coord, weak scroll] _ in
            guard let coord, let scroll else { return }
            coord.parent.zoom = scroll.magnification
            coord.userInteracted = true
            // The handles are sized for the old magnification.
            scroll.documentView?.needsDisplay = true
        }

        // Auto re-fit / re-center on viewport resize until user manually interacts.
        scroll.onResize = { [weak scroll, weak coord] in
            guard let scroll, let coord else { return }
            if !coord.userInteracted {
                coord.parent.applyInitialFit(scroll: scroll)
            } else {
                Self.ensureImageVisible(scroll: scroll)
            }
        }

        return scroll
    }

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: Coordinator) {
        if let token = coordinator.magnifyObserver {
            NotificationCenter.default.removeObserver(token)
            coordinator.magnifyObserver = nil
        }
        (scroll as? CanvasScrollView)?.onResize = nil
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let canvas = scroll.documentView as? CanvasNSView else { return }
        let coord = context.coordinator
        coord.parent = self

        canvas.panEnabled = (tool == .hand)
        canvas.blurDrawEnabled = (tool == .blur)
        canvas.blurShape = blurShape
        canvas.onAddBlurRegion = onAddBlurRegion
        canvas.showCheckerboard = showCheckerboard
        canvas.subjectMode = subjectMode
        canvas.subjectOverlay = subjectOverlay
        canvas.selectedSubjectLabels = selectedSubjectLabels
        canvas.cutoutBrushSize = cutoutBrushSize
        canvas.onClickSubject = onClickSubject
        canvas.onAddCutoutStroke = onAddCutoutStroke
        canvas.onDragSticker = onDragSticker
        canvas.rotationEnabled = (tool == .rotate)
        canvas.onRotateCommit = onRotate
        canvas.onKey = onKey
        // Keep pinch-zoom out of the way of the rotate gesture.
        let wantMagnify = (tool != .rotate)
        if scroll.allowsMagnification != wantMagnify {
            scroll.allowsMagnification = wantMagnify
        }
        // Entering or leaving the crop tool refits (entering leaves a margin
        // so the corner handles are reachable). It is keyed on the crop STATE,
        // not the tool, because the state arrives asynchronously with an
        // image of a different size.
        let cropToggled = (canvas.cropEditState == nil) != (cropEditState == nil)
        if canvas.cropEditState !== cropEditState {
            canvas.cropEditState = cropEditState
        }

        let docChanged = coord.lastDocumentID != documentID
        coord.lastDocumentID = documentID

        if canvas.image !== image {
            let oldSize = canvas.image?.size ?? .zero
            canvas.image = image
            // Only refit frame + state if it's actually a new document.
            // A re-render of the same document (slider tick) keeps zoom & pan.
            if docChanged {
                let cFrame = Self.canvasFrame(for: image, in: scroll.contentView.bounds.size)
                canvas.frame = cFrame
                if let clip = scroll.contentView as? CanvasClipView {
                    Self.updateImageRect(clipView: clip, canvasFrame: cFrame, image: image)
                }
                coord.fittedDocumentID = nil
                coord.userInteracted = false
                // A freshly shown document takes the keyboard (arrows page
                // through the folder) unless the user is typing somewhere.
                DispatchQueue.main.async { [weak canvas] in
                    guard let canvas, let window = canvas.window else { return }
                    if !(window.firstResponder is NSTextView) {
                        window.makeFirstResponder(canvas)
                    }
                }
            } else if oldSize != image.size {
                // Same document, different geometry (crop applied, crop tool
                // showing the uncropped image, before/after). The padding was
                // sized for the old image and may now be too small to hold the
                // new one, so rebuild the frame, keeping the view centred on
                // the same point relative to the image centre.
                Self.reframe(scroll: scroll, canvas: canvas, for: image)
            }
        }

        let viewportChanged = abs(coord.lastViewportSize.width - viewportSize.width) > 0.5 ||
                              abs(coord.lastViewportSize.height - viewportSize.height) > 0.5
        coord.lastViewportSize = viewportSize

        let forceFit = forceFitNonce != coord.lastForceFitNonce || cropToggled
        coord.lastForceFitNonce = forceFitNonce

        if coord.fittedDocumentID != documentID {
            scheduleInitialFit(scroll: scroll, coordinator: coord)
        } else if forceFit {
            DispatchQueue.main.async { [weak coord] in
                guard let coord else { return }
                coord.userInteracted = false
                coord.parent.applyInitialFit(scroll: scroll)
            }
        } else if viewportChanged {
            // SwiftUI told us the viewport changed (window resize, splitter drag).
            DispatchQueue.main.async { [weak coord] in
                guard let coord else { return }
                let p = coord.parent
                if p.alwaysRefitOnResize || !coord.userInteracted {
                    if p.alwaysRefitOnResize {
                        coord.userInteracted = false
                    }
                    p.applyInitialFit(scroll: scroll)
                } else {
                    Self.ensureImageVisible(scroll: scroll)
                }
            }
        } else if abs(scroll.magnification - zoom) > 0.001 {
            scroll.magnification = zoom
            coord.userInteracted = true
            canvas.needsDisplay = true
        }
    }

    private func scheduleInitialFit(scroll: NSScrollView, coordinator: Coordinator) {
        DispatchQueue.main.async { [weak coordinator] in
            guard let coordinator else { return }
            let viewport = scroll.contentView.bounds.size
            if viewport.width < 2 || viewport.height < 2 {
                // Layout not ready yet — retry on next runloop turn.
                coordinator.parent.scheduleInitialFit(scroll: scroll, coordinator: coordinator)
                return
            }
            coordinator.parent.applyInitialFit(scroll: scroll)
            coordinator.fittedDocumentID = coordinator.parent.documentID
        }
    }

    private static func canvasFrame(for image: NSImage, in viewport: CGSize) -> NSRect {
        let imgSize = image.size
        let pad = max(2000,
                      max(viewport.width, viewport.height) * 2,
                      max(imgSize.width, imgSize.height))
        let w = imgSize.width + pad * 2
        let h = imgSize.height + pad * 2
        return NSRect(x: 0, y: 0, width: w, height: h)
    }

    private static func reframe(scroll: NSScrollView, canvas: NSView, for image: NSImage) {
        let clip = scroll.contentView
        let oldCenter = NSPoint(x: canvas.bounds.midX, y: canvas.bounds.midY)
        let visibleCenter = NSPoint(x: clip.bounds.midX, y: clip.bounds.midY)
        let offset = NSPoint(x: visibleCenter.x - oldCenter.x, y: visibleCenter.y - oldCenter.y)

        let viewport = NSSize(width: scroll.frame.width / max(scroll.magnification, 0.0001),
                              height: scroll.frame.height / max(scroll.magnification, 0.0001))
        let cFrame = canvasFrame(for: image, in: viewport)
        canvas.frame = cFrame
        if let c = clip as? CanvasClipView {
            updateImageRect(clipView: c, canvasFrame: cFrame, image: image)
        }
        let newCenter = NSPoint(x: cFrame.midX, y: cFrame.midY)
        let size = clip.bounds.size
        let origin = NSPoint(x: newCenter.x + offset.x - size.width / 2,
                             y: newCenter.y + offset.y - size.height / 2)
        let clamped = clip.constrainBoundsRect(NSRect(origin: origin, size: size))
        clip.scroll(to: clamped.origin)
        scroll.reflectScrolledClipView(clip)
    }

    fileprivate func applyInitialFit(scroll: NSScrollView) {
        let viewportPoints = scroll.frame.size
        let imgSize = image.size
        guard viewportPoints.width > 0, viewportPoints.height > 0,
              imgSize.width > 0, imgSize.height > 0 else { return }

        // viewportPoints is screen-space (independent of magnification).
        let fitMag = min(viewportPoints.width / imgSize.width,
                         viewportPoints.height / imgSize.height)
        let fillMag = max(viewportPoints.width / imgSize.width,
                          viewportPoints.height / imgSize.height)

        var mag: CGFloat
        switch initialZoomMode {
        case .fit: mag = min(1.0, fitMag)
        case .actual: mag = 1.0
        case .fill: mag = fillMag
        }
        // Leave margin around the image when in crop mode so corner handles
        // are easily reachable, not hugging the viewport edge.
        if cropEditState != nil {
            mag *= 0.9
        }
        scroll.magnification = mag
        zoom = mag

        guard let canvas = scroll.documentView else { return }
        // After setting magnification, contentView.bounds.size is in doc coords
        // (= viewport / mag). Center on canvas mid.
        let visible = scroll.contentView.bounds.size
        let canvasCenter = NSPoint(x: canvas.bounds.midX, y: canvas.bounds.midY)
        let origin = NSPoint(
            x: canvasCenter.x - visible.width / 2,
            y: canvasCenter.y - visible.height / 2
        )
        scroll.contentView.scroll(to: origin)
        scroll.reflectScrolledClipView(scroll.contentView)
        canvas.needsDisplay = true
    }

    private static func ensureImageVisible(scroll: NSScrollView) {
        // With CanvasClipView's constrainBoundsRect, the image is always at
        // least minOverlap visible. Re-tickle the clipView so it re-clamps
        // its current origin under the new viewport size.
        let origin = scroll.contentView.bounds.origin
        scroll.contentView.scroll(to: origin)
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    private static func updateImageRect(clipView: CanvasClipView,
                                         canvasFrame: NSRect,
                                         image: NSImage) {
        let imgSize = image.size
        clipView.imageRect = NSRect(
            x: (canvasFrame.width - imgSize.width) / 2,
            y: (canvasFrame.height - imgSize.height) / 2,
            width: imgSize.width,
            height: imgSize.height
        )
    }
}
