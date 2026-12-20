import AVFoundation
import CoreImage
import os
import Vision

/// Camera, Vision and ML inference share one serial queue. Live frames stay in RAM.
/// A fresh token invalidates late work before the next capture begins.
final class FaceLabCapture: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    enum Mode: Sendable { case enrollment, comparison, inspection, background }
    enum Issue: Sendable, Equatable {
        case mismatch, trackingLost, meshUnavailable, embeddingFailed, holdSteady, recenter
        case reactionMissing, expressionUnavailable, insufficientSamples, adjustSide
        case openEyes, relaxMouth, nodEyes, nodMouth
        case noCamera, unavailable, noReference, noFace, moveCloser, moveBack, centerFace
        case moreThanOneFace, turnLess, faceForward, angleUnavailable, lowCaptureQuality(Float), imageAnalysisFailed
    }
    enum Update: Sendable {
        case frame(FrameMeasurement, ScanPreview?)
        case template(MeshMap?)
        case blinkTrace(BlinkTrace)
        case enrollmentProgress(FaceLabSweepProgress, quality: Float?, issue: Issue?)
        case comparisonProgress(fraction: Double, issue: Issue?)
        case enrolled(bestQuality: Float?)
        case reference(Data)
        case measured(FaceLabScore)
        case stopped(Issue)
    }

    private static let archiveLog = Logger(subsystem: FaceUnlock.logSubsystem, category: "Sample")

    struct Sample {
        let print: VNFeaturePrintObservation
        let geometry: FaceGeometry
        let matchedGeometry: FaceGeometry?
        let embedding: [Float]
    }

    let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "com.mikeli.duobar.facelab.video", qos: .userInitiated)
    private let output = AVCaptureVideoDataOutput()
    private let cameraInput = CircularCameraInput()
    private var input: AVCaptureDeviceInput?
    private var reference: FaceLabReference<Sample>?
    private var enrollment: FaceLabEnrollment<Sample>?
    private var comparison: FaceLabComparison<Sample>?
    private let pipeline = ScanPipeline()
    private var callback: (@Sendable (Update) -> Void)?
    private var lastAnalysisTime: TimeInterval?
    private var captureObservations: [NSObjectProtocol] = []
    private var model: MeshEstimator?
    private var embeddingModel: FaceEmbedding?
    private var inspection = false
    private var checkingBackground = false
    private var continuingPreview = false
    private var track = TrackedSubject()
    private var reaction = ReactionGate()
    private var blinkCapture = BlinkProfileCapture()
    private var enrollmentBlink: BlinkProfile?
    private var mouthMotion = MouthMotionWindow()
    private var modelFailed = false
    private var lastMeshFailure: MeshFailure?
    private var received = 0
    private var dropped = 0
    private let requestLock = NSLock()
    private var pending: UUID?
    private var captureID: UUID?

    func start(_ mode: Mode, reactionStyle: ReactionStyle, onUpdate: @escaping @Sendable (Update) -> Void) {
        let requestID = UUID()
        requestLock.withLock { pending = requestID }
        queue.async { [self] in
            stopCapture()
            reaction = ReactionGate(challenge: ReactionChallenge(style: reactionStyle))
            guard isCurrent(requestID), AVCaptureDevice.authorizationStatus(for: .video) == .authorized else {
                onUpdate(.stopped(.unavailable))
                return
            }
            guard mode == .enrollment || mode == .background || reference != nil else {
                onUpdate(.stopped(.noReference))
                return
            }
            guard let camera = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .unspecified) else {
                onUpdate(.stopped(.noCamera))
                return
            }
            guard configure(camera) else {
                onUpdate(.stopped(.unavailable))
                return
            }
            // Warm up SFace before the first reaction to avoid a cold prediction
            // on the camera queue just after the gestures.
            callback = onUpdate
            captureID = requestID
            if mode != .background && embeddingModel == nil {
                do {
                    let url = Bundle.main.url(forResource: "SFace", withExtension: "mlmodelc")
                    embeddingModel = try pipeline.prepareEmbedding(url: url)
                } catch {
                    finish(.stopped(.embeddingFailed))
                    return
                }
            }
            switch mode {
            case .enrollment:
                reference = nil
                enrollment = FaceLabEnrollment()
            case .background:
                checkingBackground = true
            case .comparison, .inspection:
                inspection = mode == .inspection
                comparison = FaceLabComparison()
            }
            guard isCurrent(requestID) else { stopCapture(); return }
            observeCaptureErrors()
            session.startRunning()
            guard session.isRunning else {
                finish(.stopped(.unavailable))
                return
            }
        }
    }

    private func isCurrent(_ id: UUID) -> Bool {
        requestLock.withLock { pending == id }
    }

    func stop(clearReference: Bool = false) {
        requestLock.withLock { pending = nil }
        queue.async { [self] in
            stopCapture()
            if clearReference {
                reference = nil
                model = nil
                embeddingModel = nil
            }
        }
    }

    func takeMeasurement() {
        queue.async { [weak self] in
            guard let self, self.inspection, self.comparison != nil else { return }
            guard self.reaction.beginBurst() else {
                self.finish(.stopped(.reactionMissing))
                return
            }
            self.inspection = false
            self.continuingPreview = true
            self.comparison = FaceLabComparison()
        }
    }

    private func configure(_ camera: AVCaptureDevice) -> Bool {
        guard let input = try? AVCaptureDeviceInput(device: camera) else { return false }
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        guard session.canAddInput(input) else { return false }
        session.addInput(input)
        self.input = input
        guard session.canAddOutput(output) else {
            session.removeInput(input)
            self.input = nil
            return false
        }
        session.addOutput(output)
        if let connection = output.connection(with: .video), connection.isVideoMirroringSupported {
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = false
        }
        if session.canSetSessionPreset(.vga640x480) { session.sessionPreset = .vga640x480 }
        // MPImage(pixelBuffer:) expects interleaved BGRA on the Mac.
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: queue)
        return true
    }

    private func observeCaptureErrors() {
        let observedID = captureID
        let notifications = [AVCaptureSession.runtimeErrorNotification, AVCaptureSession.wasInterruptedNotification]
        captureObservations = notifications.map { name in
            NotificationCenter.default.addObserver(forName: name, object: session, queue: nil) { [weak self] _ in
                self?.queue.async { [weak self] in
                    guard let self, self.captureID == observedID, self.isProcessing else { return }
                    self.finish(.stopped(.unavailable))
                }
            }
        }
    }

    private func stopCapture() {
        captureID = nil
        callback = nil
        enrollment = nil
        comparison = nil
        lastAnalysisTime = nil
        track = TrackedSubject()
        reaction = ReactionGate()
        blinkCapture = BlinkProfileCapture()
        enrollmentBlink = nil
        mouthMotion = MouthMotionWindow()
        inspection = false
        checkingBackground = false
        continuingPreview = false
        cameraInput.reset()
        pipeline.reset()
        // Cache a model load failure for one stream only. A fresh scan
        // can recover from a transient resource failure without a restart.
        modelFailed = false
        received = 0
        dropped = 0
        lastMeshFailure = nil
        captureObservations.forEach(NotificationCenter.default.removeObserver)
        captureObservations.removeAll()
        if session.isRunning { session.stopRunning() }
        if let input {
            session.beginConfiguration()
            output.setSampleBufferDelegate(nil, queue: nil)
            session.removeOutput(output)
            session.removeInput(input)
            session.commitConfiguration()
            self.input = nil
        }
    }

    private func finish(_ update: Update, newReference: FaceLabReference<Sample>? = nil) {
        let completedID = captureID
        let completion = callback
        // Capture teardown is queued after the current sample buffer callback returns.
        callback = nil
        enrollment = nil
        comparison = nil
        checkingBackground = false
        queue.async { [self] in
            guard let completedID, captureID == completedID, isCurrent(completedID) else { return }
            if var newReference {
                newReference.poses?.finish()
                guard let poses = newReference.poses, poses.hasRequiredViews else {
                    stopCapture()
                    completion?(.stopped(.insufficientSamples))
                    return
                }
                newReference.eyelids = enrollmentBlink
                reference = newReference
                if let archived = Self.archive(newReference) { completion?(.reference(archived)) }
                var map = poses.frontal.map()
                map.referenceViews = poses.count
                map.hasUpperNod = poses.hasUpperNod
                map.hasBlinkProfile = newReference.eyelids != nil
                completion?(.template(map))
            }
            stopCapture()
            completion?(update)
        }
    }

    private func reportProgress(_ issue: Issue? = nil) {
        if let enrollment {
            callback?(.enrollmentProgress(enrollment.progress, quality: enrollment.reference?.quality, issue: issue))
        } else if let comparison {
            callback?(.comparisonProgress(fraction: comparison.progress, issue: issue))
        }
    }

    private var isProcessing: Bool { checkingBackground || enrollment != nil || comparison != nil }

    func captureOutput(
        _ output: AVCaptureOutput, didDrop sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection
    ) {
        if isProcessing { dropped += 1 }
    }

    func captureOutput(
        _ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection
    ) {
        guard isProcessing, let captureID, isCurrent(captureID),
              let pixels = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        received += 1
        let time = CMSampleBufferGetPresentationTimeStamp(sampleBuffer).seconds
        guard time.isFinite else { return }
        if let previous = lastAnalysisTime, time < previous + reaction.analysisInterval {
            guard !inspection, reaction.permitsMeasurement,
                  comparison?.crossesSampleDeadline(at: time, after: previous) == true else { return }
        }
        lastAnalysisTime = time
        autoreleasepool {
            let began = ProcessInfo.processInfo.systemUptime
            do {
                let visible = try cameraInput.prepare(pixels)
                if checkingBackground { try inspectBackground(visible, began: began) }
                else { analyze(visible, at: time, began: began) }
            } catch {
                // Never fall back to the full camera frame on a crop failure.
                finish(.stopped(.imageAnalysisFailed))
            }
        }
    }

    private func meshEstimator() throws -> MeshEstimator {
        if model == nil && !modelFailed {
            do {
                model = try MeshEstimator(url: Bundle.main.url(forResource: "face_landmarker", withExtension: "task"))
            } catch { modelFailed = true }
        }
        guard let model else { throw MeshFailure.model }
        return model
    }

    private func inspectBackground(_ pixels: CVPixelBuffer, began: Double) throws {
        let vision = try ScanPipeline.faces(in: pixels)
        let boxes = try meshEstimator().boxes(in: pixels)
        guard let captureID, isCurrent(captureID) else { return }
        guard let frame = CircularCameraInput.preview(of: pixels) else { throw MeshFailure.invalid }
        var preview = ScanPreview(frame: frame, mesh: nil, issue: nil, displayOnly: true, reaction: .waiting(.initial))
        preview.detections = BackgroundDetections(visionBoxes: vision.map(\.boundingBox), meshBoxes: boxes)
        callback?(.frame(FrameMeasurement(receivedAt: began,
            processingMS: (ProcessInfo.processInfo.systemUptime - began) * 1000, decision: .preview), preview))
    }

    private func resolveSubject(_ pixels: CVPixelBuffer, at time: Double) -> SubjectFrame {
        do {
            guard let (faces, detections) = try pipeline.detect(
                in: pixels, tracking: track.hasAnchor, mesh: { try meshEstimator().detections(in: pixels) }
            ) else { return SubjectFrame(issue: .noFace) }
            let allowHold = enrollment != nil && reaction.permitsMeasurement
            let evidence: VisionAnchor?
            if allowHold, track.hasAnchor, faces.count == 1, let face = faces.first,
               SubjectFrame.needsVisionAnchor(detections.landmarks) {
                evidence = VisionAnchor.measure(face, in: pixels)
            } else { evidence = nil }
            return SubjectFrame.resolve(vision: faces, detections: detections, at: time, track: &track,
                                        allowHold: allowHold, evidence: evidence)
        } catch ScanPipeline.Failure.vision {
            return SubjectFrame(issue: .imageAnalysisFailed, rejection: .analysis)
        } catch {
            return SubjectFrame(issue: .imageAnalysisFailed, failure: error as? MeshFailure ?? .inference,
                                rejection: .analysis)
        }
    }

    private func analyze(_ pixels: CVPixelBuffer, at time: Double, began: Double) {
        let observation = resolveSubject(pixels, at: time)
        var issue = observation.issue
        let shape = observation.shape
        let expression = observation.expression
        let meshIssue = observation.failure
        let conflict = observation.conflict
        if let meshIssue { lastMeshFailure = meshIssue }
        let angles: FaceLabAngles?
        if let yaw = observation.face?.yaw?.doubleValue, let pitch = observation.face?.pitch?.doubleValue {
            angles = FaceLabAngles(yaw: yaw, pitch: pitch)
        } else {
            angles = nil
        }
        var matchedGeometry: FaceGeometry?
        if issue == nil {
            if let angles {
                if !angles.isUsable { issue = .turnLess }
                else if !reaction.permitsMeasurement || enrollment?.progress.isCentered == false {
                    if abs(angles.yaw - (reference?.angles.yaw ?? 0)) > 0.42 { issue = .faceForward }
                }
            } else { issue = .angleUnavailable }
        }

        var sample: Sample?
        var quality: Float?
        var attention: AttentionSignal?
        let candidate = angles.flatMap {
            enrollment?.candidate(yaw: $0.yaw, pitch: $0.pitch, at: time, orientation: shape?.orientation)
        }
        let motionOnly = candidate?.motionOnly == true
        var upperOnly = false
        var upperMap: MeshMap?
        var activity: FaceActivity?
        if reaction.permitsMeasurement, issue == nil, let angles, let shape, let expression {
            if comparison != nil, let reference {
                if inspection {
                    upperMap = reference.poses?.upperNodMap(for: shape, at: angles)
                }
                if upperMap == nil {
                    matchedGeometry = reference.poses?.template(at: angles, orientation: shape.orientation)
                }
                if !angles.isNeutral(relativeTo: reference.angles) || matchedGeometry == nil { issue = .faceForward }
            }
            let baseline = enrollment?.reference?.angles ?? reference?.angles
            let pose = enrollment?.reference?.poses?.nod(at: angles, orientation: shape.orientation)
            let movement = mouthMotion.activity(shape: shape, expression: expression,
                                                yaw: angles.yaw - (baseline?.yaw ?? 0),
                                                reference: matchedGeometry, pose: pose, at: time)
            activity = movement
            if let sector = candidate?.sector,
               enrollment?.reference?.poses?.supports(angles, orientation: shape.orientation, direction: sector) == false {
                issue = .adjustSide
            } else if let candidate {
                let down = candidate.sector == .down
                let supported = down && enrollment?.reference?.poses?.supportsUpperNod(angles, orientation: shape.orientation) == true
                switch movement.capturePlan(motionOnly: motionOnly, down: down, supportsUpperNod: supported) {
                case .full: break
                case .upperOnly: upperOnly = true
                case .skip(let reason): issue = reason
                }
            }
        } else {
            mouthMotion = MouthMotionWindow()
        }
        let mode: Mode = enrollment != nil ? .enrollment : (inspection ? .inspection : .comparison)
        let tracked = observation.matched
        let previouslyPassed = reaction.permitsMeasurement
        let measureComparison = mode == .comparison && !continuingPreview
        let wasWaitingForFace = measureComparison && !reaction.hasStartedChallenge
        var timingEvent: ComparisonTimingEvent?
        let admission: ReactionGate.FrameAdmission
        if observation.held {
            reaction.withholdFrame()
            admission = .init(status: .passed, justPassed: false, canShowDistances: false, canCollectSample: false)
        } else {
            admission = reaction.assess(tracked ? expression : nil, at: time, mode: mode, issue: issue)
            if admission.justPassed { track.confirmReaction() }
            if measureComparison {
                let milestone: ComparisonTimingMilestone? = admission.justPassed ? .reactionConfirmed :
                    (wasWaitingForFace && reaction.hasStartedChallenge ? .faceReady : nil)
                if let milestone {
                    timingEvent = ComparisonTimingEvent(milestone: milestone, at: ProcessInfo.processInfo.systemUptime)
                }
            }
            if !tracked || (previouslyPassed && !reaction.permitsMeasurement) {
                // A different track always requires its own fresh reaction.
                track = TrackedSubject()
                blinkCapture = BlinkProfileCapture()
                enrollmentBlink = nil
            }
        }
        if mode == .enrollment && !previouslyPassed {
            // Only a verified enrollment blink may calibrate the display.
            // Never learn from comparisons, subsequent blinks, or a broken track.
            blinkCapture.observe(tracked && issue == nil ? shape : nil, expression: expression, at: time)
            if admission.justPassed {
                enrollmentBlink = blinkCapture.finish(verified: reaction.verifiedClosure)
            }
        }
        // Keep passing frames to the reaction gate (including renewals).
        // A moving face can be inspected, but the result uses quiet frames only.
        if mode != .enrollment, admission.canShowDistances, issue == nil, activity?.quiet != true {
            issue = activity?.movingMouth == true ? .relaxMouth : .openEyes
        }
        let needsSample = admission.canCollectSample && issue == nil &&
            (candidate != nil || comparison?.needsSample(at: time) == true)
        var embeddingUnavailable = false
        if issue == nil, needsSample, let face = observation.face {
            do {
                let measured = try Self.captureQuality(face, in: pixels)
                guard let captureID, isCurrent(captureID) else { return }
                if !FaceLabCaptureQuality.accepts(measured, motionOnly: motionOnly) {
                    issue = .lowCaptureQuality(measured)
                } else {
                    if !motionOnly {
                        guard let shape, let engine = embeddingModel else { throw ScanPipeline.Failure.embedding }
                        let (feature, vector, signal) = try pipeline.features(in: pixels, face: face, shape: shape,
                                                                              engine: engine)
                        attention = signal
                        sample = Sample(print: feature, geometry: shape, matchedGeometry: matchedGeometry, embedding: vector)
                    }
                    quality = measured
                }
            } catch ScanPipeline.Failure.embedding {
                embeddingUnavailable = true
                issue = .embeddingFailed
            } catch { issue = .imageAnalysisFailed }
        }
        guard let currentID = captureID, isCurrent(currentID) else { return }

        func reportFrame(_ decision: FrameDecision) {
            guard let captureID, isCurrent(captureID) else { return }
            let map: MeshMap?
            if inspection, admission.canShowDistances, let upperMap {
                map = upperMap
            } else if inspection, admission.canShowDistances, let matchedGeometry, let shape, let expression, let activity {
                map = shape.liveMap(comparedTo: matchedGeometry, expression: expression,
                                    activity: activity, blink: reference?.eyelids)
            } else {
                map = observation.guidance ?? shape?.map(comparedTo: admission.canShowDistances && issue == nil ? matchedGeometry : nil)
            }
            let missingPose = inspection && admission.canShowDistances && matchedGeometry == nil && upperMap == nil
            let frameDecision: FrameDecision
            if let rejection = observation.rejection { frameDecision = rejection }
            else if missingPose { frameDecision = .poseUnavailable }
            else if inspection && decision == .pose && map?.distances != nil { frameDecision = .angledPreview }
            else { frameDecision = decision }
            let preview = CircularCameraInput.preview(of: pixels).map {
                var view = ScanPreview(frame: $0, mesh: map, issue: meshIssue, displayOnly: !admission.canShowDistances,
                                       reaction: admission.status,
                                       liveWindowLeft: inspection ? reaction.liveSecondsLeft : nil, missingPose: missingPose)
                view.detections = observation.detections
                return view
            }
            let frame = FrameMeasurement(
                receivedAt: began, processingMS: (ProcessInfo.processInfo.systemUptime - began) * 1000,
                decision: frameDecision, inputFrames: received, droppedFrames: dropped,
                attention: attention, meshFailure: meshIssue, embeddingUnavailable: embeddingUnavailable, conflict: conflict,
                extraPosition: observation.detections?.position, comparisonTimingEvent: timingEvent
            )
            callback?(.frame(frame, preview))
        }

        // Before the first reaction there is no measurement to commit. Wait
        // for unambiguous input, with a cleared blink and the original timeout.
        let canReacquire = !previouslyPassed && !continuingPreview &&
            (issue == .moreThanOneFace || issue == .mismatch || issue == .trackingLost)
        if !inspection, let reason = issue, reason.abortsMeasurement && !canReacquire {
            reportFrame(reason.decision)
            finish(.stopped(reason))
            return
        }
        if admission.status == .expired {
            reportFrame(issue?.decision ?? .reaction)
            finish(.stopped(previouslyPassed ? .insufficientSamples : .reactionMissing))
            return
        }
        if admission.status != .passed || admission.justPassed {
            if admission.justPassed, let trace = reaction.completedTrace { callback?(.blinkTrace(trace)) }
            reportFrame(issue?.decision ?? admission.waitingDecision)
            reportProgress(issue)
            return
        }
        if var enrollment {
            let previousCount = enrollment.neutralFrameCount
            enrollment.record(sample, quality: quality, yaw: angles?.yaw, pitch: angles?.pitch, at: time,
                              visibleFace: tracked && issue != .recenter, multipleFaces: issue == .moreThanOneFace,
                              shape: shape, upperOnly: upperOnly)
            self.enrollment = enrollment
            let decision: FrameDecision
            if case .lowCaptureQuality = issue, candidate?.sector == .down {
                decision = .nodQuality
            } else if let issue {
                decision = issue.decision
            } else if !needsSample {
                decision = enrollment.reference == nil ? .spacing : .waitingForTurn
            } else if enrollment.reference == nil, previousCount > 0, enrollment.neutralFrameCount <= previousCount {
                decision = .holdStill
            } else if upperOnly {
                decision = .nodUpper
            } else {
                decision = candidate?.sector == .down ? .nodAccepted : .accepted
            }
            reportFrame(decision)
            if enrollment.readyToFinish, observation.canFinalizeEnrollment, admission.canCollectSample, issue == nil {
                finish(.enrolled(bestQuality: enrollment.reference?.quality), newReference: enrollment.reference)
            } else if candidate == .extraView, issue?.skipsOptionalView == true {
                // Do not ask for a pause when a supplementary view was skipped.
                reportProgress()
            } else {
                reportProgress(issue)
            }
            return
        }
        guard var comparison else { return }
        comparison.record(sample, at: time, multipleFaces: issue == .moreThanOneFace)
        self.comparison = comparison
        reportFrame(issue?.decision ?? (inspection ? .preview : (sample == nil ? .spacing : .accepted)))
        guard comparison.isComplete else { reportProgress(issue); return }
        guard let reference, var score = try? FaceLabScore.compare(comparison.samples, to: reference.value,
            distance: { try Self.distance($0.print, $1.print) }) else {
            finish(.stopped(.imageAnalysisFailed))
            return
        }
        score.shape = ShapeComparison.compare(reference: comparison.samples.compactMap(\.matchedGeometry),
                                              samples: comparison.samples.map(\.geometry), failure: lastMeshFailure,
                                              enrolledViews: reference.poses?.count ?? 0)
        score.shape?.map?.excludeIrises()
        let similarities = comparison.samples.compactMap {
            FaceEmbedding.cosine(reference.value.embedding, $0.embedding)
        }.sorted()
        if similarities.count == 3 { score.faceCosine = similarities[1] }
        guard score.shape?.map != nil, score.faceCosine != nil else {
            finish(.stopped(.embeddingFailed))
            return
        }
        finish(.measured(score))
    }

    static func framingIssue(_ box: CGRect, imageSize: CGSize) -> Issue? {
        let side = min(imageSize.width, imageSize.height)
        guard side.isFinite, side > 0 else { return .centerFace }
        // Production input is square. Keep aspect-fill geometry for other test formats.
        let xScale = imageSize.width / side
        let yScale = imageSize.height / side
        let halfWidth = box.width * xScale / 2
        let halfHeight = box.height * yScale / 2
        let centerX = (box.midX - 0.5) * xScale
        let centerY = (box.midY - 0.5) * yScale
        guard [halfWidth, halfHeight, centerX, centerY].allSatisfy(\.isFinite),
              halfWidth > 0, halfHeight > 0 else { return .centerFace }
        if halfWidth < 0.08 || halfHeight < 0.13 { return .moveCloser }
        let radius = 0.495
        if max(halfWidth, halfHeight) > radius { return .moveBack }
        // Vision gives a rectangle around the face, but its corners are empty.
        // Match the oval of the face against the circular preview in pixel space.
        let fits = (0..<24).allSatisfy { index in
            let angle = Double(index) * .pi / 12
            return hypot(centerX + cos(angle) * halfWidth, centerY + sin(angle) * halfHeight) <= radius
        }
        guard fits else { return .centerFace }
        return nil
    }

    static func captureQuality(_ face: VNFaceObservation?, in pixels: CVPixelBuffer) throws -> Float {
        guard let face else { throw MissingFeaturePrint() }
        let request = ScanPipeline.qualityRequest(for: face)
        try VNImageRequestHandler(cvPixelBuffer: pixels, orientation: .up).perform([request])
        guard let value = request.results?.first?.faceCaptureQuality,
              value.isFinite, (0...1).contains(value) else { throw MissingFeaturePrint() }
        return value
    }

    static func describeFace(_ box: CGRect, in pixels: CVPixelBuffer) throws -> VNFeaturePrintObservation {
        let image = CIImage(cvPixelBuffer: pixels)
        let crop = VNImageRectForNormalizedRect(box, Int(image.extent.width), Int(image.extent.height)).integral
        let face = image.cropped(to: crop).transformed(by: .init(translationX: -crop.minX, y: -crop.minY))
        let request = VNGenerateImageFeaturePrintRequest()
        request.revision = VNGenerateImageFeaturePrintRequestRevision2
        request.imageCropAndScaleOption = .scaleFill
        try VNImageRequestHandler(ciImage: face, orientation: .up).perform([request])
        guard let result = request.results?.first else { throw MissingFeaturePrint() }
        return result
    }

    private struct MissingFeaturePrint: Error {}

    static func distance(_ a: VNFeaturePrintObservation, _ b: VNFeaturePrintObservation) throws -> Float {
        var distance: Float = 0
        try a.computeDistance(&distance, to: b)
        return distance
    }

    // MARK: - Persisting the reference (sealed by FaceSampleStore)

    static func templateMap(for reference: FaceLabReference<Sample>) -> MeshMap {
        var map = reference.poses?.frontal.map() ?? reference.value.geometry.map()
        map.referenceViews = reference.poses?.count
        map.hasUpperNod = reference.poses?.hasUpperNod ?? false
        map.hasBlinkProfile = reference.eyelids != nil
        return map
    }

    /// Encodes everything a later comparison needs: the Vision feature print,
    /// the SFace embedding, the frontal geometry, the pose library, the blink
    /// profile and the display template.
    static func archive(_ reference: FaceLabReference<Sample>) -> Data? {
        guard let poses = reference.poses,
              reference.value.embedding.count == 128,
              reference.value.geometry.alignedPoints.count == 478,
              reference.angles.isUsable, reference.quality.isFinite,
              let printData = try? NSKeyedArchiver.archivedData(
                  withRootObject: reference.value.print, requiringSecureCoding: true)
        else { return nil }
        let map = templateMap(for: reference)
        let archive = FaceReferenceArchive(
            version: FaceReferenceArchive.currentVersion,
            angles: reference.angles, quality: reference.quality,
            embedding: reference.value.embedding, featurePrint: printData,
            geometry: reference.value.geometry, poses: poses.archive(),
            eyelids: reference.eyelids, templatePoints: map.points,
            referenceViews: map.referenceViews, hasUpperNod: map.hasUpperNod,
            hasBlinkProfile: map.hasBlinkProfile
        )
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return try? encoder.encode(archive)
    }

    static func restore(_ data: Data) -> (reference: FaceLabReference<Sample>, template: MeshMap)? {
        guard let archive = try? PropertyListDecoder().decode(FaceReferenceArchive.self, from: data) else {
            Self.archiveLog.error("Face sample archive could not be decoded")
            return nil
        }
        guard archive.version == FaceReferenceArchive.currentVersion else {
            Self.archiveLog.error("Face sample archive has an unsupported version \(archive.version)")
            return nil
        }
        guard archive.angles.isUsable, archive.quality.isFinite else {
            Self.archiveLog.error("Face sample archive has unusable angles or quality")
            return nil
        }
        guard archive.embedding.count == 128, archive.embedding.allSatisfy(\.isFinite) else {
            Self.archiveLog.error("Face sample archive has an invalid embedding")
            return nil
        }
        guard archive.geometry.alignedPoints.count == 478, archive.templatePoints.count == 478 else {
            Self.archiveLog.error("Face sample archive has an invalid geometry")
            return nil
        }
        guard let print = try? NSKeyedUnarchiver.unarchivedObject(
            ofClass: VNFeaturePrintObservation.self, from: archive.featurePrint) else {
            Self.archiveLog.error("Face sample archive has no restorable Vision feature print")
            return nil
        }
        var poses: FacePoseLibrary?
        if let archivedPoses = archive.poses {
            guard let decoded = FacePoseLibrary(archive: archivedPoses) else {
                Self.archiveLog.error("Face sample archive has an invalid pose library")
                return nil
            }
            poses = decoded
        }
        let sample = Sample(print: print, geometry: archive.geometry, matchedGeometry: nil,
                            embedding: archive.embedding)
        let reference = FaceLabReference(value: sample, angles: archive.angles, quality: archive.quality,
                                         poses: poses, eyelids: archive.eyelids)
        var template = MeshMap(points: archive.templatePoints, distances: nil)
        template.referenceViews = archive.referenceViews
        template.hasUpperNod = archive.hasUpperNod
        template.hasBlinkProfile = archive.hasBlinkProfile
        return (reference, template)
    }

    /// Puts a saved reference back on the capture queue so later comparisons
    /// run against it exactly like one recorded in this session.
    func restoreReference(from data: Data, completion: @escaping @Sendable (MeshMap?) -> Void) {
        queue.async { [self] in
            guard let restored = Self.restore(data) else { completion(nil); return }
            reference = restored.reference
            completion(restored.template)
        }
    }
}


