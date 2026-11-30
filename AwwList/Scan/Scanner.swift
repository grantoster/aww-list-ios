import Foundation
import Photos
import UIKit
import ImageIO
import CoreLocation

/// Walks the photo library on a background queue, analyzes photos it hasn't seen yet, and reports progress.
@MainActor
final class PhotoScanner: ObservableObject {
    /// Which app's photos this scans (Awwbum's or AwwSnap's; each keeps its own list).
    /// Photos a scan found missing in bulk: removed only if the next scan (even after a relaunch) misses them too.
    var suspectGone: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: mode.key("suspectGone")) ?? []) }
        set { UserDefaults.standard.set(newValue.isEmpty ? nil : Array(newValue), forKey: mode.key("suspectGone")) }
    }
    /// iCloud downloads in flight at once: they wait on the network rather than the processor, so more run in parallel;
    /// back to four in Low Power Mode or when the iPhone is hot.
    static func cloudLanes(lowPower: Bool) -> Int { lowPower ? 4 : 8 }
    let mode: AppMode
    init(mode: AppMode = .aww) { self.mode = mode }
    @Published private(set) var isScanning = false
    @Published private(set) var done = 0
    @Published private(set) var total = 0
    /// When the photos to check were counted (used for the time-left estimate), and how many are stored only in iCloud.
    @Published private(set) var startedAt: Date?
    @Published private(set) var cloudWaiting = 0
    /// The scan's second step (finishing the learned-score fingerprints): how many photos, how many done.
    @Published private(set) var extrasTotal = 0
    @Published private(set) var extrasDone = 0

    /// Photos checked so far in this scan, counted one by one from the workers (`done` only moves every 50).
    /// The background task reports this to iOS every second, which treats a task whose progress stalls as stuck.
    nonisolated let live = Counter()

    private let queue = DispatchQueue(label: "aww.scan", qos: .utility)
    private let cancelFlag = CancelFlag()
    private let changes = LibraryChangeFlag()
    private var hasScanned = false
    private var finishHandlers: [() -> Void] = []
    /// True when the last scan was stopped early (for example by iOS in the background), so the next visit resumes it.
    private(set) var stoppedEarly = false

    /// Runs `handler` when the current scan (and any follow-up for photos added meanwhile) is done,
    /// or right away when nothing is scanning.
    func whenFinished(_ handler: @escaping () -> Void) {
        if isScanning { finishHandlers.append(handler) } else { handler() }
    }

    /// On a fresh Awwbum install, no scan starts (from anywhere) until the first-scan screen's Start button is tapped.
    private func estimatePending(_ library: Library) -> Bool {
        mode == .aww && !library.hadSavedData && !UserDefaults.standard.bool(forKey: mode.key("sawScanEstimate"))
    }

    /// The very first scan of a fresh install keeps the screen from locking (a locked phone pauses the scan).
    private var firstScanKey: String { mode.key("firstScanRunning") }
    private func updateAwake() {
        guard mode == .aww else { return }   // only Awwbum's first scan; AwwSnap never touches the setting
        UIApplication.shared.isIdleTimerDisabled = isScanning && UserDefaults.standard.bool(forKey: firstScanKey)
    }

    private var retryKey: String { mode.key("lastUnavailableRetry") }

    /// Scans on first launch and afterwards only when photos were added or deleted, so opening and closing
    /// photos, or switching back to the app, doesn't start the scan over. Photos that couldn't be loaded
    /// (offline iCloud) are retried automatically about once a day.
    func startIfNeeded(library: Library) {
        // A scan that was told to stop (leaving the app) but is still winding down: start again once it's done.
        if isScanning { if cancelFlag.isCancelled { restartAfterStop = true }; return }
        guard library.ready else { library.whenReady { [weak self] in self?.startIfNeeded(library: library) }; return }
        if estimatePending(library) { return }                       // don't consume a change while a scan is running
        let last = UserDefaults.standard.object(forKey: retryKey) as? Date ?? .distantPast
        let retry = Date().timeIntervalSince(last) > 86_400
        if hasScanned && !retry && !stoppedEarly && !changes.takeChanged() { return }
        start(library: library, retryUnavailable: retry)
    }

    /// `retryUnavailable` also retries photos whose image couldn't be loaded before.
    func start(library: Library, retryUnavailable: Bool = false) {
        guard !isScanning else { if cancelFlag.isCancelled { restartAfterStop = true }; return }
        // Not before the saved library is read (it would look like every photo is new).
        guard library.ready else { library.whenReady { [weak self] in self?.start(library: library, retryUnavailable: retryUnavailable) }; return }
        if estimatePending(library) { return }
        if mode == .aww && !library.hadSavedData { UserDefaults.standard.set(true, forKey: firstScanKey) }
        isScanning = true
        updateAwake()
        startedAt = nil; cloudWaiting = 0; extrasTotal = 0; extrasDone = 0
        total = 0; done = 0                            // so no stale "x of y" shows before counting finishes
        live.reset()
        hasScanned = true
        changes.register()
        _ = changes.takeChanged()
        if retryUnavailable { UserDefaults.standard.set(Date(), forKey: retryKey) }
        cancelFlag.reset()
        let all = Set(library.photos.keys)
        // Photos scored by an older version of the scorer are analyzed again.
        // Counted photos from before Who's Who are measured again to get their face fingerprints.
        let facesAllowed = UserDefaults.standard.bool(forKey: "faceConsent")
        // Without the face recognizer (it failed to load), face prints can't be made: don't re-read photos for them.
        let faceModel = FaceID.available
        let known = Set(library.photos.values.filter {
            $0.version == Scorer.version(self.mode) && !(retryUnavailable && $0.excluded == Scorer.unavailable)
                && ($0.raw == nil || !faceModel || ($0.faceRecords.map { $0.allSatisfy { $0.vec.count == People.dim } } ?? false)
                    || (!facesAllowed && $0.facePrintsOff == true))   // Who's Who off: no face prints needed
                // listed photos from before what's in them was kept (for the Setting filter)
                && !(($0.raw != nil || $0.soft != nil) && $0.scenes == nil)
                // listed photos whose faces were found under older rules (fewer and only bigger faces)
                && !(facesAllowed && faceModel && $0.raw != nil && ($0.faces ?? 0) > 0 && $0.faceVersion != FaceID.version)
                // any photo still holding prints from the old face recognizer is read again (flagged ones too)
                && !(facesAllowed && faceModel && ($0.faceRecords?.contains { $0.vec.count != People.dim } ?? false))
                // set-aside photos from before Claude could overrule Apple get one more look
                && !(Scorer.softReasons.contains($0.excluded ?? "") && $0.softChecked != true
                     && ($0.faces ?? 0) > 0)
                // photos on the list (or offered to Claude) get the fingerprint the learned score needs
                // (and again whenever the fingerprint grows, e.g. when what's in the photo was added)
                && !(($0.raw != nil || $0.soft != nil) && $0.feat?.count != Learner.featureCount
                     && ($0.featChecked != true || $0.feat != nil))
                // file-flagged photos used to be skipped unanalyzed, and held-back ones had no score for Put back
                && !((Scorer.provenanceReasons.contains($0.excluded ?? "") || Scorer.heldBack.contains($0.excluded ?? ""))
                     && ($0.flagVersion ?? 0) < 2)
                // photos with faces but no child label get a score so Claude can be offered them
                && !($0.excluded == "No child" && $0.soft == nil && ($0.faces ?? 0) > 0 && ($0.flagVersion ?? 0) < 3)
                && !Scorer.needsShirtlessRecheck($0) && !Scorer.needsLabelRecheck($0)
                // listed photos from before the Shots filter get the face counts it needs
                && !(($0.raw != nil || $0.soft != nil) && ($0.faces ?? 0) >= 2 && ($0.flagVersion ?? 0) < 7)
        }.map(\.id))
        // Photos that already have a record keep it if they can't be re-read this time (a scored photo keeps its
        // score; a bath photo keeps its exclusion and the quarantine around it).
        let ranked = Set(library.photos.keys)
        // Older records being re-read under new rules: if the photo can't be read again, the old record is kept but
        // marked as done (so it isn't retried every scan), except ones needing the shirtless re-check, which become
        // Unavailable (they guard their neighbors and are retried about once a day).
        let restamp = library.photos.filter { _, p in
            ((Scorer.provenanceReasons.contains(p.excluded ?? "") || Scorer.heldBack.contains(p.excluded ?? "")) && (p.flagVersion ?? 0) < 2)
                || (p.excluded == "No child" && p.soft == nil && (p.faces ?? 0) > 0 && (p.flagVersion ?? 0) < 3)
                || Scorer.needsShirtlessRecheck(p) || Scorer.needsLabelRecheck(p)
                || ((p.raw != nil || p.soft != nil) && (p.faces ?? 0) >= 2 && (p.flagVersion ?? 0) < 7)
                || (facesAllowed && faceModel && p.raw != nil && (p.faces ?? 0) > 0 && p.faceVersion != FaceID.version)
                || ((p.raw != nil || p.soft != nil) && p.scenes == nil)
                // AwwSnap's photos read again for its newer measurements: one that can't be loaded keeps its old result.
                // (Not Awwbum's: there a newer scorer can change the privacy checks, so an unread photo stays unchecked.)
                || (self.mode == .snap && p.version != Scorer.version(self.mode))
        }
        let flag = cancelFlag
        let changes = self.changes
        let me = self
        let mode = self.mode
        // Photos scored in an earlier (stopped) scan that still wait for the second step.
        let pendingExtras: [String: PhotoScore] = library.photos.filter { $0.value.featBase != nil }
        let deferExtras = mode == .aww
        let needPlace = Set(library.photos.values.filter { $0.locChecked != true && ($0.raw != nil || $0.soft != nil) }.map(\.id))
        // When each photo was last read, so one edited in Photos since then is read again (an edit can change what's in it).
        let lastRead: [String: Date?] = library.photos.mapValues { $0.readAt }
        queue.async {
            let opts = PHFetchOptions()
            opts.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
            // Screenshots are left out of the fetch itself: never counted, never loaded, never stored.
            opts.predicate = NSPredicate(format: "mediaType == %d AND (mediaSubtypes & %d) == 0",
                                         PHAssetMediaType.image.rawValue, PHAssetMediaSubtype.photoScreenshot.rawValue)
            opts.includeHiddenAssets = false   // the Hidden album is never looked at
            let assets = PHAsset.fetchAssets(with: opts)
            changes.watch(assets)
            var todo: [PHAsset] = []
            var resume: [ExtraJob] = []
            var alive = Set<String>()
            // Where each photo already on file was taken (read from the photo's details: quick, no image needed).
            var places: [String: CLLocationCoordinate2D?] = [:]
            assets.enumerateObjects { a, _, _ in
                alive.insert(a.localIdentifier)
                if let p = pendingExtras[a.localIdentifier], let b = p.featBase { resume.append(ExtraJob(a, b, p.subjectBox)) }
                if !known.contains(a.localIdentifier) { todo.append(a) }
                else if let r = lastRead[a.localIdentifier],
                        Library.editedSinceRead(r, a.modificationDate, adjusted: r == nil && a.hasAdjustments) { todo.append(a) }
                else if needPlace.contains(a.localIdentifier) {
                    let c = a.location?.coordinate
                    places[a.localIdentifier] = c.flatMap { CLLocationCoordinate2DIsValid($0) && ($0.latitude != 0 || $0.longitude != 0) ? $0 : nil }
                }
            }
            // Favorites first, then newest (the fetch is already newest-first, and this keeps that order within each group),
            // so the photos most likely to matter are ranked earliest and show up while the rest of the scan runs.
            todo = todo.filter { $0.isFavorite } + todo.filter { !$0.isFavorite }
            // Photos about to be read again get a fresh first step, so they aren't also resumed.
            let todoIDs = Set(todo.map(\.localIdentifier))
            resume = resume.filter { !todoIDs.contains($0.asset.localIdentifier) }
            if !places.isEmpty { let found = places; Task { @MainActor in library.setPlaces(found) } }
            // Includes photos moved to the Hidden album since the last scan: their records are dropped. With
            // Limited access, photos outside the selection only look gone: they're kept, just not listed.
            let missing = all.subtracting(alive)
            let count = todo.count
            let limited = PHPhotoLibrary.authorizationStatus(for: .readWrite) == .limited
            Task { @MainActor in
                if limited { library.setNotVisible(missing) } else {
                    library.setNotVisible([])
                    // A fetch that suddenly misses many photos (Photos still starting up, say) removes nothing yet:
                    // those go only if they're missing again next time, so scores (and Claude's) aren't lost to a hiccup.
                    if missing.count > 50 && missing.count * 4 > all.count {
                        library.remove(missing.intersection(me.suspectGone)); me.suspectGone = missing
                    } else {
                        library.remove(missing); me.suspectGone = []
                    }
                }
                me.total = count; me.done = 0; me.startedAt = Date()
            }

            // Several photos are analyzed at once (six workers while the app is open). Photos already on the phone go first;
            // ones stored only in iCloud ("Optimize iPhone Storage") are downloaded afterwards, eight at a time (downloads wait on the network, not the processor).
            // Gentler on battery and heat: one photo at a time in Low Power Mode or when the iPhone is hot.
            let pi = ProcessInfo.processInfo
            let workers = pi.isLowPowerModeEnabled || pi.thermalState == .serious || pi.thermalState == .critical
                ? 1 : Analyzer.inBackground.value ? 2   // gentler while the app is closed (on battery, CPU only)
                : 6   // six photos at a time while the app is open
            let collector = Collector()
            let extraJobs = ExtraJobs()
            let live = me.live
            func post(_ r: PhotoScore?) {
                // Move the counter every 10 photos (the saved batches are 50), so it never looks stuck.
                let seen = live.addAndGet()
                if seen % 10 == 0 { Task { @MainActor in me.done = max(me.done, seen) } }
                if let ready = collector.add(r) {
                    let (out, n) = ready
                    Task { @MainActor in library.add(out); me.done = max(me.done, n) }
                }
            }
            func runPass(_ list: [PHAsset], network: Bool, lanes: Int) -> [PHAsset] {
                let deferred = Deferred()
                let group = DispatchGroup()
                for lane in 0..<lanes {
                    group.enter()
                    // Below the screen's priority, so scrolling and tapping stay smooth while photos are checked.
                    DispatchQueue.global(qos: .utility).async {
                        defer { group.leave() }
                        let analyzer = Analyzer()
                        let manager = PHImageManager()
                        for k in stride(from: lane, to: list.count, by: lanes) {
                            if flag.isCancelled { return }
                            switch analyzePhoto(list[k], analyzer: analyzer, manager: manager, network: network, ranked: ranked, restamp: restamp, mode: mode, deferExtras: deferExtras) {
                            case .done(let r):
                                if let r, let b = r.featBase { extraJobs.add(ExtraJob(list[k], b, r.subjectBox)) }
                                post(r)
                            case .inCloud: deferred.add(list[k])
                            }
                        }
                    }
                }
                group.wait()
                return deferred.items
            }
            let cloudOnly = runPass(todo, network: false, lanes: workers)
            let waiting = cloudOnly.count
            Task { @MainActor in me.cloudWaiting = waiting }
            if !flag.isCancelled && !cloudOnly.isEmpty { _ = runPass(cloudOnly, network: true, lanes: PhotoScanner.cloudLanes(lowPower: workers == 1)) }
            let (firstBatch, checked) = collector.drain()
            var batch = firstBatch

            // Second step: the slower measurements for the learned score, for the photos that got a first-step result.
            // The ranking is already usable by now; the learned score fills in as these finish.
            let jobs = extraJobs.items + resume
            if !flag.isCancelled && !jobs.isEmpty {
                let early = batch
                batch = []   // handed over now, not again at the end
                Task { @MainActor in library.add(early) }   // first-step results are in the library before the second step starts
                let results = ExtraResults()
                func runExtras(_ list: [ExtraJob], network: Bool, lanes: Int) -> [ExtraJob] {
                    let later = ExtraJobs()
                    let group = DispatchGroup()
                    for lane in 0..<lanes {
                        group.enter()
                        DispatchQueue.global(qos: .utility).async {
                            defer { group.leave() }
                            let analyzer = Analyzer()
                            let manager = PHImageManager()
                            for k in stride(from: lane, to: list.count, by: lanes) {
                                if flag.isCancelled { return }
                                let j = list[k]
                                // Own autorelease pool per photo, like the first step: without it the Vision and image objects of
                                // thousands of photos pile up on this thread until iOS ends the app for using too much memory.
                                let o = autoreleasepool {
                                    completeFingerprint(j.asset, base: j.base, subjectBox: j.box, analyzer: analyzer,
                                                        manager: manager, network: network)
                                }
                                if case .inCloud = o { later.add(j) }
                                live.add()   // keeps iOS's background task seeing progress
                                if let (d, f, n) = results.add(o) { Task { @MainActor in library.setFeats(done: d, failed: f); me.extrasDone = max(me.extrasDone, n) } }
                            }
                        }
                    }
                    group.wait()
                    return later.items
                }
                let total = jobs.count
                Task { @MainActor in me.extrasTotal = total; me.extrasDone = 0 }
                let inCloud = runExtras(jobs, network: false, lanes: workers)
                if !flag.isCancelled && !inCloud.isEmpty { _ = runExtras(inCloud, network: true, lanes: PhotoScanner.cloudLanes(lowPower: workers == 1)) }
                let (d, f, _) = results.drain()
                Task { @MainActor in library.setFeats(done: d, failed: f) }
            }

            let out = batch, n = checked
            Task { @MainActor in
                library.add(out); library.finishScan()
                me.done = n; me.isScanning = false; me.cloudWaiting = 0; me.extrasTotal = 0; me.extrasDone = 0
                if !flag.isCancelled { UserDefaults.standard.set(false, forKey: me.firstScanKey) }
                me.updateAwake()
                me.stoppedEarly = flag.isCancelled
                // Photos added while scanning are picked up right away (unless the scan was stopped); a stopped
                // scan that was asked to run again (you came back to the app) picks up where it left off.
                let again = me.restartAfterStop && AppMode.current == me.mode
                me.restartAfterStop = false
                if again || (!flag.isCancelled && me.changes.peekChanged()) {
                    me.start(library: library)
                } else {
                    let handlers = me.finishHandlers
                    me.finishHandlers = []
                    handlers.forEach { $0() }
                }
            }
        }
    }

    func stop() { cancelFlag.cancel(); restartAfterStop = false }
    /// Asked to scan again while a stopped scan was still finishing up (see startIfNeeded).
    private var restartAfterStop = false

    /// True when photos were added or changed since the last scan, or it was stopped before finishing.
    var needsScan: Bool { !estimateWaiting && (stoppedEarly || changes.peekChanged()) }
    /// A fresh Awwbum install that hasn't tapped Start on the first-scan screen yet: nothing is waiting to scan.
    private var estimateWaiting: Bool { estimatePending(Shared.library(mode)) }
}

