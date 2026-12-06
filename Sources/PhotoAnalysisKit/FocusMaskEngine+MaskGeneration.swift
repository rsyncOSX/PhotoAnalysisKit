import CoreImage
import CoreImage.CIFilterBuiltins

extension FocusMaskEngine {
    /// Shared by calibration, patch ranking, and rendering. Keep the signal in
    /// native pixels and clamp the input so image borders do not invent detail.
    nonisolated static func buildFocusMaskDetail(
        from image: CIImage,
        config: SharpnessConfiguration
    ) -> CIImage? {
        var detailConfig = config
        if config.noiseCompensation == .measured, config.measuredNoiseSigma == nil {
            detailConfig.measuredNoiseSigma = estimateNoiseSigma(in: image, context: sharedContext)
        }
        detailConfig.preBlurRadius = max(0.35, config.preBlurRadius * 0.52)
        return buildAmplifiedLaplacian(from: image, config: detailConfig, nativeMask: true)
    }

    nonisolated func generateFocusMask(
        from cgImage: CGImage,
        scale: CGFloat,
        config: SharpnessConfiguration,
        afPoint: CGPoint? = nil,
        evidence: FocusEvidence? = nil,
    ) async -> CGImage? {
        let context = self.context

        guard !Task.isCancelled else { return nil }
        // Saliency runs through the Vision gate before the worker starts, so no
        // pool thread waits for Vision.
        let salientRegion: CGRect? = if let evidence {
            evidence.winningSaliencyRect
        } else if config.isolateMaskToSubject {
            await Self.selectSaliencyCandidate(
                Self.detectSaliencyAndClassify(
                    for: cgImage,
                    classify: false,
                ).candidates,
                afPoint: afPoint,
            ).winningRegion
        } else {
            nil
        }
        guard !Task.isCancelled else { return nil }

        let result: CGImage?? = await Self.runCancellableWorker { () -> CGImage? in
            guard !Task.isCancelled else { return nil }
            return Self.buildFocusMask(
                from: CIImage(cgImage: cgImage),
                scale: scale,
                salientRegion: salientRegion,
                afPoint: afPoint,
                evidenceRegion: evidence?.winningRegion,
                evidence: evidence,
                context: context,
                config: config,
            ).image
        }
        // Preserve the explicit flattening of the worker's cancellation optional.
        // swiftlint:disable:next redundant_nil_coalescing
        return result ?? nil
    }

    nonisolated func generateFocusMaskWithBreakdown(
        from cgImage: CGImage,
        scale: CGFloat,
        config: SharpnessConfiguration,
        afPoint: CGPoint? = nil,
    ) async -> (mask: CGImage?, saliency: SaliencySummary?, breakdown: SharpnessBreakdown?) {
        let context = self.context

        guard !Task.isCancelled else { return (nil, nil, nil) }
        // Saliency runs through the Vision gate before the worker starts, so no
        // pool thread waits for Vision.
        let saliency = await Self.detectSaliencyAndClassify(
            for: cgImage,
            classify: config.enableSubjectClassification,
        )
        guard !Task.isCancelled else { return (nil, nil, nil) }

        return await Self.runCancellableWorker {
            guard !Task.isCancelled else { return (nil, nil, nil) }
            let ciImage = CIImage(cgImage: cgImage)
            var breakdown = Self.computeSharpnessBreakdown(
                from: ciImage,
                saliencyDetection: saliency,
                afPoint: afPoint,
                context: context,
                config: config,
            )
            guard !Task.isCancelled else { return (nil, nil, nil) }
            let maskResult = Self.buildFocusMask(
                from: ciImage,
                scale: scale,
                salientRegion: breakdown?.focusEvidence?.winningSaliencyRect,
                afPoint: afPoint,
                evidenceRegion: breakdown?.focusEvidence?.winningRegion,
                evidence: breakdown?.focusEvidence,
                context: context,
                config: config,
            )
            breakdown?.focusMaskRegionSource = maskResult.diagnostics.regionSource
            breakdown?.focusMaskVisualThreshold = maskResult.diagnostics.visualThreshold
            if let evidence = maskResult.evidence {
                breakdown?.focusEvidence = evidence
            }
            return (maskResult.image, saliency.saliencyInfo, breakdown)
        } ?? (nil, nil, nil)
    }

