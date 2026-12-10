# First real manga page benchmark

This benchmark exercises mReader's **actual local OCR/structure pipeline** on the licensed fixture `mreaderTests/Fixtures/sample_shirohage_manga.jpg`.

It is intentionally split into two kinds of evidence:

- `sample_shirohage_manga.baseline.json`: observed output from `MangaOCRPipeline` on a specific OS/Xcode/Vision runtime.
- `sample_shirohage_manga.gold.json`: a machine-assisted annotation **candidate**. It is not quality ground truth until a person checks every region, resolves page state, records a review receipt for the exact source image, and changes `verificationStatus` from `candidate` to `humanVerified`.

Do not compare a candidate annotation against the same OCR run and report that result as accuracy. That would make the system grade itself.

## Integrity rules

- Machine-generated page annotations always start with `expectedPageState: unknown`. OCR output may suggest that text exists or does not exist, but it cannot establish benchmark truth about `completed`, `partial`, `noText` or `failed`.
- A page becomes reportable gold only after a human reviewer resolves the page state, verifies the regions/order/grouping, sets `verificationStatus` to `humanVerified`, records a valid `review` receipt, and the manifest entry is `ready`.
- A review receipt records the human reviewer, ISO-8601 review time, review method and SHA-1 of the exact source image. A status flip without this receipt remains non-reportable.
- `TranslationGoldBaselineScorer` refuses non-reportable annotations instead of emitting pseudo-accuracy for candidates.
- `bubbleBlockCount` is the number of grouped output blocks produced by the pipeline. It is not a count of physical speech balloons.
- `physicalBubbleCount` counts unique non-nil detected bubble rectangles carried by those blocks. A value of `0` is valid even when `bubbleBlockCount` is nonzero.
- Baseline schema v2 records capture provenance so results from different Xcode/Vision/runtime environments are not silently compared as if they were equivalent.

The pinned Shirohage baseline was captured on GitHub Actions from commit `4675a607c2b7835671631c27475e8a911b914d7b`, workflow run `34705735085`, using Xcode 26.5 (`17F66`), `iphonesimulator26.5`, iPhone 17 on iOS 26.5. Its OCR text, geometry, confidence and latency remain an observed diagnostic snapshot, not quality ground truth.

## Run the baseline in Xcode

1. Open `mreader.xcodeproj` and select the `mreader` scheme.
2. Edit Scheme → Test → Arguments → Environment Variables.
3. Add `MREADER_RUN_PAGE_BENCHMARK` with value `1`.
4. In the Test navigator, run only:
   `TranslationFirstPageBaselineTests/testGenerateShirohagePageBaselineWhenOptedIn`.
5. Open the test result attachments:
   - `sample_shirohage_manga.baseline.json`
   - `sample_shirohage_manga.gold.candidate.json`

Without the environment variable the real-page test is skipped, so ordinary CI stays deterministic.

## Run from Terminal

The following uses the same simulator family as CI. If your installed Xcode/runtime differs, change `DESTINATION` accordingly.

```bash
export MREADER_RUN_PAGE_BENCHMARK=1
export DESTINATION='platform=iOS Simulator,name=iPhone 17,OS=26.5'

xcodebuild \
  -project mreader.xcodeproj \
  -scheme mreader \
  -configuration Debug \
  -destination "$DESTINATION" \
  -derivedDataPath /tmp/MReaderBenchmarkDerivedData \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  SWIFT_STRICT_CONCURRENCY=complete \
  build-for-testing

xcodebuild \
  -project mreader.xcodeproj \
  -scheme mreader \
  -configuration Debug \
  -destination "$DESTINATION" \
  -derivedDataPath /tmp/MReaderBenchmarkDerivedData \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  SWIFT_STRICT_CONCURRENCY=complete \
  -only-testing:mreaderTests/TranslationFirstPageBaselineTests/testGenerateShirohagePageBaselineWhenOptedIn \
  test-without-building
```

The test logs one summary line with detected language, raw/resolved/line/grouped-bubble-block/physical-bubble/rejected counts and elapsed time. The JSON attachments contain the complete block-level result and runtime provenance.

## Human verification: turn the candidate into real gold

