import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
@testable import PhotoAnalysisKit
import Testing

/// Properties raised by the 2026-12 sharpness review: scores should follow
/// focus, not exposure, contrast or the EXIF ISO tag.
@Suite("Sharpness invariance")
struct SharpnessInvarianceTests {
    private static let size = 256
    private static let noSaliency = SaliencyDetection(candidates: [], saliencyInfo: nil)

    // MARK: - Fixtures

    /// Deterministic fine texture around mid grey, optionally defocused, then
    /// given a contrast `gain` around 0.5 and an exposure `scale`, and finally
    /// quantised to 8-bit like a decoded preview.
    private static func texture(defocus: Float = 0, gain: Float = 1, scale: Float = 1) throws -> CGImage {
        let extent = CGRect(x: 0, y: 0, width: size, height: size)
        let random = CIFilter.randomGenerator().outputImage!
        let grey = CIFilter.colorMatrix()
        grey.inputImage = random
        let w = CIVector(x: 0.33, y: 0.33, z: 0.34, w: 0)
        grey.rVector = w
        grey.gVector = w
        grey.bVector = w
        grey.aVector = CIVector(x: 0, y: 0, z: 0, w: 1)
        // Soften single-pixel aliasing so the "sharp" frame resembles a lens image.
        var image = grey.outputImage!.applyingGaussianBlur(sigma: 0.6)
        if defocus > 0 {
            image = image.applyingGaussianBlur(sigma: Double(defocus))
        }
        let tone = CIFilter.colorMatrix()
        tone.inputImage = image.cropped(to: extent)
        let g = CGFloat(gain * scale)
        tone.rVector = CIVector(x: g, y: 0, z: 0, w: 0)
        tone.gVector = CIVector(x: 0, y: g, z: 0, w: 0)
        tone.bVector = CIVector(x: 0, y: 0, z: g, w: 0)
        tone.aVector = CIVector(x: 0, y: 0, z: 0, w: 1)
        let offset = CGFloat(0.5 * (1 - gain) * scale)
        tone.biasVector = CIVector(x: offset, y: offset, z: offset, w: 0)
        let output = tone.outputImage!.cropped(to: extent)
        return try #require(FocusMaskEngine.sharedContext.createCGImage(output, from: extent))
    }

