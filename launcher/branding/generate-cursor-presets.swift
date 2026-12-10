#!/usr/bin/env swift

// Regenerates the bundled Roblox cursor presets under
// <repo>/launcher/src-tauri/resources/cursors/<preset-id>/.... It draws each icon with
// CoreGraphics so the launcher ships recognizable, dependency-free cursor art.
// Run from anywhere:  swift launcher/branding/generate-cursor-presets.swift

import AppKit
import CoreGraphics
import Foundation

struct Palette {
   let fill: CGColor
   let outline: CGColor
   let glyph: CGColor
   let glyphOutline: CGColor
}

func srgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) -> CGColor {
   CGColor(srgbRed: r, green: g, blue: b, alpha: 1.0)
}

let plasma = Palette(
   fill: srgb(0.08, 0.08, 0.10),
   outline: srgb(0.54, 0.71, 1.00),
   glyph: srgb(0.76, 0.83, 0.97),
   glyphOutline: srgb(0.08, 0.08, 0.10)
)

let moonlight = Palette(
   fill: srgb(0.96, 0.97, 0.98),
   outline: srgb(0.11, 0.12, 0.15),
   glyph: srgb(0.11, 0.12, 0.15),
   glyphOutline: srgb(0.96, 0.97, 0.98)
)

let classicBlue = Palette(
   fill: srgb(1.00, 1.00, 1.00),
   outline: srgb(0.12, 0.23, 0.57),
   glyph: srgb(0.18, 0.50, 1.00),
   glyphOutline: srgb(1.00, 1.00, 1.00)
)

let crosshair = Palette(
   fill: srgb(0.96, 0.96, 0.98),
   outline: srgb(0.08, 0.08, 0.10),
   glyph: srgb(0.96, 0.96, 0.98),
   glyphOutline: srgb(0.08, 0.08, 0.10)
)

enum Shape {
   case arrow
   case orbit
   case track
   case zoom
   case focus
   case beam
   case dragMove
   case dragHand
   case pointer
}

struct Spec {
   let relativePath: String
   let width: Int
   let height: Int
   let shape: Shape
}

let specs: [Spec] = [
   Spec(relativePath: "CrossMouseIcon.png", width: 64, height: 64, shape: .arrow),
   Spec(relativePath: "mouseIconCameraOrbit.png", width: 32, height: 32, shape: .orbit),
   Spec(relativePath: "mouseIconCameraTrack.png", width: 32, height: 32, shape: .track),
   Spec(relativePath: "mouseIconCameraZoom.png", width: 32, height: 32, shape: .zoom),
   Spec(relativePath: "FocusLocation.png", width: 48, height: 48, shape: .focus),
   Spec(relativePath: "KeyboardMouse/ArrowCursor.png", width: 64, height: 64, shape: .arrow),
   Spec(relativePath: "KeyboardMouse/ArrowFarCursor.png", width: 64, height: 64, shape: .arrow),
   Spec(relativePath: "KeyboardMouse/IBeamCursor.png", width: 64, height: 64, shape: .beam),
   Spec(relativePath: "DragDetector/ActivatedCursor.png", width: 23, height: 25, shape: .dragMove),
   Spec(relativePath: "DragDetector/HoverCursor.png", width: 23, height: 25, shape: .dragHand),
   Spec(relativePath: "Gamepad/Pointer.png", width: 14, height: 14, shape: .pointer),
   Spec(relativePath: "Gamepad/Pointer@2x.png", width: 28, height: 28, shape: .pointer),
   Spec(relativePath: "Gamepad/PointerOver.png", width: 24, height: 24, shape: .pointer),
   Spec(relativePath: "Gamepad/PointerOver@2x.png", width: 48, height: 48, shape: .pointer),
   Spec(relativePath: "Gamepad/IBeamCursor.png", width: 64, height: 64, shape: .beam)
]

func render(_ spec: Spec, palette: Palette, forced: Shape?) -> CGImage? {
   let width = spec.width
   let height = spec.height
   let shape = forced ?? spec.shape

   guard let context = CGContext(
      data: nil,
      width: width,
      height: height,
      bitsPerComponent: 8,
      bytesPerRow: 0,
      space: CGColorSpace(name: CGColorSpace.sRGB)!,
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
   ) else {
      return nil
   }

   context.setShouldAntialias(true)
   context.translateBy(x: 0, y: CGFloat(height))
   context.scaleBy(x: 1, y: -1)

   switch shape {
   case .arrow:
      drawArrow(context, width: width, height: height, palette: palette)
   case .orbit:
      drawOrbit(context, size: CGFloat(min(width, height)), palette: palette)
   case .track:
      drawTrack(context, size: CGFloat(min(width, height)), palette: palette)
   case .zoom:
      drawZoom(context, size: CGFloat(min(width, height)), palette: palette)
   case .focus:
      drawFocus(context, size: CGFloat(min(width, height)), palette: palette)
   case .beam:
      drawBeam(context, size: CGFloat(min(width, height)), palette: palette)
   case .dragMove:
      drawDragMove(context, width: width, height: height, palette: palette)
   case .dragHand:
      drawDragHand(context, width: width, height: height, palette: palette)
   case .pointer:
      drawPointer(context, size: CGFloat(min(width, height)), palette: palette)
   }

   return context.makeImage()
}

