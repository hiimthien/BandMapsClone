import Foundation
import CoreBluetooth
import CryptoKit
import CommonCrypto
import Security

/// Constants for Xiaomi Smart Band 9 / 10 BLE V2/V3 protocol (Service FE95, RX 005E, TX 005F)
enum XiaomiBLEConstants {
    static let xiaomiServiceUUID = CBUUID(string: "0000FE95-0000-1000-8000-00805F9B34FB")
    static let wearableServiceUUID = CBUUID(string: "00003802-0000-1000-8000-00805F9B34FB")

    /// Xiaomi Band 9 / 10 BLE V2/V3 characteristics
    static let charVersionInfoUUID = CBUUID(string: "00000050-0000-1000-8000-00805F9B34FB")
    static let charV2NotifyUUID = CBUUID(string: "0000005E-0000-1000-8000-00805F9B34FB")
    static let charV2WriteUUID = CBUUID(string: "0000005F-0000-1000-8000-00805F9B34FB")

    /// Legacy Band 8 characteristics
    static let charNotifyProtoUUID = CBUUID(string: "00000051-0000-1000-8000-00805F9B34FB")
    static let charWriteProtoUUID = CBUUID(string: "00000052-0000-1000-8000-00805F9B34FB")
    static let charMassDataUUID = CBUUID(string: "00000053-0000-1000-8000-00805F9B34FB")
}

// MARK: - BLE V2/V3 Transport Framing (0xA5 0xA5 + CRC-16/ARC)

enum XiaomiFrame {
    static let kindNack: UInt8 = 0
    static let kindAck: UInt8 = 1
    static let kindSessionConfig: UInt8 = 2
    static let kindData: UInt8 = 3

    struct Packet {
        let kind: UInt8
        let seq: UInt8
        let payload: Data
    }

    /// START_SESSION_REQUEST aligned with official iOS MIWBLETransmissionV2 (proven on Band 10 BLE V3 03 00 41):
    /// opcode 1, version 01.00.00, max frame 0xFC00, TX window 4 (BLE safe — Band 10 BLE ignores txWin=32!), timeout 6000ms (0x1770)
    static let startSessionPayload = Data([
        0x01,
        0x01, 0x03, 0x00, 0x01, 0x00, 0x00,
        0x02, 0x02, 0x00, 0x00, 0xFC,
        0x03, 0x02, 0x00, 0x04, 0x00,
        0x04, 0x02, 0x00, 0x70, 0x17
    ])

    static func crc16arc(_ data: Data) -> UInt16 {
        var crc: UInt16 = 0
        for byte in data {
            crc ^= UInt16(byte)
            for _ in 0..<8 {
                crc = (crc & 1) != 0 ? (crc >> 1) ^ 0xA001 : (crc >> 1)
            }
        }
        return crc
    }

    static func encode(kind: UInt8, seq: UInt8, payload: Data) -> Data {
        let len = UInt16(payload.count)
        let crc = crc16arc(payload)
        var out = Data([0xA5, 0xA5, kind & 0x0F, seq])
        out.append(contentsOf: [
            UInt8(len & 0xFF), UInt8(len >> 8),
            UInt8(crc & 0xFF), UInt8(crc >> 8)
        ])
        out.append(payload)
        return out
    }

    static func drain(_ buffer: inout [UInt8]) -> [Packet] {
        var packets: [Packet] = []
        while buffer.count >= 2 {
            guard buffer[0] == 0xA5, buffer[1] == 0xA5 else {
                if let next = buffer.dropFirst().firstIndex(of: 0xA5) {
                    buffer.removeFirst(next)
                } else {
                    buffer.removeAll()
                }
                continue
            }
            guard buffer.count >= 3 else { break }
            guard (buffer[2] & 0x0F) <= kindData else {
                buffer.removeFirst()
                continue
            }
            guard buffer.count >= 8 else { break }
            let len = Int(buffer[4]) | (Int(buffer[5]) << 8)
            guard buffer.count >= 8 + len else { break }
            let crc = UInt16(buffer[6]) | (UInt16(buffer[7]) << 8)
            let payload = Data(buffer[8..<(8 + len)])
            let kind = buffer[2] & 0x0F
            let seq = buffer[3]
            buffer.removeFirst(8 + len)
            if crc16arc(payload) == crc {
                packets.append(Packet(kind: kind, seq: seq, payload: payload))
            }
        }
        return packets
    }
}

