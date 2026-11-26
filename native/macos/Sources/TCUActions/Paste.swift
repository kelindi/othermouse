import AppKit
import WebKit

/// Paste support: our Markdown → HTML renderer, HTML → WebKit's own rich pasteboard
/// flavours through an offscreen legacy WebView with every subresource load blocked, and pasteboard save/restore.
enum Paste {
    // MARK: Markdown → HTML

    static func markdownToHTML(_ md: String) -> String {
        var out: [String] = []
        var para: [String] = []
        var list: (tag: String, items: [String])?
        var quote: [String] = []
        var code: [String]?

        func flushPara() { if !para.isEmpty { out.append("<p>\(inline(para.joined(separator: "\n")))</p>"); para = [] } }
        func flushList() {
            if let l = list { out.append("<\(l.tag)>" + l.items.map { "<li>\(inline($0))</li>" }.joined() + "</\(l.tag)>") }
            list = nil
        }
        func flushQuote() { if !quote.isEmpty { out.append("<blockquote>\(markdownToHTML(quote.joined(separator: "\n")))</blockquote>"); quote = [] } }
        func flushAll() { flushPara(); flushList(); flushQuote() }

        for line in md.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n") {
            let t = line.trimmingCharacters(in: .whitespaces)
            if code != nil {
                if t.hasPrefix("```") { out.append("<pre><code>\(escape(code!.joined(separator: "\n")))</code></pre>"); code = nil }
                else { code!.append(line) }
                continue
            }
            if t.hasPrefix("```") { flushAll(); code = []; continue }
            if t.hasPrefix(">") {
                flushPara(); flushList()
                quote.append(String(t.dropFirst()).trimmingCharacters(in: .whitespaces)); continue
            }
            flushQuote()
            if t.isEmpty { flushPara(); flushList(); continue }
            if let m = t.firstMatch(of: /^(#{1,6})\s+(.*)$/) {
                flushAll(); out.append("<h\(m.1.count)>\(inline(String(m.2)))</h\(m.1.count)>"); continue
            }
            if t.wholeMatch(of: /(\*\s*){3,}|(-\s*){3,}|(_\s*){3,}/) != nil { flushAll(); out.append("<hr>"); continue }
            if let m = t.firstMatch(of: /^[-*+]\s+(.*)$/) { flushPara(); addItem("ul", String(m.1)); continue }
            if let m = t.firstMatch(of: /^\d+[.)]\s+(.*)$/) { flushPara(); addItem("ol", String(m.1)); continue }
            if list != nil, line.hasPrefix(" ") || line.hasPrefix("\t") { list!.items[list!.items.count - 1] += " " + t; continue }
            flushList(); para.append(t)
        }
        if let c = code { out.append("<pre><code>\(escape(c.joined(separator: "\n")))</code></pre>") }
        flushAll()
        return out.joined(separator: "\n")

        func addItem(_ tag: String, _ text: String) {
            if list?.tag != tag { flushList(); list = (tag, []) }
            list!.items.append(text)
        }
    }

    static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }

    /// Inline spans: `code`, [links](url), **bold**/__bold__, *italic*/_italic_, ~~strike~~.
    static func inline(_ text: String) -> String {
        var codes: [String] = []
        var s = text.replacing(/`([^`]+)`/) { m in
            codes.append("<code>\(escape(String(m.1)))</code>"); return "\u{E000}\(codes.count - 1)\u{E001}"
        }
        s = escape(s)
        s = s.replacing(/\[([^\]]+)\]\(([^)\s]+)\)/) { "<a href=\"\($0.2)\">\($0.1)</a>" }
        s = s.replacing(/\*\*(.+?)\*\*|__(.+?)__/) { "<strong>\($0.1 ?? $0.2 ?? "")</strong>" }
        s = s.replacing(/\*(.+?)\*/) { "<em>\($0.1)</em>" }
        s = s.replacing(/(^|[^A-Za-z0-9])_(.+?)_(?![A-Za-z0-9])/) { "\($0.1)<em>\($0.2)</em>" }
        s = s.replacing(/~~(.+?)~~/) { "<del>\($0.1)</del>" }
        return s.replacing(/\u{E000}(\d+)\u{E001}/) { codes[Int($0.1)!] }
    }

    // MARK: Pasteboard

    /// Deep copy of every item and representation so it survives `clearContents()`.
    static func snapshot(_ pb: NSPasteboard) -> [NSPasteboardItem] {
        (pb.pasteboardItems ?? []).map { item in
            let copy = NSPasteboardItem()
            for type in item.types { if let d = item.data(forType: type) { copy.setData(d, forType: type) } }
            return copy
        }
    }

    /// The items to put on the general pasteboard for `text` in `format`.
    @MainActor
    static func items(text: String, format: String) -> [NSPasteboardItem] {
        if format == "text" {
            let item = NSPasteboardItem()
            item.setString(text, forType: .string)
            return [item]
        }
        let html = format == "md" ? markdownToHTML(text) : text
        return webKitItems(html: html) ?? attributedStringItems(html: html)
    }

    /// HTML → WebKit's own HTML/RTF/web-archive/plain flavours (what copying from Safari produces).
    @MainActor
    static func webKitItems(html: String) -> [NSPasteboardItem]? {
        guard let view = WebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), frameName: nil, groupName: nil)
        else { return nil }
        let loader = BlockingLoader()
        view.preferences.isJavaScriptEnabled = false
        view.preferences.loadsImagesAutomatically = false
        view.frameLoadDelegate = loader
        view.resourceLoadDelegate = loader
        view.mainFrame.loadHTMLString("<!doctype html><meta charset=\"utf-8\"><body>\(html)</body>", baseURL: nil)
        let deadline = Date().addingTimeInterval(5)
        while !loader.done && Date() < deadline { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01)) }
        guard loader.done, let doc = view.mainFrame.frameView?.documentView else { return nil }
        doc.perform(#selector(NSText.selectAll(_:)), with: nil as Any?)
        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }
        guard let types = view.pasteboardTypesForSelection as? [NSPasteboard.PasteboardType], !types.isEmpty else { return nil }
        view.writeSelection(withPasteboardTypes: types, to: pb)
        let items = snapshot(pb)
        return items.isEmpty ? nil : items
    }

    /// Fallback when WebKit is unavailable: AppKit's HTML importer → RTF + HTML + plain.
    static func attributedStringItems(html: String) -> [NSPasteboardItem] {
        let item = NSPasteboardItem()
        item.setString(html, forType: .html)
        if let data = html.data(using: .utf8),
           let attr = NSAttributedString(html: data, options: [.characterEncoding: String.Encoding.utf8.rawValue],
                                         documentAttributes: nil) {
            if let rtf = attr.rtf(from: NSRange(location: 0, length: attr.length)) { item.setData(rtf, forType: .rtf) }
            item.setString(attr.string, forType: .string)
        }
        return [item]
    }
}

/// Lets the inline HTML document load and blocks every other request (no network, no file access).
private final class BlockingLoader: NSObject, WebFrameLoadDelegate, WebResourceLoadDelegate {
    var done = false
    func webView(_ sender: WebView!, didFinishLoadFor frame: WebFrame!) { if frame == sender.mainFrame { done = true } }
    func webView(_ sender: WebView!, didFailLoadWithError error: Error!, for frame: WebFrame!) { done = true }
    func webView(_ sender: WebView!, resource identifier: Any!, willSend request: URLRequest!,
                 redirectResponse: URLResponse!, from dataSource: WebDataSource!) -> URLRequest! {
        let scheme = request.url?.scheme ?? ""
        return scheme == "applewebdata" || scheme == "about" ? request : nil
    }
}
