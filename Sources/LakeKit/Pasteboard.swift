import Foundation
#if os(iOS)
import UIKit
import UniformTypeIdentifiers
#elseif os(macOS)
import AppKit
#endif

public struct Pasteboard {
    public static func copy(_ text: String) {
#if os(iOS)
        UIPasteboard.general.string = text
#elseif os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
#endif
    }
    
    public static func copy(_ attributedString: NSAttributedString, fallbackPlainText: String? = nil) {
#if os(iOS)
        let pasteboard = UIPasteboard.general
        var item: [String: Any] = [:]
        let plainText = fallbackPlainText ?? attributedString.string
        item[UTType.plainText.identifier] = plainText
        if let data = try? attributedString.data(from: NSRange(location: 0, length: attributedString.length), documentAttributes: [.documentType: NSAttributedString.DocumentType.rtfd]) {
            item[UTType.rtfd.identifier] = data
        } else if let data = try? attributedString.data(from: NSRange(location: 0, length: attributedString.length), documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf]) {
            item[UTType.rtf.identifier] = data
        }
        pasteboard.setItems([item], options: [:])
#elseif os(macOS)
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        let item = NSPasteboardItem()
        let plainText = fallbackPlainText ?? attributedString.string
        item.setString(plainText, forType: .string)
        let fullRange = NSRange(location: 0, length: attributedString.length)
        if let data = try? attributedString.data(from: fullRange, documentAttributes: [.documentType: NSAttributedString.DocumentType.rtfd]) {
            item.setData(data, forType: .rtfd)
        } else if let data = try? attributedString.data(from: fullRange, documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf]) {
            item.setData(data, forType: .rtf)
        }
        pasteboard.writeObjects([item])
#endif
    }
    
    public static func copy(_ url: URL) {
#if os(iOS)
        UIPasteboard.general.url = url
#elseif os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([url as NSPasteboardWriting])

#endif
    }
}
