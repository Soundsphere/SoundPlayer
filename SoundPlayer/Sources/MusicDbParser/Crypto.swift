import Foundation
import CommonCrypto
import CZlib

/// Crypto envelope for Apple's `hfma` (.musicdb) format.
///
/// Layout:
///   [160-byte cleartext hfma header]
///   [AES-128-ECB encrypted prefix (max_encrypted_size bytes from header offset 84)]
///   [plaintext tail (rest of payload, still zlib-compressed)]
///
/// The zlib stream spans both the decrypted prefix and the plaintext tail.
public enum MusicDbCrypto {

    /// The hardcoded AES-128 key Apple uses for .musicdb/.itdb files.
    public static let defaultKey = Data("BHUILuilfghuila3".utf8)

    // MARK: - Header parsing

    public struct EnvelopeInfo {
        public let headerSize: Int
        public let fileSize: UInt32
        public let majorVersion: UInt16
        public let maxEncryptedSize: Int
    }

    public static func parseEnvelope(_ data: Data) throws -> EnvelopeInfo {
        guard data.count >= 92 else {
            throw MusicDbError.truncatedHeader
        }
        guard data.subdata(in: 0..<4) == Data("hfma".utf8) else {
            throw MusicDbError.invalidSignature
        }

        let headerSize = Int(readU32(data, at: 4))
        let fileSize = readU32(data, at: 8)
        let majorVersion = readU16(data, at: 12)
        let maxEncryptedSize = Int(readU32(data, at: 84))

        return EnvelopeInfo(
            headerSize: headerSize,
            fileSize: fileSize,
            majorVersion: majorVersion,
            maxEncryptedSize: maxEncryptedSize
        )
    }

    // MARK: - Decrypt + Decompress (read path)

    /// Decrypts and decompresses a .musicdb file into raw section bytes.
    /// Returns the decompressed payload (without the outer hfma header).
    public static func decryptAndDecompress(
        _ fileData: Data,
        key: Data = defaultKey
    ) throws -> (header: Data, payload: Data) {
        let env = try parseEnvelope(fileData)

        let header = fileData.subdata(in: 0..<env.headerSize)
        let payload = fileData.subdata(in: env.headerSize..<fileData.count)

        // Determine how many bytes are AES-encrypted
        var encryptedSize: Int
        if env.maxEncryptedSize > fileData.count || env.maxEncryptedSize > payload.count {
            encryptedSize = payload.count - (payload.count % 16)
        } else {
            encryptedSize = env.maxEncryptedSize - (env.maxEncryptedSize % 16)
        }

        let encryptedPart = payload.subdata(in: 0..<encryptedSize)
        let plainTail = payload.subdata(in: encryptedSize..<payload.count)

        // AES-128-ECB decrypt the prefix
        let decryptedPrefix = try aesECB(encryptedPart, key: key, operation: CCOperation(kCCDecrypt))

        // Chain decrypted prefix + plaintext tail, then zlib-decompress as one stream
        var fullStream = Data()
        fullStream.append(decryptedPrefix)
        fullStream.append(plainTail)

        // Check if already raw sections (starts with "hsma", not zlib)
        if fullStream.count >= 4 && fullStream.subdata(in: 0..<4) == Data("hsma".utf8) {
            return (header, fullStream)
        }

        let decompressed = try zlibDecompress(fullStream)
        return (header, decompressed)
    }

    // MARK: - Compress + Encrypt (write path)

    /// Compresses and encrypts raw section bytes back into .musicdb format.
    public static func compressAndEncrypt(
        header: Data,
        payload: Data,
        key: Data = defaultKey
    ) throws -> Data {
        let env = try parseEnvelope(header)

        // zlib compress (Apple uses level 1 / fast)
        let compressed = try zlibCompress(payload)

        // Encrypt only the first max_encrypted_size bytes
        var result = compressed
        var encSize = min(env.maxEncryptedSize, result.count)
        encSize -= encSize % 16

        if encSize > 0 {
            let encrypted = try aesECB(result.subdata(in: 0..<encSize), key: key, operation: CCOperation(kCCEncrypt))
            result.replaceSubrange(0..<encSize, with: encrypted)
        }

        // Assemble: header + encrypted payload
        var fileData = Data()
        fileData.append(header)
        fileData.append(result)

        // Update file size fields
        let newSize = UInt32(fileData.count)
        fileData.replaceSubrange(8..<12, with: withUnsafeBytes(of: newSize.littleEndian) { Data($0) })

        // Mirror at offset 128 if header is large enough and major version >= 23
        if env.headerSize >= 132 {
            let mirrorValue = readU32(header, at: 128)
            if env.majorVersion >= 23 || mirrorValue != 0 {
                fileData.replaceSubrange(128..<132, with: withUnsafeBytes(of: newSize.littleEndian) { Data($0) })
            }
        }

        return fileData
    }

    // MARK: - AES-128-ECB via CommonCrypto

    private static func aesECB(_ data: Data, key: Data, operation: CCOperation) throws -> Data {
        guard key.count == kCCKeySizeAES128 else {
            throw MusicDbError.invalidKeySize
        }
        guard data.count % kCCBlockSizeAES128 == 0 else {
            throw MusicDbError.invalidBlockSize
        }

        let outBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: data.count + kCCBlockSizeAES128)
        defer { outBuffer.deallocate() }
        var outLength: size_t = 0

