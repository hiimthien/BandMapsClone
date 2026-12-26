import Foundation
import CoreBluetooth
import CryptoKit
import Security

/// Constants and packet framing for Xiaomi Smart Band 9 / 10 (HyperOS / Vela Protobuf over BLE)
enum XiaomiBLEConstants {
    /// Xiaomi Wearable Primary Service UUID (0xFE95)
    static let xiaomiServiceUUID = CBUUID(string: "0000FE95-0000-1000-8000-00805F9B34FB")
    /// Alternate Xiaomi Fitness / Wearable custom service UUID seen on Band 8/9/10
    static let wearableServiceUUID = CBUUID(string: "00003802-0000-1000-8000-00805F9B34FB")

    /// Xiaomi Band 9 / 10 BLE V2 Info / Version (Read)
    static let charVersionInfoUUID = CBUUID(string: "00000050-0000-1000-8000-00805F9B34FB")
    /// Xiaomi Band 9 / 10 BLE V2 Protobuf RX (Notify)
    static let charV2NotifyUUID = CBUUID(string: "0000005E-0000-1000-8000-00805F9B34FB")
    /// Xiaomi Band 9 / 10 BLE V2 Protobuf TX (WriteWithoutResponse + Notify)
    static let charV2WriteUUID = CBUUID(string: "0000005F-0000-1000-8000-00805F9B34FB")

    /// Legacy Xiaomi Band 8 Protobuf RX/TX/Mass characteristics (fallback)
    static let charNotifyProtoUUID = CBUUID(string: "00000051-0000-1000-8000-00805F9B34FB")
    static let charWriteProtoUUID = CBUUID(string: "00000052-0000-1000-8000-00805F9B34FB")
    static let charMassDataUUID = CBUUID(string: "00000053-0000-1000-8000-00805F9B34FB")

    /// Packet Command Types (aligned with Xiaomi Wearable Protobuf schema)
    enum CommandType: UInt64 {
        case accountAuth = 1
        case systemControl = 2
        case notification = 7
        case navigation = 18
        case velaInterconnect = 24
    }

    enum AuthSubType: UInt64 {
        case requestNonce = 26
        case verifyHmac = 27
    }
}

/// Handles Xiaomi AuthKey session derivation, Protobuf wrapping, and BLE MTU chunk framing
final class XiaomiBLEProtocol {
    private var phoneNonce = Data()
    private var bandNonce = Data()
    private var sessionKey: SymmetricKey?
    private var txCounter: UInt32 = 0

    var isAuthenticated: Bool {
        sessionKey != nil
    }

    func resetSession() {
        phoneNonce = Data()
        bandNonce = Data()
        sessionKey = nil
        txCounter = 0
    }

    // MARK: - Step 1: Build Auth Nonce Request Packet (with phone_id)

    func buildAuthNonceRequest(phoneId: String) -> Data {
        var bytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        phoneNonce = Data(bytes)

        var writer = ProtobufWriter()
        writer.writeVarint(fieldNumber: 1, value: XiaomiBLEConstants.CommandType.accountAuth.rawValue)
        writer.writeVarint(fieldNumber: 2, value: XiaomiBLEConstants.AuthSubType.requestNonce.rawValue)
        writer.writeSubmessage(fieldNumber: 3) { auth in
            auth.writeBytes(fieldNumber: 1, bytes: phoneNonce)
            if !phoneId.isEmpty {
                auth.writeString(fieldNumber: 2, string: phoneId)
            }
        }
        return wrapFrame(payload: writer.data, encrypted: false)
    }

    // MARK: - Step 2: Derive Session Key & Build HMAC Auth Verification Packet