// MARK: - Xiaomi Wearable Crypto (HKDF-SHA256, HMAC-SHA256, AES-128-CCM, AES-128-CTR)

enum XiaomiCrypto {
    static func hmacSHA256(key: Data, _ data: Data) -> Data {
        let code = HMAC<SHA256>.authenticationCode(for: data, using: SymmetricKey(data: key))
        return Data(code)
    }

    static func sessionKeyMaterial(authKey: Data, phoneNonce: Data, watchNonce: Data) -> Data {
        let okm = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: authKey),
            salt: phoneNonce + watchNonce,
            info: Data("miwear-auth".utf8),
            outputByteCount: 64
        )
        return okm.withUnsafeBytes { Data($0) }
    }

    private static func aesECBBlock(key: Data, _ block: Data) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: 16)
        var moved = 0
        _ = key.withUnsafeBytes { k in
            block.withUnsafeBytes { b in
                CCCrypt(
                    CCOperation(kCCEncrypt),
                    CCAlgorithm(kCCAlgorithmAES),
                    CCOptions(kCCOptionECBMode),
                    k.baseAddress, key.count,
                    nil,
                    b.baseAddress, 16,
                    &out, 16,
                    &moved
                )
            }
        }
        return out
    }

    /// RFC 3610 AES-128-CCM (12-byte nonce, 4-byte tag) used for CompanionDevice in Auth Confirm (1/27)
    static func ccmEncrypt(key: Data, nonce: Data, plaintext: Data) -> Data {
        let p = [UInt8](plaintext)
        let tagLen = 4
        let lenSize = 3

        func counterBlock(_ counter: Int) -> Data {
            Data([UInt8(lenSize - 1)]) + nonce + Data([
                UInt8((counter >> 16) & 0xFF),
                UInt8((counter >> 8) & 0xFF),
                UInt8(counter & 0xFF)
            ])
        }

        var b0 = Data([UInt8(((tagLen - 2) / 2) << 3 | (lenSize - 1))]) + nonce
        b0.append(contentsOf: [
            UInt8((p.count >> 16) & 0xFF),
            UInt8((p.count >> 8) & 0xFF),
            UInt8(p.count & 0xFF)
        ])
        var mac = aesECBBlock(key: key, b0)
        for start in stride(from: 0, to: p.count, by: 16) {
            var block = mac
            for j in 0..<min(16, p.count - start) {
                block[j] ^= p[start + j]
            }
            mac = aesECBBlock(key: key, Data(block))
        }
        let s0 = aesECBBlock(key: key, counterBlock(0))
        let tag = (0..<tagLen).map { mac[$0] ^ s0[$0] }

        var cipher = Data(capacity: p.count + tagLen)
        for (n, start) in stride(from: 0, to: p.count, by: 16).enumerated() {
            let ks = aesECBBlock(key: key, counterBlock(n + 1))
            for j in 0..<min(16, p.count - start) {
                cipher.append(p[start + j] ^ ks[j])
            }
        }
        cipher.append(contentsOf: tag)
        return cipher
    }

    /// AES-128-CTR (Big-Endian counter, key reused as IV, reset per message) — Xiaomi BLE V2/V3 channel cipher
    static func ctr(key: Data, _ input: Data) -> Data {
        var cryptor: CCCryptorRef?
        let created = key.withUnsafeBytes { k in
            CCCryptorCreateWithMode(
                CCOperation(kCCEncrypt),
                CCMode(kCCModeCTR),
                CCAlgorithm(kCCAlgorithmAES),
                CCPadding(ccNoPadding),
                k.baseAddress,
                k.baseAddress,
                key.count,
                nil, 0, 0,
                CCModeOptions(kCCModeOptionCTR_BE),
                &cryptor
            )
        }
        guard created == kCCSuccess, let cryptor else { return input }
        defer { CCCryptorRelease(cryptor) }

        var out = [UInt8](repeating: 0, count: input.count)
        var moved = 0
        _ = input.withUnsafeBytes { i in
            CCCryptorUpdate(cryptor, i.baseAddress, input.count, &out, out.count, &moved)
        }
        return Data(out)
    }
}

