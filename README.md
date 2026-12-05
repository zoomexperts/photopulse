# PhotoPulse (v2.0.6)

A 100% local, native macOS utility built with **SwiftUI**, **PhotoKit**, and **Apple Vision** to clean duplicate photos and automatically categorize your Apple Photos library into iCloud-synced albums—with zero subscriptions, zero cloud uploads, and zero third-party dependencies.

## Features

- **Smart Duplicate Cleanup:** Groups duplicate bursts using Apple Vision feature prints and RGB color histograms, automatically keeps the highest-resolution shot, and lets you trash extras per category into Apple Photos' **Recently Deleted** album.
- **On-Device Image & OCR Categorization:** Classifies subjects (`Cats`, `People`, `Food`, `Drinks`, `Beach`, `Documents`, `Screenshots`, plus custom tags) locally using `VNClassifyImageRequest` alongside Vision OCR (`VNRecognizeTextRequest`) so receipts and documents sort accurately without false positives.
- **Full-Resolution Lightbox Inspector:** Click any thumbnail to inspect it full-size with arrow-key navigation and remove false positives with one click.
- **Incremental "Unfiled Only" Scans:** Organizes matched photos into a persistent `PhotoPulse` folder in Apple Photos (syncing to iPhone/iPad via iCloud) and skips already-filed photos on future scans.

## Requirements

- macOS 13.0 (Ventura) or later
- Apple's built-in Swift compiler (`swiftc` via Xcode Command Line Tools—macOS will prompt to install automatically if not already present)

## Build & Install

1. Click the green **Code** button above and select **Download ZIP**, then unzip the folder.
2. Open **Terminal** inside the unzipped folder and run:
   ```bash
   chmod +x build_app.sh && ./build_app.sh
