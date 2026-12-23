import UIKit
import Vision
import XCTest

/// Reads the text painted in a render, as evidence of what a person would see.
/// A pass over a whole window takes 2 seconds or more on a hosted runner, so read each image once and keep the answer.
enum ScreenText {
    static func observations(in image: CGImage) throws -> [VNRecognizedTextObservation] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        // Interface labels are checked letter for letter, so nothing may be "corrected" into a dictionary word.
        request.usesLanguageCorrection = false
        try VNImageRequestHandler(cgImage: image).perform([request])
        return request.results ?? []
    }

    static func lines(in image: UIImage) throws -> [String] {
        try observations(in: XCTUnwrap(image.cgImage)).compactMap { $0.topCandidates(1).first?.string }
    }

    static func joined(in image: UIImage) throws -> String {
        try lines(in: image).joined(separator: " ")
    }
}

extension UIWindow {
    /// What the window shows now, including its latest changes.
    func render() -> UIImage {
        UIGraphicsImageRenderer(bounds: bounds).image { _ in drawHierarchy(in: bounds, afterScreenUpdates: true) }
    }
}
