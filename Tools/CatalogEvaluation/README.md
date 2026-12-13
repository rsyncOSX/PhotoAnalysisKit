# Before-and-after catalog evaluation

Runs the real PhotoAnalysisKit on a folder of photos at two revisions and compares
the results. Moved here from RawCull's `Scripts/`; it uses no RawCull source code.

From the PhotoAnalysisKit checkout, run:

```sh
python3 Tools/CatalogEvaluation/RunPhotoAnalysisCatalog.py
```

Use macOS 26 or later, Python 3.9 or later, Xcode with Swift 6.2 or later. The
script builds revisions from this clone by default; pass `--kit-repo` to use
another one. Each revision must be a commit or tag in that clone.

The default revision is RawCull's PhotoAnalysisKit pin when a RawCull clone sits
next to this one (pass `--rawcull-repo` if it is elsewhere), otherwise `HEAD`.

1. Choose **before** and enter the folder containing your images and a separate
   results folder. Accept the offered revision or enter another commit or tag.
2. Run the same script again, choose **after**, and enter the same catalog and
   results folders and a different revision (for example the new commit, or
   RawCull's updated pin). The script checks both the filenames and SHA-256
   hashes and reuses the saved labels and settings.
3. Open `after/review.html` for a side-by-side preview and focus overlay, with
   changed burst winners at the top. Use `after/comparison.csv` for individual
   score and failure changes, and `after/comparison.json` for grouped results,
   outcome counts, calibration, and indicative timings. The `before` and
   `after` folders each contain the full diagnostics and exported masks.
   Existing results are preserved. Use another results folder to start over.

## Label a mixed catalog

Put people, animals, and birds in the same catalog. Group comparable shots into
bursts and label the frames you would keep before viewing the scores:

```sh
python3 Tools/CatalogEvaluation/RunPhotoAnalysisCatalog.py --catalog "/path/to/photos" --make-labels labels.csv
```

- Use a category such as `people`, `animal`, or `bird`. Give each burst a unique
  ID and use the same category for every image in that burst.
- Set `preferred` to `yes` for your preferred frame or frames, and `no` for the
  remaining frames in that burst. A burst contributes to agreement only when
  all frames have labels and there is at least one `yes` and one `no`.
- Optionally mark a calibration subset with `calibration=yes`. With no
  calibration labels the runner samples up to 20 images spread across the
  catalog. Calibration is reported separately from the paired mask comparison.
- Optional `iso` and `aperture` override EXIF. Supply both `af_x` and `af_y`
  in the range 0 to 1 from the visual top-left of the upright preview to
  exercise AF-anchored scoring and masks. Omitted AF coordinates stay absent.

Supply the completed CSV at the **before** prompt or via `--labels labels.csv`.
Unlabeled runs still report scores, outcome counts, and visual differences.
They cannot determine whether a ranking agrees with your judgment.

## What the runner exercises

The Python driver builds the selected kit revision in a temporary Swift package.
The Swift runner uses ImageIO upright thumbnails, scalar and batch analysis,
combined analysis and mask rendering, mask generation with supplied and fresh
evidence, global and raw-energy masks, calibration, face evidence, animal crops,
and Vision feature prints. Feature distances use the first successful frame of
a labeled burst as the reference. Standalone photos use a self-distance check.
Results include missing outputs and decode errors. An outcome requires a
suitable photo and metadata to occur in the catalog. The summary includes zero
counts for unobserved focus-failure and region variants.

The default comparison uses a 1024-pixel preview, the automatic preset,
fast quality, and the same configured threshold of 0.46 for both revisions.
A revision can apply its own threshold policy. Use `--maximum-pixels`,
`--preset`, `--quality`, or `--threshold` on the before run to select different
settings. Run another before/after pair to compare another configuration.