    private nonisolated static func buildFocusMask(
        from inputImage: CIImage,
        scale: CGFloat,
        salientRegion: CGRect?,
        afPoint: CGPoint?,
        evidenceRegion: FocusEvidenceRegion?,
        evidence: FocusEvidence?,
        context: CIContext,
        config: SharpnessConfiguration,
    ) -> FocusMaskRenderResult {
        let emptyDiagnostics = FocusMaskDiagnostics(regionSource: .none, visualThreshold: nil)
        guard !Task.isCancelled else {
            return FocusMaskRenderResult(image: nil, diagnostics: emptyDiagnostics, evidence: evidence)
        }
        let scaledImage = inputImage.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        guard let boostedLaplacian = Self.buildFocusMaskDetail(
            from: scaledImage, config: config
        ) else {
            return FocusMaskRenderResult(image: nil, diagnostics: emptyDiagnostics, evidence: evidence)
        }

        if config.showRawLaplacian {
            let selection = Self.focusMaskRegionSelection(
                extent: scaledImage.extent,
                salientRegion: config.isolateMaskToSubject ? salientRegion : nil,
                afPoint: config.isolateMaskToSubject ? afPoint : nil,
                afRegionRadius: config.afRegionRadius,
            )
            let cropped = boostedLaplacian.cropped(to: scaledImage.extent)
            return FocusMaskRenderResult(
                image: context.createCGImage(cropped, from: cropped.extent),
                diagnostics: FocusMaskDiagnostics(regionSource: selection.source, visualThreshold: nil),
                evidence: evidence,
            )
        }

        let selection = if config.isolateMaskToSubject {
            Self.focusMaskRegionSelection(
                extent: scaledImage.extent,
                salientRegion: salientRegion,
                afPoint: afPoint,
                afRegionRadius: config.afRegionRadius,
            )
        } else {
            FocusMaskRegionSelection(saliencyRect: scaledImage.extent, afRect: nil)
        }
        let afCenterRect = Self.pixelRect(
            from: Self.afUnitRegion(afPoint: afPoint, radius: config.afCenterRegionRadius),
            in: scaledImage.extent,
        )
        let afNeighborhoodRect = Self.pixelRect(
            from: Self.afUnitRegion(afPoint: afPoint, radius: config.afNeighborhoodRegionRadius),
            in: scaledImage.extent,
        )

        let requestedEvidenceRegion: FocusEvidenceRegion = config.isolateMaskToSubject ? (evidenceRegion ?? .none) : .global
        let visualEvidenceRegion: FocusEvidenceRegion = switch requestedEvidenceRegion {
        case .afCenter where afCenterRect != nil:
            .afCenter

        case .afNeighborhood where afNeighborhoodRect != nil:
            .afNeighborhood

        case .afPoint where selection.afRect != nil:
            .afPoint

        case .saliency where selection.saliencyRect != nil:
            .saliency

        case .mixed where selection.afRect != nil || selection.saliencyRect != nil:
            .mixed

        case .global:
            .global

        default:
            switch (selection.afRect, selection.saliencyRect) {
            case (.some, _): .afPoint
            case (nil, .some): .saliency
            default: .global
            }
        }

        let afPixelCenter = Self.afPixelCenter(afPoint: afPoint, in: scaledImage.extent)
        let searchRegions: [(CGRect, CIImage)] = switch visualEvidenceRegion {
        case .afCenter:
            if let afCenterRect {
                [(afCenterRect, boostedLaplacian)]
            } else {
                []
            }

        case .afNeighborhood:
            if let afNeighborhoodRect {
                [(afNeighborhoodRect, boostedLaplacian)]
            } else {
                []
            }

        case .afPoint:
            if let afRect = selection.afRect {
                [(afRect, boostedLaplacian)]
            } else {
                []
            }

        case .saliency:
            if let saliencyRect = selection.saliencyRect {
                [(saliencyRect, boostedLaplacian)]
            } else {
                []
            }

        case .mixed:
            [
                selection.afRect.map { ($0, boostedLaplacian) },
                selection.saliencyRect.map { ($0, boostedLaplacian) }
            ].compactMap { $0 }

        case .global, .none:
            [(scaledImage.extent, boostedLaplacian)]
        }

        var rankings = searchRegions
            .flatMap { region, source in
                Self.patchRankings(
                    in: region,
                    sourceImage: source,
                    extent: scaledImage.extent,
                    afPoint: afPoint,
                    visualRegion: visualEvidenceRegion,
                    context: context,
                )
            }
        guard !Task.isCancelled else {
            return FocusMaskRenderResult(image: nil, diagnostics: emptyDiagnostics, evidence: evidence)
        }
        if let afPixelCenter {
            let afPatchWidth = scaledImage.extent.width * 0.06
            let afPatchHeight = scaledImage.extent.height * 0.06
            let afPatchRect = CGRect(
                x: afPixelCenter.x - afPatchWidth * 0.5,
                y: afPixelCenter.y - afPatchHeight * 0.5,
                width: afPatchWidth,
                height: afPatchHeight,
            ).intersection(scaledImage.extent)
            rankings.append(Self.patchRanking(
                for: afPatchRect,
                searchRegion: scaledImage.extent,
                sourceImage: boostedLaplacian,
                extent: scaledImage.extent,
                afPoint: afPoint,
                visualRegion: visualEvidenceRegion,
                context: context,
            ))
        }
        let selectedPatches = Self.selectEvidencePatches(
            from: rankings,
            visualRegion: visualEvidenceRegion,
        )
        let overlayStyle: FocusEvidenceOverlayStyle = visualEvidenceRegion == .global ? .globalEdges : .subjectEdges
        // Patches summarize evidence; they must not truncate the visible focus map.
        let patchRects = searchRegions.map { $0.0 }
        let visualThreshold = config.threshold.isFinite
            ? min(max(config.threshold, 0.01), 0.95)
            : SharpnessConfiguration().threshold
        // A weak image is allowed to produce an empty mask. Visibility must
        // never lower the threshold merely to manufacture an overlay.
        let edgeMask = Self.buildColorizedThresholdedEdges(
            from: boostedLaplacian,
            threshold: visualThreshold,
            config: config,
        )
        let clippedMask = edgeMask.flatMap {
            Self.clip($0, to: patchRects, extent: scaledImage.extent)
        }
        let featheredMask = clippedMask.map { mask in
            guard config.featherRadius > 0 else { return mask }
            let feather = CIFilter.gaussianBlur()
            feather.inputImage = mask
            feather.radius = config.featherRadius
            return feather.outputImage ?? mask
        }
        let croppedMask = featheredMask?.cropped(to: scaledImage.extent)
        let coverage = croppedMask.map {
            Self.renderedMaskCoverage($0, regions: patchRects, extent: scaledImage.extent, context: context)
        } ?? 0
        return FocusMaskRenderResult(
            image: croppedMask.flatMap { context.createCGImage($0, from: $0.extent) },
            diagnostics: FocusMaskDiagnostics(regionSource: selection.source, visualThreshold: visualThreshold),
            evidence: Self.focusEvidenceDiagnostics(
                from: evidence,
                visualRegion: visualEvidenceRegion,
                selectedPatches: selectedPatches,
                rankings: rankings,
                overlayStyle: overlayStyle,
                afPoint: afPoint,
                effectiveVisualThreshold: visualThreshold,
                maskCoverage: coverage,
            ),
        )
    }

