//
//  MacCaretView.swift
//  
// Implements the caret in the Mac caret view
// TODO: looks like I can kill sub now. unless it can be used to draw a border when out of focus
//
//  Created by Miguel de Icaza on 3/20/20.
//

#if os(macOS)
import Foundation
import AppKit
import CoreText
import CoreGraphics
import QuartzCore

// The CaretView is used to show the cursor
class CaretView: NSView, CALayerDelegate {
    private static let blinkAnimationKey = "cursorBlink"
    private static let movementAnimationKey = "cursorMovement"
    // Quadratic ease-out, 1 - (1 - t)², for short cursor slides.
    private static let slideTiming = CAMediaTimingFunction(controlPoints: 1.0 / 3, 2.0 / 3, 2.0 / 3, 1)

    weak var terminal: TerminalView?
    var ctline: CTLine?
    /// Cell width of the character currently under the caret (2 for full-width
    /// CJK). Used to center its glyph within the caret, matching the text.
    var glyphColumnWidth: Int = 1
    var powerlineCodePoint: UInt32?
    var bgColor: CGColor
    var effects = CursorEffects() {
        didSet {
            guard effects != oldValue else { return }
            layer?.removeAnimation(forKey: Self.movementAnimationKey)
            updateCursorStyle()
        }
    }
    var tracksFocus = true {
        didSet {
            updateCursorStyle()
        }
    }
    
