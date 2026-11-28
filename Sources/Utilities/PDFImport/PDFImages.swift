import Foundation
import CoreGraphics
import PDFKit
import ImageIO
import UniformTypeIdentifiers

/// An image drawn on a page: where it sits, and the bytes of the picture
/// itself.
///
/// Both come from the PDF rather than from a render of the page, so a photo
/// keeps its size and its full resolution no matter where it is used
/// afterwards (a table cell, a figure, a running header logo).
struct PDFImagePlacement: Sendable, Equatable {
    /// Where the image is drawn, in display space (points, origin bottom-left).
    var rect: CGRect
    /// Resource name it was drawn under (`Image32`), for tracing.
    var resourceName: String
    /// The picture as a file: JPEG passthrough, or PNG for everything else.
    var data: Data?
    var isJPEG: Bool
    /// Pixel dimensions from the image dictionary (0 when unknown).
    var pixelWidth: Int
    var pixelHeight: Int

    var fileExtension: String { isJPEG ? "jpg" : "png" }
}

/// Reads the images a page draws, with their placement rectangles.
///
/// A page draws a picture with the `Do` operator: the unit square is mapped
/// through the current CTM, so the corners of that transform are the picture's
/// rectangle. Resolving the name against the page's `/Resources /XObject`
/// gives the image itself — a `/DCTDecode` stream is passed through as JPEG,
/// any other encoding is decoded and re-encoded as PNG. Form XObjects are
/// followed, since producers often nest pictures inside one.
enum PDFImages {

    /// Every image the page draws, in drawing order.
    static func on(page: PDFPage) -> [PDFImagePlacement] {
        guard let pageRef = page.pageRef, let pageDictionary = pageRef.dictionary else { return [] }
        var resources: CGPDFDictionaryRef?
        guard CGPDFDictionaryGetDictionary(pageDictionary, "Resources", &resources), let resources else { return [] }
        let content = CGPDFContentStreamCreateWithPage(pageRef)
        defer { CGPDFContentStreamRelease(content) }

        let state = ImageScanState(display: page.transform(for: .cropBox), resources: resources,
                                   content: content)
        scan(content: content, state: state)
        return state.placements
    }

    // MARK: - Content stream walk

    private static func scan(content: CGPDFContentStreamRef, state: ImageScanState) {
        let table = CGPDFOperatorTableCreate()!
        defer { CGPDFOperatorTableRelease(table) }
        CGPDFOperatorTableSetCallback(table, "q", imageOpSave)
        CGPDFOperatorTableSetCallback(table, "Q", imageOpRestore)
        CGPDFOperatorTableSetCallback(table, "cm", imageOpConcat)
        CGPDFOperatorTableSetCallback(table, "Do", imageOpDo)
        let scanner = CGPDFScannerCreate(content, table, Unmanaged.passUnretained(state).toOpaque())
        CGPDFScannerScan(scanner)
        CGPDFScannerRelease(scanner)
    }

    /// Called by the `Do` callback for one XObject.
    fileprivate static func draw(resource capableName: String, state: ImageScanState) {
        guard let resources = state.resources else { return }
        var xobjects: CGPDFDictionaryRef?
        guard CGPDFDictionaryGetDictionary(resources, "XObject", &xobjects), let xobjects else { return }
        var stream: CGPDFStreamRef?
        guard CGPDFDictionaryGetStream(xobjects, capableName, &stream), let stream,
              let streamDictionary = CGPDFStreamGetDictionary(stream),
              let kind = name(of: streamDictionary, "Subtype") else { return }

        switch kind {
        case "Image":
            let rect = placement(of: state.ctm, display: state.display)
            guard rect.width > 0.5, rect.height > 0.5 else { return }
            var image = PDFImagePlacement(rect: rect, resourceName: capableName, data: nil,
                                          isJPEG: false, pixelWidth: 0, pixelHeight: 0)
            image.pixelWidth = integer(of: streamDictionary, "Width")
            image.pixelHeight = integer(of: streamDictionary, "Height")
            if let payload = payload(stream: stream, dictionary: streamDictionary) {
                image.data = payload.data
                image.isJPEG = payload.isJPEG
            }
            state.placements.append(image)
        case "Form":
            // A form draws its own content through its /Matrix, with its own
            // resources when it carries them.
            let inner = ImageScanState(display: state.display, resources: resources, content: state.content)
            inner.ctm = matrix(of: streamDictionary).concatenating(state.ctm)
            if let formResources = dictionary(of: streamDictionary, "Resources") {
                inner.resources = formResources
            }
            guard let innerResources = inner.resources else { return }
            let content = CGPDFContentStreamCreateWithStream(stream, innerResources, state.content)
            defer { CGPDFContentStreamRelease(content) }
            inner.content = content
            inner.depth += 1
            guard inner.depth <= 8 else { return }
            scan(content: content, state: inner)
            state.placements.append(contentsOf: inner.placements)
        default:
            return
        }
    }