        let status: CCCryptorStatus = data.withUnsafeBytes { dataBytes in
            key.withUnsafeBytes { keyBytes in
                CCCrypt(
                    operation,
                    CCAlgorithm(kCCAlgorithmAES),
                    CCOptions(kCCOptionECBMode),
                    keyBytes.baseAddress, kCCKeySizeAES128,
                    nil, // no IV for ECB
                    dataBytes.baseAddress, data.count,
                    outBuffer, data.count + kCCBlockSizeAES128,
                    &outLength
                )
            }
        }

        guard status == kCCSuccess else {
            throw MusicDbError.cryptoFailed(status: status)
        }

        return Data(bytes: outBuffer, count: outLength)
    }

    // MARK: - zlib via libz

    /// Streaming inflate into a growing buffer.
    ///
    /// The output grows as needed, so there is no fixed upper bound on the
    /// library size, and no oversized scratch buffer that then has to be
    /// copied into the result.
    private static func zlibDecompress(_ data: Data) throws -> Data {
        guard !data.isEmpty else { return Data() }

        var stream = z_stream()
        guard inflateInit_(&stream, zlibVersion(), Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            throw MusicDbError.decompressionFailed
        }
        defer { inflateEnd(&stream) }

        let chunkSize = 4 * 1024 * 1024
        let chunk = UnsafeMutablePointer<Bytef>.allocate(capacity: chunkSize)
        defer { chunk.deallocate() }

        var output = Data()
        output.reserveCapacity(data.count * 4) // .musicdb typically inflates several-fold

        try data.withUnsafeBytes { (source: UnsafeRawBufferPointer) in
            stream.next_in = UnsafeMutablePointer(mutating: source.bindMemory(to: Bytef.self).baseAddress!)
            stream.avail_in = uInt(source.count)

            var status: Int32
            repeat {
                stream.next_out = chunk
                stream.avail_out = uInt(chunkSize)
                status = inflate(&stream, Z_NO_FLUSH)
                // Z_BUF_ERROR here means the input ended before the stream did
                guard status == Z_OK || status == Z_STREAM_END else {
                    throw MusicDbError.decompressionFailed
                }
                output.append(chunk, count: chunkSize - Int(stream.avail_out))
            } while status != Z_STREAM_END
        }

        return output
    }

    private static func zlibCompress(_ data: Data) throws -> Data {
        guard !data.isEmpty else { return Data() }

        let capacity = Int(compressBound(uLong(data.count)))
        let destinationBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: capacity)
        defer { destinationBuffer.deallocate() }

        var destLen: uLongf = uLongf(capacity)

        // compress2 with level 1 (fast), matching what Apple uses
        let result = data.withUnsafeBytes { (sourceBuffer: UnsafeRawBufferPointer) -> Int32 in
            compress2(
                destinationBuffer, &destLen,
                sourceBuffer.bindMemory(to: UInt8.self).baseAddress!, uLong(data.count),
                1
            )
        }

        guard result == Z_OK else {
            throw MusicDbError.compressionFailed
        }

        return Data(bytes: destinationBuffer, count: Int(destLen))
    }

    // MARK: - Binary reading helpers

    // `offset` is an index into `data` (as with `data[offset]`). Reads go
    // straight to memory rather than allocating a sub-`Data` per value.

    public static func readU16(_ data: Data, at offset: Int) -> UInt16 {
        read(data, at: offset)
    }

    public static func readU32(_ data: Data, at offset: Int) -> UInt32 {
        read(data, at: offset)
    }

    public static func readU64(_ data: Data, at offset: Int) -> UInt64 {
        read(data, at: offset)
    }

    private static func read<T: FixedWidthInteger>(_ data: Data, at offset: Int) -> T {
        let start = offset - data.startIndex
        precondition(start >= 0 && start + MemoryLayout<T>.size <= data.count, "read out of bounds")
        return data.withUnsafeBytes { T(littleEndian: $0.loadUnaligned(fromByteOffset: start, as: T.self)) }
    }
}

// MARK: - Errors

public enum MusicDbError: Error, CustomStringConvertible {
    case truncatedHeader
    case invalidSignature
    case invalidKeySize
    case invalidBlockSize
    case decompressionFailed
    case compressionFailed
    case cryptoFailed(status: Int32)
    case invalidSection(String)
    case unexpectedEndOfData

    public var description: String {
        switch self {
        case .truncatedHeader: return "File too short for hfma header"
        case .invalidSignature: return "Missing 'hfma' magic bytes"
        case .invalidKeySize: return "AES key must be 16 bytes"
        case .invalidBlockSize: return "Data length not multiple of 16"
        case .decompressionFailed: return "zlib decompression failed"
        case .compressionFailed: return "zlib compression failed"
        case .cryptoFailed(let status): return "CommonCrypto failed with status \(status)"
        case .invalidSection(let msg): return "Invalid section: \(msg)"
        case .unexpectedEndOfData: return "Unexpected end of data"
        }
    }
}
