import Accelerate
import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import OSLog
import Vision

private let visionLogger = Logger(subsystem: "PhotoAnalysisKit", category: "Vision")

private nonisolated let _focusMagnitudeKernel: CIKernel? = {
    let logger = Logger(subsystem: "PhotoAnalysisKit", category: "Metal")
    guard let url = Bundle.module.url(forResource: "default", withExtension: "metallib") else {
        logger.error("Bundled default.metallib was not found")
        return nil
    }

    do {
        let data = try Data(contentsOf: url)
        return try CIKernel(functionName: "focusLaplacian", fromMetalLibraryData: data)
    } catch {
        logger.error("Could not load focusLaplacian: \(String(describing: error), privacy: .public)")
        return nil
    }
}()

extension FocusMaskEngine {
    nonisolated func computeSharpnessScore(
        from cgImage: CGImage,
        config: SharpnessConfiguration,
        afPoint: CGPoint? = nil
    ) async -> (score: Float?, saliency: SaliencySummary?, breakdown: SharpnessBreakdown?) {
        // Three steps so no pool thread waits for Vision: normalize on a worker,
        // await saliency through the Vision gate, then score on a worker.
        let normalized: CGImage?? = await Self.runCancellableWorker {
            guard !Task.isCancelled else { return nil }
            return Self.normalizeToSRGB(cgImage)
        }
        guard let normalizedImage = normalized ?? nil, !Task.isCancelled else {
            return (nil, nil, nil)
        }

        let saliency = await Self.detectSaliencyAndClassify(
            for: normalizedImage,
            classify: config.enableSubjectClassification
        )
        guard !Task.isCancelled else { return (nil, nil, nil) }

        return await Self.runCancellableWorker { [context] in
            guard !Task.isCancelled else { return (nil, nil, nil) }
            let breakdown = Self.computeSharpnessBreakdown(
                from: CIImage(cgImage: normalizedImage),
                saliencyDetection: saliency,
                afPoint: afPoint,
                context: context,
                config: config
            )
            return (breakdown?.finalScore, saliency.saliencyInfo, breakdown)
        } ?? (nil, nil, nil)
    }

    /// Re-renders a CGImage through an 8-bit sRGB RGBA CGContext so that the Metal
    /// pipeline always receives a predictable pixel format, regardless of the
    /// source JPEG's color space or bit depth.
    nonisolated static func normalizeToSRGB(_ image: CGImage) -> CGImage? {
        guard let srgb = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
        guard let ctx = CGContext(
            data: nil,
            width: image.width, height: image.height,
            bitsPerComponent: 8, bytesPerRow: 0,
            space: srgb, bitmapInfo: bitmapInfo.rawValue,
        ) else { return nil }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return ctx.makeImage()
    }

    // MARK: - Saliency

    /// Runs saliency, and classification when asked, as one body of
    /// `VisionRequestGate.shared`. Returns an empty detection when the caller
    /// is cancelled before its turn or a Vision request fails.
    nonisolated static func detectSaliencyAndClassify(for cgImage: CGImage, classify: Bool) async -> SaliencyDetection {
        let empty = SaliencyDetection(candidates: [], saliencyInfo: nil)
        guard !Task.isCancelled else { return empty }
        let detection = try? await VisionRequestGate.shared.run {
            performSaliencyAndClassify(for: cgImage, classify: classify)
        }
        return detection ?? empty
    }

    /// Runs inside a gate body. Must not call `VisionRequestGate.run`.
    private nonisolated static func performSaliencyAndClassify(for cgImage: CGImage, classify: Bool) -> SaliencyDetection {
        let saliencyRequest = VNGenerateAttentionBasedSaliencyImageRequest()
        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        do {
            try handler.perform([saliencyRequest])
        } catch {
            visionLogger.error("Saliency request failed: \(String(describing: error), privacy: .public)")
            return SaliencyDetection(candidates: [], saliencyInfo: nil)
        }

        guard let observation = saliencyRequest.results?.first,
              let objects = observation.salientObjects,
              !objects.isEmpty else { return SaliencyDetection(candidates: [], saliencyInfo: nil) }

        var candidates = [SaliencyCandidate]()
        for object in objects {
            let candidate = SaliencyCandidate(normalizedRect: object.boundingBox, confidence: object.confidence)
            let area = candidate.normalizedRect.width * candidate.normalizedRect.height
            if area > 0.03 || candidate.confidence >= 0.9 {
                candidates.append(candidate)
            }
        }
        candidates.sort { $0.confidence > $1.confidence }
        guard let highestConfidence = candidates.first?.confidence else {
            return SaliencyDetection(candidates: [], saliencyInfo: nil)
        }
        var label: String?
        if classify {
            let classifyRequest = VNClassifyImageRequest()
            do {
                try handler.perform([classifyRequest])
                label = Self.bestClassificationLabel(from: classifyRequest.results ?? [])
            } catch {
                visionLogger.error("Classification request failed: \(String(describing: error), privacy: .public)")
            }
        }
        return SaliencyDetection(
            candidates: candidates,
            saliencyInfo: SaliencySummary(subjectLabel: label, subjectConfidence: highestConfidence),
        )
    }

