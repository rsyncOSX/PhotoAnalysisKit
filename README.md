# PhotoAnalysisKit

PhotoAnalysisKit is a neutral macOS image-analysis package extracted from
RawCull. It owns sharpness scoring, Vision saliency/classification, focus
evidence and mask rendering, calibration, animal close-up detection, and Vision
feature-print generation and comparison.

The package accepts `CGImage` values plus capture metadata. It deliberately has
no knowledge of RAW formats, file models, application settings, persistence,
cache locations, SwiftUI, or culling decisions.

The checked-in `default.metallib` is built from `Kernels.ci.metal` because
command-line SwiftPM copies Metal source resources but does not compile them.
After editing the kernel, regenerate it with `Tools/build_metallib.sh`.

To compare two revisions of the kit on a folder of your own photos, use
[`Tools/CatalogEvaluation`](Tools/CatalogEvaluation/README.md).

## Requirements

- macOS 26 or newer
- Swift 6 language mode
- Apple Silicon is recommended for the Metal-backed sharpness pipeline

## Package product

- `PhotoAnalysisKit`: dependency-free image-analysis contracts and engines.

## Sharpness analysis

```swift
import PhotoAnalysisKit

let analyzer = PhotoAnalyzer()
let input = PhotoAnalysisInput(
    image: cgImage,
    iso: 800,
    aperture: 5.6,
    normalizedAFPoint: CGPoint(x: 0.5, y: 0.45)
)

let result = await analyzer.analyze(input)
print(result.breakdown?.finalScore as Any)
```

### Comparing frames in a burst

`finalScore` is an absolute edge-energy measure. It rises with exposure and
contrast as well as focus, and it is not comparable across different scenes.
For ranking frames of the same scene, the breakdown also reports:

- `focusRatio` — `1 − E(2s) / E(s)` over the subject region (AF neighbourhood,
  else the saliency region, else the frame), where `E` is the robust-tail
  Laplacian energy after a pre-blur of scale `s`. Exposure and contrast cancel
  out; defocus lowers it. Range 0…1, higher is sharper.
- `focusEvidence.afRobustScore` — the median score of nine overlapping
  AF-centre patches around the AF point. Steadier than `afCenterScore` when the
  AF point jitters by a few pixels between frames.

Rank within a burst only, and normalise by the burst's best frame rather than
by catalog-wide values.

### Noise compensation

The pre-blur that suppresses noise is scaled by an EXIF ISO table by default
(`noiseCompensation = .exifISO`), so identical pixels tagged with a higher ISO
score lower. Set `noiseCompensation = .measured` to scale it by noise measured
in the decoded image instead; the EXIF ISO is then ignored and the measured σ is
reported as `breakdown.measuredNoiseSigma`. The σ→blur mapping (no extra blur
at σ ≤ 0.004, the full 2.2× at σ ≥ 0.020) is a first estimate and should be calibrated on real bursts before it becomes the default.

## Sharpness configuration and cache identity

PhotoAnalysisKit owns the numeric tuning applied by `SharpnessPreset` and
`SharpnessQuality`. Hosts may keep their own persisted or presentation enums,
but should map them to these package values instead of duplicating the tuning
constants.

Hosts that persist sharpness results can use the package-owned descriptor:

```swift
let configuration = SharpnessQuality.balanced.applying(
    to: SharpnessPreset.birdsAndWildlife.applying(
        to: .birdsInFlight
    )
)
let descriptor = PhotoAnalyzer.sharpnessDescriptor(
    for: configuration
)
```

`SharpnessAnalysisDescriptor` contains the package algorithm and policy
versions plus every host-configurable value that affects non-mask sharpness
analysis output. Per-image ISO and aperture remain part of `PhotoAnalysisInput`.
Applications should layer source-selection, decoded-image size, and source-file
identity around this descriptor when building their cache keys.

The host application remains responsible for decoding or demosaicing a source
file into a `CGImage`. This keeps camera-vendor behavior and security-scoped URL
handling outside the analysis package.

## Batch analysis

PhotoAnalysisKit can coordinate bounded concurrent analysis without taking
ownership of file decoding. Each request supplies an asynchronous input provider,
so hosts retain their RAW/JPEG loading policy:

```swift
let requests = files.map { file in
    PhotoAnalysisBatchRequest(id: file.id) {
        guard let image = await decode(file.url) else { return nil }
        return PhotoAnalysisInput(
            image: image,
            iso: file.iso,
            aperture: file.aperture
        )
    }
}

let results = await analyzer.analyzeBatch(
    requests,
    maximumConcurrentTasks: 4
) { progress in
    print("\(progress.completedCount)/\(progress.totalCount)")
}
```

The returned array preserves request order even though progress is reported in
completion order. A `nil` return means the parent task was cancelled; individual
decode failures remain represented by a batch result whose `analysis` is `nil`.

## Animal close-up detection

Pass an upright `CGImage` to detect animal head and eye crop regions using
Apple Vision's animal body pose request.

```swift
import PhotoAnalysisKit

let regions = try await AnimalCloseUpDetector.regions(in: uprightImage)
```

Since 1.4.0 this call is `async`, because the Vision request runs through
`VisionRequestGate` (see below).

Each region has a `kind` of `.head` or `.eye` and a `bounds` rectangle in
normalized image coordinates with the origin at the top left. Head bounds are
clipped to the image, and eye bounds are clipped to the corresponding head.
The detector returns an empty array when it finds no usable head landmarks.

## Vision feature prints

```swift
let backend = VisionFeaturePrintBackend()
let left = try await backend.featurePrint(for: firstImage)
let right = try await backend.featurePrint(for: secondImage)
let distance = try backend.distance(from: left, to: right)
```

Feature prints retain the Vision request revision and a representation version,
so incompatible payloads are rejected before comparison.

## Vision request gate

Every Vision request in the package runs through `VisionRequestGate.shared`:
saliency and classification, feature prints, face rectangles and animal body
pose. The gate runs one request at a time across the process, on its own
serial queue.

`VNImageRequestHandler.perform(_:)` blocks its thread, and Vision needs a free
thread from Swift concurrency's cooperative pool to finish. When too many
requests run at once, every pool thread can end up blocked and the process
stops making progress. With the gate, callers waiting for their turn suspend
instead of holding a pool thread, and the Vision work runs outside the pool.

Hosts that make their own Vision requests can share the same gate:

```swift
let labels = try await VisionRequestGate.shared.run {
    let request = VNClassifyImageRequest()
    try VNImageRequestHandler(cgImage: image).perform([request])
    return (request.results ?? []).map(\.identifier)
}
```

- The body builds the Vision request and handler itself and returns only
  `Sendable` values. Vision types are not `Sendable`.
- If the calling task is cancelled before its turn, `run` throws
  `CancellationError` and the body is skipped. A body that has started runs to
  the end.
- Never call `run` from inside a body. The inner call waits for the outer one,
  which never finishes.