func drawArrow(_ context: CGContext, width: Int, height: Int, palette: Palette) {
   let scale = 1.5
   let originX = CGFloat(width) * 0.22
   let originY = CGFloat(height) * 0.22
   let points: [(CGFloat, CGFloat)] = [
      (0, 0), (0, 26), (6, 20.5), (10, 28), (13.5, 26), (10, 19), (16, 19)
   ]
   let path = CGMutablePath()
   var first = true

   for point in points {
      let x = originX + point.0 * scale
      let y = originY + point.1 * scale

      if first {
         path.move(to: CGPoint(x: x, y: y))
         first = false
      } else {
         path.addLine(to: CGPoint(x: x, y: y))
      }
   }

   path.closeSubpath()

   context.setFillColor(palette.fill)
   context.addPath(path)
   context.fillPath()

   context.setStrokeColor(palette.outline)
   context.setLineWidth(2.0)
   context.setLineJoin(.round)
   context.addPath(path)
   context.strokePath()
}

func ring(_ context: CGContext, centerX: CGFloat, centerY: CGFloat, radius: CGFloat, width: CGFloat, palette: Palette) {
   let rect = CGRect(x: centerX - radius, y: centerY - radius, width: radius * 2, height: radius * 2)
   context.setStrokeColor(palette.outline)
   context.setLineWidth(width + 2.0)
   context.strokeEllipse(in: rect)
   context.setStrokeColor(palette.glyph)
   context.setLineWidth(width)
   context.strokeEllipse(in: rect)
}

func drawOrbit(_ context: CGContext, size: CGFloat, palette: Palette) {
   let center = size / 2
   ring(context, centerX: center, centerY: center, radius: size * 0.28, width: size * 0.08, palette: palette)

   let headX = center + cos(-0.9) * size * 0.28
   let headY = center + sin(-0.9) * size * 0.28
   let headSize = size * 0.30
   let head = CGMutablePath()
   head.move(to: CGPoint(x: headX + headSize * 0.25, y: headY))
   head.addLine(to: CGPoint(x: headX - headSize * 0.25, y: headY - headSize * 0.35))
   head.addLine(to: CGPoint(x: headX - headSize * 0.25, y: headY + headSize * 0.35))
   head.closeSubpath()

   context.setFillColor(palette.outline)
   context.addPath(head)
   context.fillPath()

   let curve = CGMutablePath()
   curve.addArc(center: CGPoint(x: center, y: center), radius: size * 0.28,
                startAngle: 0.6, endAngle: -0.6, clockwise: true)
   context.setStrokeColor(palette.outline)
   context.setLineWidth(size * 0.09)
   context.setLineCap(.round)
   context.addPath(curve)
   context.strokePath()
}

func drawTrack(_ context: CGContext, size: CGFloat, palette: Palette) {
   let center = size / 2
   let half = size * 0.42

   let cross = CGMutablePath()
   cross.move(to: CGPoint(x: center, y: center - half))
   cross.addLine(to: CGPoint(x: center, y: center + half))
   cross.move(to: CGPoint(x: center - half, y: center))
   cross.addLine(to: CGPoint(x: center + half, y: center))

   context.setStrokeColor(palette.outline)
   context.setLineWidth(size * 0.12)
   context.setLineCap(.round)
   context.addPath(cross)
   context.strokePath()

   context.setStrokeColor(palette.glyph)
   context.setLineWidth(size * 0.07)
   context.addPath(cross)
   context.strokePath()

   context.setFillColor(palette.outline)
   context.fillEllipse(in: CGRect(x: center - size * 0.10, y: center - size * 0.10,
                                  width: size * 0.20, height: size * 0.20))
   context.setFillColor(palette.glyph)
   context.fillEllipse(in: CGRect(x: center - size * 0.055, y: center - size * 0.055,
                                  width: size * 0.11, height: size * 0.11))
}

