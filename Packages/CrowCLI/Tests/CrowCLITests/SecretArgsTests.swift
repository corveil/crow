import ArgumentParser
import Foundation
import Testing

@testable import CrowCLILib

@Test func passwordFromStdinUsesTheLineVerbatim() throws {
    #expect(try SecretArgs.passwordFromStdin("hunter2") == "hunter2")
    // Spaces are legal password characters — trimming would change the secret.
    #expect(try SecretArgs.passwordFromStdin("  spaced  ") == "  spaced  ")
}

@Test func passwordFromStdinStripsTrailingCarriageReturn() throws {
    // A CRLF pipe must not silently append \r to the stored password.
    #expect(try SecretArgs.passwordFromStdin("hunter2\r") == "hunter2")
}

@Test func passwordFromStdinRejectsEmptyAndAbsentInput() {
    #expect(throws: (any Error).self) { _ = try SecretArgs.passwordFromStdin("") }
    #expect(throws: (any Error).self) { _ = try SecretArgs.passwordFromStdin("\r") }
    // nil = EOF with nothing piped in.
    #expect(throws: (any Error).self) { _ = try SecretArgs.passwordFromStdin(nil) }
}

@Test func confirmPasswordRequiresAMatch() throws {
    #expect(try SecretArgs.confirmPassword("hunter2", "hunter2") == "hunter2")
    #expect(throws: (any Error).self) {
        _ = try SecretArgs.confirmPassword("hunter2", "hunter3")
    }
    #expect(throws: (any Error).self) { _ = try SecretArgs.confirmPassword("", "") }
}

@Test func validatePasswordRejectsOnlyEmptiness() throws {
    // No strength rule on purpose: the server has none either, so inventing one
    // here would reject passwords the web UI accepts.
    #expect(try SecretArgs.validatePassword("a") == "a")
    #expect(try SecretArgs.validatePassword(" ") == " ")
    #expect(throws: (any Error).self) { _ = try SecretArgs.validatePassword("") }
}

@Test func aHiddenLineHasTheUsualEditingKeys() {
    func typed(_ text: String) -> (line: SecretLine, last: SecretLine.Step) {
        var line = SecretLine(), last = SecretLine.Step.more
        for byte in text.utf8 where last == .more { last = line.take(byte) }
        return (line, last)
    }
    #expect(typed("ab\u{7F}c\r").line.bytes == Array("ac".utf8))
    #expect(typed("aé\u{7F}\n").line.bytes == Array("a".utf8), "é is two bytes and one key")
    #expect(typed("wrong\u{15}right\n").line.bytes == Array("right".utf8))
    #expect(typed("a\n").last == .done)
    #expect(typed("a\u{03}").last == .cancelled)
}

/// Types at a real terminal. `getpass` kept 128 characters of this, and a
/// terminal's own line editing about 1,024.
@Test(arguments: [129, 5000]) func aLongSecretIsReadWhole(length: Int) async throws {
    var main: Int32 = -1, terminal: Int32 = -1
    try #require(openpty(&main, &terminal, nil, nil, nil) == 0)
    defer { close(main); close(terminal) }
    var before = termios()
    tcgetattr(terminal, &before)
    let secret = String((0..<length).map { Character(UnicodeScalar(UInt8(97 + $0 % 26))) })
    let writer = main
    let shown = Pipe()
    Thread.detachNewThread {
        // Wait for the prompt: what is typed before it is dropped.
        _ = shown.fileHandleForReading.availableData
        FileHandle(fileDescriptor: writer, closeOnDealloc: false).write(Data((secret + "\r").utf8))
    }
    let read = try SecretArgs.promptSecret(
        "Address: ", input: terminal, output: shown.fileHandleForWriting.fileDescriptor)
    #expect(read == secret)
    var after = termios()
    tcgetattr(terminal, &after)
    #expect(after.c_lflag == before.c_lflag, "the terminal is put back")
}