/// Reads the file details that reveal AI generation or retouching: the original file name, the app that wrote
/// it, camera make, file type, and any AI-provenance tag. Only the first 512 KB of the file is read (where those
/// details live), and only from files already on the phone (no download).
func fileInfo(_ asset: PHAsset, manager: PHImageManager) -> Provenance.FileInfo {
    var info = Provenance.FileInfo()
    let resources = PHAssetResource.assetResources(for: asset)
    let original = resources.first { $0.type == .photo } ?? resources.first
    info.filename = original?.originalFilename ?? ""
    info.isPNG = (original?.uniformTypeIdentifier ?? "").lowercased().contains("png")
    // The original, plus the edited version when the photo was edited (where AI tools leave their tag).
    let edited = resources.first { $0.type == .fullSizePhoto }
    info.headerRead = false
    for (resource, isOriginal) in [(original, true), (edited, false)] {
        guard let resource, let header = headerBytes(resource) else { continue }
        let (data, complete) = header
        if isOriginal { info.headerRead = true }
        if Provenance.hasAIMarker(data) { info.aiMarker = true }
        var src = CGImageSourceCreateIncremental(nil)
        CGImageSourceUpdateData(src, data as CFData, complete)
        if CGImageSourceCopyPropertiesAtIndex(src, 0, nil) == nil, let whole = CGImageSourceCreateWithData(data as CFData, nil) {
            src = whole
        }
        if let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] {
            let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
            if let sw = tiff[kCGImagePropertyTIFFSoftware] as? String { info.software += " " + sw }
            if isOriginal, let make = tiff[kCGImagePropertyTIFFMake] as? String { info.cameraMake = make }
        }
        if let meta = CGImageSourceCopyMetadataAtIndex(src, 0, nil),
           let tool = CGImageMetadataCopyStringValueWithPath(meta, nil, "xmp:CreatorTool" as CFString) as String? {
            info.software += " " + tool
        }
    }
    return info
}

