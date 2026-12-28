//
//  EncryptedVolumeMountTests.swift
//  TimeMachineEjectorTests
//
//  Verifies unlocking and mounting of encrypted APFS volumes with explicitly injected
//  `diskutil` and keychain mocks. Never touches real disks or the real keychain.
//

import Foundation
import os
import Security
import XCTest
@testable import TimeMachineEjector

final class EncryptedVolumeMountTests: XCTestCase {
    private static let uuid = "321747EB-A237-41A1-9454-741905ECC5D6"
    private static let volumeName = "DATA"
    private static let lockedError = "This is an encrypted and locked APFS Volume; use \"diskutil apfs unlockVolume\""

    // MARK: - Unencrypted volume

    func testUnencryptedVolumeUsesPlainMountOnly() async {
        let uuid = Self.uuid
        let mock = CommandMock()
        let keychain = KeychainMock()
        mock.add(.init(match: { $0 == "/usr/sbin/diskutil" && $1 == ["mount", uuid] }) { _ in
            Self.result(0, output: "Mounted disk5s2")
        })

        let succeeded = await Disk.mount(uuid, runner: CommandRunner(executor: mock), keychain: keychain)

        XCTAssertTrue(succeeded)
        XCTAssertEqual(mock.invocations, [Invocation(executable: "/usr/sbin/diskutil", arguments: ["mount", uuid], stdin: nil)])
        XCTAssertTrue(keychain.lookups.isEmpty)
    }

    // MARK: - Encrypted + locked with raw binary passphrase (including NUL)

    func testEncryptedLockedRawPassphraseUnlocksViaStdin() async {
        let uuid = Self.uuid
        // Synthetic test value (not a real passphrase): 12 bytes including NUL bytes.
        let expectedStdin = Data([0x01, 0x00, 0x02, 0x00, 0x33, 0x00, 0x44, 0x00, 0x55, 0x00, 0x66, 0x00])
        let mock = CommandMock()
        let keychain = KeychainMock()
        let recorder = LogRecorder()
        keychain.setValue(expectedStdin, for: uuid)

        addMountFailure(to: mock, uuid: uuid)
        addLockedInfo(to: mock, uuid: uuid, oneShot: true)
        mock.add(.init(match: { $0 == "/usr/sbin/diskutil" && $1 == ["apfs", "unlockVolume", uuid, "-stdinpassphrase"] }) { stdin in
            XCTAssertEqual(stdin, expectedStdin)
            return Self.result(0, output: "Unlocked and mounted APFS Volume")
        })
        addMountedInfo(to: mock, uuid: uuid, oneShot: true)

        let succeeded = await AppLogger.withSink({ recorder.record($0) }) {
            await Disk.mount(uuid, runner: CommandRunner(executor: mock), keychain: keychain)
        }

        XCTAssertTrue(succeeded)
        XCTAssertEqual(mock.invocations.map(\.arguments), [
            ["mount", uuid],
            ["info", "-plist", uuid],
            ["apfs", "unlockVolume", uuid, "-stdinpassphrase"],
            ["info", "-plist", uuid],
        ])
        XCTAssertEqual(keychain.lookups, [uuid])
        XCTAssertEqual(mock.invocations[2].stdin, expectedStdin)
        XCTAssertEqual(mock.invocations[2].stdin?.count, 12)
        let logs = recorder.messages.joined(separator: "\n")
        XCTAssertFalse(logs.contains("01000200"), "Passphrase bytes must never appear in logs")
        XCTAssertTrue(logs.contains("Unlocked and mounted encrypted volume"))
    }

    // MARK: - Printable passphrases that happen to look like hex