// MARK: - Xiaomi Smart Band 10 BLE V2/V3 Session Protocol

final class XiaomiBLEProtocol {
    struct SessionKeys {
        let decryptionKey: Data
        let encryptionKey: Data
        let decryptionNonce: Data
        let encryptionNonce: Data
    }

    struct InstalledQuickApp {
        let packageName: String
        let fingerprint: Data
        let versionCode: Int
        let appName: String
    }

    struct RpkPrepareReply {
        let status: Int
        let sliceLength: Int?
    }

    struct RpkInstallResult {
        let code: Int
        let packageName: String
    }

    struct DataUploadAck {
        let md5: Data?
        let errno: Int
        let resumePosition: Int
        let chunkSize: Int?
    }

    private(set) var phoneNonce = Data()
    private(set) var sessionKeys: SessionKeys?
    private(set) var isAuthenticated = false
    private(set) var txSeq: UInt8 = 0
    var targetAppFingerprint: Data?

    func resetSession() {
        phoneNonce = Data()
        sessionKeys = nil
        isAuthenticated = false
        txSeq = 0
        targetAppFingerprint = nil
    }

    func buildSessionConfigFrame() -> Data {
        txSeq = 0
        return XiaomiFrame.encode(
            kind: XiaomiFrame.kindSessionConfig,
            seq: 0,
            payload: XiaomiFrame.startSessionPayload
        )
    }

    func buildAckFrame(for seq: UInt8) -> Data {
        XiaomiFrame.encode(kind: XiaomiFrame.kindAck, seq: seq, payload: Data())
    }

    /// Encodes a protobuf WearPacket into an 0xA5 0xA5 Data frame (channel 1, opcode 1 plain / 2 AES-CTR)
    func encodeCommandFrame(_ protobuf: Data, encrypted: Bool) -> Data {
        encodeCommandFrameWithSeq(protobuf, encrypted: encrypted).frame
    }

    /// Encodes a protobuf WearPacket and returns both the assigned L1 `seq` and raw frame bytes for ACK tracking
    func encodeCommandFrameWithSeq(_ protobuf: Data, encrypted: Bool) -> (seq: UInt8, frame: Data) {
        var body = protobuf
        if encrypted, let keys = sessionKeys {
            body = XiaomiCrypto.ctr(key: keys.encryptionKey, protobuf)
        }
        let payload = Data([0x01, encrypted ? 0x02 : 0x01]) + body
        let seq = txSeq
        let frame = XiaomiFrame.encode(kind: XiaomiFrame.kindData, seq: seq, payload: payload)
        txSeq &+= 1
        return (seq, frame)
    }

    /// Encodes a Channel 2 (bulk file upload, plaintext opcode=1) L1 DATA frame for direct `.rpk` BLE installation
    func encodeBulkDataFrameWithSeq(_ partBytes: Data) -> (seq: UInt8, frame: Data) {
        let payload = Data([0x02, 0x01]) + partBytes
        let seq = txSeq
        let frame = XiaomiFrame.encode(kind: XiaomiFrame.kindData, seq: seq, payload: payload)
        txSeq &+= 1
        return (seq, frame)
    }

    /// Decodes an incoming Data frame on channel 1, decrypting with AES-128-CTR when opcode == 2
    func decodeCommandPayload(from packet: XiaomiFrame.Packet) -> Data? {
        guard packet.payload.count >= 2 else { return nil }
        let channel = packet.payload[0] & 0x0F
        let opcode = packet.payload[1]
        guard channel == 1 else { return nil }
        var body = Data(packet.payload.dropFirst(2))
        if opcode == 2 {
            guard let keys = sessionKeys else { return nil }
            body = XiaomiCrypto.ctr(key: keys.decryptionKey, body)
        }
        return body
    }

    // MARK: - Auth Step 1: WearPacket{type:1, id:26, account(3).appVerify(30){nonce(1), appDeviceID(2)?}}