    /// Flat grey with additive Gaussian noise of standard deviation `sigma`.
    private static func noisyGrey(sigma: Float, seed: UInt64 = 42) throws -> CGImage {
        var rng = SplitMix64(seed: seed)
        var bytes = [UInt8](repeating: 255, count: size * size * 4)
        for i in 0 ..< size * size {
            let u1 = max(Float(rng.next() >> 40) / Float(1 << 24), 1e-7)
            let u2 = Float(rng.next() >> 40) / Float(1 << 24)
            let z = (-2 * log(u1)).squareRoot() * cos(2 * .pi * u2)
            let v = UInt8(min(max((0.5 + sigma * z) * 255, 0), 255).rounded())
            bytes[i * 4] = v
            bytes[i * 4 + 1] = v
            bytes[i * 4 + 2] = v
        }
        let provider = try #require(CGDataProvider(data: Data(bytes) as CFData))
        return try #require(CGImage(
            width: size, height: size, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: size * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent,
        ))
    }

    private static func breakdown(
        _ image: CGImage,
        afPoint: CGPoint? = CGPoint(x: 0.5, y: 0.5),
        config: SharpnessConfiguration = SharpnessConfiguration(),
    ) throws -> SharpnessBreakdown {
        try #require(FocusMaskEngine.computeSharpnessBreakdown(
            from: CIImage(cgImage: image),
            saliencyDetection: noSaliency,
            afPoint: afPoint,
            context: FocusMaskEngine.sharedContext,
            config: config,
        ))
    }

    // MARK: - Focus ratio

    @Test("Focus ratio ignores contrast and exposure while the raw score does not")
    func focusRatioIsGainInvariant() throws {
        let reference = try Self.breakdown(Self.texture())
        let lowContrast = try Self.breakdown(Self.texture(gain: 0.8))
        let underexposed = try Self.breakdown(Self.texture(scale: 0.7))

        let ratio = try #require(reference.focusRatio)
        for other in [lowContrast, underexposed] {
            let otherRatio = try #require(other.focusRatio)
            #expect(abs(otherRatio - ratio) / ratio < 0.05)
            // The absolute score still tracks contrast; that is what the ratio fixes.
            #expect(other.finalScore / reference.finalScore < 0.9)
        }
    }

    @Test("Focus ratio falls monotonically with defocus")
    func focusRatioFallsWithDefocus() throws {
        let ratios = try [0, 0.5, 1.0, 2.0].map { defocus in
            try #require(Self.breakdown(Self.texture(defocus: Float(defocus))).focusRatio)
        }
        for (sharper, softer) in zip(ratios, ratios.dropFirst()) {
            #expect(sharper > softer)
        }
    }

    @Test("A sharp low-contrast frame outranks a soft full-contrast frame on focus ratio")
    func focusRatioRanksFocusOverContrast() throws {
        let sharpLowContrast = try Self.breakdown(Self.texture(gain: 0.85))
        let softFullContrast = try Self.breakdown(Self.texture(defocus: 0.75))
        #expect(try #require(sharpLowContrast.focusRatio) > #require(softFullContrast.focusRatio))
    }

    @Test("Focus ratio is nil on a featureless frame")
    func focusRatioNilOnFlatFrame() throws {
        let flat = try Self.noisyGrey(sigma: 0)
        #expect(try Self.breakdown(flat).focusRatio == nil)
    }

    // MARK: - Noise

    @Test("Measured noise σ matches the injected noise", arguments: [Float(0.005), 0.01, 0.02])
    func noiseEstimate(sigma: Float) throws {
        let image = try Self.noisyGrey(sigma: sigma)
        let estimate = try #require(FocusMaskEngine.estimateNoiseSigma(
            in: CIImage(cgImage: image), context: FocusMaskEngine.sharedContext,
        ))
        #expect(abs(estimate - sigma) / sigma < 0.2)
    }

    /// The fine `texture()` fixture is itself a filtered random field and is
    /// indistinguishable from noise, so clean structure is tested with strong
    /// edges and a coarse, high-contrast texture instead.
    @Test("Clean edges and coarse texture do not read as noisy")
    func cleanStructureIsNotNoisy() throws {
        let images = try [
            #require(makeCheckerboardImage(size: Self.size)),
            Self.texture(defocus: 3, gain: 6)
        ]
        for image in images {
            let estimate = try #require(FocusMaskEngine.estimateNoiseSigma(
                in: CIImage(cgImage: image), context: FocusMaskEngine.sharedContext,
            ))
            #expect(FocusMaskEngine.noiseScalingFactor(sigma: estimate) < 1.15, "σ = \(estimate)")
        }
    }

    @Test("Noise scaling stays within the ISO table's range")
    func noiseScalingRange() {
        #expect(FocusMaskEngine.noiseScalingFactor(sigma: 0) == 1.0)
        #expect(FocusMaskEngine.noiseScalingFactor(sigma: FocusMaskEngine.measuredNoiseFloorSigma) == 1.0)
        #expect(abs(FocusMaskEngine.noiseScalingFactor(sigma: 1) - 2.2) < 1e-6)
        #expect(FocusMaskEngine.noiseScalingFactor(sigma: .nan) == 1.0)
    }

    @Test("Measured noise compensation scores identical pixels identically at any ISO tag")
    func measuredNoiseIsISOInvariant() throws {
        let image = try Self.texture()
        func score(iso: Int, mode: SharpnessConfiguration.NoiseCompensation) throws -> SharpnessBreakdown {
            var config = SharpnessConfiguration()
            config.iso = iso
            config.noiseCompensation = mode
            return try Self.breakdown(image, config: config)
        }

        let measured400 = try score(iso: 400, mode: .measured)
        let measured6400 = try score(iso: 6400, mode: .measured)
        #expect(measured400.finalScore == measured6400.finalScore)
        #expect(measured400.measuredNoiseSigma != nil)

        // The EXIF table penalises the high ISO tag on the same pixels.
        let exif400 = try score(iso: 400, mode: .exifISO)
        let exif6400 = try score(iso: 6400, mode: .exifISO)
        #expect(exif6400.finalScore < exif400.finalScore * 0.8)
        #expect(exif400.measuredNoiseSigma == nil)
    }

    @Test("Default configuration keeps the EXIF ISO table")
    func defaultNoiseCompensation() {
        #expect(SharpnessConfiguration().noiseCompensation == .exifISO)
    }

    // MARK: - AF robust score

    @Test("Robust AF score is reported only with an AF point")
    func afRobustScorePresence() throws {
        let image = try Self.texture()
        let withAF = try Self.breakdown(image)
        let withoutAF = try Self.breakdown(image, afPoint: nil)
        #expect(try #require(withAF.focusEvidence?.afRobustScore) > 0)
        #expect(withoutAF.focusEvidence?.afRobustScore == nil)
    }

    @Test("Robust AF score is steadier than the AF-centre patch under AF jitter")
    func afRobustScoreIsSteadier() throws {
        let image = try Self.texture()
        var centre: [Float] = []
        var robust: [Float] = []
        for step in -3 ... 3 {
            let jitter = CGFloat(step) * 0.005
            let evidence = try #require(Self.breakdown(image, afPoint: CGPoint(x: 0.5 + jitter, y: 0.5 - jitter)).focusEvidence)
            centre.append(try #require(evidence.afCenterScore))
            robust.append(try #require(evidence.afRobustScore))
        }
        func spread(_ values: [Float]) -> Float {
            let mean = values.reduce(0, +) / Float(values.count)
            return (values.map { ($0 - mean) * ($0 - mean) }.reduce(0, +) / Float(values.count)).squareRoot() / mean
        }
        #expect(spread(robust) < spread(centre))
    }

    // MARK: - Robust tail

    @Test("Robust tail is the plain p90–p97 band mean")
    func robustTailHasNoDensityFactor() throws {
        var sparse = [Float](repeating: 0, count: 950)
        sparse += [Float](repeating: 1, count: 50)
        // p20 = p90 = 0, p97 = 1: every sample is in the band, mean = 50 / 1000.
        let score = try #require(SharpnessMetrics.robustTailScore(sparse))
        #expect(abs(score - 0.05) < 1e-6)
    }
}

private struct SplitMix64 {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
