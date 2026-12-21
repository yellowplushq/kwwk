import Foundation
import KWWKAI
import Testing
@testable import KWWKAgent

@Suite("Bash default shell resolution")
struct BashDefaultShellTests {

    @Test("resolveDefaultShellPath prefers /bin/bash, then /usr/bin/bash, then /bin/sh")
    func shellResolutionPreferenceOrder() {
        #expect(
            resolveDefaultShellPath(isExecutable: { $0 == "/bin/bash" || $0 == "/bin/sh" })
                == "/bin/bash"
        )
        #expect(
            resolveDefaultShellPath(isExecutable: { $0 == "/usr/bin/bash" || $0 == "/bin/sh" })
                == "/usr/bin/bash"
        )
        #expect(
            resolveDefaultShellPath(isExecutable: { $0 == "/bin/sh" })
                == "/bin/sh"
        )
        #expect(
            resolveDefaultShellPath(isExecutable: { _ in false })
                == "/bin/sh"
        )
    }

    #if !os(iOS)
    @Test("kwwkDefaultShellPath picks bash when executable and runs brace expansion + pipefail")
    func defaultShellRunsBashFeatures() async throws {
        let fm = FileManager.default
        let expectedBash = ["/bin/bash", "/usr/bin/bash"].first { fm.isExecutableFile(atPath: $0) }
        if let expectedBash {
            #expect(kwwkDefaultShellPath == expectedBash)
        } else {
            #expect(kwwkDefaultShellPath == "/bin/sh")
            return
        }

        let tool = createBashTool(
            cwd: fm.temporaryDirectory.path,
            options: BashToolOptions(environment: ["PATH": "/usr/bin:/bin"])
        )

        // Brace expansion (`{a,b}`) fails to expand under dash/BusyBox `/bin/sh`.
        let braceResult = try await tool.execute(
            "brace-1",
            .object(["command": .string("printf '%s\\n' {alpha,beta}")]),
            nil,
            nil
        )
        let braceText = braceResult.content.compactMap { block -> String? in
            if case .text(let t) = block { return t.text }
            return nil
        }.joined(separator: "\n")
        #expect(braceText.contains("alpha"))
        #expect(braceText.contains("beta"))
        #expect(!braceText.contains("{alpha,beta}"))

        // `pipefail` is enabled on bash so `false | true` exits non-zero.
        await #expect(throws: CodingToolError.self) {
            _ = try await tool.execute(
                "pipefail-1",
                .object(["command": .string("false | true")]),
                nil,
                nil
            )
        }
    }
    #endif
}
