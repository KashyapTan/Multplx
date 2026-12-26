import CoreGraphics
import Foundation
import Metal
import Testing

@testable import Multplx

@Test func portfolioSpriteRejectsInvalidTimesAndSizesBeforeAllocating() async {
    let renderer = OrbitAccretion.shared
    for (radius, seconds) in [(7, 0.0), (193, 0), (40, -1), (40, .nan), (40, .infinity), (40, .greatestFiniteMagnitude)] {
        let invalid = await renderer.frame(radius: radius, seconds: seconds, dark: true)
        #expect(invalid == nil)
    }
}

@Test func portfolioSpriteSerializesSharedStorageAndPreservesEarlierImages() async throws {
    guard MTLCreateSystemDefaultDevice() != nil else { return }
    let renderer = OrbitAccretion.shared
    async let tiny = renderer.frame(radius: 8, seconds: 1, dark: true)
    async let big = renderer.frame(radius: 192, seconds: 2, dark: false)
    async let native = renderer.frame(radius: 40, seconds: 3, dark: true)
    let frames = await [tiny, big, native]
    for (radius, result) in zip([8, 192, 40], frames) {
        let frame = try #require(result)
        #expect(frame.width == radius * 8)
        #expect(frame.height == radius * 5)
        #expect(frame.bytesPerRow == radius * 32)
        #expect(frame.alphaInfo == .premultipliedLast)
    }

    let first = try #require(frames[2])
    let before = try #require(first.dataProvider?.data) as Data
    let elapsed = await renderer.frame(radius: 40, seconds: 3600, dark: true)
    let later = try #require(elapsed?.dataProvider?.data) as Data
    #expect(before != later)
    let retained = try #require(first.dataProvider?.data) as Data
    #expect(before == retained)
}

@Test func portfolioPalettesPreserveTheSameTransparentDustAndShadow() async throws {
    guard MTLCreateSystemDefaultDevice() != nil else { return }
    let renderer = OrbitAccretion.shared
    let first = await renderer.frame(radius: 40, seconds: 0, dark: true)
    let second = await renderer.frame(radius: 40, seconds: 0, dark: false)
    let dark = try #require(first?.dataProvider?.data) as Data
    let light = try #require(second?.dataProvider?.data) as Data
    try #require(dark.count == 320 * 200 * 4 && light.count == dark.count)
    var valid = true
    var grainCount = 0
    var coverage = 0
    for i in stride(from: 0, to: dark.count, by: 4) {
        let alpha = dark[i + 3]
        coverage += Int(alpha)
        if light[i + 3] != alpha { valid = false }
        for pixels in [dark, light] {
            if pixels[i] != pixels[i + 1] || pixels[i] != pixels[i + 2] || pixels[i] > alpha {
                valid = false
            }
        }
        if alpha > 0, alpha < 255, dark[i] > light[i] { grainCount += 1 }
    }
    #expect(valid)
    #expect(grainCount > 1000)
    // Integrated dust coverage catches a return to the sparse halo even if
    // the bounding box, opaque center and outermost grains stay the same.
    let shadowArea = Double.pi * 40 * 40
    let coveredArea = Double(coverage) / 255
    #expect(coveredArea > 1.6 * shadowArea)
    #expect(dark[3] == 0 && light[3] == 0)
    let center = (100 * 320 + 160) * 4
    #expect(dark[center + 3] == 255 && light[center + 3] == 255)
    #expect(dark[center] < 50 && light[center] < 50)
}