    /// Fraction of the rendered region with visible alpha, after morphology
    /// and feathering. GPU reductions avoid copying a full-resolution mask to CPU.
    nonisolated static func renderedMaskCoverage(
        _ mask: CIImage, regions: [CGRect], extent: CGRect, context: CIContext
    ) -> Float {
        let alpha = CIFilter.colorMatrix()
        alpha.inputImage = mask
        alpha.rVector = CIVector(x: 0, y: 0, z: 0, w: 1)
        alpha.gVector = alpha.rVector
        alpha.bVector = alpha.rVector
        alpha.aVector = CIVector(x: 0, y: 0, z: 0, w: 0)
        alpha.biasVector = CIVector(x: 0, y: 0, z: 0, w: 1)
        let threshold = CIFilter.colorThreshold()
        threshold.inputImage = alpha.outputImage
        threshold.threshold = 0.05
        guard let visible = threshold.outputImage,
              let regionMask = clip(CIImage(color: .white).cropped(to: extent), to: regions, extent: extent),
              let clipped = clip(visible, to: regions, extent: extent) else { return 0 }
        func mean(_ image: CIImage) -> Float {
            let average = CIFilter.areaAverage()
            average.inputImage = image
            average.extent = extent
            guard let output = average.outputImage else { return 0 }
            var pixel = [Float](repeating: 0, count: 4)
            context.render(output, toBitmap: &pixel, rowBytes: 16,
                           bounds: CGRect(x: 0, y: 0, width: 1, height: 1), format: .RGBAf, colorSpace: nil)
            return pixel[0].isFinite ? pixel[0] : 0
        }
        let regionFraction = mean(regionMask)
        guard regionFraction > 0 else { return 0 }
        return min(max(mean(clipped) / regionFraction, 0), 1)
    }

    nonisolated static func focusMaskRegionSelection(
        extent: CGRect,
        salientRegion: CGRect?,
        afPoint: CGPoint?,
        afRegionRadius: Float,
    ) -> FocusMaskRegionSelection {
        let unitBounds = CGRect(x: 0, y: 0, width: 1, height: 1)
        return FocusMaskRegionSelection(
            saliencyRect: pixelRect(from: salientRegion?.intersection(unitBounds), in: extent),
            afRect: pixelRect(from: afUnitRegion(afPoint: afPoint, radius: afRegionRadius), in: extent),
        )
    }

    nonisolated static func afUnitRegion(afPoint: CGPoint?, radius: Float) -> CGRect? {
        guard let afPoint, radius > 0 else { return nil }
        let unitBounds = CGRect(x: 0, y: 0, width: 1, height: 1)
        let r = CGFloat(radius)
        let visionY = 1.0 - afPoint.y
        let region = CGRect(
            x: afPoint.x - r,
            y: visionY - r,
            width: r * 2,
            height: r * 2,
        ).intersection(unitBounds)
        return region.isNull || region.isEmpty ? nil : region
    }

    /// AF region for scoring: the full-size square around the AF point, shifted
    /// inside the frame instead of clipped, so an AF point near an edge or corner
    /// is measured over the same area as one in the middle.
    nonisolated static func afScoringRegion(afPoint: CGPoint?, radius: Float) -> CGRect? {
        guard let clipped = afUnitRegion(afPoint: afPoint, radius: radius), let afPoint else { return nil }
        let side = CGFloat(radius) * 2
        guard side < 1 else { return clipped }
        let visionY = 1.0 - afPoint.y
        let x = min(max(afPoint.x - CGFloat(radius), 0), 1 - side)
        let y = min(max(visionY - CGFloat(radius), 0), 1 - side)
        return CGRect(x: x, y: y, width: side, height: side)
    }

