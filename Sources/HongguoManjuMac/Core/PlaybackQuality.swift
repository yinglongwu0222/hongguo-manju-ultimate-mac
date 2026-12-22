import Foundation
import Vision

/// Inspect only the visible quality labels when the user requests 1080P.
/// No desktop capture, persistent frames, coordinate-only taps or background polling.
enum PlaybackQuality {
    struct Label {
        let text: String
        let center: CGPoint  // Normalized, top left of the upright player is (0, 0).
    }
    enum Action: Equatable {
        case open(CGPoint)
        case select(CGPoint)
        case alreadySelected
        case unavailable
        case unknown
    }

    static func decide(_ labels: [Label]) -> Action {
        let choices = labels.filter { ["360P", "480P", "540P", "720P", "1080P"].contains($0.text) }
        let menu = choices.filter { (0.81...0.91).contains($0.center.x) && (0.12...0.85).contains($0.center.y) }
        if menu.count >= 3, Set(menu.map(\.text)).count == menu.count {
            let sorted = menu.sorted { $0.center.y < $1.center.y }
            guard zip(sorted, sorted.dropFirst()).allSatisfy({ a, b in
                abs(a.center.x - b.center.x) < 0.025 && (0.06...0.22).contains(b.center.y - a.center.y)
            }) else { return .unknown }
            if let hd = sorted.last, hd.text == "1080P" { return .select(hd.center) }
            return .unavailable
        }
        // The quality badge is below the playback time. Require both controls
        // so an episode's subtitles alone can't be mistaken for a button.
        guard choices.count == 1, let badge = choices.first,
              (0.75...0.84).contains(badge.center.x), (0.86...0.95).contains(badge.center.y),
              labels.contains(where: {
                  (0.79...0.89).contains($0.center.x) && (0.75...0.84).contains($0.center.y) &&
                  $0.text.range(of: #"^\d{1,2}:\d{2}(:\d{2})?$"#, options: .regularExpression) != nil
              }) else { return .unknown }
        return badge.text == "1080P" ? .alreadySelected : .open(badge.center)
    }

    static func inspect(_ image: CGImage, orientation: CGImagePropertyOrientation, accurate: Bool = false) -> Action {
        let request = VNRecognizeTextRequest()
        // Only pay for the slower recognizer if the fast pass missed the controls.
        request.recognitionLevel = accurate ? .accurate : .fast
        request.usesLanguageCorrection = false
        let roi = CGRect(x: 0.735, y: 0.03, width: 0.22, height: 0.85)
        request.regionOfInterest = roi
        do {
            try VNImageRequestHandler(cgImage: image, orientation: orientation).perform([request])
        } catch { return .unknown }
        let labels = (request.results ?? []).compactMap { observation -> Label? in
            guard let match = observation.topCandidates(1).first else { return nil }
            let box = observation.boundingBox
            return Label(text: match.string.uppercased(), center: CGPoint(
                x: roi.minX + box.midX * roi.width,
                y: 1 - roi.minY - box.midY * roi.height
            ))
        }
        return decide(labels)
    }
}
