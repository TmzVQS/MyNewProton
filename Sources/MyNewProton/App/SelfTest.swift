import AppKit
import FileProvider
import CryptoKit
import Foundation

/// End-to-end check against the real account, run with `MyNewProton --selftest`.
/// Everything happens inside a new folder "MyNewProton – autotest …" at the root of the
/// Drive, deleted permanently at the end. Prints only step names (no file names of the user).
@MainActor
enum SelfTest {
    static var requested: Bool { CommandLine.arguments.contains("--selftest") }
    private static var failures = 0
    static var started = false

    static func run() async {
        guard let drive = AppModel.shared.drive else { finish(); return }
        let model = AppModel.shared
        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent("mnp-selftest-\(UUID().uuidString.prefix(6))")
        try? fm.createDirectory(at: work, withIntermediateDirectories: true)
        var testFolder: DriveItem?

        do {
            let folder = try await drive.createFolder(named: "MyNewProton – autotest \(Int(Date().timeIntervalSince1970))",
                                                      in: drive.rootFolder.id)
            testFolder = folder
            check("création de dossier", true)
            if CommandLine.arguments.contains("finder") {
                // The Finder test uses its own folder, created through the Finder.
                try? await drive.trash([folder])
                try? await drive.deletePermanently([folder])
                testFolder = nil
                try await finderTest(drive: drive)
            } else if CommandLine.arguments.contains("sync") {
                try await syncTest(drive: drive, parent: folder, work: work)
            } else {

            // Upload: a random 3 MB file, a text file and an image.
            let big = work.appendingPathComponent("gros.bin")
            var bytes = [UInt8](repeating: 0, count: 3 * 1024 * 1024 + 123)
            _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
            try Data(bytes).write(to: big)
            let text = work.appendingPathComponent("note.txt")
            try Data("première version\n".utf8).write(to: text)
            let image = work.appendingPathComponent("image.png")
            try makePNG().write(to: image)
            model.transfers.upload(urls: [big, text, image], to: folder.id)
            let uploaded = await wait(seconds: 120) {
                let list = (try? await drive.children(of: folder.id)) ?? []
                return list.count == 3 ? list : nil
            }
            check("téléversement de 3 fichiers", uploaded != nil)
            guard let uploaded else { throw DriveFailure(message: "upload") }
            let remoteBig = uploaded.first { $0.name == "gros.bin" }
            check("taille conservée", remoteBig?.size == Int64(bytes.count))
            let remoteImage = uploaded.first { $0.name == "image.png" }
            check("vignette générée et envoyée", remoteImage?.hasThumbnail == true)
            if let remoteImage {
                let thumbs = await drive.thumbnails(for: [remoteImage])
                check("vignette téléchargée et déchiffrée", thumbs[remoteImage.id].flatMap { NSImage(data: $0) } != nil)
            }

            // Rename + move.
            guard let note = uploaded.first(where: { $0.name == "note.txt" }) else { throw DriveFailure(message: "note") }
            try await drive.rename(note, to: "note renommée.txt")
            let sub = try await drive.createFolder(named: "sous-dossier", in: folder.id)
            let renamed = try await drive.children(of: folder.id).first { $0.name == "note renommée.txt" }
            check("renommage", renamed != nil)
            if let renamed {
                try await drive.move([renamed], to: sub.id)
                let inSub = try await drive.children(of: sub.id)
                check("déplacement", inSub.contains { $0.name == "note renommée.txt" })
            }

            // Download and compare.
            if let remoteBig {
                let target = work.appendingPathComponent("retour", isDirectory: true)
                try fm.createDirectory(at: target, withIntermediateDirectories: true)
                model.transfers.download([remoteBig], to: target)
                let downloaded = await wait(seconds: 120) { () -> Data? in
                    let url = target.appendingPathComponent("gros.bin")
                    guard let data = try? Data(contentsOf: url), data.count == bytes.count else { return nil }
                    return data
                }
                check("téléchargement identique octet pour octet",
                      downloaded.map { SHA256.hash(data: $0) == SHA256.hash(data: Data(bytes)) } ?? false)
            }

            // New revision.
            if let moved = try await drive.children(of: sub.id).first {
                let updated = work.appendingPathComponent("note-v2.txt")
                try Data("deuxième version, plus longue\n".utf8).write(to: updated)
                model.transfers.enqueue(Transfer(direction: .upload, name: moved.name, size: 0, localPath: updated.path,
                                                 remoteId: sub.id, revisionId: moved.revisionId))
                let newRevision = await wait(seconds: 60) { () -> DriveItem? in
                    guard let item = try? await drive.item(moved.id), item.revisionId != moved.revisionId else { return nil }
                    return item
                }
                check("nouvelle version d'un fichier", newRevision != nil)
            }

            // Trash and restore.
            if let remoteBig {
                try await drive.trash([remoteBig])
                let inTrash = try await drive.trashItems().contains { $0.id == remoteBig.id }
                check("mise à la corbeille", inTrash)
                try await drive.restore([remoteBig])
                let back = try await drive.children(of: folder.id).contains { $0.id == remoteBig.id }
                check("restauration", back)
            }

            // Sync, two-way.
            try await syncTest(drive: drive, parent: folder, work: work)
            }
        } catch {
            check("scénario sans erreur (\(error.localizedDescription))", false)
        }

        // Cleanup: the test folder goes to the trash, then is deleted for good.
        if let testFolder {
            try? await drive.trash([testFolder])
            try? await drive.deletePermanently([testFolder])
            let gone = !((try? await drive.children(of: drive.rootFolder.id)) ?? []).contains { $0.id == testFolder.id }
            check("nettoyage du dossier de test", gone)
        }
        AppModel.shared.transfers.clearFinished()
        try? fm.removeItem(at: work)
        finish()
    }

