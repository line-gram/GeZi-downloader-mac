import CoreImage
import Foundation
import Vision

public enum QrCodecError: Error, LocalizedError {
    case generationFailed
    case noQrCodeFound

    public var errorDescription: String? {
        switch self {
        case .generationFailed: return "生成二维码图像失败"
        case .noQrCodeFound: return "图片中未识别到二维码"
        }
    }
}

public enum QrCodec {
    private static let ciContext = CIContext(options: nil)

    public static func generateQRImage(from content: String, scale: CGFloat = 8.0) -> CGImage? {
        guard let data = content.data(using: .utf8),
              let filter = CIFilter(name: "CIQRCodeGenerator") else {
            return nil
        }
        filter.setValue(data, forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage else { return nil }
        let transformed = output.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        return ciContext.createCGImage(transformed, from: transformed.extent)
    }

    public static func decodeQR(from image: CGImage) throws -> [String] {
        let request = VNDetectBarcodesRequest()
        request.symbologies = [.qr]
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        try handler.perform([request])
        let payloads = (request.results ?? []).compactMap { $0.payloadStringValue?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if payloads.isEmpty {
            throw QrCodecError.noQrCodeFound
        }
        return payloads
    }

    public static func decodeQR(fromImageURL url: URL) throws -> [String] {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw QrCodecError.noQrCodeFound
        }
        return try decodeQR(from: cgImage)
    }
}