    func testPrintableHexLikePassphrasesAreSentVerbatim() async throws {
        // Regression for wata's review: `security -w` emits printable passwords as-is,
        // so hex-looking passwords must never be hex-decoded.
        for literal in ["12345678", "deadbeef", "cafeBABE"] {
            let uuid = Self.uuid
            let expectedStdin = Data(literal.utf8)
            let mock = CommandMock()
            let keychain = KeychainMock()
            keychain.setValue(expectedStdin, for: uuid)

            addMountFailure(to: mock, uuid: uuid)
            addLockedInfo(to: mock, uuid: uuid, oneShot: true)
            mock.add(.init(match: { $0 == "/usr/sbin/diskutil" && $1 == ["apfs", "unlockVolume", uuid, "-stdinpassphrase"] }) { _ in
                Self.result(0, output: "Unlocked and mounted APFS Volume")
            })
            addMountedInfo(to: mock, uuid: uuid, oneShot: true)

            let succeeded = await Disk.mount(uuid, runner: CommandRunner(executor: mock), keychain: keychain)

            XCTAssertTrue(succeeded, "Failed for literal \(literal)")
            let stdin = try XCTUnwrap(mock.invocations.first { $0.arguments.contains("unlockVolume") }?.stdin)
            XCTAssertEqual(stdin, expectedStdin, "Literal \(literal) must not be hex-decoded")
            XCTAssertNotEqual(stdin, Data([0x12, 0x34, 0x56, 0x78]))
        }
    }

    // MARK: - Missing keychain entry

    func testMissingKeychainEntryFailsAndLogsNoSecrets() async {
        let uuid = Self.uuid
        let mock = CommandMock()
        let keychain = KeychainMock()
        let recorder = LogRecorder()

        addMountFailure(to: mock, uuid: uuid)
        addLockedInfo(to: mock, uuid: uuid)
        keychain.setValue(nil, for: uuid)

        let succeeded = await AppLogger.withSink({ recorder.record($0) }) {
            await Disk.mount(uuid, runner: CommandRunner(executor: mock), keychain: keychain)
        }

        XCTAssertFalse(succeeded)
        XCTAssertFalse(mock.invocations.contains { $0.arguments.contains("unlockVolume") })
        XCTAssertFalse(mock.invocations.contains { $0.executable == "/usr/bin/security" })
        let logs = recorder.messages.joined(separator: "\n")
        XCTAssertTrue(logs.contains("No keychain passphrase for encrypted volume \(uuid)"))
        XCTAssertFalse(logs.contains("sensitive-keychain-diagnostic"))
    }

    // MARK: - Unlock failure

    func testUnlockFailureReturnsFalseAndLogsStatusOnly() async {
        let uuid = Self.uuid
        let passphrase = Data("synthetic-unlock-failure-pass".utf8)
        let mock = CommandMock()
        let keychain = KeychainMock()
        let recorder = LogRecorder()
        keychain.setValue(passphrase, for: uuid)

        addMountFailure(to: mock, uuid: uuid)
        addLockedInfo(to: mock, uuid: uuid, oneShot: true)
        mock.add(.init(match: { $0 == "/usr/sbin/diskutil" && $1 == ["apfs", "unlockVolume", uuid, "-stdinpassphrase"] }) { _ in
            Self.result(1, errorOutput: "Passphrase incorrect or user does not exist")
        })

        let succeeded = await AppLogger.withSink({ recorder.record($0) }) {
            await Disk.mount(uuid, runner: CommandRunner(executor: mock), keychain: keychain)
        }

        XCTAssertFalse(succeeded)
        let logs = recorder.messages.joined(separator: "\n")
        XCTAssertTrue(logs.contains("(1)"))
        XCTAssertTrue(logs.contains("Passphrase incorrect or user does not exist"))
        XCTAssertFalse(logs.contains("synthetic-unlock-failure-pass"))
    }

    // MARK: - Real process stdin pipe

    func testProcessCommandExecutorWritesBinaryStdinWithoutTruncation() async {
        let expected = Data([0x01, 0x00, 0x02, 0x00, 0x33, 0x00, 0x44, 0x00, 0x55, 0x00, 0x66, 0x00])
        let result = await ProcessCommandExecutor().run(executable: "/bin/cat", arguments: [], stdin: expected)
        XCTAssertEqual(result?.exitStatus, 0)
        XCTAssertEqual(result?.output, expected)
    }