    nonisolated static func selectSaliencyCandidate(
        _ candidates: [SaliencyCandidate],
        afPoint: CGPoint?,
        detailScores: [CGRect: Float] = [:],
    ) -> SaliencySelection {
        guard !candidates.isEmpty else {
            return SaliencySelection(candidateCount: 0, winningRegion: nil, reason: nil)
        }

        let visionAFPoint = afPoint.map { CGPoint(x: $0.x, y: 1.0 - $0.y) }
        func metrics(for candidate: SaliencyCandidate) -> (
            candidate: SaliencyCandidate,
            overlapsAF: Bool,
            distanceToAF: CGFloat,
            detail: Float,
            area: CGFloat,
        ) {
            let rect = candidate.normalizedRect
            let center = CGPoint(x: rect.midX, y: rect.midY)
            let distance = visionAFPoint.map { hypot(center.x - $0.x, center.y - $0.y) } ?? .infinity
            return (
                candidate,
                visionAFPoint.map(rect.contains) ?? false,
                distance,
                detailScores[rect] ?? 0,
                rect.width * rect.height,
            )
        }

        let ranked = candidates.map(metrics).sorted { lhs, rhs in
            if lhs.overlapsAF != rhs.overlapsAF {
                return lhs.overlapsAF
            }
            if visionAFPoint != nil, lhs.distanceToAF != rhs.distanceToAF {
                return lhs.distanceToAF < rhs.distanceToAF
            }
            if lhs.candidate.confidence != rhs.candidate.confidence {
                return lhs.candidate.confidence > rhs.candidate.confidence
            }
            if lhs.detail != rhs.detail {
                return lhs.detail > rhs.detail
            }
            if lhs.area != rhs.area {
                return lhs.area > rhs.area
            }
            let l = lhs.candidate.normalizedRect
            let r = rhs.candidate.normalizedRect
            return l.minX == r.minX ? l.minY < r.minY : l.minX < r.minX
        }
        let winner = ranked[0]
        let reason = if winner.overlapsAF {
            "AF overlap"
        } else if visionAFPoint != nil {
            "Nearest to AF point"
        } else if winner.candidate.confidence > 0 {
            "Highest saliency confidence"
        } else if winner.detail > 0 {
            "Strongest interior detail"
        } else {
            "Largest viable salient object"
        }
        return SaliencySelection(
            candidateCount: candidates.count,
            winningRegion: winner.candidate.normalizedRect,
            reason: reason,
        )
    }

    private nonisolated static func bestClassificationLabel(from observations: [VNClassificationObservation]) -> String? {
        guard !observations.isEmpty else { return nil }

        let subjectKeywords = [
            "bird", "raptor", "fowl", "waterfowl", "wildlife",
            "animal", "mammal", "vertebrate", "creature", "predator",
            "reptile", "amphibian", "insect", "spider",
            "dog", "cat", "horse", "deer", "bear", "fox", "wolf",
            "lion", "tiger", "elephant", "monkey", "ape",
            "person", "people", "human", "face", "portrait"
        ]

        let environmentTokens = [
            "structure", "plant", "grass", "tree", "forest", "wood",
            "nature", "outdoor", "indoor", "landscape", "sky", "water",
            "ground", "soil", "rock", "stone", "darkness", "light",
            "photography", "scene", "background", "texture", "pattern"
        ]

        func words(in identifier: String) -> Set<String> {
            Set(identifier.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init))
        }

        for obs in observations where obs.confidence >= 0.06 {
            if !words(in: obs.identifier).isDisjoint(with: subjectKeywords) {
                return obs.identifier.replacingOccurrences(of: "_", with: " ")
            }
        }

        for obs in observations where obs.confidence >= 0.15 {
            if words(in: obs.identifier).isDisjoint(with: environmentTokens) {
                return obs.identifier.replacingOccurrences(of: "_", with: " ")
            }
        }

