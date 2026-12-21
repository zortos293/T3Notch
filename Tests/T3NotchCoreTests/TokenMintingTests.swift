import Foundation
import Testing
@testable import T3NotchCore

@Suite("TokenMinting")
struct TokenMintingTests {
    @Test func prefersTheDesktopLauncherOverPATH() {
        let cli = TokenMinting.executable(
            home: URL(filePath: "/home"), base: URL(filePath: "/custom"),
            path: "/other/bin", isExecutable: { _ in true }
        )
        #expect(cli?.path == "/custom/bin/t3")
        #expect(TokenMinting.command == "t3 auth session issue --label T3Notch --token-only --scope orchestration:read --scope orchestration:operate")
    }

    @Test func usesInstalledCLIWithoutRunningAShellOrDownloadingPackages() {
        let cli = TokenMinting.executable(
            home: URL(filePath: "/home"), base: URL(filePath: "/custom"),
            path: ".:relative:/other/bin", isExecutable: { !$0.hasPrefix("/home") && !$0.hasPrefix("/custom") }
        )
        #expect(cli?.path == "/other/bin/t3")
        #expect(TokenMinting.executable(
            home: URL(filePath: "/home"), base: URL(filePath: "/custom"),
            path: "", isExecutable: { _ in false }
        ) == nil)
    }
}