    func testProcessCommandExecutorDoesNotDieFromSigpipeWhenChildExitsEarly() async {
        // The child exits without reading stdin, while more than a pipe buffer of data is written.
        // Without F_SETNOSIGPIPE the test host would be killed by SIGPIPE (exit 141) here.
        let largeStdin = Data(repeating: 0x41, count: 1024 * 1024)
        let result = await ProcessCommandExecutor().run(
            executable: "/bin/sh",
            arguments: ["-c", "exit 0"],
            stdin: largeStdin
        )
        XCTAssertNotNil(result)
        XCTAssertEqual(result?.exitStatus, 0)
        // Confirm the test host is still alive and able to run another process.
        let followUp = await ProcessCommandExecutor().run(executable: "/bin/cat", arguments: [], stdin: Data("ok".utf8))
        XCTAssertEqual(followUp?.exitStatus, 0)
        XCTAssertEqual(followUp?.output, Data("ok".utf8))
    }

    // MARK: - SecItemCopyMatching query

    func testSystemKeychainReaderQueriesByVolumeUUIDAndReturnsRawData() {
        let query = SystemKeychainReader.query(forVolumeUUID: Self.uuid)
        XCTAssertEqual(query[kSecClass as String] as? String, kSecClassGenericPassword as String)
        XCTAssertEqual(query[kSecAttrService as String] as? String, Self.uuid)
        XCTAssertEqual(query[kSecAttrAccount as String] as? String, Self.uuid)
        XCTAssertEqual(query[kSecReturnData as String] as? Bool, true)
        XCTAssertEqual(query[kSecMatchLimit as String] as? String, kSecMatchLimitOne as String)
        XCTAssertNil(query[kSecAttrLabel as String])
    }

    func testVolumeNameIsNotUsedForKeychainLookup() async {
        let uuid = Self.uuid
        let passphrase = Data("plain-text-passphrase".utf8)
        let mock = CommandMock()
        let keychain = KeychainMock()
        keychain.setValue(passphrase, for: uuid)

        addMountFailure(to: mock, uuid: uuid)
        addLockedInfo(to: mock, uuid: uuid, oneShot: true)
        mock.add(.init(match: { $0 == "/usr/sbin/diskutil" && $1 == ["apfs", "unlockVolume", uuid, "-stdinpassphrase"] }) { _ in
            Self.result(0, output: "Unlocked and mounted APFS Volume")
        })
        addMountedInfo(to: mock, uuid: uuid, oneShot: true)

        let succeeded = await Disk.mount(uuid, runner: CommandRunner(executor: mock), keychain: keychain)

        XCTAssertTrue(succeeded)
        XCTAssertEqual(keychain.lookups, [uuid])
        XCTAssertFalse(mock.invocations.contains { $0.executable == "/usr/bin/security" })
        XCTAssertFalse(mock.invocations.flatMap(\.arguments).contains(Self.volumeName))
    }

    // MARK: - Additional coverage: non-encrypted volume, mount point check, encryption state

    func testPlainMountFailureDoesNotConsultKeychain() async {
        let uuid = Self.uuid
        let mock = CommandMock()
        let keychain = KeychainMock()
        addMountFailure(to: mock, uuid: uuid)
        mock.add(.init(match: { $0 == "/usr/sbin/diskutil" && $1 == ["info", "-plist", uuid] }) { _ in
            Self.result(0, output: Self.infoPlist(locked: false, mountPoint: "", uuid: uuid))
        })

        let succeeded = await Disk.mount(uuid, runner: CommandRunner(executor: mock), keychain: keychain)

        XCTAssertFalse(succeeded)
        XCTAssertEqual(mock.invocations.map(\.arguments), [
            ["mount", uuid],
            ["info", "-plist", uuid],
        ])
        XCTAssertTrue(keychain.lookups.isEmpty)
    }