    /// The unit square (an image is always drawn into 0…1) mapped through the
    /// CTM and then into display space, as its bounding rectangle.
    private static func placement(of ctm: CGAffineTransform, display: CGAffineTransform) -> CGRect {
        let corners = [CGPoint(x: 0, y: 0), CGPoint(x: 1, y: 0), CGPoint(x: 0, y: 1), CGPoint(x: 1, y: 1)]
            .map { $0.applying(ctm).applying(display) }
        let xs = corners.map(\.x), ys = corners.map(\.y)
        guard let minX = xs.min(), let maxX = xs.max(),
              let minY = ys.min(), let maxY = ys.max() else { return .zero }
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY).standardized
    }

    // MARK: - Dictionary helpers

    private static func integer(of dictionary: CGPDFDictionaryRef, _ key: String) -> Int {
        var value: CGPDFInteger = 0
        return CGPDFDictionaryGetInteger(dictionary, key, &value) ? Int(value) : 0
    }

    private static func name(of dictionary: CGPDFDictionaryRef, _ key: String) -> String? {
        var value: UnsafePointer<CChar>?
        guard CGPDFDictionaryGetName(dictionary, key, &value), let value else { return nil }
        return String(cString: value)
    }

    private static func dictionary(of dictionary: CGPDFDictionaryRef, _ key: String) -> CGPDFDictionaryRef? {
        var value: CGPDFDictionaryRef?
        guard CGPDFDictionaryGetDictionary(dictionary, key, &value) else { return nil }
        return value
    }

    private static func matrix(of dictionary: CGPDFDictionaryRef) -> CGAffineTransform {
        var array: CGPDFArrayRef?
        guard CGPDFDictionaryGetArray(dictionary, "Matrix", &array), let array else { return .identity }
        var values: [CGFloat] = []
        let count = CGPDFArrayGetCount(array)
        for index in 0..<count {
            var real: CGPDFReal = 0
            if CGPDFArrayGetNumber(array, index, &real) { values.append(CGFloat(real)) }
        }
        guard values.count >= 6 else { return .identity }
        return CGAffineTransform(a: values[0], b: values[1], c: values[2],
                                 d: values[3], tx: values[4], ty: values[5])
    }

    /// `/Filter` is a name for one filter, an array for a chain.
    private static func filters(of dictionary: CGPDFDictionaryRef) -> [String] {
        var object: CGPDFObjectRef?
        guard CGPDFDictionaryGetObject(dictionary, "Filter", &object), let object else { return [] }
        if CGPDFObjectGetType(object) == .name {
            var value: UnsafePointer<CChar>?
            guard CGPDFObjectGetValue(object, .name, &value), let value else { return [] }
            return [String(cString: value)]
        }
        var array: CGPDFArrayRef?
        guard CGPDFObjectGetType(object) == .array,
              CGPDFObjectGetValue(object, .array, &array), let array else { return [] }
        var names: [String] = []
        let count = CGPDFArrayGetCount(array)
        for index in 0..<count {
            var value: UnsafePointer<CChar>?
            if CGPDFArrayGetName(array, index, &value), let value {
                names.append(String(cString: value))
            }
        }
        return names
    }

    // MARK: - Image payload

    /// The picture as a self-contained file.
    ///
    /// `nil` when the encoding cannot be decoded without guessing (an unusual
    /// colour space), leaving the caller to render the region instead.
    static func payload(stream: CGPDFStreamRef, dictionary: CGPDFDictionaryRef) -> (data: Data, isJPEG: Bool)? {
        var format: CGPDFDataFormat = .raw
        guard let copied = CGPDFStreamCopyData(stream, &format) as Data?, !copied.isEmpty else { return nil }

        // A JPEG keeps its bytes: re-encoding would only lose quality. Any
        // filter in front of it (ASCII85, Flate) has already been removed by
        // `CGPDFStreamCopyData`, so the result is the JPEG file itself.
        if filters(of: dictionary).contains("DCTDecode") || format == .jpegEncoded {
            return (copied, true)
        }

        let width = integer(of: dictionary, "Width")
        let height = integer(of: dictionary, "Height")
        guard width > 0, height > 0 else { return nil }

        var bits: CGPDFInteger = 8
        CGPDFDictionaryGetInteger(dictionary, "BitsPerComponent", &bits)
        let bitsPerComponent = Int(bits)
        guard [1, 2, 4, 8, 16].contains(bitsPerComponent),
              let space = colorSpace(of: dictionary) else { return nil }
        let components = space.numberOfComponents
        let bytesPerRow = (width * components * bitsPerComponent + 7) / 8
        guard copied.count >= bytesPerRow * height,
              let provider = CGDataProvider(data: copied as CFData) else { return nil }

        let decodeValues = decodeArray(of: dictionary)
        guard let image = decodeValues.withUnsafeBufferPointer({ buffer -> CGImage? in
            CGImage(width: width, height: height,
                    bitsPerComponent: bitsPerComponent,
                    bitsPerPixel: components * bitsPerComponent,
                    bytesPerRow: bytesPerRow,
                    space: space,
                    bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                    provider: provider,
                    decode: decodeValues.isEmpty ? nil : buffer.baseAddress,
                    shouldInterpolate: false,
                    intent: .defaultIntent)
        }) else { return nil }

        if let masked = applySoftMask(to: image, dictionary: dictionary, width: width, height: height) {
            return (masked, false)
        }
        guard let png = pngData(from: image) else { return nil }
        return (png, false)
    }

    /// `/Decode` remaps sample values (inverted masks, CMYK preprocessing).
    private static func decodeArray(of dictionary: CGPDFDictionaryRef) -> [CGFloat] {
        var array: CGPDFArrayRef?
        guard CGPDFDictionaryGetArray(dictionary, "Decode", &array), let array else { return [] }
        var values: [CGFloat] = []
        let count = CGPDFArrayGetCount(array)
        for index in 0..<count {
            var real: CGPDFReal = 0
            if CGPDFArrayGetNumber(array, index, &real) { values.append(CGFloat(real)) }
        }
        return values
    }

    private static func colorSpace(of dictionary: CGPDFDictionaryRef) -> CGColorSpace? {
        var object: CGPDFObjectRef?
        guard CGPDFDictionaryGetObject(dictionary, "ColorSpace", &object), let object else { return nil }
        return colorSpace(of: object)
    }

    private static func colorSpace(of object: CGPDFObjectRef) -> CGColorSpace? {
        if CGPDFObjectGetType(object) == .name {
            var value: UnsafePointer<CChar>?
            guard CGPDFObjectGetValue(object, .name, &value), let value else { return nil }
            return deviceColorSpace(String(cString: value))
        }

        var array: CGPDFArrayRef?
        guard CGPDFObjectGetType(object) == .array,
              CGPDFObjectGetValue(object, .array, &array), let array,
              CGPDFArrayGetCount(array) >= 2 else { return nil }
        var familyPointer: UnsafePointer<CChar>?
        guard CGPDFArrayGetName(array, 0, &familyPointer), let familyPointer else { return nil }
        let family = String(cString: familyPointer)

        switch family {
        case "Indexed", "I":
            // [/Indexed base hival lookup] — samples are palette indices.
            var base: CGPDFObjectRef?
            var high: CGPDFInteger = 0
            guard CGPDFArrayGetObject(array, 1, &base), let base,
                  CGPDFArrayGetInteger(array, 2, &high),
                  let baseSpace = colorSpace(of: base) else { return nil }
            var lookup: CGPDFObjectRef?
            guard CGPDFArrayGetObject(array, 3, &lookup), let lookup else { return nil }
            let table = bytes(of: lookup)
            guard !table.isEmpty else { return nil }
            return table.withUnsafeBytes { raw -> CGColorSpace? in
                guard let base = raw.baseAddress else { return nil }
                return CGColorSpace(indexedBaseSpace: baseSpace, last: Int(high),
                                    colorTable: base.assumingMemoryBound(to: UInt8.self))
            }
        case "ICCBased":
            // [/ICCBased stream] — the stream holds an ICC profile.
            var streamObject: CGPDFObjectRef?
            guard CGPDFArrayGetObject(array, 1, &streamObject), let streamObject else { return nil }
            let profile = bytes(of: streamObject)
            guard !profile.isEmpty else { return nil }
            return CGColorSpace(iccData: profile as CFData)
        default:
            // [/CalRGB …], [/Separation …] and the like name a family we do
            // not model; the device space with the same characteristics is
            // the safe approximation.
            return deviceColorSpace(family)
        }
    }

    private static func deviceColorSpace(_ name: String) -> CGColorSpace? {
        switch name {
        case "DeviceRGB", "RGB", "CalRGB", "Lab": return CGColorSpaceCreateDeviceRGB()
        case "DeviceGray", "G", "CalGray": return CGColorSpaceCreateDeviceGray()
        case "DeviceCMYK", "CMYK": return CGColorSpaceCreateDeviceCMYK()
        default: return nil
        }
    }

    /// The bytes of a lookup table: a stream or a string.
    private static func bytes(of object: CGPDFObjectRef) -> Data {
        if CGPDFObjectGetType(object) == .stream {
            var stream: CGPDFStreamRef?
            if CGPDFObjectGetValue(object, .stream, &stream), let stream {
                var format: CGPDFDataFormat = .raw
                return CGPDFStreamCopyData(stream, &format) as Data? ?? Data()
            }
        }
        if CGPDFObjectGetType(object) == .string {
            var string: CGPDFStringRef?
            if CGPDFObjectGetValue(object, .string, &string), let string {
                let length = CGPDFStringGetLength(string)
                guard length > 0, let pointer = CGPDFStringGetBytePtr(string) else { return Data() }
                return Data(bytes: pointer, count: length)
            }
        }
        return Data()
    }

    /// Composite the image with its `/SMask`: a soft mask is a grayscale
    /// image whose samples are the alpha channel (`0` = transparent).
    /// Without it a transparent logo or icon paints as an opaque block.
    private static func applySoftMask(to image: CGImage, dictionary: CGPDFDictionaryRef,
                                      width: Int, height: Int) -> Data? {
        var object: CGPDFObjectRef?
        guard CGPDFDictionaryGetObject(dictionary, "SMask", &object), let object else { return nil }
        var maskStream: CGPDFStreamRef?
        guard CGPDFObjectGetValue(object, .stream, &maskStream), let maskStream,
              let maskDictionary = CGPDFStreamGetDictionary(maskStream) else { return nil }
        var maskFormat: CGPDFDataFormat = .raw
        guard let samples = CGPDFStreamCopyData(maskStream, &maskFormat) as Data? else { return nil }
        let maskWidth = integer(of: maskDictionary, "Width")
        let maskHeight = integer(of: maskDictionary, "Height")
        guard maskWidth > 0, maskHeight > 0, samples.count >= maskWidth * maskHeight,
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.interpolationQuality = .none
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let buffer = context.data else { return nil }
        let pixels = buffer.bindMemory(to: UInt8.self, capacity: width * height * 4)
        let mask = [UInt8](samples)
        let inverted = decodeIsInverted(maskDictionary)
        // The mask may be a different resolution: nearest-sample is close
        // enough for an icon or a logo, and exact when they match.
        for y in 0..<height {
            let maskY = min(maskHeight - 1, y * maskHeight / max(height, 1))
            for x in 0..<width {
                let maskX = min(maskWidth - 1, x * maskWidth / max(width, 1))
                var alpha = mask[maskY * maskWidth + maskX]
                if inverted { alpha = 255 &- alpha }
                let index = (y * width + x) * 4
                // CoreGraphics expects premultiplied alpha.
                let color = Int(alpha)
                pixels[index] = UInt8(Int(pixels[index]) * color / 255)
                pixels[index + 1] = UInt8(Int(pixels[index + 1]) * color / 255)
                pixels[index + 2] = UInt8(Int(pixels[index + 2]) * color / 255)
                pixels[index + 3] = alpha
            }
        }
        guard let merged = context.makeImage() else { return nil }
        return pngData(from: merged)
    }

    /// A mask's `/Decode [1 0]` flips the alpha channel.
    private static func decodeIsInverted(_ dictionary: CGPDFDictionaryRef) -> Bool {
        var array: CGPDFArrayRef?
        guard CGPDFDictionaryGetArray(dictionary, "Decode", &array), let array,
              CGPDFArrayGetCount(array) >= 2 else { return false }
        var first: CGPDFReal = 0
        var second: CGPDFReal = 0
        guard CGPDFArrayGetNumber(array, 0, &first),
              CGPDFArrayGetNumber(array, 1, &second) else { return false }
        return first > second
    }

    static func pngData(from image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }
}