/// The first `limit` bytes of a resource that is stored on the phone (and whether that was the whole file),
/// or nil (iCloud-only, or nothing arrived within 10 s).
private func headerBytes(_ resource: PHAssetResource, limit: Int = 512 * 1024) -> (Data, Bool)? {
    let manager = PHAssetResourceManager.default()
    let opts = PHAssetResourceRequestOptions()
    opts.isNetworkAccessAllowed = false
    let box = HeaderBox(limit: limit)
    let sem = DispatchSemaphore(value: 0)
    let rid = manager.requestData(for: resource, options: opts, dataReceivedHandler: { chunk in
        if box.append(chunk), let id = box.requestID { manager.cancelDataRequest(id) }
    }, completionHandler: { error in box.finished(error == nil); sem.signal() })
    box.requestID = rid
    if box.isFull { manager.cancelDataRequest(rid) }
    if sem.wait(timeout: .now() + 10) == .timedOut { manager.cancelDataRequest(rid) }
    let data = box.data
    return data.isEmpty ? nil : (data, box.wholeFile && data.count < limit)
}

private final class HeaderBox: @unchecked Sendable {
    private let lock = NSLock()
    private let limit: Int
    private var bytes = Data()
    private var id: PHAssetResourceDataRequestID?
    init(limit: Int) { self.limit = limit }
    var requestID: PHAssetResourceDataRequestID? {
        get { lock.lock(); defer { lock.unlock() }; return id }
        set { lock.lock(); id = newValue; lock.unlock() }
    }
    /// Adds a chunk; returns true once enough has arrived.
    func append(_ chunk: Data) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if bytes.count < limit { bytes.append(chunk.prefix(limit - bytes.count)) }
        return bytes.count >= limit
    }
    var isFull: Bool { lock.lock(); defer { lock.unlock() }; return bytes.count >= limit }
    private var done = false
    /// True when the request finished on its own (not cancelled or timed out), so `data` is the whole file.
    var wholeFile: Bool { lock.lock(); defer { lock.unlock() }; return done }
    func finished(_ ok: Bool) { lock.lock(); done = ok; lock.unlock() }
    var data: Data { lock.lock(); defer { lock.unlock() }; return bytes }
}