func drawZoom(_ context: CGContext, size: CGFloat, palette: Palette) {
   let lensCenterX = size * 0.40
   let lensCenterY = size * 0.42
   let lensRadius = size * 0.26

   let lensRect = CGRect(x: lensCenterX - lensRadius, y: lensCenterY - lensRadius,
                         width: lensRadius * 2, height: lensRadius * 2)
   context.setStrokeColor(palette.outline)
   context.setLineWidth(size * 0.11)
   context.strokeEllipse(in: lensRect)
   context.setStrokeColor(palette.glyph)
   context.setLineWidth(size * 0.07)
   context.strokeEllipse(in: lensRect)

   let handle = CGMutablePath()
   handle.move(to: CGPoint(x: size * 0.62, y: size * 0.64))
   handle.addLine(to: CGPoint(x: size * 0.84, y: size * 0.86))
   context.setStrokeColor(palette.outline)
   context.setLineWidth(size * 0.14)
   context.setLineCap(.round)
   context.addPath(handle)
   context.strokePath()
   context.setStrokeColor(palette.glyph)
   context.setLineWidth(size * 0.08)
   context.addPath(handle)
   context.strokePath()
}

func drawFocus(_ context: CGContext, size: CGFloat, palette: Palette) {
   let center = size / 2
   ring(context, centerX: center, centerY: center, radius: size * 0.25, width: size * 0.05, palette: palette)

   let cross = CGMutablePath()
   cross.move(to: CGPoint(x: center, y: center - size * 0.36))
   cross.addLine(to: CGPoint(x: center, y: center - size * 0.16))
   cross.move(to: CGPoint(x: center, y: center + size * 0.16))
   cross.addLine(to: CGPoint(x: center, y: center + size * 0.36))
   cross.move(to: CGPoint(x: center - size * 0.36, y: center))
   cross.addLine(to: CGPoint(x: center - size * 0.16, y: center))
   cross.move(to: CGPoint(x: center + size * 0.16, y: center))
   cross.addLine(to: CGPoint(x: center + size * 0.36, y: center))

   context.setStrokeColor(palette.outline)
   context.setLineWidth(size * 0.10)
   context.setLineCap(.round)
   context.addPath(cross)
   context.strokePath()
   context.setStrokeColor(palette.glyph)
   context.setLineWidth(size * 0.05)
   context.addPath(cross)
   context.strokePath()

   context.setFillColor(palette.outline)
   context.fillEllipse(in: CGRect(x: center - size * 0.10, y: center - size * 0.10,
                                  width: size * 0.20, height: size * 0.20))
   context.setFillColor(palette.glyph)
   context.fillEllipse(in: CGRect(x: center - size * 0.05, y: center - size * 0.05,
                                  width: size * 0.10, height: size * 0.10))
}

func drawBeam(_ context: CGContext, size: CGFloat, palette: Palette) {
   let beamX = size * 0.47
   let beamWidth = size * 0.06
   let stemY = size * 0.28
   let stemHeight = size * 0.44
   let capSize = size * 0.13
   let capHalf = capSize / 2

   let stem = CGRect(x: beamX, y: stemY, width: beamWidth, height: stemHeight)
   let capTop = CGRect(x: beamX - capHalf + beamWidth / 2, y: stemY - capHalf,
                       width: capSize, height: capSize)
   let capBottom = CGRect(x: beamX - capHalf + beamWidth / 2, y: stemY + stemHeight - capHalf,
                          width: capSize, height: capSize)

   for rect in [stem, capTop, capBottom] {
      let path = CGPath(roundedRect: rect, cornerWidth: capHalf, cornerHeight: capHalf, transform: nil)
      context.setFillColor(palette.outline)
      context.addPath(path)
      context.fillPath()

      let inset = size * 0.015
      let inner = CGPath(roundedRect: rect.insetBy(dx: inset, dy: inset),
                         cornerWidth: capHalf, cornerHeight: capHalf, transform: nil)
      context.setFillColor(palette.glyph)
      context.addPath(inner)
      context.fillPath()
   }
}

