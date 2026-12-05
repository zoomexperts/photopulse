// ==============================================================================
// File:        PhotoPulse.swift
// App:         PhotoPulse
// Version:     2.0.6 (Build 2026.11.26)
// Date/Time:   Thursday, November 26, 2026 at 1:35 PM EST
//
// Module Architecture & Function Overview:
// 1. Metadata & Constants:
//    Tracks application version, build timestamp, and target Apple Photos folder.
// 2. Data Models (PhotoItem, DuplicateGroup, SidebarSelection, CategoryViewMode, LightboxContext):
//    Represents photo assets, resolution scoring, duplicate clusters, sidebar
//    navigation, per-category view modes, and full-size Lightbox inspection state.
// 3. Scanning & Vision Engine (PhotoEngine):
//    - Uses crisp 360x360 .highQualityFormat analysis images so Vision ML sees
//      fine details even when Optimize Mac Storage is enabled.
//    - Runs on-device Vision ML (VNGenerateImageFeaturePrintRequest,
//      VNClassifyImageRequest, VNRecognizeAnimalsRequest, VNDetectFaceRectanglesRequest,
//      and VNRecognizeTextRequest) with a 0.38 general object confidence threshold
//      and whole-word/token taxonomy matching so generic terms never bleed across
//      unrelated objects.
//    - Validates Documents via real OCR text density (VNRecognizeTextRequest) or
//      high-confidence document/receipt labels, preventing cats and food from
//      entering Documents.
//    - Tightens Drinks matching to explicit beverage labels (excluding generic
//      "glass", "cup", "bottle", and "water") so lamps, signs, and stained glass
//      never match Drinks.
//    - Supports removing misclassified photos from a category directly from the UI
//      or Lightbox without deleting them from Apple Photos.
// 4. Crisp Retina Thumbnail, Lightbox Inspector & Duplicate Card Components:
//    - SharpThumbnailView upgrades visible grid tiles to 2x Retina previews.
//    - PhotoLightboxOverlay renders a full-resolution inspector with keyboard
//      arrow navigation, Esc dismissal, metadata display, and a one-click
//      "Remove from <Category>" button.
//    - DuplicateGroupCard renders horizontal side-by-side KEEP/TRASH cards
//      with per-group "Keep All" override and click-to-enlarge support.
// 5. SwiftUI User Interface (ContentView):
//    - Integrates the Lightbox overlay, category-filtered duplicate curation,
//      and scoped "Trash <Category> Dupes" deletion.
// 6. App Entry Point (PhotoPulseApp):
//    Configures the native macOS window scene.
// ==============================================================================

import SwiftUI
import AppKit
import Photos
import Vision

// MARK: - 1. Metadata & Constants

enum AppMetadata {
    static let name = "PhotoPulse"
    static let version = "2.0.6"
    static let buildDate = "2026-11-26 13:35 EST"
    static let rootFolderName = "PhotoPulse"
}

// MARK: - 2. Data Models

struct PhotoItem: Identifiable, Hashable, @unchecked Sendable {
    let id: String
    let asset: PHAsset
    let creationDate: Date
    let pixelWidth: Int
    let pixelHeight: Int
    var thumbnail: NSImage?
    
    var resolutionScore: Int { pixelWidth * pixelHeight }
    var resolutionLabel: String { "\(pixelWidth)×\(pixelHeight)" }
    
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
    static func == (lhs: PhotoItem, rhs: PhotoItem) -> Bool { lhs.id == rhs.id }
}

struct DuplicateGroup: Identifiable, Sendable {
    let id = UUID()
    var items: [PhotoItem]
    
    /// Automatically selects the highest-resolution copy (or oldest capture if tied) to keep.
    var recommendedKeepID: String {
        items.max(by: {
            if $0.resolutionScore == $1.resolutionScore {
                return $0.creationDate > $1.creationDate
            }
            return $0.resolutionScore < $1.resolutionScore
        })?.id ?? items.first!.id
    }
}

enum SidebarSelection: Hashable {
    case duplicates
    case category(String)
}

enum CategoryViewMode: String, CaseIterable {
    case allPhotos = "All Photos"
    case duplicatesOnly = "Duplicates Only"
}

struct LightboxContext: Identifiable, Equatable {
    let id = UUID()
    let items: [PhotoItem]
    var currentIndex: Int
    let sourceCategory: String?
    
    var currentItem: PhotoItem? {
        guard items.indices.contains(currentIndex) else { return nil }
        return items[currentIndex]
    }
}

// MARK: - 3. Scanning & Vision Engine

@MainActor
class PhotoEngine: ObservableObject {
    @Published var authStatus: PHAuthorizationStatus = .notDetermined
    @Published var isScanning = false
    @Published var progress: Double = 0
    @Published var statusMessage = "Set your categories above, then click Scan Library."
    
    // Pre-scan configuration
    @Published var categories: [String] = ["Cats", "People", "Food", "Drinks", "Beach", "Documents", "Screenshots"]
    @Published var newCategoryInput: String = ""
    @Published var unfiledOnly: Bool = true
    @Published var allowNetworkThumbnails: Bool = true
    
    /// Duplicate strictness threshold (lower = stricter exact matches, default 0.22)
    @Published var duplicateThreshold: Double = 0.22
    
    // Scan results & cached fingerprints for live threshold re-clustering
    private var cachedPrints: [(item: PhotoItem, print: VNFeaturePrintObservation, colorHist: [Float])] = []
    @Published var duplicateGroups: [DuplicateGroup] = []
    @Published var selectedForDeletion: Set<String> = []
    @Published var categorizedPhotos: [String: [PhotoItem]] = [:]
    
    private let imageManager = PHCachingImageManager()
    
    var totalCategorizedMatches: Int {
        categorizedPhotos.values.reduce(0) { $0 + $1.count }
    }
    
    init() {
        authStatus = PHPhotoLibrary.authorizationStatus(for: .readWrite)
    }
    
