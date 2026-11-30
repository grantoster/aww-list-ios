import Foundation

/// Baby (under 1), Toddler (1 to 3) or Kid (4 and up).
enum AgeGroup: String, Codable, CaseIterable, Identifiable {
    case baby, toddler, kid
    var id: String { rawValue }
    var label: String {
        switch self { case .baby: "Baby"; case .toddler: "Toddler"; case .kid: "Kid" }
    }

    /// The group a child born on `birth` is in on `date`.
    static func of(birth: Date, at date: Date, calendar: Calendar = Calendar(identifier: .gregorian)) -> AgeGroup {
        // Whole days only, so a birthday-party photo counts as the new age all day long.
        let years = calendar.dateComponents([.year], from: calendar.startOfDay(for: birth),
                                            to: calendar.startOfDay(for: date)).year ?? 0
        return years < 1 ? .baby : years < 4 ? .toddler : .kid
    }

    /// Age tags for one photo. Apple doesn't tell apps who is in a photo, so this combines the children's
    /// birthdays with what the photo looks like:
    /// - no birthdays saved: Baby when the photo looks like a baby, otherwise Kid (toddlers can't be told apart);
    /// - one child old enough to be in it: that child's group;
    /// - several children, one face: Baby if it looks like a baby and one of them is a baby, otherwise the
    ///   older children's groups;
    /// - several children and at least as many faces: every child's group (they're probably together);
    ///   a baby with one other face is most likely being held by a grown-up, so just Baby;
    /// - taken before any of the children was born: no age tag (shown under All ages only).
    static func tags(date: Date, birthdays: [Date], looksLikeBaby: Bool, faces: Int,
                     calendar: Calendar = Calendar(identifier: .gregorian)) -> Set<AgeGroup> {
        if birthdays.isEmpty { return looksLikeBaby ? [.baby] : [.kid] }
        let day = calendar.startOfDay(for: date)
        let born = birthdays.filter { calendar.startOfDay(for: $0) <= day }
        let groups = Set(born.map { of(birth: $0, at: date, calendar: calendar) })
        if groups.isEmpty { return [] }
        if groups.count == 1 { return groups }
        if looksLikeBaby && groups.contains(.baby) && faces <= 2 { return [.baby] }
        // Exactly two faces and two children: probably one child with a grown-up, so tag the main subject.
        if faces >= 3 && faces >= born.count { return groups }
        let older = groups.subtracting([.baby])
        return older.isEmpty ? groups : older
    }
}

/// What the scanner learned about one photo. Stored so a photo is only analyzed once.
struct PhotoScore: Codable, Hashable, Identifiable {
    /// PHAsset.localIdentifier
    let id: String
    var date: Date
    /// Raw cuteness from the scorer (0...1). Nil when the photo was left out.
    let raw: Double?
    /// Why the photo was left out (screenshot, no child, swimwear, ...). Nil when it counts.
    let excluded: String?
    var age: AgeGroup?
    /// Short description built from the labels, e.g. "Big smile" or "Two kids together".
    let caption: String
    /// Scorer.version that produced this result; nil for results saved by the first release.
    var version: Int? = nil
    /// Number of faces found (used to tell siblings-together photos from solo ones).
    var faces: Int? = nil
    /// Face fingerprints for Who's Who (counted photos only); nil until measured.
    var faceRecords: [FaceRecord]? = nil
    /// True when Who's Who's face prints weren't made (or were deleted) because Who's Who is off.
    var facePrintsOff: Bool? = nil
    /// Which way of finding faces made `faceRecords` (FaceID.version); older ones are read again.
    var faceVersion: Int? = nil
    /// What's in the photo (Apple's scene labels at 35% or more), for the Setting filter; nil until read.
    var scenes: [String]? = nil
    /// Where it was taken (the photo's own location), if it has one; `locChecked` once looked up.
    var lat: Double? = nil
    var lon: Double? = nil
    var locChecked: Bool? = nil
    /// When the photo was last read (analyzed), to tell an edit made in Photos afterwards.
    var readAt: Date? = nil
    /// Claude's score, description and checks, when this photo was sent to Claude.
    var claude: ClaudeVerdict? = nil
    /// For photos Apple set aside for a soft reason (Scorer.softReasons): the score they'd have had,
    /// so Claude can still be offered them.
    var soft: Double? = nil
    /// True once `soft` has been worked out (it may still be nil when there was nothing to go on).
    var softChecked: Bool? = nil
    /// On-device fingerprint for the learned score (Learner.encode), for photos on the list or offered to Claude.
    var feat: Data? = nil
    /// Awwbum's two-step scan: the fingerprint without the slower measurements (photo-quality score, face shape, pose and focus,
    /// whole-photo and face prints), plus where the main face is. The scan's second step completes it into `feat` and clears both.
    var featBase: Data? = nil
    var subjectBox: [Double]? = nil
    /// True once the fingerprint was attempted (so a photo whose whole-scene print fails isn't retried forever).
    var featChecked: Bool? = nil
    /// 2 once this photo was analyzed under "Apple flags, Claude decides" (provenance-flagged photos are fully
    /// analyzed, and held-back ones get a `soft` score for Put back). Older records of those kinds are re-read.
    var flagVersion: Int? = nil
    /// A faint bath/undressed sign (or a bath flag from an older, stricter check): the photo is listed as usual,
    /// but it and every shot within 10 minutes of it are never sent to Claude.
    var privacyHold: Bool? = nil
    /// Grown-up faces found among the faces checked for being a child (0 when none were; nil: not measured yet).
    var adults: Int? = nil
    /// Faces big enough to be part of the shot (at least a third as tall as the largest face, and 2% of the photo),
    /// so people in the background don't make a close-up a "group". Nil: not measured yet (or a best guess, from the
    /// face count, for an older photo that couldn't be read again).
    var mainFaces: Int? = nil
    /// True: scored without the old bonus for a second face. False: couldn't be re-scored, so the bonus is taken off
    /// when ranking. Nil: not checked yet (see Scorer.pairAdjustment).
    var noPairBonus: Bool? = nil
    /// 1 when Apple saw a special moment or outing (birthday cake, costume, snow, zoo...), 0 when not; nil for photos
    /// scanned before this was recorded.
    var special: Double? = nil
    /// Why Apple flagged a photo that's still listed (water, swimwear, AI image, ...); nil when it wasn't flagged.
    var appleFlag: String? { raw == nil && Scorer.softReasons.contains(excluded ?? "") ? excluded : nil }
}

