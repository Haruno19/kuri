import Foundation
import KuriSandbox
import KuriStore
import Testing
@testable import KuriAgent

@Suite struct SandboxImageInstructionsTests {
    /// With Kuri's image the model is told what it has, since it can't
    /// install anything; with another image it finds out for itself.
    @Test func kurisImageIsDescribed() {
        let kuri = Instructions.workspace([], image: SandboxSettings.kuriImage)
        #expect(kuri.contains("pdftotext") && kuri.contains("pandas") && kuri.contains("nothing else can be installed"))
        let python = Instructions.workspace([], image: SandboxSettings.pythonImage)
        #expect(!python.contains("pdftotext"))
    }
}

@Suite struct HostInstructionsTests {
    @Test func theyNameTheFoldersAsTheyAre() {
        let scratch = URL(filePath: "/scratch/x")
        let folders = [ConversationFolder(path: "/Users/me/project"), ConversationFolder(path: "/Users/me/notes", readOnly: true)]
        let asking = Instructions.hostWorkspace(SandboxMounts.plan(folders: folders, scratch: scratch), mode: .host)
        #expect(asking.contains("starting in /Users/me/project. The user approves each command"))
        #expect(asking.contains("- /Users/me/notes (read-only: don't change anything in it)"))
        #expect(!asking.contains("/work"))
        let auto = Instructions.hostWorkspace(SandboxMounts.plan(folders: [], scratch: scratch), mode: .hostAuto)
        #expect(auto.contains("Commands run right away") && auto.contains("/scratch/x is a scratch folder"))
    }
}