    func testUnlockSucceedsButEmptyMountPointReturnsFalse() async {
        let uuid = Self.uuid
        let mock = CommandMock()
        let keychain = KeychainMock()
        let recorder = LogRecorder()
        keychain.setValue(Data("synthetic-passphrase".utf8), for: uuid)

        addMountFailure(to: mock, uuid: uuid)
        addLockedInfo(to: mock, uuid: uuid, oneShot: true)
        mock.add(.init(match: { $0 == "/usr/sbin/diskutil" && $1 == ["apfs", "unlockVolume", uuid, "-stdinpassphrase"] }) { _ in
            Self.result(0, output: "Unlocked APFS Volume")
        })
        addLockedInfo(to: mock, uuid: uuid, oneShot: true)

        let succeeded = await AppLogger.withSink({ recorder.record($0) }) {
            await Disk.mount(uuid, runner: CommandRunner(executor: mock), keychain: keychain)
        }

        XCTAssertFalse(succeeded)
        let logs = recorder.messages.joined(separator: "\n")
        XCTAssertTrue(logs.contains("has no mount point"))
        XCTAssertFalse(logs.contains("synthetic-passphrase"))
    }

    func testIsEncryptedLockedWithFileVaultOnlyPlist() {
        let uuid = Self.uuid
        let fileVaultOnly = Self.plist("""
            <key>ParentWholeDisk</key><string>disk5</string>
            <key>VolumeUUID</key><string>\(uuid)</string>
            <key>VolumeName</key><string>\(Self.volumeName)</string>
            <key>MountPoint</key><string></string>
            <key>FileVault</key><true/>
            <key>Locked</key><true/>
            """)
        let info = Disk.parseInfo(fileVaultOnly)
        XCTAssertNil(info?.encryption)
        XCTAssertEqual(info?.fileVault, true)
        XCTAssertEqual(info?.locked, true)
        XCTAssertTrue(info?.isEncryptedLocked == true)
        XCTAssertFalse(info?.isMounted == true)

        let encryptionOnly = Self.plist("""
            <key>ParentWholeDisk</key><string>disk5</string>
            <key>VolumeUUID</key><string>\(uuid)</string>
            <key>MountPoint</key><string></string>
            <key>Encryption</key><true/>
            <key>Locked</key><true/>
            """)
        XCTAssertTrue(Disk.parseInfo(encryptionOnly)?.isEncryptedLocked == true)

        let unencryptedLocked = Self.plist("""
            <key>ParentWholeDisk</key><string>disk5</string>
            <key>VolumeUUID</key><string>\(uuid)</string>
            <key>MountPoint</key><string></string>
            <key>FileVault</key><false/>
            <key>Encryption</key><false/>
            <key>Locked</key><true/>
            """)
        XCTAssertFalse(Disk.parseInfo(unencryptedLocked)?.isEncryptedLocked == true)
    }

    // MARK: - Helpers

    private func addMountFailure(to mock: CommandMock, uuid: String) {
        mock.add(.init(match: { $0 == "/usr/sbin/diskutil" && $1 == ["mount", uuid] }) { _ in
            Self.result(1, errorOutput: Self.lockedError)
        })
    }

    private func addLockedInfo(to mock: CommandMock, uuid: String, oneShot: Bool = false) {
        mock.add(.init(match: { $0 == "/usr/sbin/diskutil" && $1 == ["info", "-plist", uuid] }) { _ in
            Self.result(0, output: Self.infoPlist(locked: true, mountPoint: "", uuid: uuid))
        }, oneShot: oneShot)
    }

    private func addMountedInfo(to mock: CommandMock, uuid: String, oneShot: Bool = false) {
        mock.add(.init(match: { $0 == "/usr/sbin/diskutil" && $1 == ["info", "-plist", uuid] }) { _ in
            Self.result(0, output: Self.infoPlist(locked: false, mountPoint: "/Volumes/DATA", uuid: uuid))
        }, oneShot: oneShot)
    }

