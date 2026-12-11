import Foundation
import Testing
@testable import CanvasBarCore

struct CanvasBarCoreTests {

    // MARK: - Categorizer

    @Test func categorizerPriorityAndMerge() {
        let f1 = DiscoveredFile(id: 101, name: nil, source: .files, subpath: ["raw"], remoteUpdatedAt: "2026-10-01T00:00:00Z", remoteSize: 2048, directURL: "https://cdn/101", referencedOutsideFiles: false)
        let f2 = DiscoveredFile(id: 101, name: "Week 1 Slides.pdf", source: .module, subpath: ["Week 1"], remoteUpdatedAt: nil, remoteSize: nil, directURL: nil, referencedOutsideFiles: true)
        let f3 = DiscoveredFile(id: 101, name: nil, source: .announcement, subpath: ["Announcements"], referencedOutsideFiles: true)

        let merged = Categorizer.mergeDiscovered([f1, f2, f3])
        #expect(merged.count == 1)
        let m = merged[0]
        #expect(m.source == .module)
        #expect(m.subpath == ["Week 1"])
        #expect(m.name == "Week 1 Slides.pdf")
        #expect(m.remoteUpdatedAt == "2026-10-01T00:00:00Z")
        #expect(m.remoteSize == 2048)
        #expect(m.directURL == "https://cdn/101")
        #expect(m.referencedOutsideFiles)
    }

    @Test func categorizerTargetDirectory() {
        let root = URL(fileURLWithPath: "/tmp/CourseA", isDirectory: true)
        let sub = Categorizer.targetDirectory(courseRoot: root, subpath: ["Week 1: Intro", "..", "Slides"], autoCategorize: true)
        #expect(sub.path == "/tmp/CourseA/Week 1／ Intro/Slides")

        let flat = Categorizer.targetDirectory(courseRoot: root, subpath: ["Week 1", "Slides"], autoCategorize: false)
        #expect(flat.path == "/tmp/CourseA")
    }

    // MARK: - UpdatePolicy

    @Test func updatePolicyLegacyBackfillWithoutOverwrite() {
        let legacy = ManFile(name: "Lecture1.pdf", size: 1000, path: "/tmp/Lecture1.pdf")
        let decision = UpdatePolicy.decide(
            manifestEntry: legacy,
            remoteUpdatedAt: "2026-10-10T10:00:00Z",
            remoteSize: 1000,
            currentLocalMtime: 1700000000,
            currentLocalSize: 1000
        )
        #expect(decision == .keepExisting(backfillMeta: true))
    }

    @Test func updatePolicyOverwriteWhenLocalUnmodified() {
        let entry = ManFile(
            name: "Lecture2.pdf",
            size: 1000,
            path: "/tmp/Lecture2.pdf",
            remoteUpdatedAt: "2026-10-01T10:00:00Z",
            localMtime: 1700000000,
            localSize: 1000
        )
        let decision = UpdatePolicy.decide(
            manifestEntry: entry,
            remoteUpdatedAt: "2026-10-12T10:00:00Z",
            remoteSize: 1200,
            currentLocalMtime: 1700000001,
            currentLocalSize: 1000
        )
        #expect(decision == .overwriteInPlace)
    }

    @Test func updatePolicySaveVersionedCopyWhenAnnotated() {
        let entry = ManFile(
            name: "Lecture3.pdf",
            size: 1000,
            path: "/tmp/Lecture3.pdf",
            remoteUpdatedAt: "2026-10-01T10:00:00Z",
            localMtime: 1700000000,
            localSize: 1000
        )
        let fixedDate = DateFmt.parseISO("2026-12-12T08:00:00Z")!
        let decision = UpdatePolicy.decide(
            manifestEntry: entry,
            remoteUpdatedAt: "2026-10-12T10:00:00Z",
            remoteSize: 1200,
            currentLocalMtime: 1700005000,
            currentLocalSize: 1450,
            now: fixedDate
        )
        #expect(decision == .saveVersionedCopy(fileName: "Lecture3 (新版 12-12).pdf"))
    }

    // MARK: - LinkExtractor

