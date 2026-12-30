import ArgumentParser
import Foundation

/// Password input for `crow web-password set` (CROW-815).
///
/// There is deliberately no `--password` flag: a plaintext password on the
/// command line lands in shell history and is visible to any local `ps` for the
/// lifetime of the process. The password arrives either from an interactive TTY
/// prompt (echo off, typed twice) or from stdin with `--stdin`.
///
/// The pure parts are split out from the I/O so they can be tested without a
/// terminal — see `SecretArgsTests`.
enum SecretArgs {
    /// Reject a password that would be stored but never usable.
    ///
    /// Only emptiness is checked: the server applies no strength rule either, and
    /// inventing one here would make the CLI reject passwords the web UI accepts.
    static func validatePassword(_ value: String) throws -> String {
        guard !value.isEmpty else {
            throw ValidationError("Password must not be empty.")
        }
        return value
    }

    /// Interpret one line read from stdin as a password.
    ///
    /// The line is used verbatim apart from a trailing `\r` (so a CRLF pipe
    /// doesn't silently append a carriage return to the password) — leading and
    /// trailing spaces are meaningful and are kept.
    static func passwordFromStdin(_ line: String?) throws -> String {
        guard let line else {
            throw ValidationError("No password on stdin.")
        }
        var password = line
        if password.hasSuffix("\r") { password.removeLast() }
        return try validatePassword(password)
    }

    /// Confirm a typed password against its repeat.
    static func confirmPassword(_ first: String, _ second: String) throws -> String {
        guard first == second else {
            throw ValidationError("Passwords do not match.")
        }
        return try validatePassword(first)
    }

    /// Read the password from stdin (`--stdin`) or prompt for it twice on the TTY.
    ///
    /// - Throws: `ValidationError` when stdin is empty, the two entries differ,
    ///   or no TTY is attached and `--stdin` was not passed.
    static func readPassword(useStdin: Bool) throws -> String {
        if useStdin {
            return try passwordFromStdin(readLine(strippingNewline: true))
        }
        guard isatty(STDIN_FILENO) == 1 else {
            throw ValidationError(
                "No terminal attached — pipe the password and pass --stdin, e.g. "
                    + "`printf '%s' \"$PW\" | crow web-password set --stdin`.")
        }
        let first = try promptSecret("New web password: ")
        let second = try promptSecret("Confirm password: ")
        return try confirmPassword(first, second)
    }

    /// Ask once for a secret, not showing it: a webhook's address or a header.
    static func prompted(_ prompt: String) throws -> String {
        guard isatty(STDIN_FILENO) == 1 else {
            throw ValidationError("No terminal attached: pipe the input and pass --stdin.")
        }
        let value = try promptSecret(prompt).trimmingCharacters(in: .whitespaces)
        guard !value.isEmpty else { throw ValidationError("Nothing was entered.") }
        return value
    }

    /// Prompt on the terminal with echo disabled.
    ///
    /// Not `getpass`: on macOS it keeps 128 characters and silently drops the
    /// rest. Nor a normal line read, where the terminal itself stops at about
    /// 1,024 (`MAX_CANON`). A token or a signed address can be longer than both,
    /// so this reads key by key and has no limit.
    ///
    /// Ctrl-C is read as a key, so the terminal is always put back.
    static func promptSecret(
        _ prompt: String, input: Int32 = STDIN_FILENO, output: Int32 = STDERR_FILENO
    ) throws -> String {
        var saved = termios()
        guard tcgetattr(input, &saved) == 0 else {
            throw ValidationError("Could not read from the terminal.")
        }
        var quiet = saved
        quiet.c_lflag &= ~tcflag_t(ECHO | ICANON | ISIG | IEXTEN)
        withUnsafeMutableBytes(of: &quiet.c_cc) {
            $0[Int(VMIN)] = 1
            $0[Int(VTIME)] = 0
        }
        guard tcsetattr(input, TCSAFLUSH, &quiet) == 0 else {
            throw ValidationError("Could not hide what is typed on the terminal.")
        }
        // Flushing drops the rest of a pasted block, or the shell would run it.
        defer {
            _ = tcsetattr(input, TCSAFLUSH, &saved)
            write("\n", to: output)
        }
        write(prompt, to: output)

        var line = SecretLine()
        while true {
            var byte: UInt8 = 0
            let count = read(input, &byte, 1)
            if count < 0, errno == EINTR { continue }
            guard count == 1 else { throw ValidationError("The terminal closed before Enter was pressed.") }
            switch line.take(byte) {
            case .more: continue
            case .cancelled: throw ExitCode(130)
            case .done:
                guard let value = String(bytes: line.bytes, encoding: .utf8) else {
                    throw ValidationError("What was entered isn't valid text.")
                }
                return value
            }
        }
    }

    private static func write(_ text: String, to descriptor: Int32) {
        FileHandle(fileDescriptor: descriptor, closeOnDealloc: false).write(Data(text.utf8))
    }
}

/// The line being typed at a hidden prompt, with the editing keys a terminal
/// gives a normal one.
struct SecretLine {
    enum Step: Equatable { case more, done, cancelled }

    private(set) var bytes: [UInt8] = []

    mutating func take(_ byte: UInt8) -> Step {
        switch byte {
        case 0x0A, 0x0D, 0x04: return .done  // Enter, Ctrl-D
        case 0x03, 0x1C: return .cancelled  // Ctrl-C, Ctrl-\
        case 0x15: bytes = []  // Ctrl-U
        case 0x08, 0x7F:  // Backspace: a whole character, not one byte of it
            while let last = bytes.popLast(), last & 0xC0 == 0x80 {}
        case 0x00: break
        default: bytes.append(byte)
        }
        return .more
    }
}