    private static func syncTest(drive: DriveService, parent: DriveItem, work: URL) async throws {
        let model = AppModel.shared
        let fm = FileManager.default
        let remote = try await drive.createFolder(named: "synchro", in: parent.id)
        let local = work.appendingPathComponent("synchro-mac", isDirectory: true)
        try fm.createDirectory(at: local, withIntermediateDirectories: true)
        try Data("depuis le Mac\n".utf8).write(to: local.appendingPathComponent("a.txt"))
        try fm.createDirectory(at: local.appendingPathComponent("dossier"), withIntermediateDirectories: true)
        try Data("dans un sous-dossier\n".utf8).write(to: local.appendingPathComponent("dossier/b.txt"))

        model.sync.add(localURL: local, remote: remote, mode: .twoWay)
        guard let pair = model.sync.pairs.last else { throw DriveFailure(message: "pair") }
        defer { model.sync.remove(pair.id) }

        let up = await wait(seconds: 90) { () -> Bool? in
            let top = (try? await drive.children(of: remote.id)) ?? []
            guard top.contains(where: { $0.name == "a.txt" }), let dir = top.first(where: { $0.name == "dossier" }) else { return nil }
            return ((try? await drive.children(of: dir.id)) ?? []).contains { $0.name == "b.txt" } ? true : nil
        }
        check("synchro : Mac → Drive (fichier + sous-dossier)", up == true)

        // A file added on the Drive comes down.
        let remoteFile = work.appendingPathComponent("c.txt")
        try Data("depuis le Drive\n".utf8).write(to: remoteFile)
        model.transfers.enqueue(Transfer(direction: .upload, name: "c.txt", size: 0, localPath: remoteFile.path, remoteId: remote.id))
        _ = await wait(seconds: 60) { ((try? await drive.children(of: remote.id)) ?? []).contains { $0.name == "c.txt" } ? true : nil }
        model.sync.remoteChanged(folders: [remote.id])
        let down = await wait(seconds: 60) { () -> Bool? in
            (try? String(contentsOf: local.appendingPathComponent("c.txt"), encoding: .utf8)) == "depuis le Drive\n" ? true : nil
        }
        check("synchro : Drive → Mac", down == true)

        // Local edit goes up as a new revision.
        try await Task.sleep(nanoseconds: 2_000_000_000)
        try Data("depuis le Mac, modifié\n".utf8).write(to: local.appendingPathComponent("a.txt"))
        let edited = await wait(seconds: 60) { () -> Bool? in
            guard let item = ((try? await drive.children(of: remote.id)) ?? []).first(where: { $0.name == "a.txt" }) else { return nil }
            return item.size == Int64("depuis le Mac, modifié\n".utf8.count) ? true : nil
        }
        check("synchro : modification locale envoyée", edited == true)

        // Local deletion goes to the Drive trash.
        try fm.removeItem(at: local.appendingPathComponent("c.txt"))
        let deleted = await wait(seconds: 60) { () -> Bool? in
            ((try? await drive.children(of: remote.id)) ?? []).contains { $0.name == "c.txt" } ? nil : true
        }
        check("synchro : suppression locale → corbeille du Drive", deleted == true)

        // Conflict: both sides change b.txt.
        let dirItem = try await drive.children(of: remote.id).first { $0.name == "dossier" }
        if let dirItem, let remoteB = try await drive.children(of: dirItem.id).first(where: { $0.name == "b.txt" }) {
            model.sync.setEnabled(pair.id, false)
            try Data("version Mac du conflit\n".utf8).write(to: local.appendingPathComponent("dossier/b.txt"))
            let other = work.appendingPathComponent("b-remote.txt")
            try Data("version Drive du conflit, différente\n".utf8).write(to: other)
            model.transfers.enqueue(Transfer(direction: .upload, name: "b.txt", size: 0, localPath: other.path,
                                             remoteId: dirItem.id, revisionId: remoteB.revisionId))
            _ = await wait(seconds: 60) { () -> Bool? in
                guard let item = try? await drive.item(remoteB.id) else { return nil }
                return item.revisionId != remoteB.revisionId ? true : nil
            }
            model.sync.setEnabled(pair.id, true)
            let resolved = await wait(seconds: 90) { () -> Bool? in
                let names = (try? fm.contentsOfDirectory(atPath: local.appendingPathComponent("dossier").path)) ?? []
                let driveVersion = try? String(contentsOf: local.appendingPathComponent("dossier/b.txt"), encoding: .utf8)
                return names.contains(where: { $0.contains("conflit Mac") }) && driveVersion == "version Drive du conflit, différente\n" ? true : nil
            }
            check("synchro : conflit → les deux versions gardées", resolved == true)
        }
    }