    public init (frame: CGRect, cursorStyle: CursorStyle, terminal: TerminalView)
    {
        self.terminal = terminal
        style = cursorStyle
        bgColor = caretColor.cgColor
        super.init(frame: frame)
        wantsLayer = true

        updateView()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    // Enable transparency support for the cursor (matches iOS behavior)
    override func makeBackingLayer() -> CALayer {
        let layer = super.makeBackingLayer()
        layer.isOpaque = false
        layer.backgroundColor = NSColor.clear.cgColor
        return layer
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateCursorStyle()
    }
    
    func setText (ch: CharData) {
        glyphColumnWidth = max(1, Int(ch.width))
        let hideBlinkingText = terminal?.textBlinkVisible == false
            && ch.attribute.style.contains(.blink)
        if hideBlinkingText {
            powerlineCodePoint = nil
        } else {
            powerlineCodePoint = PowerlineRenderer.glyph(for: UInt32(ch.code)) == nil
                ? nil : UInt32(ch.code)
        }
        let character = hideBlinkingText ? " " : (terminal?.terminal.getCharacter(for: ch) ?? " ")
        let res = NSAttributedString (
            string: UnicodeUtil.textPresentationAdjusted (character),
            attributes: terminal?.getAttributedValue(ch.attribute,
                                                      usingFg: terminal?.effectiveCaretColor ?? caretColor,
                                                      andBg: terminal?.effectiveCaretTextColor ?? NSColor.black))
        ctline = CTLineCreateWithAttributedString(res)

        setNeedsDisplay(bounds)
    }
    
    var style: CursorStyle {
        didSet {
            guard style != oldValue else { return }
            layer?.removeAnimation(forKey: Self.movementAnimationKey)
            updateCursorStyle ()
        }
    }
    
    func updateCursorStyle () {
        guard let terminal, !terminal.isUsingMetalRenderer else { return }
        isHidden = effects.hidesWhenUnfocused && !terminal.hasFocus
        if !canAnimate || !terminal.hasFocus {
            layer?.removeAnimation(forKey: Self.movementAnimationKey)
        }
        updateBlinkAnimation()
        updateView ()
    }

    private var canAnimate: Bool {
        window != nil && !isHidden && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    private func updateBlinkAnimation() {
        guard let layer else { return }
        layer.removeAnimation(forKey: Self.blinkAnimationKey)
        layer.opacity = 1
        guard style.blinks, canAnimate, !tracksFocus || terminal?.hasFocus == true else { return }

        let blink = CAKeyframeAnimation(keyPath: #keyPath(CALayer.opacity))
        if effects.smoothBlink {
            effects.blinkTiming.apply(to: blink)
        } else {
            blink.duration = 1.4
            blink.values = [1, 0]
            blink.keyTimes = [0, 0.5, 1]
            blink.calculationMode = .discrete
        }
        blink.repeatCount = .infinity
        layer.add(blink, forKey: Self.blinkAnimationKey)
    }

    func noteTyping() {
        if style.blinks { updateBlinkAnimation() }
    }

    func move(to target: CGRect, cellSize: CGSize, animated: Bool) {
        let previous = frame
        // A layout pass may revisit the same frame while the caret is sliding.
        guard previous != target else { return }

        let layer = self.layer
        // A new move can arrive before the previous one has reached its target.
        // Only sample the presentation position when a movement is in flight.
        let visibleOffset: CGPoint
        if let layer, layer.animation(forKey: Self.movementAnimationKey) != nil,
           let position = layer.presentation()?.position {
            visibleOffset = CGPoint(x: position.x - layer.position.x, y: position.y - layer.position.y)
        } else {
            visibleOffset = .zero
        }
        frame = target
        guard let layer, let terminal, terminal.hasFocus, canAnimate, animated,
              cellSize.width > 0, cellSize.height > 0 else {
            layer?.removeAnimation(forKey: Self.movementAnimationKey)
            return
        }

        let columns = abs(target.minX - previous.minX) / cellSize.width
        let rows = abs(target.minY - previous.minY) / cellSize.height
        let interactive = terminal.terminal.isCurrentBufferAlternate || terminal.terminal.mouseMode != .off
        let stretch = style.isBlock && effects.animatesLargeMoves && (columns >= 3 || rows >= 2)
            && (!effects.largeMovesOnlyInInteractiveApps || interactive)
        // A single wide character can move the cursor by two columns.
        let slide = !style.isBlock && effects.smoothTyping && rows == 0 && columns > 0 && columns <= 2.01
        guard stretch || slide else {
            layer.removeAnimation(forKey: Self.movementAnimationKey)
            return
        }

        let travel = CABasicAnimation(keyPath: #keyPath(CALayer.position))
        travel.isAdditive = true
        travel.fromValue = NSValue(point: CGPoint(
            x: (slide ? previous.minX - target.minX : previous.midX - target.midX) + visibleOffset.x,
            y: previous.midY - target.midY + visibleOffset.y))
        travel.toValue = NSValue(point: .zero)
        travel.duration = slide ? 0.05 : 0.16
        travel.timingFunction = slide ? Self.slideTiming : CAMediaTimingFunction(name: .easeOut)

        if stretch {
            let scale = CAKeyframeAnimation(keyPath: columns >= rows ? "transform.scale.x" : "transform.scale.y")
            scale.values = [1, 1.65, 1]
            scale.duration = travel.duration
            let group = CAAnimationGroup()
            group.animations = [travel, scale]
            group.duration = travel.duration
            layer.add(group, forKey: Self.movementAnimationKey)
        } else {
            layer.add(travel, forKey: Self.movementAnimationKey)
        }
    }
    
    func disableAnimations () {
        layer?.removeAllAnimations()
        layer?.opacity = 1
    }
    
    public var defaultCaretColor = NSColor.selectedControlColor
    
    public var caretColor: NSColor = NSColor.selectedControlColor {
        didSet {
            bgColor = caretColor.cgColor
            updateView()
        }
    }

    public var defaultCaretTextColor: NSColor? = nil
    public var caretTextColor: NSColor? = nil {
        didSet {
            updateView()
        }
    }

    public var focused: Bool = false {
        didSet {
            updateCursorStyle()
        }
    }

    func updateView() {
        setNeedsDisplay(bounds)
    }
    
    func draw(_ layer: CALayer, in context: CGContext) {
        drawCursor (in: context, hasFocus: tracksFocus ? (terminal?.hasFocus ?? true) : true)
    }
    
    override func draw(_ dirtyRect: NSRect) {
    }
    
    override func hitTest(_ point: NSPoint) -> NSView? {
        // we do not want to steal hits, let the terminal view take them
        return nil
    }
}
#endif
