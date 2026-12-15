import Foundation
import Testing
@testable import KWWKAI
@testable import KWWKAgent

@Suite("ReadTool Audio")
struct ReadToolAudioTests {
    @Test("ReadTool returns AudioContent for supported audio files")
    func readWavFile() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("kwwk-read-audio-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let wav = Data([
            0x52, 0x49, 0x46, 0x46, 0x24, 0x00, 0x00, 0x00,
            0x57, 0x41, 0x56, 0x45, 0x66, 0x6D, 0x74, 0x20,
        ])
        let fileURL = dir.appendingPathComponent("clip.wav")
        try wav.write(to: fileURL)

        let tool = createReadTool(cwd: dir.path)
        let result = try await tool.execute("call-1", .object(["path": .string("clip.wav")]), nil, nil)

        #expect(result.content.count == 2)
        guard case .text(let note) = result.content[0],
              case .audio(let audio) = result.content[1] else {
            Issue.record("expected text note and audio content block")
            return
        }
        #expect(note.text.contains("audio/wav"))
        #expect(audio.mimeType == "audio/wav")
        #expect(audio.data == wav.base64EncodedString())
    }
}