Start with `docs/shirohage-gold-review.md` and `docs/shirohage-gold-review-overlay.png`. The overlay places numbered boxes over the current nine machine-generated candidate regions so a reviewer can check the image and JSON against the same identifiers. It is a review aid, not ground truth.

Open the source image and `sample_shirohage_manga.gold.json` side by side. For every translatable text region:

1. **Coverage:** add any missed dialogue/narration/SFX region and delete false text detections.
2. **Source text:** correct the Japanese text character by character. Do not copy the model's translation back into the source field.
3. **Geometry:** correct normalized `rect` values (`x`, `y`, `width`, `height`, all relative to the page in the same coordinate convention used by the benchmark).
4. **Reading order:** assign `readingOrder` according to the actual manga reading sequence, not the OCR output order. Values must be contiguous from `0`.
5. **Bubble grouping:** lines in the same physical speech balloon share one non-empty `bubbleID`; text with no real balloon remains independent rather than receiving a fabricated bubble.
6. **Reference translation:** optionally add a human-reviewed Simplified Chinese translation under `referenceTranslations[regionID]`. Multiple natural translations can be valid; this field is a review anchor, not an automatic naturalness score.
7. Explicitly resolve `expectedPageState` from `unknown` to `completed`, `partial`, `noText` or `failed` based on the human review.
8. Add `review` with the real human reviewer, ISO-8601 review timestamp, `method: visualHumanReview`, and SHA-1 of the exact reviewed image. The pinned Shirohage source SHA-1 is `8c828fc750e946ce94038a00782cbe115537c15e`.
9. After the entire page has been checked, set `verificationStatus` to `humanVerified`.
10. Only then change the corresponding manifest sample from `pending` to `ready`.
11. Run the benchmark tests; only a reportable annotation may enter `TranslationGoldBaselineScorer` and emit detection recall, mean region CER, reading-order and grouping metrics.

A `ready` page whose annotation is still a candidate, has unresolved page state, lacks a valid review receipt, or violates structural validation must fail the benchmark contract tests.

## What to inspect in the app

For an end-to-end translation check, import the fixture as a one-page comic (or otherwise open the page in mReader), then:

- source language: Japanese;
- target language: Simplified Chinese;
- enable AI translation;
- use your normal provider/model and record which one you used;
- run the same page at least twice when checking consistency.

Check the following separately rather than giving one subjective score:

- every real dialogue/narration region is found;
- no artwork is hallucinated as text;
- multi-line text from one bubble stays together;
- adjacent different bubbles are not merged;
- reading order matches the page;
- negation, names, quantities and tone survive translation;
- no translated text becomes microscopic, clipped or escapes its safe region;
- in-place presentation is used only for reliable dialogue when enabled; uncertain text uses assist overlay and SFX remains annotation-first;
- note total translation time and obvious retries/failures.

Simulator and physical-device OCR can differ because Apple Vision/ImageAnalyzer behavior is runtime-dependent. For product-quality judgment, repeat the page on the iPhone/iPad you actually read on and treat that as a separate baseline rather than assuming simulator output is identical.


## Release comparison

Use the fixed samples in `mreaderTests/Fixtures/translation_quality_manifest.json` as the starting set. Record the image SHA-1 and reuse the same page, provider, model version, target language, recognition mode and device on both builds. Keep the manifest status of candidates until a reviewer signs off on the source image and labels. Add licensed and reviewed pages for vertical Japanese, across-panel dialogue, small type, sound effects, dialogue over a face, and reversed columns. Record coverage separately for each case before pooling results.

1. Capture the source page and both rendered translations at the same zoom. Assign random A/B labels per page and keep the mapping hidden until the reviewer submits the result.
2. Record the number of source bubbles, omissions, incorrect bubble assignments, obscured text or faces, name inconsistencies, and times the reviewer needs to switch to the original. Use the source bubble count as the denominator for omissions and assignment errors.
3. Record time to usable translation and full-page completion separately. Record whether the page used a cache hit, Apple language packs, or a network provider.
4. Reveal the build labels after scoring. Report raw counts and paired changes per case along with preference or tie. Keep simulator diagnostics and physical-device results in separate rows.

| Sample and SHA-1 | A/B | Source bubbles | Missing | Wrong bubble | Obscuration | Name changes | Switches to original | Usable time | Complete time | Preference |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---|
| | | | | | | | | | | |
