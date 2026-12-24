import Foundation
import Security

/// Generación criptográfica y comparación en tiempo constante para códigos de vinculación y tokens (R6).
public enum RemoteCrypto {
    /// Genera un código numérico aleatorio criptográfico sin sesgo de módulo (por defecto 6 dígitos).
    public static func generatePairingCode(digits: Int = 6) -> String {
        let count = max(4, min(12, digits))
        var result = ""
        result.reserveCapacity(count)

        while result.count < count {
            let byte = randomByte()
            // Muestreo con rechazo para evitar sesgo (250 es múltiplo exacto de 10).
            if byte < 250 {
                result.append(String(byte % 10))
            }
        }
        return result
    }

    /// Genera un token aleatorio largo (por defecto 32 bytes = 256 bits, codificado en 64 hexadecimales).
    public static func generateSessionToken(byteCount: Int = 32) -> String {
        generateRandomHex(byteCount: max(24, byteCount))
    }

    /// Genera un token aleatorio para confirmar cambios de canción por sesión (16 bytes = 128 bits).
    public static func generateConfirmationToken(byteCount: Int = 16) -> String {
        generateRandomHex(byteCount: max(16, byteCount))
    }

    /// Comparación en tiempo constante sobre bytes UTF-8 para evitar ataques de temporización.
    public static func constantTimeEquals(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs.utf8)
        let b = Array(rhs.utf8)
        guard a.count == b.count else {
            // Realizar un trabajo dummy mínimo del mismo orden sin depender del prefijo.
            var dummy: UInt8 = 1
            for byte in a {
                dummy ^= byte
            }
            return dummy == 0 && false
        }
        var diff: UInt8 = 0
        for index in 0..<a.count {
            diff |= (a[index] ^ b[index])
        }
        return diff == 0
    }

    private static func randomByte() -> UInt8 {
        var byte: UInt8 = 0
        if SecRandomCopyBytes(kSecRandomDefault, 1, &byte) == errSecSuccess {
            return byte
        }
        var generator = SystemRandomNumberGenerator()
        return UInt8.random(in: 0...UInt8.max, using: &generator)
    }

    private static func generateRandomHex(byteCount: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        let status = SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes)
        if status != errSecSuccess {
            var generator = SystemRandomNumberGenerator()
            for index in bytes.indices {
                bytes[index] = UInt8.random(in: 0...UInt8.max, using: &generator)
            }
        }
        let hexDigits: [Character] = Array("0123456789abcdef")
        var output = String()
        output.reserveCapacity(byteCount * 2)
        for byte in bytes {
            output.append(hexDigits[Int(byte >> 4)])
            output.append(hexDigits[Int(byte & 0x0F)])
        }
        return output
    }
}