    @Test func linkExtractorCleansEntitiesAndExternalSuffix() {
        let html = """
        <p><a href="https://drive.google.com/folder?a=1&amp;b=2">Course Slides Links to an external site.</a></p>
        <p><a href="https://drive.google.com/folder?a=1&amp;b=2/">Duplicate</a></p>
        <p><a href="https://canvas.polyu.edu.hk/courses/123/files/45678">PDF</a></p>
        <img src="https://canvas.polyu.edu.hk/courses/123/files/99999/preview" />
        """
        let links = LinkExtractor.extractExternalLinks(from: html, canvasHost: "canvas.polyu.edu.hk")
        #expect(links.count == 1)
        #expect(links[0].url == "https://drive.google.com/folder?a=1&b=2")
        #expect(links[0].title == "Course Slides")

        let anchorFids = LinkExtractor.extractFileIDs(from: html, anchorOnly: true)
        #expect(anchorFids == [45678])

        let allFids = LinkExtractor.extractFileIDs(from: html, anchorOnly: false)
        #expect(allFids == [45678, 99999])
    }

    // MARK: - CookieMatcher & VersionCompare & Filters

    @Test func cookieMatcherSubdomainAndExpiry() {
        let future = Date().addingTimeInterval(3600)
        let past = Date().addingTimeInterval(-3600)
        let valid = HTTPCookie(properties: [.name: "_legacy_normandy_session", .value: "abc", .domain: ".polyu.edu.hk", .path: "/", .expires: future])!
        let expired = HTTPCookie(properties: [.name: "old_session", .value: "xyz", .domain: "canvas.polyu.edu.hk", .path: "/", .expires: past])!
        let other = HTTPCookie(properties: [.name: "foo", .value: "bar", .domain: "example.com", .path: "/", .expires: future])!

        let matched = CookieMatcher.matching(cookies: [valid, expired, other], forHost: "canvas.polyu.edu.hk")
        #expect(matched.map(\.name) == ["_legacy_normandy_session"])
        #expect(CookieMatcher.isSessionCookie(valid))
    }

    @Test func versionCompare() {
        #expect(VersionCompare.isNewer("v3.0.0", than: "2.15.0"))
        #expect(VersionCompare.isNewer("3.1", than: "3.0.9"))
        #expect(!VersionCompare.isNewer("v3.0.0", than: "3.0.0"))
    }

    @Test func smallImageFilter() {
        #expect(shouldFilterFilesSmallImage(name: "banner.png", size: 42_000))
        #expect(!shouldFilterFilesSmallImage(name: "diagram_highres.png", size: 900_000))
        #expect(!shouldFilterFilesSmallImage(name: "lecture.pdf", size: 42_000))
    }

    @Test func backwardsCompatibleJSONDecode() throws {
        let v215Manifest = """
        {"3691":{"339881":{"size":1994717,"path":"/tmp/a.pdf","name":"a.pdf"}}}
        """.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(Manifest.self, from: v215Manifest)
        #expect(decoded["3691"]?["339881"]?.name == "a.pdf")
        #expect(decoded["3691"]?["339881"]?.remoteUpdatedAt == nil)

        let v215State = """
        {"syncDisabled":[3415],"ddlDone":["28134"],"skipVideos":true,"skipBig":true}
        """.data(using: .utf8)!
        let st = try JSONDecoder().decode(SyncState.self, from: v215State)
        #expect(st.syncDisabled == [3415])
        #expect(st.notifiedDdlKeys == nil)
    }

    @Test func menuMetricsFitAndWrap() {
        let short = "Lecture 1.pdf"
        #expect(MenuMetrics.fit(short) == short)
        #expect(!MenuMetrics.truncated(short))

        let long = "Very Long Lecture Title About Generative Artificial Intelligence And Machine Learning Models 2026 Final Version.pdf"
        #expect(MenuMetrics.truncated(long))
        let fitted = MenuMetrics.fit(long)
        #expect(fitted.contains("…"))
        #expect(MenuMetrics.width(fitted) <= MenuMetrics.textWidth)
        #expect(MenuMetrics.wrap(long).count >= 2)
    }
}