    nonisolated static func pixelRect(from unitRegion: CGRect?, in extent: CGRect) -> CGRect? {
        guard let unitRegion, !unitRegion.isNull, !unitRegion.isEmpty else { return nil }
        let rect = CGRect(
            x: extent.minX + unitRegion.minX * extent.width,
            y: extent.minY + unitRegion.minY * extent.height,
            width: unitRegion.width * extent.width,
            height: unitRegion.height * extent.height,
        ).integral.intersection(extent)
        return rect.isNull || rect.isEmpty ? nil : rect
    }

    nonisolated static func afPixelCenter(afPoint: CGPoint?, in extent: CGRect) -> CGPoint? {
        guard let afPoint else { return nil }
        return CGPoint(
            x: extent.minX + afPoint.x * extent.width,
            y: extent.minY + (1.0 - afPoint.y) * extent.height,
        )
    }

    nonisolated static func adaptiveVisualThreshold(
        _ samples: [Float],
        fallback: Float,
        percentile: Float,
        floorMultiplier: Float,
        capAtFallback: Bool,
    ) -> Float {
        adaptiveVisualThreshold(
            sortedSamples: sortedForOrderStatistics(samples),
            fallback: fallback,
            percentile: percentile,
            floorMultiplier: floorMultiplier,
            capAtFallback: capAtFallback,
        )
    }

    nonisolated static func adaptiveVisualThreshold(
        sortedSamples: [Float],
        fallback: Float,
        percentile: Float,
        floorMultiplier: Float,
        capAtFallback: Bool,
    ) -> Float {
        let floor = max(fallback * floorMultiplier, 0.01)
        var finite = sortedSamples.filter { $0.isFinite && $0 > 0 }
        guard !finite.isEmpty else {
            return min(floor, 0.95)
        }
        // Filtering zeros and negative finite values preserves order. NaN and
        // infinities do not have a total ordering, so restore the standalone
        // helper's filter-then-sort behavior for malformed sample buffers.
        if sortedSamples.contains(where: { !$0.isFinite }) {
            finite = sortedForOrderStatistics(finite)
        }

        let p = min(max(percentile, 0), 1)
        let index = min(max(Int(Float(finite.count - 1) * p), 0), finite.count - 1)
        let adaptive = capAtFallback ? min(finite[index], fallback) : finite[index]
        return min(max(adaptive, floor), 0.95)
    }

    nonisolated static func maskCoverage(_ samples: [Float], threshold: Float) -> Float {
        let finite = samples.filter(\.isFinite)
        guard !finite.isEmpty, threshold.isFinite else { return 0 }
        let covered = finite.reduce(0) { partial, value in
            partial + (value >= threshold ? 1 : 0)
        }
        return Float(covered) / Float(finite.count)
    }

    nonisolated static func selectEvidencePatches(
        from rankings: [FocusPatchRanking],
        visualRegion: FocusEvidenceRegion,
    ) -> [FocusPatchRanking] {
        let viable = rankings
            .filter { $0.compositeScore.isFinite && $0.compositeScore > 0 }
            .sorted { $0.compositeScore > $1.compositeScore }
        guard !viable.isEmpty else { return [] }

        var ordered = viable
        if visualRegion.isAFAnchored,
           let nearest = viable.min(by: { ($0.distanceToAF ?? .infinity) < ($1.distanceToAF ?? .infinity) }),
           let strongest = viable.first,
           strongest != nearest,
           strongest.compositeScore < nearest.compositeScore * 1.15 {
            ordered.removeAll { $0 == nearest }
            ordered.insert(nearest, at: 0)
        }

        var selected: [FocusPatchRanking] = []
        for candidate in ordered {
            guard selected.allSatisfy({ overlapRatio(candidate.normalizedRect, $0.normalizedRect) < 0.55 }) else {
                continue
            }
            selected.append(candidate)
            if selected.count == 3 {
                break
            }
        }
        return selected
    }

