import SpriteKit

/// A seamless district texture. Bake the static streets, facades and shadows
/// once, then repeat the same texture beyond the playable boulevard.
@MainActor
enum ChaseDistrict {
    static let width = 2160
    static let height = 1540

    static func texture() -> SKTexture {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.translateBy(x: CGFloat(width / 2), y: CGFloat(height / 2))
        let painter = Painter(context: context)
        painter.draw()
        return SKTexture(cgImage: context.makeImage()!)
    }

    @MainActor
    private struct Painter {
        let context: CGContext

        func fill(_ rgb: Int) {
            context.setFillColor(red: CGFloat(rgb >> 16) / 255, green: CGFloat(rgb >> 8 & 255) / 255,
                                 blue: CGFloat(rgb & 255) / 255, alpha: 1)
        }

        func rect(_ color: Int, _ x: Double, _ y: Double, _ w: Double, _ h: Double) {
            fill(color)
            context.fill(CGRect(x: x - w / 2, y: y - h / 2, width: w, height: h))
        }

        func polygon(_ color: Int, _ points: [CGPoint]) {
            fill(color)
            context.addLines(between: points)
            context.closePath()
            context.fillPath()
        }

        func draw() {
            rect(0x50535A, 0, 0, Double(width), Double(height))
            // The outer blocks meet the road with an unbroken curb. Streets
            // further out are scenery, so no exit leads into an invisible wall.
            for sign in [-1.0, 1.0] {
                rect(0xD2D7E1, sign * 675, 0, 178, 1008)
                rect(0x9CD84C, sign * 675, 0, 151, 981)
                rect(0xD2D7E1, 0, sign * 440, 1350, 128)
                rect(0x9CD84C, 0, sign * 440, 1350, 101)
            }
            for column in -4..<4 {
                for row in -3...3 {
                    let x = Double(column * 270 + 135)
                    let y = Double(row * 220)
                    let lot = ArcadeVector(x: x, y: y)
                    let isSide = abs(x) == 675 && abs(y) <= 440
                    let isEnd = abs(y) == 440 && abs(x) <= 675
                    let variant = (column + 4) * 7 + row + 3
                    context.saveGState()
                    context.translateBy(x: x, y: y)
                    if isSide || isEnd {
                        if variant.isMultiple(of: 3) {
                            shop(variant)
                        } else {
                            grove()
                        }
                    } else {
                        rect(0xF7F9FD, 0, 0, 178, 128)
                        rect(0xD0D6E0, 0, 0, 173, 123)
                        if ChaseCity.parks.contains(lot) {
                            park()
                        } else if lot == ChaseCity.station {
                            station()
                        } else if ChaseCity.buildings.contains(lot) || variant.isMultiple(of: 2) {
                            shop(variant)
                        } else {
                            rect(0x9CD84C, 0, 0, 154, 104)
                            grove()
                        }
                    }
                    context.restoreGState()
                }
            }
            for x in ChaseCity.columns {
                for y in ChaseCity.rows {
                    context.saveGState()
                    context.translateBy(x: x, y: y)
                    for side in 0..<4 {
                        let connected = [x < 540, y < 330, x > -540, y > -330][side]
                        if connected {
                            for stripe in stride(from: -36.0, through: 36, by: 9) {
                                rect(0xFFFFFF, 48, stripe, 15, 5)
                            }
                            rect(0xFFFFFF, 61, 21, 2, 40)
                            rect(0xFFFFFF, 83, 0, 19, 2.5)
                            if side.isMultiple(of: 2) { rect(0xFFFFFF, 117, 0, 19, 2.5) }
                        }
                        context.rotate(by: .pi / 2)
                    }
                    context.restoreGState()
                }
            }
        }

        func shop(_ variant: Int) {
            let trim = [0xFA542D, 0x168FF5, 0x08ADA4, 0xF69D25, 0x466FDC][variant % 5]
            let roof = [0xE9DFD1, 0xCDD6E9, 0xB0E89A, 0xFFDC91][variant % 4]
            let rise = Double(19 + variant % 3 * 6)
            let dx = rise * sin(ChaseCity.angle)
            let dy = rise * cos(ChaseCity.angle)
            polygon(0x343A47, [CGPoint(x: -72, y: 47), CGPoint(x: 72, y: -47),
                               CGPoint(x: 41, y: -68), CGPoint(x: -103, y: -68), CGPoint(x: -103, y: 26)])
            polygon(0x67748B, [CGPoint(x: -72, y: -47), CGPoint(x: -72, y: 47),
                               CGPoint(x: -72 + dx, y: 47 + dy), CGPoint(x: -72 + dx, y: -47 + dy)])
            polygon(0x263445, [CGPoint(x: -72, y: -47), CGPoint(x: 72, y: -47),
                               CGPoint(x: 72 + dx, y: -47 + dy), CGPoint(x: -72 + dx, y: -47 + dy)])
            for offset in stride(from: -60.0, through: 60, by: 20) {
                rect(0x82B6C9, offset + 5, -38, 15, 13)
            }
            rect(trim, dx, dy, 144, 94)
            rect(roof, dx, dy, 136, 86)
            if variant.isMultiple(of: 2) {
                for offset in [-48.0, -26] {
                    rect(0x8D959F, dx + offset - 2, dy + 21, 18, 16)
                    rect(0xEEF3F6, dx + offset, dy + 24, 17, 15)
                    rect(0x738090, dx + offset, dy + 24, 11, 9)
                }
            }
            for stripe in -4...4 {
                rect(stripe.isMultiple(of: 2) ? trim : 0xFFFFFF, Double(stripe * 9), dy - 53, 9, 13)
            }
        }

        func tree(_ x: Double, _ y: Double) {
            context.saveGState()
            context.translateBy(x: x, y: y)
            polygon(0x496A38, [.init(x: -33, y: -12), .init(x: -16, y: -21),
                               .init(x: 10, y: -6), .init(x: -6, y: 6)])
            for level in 0...2 {
                let r = Double(16 - level * 3)
                let tip = CGPoint(x: 13, y: 20)
                polygon(0x267139, [.init(x: -r, y: 0), .init(x: 0, y: -r), tip])
                polygon(0x5AB336, [.init(x: 0, y: -r), .init(x: r, y: 0), tip])
                polygon(0x3B912E, [.init(x: -r, y: 0), .init(x: 0, y: r), tip])
                context.translateBy(x: 5, y: 8)
            }
            context.restoreGState()
        }

        func grove() {
            tree(-45, -25)
            tree(-13, 21)
            tree(39, -15)
        }

        func park() {
            rect(0x9CD84C, 0, 0, 160, 110)
            rect(0xE6D8AF, 0, 0, 160, 15)
            for offset in [-50.0, 45] {
                rect(0x986034, offset, -18, 25, 7)
                rect(0xE8994F, offset, -16, 25, 4)
            }
            tree(-56, 19)
            tree(0, -34)
            tree(45, 19)
        }

        func station() {
            rect(0x62656D, 0, 0, 172, 122)
            rect(0x363943, -13, 10, 139, 58)
            for offset in [-50.0, 0, 50] {
                rect(0xFFFFFF, offset, 0, 15, 24)
                rect(0xFF5038, offset, 0, 10, 14)
                rect(0xFEFEFF, offset + 4, 14, 7, 20)
            }
            rect(0x018CD2, 10, 32, 140, 46)
            rect(0x16B6FA, 12, 36, 140, 45)
            rect(0xEDE2C8, 12, 36, 132, 37)
        }
    }
}
