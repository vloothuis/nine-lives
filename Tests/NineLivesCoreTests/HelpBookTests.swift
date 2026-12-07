import Foundation
import Testing

@Suite struct HelpBookTests {
    let pages = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appendingPathComponent("../../help/NineLives.help/Contents/Resources/en.lproj").standardizedFileURL

    @Test func stylesheetLoadsNothing() throws {
        let css = try String(contentsOf: pages.appendingPathComponent("../shared/help.css").standardizedFileURL, encoding: .utf8)
        #expect(!css.contains("@import") && !css.contains("url("))
    }

    /// Every link stays inside the book and points at a file, and no page runs a script.
    @Test func linksResolveAndStayLocal() throws {
        let files = try FileManager.default.contentsOfDirectory(at: pages, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "html" }
        #expect(files.count > 1)
        var linked: Set<String> = []
        for file in files {
            let html = try String(contentsOf: file, encoding: .utf8)
            #expect(html.contains("Content-Security-Policy"))
            for banned in ["<script", "http-equiv=\"refresh", "srcset", "@import", "url("] {
                #expect(!html.contains(banned), "\(banned) in \(file.lastPathComponent)")
            }
            for match in html.matches(of: #/(?:href|src)="([^"]*)"/#) {
                let link = String(match.1)
                #expect(!link.contains(":"), "remote link \(link) in \(file.lastPathComponent)")
                let target = pages.appendingPathComponent(link).standardizedFileURL
                #expect(FileManager.default.fileExists(atPath: target.path), "broken link \(link) in \(file.lastPathComponent)")
                linked.insert(target.lastPathComponent)
            }
        }
        for file in files { #expect(linked.contains(file.lastPathComponent), "no link to \(file.lastPathComponent)") }
    }
}
