import Foundation

struct MailDraft:Codable,Sendable {
    var id=UUID().uuidString.lowercased()
    var accountID:String
    var from:String
    var mode:String
    var source:MailDetail?
    var to="",cc="",bcc="",subject="",body=""
    var rtf:Data?=nil
    var files:[String]=[]
    var updated=Date()
    var state="editing"
    var queuedItemID:String?=nil
    var cloudID:String?=nil
    var cloudUncertain=false
    var obsoleteCloudIDs:[String]?=nil
    var excludedForwardIDs:[String]?=nil
    var receipt=false
    var trackingEnabled:Bool?=nil
    var scheduleType:Int?=nil
    var priority:Int?=nil
    var atlasQuote: AtlasQuoteAttachment? = nil
    var atlasReplyTo: String? = nil
    var atlasReferences: String? = nil
    var managedSignature:SignatureDraftSegment?=nil
    // Optional keys preserve decoding of drafts written before the HTML composer.
    var htmlBody:String?=nil
    var htmlSignature:HTMLSignatureDraftState?=nil
}

final class DraftStore {
    let directory:URL
    init(directory:URL) {self.directory=directory.appendingPathComponent("drafts");try? FileManager.default.createDirectory(at:self.directory,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])}
    func folder(_ id:String) throws -> URL {
        guard UUID(uuidString:id) != nil,id.count==36 else{throw MailFailure.response}
        return directory.appendingPathComponent(id,isDirectory:true)
    }
    /// Reply drafts carry megabytes of quoted images, and views (sidebar counts,
    /// drafts list) ask for every draft on each redraw. Decode a draft.json only
    /// when its modification date or size changed; otherwise reuse the last value.
    private struct Stamp: Equatable { let modified: Date; let size: Int }
    private var decoded: [String: (stamp: Stamp, draft: MailDraft)] = [:]
    private let memoLock = NSLock()
    private func stamp(_ file: URL) -> Stamp? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: file.path),
              let modified = attributes[.modificationDate] as? Date,
              let size = (attributes[.size] as? NSNumber)?.intValue else { return nil }
        return Stamp(modified: modified, size: size)
    }
    func all(accounts:Set<String>) -> [MailDraft] {
        let children=(try? FileManager.default.contentsOfDirectory(at:directory,includingPropertiesForKeys:nil)) ?? []
        memoLock.lock(); defer { memoLock.unlock() }
        var seen = Set<String>()
        let values: [MailDraft] = children.compactMap {url in
            let id = url.lastPathComponent
            guard let target=try? folder(id),target.path==url.standardizedFileURL.path else{return nil}
            let file = target.appendingPathComponent("draft.json")
            guard let current = stamp(file) else { return nil }
            seen.insert(id)
            let value: MailDraft
            if let memo = decoded[id], memo.stamp == current { value = memo.draft }
            else {
                guard let data=try? Data(contentsOf:file),let fresh=try? JSONDecoder().decode(MailDraft.self,from:data) else{decoded[id]=nil;return nil}
                decoded[id] = (current, fresh); value = fresh
            }
            guard value.id==id,accounts.contains(value.accountID) else{return nil}
            return value
        }
        for id in decoded.keys where !seen.contains(id) { decoded[id] = nil }
        return values.sorted{$0.updated>$1.updated}
    }
    func save(_ value:MailDraft) throws {
        let target=try folder(value.id)
        try FileManager.default.createDirectory(at:target,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        let file=target.appendingPathComponent("draft.json"),data=try JSONEncoder().encode(value)
        try data.write(to:file,options:.atomic)
        try FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:file.path)
        memoLock.lock(); defer { memoLock.unlock() }
        if let current = stamp(file) { decoded[value.id] = (current, value) } else { decoded[value.id] = nil }
    }
    func remove(_ id:String) throws {
        let target=try folder(id)
        memoLock.lock(); decoded[id] = nil; memoLock.unlock()
        if FileManager.default.fileExists(atPath:target.path) {try FileManager.default.removeItem(at:target)}
    }
    func importFile(_ source:URL,id:String) throws -> URL {
        let size=(try source.resourceValues(forKeys:[.fileSizeKey,.isRegularFileKey]))
        guard size.isRegularFile==true,(size.fileSize ?? Int.max)<=25*1024*1024 else{throw MailFailure.response}
        let target=try folder(id).appendingPathComponent("attachments",isDirectory:true).appendingPathComponent(UUID().uuidString,isDirectory:true)
        try FileManager.default.createDirectory(at:target,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        let destination=target.appendingPathComponent(source.lastPathComponent)
        try FileManager.default.copyItem(at:source,to:destination)
        try FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:destination.path)
        return destination
    }
    func files(_ value:MailDraft) -> [URL] {
        guard let root=try? folder(value.id) else{return []}
        return value.files.compactMap {path in
            let url=URL(fileURLWithPath:path).standardizedFileURL
            guard url.path.hasPrefix(root.path+"/attachments/"),url.resolvingSymlinksInPath().path.hasPrefix(root.resolvingSymlinksInPath().path+"/attachments/") else{return nil};return url
        }
    }
}