    func buildAuthNonceCommand(phoneId: String) -> Data {
        var bytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, 16, &bytes)
        phoneNonce = Data(bytes)

        var cmd = ProtobufWriter()
        cmd.writeVarint(fieldNumber: 1, value: 1) // ACCOUNT
        cmd.writeVarint(fieldNumber: 2, value: 26) // NONCE
        cmd.writeSubmessage(fieldNumber: 3) { account in
            account.writeSubmessage(fieldNumber: 30) { verify in
                verify.writeBytes(fieldNumber: 1, bytes: phoneNonce)
                if !phoneId.isEmpty {
                    verify.writeString(fieldNumber: 2, string: phoneId)
                }
            }
        }
        return cmd.data
    }

    // MARK: - Auth Step 2: Verify Watch HMAC & Build Confirm Command (type:1, id:27)

    enum AuthConfirmResult {
        case success(confirmCommand: Data)
        case wrongAuthKey
        case bandHeldByMiFitness
    }

    func handleWatchVerify(commandBody: Data, authKey: Data, deviceName: String) -> AuthConfirmResult {
        let root = ProtobufReader.parse(commandBody)
        guard let accountBytes = root.first(where: { $0.fieldNumber == 3 })?.bytesValue else {
            return .bandHeldByMiFitness
        }
        let accountFields = ProtobufReader.parse(accountBytes)
        guard let verifyBytes = accountFields.first(where: { $0.fieldNumber == 31 })?.bytesValue else {
            return .bandHeldByMiFitness
        }
        let verifyFields = ProtobufReader.parse(verifyBytes)
        guard let watchNonce = verifyFields.first(where: { $0.fieldNumber == 1 })?.bytesValue,
              let watchHmac = verifyFields.first(where: { $0.fieldNumber == 2 })?.bytesValue else {
            return .bandHeldByMiFitness
        }

        let okm = [UInt8](XiaomiCrypto.sessionKeyMaterial(authKey: authKey, phoneNonce: phoneNonce, watchNonce: watchNonce))
        let keys = SessionKeys(
            decryptionKey: Data(okm[0..<16]),
            encryptionKey: Data(okm[16..<32]),
            decryptionNonce: Data(okm[32..<36]),
            encryptionNonce: Data(okm[36..<40])
        )

        let expectedWatchHmac = XiaomiCrypto.hmacSHA256(key: keys.decryptionKey, watchNonce + phoneNonce)
        guard expectedWatchHmac == watchHmac else {
            return .wrongAuthKey
        }

        sessionKeys = keys

        // Crucial: On iOS BLE, Mi Band 10 MUST receive device_type = 1 (iOS) — matching OronBox (`TargetPlatform.iOS ? IOS : ANDROID`)!
        // Sending device_type = 0 (Android) over iOS BLE makes Band 10 immediately disconnect BLE after 1/27 to wait for Android SPP!
        var companion = ProtobufWriter()
        companion.writeVarint(fieldNumber: 1, value: 1) // 1 = iOS (keeps BLE V2/V3 session alive on iPhone)
        companion.writeString(fieldNumber: 3, string: deviceName.isEmpty ? "BandMaps" : deviceName)
        companion.writeVarint(fieldNumber: 4, value: 0xFFFF_FFFF)

        let ccmNonce = keys.encryptionNonce + Data(count: 8)
        let encryptedCompanion = XiaomiCrypto.ccmEncrypt(
            key: keys.encryptionKey,
            nonce: ccmNonce,
            plaintext: companion.data
        )
        let phoneHmac = XiaomiCrypto.hmacSHA256(key: keys.encryptionKey, phoneNonce + watchNonce)

        var cmd = ProtobufWriter()
        cmd.writeVarint(fieldNumber: 1, value: 1)  // ACCOUNT
        cmd.writeVarint(fieldNumber: 2, value: 27) // AUTH CONFIRM
        cmd.writeSubmessage(fieldNumber: 3) { account in
            account.writeSubmessage(fieldNumber: 32) { confirm in
                confirm.writeBytes(fieldNumber: 1, bytes: phoneHmac)
                confirm.writeBytes(fieldNumber: 2, bytes: encryptedCompanion)
            }
        }
        return .success(confirmCommand: cmd.data)
    }

    func markAuthenticated() {
        isAuthenticated = true
    }

    /// Parses `1/27` (`account(3).deviceConfirm(33){ok(1), cap1(2), cap2(3), cap3(4)}`) for capability diagnostics
    static func parseAuthConfirmSummary(from commandBody: Data) -> String {
        let root = ProtobufReader.parse(commandBody)
        guard let accBytes = root.first(where: { $0.fieldNumber == 3 })?.bytesValue else { return "no-account" }
        let acc = ProtobufReader.parse(accBytes)
        guard let confBytes = acc.first(where: { $0.fieldNumber == 33 })?.bytesValue else { return "no-confirm" }
        let fields = ProtobufReader.parse(confBytes)
        let ok = fields.first(where: { $0.fieldNumber == 1 })?.varintValue ?? 0
        let c1 = fields.first(where: { $0.fieldNumber == 2 })?.varintValue ?? 0
        let c2 = fields.first(where: { $0.fieldNumber == 3 })?.varintValue ?? 0
        return String(format: "ok=%llu cap1=0x%llX cap2=0x%llX", ok, c1, c2)
    }

    // MARK: - ThirdpartyApp (Vela QuickApp .rpk) Commands (WearPacket.Type = 20, payload field = 22)

    /// 20/0: GET_INSTALLED_LIST — retrieves installed `.rpk` apps & their exact `fingerprint` bytes
    func buildGetInstalledAppsCommand() -> Data {
        var cmd = ProtobufWriter()
        cmd.writeVarint(fieldNumber: 1, value: 20) // THIRDPARTY_APP
        cmd.writeVarint(fieldNumber: 2, value: 0)  // GET_INSTALLED_LIST
        return cmd.data
    }

    /// Parses 20/0 reply (`thirdparty_app(22).app_item_list(1).list(1)[]`)
    static func parseInstalledApps(from commandBody: Data) -> [InstalledQuickApp] {
        let root = ProtobufReader.parse(commandBody)
        guard let tpBytes = root.first(where: { $0.fieldNumber == 22 })?.bytesValue else { return [] }
        let tpFields = ProtobufReader.parse(tpBytes)
        guard let listBytes = tpFields.first(where: { $0.fieldNumber == 1 })?.bytesValue else { return [] }
        let listFields = ProtobufReader.parse(listBytes)

        var apps: [InstalledQuickApp] = []
        for entry in listFields where entry.fieldNumber == 1 {
            guard let itemBytes = entry.bytesValue else { continue }
            let fields = ProtobufReader.parse(itemBytes)
            guard let pkgData = fields.first(where: { $0.fieldNumber == 1 })?.bytesValue,
                  let pkg = String(data: pkgData, encoding: .utf8),
                  let fp = fields.first(where: { $0.fieldNumber == 2 })?.bytesValue else {
                continue
            }
            let versionCode = Int(fields.first(where: { $0.fieldNumber == 3 })?.varintValue ?? 0)
            let appName = fields.first(where: { $0.fieldNumber == 5 })?.bytesValue
                .flatMap { String(data: $0, encoding: .utf8) } ?? pkg
            apps.append(InstalledQuickApp(packageName: pkg, fingerprint: fp, versionCode: versionCode, appName: appName))
        }
        return apps
    }

    // MARK: - Direct BLE RPK Installation (20/1 Prepare -> 22/0 Upload Handshake -> Channel 2 Bulk Parts -> 20/2 Result)

    static let uploadTypeQuickApp: UInt64 = 64

    /// 20/1: INSTALL_PREPARE — announces `.rpk` package, versionCode & byte size before Channel 2 bulk upload
    func buildPrepareRpkInstallCommand(packageName: String, versionCode: Int, size: Int) -> Data {
        var cmd = ProtobufWriter()
        cmd.writeVarint(fieldNumber: 1, value: 20) // THIRDPARTY_APP
        cmd.writeVarint(fieldNumber: 2, value: 1)  // INSTALL_PREPARE
        cmd.writeSubmessage(fieldNumber: 22) { tp in
            tp.writeSubmessage(fieldNumber: 2) { start in
                start.writeString(fieldNumber: 1, string: packageName)
                start.writeVarint(fieldNumber: 2, value: UInt64(max(1, versionCode)))
                start.writeVarint(fieldNumber: 3, value: UInt64(max(0, size)))
            }
        }
        return cmd.data
    }

    /// Parses 20/1 reply (`thirdparty_app(22).install_reply(3){status(1), slice_length(2)}`)
    static func parseRpkPrepareReply(from commandBody: Data) -> RpkPrepareReply? {
        let root = ProtobufReader.parse(commandBody)
        guard let tpBytes = root.first(where: { $0.fieldNumber == 22 })?.bytesValue else { return nil }
        let tpFields = ProtobufReader.parse(tpBytes)
        guard let replyBytes = tpFields.first(where: { $0.fieldNumber == 3 })?.bytesValue else { return nil }
        let fields = ProtobufReader.parse(replyBytes)
        let status = Int(Int64(bitPattern: fields.first(where: { $0.fieldNumber == 1 })?.varintValue ?? 0))
        let slice = fields.first(where: { $0.fieldNumber == 2 })?.varintValue.map { Int($0) }
        return RpkPrepareReply(status: status, sliceLength: (slice ?? 0) > 8 ? slice : nil)
    }

    /// Parses 20/2 unsolicited install result (`thirdparty_app(22).install_result(4){code(1), package(2), app(3)}`)
    static func parseRpkInstallResult(from commandBody: Data) -> RpkInstallResult? {
        let root = ProtobufReader.parse(commandBody)
        guard let tpBytes = root.first(where: { $0.fieldNumber == 22 })?.bytesValue else { return nil }
        let tpFields = ProtobufReader.parse(tpBytes)
        guard let resBytes = tpFields.first(where: { $0.fieldNumber == 4 })?.bytesValue else { return nil }
        let fields = ProtobufReader.parse(resBytes)
        let code = Int(Int64(bitPattern: fields.first(where: { $0.fieldNumber == 1 })?.varintValue ?? 0))
        var pkg = fields.first(where: { $0.fieldNumber == 2 })?.bytesValue.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        if pkg.isEmpty, let appBytes = fields.first(where: { $0.fieldNumber == 3 })?.bytesValue {
            let appFields = ProtobufReader.parse(appBytes)
            pkg = appFields.first(where: { $0.fieldNumber == 1 })?.bytesValue.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        }
        return RpkInstallResult(code: code, packageName: pkg)
    }

    /// 22/0: DataUpload request (`Command{1: 22, 2: 0, 24: {1: {1: uploadType, 2: md5, 3: size}}}`)
    func buildDataUploadRequestCommand(uploadType: UInt64 = uploadTypeQuickApp, data: Data) -> Data {
        let md5 = Data(Insecure.MD5.hash(data: data))
        var cmd = ProtobufWriter()
        cmd.writeVarint(fieldNumber: 1, value: 22) // DATA_UPLOAD
        cmd.writeVarint(fieldNumber: 2, value: 0)  // REQUEST
        cmd.writeSubmessage(fieldNumber: 24) { up in
            up.writeSubmessage(fieldNumber: 1) { req in
                req.writeVarint(fieldNumber: 1, value: uploadType)
                req.writeBytes(fieldNumber: 2, bytes: md5)
                req.writeVarint(fieldNumber: 3, value: UInt64(data.count))
            }
        }
        return cmd.data
    }

    /// Parses 22/0 ack (`data_upload(24).ack(2){md5(1), errno(2), resume(4), chunk_size(5)}`)
    static func parseDataUploadAck(from commandBody: Data) -> DataUploadAck? {
        let root = ProtobufReader.parse(commandBody)
        guard let upBytes = root.first(where: { $0.fieldNumber == 24 })?.bytesValue else { return nil }
        let upFields = ProtobufReader.parse(upBytes)
        guard let ackBytes = upFields.first(where: { $0.fieldNumber == 2 })?.bytesValue else { return nil }
        let fields = ProtobufReader.parse(ackBytes)
        let md5 = fields.first(where: { $0.fieldNumber == 1 })?.bytesValue
        let errno = Int(Int64(bitPattern: fields.first(where: { $0.fieldNumber == 2 })?.varintValue ?? 0))
        let resume = Int(fields.first(where: { $0.fieldNumber == 4 })?.varintValue ?? 0)
        let chunk = fields.first(where: { $0.fieldNumber == 5 })?.varintValue.map { Int($0) }
        return DataUploadAck(md5: md5, errno: errno, resumePosition: resume, chunkSize: (chunk ?? 0) > 8 ? chunk : nil)
    }

    /// Builds Channel 2 bulk upload parts matching OronBox / Band 10 BLE V2 firmware exactly:
    /// Blob = `0x00 | type | md5(fullFile)[16] | remainingLength u32 LE | data[resume...] | IEEE CRC32 u32 LE`
    /// Each L2 packet = `0x02 | 0x01 | totalParts u16 LE | partIndex(1..N) u16 LE | fragment`
    /// Total L2 packet size <= `sliceLength` => `fragmentMaxLen = sliceLength - 6`!
    static func buildDataUploadParts(
        uploadType: UInt8 = 64,
        data: Data,
        resumePosition: Int = 0,
        sliceLength: Int = 244,
        headerOverhead: Int = 6
    ) -> [Data] {
        let md5 = Data(Insecure.MD5.hash(data: data))
        let safeResume = max(0, min(resumePosition, data.count))
        let remainingLength = data.count - safeResume
        var body = Data(capacity: 22 + remainingLength)
        body.append(0x00)
        body.append(uploadType)
        body.append(md5)
        var remLenLE = UInt32(remainingLength).littleEndian
        body.append(Data(bytes: &remLenLE, count: 4))
        if safeResume < data.count {
            body.append(data.subdata(in: safeResume..<data.count))
        }

        var crcLE = ieeeCRC32(body).littleEndian
        var blob = Data(capacity: body.count + 4)
        blob.append(body)
        blob.append(Data(bytes: &crcLE, count: 4))

        // OronBox/AstroBox use sliceLength - 6 (2B L2 + 4B part hdr); OpenMemeBand uses sliceLength - 4 (4B part hdr)
        let safeSlice = max(64, sliceLength)
        let safeOverhead = max(4, min(16, headerOverhead))
        let room = safeSlice - safeOverhead
        let count = max(1, (blob.count + room - 1) / room)
        var parts: [Data] = []
        parts.reserveCapacity(count)

        for i in 0..<count {
            let start = i * room
            let end = min(blob.count, start + room)
            var part = Data(capacity: 4 + (end - start))
            let c16 = UInt16(count)
            let idx16 = UInt16(i + 1) // 1-based part index
            part.append(UInt8(c16 & 0xFF))
            part.append(UInt8(c16 >> 8))
            part.append(UInt8(idx16 & 0xFF))
            part.append(UInt8(idx16 >> 8))
            part.append(blob.subdata(in: start..<end))
            parts.append(part)
        }
        return parts
    }

    static func ieeeCRC32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0..<8 {
                if (crc & 1) != 0 {
                    crc = (crc >> 1) ^ 0xEDB8_8320
                } else {
                    crc >>= 1
                }
            }
        }
        return ~crc
    }

    /// 20/7: SYNC_PHONE_APP_STATUS (status = 1 CONNECTED) so Vela `@system.interconnect` opens
    func buildSyncPhoneAppStatusCommand(packageName: String, fingerprint: Data, connected: Bool = true) -> Data {
        var cmd = ProtobufWriter()
        cmd.writeVarint(fieldNumber: 1, value: 20) // THIRDPARTY_APP
        cmd.writeVarint(fieldNumber: 2, value: 7)  // SYNC_PHONE_APP_STATUS
        cmd.writeSubmessage(fieldNumber: 22) { tp in
            tp.writeSubmessage(fieldNumber: 8) { status in
                status.writeSubmessage(fieldNumber: 1) { basic in
                    basic.writeString(fieldNumber: 1, string: packageName)
                    basic.writeBytes(fieldNumber: 2, bytes: fingerprint)
                }
                status.writeVarint(fieldNumber: 2, value: connected ? 1 : 2)
            }
        }
        return cmd.data
    }

    /// 20/4: LAUNCH_APP — automatically launches BandMaps `.rpk` right on Mi Band 10 screen!
    func buildLaunchAppCommand(packageName: String, fingerprint: Data) -> Data {
        var cmd = ProtobufWriter()
        cmd.writeVarint(fieldNumber: 1, value: 20) // THIRDPARTY_APP
        cmd.writeVarint(fieldNumber: 2, value: 4)  // LAUNCH_APP
        cmd.writeSubmessage(fieldNumber: 22) { tp in
            tp.writeSubmessage(fieldNumber: 6) { launch in
                launch.writeSubmessage(fieldNumber: 1) { basic in
                    basic.writeString(fieldNumber: 1, string: packageName)
                    basic.writeBytes(fieldNumber: 2, bytes: fingerprint)
                }
                launch.writeString(fieldNumber: 2, string: "")
            }
        }
        return cmd.data
    }

    /// Compact over-the-air telemetry payload (~125 bytes, fits inside 1 single BLE MTU write!)
    private struct WireBandTelemetry: Encodable {
        let act: Int
        let dir: String
        let dist: Int
        let rem: Int
        let eta: Int
        let road: String
        let spd: Int
        let lim: Int
        let alrt: Int
        let vib: Int
        let ex: Int?
        let mid: Int?
        let ox: Int?
        let oy: Int?
        let px: Int?
        let py: Int?
    }

    /// 20/8: SEND_PHONE_MESSAGE — delivers ultra-lean JSON telemetry (~125B, 1 BLE packet!) to `interconnect.onmessage`
    func buildSendPhoneMessageCommand(packageName: String, fingerprint: Data, payload: BandNavigationPayload) throws -> Data {
        let lean = WireBandTelemetry(
            act: payload.act,
            dir: payload.dir,
            dist: payload.dist,
            rem: payload.rem,
            eta: payload.eta,
            road: payload.road,
            spd: payload.spd,
            lim: payload.lim,
            alrt: payload.alrt,
            vib: payload.vib,
            ex: payload.ex,
            mid: payload.mid,
            ox: payload.ox,
            oy: payload.oy,
            px: payload.px,
            py: payload.py
        )
        let jsonData = try JSONEncoder().encode(lean)
        return buildSendRawPhoneMessageCommand(packageName: packageName, fingerprint: fingerprint, content: jsonData)
    }

    /// Parses incoming 20/9 (`SEND_WEAR_MESSAGE`): `thirdparty_app(22).message_content(9).content(2)`
    static func parseWearMessageContent(from commandBody: Data) -> Data? {
        let root = ProtobufReader.parse(commandBody)
        guard let tpBytes = root.first(where: { $0.fieldNumber == 22 })?.bytesValue else { return nil }
        let tpFields = ProtobufReader.parse(tpBytes)
        guard let msgBytes = tpFields.first(where: { $0.fieldNumber == 9 })?.bytesValue else { return nil }
        let msgFields = ProtobufReader.parse(msgBytes)
        return msgFields.first(where: { $0.fieldNumber == 2 })?.bytesValue
    }

    /// 20/8: SEND_PHONE_MESSAGE — delivers raw UTF-8 JSON bytes (e.g. live Apple Maps JPEG chunks) to `.rpk`
    func buildSendRawPhoneMessageCommand(packageName: String, fingerprint: Data, content: Data) -> Data {
        var cmd = ProtobufWriter()
        cmd.writeVarint(fieldNumber: 1, value: 20) // THIRDPARTY_APP
        cmd.writeVarint(fieldNumber: 2, value: 8)  // SEND_PHONE_MESSAGE
        cmd.writeSubmessage(fieldNumber: 22) { tp in
            tp.writeSubmessage(fieldNumber: 9) { msg in
                msg.writeSubmessage(fieldNumber: 1) { basic in
                    basic.writeString(fieldNumber: 1, string: packageName)
                    basic.writeBytes(fieldNumber: 2, bytes: fingerprint)
                }
                msg.writeBytes(fieldNumber: 2, bytes: content)
            }
        }
        return cmd.data
    }
}
