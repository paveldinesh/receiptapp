# ReceiptVault — Known Fixes Log

Running log of bugs identified and resolved. Check here before re-diagnosing any issue.  
Format: `[YYYY-MM-DD] Screen/component — what was wrong → what was fixed`

---

## Open / Pending

*(none logged yet)*

---

## Resolved

- [2026-12-09] `test/warranty_entry_test.dart` — added unit and widget tests for warranty-only entries, 12/36m expiry, OCR keyword detection, and empty-state CTA.
- [2026-12-09] `receipt_preview_screen.dart` — added Bill / Warranty card segmented switch and auto-suggest banner on warranty/guarantee OCR keywords.
- [2026-12-09] `add_warranty_screen.dart` & `app_router.dart` — added manual `AddWarrantyScreen` at `/warranty/add` with sticky Save button and `WARRANTY_CARD` marker.
- [2026-12-09] `warranty_screen.dart` — added `+ Add warranty` header CTA and `Add your first warranty` empty-state action button.

- [2026-12-09] `test/scan_and_parser_test.dart` — added unit tests for `parseLineItems` (4-row table, header skip, wrapped name) and `TOTAL 778.50` with `computed: false`.
- [2026-12-09] `receipt_preview_screen.dart` — clear date field and show `"Date not found, please check"` when `purchaseDate` is missing.
- [2026-12-09] `cloud_functions_service.dart` & `receipt_preview_screen.dart` — resolve total from OCR keywords or `line_items` sum with `computed` flag instead of `0.00`.
- [2026-12-09] `cloud_functions_service.dart` — added `parseLineItems` with wrapped-name joining and fallback when AI returns empty `line_items`.
- [2026-12-09] `cloud_functions_service.dart` & `receipt_preview_screen.dart` — added `debugRaw` parse output and collapsible viewer behind `kScanDebugOverlay`.

- [2026-12-09] `test/scan_and_parser_test.dart` — added unit tests for picker guard, null total parser, and `OcrService.isImageReadable` (dark, sharp, blurred).
- [2026-12-09] `ocr_service.dart` & `scan_receipt_screen.dart` — measure Laplacian variance at ~800px wide with named thresholds (`kMinLuminance`, `kMinLaplacianVariance`) and temporary `kScanDebugOverlay`.
- [2026-12-09] `ocr_service.dart` — offloaded `isImageReadable` decode/grayscale/blur check to background isolate via `compute()`.
- [2026-12-09] `.github/workflows/build-apk.yml` — added `flutter analyze --fatal-infos` and `flutter test` before APK build, plus `fix/**` branch trigger.

- [2026-12-09] `lib/` — renamed user-visible `ReceiptVault` strings to `Slipo` across `app_constants.dart`, `dashboard_screen.dart`, and `profile_screen.dart`.
- [2026-12-09] `receipt_preview_screen.dart` — removed duplicate `Add Item` button and moved `Save Receipt` to a sticky `SafeArea` bottom bar.
- [2026-12-09] `cloud_functions_service.dart` & `receipt_preview_screen.dart` — return `null` when total is unreadable (with inline helper text) and surface Cloud Function errors with a Retry banner.
- [2026-12-09] `ocr_service.dart` & `scan_receipt_screen.dart` — added blur/brightness check (`isImageReadable`) before OCR and a document-edge guide overlay.
- [2026-12-09] `scan_receipt_screen.dart` — replaced floating Review tray with thumbnail strip, `Done (n)` top-bar button, and full-screen pinch-zoom/delete/retake viewer.
- [2026-12-09] `scan_receipt_screen.dart` — added `_isPicking` guard and disabled Gallery/shutter buttons while picking/processing to prevent `already_active` crash.
- [2026-12-09] `bottom_nav_bar.dart` — seated `+` in bar with matching shadow, 24px icons, 48dp tap targets, calm active pill with label, and `SafeArea` bottom padding.

- [2026-07-23] `lib/` codebase — resolved 20 analyzer lints (deprecated `activeColor`/`withOpacity`, `sort_child_properties_last`, string interps, const constructors) → 0 issues remaining in `dart analyze`.
- [2026-07-23] `test/` — created initial unit tests in `test/local_receipt_parser_test.dart` for local receipt parsing logic and models.

---

## Rules for This File

- One line per fix; link the screen/widget if helpful.
- If the same bug reappears, add a note rather than a new entry.
- When a fix introduces a new **design rule**, also append it to `docs/design-principles.md`.
- Do not remove resolved entries — they serve as a record against regression.