    nonisolated static func patchRankings(
        in region: CGRect,
        sourceImage: CIImage,
        extent: CGRect,
        afPoint: CGPoint?,
        visualRegion: FocusEvidenceRegion,
        context: CIContext,
    ) -> [FocusPatchRanking] {
        let boundedRegion = region.integral.intersection(extent)
        guard !boundedRegion.isNull, !boundedRegion.isEmpty else { return [] }

        let patchWidth = min(max(boundedRegion.width * 0.34, extent.width * 0.035), extent.width * 0.14)
        let patchHeight = min(max(boundedRegion.height * 0.34, extent.height * 0.035), extent.height * 0.14)
        let stepX = max(1, patchWidth * 0.50)
        let stepY = max(1, patchHeight * 0.50)
        var rects: [CGRect] = []

        var y = boundedRegion.minY
        while y + patchHeight <= boundedRegion.maxY + 0.5 {
            if Task.isCancelled {
                return []
            }
            var x = boundedRegion.minX
            while x + patchWidth <= boundedRegion.maxX + 0.5 {
                rects.append(CGRect(x: x, y: y, width: patchWidth, height: patchHeight))
                x += stepX
            }
            y += stepY
        }

        if let afPixel = afPixelCenter(afPoint: afPoint, in: extent) {
            let centered = CGRect(
                x: afPixel.x - patchWidth * 0.5,
                y: afPixel.y - patchHeight * 0.5,
                width: patchWidth,
                height: patchHeight,
            ).intersection(boundedRegion)
            if centered.width >= patchWidth * 0.75, centered.height >= patchHeight * 0.75 {
                rects.append(centered)
            }
        }

        // Reuse one readback for overlapping patches when it fits the memory
        // budget. Larger regions retain bounded per-patch readbacks.
        let sampleBounds = boundedRegion.integral.intersection(sourceImage.extent)
        let regionGrid: PatchSampleGrid? = if rects.count > 1,
           sampleBounds.width * sampleBounds.height <= 1_048_576,
           sampleBounds == sampleBounds.integral {
            redSampleGrid(in: sampleBounds, from: sourceImage, context: context)
        } else {
            nil
        }

        var rankings = [FocusPatchRanking]()
        rankings.reserveCapacity(rects.count)
        for rect in rects {
            guard !Task.isCancelled else { return [] }
            rankings.append(patchRanking(
                for: rect,
                searchRegion: boundedRegion,
                sourceImage: sourceImage,
                extent: extent,
                afPoint: afPoint,
                visualRegion: visualRegion,
                context: context,
                regionGrid: regionGrid,
            ))
        }
        return rankings
    }

    nonisolated static func patchRanking(
        for rect: CGRect,
        searchRegion: CGRect,
        sourceImage: CIImage,
        extent: CGRect,
        afPoint: CGPoint?,
        visualRegion: FocusEvidenceRegion,
        context: CIContext,
    ) -> FocusPatchRanking {
        patchRanking(
            for: rect, searchRegion: searchRegion, sourceImage: sourceImage,
            extent: extent, afPoint: afPoint, visualRegion: visualRegion,
            context: context, regionGrid: nil,
        )
    }

    private nonisolated static func patchRanking(
        for rect: CGRect,
        searchRegion: CGRect,
        sourceImage: CIImage,
        extent: CGRect,
        afPoint: CGPoint?,
        visualRegion: FocusEvidenceRegion,
        context: CIContext,
        regionGrid: PatchSampleGrid?,
    ) -> FocusPatchRanking {
        let bounds = rect.integral.intersection(sourceImage.extent)
        let grid = regionGrid?.slice(in: bounds)
            ?? redSampleGrid(in: rect, from: sourceImage, context: context)
        let samples = grid.samples
        let sortedSamples = sortedForOrderStatistics(samples)
        let robust = robustTailScore(samples, sortedSamples: sortedSamples) ?? 0
        let micro = microContrast(samples)
        let threshold = adaptiveVisualThreshold(
            sortedSamples: sortedSamples,
            fallback: 0.46,
            percentile: 0.88,
            floorMultiplier: 0.32,
            capAtFallback: true,
        )
        let coverage = maskCoverage(samples, threshold: threshold)
        let inset = rect.insetBy(dx: rect.width * 0.18, dy: rect.height * 0.18)
        let innerBounds = inset.integral.intersection(sourceImage.extent)
        let innerSamples = grid.slice(in: innerBounds)?.samples
            ?? redSamples(in: inset, from: sourceImage, context: context)
        let innerMean = sampleMean(innerSamples)
        let allMean = sampleMean(samples)
        let silhouette = max(0, min(1, (allMean - innerMean) / max(allMean, 1e-6)))
        let normalizedRect = normalizedRect(rect, in: extent)
        let centroid = CGPoint(x: normalizedRect.midX, y: normalizedRect.midY)
        let distance = afPoint.map { normalizedDistance(from: centroid, to: $0) }
        let afProximity = distance.map { max(0, 1 - $0 / 0.20) } ?? 0
        let touchesSearchBorder =
            abs(rect.minX - searchRegion.minX) < 1 ||
            abs(rect.maxX - searchRegion.maxX) < 1 ||
            abs(rect.minY - searchRegion.minY) < 1 ||
            abs(rect.maxY - searchRegion.maxY) < 1
        let interiorBonus: Float = touchesSearchBorder ? 0 : 0.03
        let silhouettePenalty: Float = visualRegion.isAFAnchored ? 0.18 : 0.45
        let shape = patchShapeEvidence(samples: samples, width: grid.width, height: grid.height)
        let eyeHeadAdjustment = eyeHeadHeuristicAdjustment(
            ringDetailScore: shape.ringDetailScore,
            compactDetailScore: shape.compactDetailScore,
            linearEdgePenalty: shape.linearEdgePenalty,
            centroid: centroid,
            afPoint: afPoint,
            visualRegion: visualRegion,
        )
        let composite = max(
            0,
            robust + micro * 0.35 + coverage * 0.08 + afProximity * 0.12 + interiorBonus
                - silhouette * silhouettePenalty + eyeHeadAdjustment.adjustment,
        )

        return FocusPatchRanking(
            normalizedRect: normalizedRect,
            robustTailScore: robust,
            microContrast: micro,
            coverage: coverage,
            distanceToAF: distance,
            silhouetteFraction: silhouette,
            ringDetailScore: shape.ringDetailScore,
            compactDetailScore: shape.compactDetailScore,
            linearEdgePenalty: shape.linearEdgePenalty,
            belowAFPenalty: eyeHeadAdjustment.belowAFPenalty,
            eyeHeadHeuristicAdjustment: eyeHeadAdjustment.adjustment,
            compositeScore: composite,
            containsAFPoint: afPoint.map(normalizedRect.contains) ?? false,
        )
    }

