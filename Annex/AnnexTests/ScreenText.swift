import UIKit
import Vision
import XCTest

/// Reads the text painted in a render, as evidence of what a person would see.
/// A pass over a whole window takes 2 seconds or more on a hosted runner, so read each image once and keep the answer.
enum ScreenText {
    struct Line {
        let text: String
        /// Where it is painted, as fractions of the image with the origin at the bottom left.
        let box: CGRect
    }

    static func read(_ image: CGImage) throws -> [Line] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        // Interface labels are checked letter for letter, so nothing may be "corrected" into a dictionary word.
        request.usesLanguageCorrection = false
        try VNImageRequestHandler(cgImage: image).perform([request])
        return (request.results ?? []).compactMap { line in line.topCandidates(1).first.map { Line(text: $0.string, box: line.boundingBox) } }
    }

    static func lines(in image: UIImage) throws -> [String] {
        try read(XCTUnwrap(image.cgImage)).map(\.text)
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
