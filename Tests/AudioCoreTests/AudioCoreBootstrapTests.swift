import AudioCore
import Testing

@Test func audioCoreBootstrapMetadata() {
    #expect(AudioCoreInfo.version == "1.1.1")
    #expect(AudioCoreInfo.projectName == "Sonook")
    #expect(AudioCoreInfo.chineseName == "听澜")
    #expect(AudioCoreInfo.currentSchemaVersion == 1)
}
