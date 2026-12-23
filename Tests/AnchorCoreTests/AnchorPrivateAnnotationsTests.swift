#if !os(watchOS)
import Foundation
import SwiftData
import Testing
@testable import AnchorCore

@Suite("Private-only hosted Anchor annotations")
@MainActor
struct AnchorPrivateAnnotationsTests {
    @Test func concurrentPrivateEditionsRetainedAndSafeHostedFieldsAreNeverRewritten() throws {
        let source = try AnchorStore.makeContainer(kind: .inMemory)
        let target = try AnchorStore.makeContainer(kind: .inMemory)
        let project = Project(name: "Source title", notes: "Private first edition")
        let copied = Project(id: project.id, name: "Hosted renamed title", notes: "")
        source.mainContext.insert(project)
        target.mainContext.insert(copied)
        try source.mainContext.save()
        try target.mainContext.save()
        let a = AnchorPrivateAnnotations(container: source)
        let b = AnchorPrivateAnnotations(container: target)
        let first = try a.captureEdits(now: Date(timeIntervalSince1970: 1_000_000))
        #expect(first.count == 1)
        try b.retain(first)
        try b.applyLatest()
        let bContext = ModelContext(target)
        let bProject = try #require(bContext.fetch(FetchDescriptor<Project>()).first)
        #expect(bProject.notes == "Private first edition")
        #expect(bProject.name == "Hosted renamed title")
        project.notes = "Private Mac edition"
        try source.mainContext.save()
        bProject.notes = "Private iPhone edition"
        try bContext.save()
        let left = try a.captureEdits(now: Date(timeIntervalSince1970: 1_000_001))
        let right = try b.captureEdits(now: Date(timeIntervalSince1970: 1_000_002))
        try a.retain(right)
        try b.retain(left)
        try a.applyLatest()
        try b.applyLatest()
        #expect(try a.revisions().count == 3)
        #expect(try b.revisions().count == 3)
        #expect(try ModelContext(source).fetch(FetchDescriptor<Project>()).first?.notes == "Private iPhone edition")
        #expect(try ModelContext(target).fetch(FetchDescriptor<Project>()).first?.name == "Hosted renamed title")
        let sourceRows = try AnchorHostedProjection(
            container: source, storeURL: URL(filePath: "/unused-synthetic-anchor")
        ).snapshot()
        #expect(!sourceRows.contains { $0.payload?.contains("Private") == true })
        #expect(try a.captureEdits(now: Date(timeIntervalSince1970: 1_000_003)).count == 3)
    }
}
#endif