/// Thread-safe stop switch shared with the scan queue.
final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return value }
    func cancel() { lock.lock(); value = true; lock.unlock() }
    func reset() { lock.lock(); value = false; lock.unlock() }
}

extension CGImagePropertyOrientation {
    init(_ o: UIImage.Orientation) {
        switch o {
        case .up: self = .up
        case .down: self = .down
        case .left: self = .left
        case .right: self = .right
        case .upMirrored: self = .upMirrored
        case .downMirrored: self = .downMirrored
        case .leftMirrored: self = .leftMirrored
        case .rightMirrored: self = .rightMirrored
        @unknown default: self = .up
        }
    }
}

/// Notes when photos are added to or deleted from the library, so the next foreground visit rescans.
/// Edits, favorites, iCloud sync and Photos' own background analysis don't count.
final class LibraryChangeFlag: NSObject, PHPhotoLibraryChangeObserver, @unchecked Sendable {
    private let lock = NSLock()
    private var changed = false
    private var registered = false
    private var fetch: PHFetchResult<PHAsset>?
    func register() {
        lock.lock(); defer { lock.unlock() }
        guard !registered else { return }
        registered = true
        PHPhotoLibrary.shared().register(self)
    }
    /// The set of photos the last scan saw; changes are measured against it.
    func watch(_ result: PHFetchResult<PHAsset>) { lock.lock(); fetch = result; lock.unlock() }
    func photoLibraryDidChange(_ changeInstance: PHChange) {
        lock.lock(); defer { lock.unlock() }
        // Thumbnails are thrown away only when photos were removed or hidden (or the change can't be told
        // apart); edits, favorites and iCloud syncing keep them, so the lists don't flicker and reload.
        guard let f = fetch, let d = changeInstance.changeDetails(for: f) else { AssetImage.clearCache(); return }
        if !d.hasIncrementalChanges || !d.removedObjects.isEmpty { AssetImage.clearCache() }
        // Added or removed photos (hiding a photo removes it from this fetch, which leaves out the Hidden album).
        if !d.hasIncrementalChanges || !d.insertedObjects.isEmpty || !d.removedObjects.isEmpty { changed = true }
        fetch = d.fetchResultAfterChanges
    }
    /// Returns whether photos were added or deleted since the last call, and resets the flag.
    func takeChanged() -> Bool { lock.lock(); defer { changed = false; lock.unlock() }; return changed }
    func peekChanged() -> Bool { lock.lock(); defer { lock.unlock() }; return changed }
}