    func addCategoriesFromInput() {
        let parts = newCategoryInput
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        
        for part in parts {
            let formatted = part.prefix(1).uppercased() + part.dropFirst()
            if !categories.contains(where: { $0.caseInsensitiveCompare(formatted) == .orderedSame }) {
                categories.append(formatted)
            }
        }
        newCategoryInput = ""
    }
    
    func removeCategory(_ cat: String) {
        categories.removeAll { $0 == cat }
        categorizedPhotos.removeValue(forKey: cat)
    }
    
    /// Removes a misclassified photo from a single category bucket without deleting it from Apple Photos.
    func removeItemFromCategory(itemID: String, category: String) {
        categorizedPhotos[category]?.removeAll { $0.id == itemID }
        statusMessage = "Removed 1 photo from '\(category)' list."
    }
    
    func requestAccess() {
        PHPhotoLibrary.requestAuthorization(for: .readWrite) { status in
            Task { @MainActor in
                self.authStatus = status
                if status == .authorized || status == .limited {
                    self.startScan()
                }
            }
        }
    }
    
    /// Returns duplicate sets where at least one photo belongs to the specified category (or all sets if nil).
    func filteredDuplicateGroups(forCategory category: String?) -> [DuplicateGroup] {
        guard let category = category else { return duplicateGroups }
        let categoryIDs = Set((categorizedPhotos[category] ?? []).map { $0.id })
        guard !categoryIDs.isEmpty else { return [] }
        return duplicateGroups.filter { group in
            group.items.contains { categoryIDs.contains($0.id) }
        }
    }
    
    /// Returns the asset IDs marked for deletion inside the given subset of duplicate groups.
    func selectedDeletionIDs(in groups: [DuplicateGroup]) -> Set<String> {
        let groupItemIDs = Set(groups.flatMap { $0.items }.map { $0.id })
        return selectedForDeletion.intersection(groupItemIDs)
    }
    
    /// Re-clusters already-scanned photos instantly when the user moves the Strictness slider.
    func reclusterDuplicates() {
        guard !cachedPrints.isEmpty else { return }
        let threshold = Float(duplicateThreshold)
        let prints = cachedPrints
        
        let (groups, autoSelected) = Self.clusterPrints(prints, threshold: threshold)
        self.duplicateGroups = groups
        self.selectedForDeletion = autoSelected
        self.statusMessage = "Updated: \(groups.count) duplicate set(s) at strictness \(String(format: "%.2f", duplicateThreshold))."
    }
    
    func keepAllInGroup(_ group: DuplicateGroup) {
        for item in group.items {
            selectedForDeletion.remove(item.id)
        }
    }
    