    private static func result(_ exitStatus: Int32, output: String = "", errorOutput: String = "") -> CommandResult {
        CommandResult(exitStatus: exitStatus, output: Data(output.utf8), errorOutput: errorOutput)
    }

    private static func result(_ exitStatus: Int32, output: Data, errorOutput: String = "") -> CommandResult {
        CommandResult(exitStatus: exitStatus, output: output, errorOutput: errorOutput)
    }

    private static func infoPlist(locked: Bool, mountPoint: String, uuid: String) -> Data {
        plist("""
            <key>ParentWholeDisk</key><string>disk5</string>
            <key>VolumeUUID</key><string>\(uuid)</string>
            <key>VolumeName</key><string>\(Self.volumeName)</string>
            <key>MountPoint</key><string>\(mountPoint)</string>
            <key>FileVault</key><\(locked ? "true" : "false")/>
            <key>Encryption</key><\(locked ? "true" : "false")/>
            <key>Locked</key><\(locked ? "true" : "false")/>
            <key>APFSPhysicalStores</key>
            <array><dict><key>APFSPhysicalStore</key><string>disk4s2</string></dict></array>
            """)
    }

    private static func plist(_ body: String) -> Data {
        Data("""
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
            <plist version="1.0"><dict>\(body)</dict></plist>
            """.utf8)
    }
}

private struct Invocation: Equatable, Sendable {
    let executable: String
    let arguments: [String]
    let stdin: Data?
}

private final class LogRecorder: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: [String]())

    func record(_ message: String) {
        lock.withLock { $0.append(message) }
    }

    var messages: [String] {
        lock.withLock { $0 }
    }
}

private final class KeychainMock: KeychainReading, @unchecked Sendable {
    private let values = OSAllocatedUnfairLock<[String: Data]>(initialState: [:])
    private let recordedLookups = OSAllocatedUnfairLock<[String]>(initialState: [])

    func setValue(_ value: Data?, for volumeUUID: String) {
        values.withLock { store in
            if let value {
                store[volumeUUID] = value
            } else {
                store.removeValue(forKey: volumeUUID)
            }
        }
    }

    func passphrase(for volumeUUID: String) async -> Data? {
        recordedLookups.withLock { $0.append(volumeUUID) }
        return values.withLock { $0[volumeUUID] }
    }

    var lookups: [String] {
        recordedLookups.withLock { $0 }
    }
}

private final class CommandMock: CommandExecuting, @unchecked Sendable {
    struct Response {
        let match: @Sendable (String, [String]) -> Bool
        let handle: @Sendable (Data?) -> CommandResult?
        let oneShot: Bool

        init(
            match: @escaping @Sendable (String, [String]) -> Bool,
            handle: @escaping @Sendable (Data?) -> CommandResult?,
            oneShot: Bool = false
        ) {
            self.match = match
            self.handle = handle
            self.oneShot = oneShot
        }
    }

    private let lock = OSAllocatedUnfairLock(initialState: (responses: [Response](), calls: [Invocation]()))

    func add(_ response: Response, oneShot: Bool = false) {
        let response = oneShot ? Response(match: response.match, handle: response.handle, oneShot: true) : response
        lock.withLock { $0.responses.append(response) }
    }

    func run(executable: String, arguments: [String], stdin: Data?) async -> CommandResult? {
        let response = lock.withLock { state -> Response? in
            state.calls.append(Invocation(executable: executable, arguments: arguments, stdin: stdin))
            guard let index = state.responses.firstIndex(where: { $0.match(executable, arguments) }) else {
                return nil
            }
            let matched = state.responses[index]
            if matched.oneShot {
                state.responses.remove(at: index)
            }
            return matched
        }
        guard let response else {
            return CommandResult(exitStatus: 99, output: Data(), errorOutput: "unexpected command: \(executable) \(arguments)")
        }
        return response.handle(stdin)
    }

    var invocations: [Invocation] {
        lock.withLock { $0.calls }
    }
}
