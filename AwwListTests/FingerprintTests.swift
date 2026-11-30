import Foundation
import XCTest
@testable import AwwList

final class FingerprintTests: XCTestCase {
    /// The two-step scan must give exactly the fingerprint a single-step scan gives.
    func testCompletingMatchesOneStepFingerprint() {
        var s = Signals()
        s.childConfidence = 0.8; s.babyConfidence = 0.3; s.sharpness = 0.7
        s.faces = [FaceSignal(area: 0.08, quality: 0.5, smile: true, eyesClosed: false, box: [0.3, 0.3, 0.3, 0.3])]
        s.content = Learner.content(labels: [("baby", 0.8), ("indoor", 0.4)])
        let scene = [Float](repeating: 0.01, count: 300).enumerated().map { Float($0.offset % 7) / 50 }
        let face = [Float](repeating: 0, count: 100).enumerated().map { Float($0.offset % 5) / 40 }

        var full = s
        full.aesthetic = 0.35; full.isUtility = false
        full.faceShape = [0.1, 0.2, 0.3, 0.4, 0.5, 0.6]
        full.poseAndFocus = [0.0, 0.1, 0.2, 0.3, 0.4, 0.5, 0.6, 0.7, 0.8]
        let onePass = Learner.encode(signals: Learner.signals(full, apple: 0.6),
                                     scene: People.embed(scene, dims: Learner.sceneDims),
                                     face: People.embed(face, dims: Learner.faceDims),
                                     content: Learner.contentBytes(full.content))

        let base = Learner.encode(signals: Learner.signals(s, apple: 0.6), scene: Data(), face: Data(),
                                  content: Learner.contentBytes(s.content))
        let twoStep = Learner.completing(base, aesthetic: 0.35, utility: false, shape: full.faceShape,
                                         pose: full.poseAndFocus, scene: People.embed(scene, dims: Learner.sceneDims),
                                         face: People.embed(face, dims: Learner.faceDims))
        XCTAssertEqual(twoStep, onePass)
        XCTAssertEqual(onePass.count, Learner.featureCount)
    }

    func testCompletingRejectsWrongSizeBase() {
        XCTAssertNil(Learner.completing(Data(count: 3), aesthetic: nil, utility: false, shape: [], pose: [],
                                        scene: Data(), face: Data()))
    }
}
