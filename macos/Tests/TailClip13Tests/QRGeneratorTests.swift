import Testing
@testable import TailClip13

@Suite
struct QRGeneratorTests {
    @Test
    func matrixImageAndTerminalQR() {
        let payload = "tailclip13://pair?host=100.64.0.1&port=9913&token=\(String(repeating: "a", count: 64))&name=MacBook"

        let grid = QRGenerator.matrix(for: payload)
        #expect(grid != nil)
        #expect((grid?.count ?? 0) > 20)
        #expect(grid?.count == grid?.first?.count)

        let image = QRGenerator.nsImage(for: payload, scale: 6)
        #expect(image != nil)
        #expect((image?.size.width ?? 0) > 100)

        let terminal = QRGenerator.terminalQR(for: payload, quietZone: 2)
        #expect(!terminal.isEmpty)
        #expect(terminal.contains("█") || terminal.contains("▀") || terminal.contains("▄"))
    }
}