/// Holds the result of one image request across threads.
final class LoadedImage: @unchecked Sendable {
    private let lock = NSLock()
    private var value: UIImage?
    private var cloud = false
    func set(_ img: UIImage?, inCloud: Bool = false) { lock.lock(); value = img; cloud = inCloud; lock.unlock() }
    var image: UIImage? { lock.lock(); defer { lock.unlock() }; return value }
    var inCloud: Bool { lock.lock(); defer { lock.unlock() }; return cloud }
}

enum PhotoOutcome { case done(PhotoScore?), inCloud }

/// Analyzes one photo. With `network` off, a photo kept only in iCloud comes back as `.inCloud` for a later pass.
func analyzePhoto(_ asset: PHAsset, analyzer: Analyzer, manager: PHImageManager, network: Bool,
                  ranked: Set<String>, restamp: [String: PhotoScore] = [:], mode: AppMode = .aww,
                  deferExtras: Bool = false) -> PhotoOutcome {
    /// Awwbum scores the kids; AwwSnap scores the grown-ups.
    func score(_ s: Signals) -> (raw: Double?, excluded: String?) { mode == .snap ? SnapScorer.score(s) : Scorer.score(s) }
    /// AwwSnap: on its list, scored or kept with a soft score (swimwear, bare chest).
    func snapListed(_ s: Signals) -> Bool {
        let r = SnapScorer.score(s)
        return r.raw != nil || r.excluded.map { SnapScorer.softScore(s, reason: $0) != nil } == true
    }
    func keepOld() -> PhotoOutcome? {
        guard var old = restamp[asset.localIdentifier] else { return nil }
        // A photo that needs the shirtless re-check and can't be read: treat it as unreadable (never listed, guards
        // the 3 minutes around it, retried about once a day) rather than as checked.
        if Scorer.needsShirtlessRecheck(old) {
            return .done(PhotoScore(id: old.id, date: old.date, raw: nil, excluded: Scorer.unavailable, age: nil,
                                    caption: "", version: Scorer.version(mode)))
        }
        old.flagVersion = 7
        if old.noPairBonus == nil { old.noPairBonus = false }   // couldn't be re-scored: the bonus is taken off when ranking
        old.mainFaces = old.mainFaces ?? old.faces   // couldn't be re-read: keep what's known, don't retry every scan
        old.adults = old.adults ?? 0
        old.version = Scorer.version(mode)   // its held-back or flagged reason stands; just don't keep re-reading it
        if old.faceRecords == nil { old.facePrintsOff = true }   // can't be read now: no face prints, don't retry every scan
        if UserDefaults.standard.bool(forKey: "faceConsent") { old.faceVersion = FaceID.version }   // likewise: not re-read every scan for more faces
        if old.scenes == nil { old.scenes = [] }   // and not for what's in it
        return .done(old)
    }
    return autoreleasepool {
        var signals = Signals()
        signals.isScreenshot = asset.mediaSubtypes.contains(.photoScreenshot)
        // Photos that look AI-generated or face-retouched (from the file's details) are flagged, not dropped:
        // they're analyzed like any other photo and listed, and Claude decides. The file's start is read only for
        // photos that end up on the list (below), since a flag matters for no others.
        var records: [FaceRecord]? = []
        var extrasDeferred = false
        if !signals.isScreenshot {
            let req = PHImageRequestOptions()
            req.deliveryMode = .highQualityFormat   // one callback, at the 768 px size asked for
            req.resizeMode = .fast
            req.isNetworkAccessAllowed = network
            // Wait up to 20 s per photo (an iCloud download on a slow connection), then move on.
            let got = LoadedImage()
            let sem = DispatchSemaphore(value: 0)
            let rid = manager.requestImage(for: asset, targetSize: CGSize(width: 768, height: 768),
                                           contentMode: .aspectFit, options: req) { img, info in
                got.set(img, inCloud: (info?[PHImageResultIsInCloudKey] as? Bool) ?? false)
                sem.signal()
            }
            if sem.wait(timeout: .now() + 20) == .timedOut {
                manager.cancelImageRequest(rid)
                return .done(nil)                  // slow, not broken: tried again on the next scan
            }
            if got.image == nil && !network { return .inCloud }   // not on the phone: try again with iCloud
            // No image even from iCloud: remember that, so it isn't retried on every launch
            // (it's retried about once a day, and from Settings).
            guard let img = got.image, let cg = img.cgImage else {
                if let kept = keepOld() { return kept }
                if ranked.contains(asset.localIdentifier) { return .done(nil) }
                return .done(PhotoScore(id: asset.localIdentifier, date: asset.creationDate ?? .distantPast, raw: nil,
                                        excluded: Scorer.unavailable, age: nil, caption: "", version: Scorer.version(mode)))
            }
            // Vision couldn't read it: remember that too, same retry rules.
            guard let measured = analyzer.analyze(cg, orientation: CGImagePropertyOrientation(img.imageOrientation), portrait: mode == .snap) else {
                if let kept = keepOld() { return kept }
                if ranked.contains(asset.localIdentifier) { return .done(nil) }
                return .done(PhotoScore(id: asset.localIdentifier, date: asset.creationDate ?? .distantPast, raw: nil,
                                        excluded: Scorer.unavailable, age: nil, caption: "", version: Scorer.version(mode)))
            }
            signals = measured
            if mode == .snap ? snapListed(measured) : (Scorer.score(measured).raw != nil || Scorer.softScore(measured) != nil || Scorer.poolScore(measured) != nil) {
                if deferExtras {
                    extrasDeferred = true   // the slower measurements for the learned score are made in the scan's second step
                } else {
                    signals.scenePrint = analyzer.scenePrint(cg, orientation: CGImagePropertyOrientation(img.imageOrientation))
                    let ex = analyzer.learningExtras(cg, orientation: CGImagePropertyOrientation(img.imageOrientation), subject: measured.subject)
                    signals.aesthetic = ex.aesthetic; signals.isUtility = ex.utility
                    // AwwSnap leaves the face picture out of its learning: it learns what makes a good photo, never what someone looks like.
                    signals.faceShape = ex.shape; signals.facePrint = mode == .snap ? [] : ex.facePrint; signals.poseAndFocus = ex.poseAndFocus
                }
            }
            // Who's Who's face prints are made only after you turn Who's Who on.
            // Who's Who's face prints are made only after you turn Who's Who on, for photos on the list.
            if (mode == .snap ? snapListed(measured) : Scorer.score(measured).raw != nil) && UserDefaults.standard.bool(forKey: "faceConsent") {
                records = analyzer.facePrints(cg, orientation: CGImagePropertyOrientation(img.imageOrientation),
                                              faces: measured.faces)
            }
        }
        // Undated photos can't be placed in a year or grouped into moments, so they stay off the list.
        // (No fallback to the modification date: that's the edit or import date, which would misfile them.)
        guard let date = asset.creationDate else {
            return .done(PhotoScore(id: asset.localIdentifier, date: .distantPast, raw: nil, excluded: "No date",
                                    age: nil, caption: "", version: Scorer.version(mode)))
        }
        var (raw, excluded) = score(signals)
        var flaggedScore: Double? = nil
        if raw != nil, !signals.isScreenshot, let verdict = Provenance.verdict(fileInfo(asset, manager: manager)) {
            flaggedScore = raw; raw = nil; excluded = verdict
        }
        var poolSoft: Double? = nil
        if mode == .aww, raw == nil, excluded == "No child", Scorer.softScore(signals) == nil, let ps = Scorer.poolScore(signals) {
            excluded = "No child seen"; poolSoft = ps
        }
        let age: AgeGroup? = raw == nil || mode == .snap ? nil : (signals.babyConfidence > 0.5 ? .baby : .kid)
        var p = PhotoScore(id: asset.localIdentifier, date: date,
                           raw: raw, excluded: excluded, age: age, caption: Scorer.caption(signals, date: date),
                           version: Scorer.version(mode), faces: signals.faces.count,
                           faceRecords: (raw != nil || flaggedScore != nil || (mode == .snap && snapListed(signals))) && UserDefaults.standard.bool(forKey: "faceConsent") ? records : nil)
        if (raw != nil || flaggedScore != nil) && !UserDefaults.standard.bool(forKey: "faceConsent") { p.facePrintsOff = true }
        if (raw != nil || (mode == .snap && snapListed(signals))) && UserDefaults.standard.bool(forKey: "faceConsent") && records != nil { p.faceVersion = FaceID.version }
        if raw == nil, let e = excluded, Scorer.softReasons.contains(e) || Scorer.heldBack.contains(e) || Scorer.poolOnly.contains(e) {
            // AwwSnap: only an AI/edited flag (Claude decides) keeps its score; Awwbum's kid checks don't apply.
            p.soft = mode == .snap ? (flaggedScore ?? SnapScorer.softScore(signals, reason: e)) : (flaggedScore ?? poolSoft ?? Scorer.softScore(signals))
            if mode == .aww { p.age = signals.babyConfidence > 0.5 ? .baby : .kid }
        }
        p.softChecked = true
        p.flagVersion = 7
        p.noPairBonus = true
        p.special = signals.labels.contains(where: Scorer.specialLabels.contains) ? 1 : 0
        p.scenes = (raw != nil || p.soft != nil) ? signals.sceneTags : nil   // listed photos only (keeps the save small)
        if let c = asset.location?.coordinate, CLLocationCoordinate2DIsValid(c), c.latitude != 0 || c.longitude != 0 {
            p.lat = c.latitude; p.lon = c.longitude
        }
        p.locChecked = true
        p.readAt = Date()
        let main = signals.mainFaceIndices
        p.mainFaces = main.count
        p.adults = main.filter { signals.isAdult($0) == true }.count
        if signals.privacyHint { p.privacyHold = true }
        // Flagged as a possible bath photo by an older check: the hold stays, even if the stricter check clears it.
        if let old = restamp[asset.localIdentifier], Scorer.heldBack.contains(old.excluded ?? "") || old.privacyHold == true {
            p.privacyHold = true
        }
        p.featChecked = true
        if let base = raw ?? p.soft, !signals.scenePrint.isEmpty {
            p.feat = Learner.encode(signals: Learner.signals(signals, apple: base),
                                    scene: People.embed(signals.scenePrint, dims: Learner.sceneDims),
                                    face: signals.facePrint.isEmpty ? Data() : People.embed(signals.facePrint, dims: Learner.faceDims),
                                    content: Learner.contentBytes(signals.content))
        }
        if extrasDeferred, let base = raw ?? p.soft {
            // Everything but the slower measurements; completeFingerprint finishes it. `feat` stays empty until then.
            p.featBase = Learner.encode(signals: Learner.signals(signals, apple: base), scene: Data(), face: Data(),
                                        content: Learner.contentBytes(signals.content))
            p.subjectBox = signals.subject?.box
        }
        return .done(p)
    }
}