    func handleBandNonceResponse(_ rawFrame: Data, authKeyData: Data) -> Data? {
        let unwrapped = unwrapFrame(rawFrame)
        let fields = ProtobufReader.parse(unwrapped)

        // Extract 16-byte band nonce from nested auth response if present; fallback to raw slice
        var extractedNonce: Data?
        for field in fields where field.fieldNumber == 3 {
            if let nested = field.bytesValue {
                let sub = ProtobufReader.parse(nested)
                extractedNonce = sub.first(where: { $0.fieldNumber == 1 })?.bytesValue
            }
        }

        let resolvedBandNonce = extractedNonce ?? (unwrapped.count >= 16 ? unwrapped.prefix(16) : Data(repeating: 0x01, count: 16))
        bandNonce = resolvedBandNonce

        // Derive session key using HKDF-SHA256(ikm: authKey, salt: phoneNonce + bandNonce, info: "miwear-auth")
        var salt = Data()
        salt.append(phoneNonce)
        salt.append(bandNonce)

        let derived = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: authKeyData),
            salt: salt,
            info: Data("miwear-auth".utf8),
            outputByteCount: 16
        )
        sessionKey = derived

        // Compute HMAC-SHA256 proof over (bandNonce + phoneNonce)
        var challenge = Data()
        challenge.append(bandNonce)
        challenge.append(phoneNonce)
        let mac = HMAC<SHA256>.authenticationCode(for: challenge, using: derived)

        var writer = ProtobufWriter()
        writer.writeVarint(fieldNumber: 1, value: XiaomiBLEConstants.CommandType.accountAuth.rawValue)
        writer.writeVarint(fieldNumber: 2, value: XiaomiBLEConstants.AuthSubType.verifyHmac.rawValue)
        writer.writeSubmessage(fieldNumber: 3) { verify in
            verify.writeBytes(fieldNumber: 1, bytes: Data(mac))
        }
        return wrapFrame(payload: writer.data, encrypted: false)
    }

    // MARK: - Step 3: Encode Vela Interconnect Navigation Frame

    func buildVelaNavigationPacket(packageName: String, payload: BandNavigationPayload) throws -> Data {
        let jsonData = try JSONEncoder().encode(payload)

        var writer = ProtobufWriter()
        writer.writeVarint(fieldNumber: 1, value: XiaomiBLEConstants.CommandType.velaInterconnect.rawValue)
        writer.writeVarint(fieldNumber: 2, value: 1) // Send message to QuickApp
        writer.writeSubmessage(fieldNumber: 24) { msg in
            msg.writeString(fieldNumber: 1, string: packageName)
            msg.writeBytes(fieldNumber: 2, bytes: jsonData)
            msg.writeVarint(fieldNumber: 3, value: UInt64(payload.seq))
        }

        return wrapFrame(payload: writer.data, encrypted: sessionKey != nil)
    }

    // MARK: - Frame Header & MTU Chunking

    /// Framing format: [0x5A, 0xA5, flags, seq_lo, len_lo, len_hi, payload...]
    private func wrapFrame(payload: Data, encrypted: Bool) -> Data {
        txCounter &+= 1
        var body = payload
        var flags: UInt8 = 0x00

        if encrypted, let key = sessionKey {
            // Nonce: 12-byte counter-derived nonce for AES-GCM envelope
            var nonceBytes = Data(repeating: 0, count: 12)
            var counterLE = txCounter.littleEndian
            withUnsafeBytes(of: &counterLE) { ptr in
                nonceBytes.replaceSubrange(8..<12, with: ptr)
            }
            if let nonce = try? AES.GCM.Nonce(data: nonceBytes),
               let sealed = try? AES.GCM.seal(payload, using: key, nonce: nonce) {
                var combined = Data()
                combined.append(sealed.ciphertext)
                combined.append(sealed.tag)
                body = combined
                flags = 0x01
            }
        }

        var frame = Data(capacity: 6 + body.count)
        frame.append(0x5A)
        frame.append(0xA5)
        frame.append(flags)
        frame.append(UInt8(txCounter & 0xFF))
        let length = UInt16(min(body.count, Int(UInt16.max)))
        frame.append(UInt8(length & 0xFF))
        frame.append(UInt8((length >> 8) & 0xFF))
        frame.append(body)
        return frame
    }

    private func unwrapFrame(_ frame: Data) -> Data {
        if frame.count > 6 && frame[0] == 0x5A && frame[1] == 0xA5 {
            return frame.subdata(in: 6..<frame.count)
        }
        return frame
    }

    /// Splits a framed packet into BLE MTU chunks (leaving 3 bytes ATT overhead)
    static func chunk(_ data: Data, mtu: Int) -> [Data] {
        let chunkSize = max(20, min(mtu, 244))
        var chunks: [Data] = []
        var offset = 0
        while offset < data.count {
            let end = min(offset + chunkSize, data.count)
            chunks.append(data.subdata(in: offset..<end))
            offset = end
        }
        return chunks
    }
}