    func startScan() {
        guard !isScanning else { return }
        if !newCategoryInput.trimmingCharacters(in: .whitespaces).isEmpty {
            addCategoriesFromInput()
        }
        
        let activeCategories = categories
        let scanUnfiledOnly = unfiledOnly
        let allowNetwork = allowNetworkThumbnails
        let threshold = Float(duplicateThreshold)
        let needsDocumentOCR = activeCategories.contains {
            let k = $0.lowercased()
            return k.contains("document") || k.contains("receipt") || k.contains("paperwork") || k.contains("invoice")
        }
        
        isScanning = true
        progress = 0
        cachedPrints = []
        duplicateGroups = []
        selectedForDeletion = []
        categorizedPhotos = Dictionary(uniqueKeysWithValues: activeCategories.map { ($0, []) })
        statusMessage = scanUnfiledOnly ? "Collecting unfiled photos..." : "Collecting full photo library..."
        
        Task.detached(priority: .userInitiated) {
            var filedAssetIDs = Set<String>()
            if scanUnfiledOnly {
                let userAlbums = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumRegular, options: nil)
                userAlbums.enumerateObjects { collection, _, _ in
                    let assetsInAlbum = PHAsset.fetchAssets(in: collection, options: nil)
                    assetsInAlbum.enumerateObjects { asset, _, _ in
                        filedAssetIDs.insert(asset.localIdentifier)
                    }
                }
            }
            
            let fetchOptions = PHFetchOptions()
            fetchOptions.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
            fetchOptions.predicate = NSPredicate(format: "mediaType == %d", PHAssetMediaType.image.rawValue)
            
            let fetchedAssets = PHAsset.fetchAssets(with: fetchOptions)
            var targetAssets: [PHAsset] = []
            targetAssets.reserveCapacity(fetchedAssets.count)
            
            fetchedAssets.enumerateObjects { asset, _, _ in
                if !scanUnfiledOnly || !filedAssetIDs.contains(asset.localIdentifier) {
                    targetAssets.append(asset)
                }
            }
            
            let total = targetAssets.count
            guard total > 0 else {
                await MainActor.run {
                    self.isScanning = false
                    self.statusMessage = scanUnfiledOnly
                        ? "No unfiled photos found. Uncheck 'Unfiled Only' to scan your full library."
                        : "No photos found in library."
                }
                return
            }
            
            var featurePrints: [(item: PhotoItem, print: VNFeaturePrintObservation, colorHist: [Float])] = []
            var bucketMap: [String: [PhotoItem]] = Dictionary(uniqueKeysWithValues: activeCategories.map { ($0, []) })
            
            let reqOptions = PHImageRequestOptions()
            reqOptions.isSynchronous = true
            reqOptions.deliveryMode = .highQualityFormat
            reqOptions.resizeMode = .exact
            reqOptions.isNetworkAccessAllowed = allowNetwork
            
            for (i, asset) in targetAssets.enumerated() {
                var cgImage: CGImage?
                var nsImage: NSImage?
                
                self.imageManager.requestImage(
                    for: asset,
                    targetSize: CGSize(width: 360, height: 360),
                    contentMode: .aspectFit,
                    options: reqOptions
                ) { image, _ in
                    nsImage = image
                    cgImage = image?.cgImage(forProposedRect: nil, context: nil, hints: nil)
                }
                
                if let cgImage = cgImage {
                    let item = PhotoItem(
                        id: asset.localIdentifier,
                        asset: asset,
                        creationDate: asset.creationDate ?? Date.distantPast,
                        pixelWidth: asset.pixelWidth,
                        pixelHeight: asset.pixelHeight,
                        thumbnail: nsImage
                    )
                    
                    let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
                    let featureReq = VNGenerateImageFeaturePrintRequest()
                    let classifyReq = VNClassifyImageRequest()
                    let animalReq = VNRecognizeAnimalsRequest()
                    let faceReq = VNDetectFaceRectanglesRequest()
                    
                    var requests: [VNRequest] = [featureReq, classifyReq, animalReq, faceReq]
                    var textReq: VNRecognizeTextRequest?
                    if needsDocumentOCR && !asset.mediaSubtypes.contains(.photoScreenshot) {
                        let tr = VNRecognizeTextRequest()
                        tr.recognitionLevel = .fast
                        tr.usesLanguageCorrection = false
                        textReq = tr
                        requests.append(tr)
                    }
                    
                    try? handler.perform(requests)
                    
                    if let fp = featureReq.results?.first as? VNFeaturePrintObservation {
                        let hist = Self.computeColorHistogram(cgImage: cgImage)
                        featurePrints.append((item, fp, hist))
                    }
                    
                    // Store confidence per exact taxonomy identifier
                    var labelConfidences: [String: Float] = [:]
                    if let classifications = classifyReq.results {
                        for obs in classifications where obs.confidence >= 0.30 {
                            let id = obs.identifier.lowercased()
                            labelConfidences[id] = max(labelConfidences[id] ?? 0, obs.confidence)
                        }
                    }
                    if let animals = animalReq.results {
                        for obs in animals {
                            for label in obs.labels where label.confidence >= 0.35 {
                                let id = label.identifier.lowercased()
                                labelConfidences[id] = max(labelConfidences[id] ?? 0, label.confidence)
                            }
                        }
                    }
                    let hasFaces = (faceReq.results ?? []).contains { $0.confidence >= 0.55 }
                    
                    // Evaluate real document text density via Vision OCR
                    let ocrObservations = textReq?.results ?? []
                    let validTextLines = ocrObservations.compactMap { $0.topCandidates(1).first?.string }
                        .filter { $0.trimmingCharacters(in: .whitespacesAndNewlines).count >= 3 }
                    let totalOCRChars = validTextLines.reduce(0) { $0 + $1.count }
                    let hasDenseDocumentText = validTextLines.count >= 5 && totalOCRChars >= 45
                    
                    for category in activeCategories {
                        if Self.matchesCategory(
                            category: category,
                            asset: asset,
                            labelConfidences: labelConfidences,
                            hasFaces: hasFaces,
                            hasDenseDocumentText: hasDenseDocumentText
                        ) {
                            bucketMap[category, default: []].append(item)
                        }
                    }
                }
                
                if i % 10 == 0 || i == total - 1 {
                    let currentProg = Double(i + 1) / Double(total)
                    await MainActor.run {
                        self.progress = currentProg * 0.85
                        self.statusMessage = "Analyzing \(i + 1) of \(total) photos across \(activeCategories.count) categories..."
                    }
                }
            }
            
            await MainActor.run {
                self.statusMessage = "Clustering color-verified duplicates..."
            }
            
            let (finalGroups, finalAutoSelected) = Self.clusterPrints(featurePrints, threshold: threshold)
            let finalPrints = featurePrints
            let finalBucketMap = bucketMap
            
            await MainActor.run {
                self.cachedPrints = finalPrints
                self.duplicateGroups = finalGroups
                self.selectedForDeletion = finalAutoSelected
                self.categorizedPhotos = finalBucketMap
                self.progress = 1.0
                self.isScanning = false
                self.statusMessage = "Scan complete: \(finalGroups.count) duplicate sets found across \(total) photos."
            }
        }
    }
    
    /// Computes a normalized 64-bin (4x4x4) RGB color histogram to separate differently colored shots.
    nonisolated static func computeColorHistogram(cgImage: CGImage) -> [Float] {
        let size = 32
        var bins = [Float](repeating: 0, count: 64)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        var rawData = [UInt8](repeating: 0, count: size * size * 4)
        
        guard let context = CGContext(
            data: &rawData,
            width: size,
            height: size,
            bitsPerComponent: 8,
            bytesPerRow: size * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return bins
        }
        
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: size, height: size))
        
        let pixelCount = Float(size * size)
        for p in 0..<(size * size) {
            let offset = p * 4
            let rBin = Int(rawData[offset]) >> 6
            let gBin = Int(rawData[offset + 1]) >> 6
            let bBin = Int(rawData[offset + 2]) >> 6
            bins[(rBin << 4) | (gBin << 2) | bBin] += 1.0
        }
        
        for i in 0..<64 {
            bins[i] /= pixelCount
        }
        return bins
    }
    
    /// L1 color distance (0.0 = identical palette, 2.0 = completely opposite colors).
    nonisolated static func colorDistance(_ a: [Float], _ b: [Float]) -> Float {
        var diff: Float = 0
        for i in 0..<64 {
            diff += abs(a[i] - b[i])
        }
        return diff
    }
    
    /// Clusters photos only when BOTH structural Vision distance AND color palette distance pass.
    nonisolated static func clusterPrints(
        _ prints: [(item: PhotoItem, print: VNFeaturePrintObservation, colorHist: [Float])],
        threshold: Float
    ) -> ([DuplicateGroup], Set<String>) {
        var visited = Set<Int>()
        var groups: [DuplicateGroup] = []
        let maxColorDiff: Float = min(0.55, threshold * 1.45)
        
        for i in 0..<prints.count {
            if visited.contains(i) { continue }
            var cluster: [PhotoItem] = [prints[i].item]
            visited.insert(i)
            
            for j in (i + 1)..<prints.count {
                if visited.contains(j) { continue }
                
                let cDist = colorDistance(prints[i].colorHist, prints[j].colorHist)
                if cDist > maxColorDiff { continue }
                
                var vDist: Float = 0
                try? prints[i].print.computeDistance(&vDist, to: prints[j].print)
                if vDist < threshold {
                    cluster.append(prints[j].item)
                    visited.insert(j)
                }
            }
            
            if cluster.count > 1 {
                groups.append(DuplicateGroup(items: cluster))
            }
        }
        
        var autoSelected = Set<String>()
        for group in groups {
            let keep = group.recommendedKeepID
            for item in group.items where item.id != keep {
                autoSelected.insert(item.id)
            }
        }
        return (groups, autoSelected)
    }
    
    /// Whole-word / exact-token matching against Vision taxonomy labels (never substring bleed).
    nonisolated static func hasWholeWordMatch(in labelConfidences: [String: Float], terms: Set<String>, minConfidence: Float) -> Bool {
        for (identifier, conf) in labelConfidences where conf >= minConfidence {
            if terms.contains(identifier) {
                return true
            }
            let tokens = identifier.split(whereSeparator: { $0 == "_" || $0 == " " || $0 == "-" }).map { String($0) }
            if tokens.contains(where: { terms.contains($0) }) {
                return true
            }
        }
        return false
    }
    
    /// Matches natural-language category names using whole-word taxonomy matching,
    /// a 0.38 general confidence threshold, and OCR verification for Documents.
    nonisolated static func matchesCategory(
        category: String,
        asset: PHAsset,
        labelConfidences: [String: Float],
        hasFaces: Bool,
        hasDenseDocumentText: Bool
    ) -> Bool {
        let key = category.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        
        if key.contains("screenshot") { return asset.mediaSubtypes.contains(.photoScreenshot) }
        if key.contains("live") { return asset.mediaSubtypes.contains(.photoLive) }
        if key.contains("panorama") || key.contains("pano") { return asset.mediaSubtypes.contains(.photoPanorama) }
        
        if ["people", "person", "faces", "portraits", "family", "friends"].contains(key) {
            return hasFaces || hasWholeWordMatch(in: labelConfidences, terms: ["person", "people", "crowd", "portrait"], minConfidence: 0.45)
        }
        
        if ["documents", "document", "receipts", "receipt", "paperwork", "invoice"].contains(key) {
            if asset.mediaSubtypes.contains(.photoScreenshot) { return false }
            let docTerms: Set<String> = ["document", "receipt", "invoice", "letter", "newspaper", "book", "page", "envelope", "form", "contract"]
            let hasExplicitDocLabel = hasWholeWordMatch(in: labelConfidences, terms: docTerms, minConfidence: 0.45)
            return hasDenseDocumentText || hasExplicitDocLabel
        }
        
        if ["drink", "drinks", "beverage", "beverages", "coffee", "wine", "beer", "cocktail"].contains(key) {
            let drinkTerms: Set<String> = [
                "drink", "beverage", "coffee", "espresso", "latte", "cappuccino",
                "tea", "wine", "beer", "cocktail", "alcohol", "juice", "soda",
                "smoothie", "milkshake", "champagne", "whiskey", "wineglass", "goblet", "teacup"
            ]
            return hasWholeWordMatch(in: labelConfidences, terms: drinkTerms, minConfidence: 0.42)
        }
        
        if ["cats", "cat", "kittens", "kitty", "feline"].contains(key) {
            let catTerms: Set<String> = ["cat", "feline", "kitten", "tabby", "siamese", "persian_cat", "domestic_cat"]
            return hasWholeWordMatch(in: labelConfidences, terms: catTerms, minConfidence: 0.35)
        }
        
        if ["dogs", "dog", "puppies", "puppy", "canine"].contains(key) {
            let dogTerms: Set<String> = ["dog", "canine", "puppy", "hound", "terrier", "retriever", "shepherd"]
            return hasWholeWordMatch(in: labelConfidences, terms: dogTerms, minConfidence: 0.35)
        }
        
        if ["food", "foods", "meal", "meals", "dinner", "lunch", "breakfast", "dish", "dishes"].contains(key) {
            let foodTerms: Set<String> = [
                "food", "meal", "dish", "plate", "platter", "cuisine",
                "dessert", "cake", "pastry", "baked_goods", "bread", "sandwich",
                "pizza", "burger", "pasta", "noodle", "salad", "soup", "steak",
                "meat", "seafood", "sushi", "fruit", "vegetable", "breakfast",
                "lunch", "dinner", "snack", "chocolate", "ice_cream", "cookie"
            ]
            return hasWholeWordMatch(in: labelConfidences, terms: foodTerms, minConfidence: 0.38)
        }
        
        if ["beach", "beaches", "ocean", "sea", "coast"].contains(key) {
            let beachTerms: Set<String> = ["beach", "coast", "shore", "seashore", "sand", "ocean", "sea", "wave", "surf", "tropical"]
            return hasWholeWordMatch(in: labelConfidences, terms: beachTerms, minConfidence: 0.38)
        }
        
        if ["cars", "car", "vehicles", "vehicle", "auto"].contains(key) {
            let carTerms: Set<String> = ["car", "vehicle", "automobile", "sedan", "suv", "truck", "sports_car", "traffic"]
            return hasWholeWordMatch(in: labelConfidences, terms: carTerms, minConfidence: 0.38)
        }
        
        if ["nature", "outdoors", "landscape"].contains(key) {
            let natureTerms: Set<String> = ["outdoor", "landscape", "forest", "mountain", "tree", "sky", "lake", "river", "park", "garden", "flower"]
            return hasWholeWordMatch(in: labelConfidences, terms: natureTerms, minConfidence: 0.38)
        }
        
        var customTerms: Set<String> = [key]
        if key.hasSuffix("s") && key.count > 3 {
            customTerms.insert(String(key.dropLast()))
        }
        return hasWholeWordMatch(in: labelConfidences, terms: customTerms, minConfidence: 0.38)
    }
    
    // MARK: - Library Modification Actions
    
    /// Moves marked duplicates in the specified subset (or all duplicates if nil) to Recently Deleted.
    func deleteDuplicates(in targetGroups: [DuplicateGroup]? = nil, scopeLabel: String? = nil) {
        let groupsToProcess = targetGroups ?? duplicateGroups
        let targetIDs = selectedDeletionIDs(in: groupsToProcess)
        let assetsToDelete = groupsToProcess
            .flatMap { $0.items }
            .filter { targetIDs.contains($0.id) }
            .map { $0.asset }
        
        guard !assetsToDelete.isEmpty else { return }
        
        PHPhotoLibrary.shared().performChanges({
            PHAssetChangeRequest.deleteAssets(assetsToDelete as NSArray)
        }) { success, error in
            Task { @MainActor in
                if success {
                    for idx in self.duplicateGroups.indices.reversed() {
                        self.duplicateGroups[idx].items.removeAll { targetIDs.contains($0.id) }
                        if self.duplicateGroups[idx].items.count <= 1 {
                            self.duplicateGroups.remove(at: idx)
                        }
                    }
                    for cat in Array(self.categorizedPhotos.keys) {
                        self.categorizedPhotos[cat]?.removeAll { targetIDs.contains($0.id) }
                    }
                    self.selectedForDeletion.subtract(targetIDs)
                    let labelSuffix = scopeLabel != nil ? " in '\(scopeLabel!)'" : ""
                    self.statusMessage = "Moved \(assetsToDelete.count) duplicate(s)\(labelSuffix) to Recently Deleted."
                } else {
                    self.statusMessage = "Deletion failed: \(error?.localizedDescription ?? "Unknown error")"
                }
            }
        }
    }
    
    /// Saves a single category into 'PhotoPulse / <Category>' in Apple Photos.
    func applySingleCategory(_ categoryName: String) {
        guard let items = categorizedPhotos[categoryName], !items.isEmpty else { return }
        applyCategoryBatches([(categoryName, items)])
    }
    
    /// Batch-saves all non-empty categories into 'PhotoPulse / <Category>' in a single Photos transaction.
    func applyAllCategories() {
        let batches = categories.compactMap { cat -> (String, [PhotoItem])? in
            guard let items = categorizedPhotos[cat], !items.isEmpty else { return nil }
            return (cat, items)
        }
        guard !batches.isEmpty else { return }
        applyCategoryBatches(batches)
    }
    
    private func applyCategoryBatches(_ batches: [(String, [PhotoItem])]) {
        let folderName = AppMetadata.rootFolderName
        let totalPhotos = batches.reduce(0) { $0 + $1.1.count }
        
        PHPhotoLibrary.shared().performChanges({
            let folderFetch = PHFetchOptions()
            folderFetch.predicate = NSPredicate(format: "title = %@", folderName)
            let existingFolders = PHCollectionList.fetchCollectionLists(with: .folder, subtype: .any, options: folderFetch)
            
            let folderRequest: PHCollectionListChangeRequest
            if let existingFolder = existingFolders.firstObject {
                folderRequest = PHCollectionListChangeRequest(for: existingFolder)!
            } else {
                folderRequest = PHCollectionListChangeRequest.creationRequestForCollectionList(withTitle: folderName)
            }
            
            var newAlbumPlaceholders: [PHObjectPlaceholder] = []
            
            for (categoryName, items) in batches {
                let assets = items.map { $0.asset }
                let albumFetch = PHFetchOptions()
                albumFetch.predicate = NSPredicate(format: "title = %@", categoryName)
                let existingAlbums = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .any, options: albumFetch)
                
                if let collection = existingAlbums.firstObject {
                    let addRequest = PHAssetCollectionChangeRequest(for: collection)
                    addRequest?.addAssets(assets as NSArray)
                } else {
                    let createAlbum = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: categoryName)
                    createAlbum.addAssets(assets as NSArray)
                    newAlbumPlaceholders.append(createAlbum.placeholderForCreatedAssetCollection)
                }
            }
            
            if !newAlbumPlaceholders.isEmpty {
                folderRequest.addChildCollections(newAlbumPlaceholders as NSArray)
            }
        }) { success, error in
            Task { @MainActor in
                if success {
                    self.statusMessage = "Organized \(totalPhotos) photos across \(batches.count) album(s) inside '\(folderName)'."
                } else {
                    self.statusMessage = "Album creation failed: \(error?.localizedDescription ?? "Unknown error")"
                }
            }
        }
    }
}

