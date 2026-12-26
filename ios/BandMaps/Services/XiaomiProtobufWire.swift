import Foundation

/// Lightweight zero-dependency Protobuf wire encoder/decoder for Xiaomi Wearable Protocol (Band 8/9/10)
struct ProtobufWriter {
    private(set) var data = Data()

    mutating func writeVarint(fieldNumber: Int, value: UInt64) {
        let tag = UInt64((fieldNumber << 3) | 0)
        appendRawVarint(tag)
        appendRawVarint(value)
    }

    mutating func writeBytes(fieldNumber: Int, bytes: Data) {
        let tag = UInt64((fieldNumber << 3) | 2)
        appendRawVarint(tag)
        appendRawVarint(UInt64(bytes.count))
        data.append(bytes)
    }

    mutating func writeString(fieldNumber: Int, string: String) {
        writeBytes(fieldNumber: fieldNumber, bytes: Data(string.utf8))
    }

    mutating func writeSubmessage(fieldNumber: Int, build: (inout ProtobufWriter) -> Void) {
        var nested = ProtobufWriter()
        build(&nested)
        writeBytes(fieldNumber: fieldNumber, bytes: nested.data)
    }

    private mutating func appendRawVarint(_ value: UInt64) {
        var v = value
        while v >= 0x80 {
            data.append(UInt8((v & 0x7F) | 0x80))
            v >>= 7
        }
        data.append(UInt8(v))
    }
}

struct ProtobufField {
    let fieldNumber: Int
    let wireType: Int
    let varintValue: UInt64?
    let bytesValue: Data?
}

struct ProtobufReader {
    static func parse(_ data: Data) -> [ProtobufField] {
        var fields: [ProtobufField] = []
        var offset = 0

        func readVarint() -> UInt64? {
            var result: UInt64 = 0
            var shift: UInt64 = 0
            while offset < data.count {
                let byte = data[offset]
                offset += 1
                result |= UInt64(byte & 0x7F) << shift
                if (byte & 0x80) == 0 { return result }
                shift += 7
                if shift > 63 { return nil }
            }
            return nil
        }

        while offset < data.count {
            guard let tag = readVarint() else { break }
            let fieldNumber = Int(tag >> 3)
            let wireType = Int(tag & 0x07)

            switch wireType {
            case 0: // Varint
                guard let val = readVarint() else { return fields }
                fields.append(ProtobufField(fieldNumber: fieldNumber, wireType: wireType, varintValue: val, bytesValue: nil))
            case 2: // Length-delimited
                guard let len = readVarint() else { return fields }
                let count = Int(len)
                guard offset + count <= data.count else { return fields }
                let slice = data.subdata(in: offset..<(offset + count))
                offset += count
                fields.append(ProtobufField(fieldNumber: fieldNumber, wireType: wireType, varintValue: nil, bytesValue: slice))
            case 5: // 32-bit
                guard offset + 4 <= data.count else { return fields }
                let slice = data.subdata(in: offset..<(offset + 4))
                offset += 4
                fields.append(ProtobufField(fieldNumber: fieldNumber, wireType: wireType, varintValue: nil, bytesValue: slice))
            case 1: // 64-bit
                guard offset + 8 <= data.count else { return fields }
                let slice = data.subdata(in: offset..<(offset + 8))
                offset += 8
                fields.append(ProtobufField(fieldNumber: fieldNumber, wireType: wireType, varintValue: nil, bytesValue: slice))
            default:
                return fields
            }
        }
        return fields
    }
}