// MARK: - Scanner state

private final class ImageScanState {
    var ctm = CGAffineTransform.identity
    var stack: [CGAffineTransform] = []
    var display: CGAffineTransform
    var resources: CGPDFDictionaryRef?
    /// The stream a form's own content stream is chained to.
    var content: CGPDFContentStreamRef
    /// Form nesting, so a self-referencing form cannot loop forever.
    var depth = 0
    var placements: [PDFImagePlacement] = []

    init(display: CGAffineTransform, resources: CGPDFDictionaryRef?, content: CGPDFContentStreamRef) {
        self.display = display
        self.resources = resources
        self.content = content
    }
}

private func imageState(_ info: UnsafeMutableRawPointer?) -> ImageScanState? {
    guard let info else { return nil }
    return Unmanaged<ImageScanState>.fromOpaque(info).takeUnretainedValue()
}

private func imageOpSave(_ scanner: CGPDFScannerRef, _ info: UnsafeMutableRawPointer?) {
    guard let state = imageState(info) else { return }
    state.stack.append(state.ctm)
}

private func imageOpRestore(_ scanner: CGPDFScannerRef, _ info: UnsafeMutableRawPointer?) {
    guard let state = imageState(info), let previous = state.stack.popLast() else { return }
    state.ctm = previous
}

private func imageOpConcat(_ scanner: CGPDFScannerRef, _ info: UnsafeMutableRawPointer?) {
    guard let state = imageState(info) else { return }
    var values = [CGFloat](repeating: 0, count: 6)
    for index in (0..<6).reversed() {
        var real: CGPDFReal = 0
        if CGPDFScannerPopNumber(scanner, &real) { values[index] = CGFloat(real) }
    }
    let matrix = CGAffineTransform(a: values[0], b: values[1], c: values[2],
                                   d: values[3], tx: values[4], ty: values[5])
    state.ctm = matrix.concatenating(state.ctm)
}

private func imageOpDo(_ scanner: CGPDFScannerRef, _ info: UnsafeMutableRawPointer?) {
    guard let state = imageState(info) else { return }
    var resourceName: UnsafePointer<CChar>?
    guard CGPDFScannerPopName(scanner, &resourceName), let resourceName else { return }
    PDFImages.draw(resource: String(cString: resourceName), state: state)
}
