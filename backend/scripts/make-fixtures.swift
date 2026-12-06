// Renders test images to fixtures/: clear, blurry, cut-off choices, and an ambiguous question.
// Run: swift scripts/make-fixtures.swift
import AppKit
import CoreImage

func render(_ text: String, size: NSSize = NSSize(width: 1200, height: 900)) -> NSBitmapImageRep {
  let image = NSImage(size: size)
  image.lockFocus()
  NSColor(calibratedWhite: 0.97, alpha: 1).setFill()
  NSRect(origin: .zero, size: size).fill()
  let style = NSMutableParagraphStyle(); style.lineSpacing = 14
  text.draw(in: NSRect(x: 80, y: 80, width: size.width - 160, height: size.height - 160), withAttributes: [
    .font: NSFont.systemFont(ofSize: 52), .foregroundColor: NSColor.black, .paragraphStyle: style,
  ])
  image.unlockFocus()
  return NSBitmapImageRep(data: image.tiffRepresentation!)!
}

func save(_ rep: NSBitmapImageRep, _ name: String) {
  let jpeg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.85])!
  try! jpeg.write(to: URL(fileURLWithPath: "fixtures/\(name).jpg"))
  print("wrote fixtures/\(name).jpg")
}

let meiosis = """
Practice Question 7 (Biology)

During which stage do homologous
chromosomes separate?

A. Mitosis anaphase
B. Meiosis I anaphase
C. Meiosis II anaphase
D. Interphase
"""
let clear = render(meiosis)
save(clear, "meiosis-clear")

// Heavy blur: text is no longer legible.
let ci = CIImage(bitmapImageRep: clear)!
let blurred = ci.clampedToExtent().applyingGaussianBlur(sigma: 22).cropped(to: ci.extent)
save(NSBitmapImageRep(ciImage: blurred), "meiosis-blurry")

// Bottom cut off: choices C and D missing.
let cropped = ci.cropped(to: CGRect(x: 0, y: ci.extent.height * 0.36, width: ci.extent.width, height: ci.extent.height * 0.64))
save(NSBitmapImageRep(ciImage: cropped.transformed(by: CGAffineTransform(translationX: 0, y: -ci.extent.height * 0.36))), "meiosis-cutoff")

// Readable but ambiguous: two choices are equally defensible as written.
save(render("""
Practice Question 9 (Biology)

Which organelle is the most important
part of the cell?

A. Nucleus
B. Mitochondrion
C. Ribosome
D. Cell membrane
"""), "ambiguous")