/// Solo (one child), kids together (two kids), or family and groups (a grown-up in the shot, or three or more faces).
enum ShotKind: String, CaseIterable, Identifiable {
    case solo, kids, family
    var id: String { rawValue }
    var label: String {
        if AppMode.current == .snap {   // AwwSnap: one person, two people, or more
            switch self { case .solo: return "Solo"; case .kids: return "Two together"; case .family: return "Groups" }
        }
        switch self { case .solo: return "Solo"; case .kids: return "Kids together"; case .family: return "Family & groups" }
    }
    /// Solo: one child on their own. Kids together: two kids, no grown-ups. Family & groups: 3 or more, or any grown-up.
    static func of(faces: Int?, adults: Int?) -> ShotKind {
        let f = faces ?? 1
        if f >= 3 || (adults ?? 0) >= 1 { return .family }
        return f <= 1 ? .solo : .kids
    }
}

/// One moment: photos taken less than 60 seconds apart (2 minutes at most), represented by its best shot.
struct Moment: Identifiable, Hashable {
    var id: String { best.id }
    let best: PhotoScore
    let shots: Int
    /// Every shot in the burst, so removing a moment removes all of it.
    let memberIDs: [String]
    /// Calibrated 1...10 score.
    var score: Int
    /// Baby / Toddler / Kid tags (see AgeGroup.tags).
    var ages: Set<AgeGroup> = []
    /// Named people (Who's Who) recognized in the best shot.
    var people: Set<UUID> = []
    /// The on-device (Apple Vision) score, 1–10.
    var apple: Int = 0
    /// Claude's score (1–10, one decimal), when this moment was sent to Claude.
    var claudeScore: Double? = nil
    /// The app's own prediction of Claude's score, once it has learned from Claude (1–10, one decimal).
    var learnedScore: Double? = nil
    /// The on-device value the moment was ranked by (balanced or old scale), for breaking ties.
    var rankRaw: Double = 0
    /// Ranking by Claude or the learned score: the exact value behind the 1–10 (with your votes and thumbs), so
    /// moments in the same bucket are in that order.
    var rankKey: Double? = nil
    /// Ranking by Consolidated: how high this moment sits across the Claude, Learned and Apple rankings (higher is better).
    var consolidated: Double? = nil
    /// Your thumbs up (1) or down (-1) on this moment, 0 if none.
    var reaction: Int = 0
    /// Lower-ranked moments from the same few minutes that look alike, folded under this one on Home (their ids).
    var similar: [String] = []
    /// Claude's description when it has one, otherwise the on-device one.
    var caption: String {
        if let c = best.claude?.caption, !c.isEmpty { return c.prefix(1).uppercased() + c.dropFirst() }
        return best.caption
    }
    var year: Int { Moment.calendar.component(.year, from: best.date) }
    /// One calendar for every moment (looking up Calendar.current each time was a big part of re-ranking).
    static let calendar = Calendar.current
    /// Grown-ups recognized in the shot by Who's Who (named people who were 13 or older then; see Library.rebuild).
    var namedAdults = 0
    var shot: ShotKind {
        if AppMode.current == .snap {   // AwwSnap: by how many people are in the shot
            let f = best.mainFaces ?? best.faces ?? 1
            return f <= 1 ? .solo : f == 2 ? .kids : .family
        }
        return ShotKind.of(faces: best.mainFaces ?? best.faces, adults: max(best.adults ?? 0, namedAdults))
    }
}
