import Foundation

#if canImport(CommonCrypto)
    import CommonCrypto
#endif

enum SubscriptionDecoder {
    static func decode(_ data: Data) throws -> Data {
        var payload = data
        let wrapped =
            data.starts(with: [0xff, 0xd8]) || data.starts(with: [0x89, 0x50, 0x4e, 0x47])
            || data.starts(with: "50 4B 03 04".utf8)
        if let marker = data.range(of: Data("**".utf8), options: .backwards),
            marker.lowerBound - data.startIndex >= 8,
            wrapped || marker.lowerBound == data.startIndex + 8,
            data[(marker.lowerBound - 8)..<marker.lowerBound].allSatisfy({
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
            })
        {
            let encoded = data[marker.upperBound...].filter { !isSpace($0) }
            guard !encoded.isEmpty, let body = Data(base64Encoded: encoded) else {
                throw MediaError("订阅的 Base64 数据不完整。")
            }
            payload = body
        }
        let prefix = payload.drop(while: isSpace)
        if prefix.starts(with: "2423".utf8) { payload = try decrypt(prefix) }
        guard let text = String(data: payload, encoding: .utf8) else {
            throw MediaError("订阅内容需要使用 UTF-8 编码。")
        }
        let start = text.drop { $0.isWhitespace || $0 == "\u{feff}" }
        let tag = start.prefix(32).lowercased()
        if ["<!doctype html", "<html", "<head", "<body"].contains(where: tag.hasPrefix) {
            throw MediaError("这个链接返回了网页，请使用订阅文件的直接地址。")
        }
        guard start.hasPrefix("{") || start.hasPrefix("[") || start.hasPrefix("//") || start.hasPrefix("/*")
        else { return payload }
        return try cleanJSON(Array(start.utf8))
    }

    private static func isSpace(_ byte: UInt8) -> Bool {
        byte == 32 || (9...13).contains(byte)
    }

    private static func cleanJSON(_ bytes: [UInt8]) throws -> Data {
        var result = Data(capacity: bytes.count)
        var quoted = false
        var i = 0
        while i < bytes.count {
            let byte = bytes[i]
            i += 1
            if byte == 34 {
                quoted.toggle()
            } else if quoted {
                if byte == 92, i < bytes.count {
                    result.append(byte)
                    result.append(bytes[i])
                    i += 1
                    continue
                }
                if byte < 32 {
                    result.append(contentsOf: String(format: "\\u%04x", byte).utf8)
                    continue
                }
            } else if byte == 47, i < bytes.count {
                if bytes[i] == 47 {
                    while i < bytes.count, bytes[i] != 10, bytes[i] != 13 { i += 1 }
                    continue
                }
                if bytes[i] == 42 {
                    i += 1
                    while i + 1 < bytes.count, bytes[i] != 42 || bytes[i + 1] != 47 { i += 1 }
                    guard i + 1 < bytes.count else { throw MediaError("订阅里的注释未结束。") }
                    result.append(32)
                    i += 2
                    continue
                }
            }
            result.append(byte)
        }
        return result
    }

    private static func decrypt(_ data: Data) throws -> Data {
        let invalid = MediaError("2423 订阅数据不完整或无法解密。")
        let hex = data.filter { !isSpace($0) }
        guard hex.count.isMultiple(of: 2) else { throw invalid }
        var bytes = Data(capacity: hex.count / 2)
        for index in stride(from: hex.startIndex, to: hex.endIndex, by: 2) {
            guard let byte = UInt8(String(decoding: hex[index..<(index + 2)], as: UTF8.self), radix: 16) else {
                throw invalid
            }
            bytes.append(byte)
        }
        guard let delimiter = bytes.range(of: Data("#$".utf8)), (3...18).contains(delimiter.lowerBound),
            bytes.count >= delimiter.upperBound + 16 + 13
        else { throw invalid }
        let body = bytes[delimiter.upperBound..<(bytes.count - 13)]
        guard body.count.isMultiple(of: 16) else { throw invalid }
        #if canImport(CommonCrypto)
            // TVBox appends ASCII zeroes after lowercasing both fields.
            func padded(_ part: Data) throws -> [UInt8] {
                guard let value = String(data: part, encoding: .ascii) else { throw invalid }
                return Array(value.lowercased().utf8) + Array(repeating: 48, count: 16 - part.count)
            }
            let key = try padded(bytes[2..<delimiter.lowerBound])
            let iv = try padded(bytes.suffix(13))
            let capacity = body.count + kCCBlockSizeAES128
            var output = Data(count: capacity)
            var written = 0
            let status = body.withUnsafeBytes { input in
                output.withUnsafeMutableBytes { destination in
                    CCCrypt(
                        CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES128), CCOptions(kCCOptionPKCS7Padding),
                        key, key.count, iv, input.baseAddress, body.count, destination.baseAddress, capacity, &written
                    )
                }
            }
            guard status == kCCSuccess else { throw invalid }
            return output.prefix(written)
        #else
            throw MediaError("当前平台无法解密 2423 订阅，请在 iPhone 或 Mac 上打开。")
        #endif
    }
}