/// The scan's second step for one photo scored without its slower measurements: reads the photo again (small size),
/// measures what the first step left out, and returns the finished fingerprint.
enum ExtrasOutcome { case done(String, Data), failed(String), inCloud, retryLater }

func completeFingerprint(_ asset: PHAsset, base: Data, subjectBox: [Double]?, analyzer: Analyzer,
                         manager: PHImageManager, network: Bool) -> ExtrasOutcome {
    let id = asset.localIdentifier
    let req = PHImageRequestOptions()
    req.deliveryMode = .highQualityFormat
    req.resizeMode = .fast
    req.isNetworkAccessAllowed = network
    let got = LoadedImage()
    let sem = DispatchSemaphore(value: 0)
    let rid = manager.requestImage(for: asset, targetSize: CGSize(width: 768, height: 768),
                                   contentMode: .aspectFit, options: req) { img, info in
        got.set(img, inCloud: (info?[PHImageResultIsInCloudKey] as? Bool) ?? false)
        sem.signal()
    }
    if sem.wait(timeout: .now() + 20) == .timedOut { manager.cancelImageRequest(rid); return .retryLater }
    if got.image == nil && !network { return .inCloud }
    guard let img = got.image, let cg = img.cgImage else { return .failed(id) }
    let o = CGImagePropertyOrientation(img.imageOrientation)
    let scene = analyzer.scenePrint(cg, orientation: o)
    guard !scene.isEmpty else { return .failed(id) }   // same as a single-pass scan: no fingerprint when the whole-photo print fails
    var subject: FaceSignal? = nil
    if let b = subjectBox, b.count == 4 { var f = FaceSignal(); f.box = b; subject = f }
    let ex = analyzer.learningExtras(cg, orientation: o, subject: subject)
    guard let feat = Learner.completing(base, aesthetic: ex.aesthetic, utility: ex.utility, shape: ex.shape,
                                        pose: ex.poseAndFocus, scene: People.embed(scene, dims: Learner.sceneDims),
                                        face: ex.facePrint.isEmpty ? Data() : People.embed(ex.facePrint, dims: Learner.faceDims))
    else { return .failed(id) }
    return .done(id, feat)
}