    nonisolated static func eyeHeadHeuristicAdjustment(
        ringDetailScore: Float,
        compactDetailScore: Float,
        linearEdgePenalty: Float,
        centroid: CGPoint,
        afPoint: CGPoint?,
        visualRegion: FocusEvidenceRegion,
    ) -> (adjustment: Float, belowAFPenalty: Float) {
        let ring = min(max(ringDetailScore, 0), 1)
        let compact = min(max(compactDetailScore, 0), 1)
        let linear = min(max(linearEdgePenalty, 0), 1)
        let belowAFPenalty: Float
        if visualRegion.isAFAnchored, let afPoint {
            let belowAFDistance = max(Float(centroid.y - afPoint.y) - 0.025, 0)
            belowAFPenalty = min(belowAFDistance / 0.15, 1) * 0.18
        } else {
            belowAFPenalty = 0
        }
        return (
            adjustment: ring * 0.10 + compact * 0.08 - linear * 0.10 - belowAFPenalty,
            belowAFPenalty: belowAFPenalty,
        )
    }

    nonisolated static func focusEvidenceDiagnostics(
        from evidence: FocusEvidence?,
        visualRegion: FocusEvidenceRegion,
        selectedPatches: [FocusPatchRanking],
        rankings: [FocusPatchRanking],
        overlayStyle: FocusEvidenceOverlayStyle,
        afPoint: CGPoint?,
        effectiveVisualThreshold: Float? = nil,
        maskCoverage: Float? = nil,
    ) -> FocusEvidence {
        var result = evidence ?? FocusEvidence(
            winningRegion: visualRegion,
        )
        let visualizedRect = selectedPatches.map(\.normalizedRect).reduce(nil as CGRect?) { partial, rect in
            partial.map { $0.union(rect) } ?? rect
        }
        let centroid = visualizedRect.map { CGPoint(x: $0.midX, y: $0.midY) }
        let afDistance = centroid.flatMap { center in afPoint.map { normalizedDistance(from: center, to: $0) } }
        let sortedRankings = rankings.sorted { $0.compositeScore > $1.compositeScore }
        let dominance: Float? = if let first = sortedRankings.first?.compositeScore {
            first / max(sortedRankings.dropFirst().first?.compositeScore ?? first, 1e-6)
        } else {
            nil
        }
        let confidence = focusEvidenceConfidence(
            visualRegion: visualRegion,
            patches: selectedPatches,
            afDistance: afDistance,
            dominance: dominance,
            renderedCoverage: maskCoverage,
        )

        result.effectiveVisualThreshold = effectiveVisualThreshold
        result.maskCoverage = maskCoverage ?? selectedPatches.map(\.coverage).max()
        result.relaxedForVisibility = false
        result.visualizedRegion = visualRegion
        result.afDistanceFromCentroid = afDistance
        result.patchRankings = sortedRankings
        result.overlayStyle = overlayStyle
        result.focusEvidenceConfidence = confidence.value
        result.focusEvidenceConfidenceReason = confidence.reason
        result.spatialAlignmentScore = afDistance.map { max(0, 1 - $0 / 0.05) }
        result.localPatchDominance = dominance
        result.silhouettePenaltyApplied = selectedPatches.contains { $0.silhouetteFraction > 0.12 }
        return result
    }

    nonisolated static func focusEvidenceConfidence(
        visualRegion: FocusEvidenceRegion,
        patches: [FocusPatchRanking],
        afDistance: Float?,
        dominance: Float?,
        renderedCoverage: Float? = nil,
    ) -> (value: FocusEvidenceConfidence, reason: String) {
        guard let best = patches.first, best.compositeScore > 0 else {
            return (.low, "No viable local focus patch")
        }
        guard let renderedCoverage, renderedCoverage.isFinite, renderedCoverage >= 0.001,
              best.robustTailScore >= 0.01, best.microContrast >= 0.005,
              best.coverage >= 0.001 else {
            return (.low, "Rendered detail is weak or below the evidence threshold")
        }
        // Conservative evidence gates, not a calibrated probability of focus.
        let strongDetail = best.robustTailScore >= 0.05 && best.microContrast >= 0.02
        if visualRegion.isAFAnchored, let afDistance {
            if afDistance <= 0.05, strongDetail {
                return (.high, "AF-local patch is spatially aligned")
            }
            return afDistance > 0.05
                ? (.low, "AF-local patch is more than 5% from the AF marker")
                : (.medium, "AF-local detail is measurable but not strong")
        }
        if visualRegion == .global {
            return best.compositeScore >= 0.10
                ? (.medium, "Detail is measurable but global-only")
                : (.low, "Global detail is weak")
        }
        if strongDetail, best.silhouetteFraction < 0.20, (dominance ?? 1) >= 1.08 {
            return (.high, "Interior subject patch clearly dominates")
        }
        return (.medium, "Subject detail is usable but not strongly localized")
    }

