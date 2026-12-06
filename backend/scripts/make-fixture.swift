// Renders a practice biology multiple-choice question to fixtures/biology-question.jpg.
// Run: swift scripts/make-fixture.swift
import AppKit

let text = """
Practice Question 4 (Biology)

Which organelle is the primary site of
ATP production through cellular respiration?

A. Ribosome
B. Golgi apparatus
C. Mitochondrion
D. Lysosome
"""
let size = NSSize(width: 1200, height: 900)
let image = NSImage(size: size)
image.lockFocus()
NSColor(calibratedWhite: 0.97, alpha: 1).setFill()
NSRect(origin: .zero, size: size).fill()
let style = NSMutableParagraphStyle(); style.lineSpacing = 14
text.draw(in: NSRect(x: 80, y: 80, width: 1040, height: 740), withAttributes: [
  .font: NSFont.systemFont(ofSize: 52, weight: .regular),
  .foregroundColor: NSColor.black,
  .paragraphStyle: style,
])
image.unlockFocus()
let rep = NSBitmapImageRep(data: image.tiffRepresentation!)!
let jpeg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.8])!
try! jpeg.write(to: URL(fileURLWithPath: "fixtures/biology-question.jpg"))
print("wrote fixtures/biology-question.jpg (\(jpeg.count) bytes)")