// MARK: - 4. Crisp Retina Thumbnail, Lightbox Inspector & Duplicate Card Components

struct SharpThumbnailView: View {
    let item: PhotoItem
    let size: CGFloat
    let allowNetwork: Bool
    
    @State private var sharpImage: NSImage?
    
    var body: some View {
        Group {
            if let img = sharpImage ?? item.thumbnail {
                Image(nsImage: img)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: size, height: size)
                    .clipped()
                    .cornerRadius(8)
            } else {
                Rectangle()
                    .fill(Color.secondary.opacity(0.2))
                    .frame(width: size, height: size)
                    .cornerRadius(8)
            }
        }
        .task(id: item.id) {
            let options = PHImageRequestOptions()
            options.deliveryMode = .highQualityFormat
            options.resizeMode = .exact
            options.isNetworkAccessAllowed = allowNetwork
            
            let targetPx = size * 2.0
            PHImageManager.default().requestImage(
                for: item.asset,
                targetSize: CGSize(width: targetPx, height: targetPx),
                contentMode: .aspectFill,
                options: options
            ) { image, _ in
                if let image = image {
                    Task { @MainActor in
                        self.sharpImage = image
                    }
                }
            }
        }
    }
}

struct PhotoLightboxOverlay: View {
    @Binding var context: LightboxContext?
    @ObservedObject var engine: PhotoEngine
    