    nonisolated static func buildColorizedThresholdedEdges(
        from laplacian: CIImage,
        threshold: Float,
        config: SharpnessConfiguration,
    ) -> CIImage? {
        let extractR = CIFilter.colorMatrix()
        extractR.inputImage = laplacian
        extractR.rVector = CIVector(x: 1, y: 0, z: 0, w: 0)
        extractR.gVector = CIVector(x: 1, y: 0, z: 0, w: 0)
        extractR.bVector = CIVector(x: 1, y: 0, z: 0, w: 0)
        extractR.aVector = CIVector(x: 0, y: 0, z: 0, w: 1)
        guard let grey = extractR.outputImage else { return nil }

        let thresh = CIFilter.colorThreshold()
        thresh.inputImage = grey
        thresh.threshold = threshold
        guard var binary = thresh.outputImage else { return nil }
        if config.erosionRadius > 0 {
            let erode = CIFilter.morphologyMinimum()
            erode.inputImage = binary
            erode.radius = config.erosionRadius
            binary = erode.outputImage ?? binary
        }
        if config.dilationRadius > 0 {
            let dilate = CIFilter.morphologyMaximum()
            dilate.inputImage = binary
            dilate.radius = config.dilationRadius
            binary = dilate.outputImage ?? binary
        }

        let colorize = CIFilter.colorMatrix()
        colorize.inputImage = binary
        colorize.rVector = CIVector(x: 1.0, y: 0, z: 0, w: 0)
        colorize.gVector = CIVector(x: 0.22, y: 0, z: 0, w: 0)
        colorize.bVector = CIVector(x: 0.02, y: 0, z: 0, w: 0)
        colorize.aVector = CIVector(x: 0.92, y: 0, z: 0, w: 0)
        return colorize.outputImage
    }

    private nonisolated static func clip(_ image: CIImage, to rects: [CGRect], extent: CGRect) -> CIImage? {
        guard !rects.isEmpty else { return nil }
        let clear = CIImage(color: .clear).cropped(to: extent)
        let mask = rects.reduce(clear) { partial, rect in
            CIImage(color: .white).cropped(to: rect).composited(over: partial)
        }
        let blend = CIFilter.blendWithMask()
        blend.inputImage = image
        blend.backgroundImage = clear
        blend.maskImage = mask
        return blend.outputImage?.cropped(to: extent)
    }

    private nonisolated static func normalizedRect(_ rect: CGRect, in extent: CGRect) -> CGRect {
        CGRect(
            x: (rect.minX - extent.minX) / extent.width,
            y: 1.0 - (rect.maxY - extent.minY) / extent.height,
            width: rect.width / extent.width,
            height: rect.height / extent.height,
        )
    }

    private nonisolated static func normalizedDistance(from lhs: CGPoint, to rhs: CGPoint) -> Float {
        Float(hypot(lhs.x - rhs.x, lhs.y - rhs.y))
    }

    private nonisolated static func sampleMean(_ samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        return samples.reduce(0, +) / Float(samples.count)
    }

    private nonisolated static func overlapRatio(_ lhs: CGRect, _ rhs: CGRect) -> CGFloat {
        let intersection = lhs.intersection(rhs)
        guard !intersection.isNull, !intersection.isEmpty else { return 0 }
        return (intersection.width * intersection.height) / min(lhs.width * lhs.height, rhs.width * rhs.height)
    }

    private struct PatchSampleGrid {
        let samples: [Float]
        let bounds: CGRect
        let width: Int
        let height: Int

        static let empty = PatchSampleGrid(samples: [], bounds: .zero, width: 0, height: 0)

        func slice(in rect: CGRect) -> PatchSampleGrid? {
            guard width > 0, height > 0, !rect.isNull, !rect.isEmpty,
                  bounds == bounds.integral, rect == rect.integral, bounds.contains(rect)
            else { return nil }
            if rect == bounds { return self }

            let sliceWidth = Int(rect.width)
            let sliceHeight = Int(rect.height)
            let column = Int(rect.minX - bounds.minX)
            // Core Image bitmap row zero is the visual top.
            let firstRow = Int(bounds.maxY - rect.maxY)
            var slice = [Float]()
            slice.reserveCapacity(sliceWidth * sliceHeight)
            for row in firstRow ..< (firstRow + sliceHeight) {
                let start = row * width + column
                slice.append(contentsOf: samples[start ..< (start + sliceWidth)])
            }
            return PatchSampleGrid(samples: slice, bounds: rect, width: sliceWidth, height: sliceHeight)
        }
    }

    private struct PatchShapeEvidence {
        let ringDetailScore: Float
        let compactDetailScore: Float
        let linearEdgePenalty: Float
    }

