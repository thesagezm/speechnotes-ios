//
//  PdfPageOffset.swift
//  SpeechLogic
//

import Foundation

/// Where a page's text starts inside its chapter's speech text — the
/// read-along page-sync sidecar (`text/NNNN.pages.json`), and the index
/// "Read from here" maps a PDF selection through.
///
/// In a file of its own, with no PDFKit import, so that
/// `SelectionOffsetMapper` can take it on Linux too, where the package's
/// local gate runs: `PdfText.swift` needs PDFKit and is not compiled there.
public struct PdfPageOffset: Codable, Equatable, Hashable {
    public var page: Int
    public var utf16Offset: Int

    public init(page: Int, utf16Offset: Int) {
        self.page = page
        self.utf16Offset = utf16Offset
    }
}