    @State private var fullImage: NSImage?
    
    private static let dateFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateStyle = .medium
        df.timeStyle = .short
        return df
    }()
    
    var body: some View {
        if let ctx = context, let item = ctx.currentItem {
            ZStack {
                Color.black.opacity(0.84)
                    .ignoresSafeArea()
                    .onTapGesture {
                        context = nil
                    }
                
                VStack(spacing: 14) {
                    // Header bar
                    HStack(spacing: 12) {
                        if let cat = ctx.sourceCategory {
                            Text("\(cat) • \(ctx.currentIndex + 1) of \(ctx.items.count)")
                                .font(.headline)
                                .foregroundColor(.white)
                        } else {
                            Text("Photo \(ctx.currentIndex + 1) of \(ctx.items.count)")
                                .font(.headline)
                                .foregroundColor(.white)
                        }
                        
                        Text(item.resolutionLabel)
                            .font(.caption.monospacedDigit())
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Color.white.opacity(0.15))
                            .foregroundColor(.white)
                            .clipShape(Capsule())
                        
                        Text(Self.dateFormatter.string(from: item.creationDate))
                            .font(.caption)
                            .foregroundColor(.white.opacity(0.75))
                        
                        Spacer()
                        
                        if let cat = ctx.sourceCategory {
                            Button {
                                removeCurrentFromCategory(ctx: ctx, item: item, category: cat)
                            } label: {
                                Label("Remove from \(cat)", systemImage: "minus.circle")
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(.orange)
                        }
                        
                        Button {
                            context = nil
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.title2)
                                .foregroundColor(.white.opacity(0.85))
                        }
                        .buttonStyle(.plain)
                        .keyboardShortcut(.escape, modifiers: [])
                    }
                    .padding(.horizontal, 24)
                    .padding(.top, 18)
                    
                    // Center full-size image with Left/Right navigation
                    HStack(spacing: 16) {
                        Button {
                            step(by: -1)
                        } label: {
                            Image(systemName: "chevron.left.circle.fill")
                                .font(.system(size: 34))
                                .foregroundColor(ctx.currentIndex > 0 ? .white : .white.opacity(0.25))
                        }
                        .buttonStyle(.plain)
                        .disabled(ctx.currentIndex == 0)
                        .keyboardShortcut(.leftArrow, modifiers: [])
                        
                        Spacer()
                        
                        if let img = fullImage ?? item.thumbnail {
                            Image(nsImage: img)
                                .resizable()
                                .aspectRatio(contentMode: .fit)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .cornerRadius(10)
                                .shadow(radius: 16)
                        } else {
                            ProgressView()
                                .controlSize(.large)
                        }
                        
                        Spacer()
                        
                        Button {
                            step(by: 1)
                        } label: {
                            Image(systemName: "chevron.right.circle.fill")
                                .font(.system(size: 34))
                                .foregroundColor(ctx.currentIndex < ctx.items.count - 1 ? .white : .white.opacity(0.25))
                        }
                        .buttonStyle(.plain)
                        .disabled(ctx.currentIndex >= ctx.items.count - 1)
                        .keyboardShortcut(.rightArrow, modifiers: [])
                    }
                    .padding(.horizontal, 24)
                    .padding(.bottom, 22)
                }
            }
            .task(id: item.id) {
                fullImage = nil
                let options = PHImageRequestOptions()
                options.deliveryMode = .highQualityFormat
                options.resizeMode = .fast
                options.isNetworkAccessAllowed = engine.allowNetworkThumbnails
                
                PHImageManager.default().requestImage(
                    for: item.asset,
                    targetSize: CGSize(width: 1800, height: 1800),
                    contentMode: .aspectFit,
                    options: options
                ) { image, _ in
                    if let image = image {
                        Task { @MainActor in
                            self.fullImage = image
                        }
                    }
                }
            }
        }
    }
    
    private func step(by delta: Int) {
        guard var ctx = context else { return }
        let next = ctx.currentIndex + delta
        guard ctx.items.indices.contains(next) else { return }
        ctx.currentIndex = next
        context = ctx
    }
    
    private func removeCurrentFromCategory(ctx: LightboxContext, item: PhotoItem, category: String) {
        engine.removeItemFromCategory(itemID: item.id, category: category)
        var updatedItems = ctx.items
        updatedItems.remove(at: ctx.currentIndex)
        if updatedItems.isEmpty {
            context = nil
        } else {
            let nextIndex = min(ctx.currentIndex, updatedItems.count - 1)
            context = LightboxContext(items: updatedItems, currentIndex: nextIndex, sourceCategory: category)
        }
    }
}

