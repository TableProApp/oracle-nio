//===----------------------------------------------------------------------===//
//
// This source file is part of the OracleNIO open source project
//
// Copyright (c) 2026 Timo Zacherl and the OracleNIO project authors
// Licensed under Apache License v2.0
//
// See LICENSE for license information
// See CONTRIBUTORS.md for the list of OracleNIO project authors
//
// SPDX-License-Identifier: Apache-2.0
//
//===----------------------------------------------------------------------===//

import Crypto
import NIOCore
import Testing

@testable import OracleNIO

// Each case plays the server: it decrypts what the client sent with the server's own math and checks it reads the
// password back. Measured on Oracle 11.2.0.2 (logon types 0x0F, and 11.2.0.1's padded mode by leaving O5LOGON_NP out
// of the client's), 18c (0x6F) and 23ai (0xEF), on 10G, 11G and 12C verifiers.
@Suite struct O5LogonSessionKeyTests {
    private static let username = "PROBE"
    private static let password = "probe_pw"
    private static let salt: [UInt8] = [0x1A, 0x2B, 0x3C, 0x4D, 0x5E, 0x6F, 0x70, 0x81, 0x92, 0xA3]

    @Test(
        "The server's logon types decide whether session keys are padded",
        arguments: [
            (UInt8(0x08), true),  // O5LOGON only, as 11.2.0.1 and earlier
            (UInt8(0x0F), false),  // 11.2.0.2
            (UInt8(0xEF), false),  // 23ai
        ]
    )
    func logonTypesDecidePadding(logonTypes: UInt8, pads: Bool) {
        var capabilities = Capabilities()
        var serverCaps = ByteBuffer(repeating: 0, count: Constants.TNS_CCAP_MAX)
        serverCaps.setInteger(logonTypes, at: Constants.TNS_CCAP_LOGON_TYPES)
        capabilities.adjustForServerCompileCapabilities(serverCaps)
        #expect(capabilities.padsSessionKeys == pads)
    }

    @Test func paddedServerGetsAPaddedFortyByteClientKey() throws {
        let serverKey = [UInt8].random(count: 40)
        let hash = Self.passwordHash(.elevenG)
        let parameters = Self.parameters(.elevenG, encryptedServerKey: try encryptCBC(hash, serverKey))

        let verifier = try Self.generate(.elevenG, parameters, padsSessionKeys: true)

        let clientKey = try decryptCBC(hash, Array(_hexString: verifier.sessionKey))
        #expect(clientKey.count == 48)
        #expect(Array(clientKey.suffix(8)) == [UInt8](repeating: 8, count: 8))
        let comboKey = Self.md5ComboKey(.elevenG, serverKey, Array(clientKey.prefix(40)))
        #expect(verifier.comboKey == comboKey)
        #expect(try Self.decryptPassword(verifier.encodedPassword, comboKey) == Self.password)
    }

    #if canImport(CommonCrypto)
        // A 10G key is never padded: 48 bytes when both sides set O5LOGON_NP, 32 when not, and no CSK salt on 11g.
        @Test(arguments: [(48, false), (32, true)])
        func tenGVerifierWithoutACSKSaltMixesSixteenBytes(serverKeyCount: Int, padsSessionKeys: Bool) throws {
            let serverKey = [UInt8].random(count: serverKeyCount)
            let hash = Self.passwordHash(.tenG)
            let encryptedServerKey = try Array(encryptCBC(hash, serverKey).prefix(serverKeyCount))
            let parameters = Self.parameters(.tenG, encryptedServerKey: encryptedServerKey)

            let verifier = try Self.generate(.tenG, parameters, padsSessionKeys: padsSessionKeys)

            let clientKey = try decryptCBC(hash, Array(_hexString: verifier.sessionKey))
            #expect(clientKey.count == serverKeyCount)
            let comboKey = Self.md5ComboKey(.tenG, serverKey, clientKey)
            #expect(verifier.comboKey == comboKey)
            #expect(try Self.decryptPassword(verifier.encodedPassword, comboKey) == Self.password)
        }
    #endif

    // The known padding would give a cheap check of a password guess where PBKDF2 makes AUTH_PASSWORD's check costly.
    @Test func pbkdf2ExchangeNeverPadsTheClientKey() throws {
        let serverKey = [UInt8].random(count: 48)
        let hash = Self.passwordHash(.elevenG)
        let cskSalt = [UInt8].random(count: 16)
        var parameters = Self.parameters(
            .elevenG, encryptedServerKey: try Array(encryptCBC(hash, serverKey).prefix(48)))
        parameters.elements["AUTH_PBKDF2_CSK_SALT"] = .init(value: cskSalt.hexString.uppercased(), flags: 0)
        parameters.elements["AUTH_PBKDF2_SDER_COUNT"] = .init(value: "3", flags: 0)

        let verifier = try Self.generate(.elevenG, parameters, padsSessionKeys: true)

        let clientKey = try decryptCBC(hash, Array(_hexString: verifier.sessionKey))
        #expect(clientKey.count == 48)
        #expect(Array(clientKey.suffix(8)) != [UInt8](repeating: 8, count: 8))
        let mixed = Array(clientKey.prefix(24) + serverKey.prefix(24)).hexString.uppercased()
        let comboKey = try getDerivedKey(key: Array(mixed.utf8), salt: cskSalt, length: 24, iterations: 3)
        #expect(verifier.comboKey == comboKey)
        #expect(try Self.decryptPassword(verifier.encodedPassword, comboKey) == Self.password)
    }