extension FaceLabCapture.Issue {
    var isExpressionHint: Bool {
        switch self {
        case .openEyes, .relaxMouth, .nodEyes, .nodMouth: true
        default: false
        }
    }

    var skipsOptionalView: Bool {
        switch self {
        case .lowCaptureQuality, .openEyes, .relaxMouth: true
        default: false
        }
    }

    var abortsMeasurement: Bool {
        switch self {
        case .moreThanOneFace, .trackingLost, .mismatch, .embeddingFailed, .expressionUnavailable, .reactionMissing, .insufficientSamples, .imageAnalysisFailed: true
        default: false
        }
    }

    var decision: FrameDecision {
        switch self {
        case .mismatch: .inconsistent
        case .trackingLost: .lost
        case .holdSteady: .holdStill
        case .openEyes: .eyesUnclear
        case .relaxMouth: .mouthMotion
        case .nodEyes: .nodEyes
        case .nodMouth: .nodMouth
        case .recenter: .positionRecovery
        case .meshUnavailable: .noGeometry
        case .embeddingFailed, .expressionUnavailable, .insufficientSamples: .analysis
        case .reactionMissing: .reaction
        case .noFace: .empty
        case .moreThanOneFace: .multiple
        case .moveCloser: .tooFar
        case .moveBack: .tooNear
        case .centerFace: .outside
        case .angleUnavailable: .angleMissing
        case .turnLess, .faceForward, .adjustSide: .pose
        case .lowCaptureQuality: .quality
        case .imageAnalysisFailed, .noCamera, .noReference, .unavailable: .analysis
        }
    }
}