struct DuplicateGroupCard: View {
    let group: DuplicateGroup
    @ObservedObject var engine: PhotoEngine
    var onInspect: ((Int) -> Void)? = nil
    
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Similar Set (\(group.items.count) photos)")
                    .font(.caption.bold())
                    .foregroundColor(.secondary)
                Spacer()
                Button("Keep All") {
                    engine.keepAllInGroup(group)
                }
                .controlSize(.mini)
                .buttonStyle(.bordered)
            }
            
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 12) {
                    ForEach(Array(group.items.enumerated()), id: \.element.id) { idx, item in
                        let isMarkedDelete = engine.selectedForDeletion.contains(item.id)
                        VStack(alignment: .leading, spacing: 6) {
                            ZStack(alignment: .topTrailing) {
                                SharpThumbnailView(
                                    item: item,
                                    size: 160,
                                    allowNetwork: engine.allowNetworkThumbnails
                                )
                                
                                Text(isMarkedDelete ? "TRASH" : "KEEP")
                                    .font(.system(size: 10, weight: .bold))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 3)
                                    .background(isMarkedDelete ? Color.red : Color.green)
                                    .foregroundColor(.white)
                                    .cornerRadius(4)
                                    .padding(6)
                            }
                            .overlay(
                                RoundedRectangle(cornerRadius: 8)
                                    .stroke(isMarkedDelete ? Color.red : Color.green, lineWidth: 2)
                            )
                            .onTapGesture {
                                if isMarkedDelete {
                                    engine.selectedForDeletion.remove(item.id)
                                } else {
                                    engine.selectedForDeletion.insert(item.id)
                                }
                            }
                            
                            HStack(spacing: 4) {
                                Text(item.resolutionLabel)
                                    .font(.caption2.monospacedDigit())
                                    .foregroundColor(.secondary)
                                Spacer()
                                if let onInspect = onInspect {
                                    Button {
                                        onInspect(idx)
                                    } label: {
                                        Image(systemName: "magnifyingglass")
                                            .font(.caption2)
                                            .foregroundColor(.secondary)
                                    }
                                    .buttonStyle(.plain)
                                    .help("Inspect full size")
                                }
                            }
                        }
                    }
                }
            }
        }
        .padding(12)
        .background(Color(NSColor.controlBackgroundColor))
        .cornerRadius(10)
    }
}

