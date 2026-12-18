import Foundation
import CoreGraphics
import CoreVideo
import ImageIO
import AVFoundation
import UniformTypeIdentifiers

/// Synthetic media for #1031 / #1032. Every byte is generated here at test time; nothing is
/// downloaded, committed or copied from a user. UIKit-free so the same file also builds as a
/// macOS control (R0) outside the app.
nonisolated enum CompanionMediaSyntheticFixtures {
    // MARK: Animated GIF

    /// Saturated, well-separated colors that survive GIF palette quantization exactly.
    static let gifColors: [(r: UInt8, g: UInt8, b: UInt8)] = [
        (255, 0, 0), (0, 255, 0), (0, 0, 255), (255, 255, 0),
        (255, 0, 255), (0, 255, 255), (255, 128, 0), (128, 0, 255)
    ]
    static let gifFrameDelay = 0.1

    /// An endlessly looping GIF: one solid color per frame, `gifFrameDelay` seconds each.
    static func animatedGIF(side: Int = 64, frames: Int = 8, delay: Double = gifFrameDelay) -> Data {
        let data = NSMutableData()
        let destination = CGImageDestinationCreateWithData(data, UTType.gif.identifier as CFString, frames, nil)!
        CGImageDestinationSetProperties(destination, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
        for index in 0..<frames {
            let color = gifColors[index % gifColors.count]
            let image = solid(side: side, r: color.r, g: color.g, b: color.b)
            CGImageDestinationAddImage(destination, image, [kCGImagePropertyGIFDictionary: [
                kCGImagePropertyGIFDelayTime: delay, kCGImagePropertyGIFUnclampedDelayTime: delay
            ]] as CFDictionary)
        }
        precondition(CGImageDestinationFinalize(destination), "Synthetic GIF could not be encoded")
        return data as Data
    }

    /// The fixture color index nearest to a sampled pixel, or nil when nothing is close (chrome, background).
    static func gifColorIndex(r: UInt8, g: UInt8, b: UInt8, tolerance: Int = 40) -> Int? {
        gifColors.firstIndex { abs(Int($0.r) - Int(r)) <= tolerance && abs(Int($0.g) - Int(g)) <= tolerance && abs(Int($0.b) - Int(b)) <= tolerance }
    }

    /// Frame count and the decoded color of every frame, as ImageIO sees the bytes.
    static func decodedGIFFrames(_ data: Data) -> [Int?] {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return [] }
        return (0..<CGImageSourceGetCount(source)).map { index in
            guard let image = CGImageSourceCreateImageAtIndex(source, index, nil) else { return nil }
            return centerColorIndex(image)
        }
    }

    static func centerColorIndex(_ image: CGImage) -> Int? {
        guard let pixel = rgba(of: image, x: image.width / 2, y: image.height / 2) else { return nil }
        return gifColorIndex(r: pixel.0, g: pixel.1, b: pixel.2)
    }

    static func rgba(of image: CGImage, x: Int, y: Int) -> (UInt8, UInt8, UInt8, UInt8)? {
        var pixel = [UInt8](repeating: 0, count: 4)
        let drawn = pixel.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(image, in: CGRect(x: -x, y: -(image.height - 1 - y), width: image.width, height: image.height))
            return true
        }
        guard drawn else { return nil }
        return (pixel[0], pixel[1], pixel[2], pixel[3])
    }

    private static func solid(side: Int, r: UInt8, g: UInt8, b: UInt8) -> CGImage {
        let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.setFillColor(red: CGFloat(r) / 255, green: CGFloat(g) / 255, blue: CGFloat(b) / 255, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: side, height: side))
        return context.makeImage()!
    }

    // MARK: Hand-written GIF89a (partial frames, disposal, loop extension, logical canvas)

    struct RawGIFFrame {
        var x = 0, y = 0, width: Int, height: Int
        /// Indexes into the 4-color palette, row-major, `width * height` long.
        var pixels: [UInt8]
        var delayCentiseconds = 10
        /// 1 = leave in place, 2 = restore to background.
        var disposal = 1
    }

    /// A GIF written byte by byte, so partial frames, disposal methods, an absent loop extension and
    /// a large logical canvas can be expressed exactly. Palette: red, blue, green, black.
    static func rawGIF(width: Int, height: Int, loop: Int?, frames: [RawGIFFrame]) -> Data {
        var out = Data("GIF89a".utf8)
        func u16(_ value: Int) { out.append(UInt8(value & 0xFF)); out.append(UInt8((value >> 8) & 0xFF)) }
        u16(width); u16(height)
        out.append(contentsOf: [0x91, 0x00, 0x00])
        out.append(contentsOf: [255, 0, 0, 0, 0, 255, 0, 255, 0, 0, 0, 0])
        if let loop {
            out.append(contentsOf: [0x21, 0xFF, 0x0B]); out.append(contentsOf: Array("NETSCAPE2.0".utf8))
            out.append(contentsOf: [0x03, 0x01]); u16(loop); out.append(0x00)
        }
        for frame in frames {
            out.append(contentsOf: [0x21, 0xF9, 0x04, UInt8((frame.disposal & 0x7) << 2)]); u16(frame.delayCentiseconds); out.append(contentsOf: [0x00, 0x00])
            out.append(0x2C); u16(frame.x); u16(frame.y); u16(frame.width); u16(frame.height); out.append(0x00)
            out.append(0x02) // LZW minimum code size: 4 colors.
            // Uncompressed LZW: a clear code before every pixel pair keeps all codes at 3 bits.
            var codes: [Int] = []
            var index = 0
            while index < frame.pixels.count {
                codes.append(4)
                codes.append(Int(frame.pixels[index])); index += 1
                if index < frame.pixels.count { codes.append(Int(frame.pixels[index])); index += 1 }
            }
            codes.append(5)
            var bytes: [UInt8] = [], accumulator = 0, bits = 0
            for code in codes {
                accumulator |= code << bits; bits += 3
                while bits >= 8 { bytes.append(UInt8(accumulator & 0xFF)); accumulator >>= 8; bits -= 8 }
            }
            if bits > 0 { bytes.append(UInt8(accumulator & 0xFF)) }
            var offset = 0
            while offset < bytes.count {
                let chunk = bytes[offset..<min(offset + 255, bytes.count)]
                out.append(UInt8(chunk.count)); out.append(contentsOf: chunk); offset += chunk.count
            }
            out.append(0x00)
        }
        out.append(0x3B)
        return out
    }

    static func solidFrame(width: Int, height: Int, x: Int = 0, y: Int = 0, color: UInt8, delayCentiseconds: Int = 10, disposal: Int = 1) -> RawGIFFrame {
        RawGIFFrame(x: x, y: y, width: width, height: height, pixels: Array(repeating: color, count: width * height),
                    delayCentiseconds: delayCentiseconds, disposal: disposal)
    }

    /// A one-frame PNG of a fixture color, for a still image that render probes can recognize.
    static func solidPNG(colorIndex: Int, side: Int = 64) -> Data {
        let color = gifColors[colorIndex]
        let data = NSMutableData()
        let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, solid(side: side, r: color.r, g: color.g, b: color.b), nil)
        precondition(CGImageDestinationFinalize(destination))
        return data as Data
    }

    // MARK: Steady H.264

    static let videoWidth = 160, videoHeight = 96, videoBits = 8
    static let videoFPS: Int32 = 30
    /// The control's sinusoid advances this many degrees per frame: a steady source, the opposite of
    /// a phase-jumping artifact.
    static let videoPhaseStepDegrees = 6.0

    /// A steady H.264 MP4. The top half carries the frame index as `videoBits` black/white blocks;
    /// the bottom half is a horizontal luminance sinusoid whose phase advances `videoPhaseStepDegrees` per frame.
    static func steadyH264(frames: Int = 120, bitRate: Int = 2_000_000, fps: Int32 = videoFPS, to file: URL) async throws {
        try? FileManager.default.removeItem(at: file)
        let writer = try AVAssetWriter(outputURL: file, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: videoWidth, AVVideoHeightKey: videoHeight,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: bitRate, AVVideoMaxKeyFrameIntervalKey: Int(fps)]
        ])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: videoWidth, kCVPixelBufferHeightKey as String: videoHeight
        ])
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        writer.startSession(atSourceTime: .zero)
        for frame in 0..<frames {
            var waits = 0
            while !input.isReadyForMoreMediaData {
                waits += 1
                guard waits < 1000, writer.status == .writing else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
                try await Task.sleep(for: .milliseconds(5))
            }
            guard let pool = adaptor.pixelBufferPool else { throw CocoaError(.fileWriteUnknown) }
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
            guard let buffer else { throw CocoaError(.fileWriteUnknown) }
            draw(frame: frame, into: buffer)
            guard adaptor.append(buffer, withPresentationTime: CMTime(value: Int64(frame), timescale: fps)) else {
                throw writer.error ?? CocoaError(.fileWriteUnknown)
            }
        }
        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
    }

    private static func draw(frame: Int, into buffer: CVPixelBuffer) {
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let base = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        let blockWidth = videoWidth / videoBits
        let phase = Double(frame) * videoPhaseStepDegrees * .pi / 180
        for y in 0..<videoHeight {
            for x in 0..<videoWidth {
                let value: UInt8
                if y < videoHeight / 2 {
                    let bit = x / blockWidth
                    value = bit < videoBits && (frame >> (videoBits - 1 - bit)) & 1 == 1 ? 235 : 16
                } else {
                    value = UInt8(126 + 100 * sin(Double(x) / Double(videoWidth) * 2 * .pi + phase))
                }
                let pixel = base + y * stride + x * 4
                pixel[0] = value; pixel[1] = value; pixel[2] = value; pixel[3] = 255
            }
        }
    }

    /// Reads one decoded BGRA frame: the encoded index, and the sinusoid phase in degrees.
    static func measure(_ buffer: CVPixelBuffer) -> (index: Int, phaseDegrees: Double) {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        let base = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        func luma(_ x: Int, _ y: Int) -> Double {
            let pixel = base + (y * height / videoHeight) * stride + (x * width / videoWidth) * 4
            return (Double(pixel[0]) + Double(pixel[1]) + Double(pixel[2])) / 3
        }
        let blockWidth = videoWidth / videoBits
        var index = 0
        for bit in 0..<videoBits { index = index << 1 | (luma(bit * blockWidth + blockWidth / 2, videoHeight / 4) > 126 ? 1 : 0) }
        // Project the bottom-half row onto sin/cos to recover the phase.
        var s = 0.0, c = 0.0
        let row = videoHeight * 3 / 4
        for x in 0..<videoWidth {
            let angle = Double(x) / Double(videoWidth) * 2 * .pi
            let v = luma(x, row) - 126
            s += v * cos(angle); c += v * sin(angle)
        }
        var phase = atan2(s, c) * 180 / .pi
        if phase < 0 { phase += 360 }
        return (index, phase)
    }

    /// Every decoded frame of a file, in presentation order, via AVAssetReader.
    static func decodedVideoFrames(_ file: URL) async throws -> [(index: Int, phaseDegrees: Double)] {
        let asset = AVURLAsset(url: file)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { return [] }
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        reader.add(output)
        reader.startReading()
        var frames: [(index: Int, phaseDegrees: Double)] = []
        while let sample = output.copyNextSampleBuffer() {
            if let buffer = CMSampleBufferGetImageBuffer(sample) { frames.append(measure(buffer)) }
        }
        return frames
    }

    /// Largest absolute frame-to-frame phase step, wrapped into [0, 180].
    static func maximumPhaseStep(_ phases: [Double]) -> Double {
        zip(phases, phases.dropFirst()).map { previous, next in
            let step = abs(next - previous).truncatingRemainder(dividingBy: 360)
            return min(step, 360 - step)
        }.max() ?? 0
    }
}