    // MARK: Finder

    /// Removes leftovers of earlier test runs (Drive and its trash), by their test-only names.
    private static func purgeTestLeftovers(drive: DriveService) async {
        let isTest: (DriveItem) -> Bool = { $0.name.hasPrefix("MyNewProton – test Finder") || $0.name.hasPrefix("MyNewProton – autotest") }
        let live = ((try? await drive.children(of: drive.rootFolder.id)) ?? []).filter(isTest)
        if !live.isEmpty { try? await drive.trash(live) }
        let trashed = ((try? await drive.trashItems()) ?? []).filter(isTest)
        if !trashed.isEmpty { try? await drive.deletePermanently(trashed) }
        print("  (restes de tests purgés : \(live.count) actifs, \(trashed.count) en corbeille)")
    }

    private static func finderTest(drive: DriveService) async throws {
        let finder = FinderIntegration.shared
        await purgeTestLeftovers(drive: drive)
        let fm = FileManager.default
        // The test runs locked, so the app closed the location: open it for the test.
        try? await Task.sleep(nanoseconds: 3_000_000_000)
        await finder.openLocation()
        let on = await wait(seconds: 60) { () -> Bool? in
            finder.state == .on && NSFileProviderManager(for: FinderLink.domain) != nil ? true : nil
        }
        check("Finder : extension prête", on == true)
        guard on == true, let manager = NSFileProviderManager(for: FinderLink.domain) else { return }
        let root: URL? = await withCheckedContinuation { done in
            manager.getUserVisibleURL(for: .rootContainer) { url, _ in done.resume(returning: url) }
        }
        guard let root else { check("Finder : dossier visible", false); return }
        let name = "MyNewProton – test Finder \(Int(Date().timeIntervalSince1970))"
        let local = root.appendingPathComponent(name, isDirectory: true)
        var remoteFolder: DriveItem?
        defer {
            Task { @MainActor in
                if let remoteFolder {
                    try? await drive.trash([remoteFolder])
                    try? await drive.deletePermanently([remoteFolder])
                }
            }
        }

        try fm.createDirectory(at: local, withIntermediateDirectories: false)
        var bytes = [UInt8](repeating: 0, count: 1_500_000)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        try Data(bytes).write(to: local.appendingPathComponent("a.bin"))
        try Data("note\n".utf8).write(to: local.appendingPathComponent("note.txt"))

        remoteFolder = await wait(seconds: 120) { () -> DriveItem? in
            ((try? await drive.children(of: drive.rootFolder.id)) ?? []).first { $0.name == name && $0.isFolder }
        }
        check("Finder → Drive : dossier créé", remoteFolder != nil)
        guard let remoteFolder else { return }
        let uploaded = await wait(seconds: 120) { () -> Bool? in
            let list = (try? await drive.children(of: remoteFolder.id)) ?? []
            return list.contains { $0.name == "a.bin" && $0.size == Int64(bytes.count) } && list.contains { $0.name == "note.txt" } ? true : nil
        }
        check("Finder → Drive : fichiers envoyés", uploaded == true)

        // Free the local copy, then read it again: it comes back from the Drive.
        try? await Task.sleep(nanoseconds: 3_000_000_000)
        do {
            try await manager.evictItem(identifier: NSFileProviderItemIdentifier(
                ((try await drive.children(of: remoteFolder.id)).first { $0.name == "a.bin" })?.id ?? ""))
        } catch {
            check("Finder : libération de la copie locale (\(error.localizedDescription))", false)
        }
        let back = try? Data(contentsOf: local.appendingPathComponent("a.bin"))
        check("Finder : relecture depuis le Drive identique", back.map { SHA256.hash(data: $0) == SHA256.hash(data: Data(bytes)) } ?? false)

        try fm.moveItem(at: local.appendingPathComponent("note.txt"), to: local.appendingPathComponent("note renommée.txt"))
        let renamed = await wait(seconds: 60) { () -> Bool? in
            ((try? await drive.children(of: remoteFolder.id)) ?? []).contains { $0.name == "note renommée.txt" } ? true : nil
        }
        check("Finder → Drive : renommage", renamed == true)

        let extra = fm.temporaryDirectory.appendingPathComponent("c.txt")
        try Data("depuis le Drive\n".utf8).write(to: extra)
        _ = try await drive.uploadFile(at: extra, name: "c.txt", to: remoteFolder.id, replacing: nil)
        try? fm.removeItem(at: extra)
        let arrived = await wait(seconds: 90) { () -> Bool? in
            finder.remoteChanged()
            return (try? String(contentsOf: local.appendingPathComponent("c.txt"), encoding: .utf8)) == "depuis le Drive\n" ? true : nil
        }
        check("Drive → Finder : nouveau fichier visible", arrived == true)

        // Locked app: the location leaves the Finder with its local copies, then comes back.
        await FinderIntegration.closeLocation()
        let hidden = await wait(seconds: 30) { fm.fileExists(atPath: local.path) ? nil : true }
        check("Verrouillage : dossier et fichiers retirés du disque", hidden == true)
        await finder.openLocation()
        let reopened = await wait(seconds: 90) { () -> Bool? in
            (try? String(contentsOf: local.appendingPathComponent("c.txt"), encoding: .utf8)) == "depuis le Drive\n" ? true : nil
        }
        check("Déverrouillage : fichiers de nouveau accessibles", reopened == true)

        try fm.removeItem(at: local.appendingPathComponent("a.bin"))
        let trashed = await wait(seconds: 60) { () -> Bool? in
            ((try? await drive.children(of: remoteFolder.id)) ?? []).contains { $0.name == "a.bin" } ? nil : true
        }
        check("Finder → Drive : suppression vers la corbeille", trashed == true)
        if let item = ((try? await drive.trashItems()) ?? []).first(where: { $0.name == "a.bin" && $0.size == Int64(bytes.count) }) {
            try? await drive.deletePermanently([item])
        }
        // As a user would: to the Drive's trash first (the folder leaves the Finder), emptied later.
        try? await drive.trash([remoteFolder])
        let gone = await wait(seconds: 90) { () -> Bool? in
            finder.remoteChanged()
            return fm.fileExists(atPath: local.path) ? nil : true
        }
        try? await drive.deletePermanently([remoteFolder])
        check("Finder : dossier de test retiré", gone == true)
    }

    // MARK: Helpers

    private static func check(_ name: String, _ ok: Bool) {
        if !ok { failures += 1 }
        print(ok ? "✓ \(name)" : "✗ \(name)")
        fflush(stdout)
    }

    private static func wait<T>(seconds: Double, _ probe: () async -> T?) async -> T? {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if let value = await probe() { return value }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
        }
        return nil
    }

    private static func makePNG() -> Data {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 600, pixelsHigh: 400, bitsPerSample: 8, samplesPerPixel: 4,
                                   hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor.systemPurple.setFill()
        NSRect(x: 0, y: 0, width: 600, height: 400).fill()
        NSColor.white.setFill()
        NSBezierPath(ovalIn: NSRect(x: 200, y: 100, width: 200, height: 200)).fill()
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .png, properties: [:])!
    }

    private static func finish() {
        print(failures == 0 ? "AUTOTEST OK" : "AUTOTEST : \(failures) échec(s)")
        fflush(stdout)
        exit(failures == 0 ? 0 : 1)
    }
}