func drawDragMove(_ context: CGContext, width: Int, height: Int, palette: Palette) {
   let centerX = CGFloat(width) / 2
   let centerY = CGFloat(height) / 2
   let span = CGFloat(min(width, height)) * 0.34

   let cross = CGMutablePath()
   cross.move(to: CGPoint(x: centerX, y: centerY - span))
   cross.addLine(to: CGPoint(x: centerX, y: centerY + span))
   cross.move(to: CGPoint(x: centerX - span, y: centerY))
   cross.addLine(to: CGPoint(x: centerX + span, y: centerY))

   context.setStrokeColor(palette.outline)
   context.setLineWidth(2.4)
   context.setLineCap(.round)
   context.addPath(cross)
   context.strokePath()
   context.setStrokeColor(palette.glyph)
   context.setLineWidth(1.2)
   context.addPath(cross)
   context.strokePath()

   let arrowSize = CGFloat(min(width, height)) * 0.22

   for (dx, dy) in [(0.0, -1.0), (0.0, 1.0), (-1.0, 0.0), (1.0, 0.0)] {
      let tipX = centerX + dx * span
      let tipY = centerY + dy * span
      let head = CGMutablePath()
      head.move(to: CGPoint(x: tipX, y: tipY))
      head.addLine(to: CGPoint(x: tipX + dx * arrowSize, y: tipY + dy * arrowSize - arrowSize * 0.5))
      head.addLine(to: CGPoint(x: tipX + dx * arrowSize, y: tipY + dy * arrowSize + arrowSize * 0.5))
      head.closeSubpath()
      context.setFillColor(palette.outline)
      context.addPath(head)
      context.fillPath()

      let inner = CGMutablePath()
      inner.move(to: CGPoint(x: tipX, y: tipY))
      inner.addLine(to: CGPoint(x: tipX + dx * arrowSize * 0.55, y: tipY + dy * arrowSize * 0.55 - arrowSize * 0.28))
      inner.addLine(to: CGPoint(x: tipX + dx * arrowSize * 0.55, y: tipY + dy * arrowSize * 0.55 + arrowSize * 0.28))
      inner.closeSubpath()
      context.setFillColor(palette.glyph)
      context.addPath(inner)
      context.fillPath()
   }

   context.setFillColor(palette.outline)
   context.fillEllipse(in: CGRect(x: centerX - 2.0, y: centerY - 2.0, width: 4.0, height: 4.0))
}

func drawDragHand(_ context: CGContext, width: Int, height: Int, palette: Palette) {
   let panelX = CGFloat(width) * 0.30
   let panelY = CGFloat(height) * 0.16
   let panelWidth = CGFloat(width) * 0.40
   let panelHeight = CGFloat(height) * 0.68
   let fingerWidth = panelWidth * 0.22
   let fingerCount = 4
   let gripRound = fingerWidth * 0.8

   let palm = CGPath(roundedRect: CGRect(x: panelX, y: panelY, width: panelWidth, height: panelHeight),
                     cornerWidth: gripRound, cornerHeight: gripRound, transform: nil)
   context.setFillColor(palette.outline)
   context.addPath(palm)
   context.fillPath()

   let gap = (panelWidth - fingerWidth * CGFloat(fingerCount)) / CGFloat(fingerCount + 1)

   for finger in 0 ..< fingerCount {
      let fingerX = panelX + gap + CGFloat(finger) * (fingerWidth + gap)
      let fingerPath = CGPath(roundedRect: CGRect(x: fingerX, y: panelY + panelHeight * 0.28,
                                                  width: fingerWidth, height: panelHeight * 0.62),
                              cornerWidth: fingerWidth * 0.5, cornerHeight: fingerWidth * 0.5, transform: nil)
      context.setFillColor(palette.glyph)
      context.addPath(fingerPath)
      context.fillPath()
   }
}

func drawPointer(_ context: CGContext, size: CGFloat, palette: Palette) {
   let center = size / 2
   let radius = size * 0.32

   context.setFillColor(palette.outline)
   context.fillEllipse(in: CGRect(x: center - radius, y: center - radius,
                                  width: radius * 2, height: radius * 2))
   context.setFillColor(palette.glyph)
   context.fillEllipse(in: CGRect(x: center - radius * 0.55, y: center - radius * 0.55,
                                  width: radius * 1.1, height: radius * 1.1))
}

let scriptURL = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
let repoRoot = scriptURL.deletingLastPathComponent().deletingLastPathComponent()
let outputRoot = repoRoot.appendingPathComponent("launcher/src-tauri/resources/cursors")

let presets: [(String, Palette, Shape?)] = [
   ("plasma", plasma, nil),
   ("moonlight", moonlight, nil),
   ("classic-blue", classicBlue, nil),
   ("crosshair", crosshair, .track)
]

let fileManager = FileManager.default

for (presetId, palette, forced) in presets {
   let presetRoot = outputRoot.appendingPathComponent(presetId)
   try? fileManager.createDirectory(at: presetRoot, withIntermediateDirectories: true)

   for spec in specs {
      guard let image = render(spec, palette: palette, forced: forced) else {
         fputs("failed to render \(spec.relativePath)\n", stderr)
         continue
      }

      let representation = NSBitmapImageRep(cgImage: image)
      guard let png = representation.representation(using: .png, properties: [:]) else {
         fputs("failed to encode \(spec.relativePath)\n", stderr)
         continue
      }

      let destination = presetRoot
         .appendingPathComponent("textures/Cursors")
         .appendingPathComponent(spec.relativePath)
      try? fileManager.createDirectory(at: destination.deletingLastPathComponent(),
                                       withIntermediateDirectories: true)
      do {
         try png.write(to: destination)
      } catch {
         fputs("failed to write \(destination.path): \(error)\n", stderr)
      }
   }

   print("wrote \(presetId) -> \(presetRoot.path)")
}