        return nil
    }

    // MARK: - Numeric helpers

    /// p90–p97 band mean relative to the p20 noise floor.
    /// At least two samples are required to measure variation.
    ///
    /// Earlier versions multiplied by a density factor meant to penalise sparse
    /// bands (< 6 % of pixels). The p90–p97 band always holds at least ~7 % of the
    /// samples by construction, so that factor was always 1.0 and was removed.
    nonisolated static func robustTailScore(_ samples: [Float]) -> Float? {
        guard samples.count >= 2 else { return nil }
        guard samples.allSatisfy(\.isFinite) else {
            return robustTailScore(
                samples,
                sortedSamples: sortedForOrderStatistics(samples),
            )
        }

        let n = samples.count
        var working = samples
        let p90Index = min(max(Int(Float(n - 1) * 0.90), 0), n - 1)
        let p20Index = min(max(Int(Float(n - 1) * 0.20), 0), n - 1)
        let p97Index = min(max(Int(Float(n - 1) * 0.97), 0), n - 1)
        let p90 = selectOrderStatistic(in: &working, at: p90Index, within: 0 ... (n - 1))
        let p20 = selectOrderStatistic(in: &working, at: p20Index, within: 0 ... p90Index)
        let p97 = selectOrderStatistic(in: &working, at: p97Index, within: p90Index ... (n - 1))
        return robustTailScore(samples, p20: p20, p90: p90, p97: p97)
    }

    /// Computes the robust-tail score from an already sorted copy of `samples`.
    /// Callers that need multiple order statistics for the same pixels can share
    /// the O(n log n) sort while the original samples retain their iteration order.
    nonisolated static func robustTailScore(
        _ samples: [Float],
        sortedSamples: [Float],
    ) -> Float? {
        guard samples.count >= 2, sortedSamples.count == samples.count else { return nil }
        let n = sortedSamples.count

        func p(_ frac: Float) -> Float {
            sortedSamples[min(max(Int(Float(n - 1) * frac), 0), n - 1)]
        }

        let p20 = p(0.20)
        let p90 = p(0.90)
        let p97 = p(0.97)

        return robustTailScore(samples, p20: p20, p90: p90, p97: p97)
    }

    private nonisolated static func robustTailScore(
        _ samples: [Float],
        p20: Float,
        p90: Float,
        p97: Float,
    ) -> Float {
        if p97 <= p90 { return max(0, p90 - p20) }

        var sum: Float = 0
        var cnt = 0
        for v in samples where v >= p90 && v <= p97 {
            sum += max(0, v - p20)
            cnt += 1
        }
        guard cnt > 0 else { return max(0, p90 - p20) }

        return sum / Float(cnt)
    }

    /// Finds one exact order statistic without fully sorting the sample buffer.
    /// Three-way partitioning collapses duplicate-heavy Laplacian data in one
    /// pass; an introspective depth limit retains O(n log n) worst-case behavior.
    private nonisolated static func selectOrderStatistic(
        in values: inout [Float],
        at targetIndex: Int,
        within initialBounds: ClosedRange<Int>,
    ) -> Float {
        var lowerBound = initialBounds.lowerBound
        var upperBound = initialBounds.upperBound
        var remainingDepth = max(1, 2 * Int(log2(Double(upperBound - lowerBound + 1))))

        while lowerBound < upperBound {
            guard remainingDepth > 0 else {
                var fallback = Array(values[lowerBound ... upperBound])
                vDSP.sort(&fallback, sortOrder: .ascending)
                return fallback[targetIndex - lowerBound]
            }
            remainingDepth -= 1

            let middle = lowerBound + (upperBound - lowerBound) / 2
            let pivot = median(values[lowerBound], values[middle], values[upperBound])
            var below = lowerBound
            var current = lowerBound
            var above = upperBound

            while current <= above {
                if values[current] < pivot {
                    values.swapAt(below, current)
                    below += 1
                    current += 1
                } else if values[current] > pivot {
                    values.swapAt(current, above)
                    above -= 1
                } else {
                    current += 1
                }
            }

            if targetIndex < below {
                upperBound = below - 1
            } else if targetIndex > above {
                lowerBound = above + 1
            } else {
                return pivot
            }
        }
        return values[lowerBound]
    }

    private nonisolated static func median(_ first: Float, _ second: Float, _ third: Float) -> Float {
        if first < second {
            return second < third ? second : max(first, third)
        }
        return first < third ? first : max(second, third)
    }

    nonisolated static func sortedForOrderStatistics(_ samples: [Float]) -> [Float] {
        var sorted = samples
        // Accelerate SIMD sort: O(n log n), no worst-case O(n²) for equal-value inputs.
        // The previous quickselect with median-of-one pivot was O(n²) when the Laplacian
        // output is heavily zero-biased (blurry/out-of-focus images at high ISO).
        vDSP.sort(&sorted, sortOrder: .ascending)
        return sorted
    }

    /// Standard deviation of Laplacian sample values.
    /// Near zero for blurry/smooth regions; higher for real textured detail.
    nonisolated static func microContrast(_ samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        var sum: Double = 0
        var sum2: Double = 0
        var count = 0
        for v in samples where v.isFinite {
            let value = Double(v)
            sum += value
            sum2 += value * value
            count += 1
        }
        guard count > 1 else { return 0 }
        let n = Double(count)
        let mean = sum / n
        return Float(sqrt(max(0, (sum2 / n) - mean * mean)))
    }

    // MARK: - Scalar scoring

    /// Produces a single scalar sharpness score for an image.
    ///
    /// Pipeline:
    /// 1. `buildAmplifiedLaplacian` → Gaussian pre-blur + Metal Laplacian + gain.
    /// 2. Render to an RGBAf bitmap so each pixel's edge energy is a `Float` in `.r`.
    /// 3. Collect three sample sets:
    ///    * **full**: all pixels inside the border inset (Gaussian edge artefacts excluded).
    ///    * **salient**: pixels inside the Vision attention bounding box (if any).
    ///    * **AF**: pixels inside a square of half-size `afRegionRadius`
    ///      centered on the camera's AF point (if any).
    /// 4. Each set is reduced to a scalar via `robustTailScore` (p90–p97 band mean).
    /// 5. Blend:  `score = (1 − w)·full + w·subject`,  where
    ///    the broad subject score combines AF and saliency at 60/40 when both
    ///    are present, or uses the available score alone. Local AF and subject
    ///    patch detail can then adjust the broad subject score.
    ///    The effective weight resolves the explicit override, aperture override,
    ///    and configuration weight in that order.
    /// 6. Penalties/bonuses on top of the blend:
    ///    * silhouette penalty if >62 % of subject energy sits in its outer 12 % rim;
    ///    * subject-size bonus `(1 + area · subjectSizeFactor)` for saliency-only;
    ///    * soft aperture-aware blur gate `0.20…1.0` driven by subject micro-contrast σ.
    private struct SharpnessAnalysis {
        let finalScore: Float
        let fullScore: Float?
        let salientScore: Float?
        let afScore: Float?
        let afCenterScore: Float?
        let afNeighborhoodScore: Float?
        let afRobustScore: Float?
        let focusRatio: Float?
        let measuredNoiseSigma: Float?
        let afLocalPatchScore: Float?
        let subjectInteriorPatchScore: Float?
        let localDetailScore: Float?
        let subjectMicro: Float?
        let evidenceRegion: FocusEvidenceRegion
        let saliencySelection: SaliencySelection
    }

    private nonisolated static let motionBlurScoreThreshold: Float = 0.08
    private nonisolated static let motionBlurSigmaThreshold: Float = 0.012
    private nonisolated static let missedFocusMinimumGlobalScore: Float = 0.12
    private nonisolated static let missedFocusSubjectRatio: Float = 0.55

    nonisolated static func computeSharpnessBreakdown(
        from inputImage: CIImage,
        saliencyDetection: SaliencyDetection,
        afPoint: CGPoint?,
        context: CIContext,
        config: SharpnessConfiguration,
    ) -> SharpnessBreakdown? {
        guard let analysis = computeSharpnessAnalysis(
            from: inputImage,
            saliencyDetection: saliencyDetection,
            afPoint: afPoint,
            context: context,
            config: config,
        ) else { return nil }

        return SharpnessBreakdown(
            finalScore: analysis.finalScore,
            globalScore: analysis.fullScore,
            subjectScore: analysis.salientScore,
            afPointScore: analysis.afScore,
            blurGateSigma: analysis.subjectMicro ?? 0,
            subjectLabel: saliencyDetection.saliencyInfo?.subjectLabel,
            subjectConfidence: saliencyDetection.saliencyInfo?.subjectConfidence,
            focusFailureKind: classifyFocusFailure(
                globalScore: analysis.fullScore,
                subjectScore: analysis.salientScore,
                afPointScore: analysis.afScore,
                blurGateSigma: analysis.subjectMicro,
            ),
            focusEvidence: FocusEvidence(
                winningRegion: analysis.evidenceRegion,
                afCenterScore: analysis.afCenterScore,
                afNeighborhoodScore: analysis.afNeighborhoodScore,
                afRobustScore: analysis.afRobustScore,
                scoringAFLocalPatchScore: analysis.afLocalPatchScore,
                scoringSubjectInteriorPatchScore: analysis.subjectInteriorPatchScore,
                scoringLocalDetailScore: analysis.localDetailScore,
                saliencyCandidateCount: analysis.saliencySelection.candidateCount,
                winningSaliencyRect: analysis.saliencySelection.winningRegion,
                saliencySelectionReason: analysis.saliencySelection.reason,
            ),
            focusRatio: analysis.focusRatio,
            measuredNoiseSigma: analysis.measuredNoiseSigma,
        )
    }

    nonisolated static func conservativeSubjectScore(
        broadSubjectScore: Float?,
        afLocalPatchScore: Float?,
        subjectInteriorPatchScore: Float?,
    ) -> (score: Float?, localDetailScore: Float?) {
        let localDetailScore: Float? = switch (afLocalPatchScore, subjectInteriorPatchScore) {
        case let (af?, subject?): af * 0.6 + subject * 0.4
        case let (af?, nil): af
        case let (nil, subject?): subject
        default: nil
        }
        let score: Float? = switch (broadSubjectScore, localDetailScore) {
        case let (broad?, local?): broad * 0.75 + local * 0.25
        case let (broad?, nil): broad
        case let (nil, local?): local
        default: nil
        }
        return (score, localDetailScore)
    }

    nonisolated static func classifyFocusFailure(
        globalScore: Float?,
        subjectScore: Float?,
        afPointScore: Float?,
        blurGateSigma: Float?,
    ) -> FocusFailureKind {
        let subject = subjectScore ?? afPointScore
        let afOrSubject = afPointScore ?? subjectScore

        if let globalScore, let subject, let afOrSubject, let blurGateSigma,
           globalScore < motionBlurScoreThreshold,
           subject < motionBlurScoreThreshold,
           afOrSubject < motionBlurScoreThreshold,
           blurGateSigma < motionBlurSigmaThreshold {
            return .motionBlur
        }

        if let globalScore,
           let subject,
           globalScore >= missedFocusMinimumGlobalScore,
           subject / max(globalScore, 1e-6) < missedFocusSubjectRatio {
            return .missedFocus
        }

        return .none
    }

    nonisolated static func focusEvidenceRegion(
        globalScore: Float?,
        saliencyScore: Float?,
        afPointScore: Float?,
        afCenterScore: Float? = nil,
        afNeighborhoodScore: Float? = nil,
        afRegionRadius: Float,
    ) -> FocusEvidenceRegion {
        let validGlobal = globalScore.flatMap { $0.isFinite ? $0 : nil }
        let validSaliency = saliencyScore.flatMap { $0.isFinite ? $0 : nil }
        let validAF = afPointScore.flatMap { $0.isFinite ? $0 : nil }
        let validAFCenter = afCenterScore.flatMap { $0.isFinite ? $0 : nil }
        let validAFNeighborhood = afNeighborhoodScore.flatMap { $0.isFinite ? $0 : nil }

        guard validGlobal != nil || validSaliency != nil || validAF != nil || validAFCenter != nil || validAFNeighborhood != nil else {
            return .none
        }

        let strongestNonLocal = max(validGlobal ?? 0, validSaliency ?? 0, validAF ?? 0)
        if let center = validAFCenter, center >= strongestNonLocal * 0.82 {
            return .afCenter
        }

        if let neighborhood = validAFNeighborhood, neighborhood >= strongestNonLocal * 0.88 {
            return .afNeighborhood
        }

        if let af = validAF {
            let strongestOther = max(validGlobal ?? 0, validSaliency ?? 0)
            let wildlifeSizedAF = afRegionRadius > 0 && afRegionRadius <= 0.08
            if wildlifeSizedAF, af >= strongestOther * 0.85 {
                return .afPoint
            }

            if let saliency = validSaliency {
                let maxSubject = max(af, saliency)
                let minSubject = min(af, saliency)
                if maxSubject > 0, minSubject / maxSubject >= 0.92 {
                    return .mixed
                }
            }
        }

        let candidates: [(FocusEvidenceRegion, Float)] = [
            (.afCenter, validAFCenter ?? -.infinity),
            (.afNeighborhood, validAFNeighborhood ?? -.infinity),
            (.afPoint, validAF ?? -.infinity),
            (.saliency, validSaliency ?? -.infinity),
            (.global, validGlobal ?? -.infinity)
        ]
        return candidates.max(by: { $0.1 < $1.1 })?.0 ?? .none
    }

    private nonisolated static func computeSharpnessAnalysis(
        from inputImage: CIImage,
        saliencyDetection: SaliencyDetection,
        afPoint: CGPoint?,
        context: CIContext,
        config unresolvedConfig: SharpnessConfiguration,
    ) -> SharpnessAnalysis? {
        guard !Task.isCancelled else { return nil }
        let config = Self.resolvingMeasuredNoise(in: unresolvedConfig, image: inputImage, context: context)
        guard !Task.isCancelled else { return nil }
        guard let rawBoosted = buildScoringLaplacian(from: inputImage, config: config) else { return nil }
        let boosted = rawBoosted

        let extent = boosted.extent
        let width = Int(extent.width)
        let height = Int(extent.height)
        guard width > 0, height > 0 else { return nil }

        let pixelCount = width * height
        var rgba = [Float](repeating: 0, count: pixelCount * 4)
        context.render(
            boosted,
            toBitmap: &rgba,
            rowBytes: width * 16,
            bounds: extent,
            format: .RGBAf,
            colorSpace: nil,
        )
        guard !Task.isCancelled else { return nil }

        @inline(__always)
        func redAt(_ idx: Int) -> Float {
            rgba[idx * 4]
        }

        // Exclude outer border to avoid Gaussian edge artifacts
        let inset = config.borderInsetFraction.isFinite
            ? min(max(config.borderInsetFraction, 0), 0.10)
            : SharpnessConfiguration().borderInsetFraction
        let borderCols = Int(Float(width) * inset)
        let borderRows = Int(Float(height) * inset)
        let innerW = max(0, width - 2 * borderCols)
        let innerH = max(0, height - 2 * borderRows)

        var full = [Float]()
        full.reserveCapacity(innerW * innerH)
        for row in borderRows ..< (height - borderRows) {
            if row & 0x3F == 0, Task.isCancelled {
                return nil
            }
            let base = row * width
            for col in borderCols ..< (width - borderCols) {
                let v = redAt(base + col)
                if v.isFinite {
                    full.append(v)
                }
            }
        }

        // Single-pass region analysis: pixel samples + silhouette fraction together.
        struct RegionAnalysis {
            let samples: [Float]
            let borderFraction: Float // border energy / total; high => silhouette-dominated
        }

        func analyzeRegion(_ region: CGRect) -> RegionAnalysis {
            let colStart = max(0, Int(region.minX * CGFloat(width)))
            let colEnd = min(width, Int(region.maxX * CGFloat(width)))
            // Vision uses y=0 at the visual bottom; CIImage(cgImage:) flips to top-left
            // origin, so context.render fills row 0 at the visual top. Invert y so we
            // sample the region Vision identified. Removing this flip silently scores
            // the wrong area.
            let rowStart = max(0, Int((1.0 - region.maxY) * CGFloat(height)))
            let rowEnd = min(height, Int((1.0 - region.minY) * CGFloat(height)))

            guard colEnd > colStart, rowEnd > rowStart else {
                return RegionAnalysis(samples: [], borderFraction: 1.0)
            }

            let rw = colEnd - colStart
            let rh = rowEnd - rowStart
            let b = max(1, Int(0.12 * Float(min(rw, rh))))

            var samples = [Float]()
            samples.reserveCapacity(rw * rh)
            var borderSum: Float = 0
            var borderCnt = 0
            var innerSum: Float = 0
            var innerCnt = 0

            for row in rowStart ..< rowEnd {
                if row & 0x3F == 0, Task.isCancelled {
                    return RegionAnalysis(samples: [], borderFraction: 1.0)
                }
                let base = row * width
                for col in colStart ..< colEnd {
                    let v = redAt(base + col)
                    guard v.isFinite else { continue }
                    samples.append(v)

                    let isBorder =
                        (col - colStart) < b || (colEnd - 1 - col) < b ||
                        (row - rowStart) < b || (rowEnd - 1 - row) < b

                    if isBorder {
                        borderSum += v
                        borderCnt += 1
                    } else {
                        innerSum += v
                        innerCnt += 1
                    }
                }
            }

            let borderFraction: Float
            if borderCnt > 0, innerCnt > 0 {
                let bm = borderSum / Float(borderCnt)
                let im = innerSum / Float(innerCnt)
                borderFraction = bm / max(bm + im, 1e-6)
            } else {
                borderFraction = 1.0
            }

            return RegionAnalysis(samples: samples, borderFraction: borderFraction)
        }

        let fullScore = Self.robustTailScore(full)

        var salientAnalyses: [CGRect: RegionAnalysis] = [:]
        var salientDetailScores: [CGRect: Float] = [:]
        for candidate in saliencyDetection.candidates {
            guard !Task.isCancelled else { return nil }
            let rect = candidate.normalizedRect
            guard salientAnalyses[rect] == nil else { continue }
            let analysis = analyzeRegion(rect)
            salientAnalyses[rect] = analysis
            if analysis.samples.count >= 64 {
                salientDetailScores[rect] = Self.robustTailScore(analysis.samples)
            }
        }
        let saliencySelection = Self.selectSaliencyCandidate(
            saliencyDetection.candidates,
            afPoint: afPoint,
            detailScores: salientDetailScores,
        )
        let salientRegion = saliencySelection.winningRegion
        let salientAnalysis = salientRegion.flatMap { salientAnalyses[$0] }
        let salientScore = salientRegion.flatMap { salientDetailScores[$0] }

        // AF-point subject score
        var afAnalysis: RegionAnalysis?
        var afScore: Float?
        var afCenterScore: Float?
        var afNeighborhoodScore: Float?
        var afRegionUsed: CGRect?
        // Whether the frame is scored in "AF mode" depends only on a usable AF point,
        // never on how many samples a frame-edge region happened to keep. Otherwise a
        // corner AF point silently switches the frame to saliency-only blending plus
        // the size bonus, and its score stops being comparable with the rest of the burst.
        let hasUsableAFPoint = Self.afUnitRegion(afPoint: afPoint, radius: config.afRegionRadius) != nil
        if let afRegion = Self.afScoringRegion(afPoint: afPoint, radius: config.afRegionRadius) {
            let a = analyzeRegion(afRegion)
            if a.samples.count >= 64 {
                afScore = Self.robustTailScore(a.samples)
                afRegionUsed = afRegion
                afAnalysis = a
            }
        }

        if let afCenterRegion = Self.afUnitRegion(afPoint: afPoint, radius: config.afCenterRegionRadius) {
            let a = analyzeRegion(afCenterRegion)
            if a.samples.count >= 16 {
                afCenterScore = Self.robustTailScore(a.samples)
            }
        }

        if let afNeighborhoodRegion = Self.afUnitRegion(afPoint: afPoint, radius: config.afNeighborhoodRegionRadius) {
            let a = analyzeRegion(afNeighborhoodRegion)
            if a.samples.count >= 64 {
                afNeighborhoodScore = Self.robustTailScore(a.samples)
            }
        }

        // Median of nine overlapping AF-centre patches (centre ± one radius). One
        // 0.025-radius patch holds only a few dozen p90–p97 pixels, so a 1 % AF
        // jitter can reorder a burst; the median over ~4× the area is steadier
        // while staying local to the AF point.
        var afRobustScore: Float?
        if let afPoint, config.afCenterRegionRadius > 0 {
            let step = CGFloat(config.afCenterRegionRadius)
            var patchScores: [Float] = []
            for dy in [-step, 0, step] {
                for dx in [-step, 0, step] {
                    let shifted = CGPoint(x: afPoint.x + dx, y: afPoint.y + dy)
                    guard let region = Self.afUnitRegion(afPoint: shifted, radius: config.afCenterRegionRadius) else { continue }
                    let a = analyzeRegion(region)
                    if a.samples.count >= 16, let score = Self.robustTailScore(a.samples) {
                        patchScores.append(score)
                    }
                }
            }
            if patchScores.count >= 5 {
                patchScores.sort()
                afRobustScore = patchScores[patchScores.count / 2]
            }
        }

        func bestLocalPatchScore(in unitRegion: CGRect?, visualRegion: FocusEvidenceRegion) -> Float? {
            guard !Task.isCancelled,
                  let rect = Self.pixelRect(from: unitRegion, in: extent)
            else { return nil }
            return Self.selectEvidencePatches(
                from: Self.patchRankings(
                    in: rect,
                    sourceImage: boosted,
                    extent: extent,
                    afPoint: afPoint,
                    visualRegion: visualRegion,
                    context: context,
                ),
                visualRegion: visualRegion,
            ).first?.robustTailScore
        }
        let afLocalPatchScore = bestLocalPatchScore(
            in: Self.afUnitRegion(afPoint: afPoint, radius: config.afNeighborhoodRegionRadius),
            visualRegion: .afNeighborhood,
        )
        let subjectInteriorPatchScore = bestLocalPatchScore(in: salientRegion, visualRegion: .saliency)

        // AF and saliency both signal "where the subject is" but with different confidence
        // characteristics: AF is camera-provided ground truth for where focus was attempted;
        // Vision saliency is a perceptual model. Blending keeps both signals in the mix
        // rather than AF silently overriding saliency (the earlier `afScore ?? salientScore`
        // behaviour), which occasionally mis-ranked when the AF point landed on a secondary
        // subject while Vision correctly identified the main one.
        let broadSubjectScore: Float? = switch (afScore, salientScore) {
        case let (a?, s?): a * 0.6 + s * 0.4
        case let (a?, nil): a
        case let (nil, s?): s
        default: nil
        }
        let localBlend = Self.conservativeSubjectScore(
            broadSubjectScore: broadSubjectScore,
            afLocalPatchScore: afLocalPatchScore,
            subjectInteriorPatchScore: subjectInteriorPatchScore,
        )
        let effectiveSubjectScore = localBlend.score
        // Prefer AF analysis for micro-contrast / silhouette because the AF region is
        // usually tighter than the Vision salient union.
        let effectiveAnalysis = afAnalysis ?? salientAnalysis

        let insetFrame = CGRect(
            x: CGFloat(inset), y: CGFloat(inset),
            width: max(1 - 2 * CGFloat(inset), 0), height: max(1 - 2 * CGFloat(inset), 0),
        )
        let focusRatioRegion = Self.afScoringRegion(afPoint: afPoint, radius: config.afNeighborhoodRegionRadius)
            ?? salientRegion
            ?? insetFrame
        let focusRatio = Self.focusRatio(in: focusRatioRegion, image: inputImage, config: config, context: context)

        // Soft blur gate: subject-region σ below blurGateLow → multiplier 0.20,
        // above blurGateHigh → 1.0, linearly ramped in between. Replaces an earlier
        // hard σ<0.014 → ×0.12 cliff that false-positived on low-contrast subjects
        // (white bird against white sky, fog, plain-backdrop portraits).
        let subjectMicro = effectiveAnalysis.flatMap { analysis in
            analysis.samples.count >= 64 ? Self.microContrast(analysis.samples) : nil
        }
        let hint = config.apertureHint
        let blurAttenuation: Float
        if let subjectMicro {
            let lo = hint.blurGateLow
            let hi = hint.blurGateHigh
            let span = max(hi - lo, 1e-6)
            let t = min(max((subjectMicro - lo) / span, 0), 1)
            blurAttenuation = 0.20 + t * 0.80
        } else {
            blurAttenuation = 1.0
        }

        // Landscape (deep DoF) pulls the salient weight down so the full-frame score
        // is not dominated by the Vision salient region on scenes where the whole
        // frame carries real in-focus detail.
        let salientWeight = config.effectiveSalientWeight

        let base: Float?
        switch (fullScore, effectiveSubjectScore) {
        case let (f?, s?):
            var blended = f * (1.0 - salientWeight) + s * salientWeight

            // Silhouette penalty: if >62% of the subject-region edge energy sits in its
            // outer 12% border, we're measuring the silhouette rim rather than subject
            // detail (common on backlit wildlife). Reduce the score by up to 55%.
            if let ea = effectiveAnalysis, config.silhouettePenaltyStrength > 0 {
                let frac = ea.borderFraction
                let silhouetteT: Float = 0.62
                if frac > silhouetteT {
                    let over = min(1.0, (frac - silhouetteT) / (1.0 - silhouetteT))
                    blended *= 1.0 - config.silhouettePenaltyStrength * over
                }
            }

            // Subject-size bonus only for Vision saliency (not AF): when the AF point is
            // present we already have a high-confidence subject locus, so the
            // subject-area nudge would double-count. Keyed on the AF point itself so a
            // clipped AF region cannot switch the bonus on.
            if !hasUsableAFPoint, let region = salientRegion {
                let area = Float(region.width * region.height)
                blended *= 1.0 + area * config.subjectSizeFactor
            }

            base = blended

        case let (f?, nil):
            // The frame is the only available measurement.
            base = f

        case let (nil, s?):
            base = s

        default:
            base = nil
        }

        guard let baseScore = base else { return nil }
        return SharpnessAnalysis(
            finalScore: baseScore * blurAttenuation,
            fullScore: fullScore,
            salientScore: salientScore,
            afScore: afScore,
            afCenterScore: afCenterScore,
            afNeighborhoodScore: afNeighborhoodScore,
            afRobustScore: afRobustScore,
            focusRatio: focusRatio,
            measuredNoiseSigma: config.noiseCompensation == .measured ? config.measuredNoiseSigma : nil,
            afLocalPatchScore: afLocalPatchScore,
            subjectInteriorPatchScore: subjectInteriorPatchScore,
            localDetailScore: localBlend.localDetailScore,
            subjectMicro: subjectMicro,
            evidenceRegion: Self.focusEvidenceRegion(
                globalScore: fullScore,
                saliencyScore: salientScore,
                afPointScore: afScore,
                afCenterScore: afCenterScore,
                afNeighborhoodScore: afNeighborhoodScore,
                afRegionRadius: config.afRegionRadius,
            ),
            saliencySelection: saliencySelection,
        )
    }

    /// Gain-invariant focus ratio `1 − E(2s) / E(s)` over `unitRegion`
    /// (Vision coordinates, y up). `E` is the robust-tail Laplacian energy after a
    /// pre-blur of scale `s`, the fine-detail scale used by scoring. A uniform gain
    /// (exposure, contrast) scales both energies alike and cancels; an in-focus
    /// edge loses more energy to the extra blur than an already soft one, so the
    /// ratio falls with defocus. Returns nil for regions with no measurable detail.
    nonisolated static func focusRatio(
        in unitRegion: CGRect,
        image: CIImage,
        config: SharpnessConfiguration,
        context: CIContext,
    ) -> Float? {
        guard !Task.isCancelled,
              let rect = pixelRect(from: unitRegion, in: image.extent),
              Int(rect.width) * Int(rect.height) >= 64
        else { return nil }

        var fineConfig = config
        fineConfig.energyMultiplier = SharpnessConfiguration.stableScoringEnergyMultiplier
        fineConfig.preBlurRadius = max(0.35, config.preBlurRadius * 0.58)
        var coarseConfig = fineConfig
        coarseConfig.preBlurRadius = fineConfig.preBlurRadius * 2

        func energy(_ configuration: SharpnessConfiguration) -> Float? {
            guard let laplacian = buildAmplifiedLaplacian(from: image, config: configuration) else { return nil }
            let width = Int(rect.width)
            let height = Int(rect.height)
            var values = [Float](repeating: 0, count: width * height)
            context.render(
                laplacian,
                toBitmap: &values,
                rowBytes: width * MemoryLayout<Float>.size,
                bounds: rect,
                format: .Rf,
                colorSpace: nil,
            )
            guard !Task.isCancelled else { return nil }
            return robustTailScore(values.filter(\.isFinite))
        }

        guard let fine = energy(fineConfig), fine > 1e-4,
              let coarse = energy(coarseConfig)
        else { return nil }
        return min(max(1 - coarse / fine, 0), 1)
    }

    /// ISO→blur multiplier. Piecewise-linear: flat below ISO 800 (A1 / A1 II base is
    /// clean at low ISO), gentle rise 1.0→1.6 through ISO 3200, then a shallow tail to a
    /// cap of 2.2 at ~ISO 9600+. Replaces an earlier `sqrt(iso/400)` clamped to 3.0, which
    /// over-blurred real fine detail at ISO 6400+ on Sony A1-series bodies where noise is
    /// still well-controlled. The robust p90–p97 tail mean in `robustTailScore` already
    /// tolerates sparse noise, so the previous aggressive cap wasn't needed.
    nonisolated static func isoScalingFactor(iso: Int) -> Float {
        let i = Float(max(iso, 100))
        switch i {
        case ..<800:
            return 1.0

        case 800 ..< 3200:
            return 1.0 + (i - 800) / 2400 * 0.6

        default:
            return min(1.6 + (i - 3200) / 6400 * 0.6, 2.2)
        }
    }

    /// Noise σ below which no extra pre-blur is applied (≈ one 8-bit level).
    nonisolated static let measuredNoiseFloorSigma: Float = 0.004
    /// Noise σ at which the pre-blur reaches the same 2.2 cap as the ISO table.
    nonisolated static let measuredNoiseCeilingSigma: Float = 0.020

    /// Measured-noise → blur multiplier, in the same [1.0, 2.2] range as
    /// `isoScalingFactor(iso:)`. Linear between the floor and ceiling σ. The two
    /// break points are first estimates and need calibration on real bursts.
    nonisolated static func noiseScalingFactor(sigma: Float) -> Float {
        guard sigma.isFinite else { return 1.0 }
        let span = measuredNoiseCeilingSigma - measuredNoiseFloorSigma
        let t = min(max((sigma - measuredNoiseFloorSigma) / span, 0), 1)
        return 1.0 + t * 1.2
    }

    /// Estimates additive noise σ (sRGB units, 0…1) from the image itself.
    ///
    /// Immerkær's mask `[1 −2 1; −2 4 −2; 1 −2 1]` cancels smooth structure and
    /// leaves noise with standard deviation 6σ. Edges and texture still leak
    /// through, so σ is taken from the 25th percentile of |response| — for pure
    /// Gaussian noise that is 0.3186 · 6σ — rather than the mean, which keeps a
    /// textured, clean frame from reading as noisy. The estimate runs on the
    /// image at native resolution (downsampling would average the noise away).
    nonisolated static func estimateNoiseSigma(in image: CIImage, context: CIContext) -> Float? {
        let extent = image.extent.integral
        guard extent.width >= 8, extent.height >= 8, extent.width.isFinite, extent.height.isFinite else { return nil }

        let luma = CIFilter.colorMatrix()
        luma.inputImage = image
        let weights = CIVector(x: 0.2126, y: 0.7152, z: 0.0722, w: 0)
        luma.rVector = weights
        luma.gVector = weights
        luma.bVector = weights
        luma.aVector = CIVector(x: 0, y: 0, z: 0, w: 1)

        let convolution = CIFilter.convolution3X3()
        convolution.inputImage = luma.outputImage?.clampedToExtent()
        convolution.weights = CIVector(values: [1, -2, 1, -2, 4, -2, 1, -2, 1], count: 9)
        convolution.bias = 0
        guard let response = convolution.outputImage else { return nil }

        // Skip a 2 px border so the clamped edge cannot add structure.
        let bounds = extent.insetBy(dx: 2, dy: 2)
        let width = Int(bounds.width)
        let height = Int(bounds.height)
        guard width > 0, height > 0 else { return nil }
        var values = [Float](repeating: 0, count: width * height)
        context.render(
            response,
            toBitmap: &values,
            rowBytes: width * MemoryLayout<Float>.size,
            bounds: bounds,
            format: .Rf,
            colorSpace: nil,
        )
        guard !Task.isCancelled else { return nil }

        var magnitudes = values.compactMap { $0.isFinite ? abs($0) : nil }
        guard magnitudes.count >= 16 else { return nil }
        let index = magnitudes.count / 4
        let p25 = selectOrderStatistic(in: &magnitudes, at: index, within: 0 ... (magnitudes.count - 1))
        return p25 / (6 * 0.3186)
    }

    /// Measures image noise once when `noiseCompensation` is `.measured`, so
    /// every Laplacian pass of one analysis uses the same pre-blur.
    nonisolated static func resolvingMeasuredNoise(
        in config: SharpnessConfiguration,
        image: CIImage,
        context: CIContext,
    ) -> SharpnessConfiguration {
        guard config.noiseCompensation == .measured, config.measuredNoiseSigma == nil else { return config }
        var resolved = config
        resolved.measuredNoiseSigma = estimateNoiseSigma(in: image, context: context) ?? 0
        return resolved
    }

    /// Pre-blur multiplier for noise: the EXIF ISO table, or the measured-noise
    /// mapping when `noiseCompensation` is `.measured`.
    nonisolated static func noiseBlurFactor(for config: SharpnessConfiguration) -> Float {
        switch config.noiseCompensation {
        case .exifISO:
            isoScalingFactor(iso: config.iso)
        case .measured:
            noiseScalingFactor(sigma: config.measuredNoiseSigma ?? 0)
        }
    }

    /// Edge-energy pipeline shared by both the mask overlay and the scalar score:
    /// 1. Gaussian pre-blur, radius = `preBlurRadius · noiseFactor · resFactor · blurDamp`.
    ///    * `noiseFactor` ∈ [1.0, 2.2] — `isoScalingFactor(iso:)` or, with
    ///      `.measured` noise compensation, `noiseScalingFactor(sigma:)`.
    ///    * `resFactor = clamp(sqrt(max(width, 512) / 512), 1, 3)` — longer sides get
    ///      proportionally more blur so edge detail is sampled at a comparable scale
    ///      regardless of thumbnail resolution.
    ///    * `blurDamp` is 0.8 for landscape apertures (deep DoF scenes), 1.0 otherwise.
    ///    * Capped at 100 px to avoid pathological radii from malformed input.
    /// 2. Metal `focusLaplacian` kernel → per-pixel 2nd-derivative energy.
    /// 3. `CIColorMatrix` scales R/G/B by `energyMultiplier`.
    nonisolated static func resolutionScalingFactor(for extent: CGRect) -> Float {
        let longestSide = Float(max(extent.width, extent.height))
        return max(1.0, min(sqrt(max(longestSide, 512.0) / 512.0), 3.0))
    }

    nonisolated static func buildAmplifiedLaplacian(from image: CIImage, config: SharpnessConfiguration, nativeMask: Bool = false) -> CIImage? {
        guard !Task.isCancelled else { return nil }
        let isoFactor = Self.noiseBlurFactor(for: config)
        let resFactor: Float = nativeMask ? 1 : Self.resolutionScalingFactor(for: image.extent)
        // Landscape (deep DoF) damps the combined ISO × resolution blur so the whole-
        // frame edge energy isn't smoothed away before the Laplacian fires.
        let blurDamp = config.apertureHint.blurDamp
        let effectiveRadius = min(config.preBlurRadius * isoFactor * resFactor * blurDamp, 100.0)

        let preBlur = CIFilter.gaussianBlur()
        preBlur.inputImage = image.clampedToExtent()
        preBlur.radius = effectiveRadius
        guard let smoothed = preBlur.outputImage else { return nil }
        guard !Task.isCancelled else { return nil }

        guard let kernel = _focusMagnitudeKernel else { return nil }
        guard let laplacianOutput = kernel.apply(
            extent: image.extent,
            roiCallback: { _, rect in rect.insetBy(dx: -2, dy: -2) },
            arguments: [smoothed],
        ) else { return nil }
        guard !Task.isCancelled else { return nil }

        let boost = CIFilter.colorMatrix()
        boost.inputImage = laplacianOutput
        boost.rVector = CIVector(x: CGFloat(config.energyMultiplier), y: 0, z: 0, w: 0)
        boost.gVector = CIVector(x: 0, y: CGFloat(config.energyMultiplier), z: 0, w: 0)
        boost.bVector = CIVector(x: 0, y: 0, z: CGFloat(config.energyMultiplier), w: 0)
        boost.aVector = CIVector(x: 0, y: 0, z: 0, w: 1)
        return boost.outputImage
    }

    /// Scoring-only Laplacian. Slower quality modes blend the normal blur scale
    /// with a finer pass so small feathers, eyes, and eyelashes survive the
    /// noise-reduction pre-blur instead of being averaged away.
    private nonisolated static func buildScoringLaplacian(from image: CIImage, config: SharpnessConfiguration) -> CIImage? {
        var scoringConfig = config
        scoringConfig.energyMultiplier = SharpnessConfiguration.stableScoringEnergyMultiplier
        guard let primary = buildAmplifiedLaplacian(from: image, config: scoringConfig) else { return nil }
        let w = min(max(config.fineDetailBlendWeight, 0), 0.65)
        guard w > 0 else { return primary }

        var fineConfig = scoringConfig
        fineConfig.preBlurRadius = max(0.35, scoringConfig.preBlurRadius * 0.58)
        guard let fine = buildAmplifiedLaplacian(from: image, config: fineConfig) else { return primary }

        func scaled(_ input: CIImage, by amount: Float) -> CIImage? {
            let scale = CIFilter.colorMatrix()
            scale.inputImage = input
            scale.rVector = CIVector(x: CGFloat(amount), y: 0, z: 0, w: 0)
            scale.gVector = CIVector(x: 0, y: CGFloat(amount), z: 0, w: 0)
            scale.bVector = CIVector(x: 0, y: 0, z: CGFloat(amount), w: 0)
            scale.aVector = CIVector(x: 0, y: 0, z: 0, w: 1)
            return scale.outputImage
        }

        guard let primaryWeighted = scaled(primary, by: 1.0 - w),
              let fineWeighted = scaled(fine, by: w),
              let add = CIFilter(name: "CIAdditionCompositing")
        else { return primary }

        add.setValue(fineWeighted, forKey: kCIInputImageKey)
        add.setValue(primaryWeighted, forKey: kCIInputBackgroundImageKey)
        return add.outputImage?.cropped(to: primary.extent) ?? primary
    }
}