// MARK: - 5. SwiftUI User Interface

struct ContentView: View {
    @StateObject private var engine = PhotoEngine()
    @State private var selection: SidebarSelection? = .duplicates
    @State private var dupeCategoryFilter: String? = nil
    @State private var categoryViewMode: CategoryViewMode = .allPhotos
    @State private var lightboxContext: LightboxContext? = nil
    
    var body: some View {
        ZStack {
            NavigationSplitView {
                List(selection: $selection) {
                    Section("Cleanup") {
                        HStack {
                            Label("Duplicates", systemImage: "square.on.square")
                            Spacer()
                            badge("\(engine.duplicateGroups.count)")
                        }
                        .tag(SidebarSelection.duplicates)
                    }
                    
                    Section("Categories") {
                        ForEach(engine.categories, id: \.self) { category in
                            let catDupeCount = engine.filteredDuplicateGroups(forCategory: category).count
                            HStack {
                                Label(category, systemImage: iconForCategory(category))
                                Spacer()
                                if catDupeCount > 0 {
                                    Text("\(catDupeCount) dupes")
                                        .font(.caption2)
                                        .foregroundColor(.orange)
                                }
                                badge("\(engine.categorizedPhotos[category]?.count ?? 0)")
                            }
                            .tag(SidebarSelection.category(category))
                        }
                    }
                }
                .navigationSplitViewColumnWidth(min: 225, ideal: 250)
                .safeAreaInset(edge: .bottom) {
                    Text("v\(AppMetadata.version) • \(AppMetadata.buildDate)")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                }
            } detail: {
                VStack(spacing: 0) {
                    topToolbar
                    Divider()
                    categorySetupBar
                    Divider()
                    
                    if engine.authStatus != .authorized && engine.authStatus != .limited {
                        permissionView
                    } else {
                        switch selection {
                        case .duplicates, .none:
                            duplicatesView
                        case .category(let cat):
                            categoryDetailView(category: cat, items: engine.categorizedPhotos[cat] ?? [])
                        }
                    }
                }
            }
            .frame(minWidth: 1000, minHeight: 660)
            
            PhotoLightboxOverlay(context: $lightboxContext, engine: engine)
        }
    }
    