    @Test func unpaddedServerGetsAFortyEightByteClientKey() throws {
        let serverKey = [UInt8].random(count: 48)
        let hash = Self.passwordHash(.elevenG)
        let encryptedServerKey = try Array(encryptCBC(hash, serverKey).prefix(48))
        let parameters = Self.parameters(.elevenG, encryptedServerKey: encryptedServerKey)

        let verifier = try Self.generate(.elevenG, parameters, padsSessionKeys: false)

        let clientKey = try decryptCBC(hash, Array(_hexString: verifier.sessionKey))
        #expect(clientKey.count == 48)
        let comboKey = Self.md5ComboKey(.elevenG, serverKey, clientKey)
        #expect(verifier.comboKey == comboKey)
        #expect(try Self.decryptPassword(verifier.encodedPassword, comboKey) == Self.password)
    }

    #if canImport(CommonCrypto)
        @Test func tenGVerifierOnAPBKDF2ServerDerivesASixteenByteComboKey() throws {
            let serverKey = [UInt8].random(count: 32)
            let hash = Self.passwordHash(.tenG)
            let cskSalt = [UInt8].random(count: 16)
            var parameters = Self.parameters(
                .tenG, encryptedServerKey: try Array(encryptCBC(hash, serverKey).prefix(32)))
            parameters.elements["AUTH_PBKDF2_CSK_SALT"] = .init(value: cskSalt.hexString.uppercased(), flags: 0)
            parameters.elements["AUTH_PBKDF2_SDER_COUNT"] = .init(value: "3", flags: 0)

            let verifier = try Self.generate(.tenG, parameters, padsSessionKeys: false)

            let clientKey = try decryptCBC(hash, Array(_hexString: verifier.sessionKey))
            let mixed = Array(clientKey.prefix(16) + serverKey.prefix(16)).hexString.uppercased()
            let comboKey = try getDerivedKey(key: Array(mixed.utf8), salt: cskSalt, length: 16, iterations: 3)
            #expect(verifier.comboKey == comboKey)
            #expect(try Self.decryptPassword(verifier.encodedPassword, comboKey) == Self.password)
        }
    #endif

    private static func passwordHash(_ kind: VerifierKind) -> [UInt8] {
        switch kind {
        case .tenG:
            return oracle10GHash(username: username, password: password) + [UInt8](repeating: 0, count: 8)
        default:
            var sha = Insecure.SHA1()
            sha.update(data: Array(password.utf8))
            sha.update(data: salt)
            return Array(sha.finalize()) + [0, 0, 0, 0]
        }
    }

    // A 10G verifier has no salt, so the server sends AUTH_VFR_DATA with an empty value.
    private static func parameters(
        _ kind: VerifierKind, encryptedServerKey: [UInt8]
    ) -> OracleBackendMessage.Parameter {
        let verifierData = kind == .tenG ? "" : salt.hexString.uppercased()
        let flags = kind == .tenG ? Constants.TNS_VERIFIER_TYPE_10G : Constants.TNS_VERIFIER_TYPE_11G_2
        return [
            "AUTH_SESSKEY": .init(value: encryptedServerKey.hexString.uppercased(), flags: 0),
            "AUTH_VFR_DATA": .init(value: verifierData, flags: flags),
        ]
    }

    private static func generate(
        _ kind: VerifierKind, _ parameters: OracleBackendMessage.Parameter, padsSessionKeys: Bool
    ) throws -> (sessionKey: String, encodedPassword: String, comboKey: [UInt8]) {
        let verifier = try OracleFrontendMessageEncoder.generateVerifier(
            username: username, password: password, newPassword: nil,
            parameters: parameters, kind: kind, padsSessionKeys: padsSessionKeys
        )
        return (verifier.sessionKey, verifier.encodedPassword, verifier.comboKey)
    }

    // The server mixes the key bytes from 16 on, whatever their padding: 16 of them for 10G, 24 for 11G.
    private static func md5ComboKey(_ kind: VerifierKind, _ serverKey: [UInt8], _ clientKey: [UInt8]) -> [UInt8] {
        let length = kind == .tenG ? 16 : 24
        let mixed = (16..<(16 + length)).map { serverKey[$0] ^ clientKey[$0] }
        let part1 = Array(Insecure.MD5.hash(data: Array(mixed[0..<16])))
        guard length == 24 else { return part1 }
        let part2 = Array(Insecure.MD5.hash(data: Array(mixed[16..<24])))
        return Array((part1 + part2).prefix(24))
    }

    private static func decryptPassword(_ encodedPassword: String, _ comboKey: [UInt8]) throws -> String? {
        let decrypted = try decryptCBC(comboKey, Array(_hexString: encodedPassword))
        guard let padding = decrypted.last, (1...16).contains(padding) else { return nil }
        let unpadded = decrypted.dropLast(Int(padding))
        return String(decoding: unpadded.dropFirst(16), as: UTF8.self)
    }
}
