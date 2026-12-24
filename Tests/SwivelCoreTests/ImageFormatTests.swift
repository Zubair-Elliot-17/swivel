import Foundation
import Testing
import UniformTypeIdentifiers
import SwivelCore

@Test(arguments: [("PNG", ImageFormat.png), ("JPEG", .jpeg), ("HEIC", .heic), ("WebP", .webp), ("TIFF", .tiff)])
func sliceNameMapsToFormat(name: String, format: ImageFormat) {
    #expect(ImageFormat(rawValue: name) == format)
}

@Test func pdfSliceIsNotAnImageFormat() {
    #expect(ImageFormat(rawValue: "PDF") == nil)
    #expect(Geometry.sliceNames.compactMap(ImageFormat.init(rawValue:)) == ImageFormat.allCases)
}

@Test(arguments: [(ImageFormat.png, "png"), (.jpeg, "jpg"), (.heic, "heic"), (.webp, "webp"), (.tiff, "tiff")])
func fileExtensions(format: ImageFormat, ext: String) {
    #expect(format.fileExtension == ext)
}

@Test(arguments: [
    ("/Users/me/Pictures/photo.png", 1, "/Users/me/Pictures/photo.jpg"),
    ("/Users/me/Pictures/photo.png", 2, "/Users/me/Pictures/photo 2.jpg"),
    ("/Users/me/Pictures/photo.png", 10, "/Users/me/Pictures/photo 10.jpg"),
    ("/Users/me/a.b.png", 1, "/Users/me/a.b.jpg"),
    ("/Users/me/.hidden", 1, "/Users/me/.hidden.jpg"),
    ("/Users/me/README", 1, "/Users/me/README.jpg"),
    ("/Users/me/Shot at 10.30.45", 1, "/Users/me/Shot at 10.30.45.jpg"),
    ("/Users/me/Shot at 10.30.45", 2, "/Users/me/Shot at 10.30.45 2.jpg"),
    ("/Users/me/Shot at 10.30.45 PM", 1, "/Users/me/Shot at 10.30.45 PM.jpg"),
    ("/Users/me/photo 2.png", 1, "/Users/me/photo 2.jpg"),
    ("/Users/me/photo 2.png", 2, "/Users/me/photo 2 2.jpg"),
    ("/Volumes/Card/DCIM/IMG_1.HEIC", 1, "/Volumes/Card/DCIM/IMG_1.jpg"),
])
func outputNames(source: String, attempt: Int, expected: String) {
    #expect(OutputName.candidate(for: URL(fileURLWithPath: source), ext: "jpg", attempt: attempt).path == expected)
}

@Test(arguments: [
    (1, "", "/Users/me/doc.png"),
    (1, " page 1", "/Users/me/doc page 1.png"),
    (2, " page 1", "/Users/me/doc page 1 2.png"),
    (1, " page 01", "/Users/me/doc page 01.png"),
])
func outputNamesWithSuffix(attempt: Int, suffix: String, expected: String) {
    #expect(OutputName.candidate(for: URL(fileURLWithPath: "/Users/me/doc.pdf"), ext: "png", attempt: attempt, suffix: suffix).path
        == expected)
}

@Test(arguments: [
    (UTType?.none, 1, ImageFormat.png, SkipReason?.some(.notImage)),
    (UTType.pdf, 1, .png, .notImage),
    (UTType.folder, 1, .png, .notImage),
    (UTType.plainText, 1, .png, .notImage),
    (UTType.png, 0, .jpeg, .notImage),
    (UTType.jpeg, 1, .jpeg, .already(.jpeg)),
    (UTType.png, 1, .png, .already(.png)),
    (UTType.heic, 1, .jpeg, nil),
    (UTType.png, 1, .webp, nil),
])
func skipRules(type: UTType?, count: Int, target: ImageFormat, expected: SkipReason?) {
    #expect(skipReason(sourceType: type, imageCount: count, target: target) == expected)
}

@Test(arguments: [
    (SkipReason.notImage, "not an image"), (.already(.png), "already a PNG, nothing to do"), (.already(.webp), "already a WebP, nothing to do"), (.unreadable, "can't read"), (.missing, "file not found"),
    (.alreadyPDF, "already a PDF, nothing to do"), (.alreadyAV(.m4a), "already an M4A, nothing to do"), (.alreadyAV(.mov), "already a MOV, nothing to do"), (.locked, "password protected"), (.noText, "no text found"), (.pageLimit, "page limit"),
])
func skipReasonText(reason: SkipReason, text: String) {
    #expect(reason.description == text)
}