    private func badge(_ text: String) -> some View {
        Text(text)
            .font(.caption.monospacedDigit())
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Color.secondary.opacity(0.2))
            .clipShape(Capsule())
    }
    
    private func iconForCategory(_ category: String) -> String {
        let lower = category.lowercased()
        if lower.contains("cat") || lower.contains("dog") { return "pawprint.fill" }
        if lower.contains("people") || lower.contains("person") || lower.contains("family") { return "person.2.fill" }
        if lower.contains("food") || lower.contains("meal") { return "fork.knife" }
        if lower.contains("drink") || lower.contains("coffee") || lower.contains("wine") { return "cup.and.saucer.fill" }
        if lower.contains("beach") || lower.contains("water") { return "sun.max.fill" }
        if lower.contains("doc") || lower.contains("receipt") { return "doc.text.fill" }
        if lower.contains("screenshot") { return "camera.viewfinder" }
        if lower.contains("car") { return "car.fill" }
        return "tag.fill"
    }
    
    private var topToolbar: some View {
        HStack(spacing: 12) {
            Button(action: { engine.startScan() }) {
                Label(engine.isScanning ? "Scanning..." : "Scan Library", systemImage: "arrow.clockwise")
            }
            .buttonStyle(.borderedProminent)
            .disabled(engine.isScanning || (engine.authStatus != .authorized && engine.authStatus != .limited))
            
            if engine.isScanning {
                ProgressView(value: engine.progress)
                    .frame(width: 110)
            }
            
            Text(engine.statusMessage)
                .font(.caption)
                .foregroundColor(.secondary)
                .lineLimit(1)
            
            Spacer()
            
            Toggle("Unfiled Only", isOn: $engine.unfiledOnly)
                .toggleStyle(.checkbox)
                .font(.caption)
                .help("Scan only newly synced photos not yet placed in any album")
            
            Toggle("iCloud Fetch", isOn: $engine.allowNetworkThumbnails)
                .toggleStyle(.checkbox)
                .font(.caption)
                .help("Fetch crisp thumbnails from iCloud if Optimize Mac Storage is active")
            
            if engine.totalCategorizedMatches > 0 {
                Button(action: { engine.applyAllCategories() }) {
                    Label("Organize All Categories", systemImage: "folder.badge.plus")
                }
                .buttonStyle(.bordered)
            }
            
            if selection == .duplicates && !engine.selectedForDeletion.isEmpty {
                Button(role: .destructive, action: { engine.deleteDuplicates() }) {
                    Label("Trash All (\(engine.selectedForDeletion.count))", systemImage: "trash")
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Color(NSColor.windowBackgroundColor))
    }
    
    private var categorySetupBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Text("Target Categories:")
                    .font(.caption.bold())
                    .foregroundColor(.secondary)
                
                TextField("Add categories (e.g. Dogs, Sunset, Cars, Mountain)...", text: $engine.newCategoryInput)
                    .textFieldStyle(.roundedBorder)
                    .font(.caption)
                    .frame(maxWidth: 310)
                    .onSubmit { engine.addCategoriesFromInput() }
                
                Button("Add") { engine.addCategoriesFromInput() }
                    .controlSize(.small)
                    .disabled(engine.newCategoryInput.trimmingCharacters(in: .whitespaces).isEmpty)
                
                Spacer()
                
                HStack(spacing: 6) {
                    Text("Dupe Match:")
                        .font(.caption.bold())
                        .foregroundColor(.secondary)
                    Text("Exact")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                    Slider(value: $engine.duplicateThreshold, in: 0.12...0.42, step: 0.02)
                        .frame(width: 110)
                        .onChange(of: engine.duplicateThreshold) {
                            engine.reclusterDuplicates()
                        }
                    Text("Loose")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
            }
            
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(engine.categories, id: \.self) { cat in
                        HStack(spacing: 4) {
                            Text(cat)
                                .font(.caption)
                            Button(action: {
                                if dupeCategoryFilter == cat { dupeCategoryFilter = nil }
                                engine.removeCategory(cat)
                            }) {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.accentColor.opacity(0.14))
                        .clipShape(Capsule())
                    }
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(Color(NSColor.controlBackgroundColor).opacity(0.6))
    }
    
    private var permissionView: some View {
        VStack(spacing: 16) {
            Image(systemName: "photo.on.rectangle.angled")
                .font(.system(size: 48))
                .foregroundColor(.accentColor)
            Text("Photo Library Access Required")
                .font(.title2.bold())
            Text("PhotoPulse runs 100% locally on your Mac to remove duplicate shots and organize your custom categories into synced iCloud albums.")
                .multilineTextAlignment(.center)
                .foregroundColor(.secondary)
                .frame(maxWidth: 440)
            Button("Grant Access & Start Scan") {
                engine.requestAccess()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    
    private var duplicatesView: some View {
        let visibleGroups = engine.filteredDuplicateGroups(forCategory: dupeCategoryFilter)
        let scopedTrashCount = engine.selectedDeletionIDs(in: visibleGroups).count
        
        return VStack(spacing: 0) {
            if !engine.duplicateGroups.isEmpty {
                HStack(spacing: 8) {
                    Text("Filter Dupes:")
                        .font(.caption.bold())
                        .foregroundColor(.secondary)
                    
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            filterPill(
                                title: "All (\(engine.duplicateGroups.count))",
                                isSelected: dupeCategoryFilter == nil
                            ) {
                                dupeCategoryFilter = nil
                            }
                            
                            ForEach(engine.categories, id: \.self) { cat in
                                let count = engine.filteredDuplicateGroups(forCategory: cat).count
                                filterPill(
                                    title: "\(cat) (\(count))",
                                    isSelected: dupeCategoryFilter == cat
                                ) {
                                    dupeCategoryFilter = cat
                                }
                            }
                        }
                    }
                    
                    if let activeFilter = dupeCategoryFilter, scopedTrashCount > 0 {
                        Button(role: .destructive) {
                            engine.deleteDuplicates(in: visibleGroups, scopeLabel: activeFilter)
                        } label: {
                            Label("Trash \(activeFilter) Dupes (\(scopedTrashCount))", systemImage: "trash")
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.red)
                        .controlSize(.small)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(Color(NSColor.controlBackgroundColor).opacity(0.4))
                
                Divider()
            }
            
            if visibleGroups.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "checkmark.circle")
                        .font(.system(size: 40))
                        .foregroundColor(.green)
                    Text(engine.isScanning
                         ? "Analyzing images..."
                         : (dupeCategoryFilter != nil
                            ? "No duplicate sets found in '\(dupeCategoryFilter!)'"
                            : "No duplicate photos found"))
                        .font(.headline)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 16) {
                        ForEach(visibleGroups) { group in
                            DuplicateGroupCard(group: group, engine: engine) { idx in
                                lightboxContext = LightboxContext(items: group.items, currentIndex: idx, sourceCategory: nil)
                            }
                        }
                    }
                    .padding(16)
                }
            }
        }
    }
    
    private func filterPill(title: String, isSelected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.caption.weight(isSelected ? .semibold : .regular))
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(isSelected ? Color.accentColor : Color.secondary.opacity(0.15))
                .foregroundColor(isSelected ? .white : .primary)
                .clipShape(Capsule())
        }
        .buttonStyle(.plain)
    }
    
    private func categoryDetailView(category: String, items: [PhotoItem]) -> some View {
        let catGroups = engine.filteredDuplicateGroups(forCategory: category)
        let catTrashCount = engine.selectedDeletionIDs(in: catGroups).count
        
        return VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text("\(category) (\(items.count))")
                    .font(.headline)
                
                Picker("View", selection: $categoryViewMode) {
                    Text("All Photos (\(items.count))").tag(CategoryViewMode.allPhotos)
                    Text("Duplicates Only (\(catGroups.count))").tag(CategoryViewMode.duplicatesOnly)
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 290)
                
                Spacer()
                
                if categoryViewMode == .duplicatesOnly && catTrashCount > 0 {
                    Button(role: .destructive) {
                        engine.deleteDuplicates(in: catGroups, scopeLabel: category)
                    } label: {
                        Label("Trash \(category) Dupes (\(catTrashCount))", systemImage: "trash")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                }
                
                Button(action: { engine.applySingleCategory(category) }) {
                    Label("Save '\(AppMetadata.rootFolderName) / \(category)' Album", systemImage: "folder.badge.plus")
                }
                .buttonStyle(.borderedProminent)
                .disabled(items.isEmpty)
            }
            .padding(16)
            
            if categoryViewMode == .duplicatesOnly {
                if catGroups.isEmpty {
                    Spacer()
                    VStack(spacing: 8) {
                        Image(systemName: "checkmark.circle")
                            .font(.system(size: 36))
                            .foregroundColor(.green)
                        Text("No duplicate sets found in '\(category)'.")
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 16) {
                            ForEach(catGroups) { group in
                                DuplicateGroupCard(group: group, engine: engine) { idx in
                                    lightboxContext = LightboxContext(items: group.items, currentIndex: idx, sourceCategory: nil)
                                }
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.bottom, 16)
                    }
                }
            } else {
                if items.isEmpty {
                    Spacer()
                    Text(engine.isScanning ? "Scanning library..." : "No matching photos found for '\(category)'.")
                        .foregroundColor(.secondary)
                    Spacer()
                } else {
                    ScrollView {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 12)], spacing: 12) {
                            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                                SharpThumbnailView(
                                    item: item,
                                    size: 150,
                                    allowNetwork: engine.allowNetworkThumbnails
                                )
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    lightboxContext = LightboxContext(
                                        items: items,
                                        currentIndex: index,
                                        sourceCategory: category
                                    )
                                }
                                .help("Click to inspect full size")
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.bottom, 16)
                    }
                }
            }
        }
    }
}

// MARK: - 6. App Entry Point

@main
struct PhotoPulseApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
        }
        .windowStyle(.titleBar)
    }
}