    private nonisolated static func patchShapeEvidence(
        samples: [Float],
        width: Int,
        height: Int,
    ) -> PatchShapeEvidence {
        guard width > 2, height > 2, samples.count == width * height else {
            return PatchShapeEvidence(ringDetailScore: 0, compactDetailScore: 0, linearEdgePenalty: 0)
        }

        var centerSum: Float = 0
        var centerCount = 0
        var ringSum: Float = 0
        var ringCount = 0
        var outerSum: Float = 0
        var outerCount = 0
        var weightSum: Float = 0
        var weightedX: Float = 0
        var weightedY: Float = 0

        for row in 0 ..< height {
            for col in 0 ..< width {
                let value = max(samples[row * width + col], 0)
                let x = (Float(col) + 0.5) / Float(width) - 0.5
                let y = (Float(row) + 0.5) / Float(height) - 0.5
                let radius = hypot(x, y)
                switch radius {
                case ..<0.16:
                    centerSum += value
                    centerCount += 1

                case ..<0.34:
                    ringSum += value
                    ringCount += 1

                default:
                    outerSum += value
                    outerCount += 1
                }
                weightSum += value
                weightedX += value * x
                weightedY += value * y
            }
        }

        guard weightSum > 1e-6 else {
            return PatchShapeEvidence(ringDetailScore: 0, compactDetailScore: 0, linearEdgePenalty: 0)
        }

        let centerMean = centerSum / Float(max(centerCount, 1))
        let ringMean = ringSum / Float(max(ringCount, 1))
        let outerMean = outerSum / Float(max(outerCount, 1))
        let ringDetail = min(max(ringMean / max(ringMean + outerMean, 1e-6), 0), 1)
        let compactDetail = min(max((centerMean + ringMean) / max(centerMean + ringMean + outerMean, 1e-6), 0), 1)

        let meanX = weightedX / weightSum
        let meanY = weightedY / weightSum
        var covarianceXX: Float = 0
        var covarianceYY: Float = 0
        var covarianceXY: Float = 0
        for row in 0 ..< height {
            for col in 0 ..< width {
                let value = max(samples[row * width + col], 0)
                let x = (Float(col) + 0.5) / Float(width) - 0.5 - meanX
                let y = (Float(row) + 0.5) / Float(height) - 0.5 - meanY
                covarianceXX += value * x * x
                covarianceYY += value * y * y
                covarianceXY += value * x * y
            }
        }
        covarianceXX /= weightSum
        covarianceYY /= weightSum
        covarianceXY /= weightSum
        let trace = covarianceXX + covarianceYY
        let discriminant = sqrt(max((covarianceXX - covarianceYY) * (covarianceXX - covarianceYY) + 4 * covarianceXY * covarianceXY, 0))
        let linearPenalty = trace > 1e-6 ? min(max(discriminant / trace, 0), 1) : 0
        return PatchShapeEvidence(
            ringDetailScore: ringDetail,
            compactDetailScore: compactDetail,
            linearEdgePenalty: linearPenalty,
        )
    }

    nonisolated static func redSamples(in rect: CGRect, from image: CIImage, context: CIContext) -> [Float] {
        redSampleGrid(in: rect, from: image, context: context).samples
    }

    private nonisolated static func redSampleGrid(in rect: CGRect, from image: CIImage, context: CIContext) -> PatchSampleGrid {
        let bounds = rect.integral.intersection(image.extent)
        guard !bounds.isNull, !bounds.isEmpty else { return .empty }

        let width = Int(bounds.width)
        let height = Int(bounds.height)
        guard !Task.isCancelled, width > 0, height > 0 else { return .empty }

        var rgba = [Float](repeating: 0, count: width * height * 4)
        context.render(
            image,
            toBitmap: &rgba,
            rowBytes: width * 16,
            bounds: bounds,
            format: .RGBAf,
            colorSpace: nil,
        )
        guard !Task.isCancelled else { return .empty }
        let samples = stride(from: 0, to: rgba.count, by: 4).map { idx in
            let value = rgba[idx]
            return value.isFinite ? value : 0
        }
        return PatchSampleGrid(samples: samples, bounds: bounds, width: width, height: height)
    }

    private nonisolated static func centerWeightedLaplacian(
        _ image: CIImage,
        center: CGPoint,
        rect: CGRect,
        extent: CGRect,
    ) -> CIImage? {
        let outerRadius = max(min(rect.width, rect.height) * 0.52, 1)
        let innerRadius = max(outerRadius * 0.18, 1)
        let radial = CIFilter.radialGradient()
        radial.center = center
        radial.radius0 = Float(innerRadius)
        radial.radius1 = Float(outerRadius)
        radial.color0 = CIColor(red: 1, green: 1, blue: 1, alpha: 1)
        radial.color1 = CIColor(red: 0, green: 0, blue: 0, alpha: 1)
        guard let mask = radial.outputImage?.cropped(to: extent),
              let multiply = CIFilter(name: "CIMultiplyCompositing")
        else { return nil }
        multiply.setValue(mask, forKey: kCIInputImageKey)
        multiply.setValue(image, forKey: kCIInputBackgroundImageKey)
        return multiply.outputImage?.cropped(to: extent)
    }
}