/// Photos waiting for the scan's second step, and the finished results handed to the library in batches.
final class ExtraJob { let asset: PHAsset; let base: Data; let box: [Double]?
    init(_ a: PHAsset, _ b: Data, _ x: [Double]?) { asset = a; base = b; box = x } }

final class ExtraJobs: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [ExtraJob] = []
    func add(_ j: ExtraJob) { lock.lock(); list.append(j); lock.unlock() }
    var items: [ExtraJob] { lock.lock(); defer { lock.unlock() }; return list }
}

final class ExtraResults: @unchecked Sendable {
    private let lock = NSLock()
    private var done: [String: Data] = [:]
    private var failed: [String] = []
    private var count = 0
    /// Adds one result; returns a batch to hand over every 50.
    func add(_ o: ExtrasOutcome) -> ([String: Data], [String], Int)? {
        lock.lock(); defer { lock.unlock() }
        switch o {
        case .done(let id, let f): done[id] = f; count += 1
        case .failed(let id): failed.append(id); count += 1
        case .inCloud, .retryLater: return nil
        }
        guard count % 50 == 0 else { return nil }
        let out = (done, failed, count); done = [:]; failed = []
        return out
    }
    func drain() -> ([String: Data], [String], Int) { lock.lock(); defer { lock.unlock() }
        let out = (done, failed, count); done = [:]; failed = []; return out }
}

/// Gathers results from the workers and hands them to the library 50 at a time.
final class Collector: @unchecked Sendable {
    private let lock = NSLock()
    private var batch: [PhotoScore] = []
    private var checked = 0
    /// Adds one result; returns a batch to post every 50 photos.
    func add(_ r: PhotoScore?) -> ([PhotoScore], Int)? {
        lock.lock(); defer { lock.unlock() }
        checked += 1
        if let r { batch.append(r) }
        guard checked % 50 == 0 else { return nil }
        let out = batch; batch = []
        return (out, checked)
    }
    func drain() -> ([PhotoScore], Int) { lock.lock(); defer { lock.unlock() }; let out = batch; batch = []; return (out, checked) }
}

/// Photos set aside for the iCloud pass.
final class Deferred: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [PHAsset] = []
    func add(_ a: PHAsset) { lock.lock(); list.append(a); lock.unlock() }
    var items: [PHAsset] { lock.lock(); defer { lock.unlock() }; return list }
}

/// A thread-safe count (photos checked so far).
final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func add() { lock.lock(); n += 1; lock.unlock() }
    func addAndGet() -> Int { lock.lock(); n += 1; let v = n; lock.unlock(); return v }
    func reset() { lock.lock(); n = 0; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return n }
}
