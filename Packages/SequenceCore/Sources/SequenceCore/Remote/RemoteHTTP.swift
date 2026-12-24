import Foundation

/// Petición HTTP/1.1 recibida por el servidor remoto.
public struct RemoteHTTPRequest: Equatable, Sendable {
    public let method: String
    public let rawTarget: String
    public let path: String
    public let version: String
    public let headers: [String: String]
    public let body: Data
    public let remoteAddress: String?

    public init(
        method: String,
        rawTarget: String,
        path: String? = nil,
        version: String = "HTTP/1.1",
        headers: [String: String] = [:],
        body: Data = Data(),
        remoteAddress: String? = nil
    ) {
        self.method = method
        self.rawTarget = rawTarget
        if let path {
            self.path = path
        } else {
            self.path = rawTarget.split(separator: "?", maxSplits: 1).first.map(String.init) ?? rawTarget
        }
        self.version = version
        var lowered: [String: String] = [:]
        for (k, v) in headers {
            lowered[k.lowercased()] = v
        }
        self.headers = lowered
        self.body = body
        self.remoteAddress = remoteAddress
    }

    public func header(_ name: String) -> String? {
        headers[name.lowercased()]
    }
}

/// Respuesta HTTP/1.1 con cabeceras de seguridad obligatorias.
public struct RemoteHTTPResponse: Equatable, Sendable {
    public let statusCode: Int
    public let reasonPhrase: String
    public let contentType: String
    public let extraHeaders: [(String, String)]
    public let body: Data

    public init(
        statusCode: Int,
        reasonPhrase: String,
        contentType: String,
        extraHeaders: [(String, String)] = [],
        body: Data
    ) {
        self.statusCode = statusCode
        self.reasonPhrase = reasonPhrase
        self.contentType = contentType
        self.extraHeaders = extraHeaders
        self.body = body
    }

    public static func == (lhs: RemoteHTTPResponse, rhs: RemoteHTTPResponse) -> Bool {
        lhs.statusCode == rhs.statusCode
            && lhs.reasonPhrase == rhs.reasonPhrase
            && lhs.contentType == rhs.contentType
            && lhs.body == rhs.body
            && lhs.extraHeaders.count == rhs.extraHeaders.count
            && zip(lhs.extraHeaders, rhs.extraHeaders).allSatisfy { $0.0 == $1.0 && $0.1 == $1.1 }
    }

    public static func html(_ html: String, statusCode: Int = 200, reasonPhrase: String = "OK") -> RemoteHTTPResponse {
        let csp = "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; connect-src 'self'; img-src 'self' data:; frame-ancestors 'none'; base-uri 'none'; form-action 'self'"
        return RemoteHTTPResponse(
            statusCode: statusCode,
            reasonPhrase: reasonPhrase,
            contentType: "text/html; charset=utf-8",
            extraHeaders: [("Content-Security-Policy", csp)],
            body: Data(html.utf8)
        )
    }

    public static func json<T: Encodable>(
        statusCode: Int = 200,
        reasonPhrase: String = "OK",
        payload: T
    ) -> RemoteHTTPResponse {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = (try? encoder.encode(payload)) ?? Data("{\"error\":\"encoding_error\"}".utf8)
        return RemoteHTTPResponse(
            statusCode: statusCode,
            reasonPhrase: reasonPhrase,
            contentType: "application/json; charset=utf-8",
            body: data
        )
    }

    public static func error(
        statusCode: Int,
        reasonPhrase: String,
        code: String,
        messageES: String
    ) -> RemoteHTTPResponse {
        struct ErrorPayload: Encodable {
            let error: String
            let message: String
        }
        return .json(
            statusCode: statusCode,
            reasonPhrase: reasonPhrase,
            payload: ErrorPayload(error: code, message: messageES)
        )
    }

    /// Serializa la respuesta a bytes HTTP/1.1 listos para enviar por `NWConnection`.
    public func serialized() -> Data {
        var headerText = "HTTP/1.1 \(statusCode) \(reasonPhrase)\r\n"
        headerText += "Content-Type: \(contentType)\r\n"
        headerText += "Content-Length: \(body.count)\r\n"
        headerText += "Connection: close\r\n"
        headerText += "Cache-Control: no-store, max-age=0\r\n"
        headerText += "X-Content-Type-Options: nosniff\r\n"
        headerText += "X-Frame-Options: DENY\r\n"
        headerText += "Referrer-Policy: no-referrer\r\n"
        for (key, value) in extraHeaders {
            headerText += "\(key): \(value)\r\n"
        }
        headerText += "\r\n"

        var data = Data(headerText.utf8)
        data.append(body)
        return data
    }
}

/// Resultado del analizador incremental de peticiones HTTP/1.1.
public enum RemoteHTTPParseResult: Equatable, Sendable {
    case incomplete
    case complete(RemoteHTTPRequest)
    case error(statusCode: Int, reasonPhrase: String, code: String, messageES: String)
}

/// Analizador estricto HTTP/1.1 con límites de tamaño y protección contra contrabando de peticiones.
public enum RemoteHTTPParser {
    private static let headerTerminator = Data([0x0D, 0x0A, 0x0D, 0x0A]) // \r\n\r\n
    private static let maxTargetLength = 1_024

    public static func parse(
        buffer: Data,
        maxHeaderBytes: Int,
        maxBodyBytes: Int,
        remoteAddress: String? = nil
    ) -> RemoteHTTPParseResult {
        guard let terminatorRange = buffer.range(of: headerTerminator) else {
            if buffer.count > maxHeaderBytes {
                return .error(
                    statusCode: 431,
                    reasonPhrase: "Request Header Fields Too Large",
                    code: "headers_too_large",
                    messageES: "Las cabeceras de la petición exceden el límite permitido."
                )
            }
            return .incomplete
        }

        let headerEndIndex = terminatorRange.lowerBound
        let headerByteCount = buffer.distance(from: buffer.startIndex, to: headerEndIndex)
        if headerByteCount > maxHeaderBytes {
            return .error(
                statusCode: 431,
                reasonPhrase: "Request Header Fields Too Large",
                code: "headers_too_large",
                messageES: "Las cabeceras de la petición exceden el límite permitido."
            )
        }

        let headerData = buffer[buffer.startIndex..<headerEndIndex]
        // Rechazar bytes nulos en la cabecera.
        if headerData.contains(0x00) {
            return .error(
                statusCode: 400,
                reasonPhrase: "Bad Request",
                code: "malformed_request",
                messageES: "La petición HTTP contiene bytes no válidos."
            )
        }

        guard let headerString = String(data: headerData, encoding: .utf8) else {
            return .error(
                statusCode: 400,
                reasonPhrase: "Bad Request",
                code: "malformed_request",
                messageES: "No se pudieron decodificar las cabeceras HTTP."
            )
        }

        let lines = headerString.components(separatedBy: "\r\n")
        guard let requestLine = lines.first, !requestLine.isEmpty else {
            return .error(
                statusCode: 400,
                reasonPhrase: "Bad Request",
                code: "malformed_request",
                messageES: "Falta la línea de petición HTTP."
            )
        }

        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: false)
        guard parts.count == 3 else {
            return .error(
                statusCode: 400,
                reasonPhrase: "Bad Request",
                code: "malformed_request",
                messageES: "Línea de petición HTTP mal formada."
            )
        }

        let method = String(parts[0])
        let target = String(parts[1])
        let version = String(parts[2])

        guard !method.isEmpty,
              method.count <= 16,
              method.unicodeScalars.allSatisfy({ $0.value >= 0x41 && $0.value <= 0x5A }) else {
            return .error(
                statusCode: 400,
                reasonPhrase: "Bad Request",
                code: "invalid_method",
                messageES: "Método HTTP no válido."
            )
        }

        guard target.hasPrefix("/"),
              target.utf8.count <= maxTargetLength,
              target.unicodeScalars.allSatisfy({ $0.value >= 0x21 && $0.value <= 0x7E }) else {
            let status = target.utf8.count > maxTargetLength ? 414 : 400
            let reason = status == 414 ? "URI Too Long" : "Bad Request"
            return .error(
                statusCode: status,
                reasonPhrase: reason,
                code: "invalid_target",
                messageES: "Ruta HTTP no válida o demasiado larga."
            )
        }

        guard version == "HTTP/1.1" || version == "HTTP/1.0" else {
            return .error(
                statusCode: 505,
                reasonPhrase: "HTTP Version Not Supported",
                code: "unsupported_version",
                messageES: "Versión de HTTP no compatible."
            )
        }

        var headers: [String: String] = [:]
        var hostCount = 0
        var contentLengthValues: [Int] = []

        for line in lines.dropFirst() {
            guard let colonIndex = line.firstIndex(of: ":") else {
                return .error(
                    statusCode: 400,
                    reasonPhrase: "Bad Request",
                    code: "malformed_header",
                    messageES: "Cabecera HTTP mal formada."
                )
            }
            let rawName = String(line[..<colonIndex])
            guard !rawName.isEmpty,
                  rawName.unicodeScalars.allSatisfy(isValidHeaderNameScalar) else {
                return .error(
                    statusCode: 400,
                    reasonPhrase: "Bad Request",
                    code: "malformed_header",
                    messageES: "Nombre de cabecera HTTP no válido."
                )
            }
            let name = rawName.lowercased()
            let value = line[line.index(after: colonIndex)...].trimmingCharacters(in: .whitespaces)

            if name == "transfer-encoding" {
                return .error(
                    statusCode: 501,
                    reasonPhrase: "Not Implemented",
                    code: "unsupported_transfer_encoding",
                    messageES: "Transfer-Encoding no está soportado."
                )
            }

            if name == "host" {
                hostCount += 1
                if hostCount > 1 {
                    return .error(
                        statusCode: 400,
                        reasonPhrase: "Bad Request",
                        code: "duplicate_host",
                        messageES: "Cabecera Host duplicada."
                    )
                }
            }

            if name == "content-length" {
                guard !value.isEmpty,
                      value.allSatisfy({ $0.isASCII && $0.isNumber }),
                      let parsedLength = Int(value),
                      parsedLength >= 0 else {
                    return .error(
                        statusCode: 400,
                        reasonPhrase: "Bad Request",
                        code: "invalid_content_length",
                        messageES: "Cabecera Content-Length no válida."
                    )
                }
                contentLengthValues.append(parsedLength)
            }

            headers[name] = value
        }

        if contentLengthValues.count > 1 && Set(contentLengthValues).count > 1 {
            return .error(
                statusCode: 400,
                reasonPhrase: "Bad Request",
                code: "conflicting_content_length",
                messageES: "Cabeceras Content-Length contradictorias."
            )
        }

        let contentLength = contentLengthValues.first ?? 0
        if contentLength > maxBodyBytes {
            return .error(
                statusCode: 413,
                reasonPhrase: "Payload Too Large",
                code: "payload_too_large",
                messageES: "El cuerpo de la petición excede el límite permitido."
            )
        }

        let bodyStartIndex = terminatorRange.upperBound
        let availableBodyBytes = buffer.distance(from: bodyStartIndex, to: buffer.endIndex)
        if availableBodyBytes > maxBodyBytes && contentLength == 0 {
            return .error(
                statusCode: 413,
                reasonPhrase: "Payload Too Large",
                code: "payload_too_large",
                messageES: "El cuerpo de la petición excede el límite permitido."
            )
        }
        if availableBodyBytes < contentLength {
            return .incomplete
        }

        let bodyEndIndex = buffer.index(bodyStartIndex, offsetBy: contentLength)
        let bodySlice = buffer[bodyStartIndex..<bodyEndIndex]
        let request = RemoteHTTPRequest(
            method: method,
            rawTarget: target,
            version: version,
            headers: headers,
            body: Data(bodySlice),
            remoteAddress: remoteAddress
        )
        return .complete(request)
    }

    private static func isValidHeaderNameScalar(_ scalar: UnicodeScalar) -> Bool {
        let v = scalar.value
        if (v >= 0x30 && v <= 0x39) || (v >= 0x41 && v <= 0x5A) || (v >= 0x61 && v <= 0x7A) {
            return true
        }
        switch v {
        case 0x21, 0x23, 0x24, 0x25, 0x26, 0x27, 0x2A, 0x2B, 0x2D, 0x2E, 0x5E, 0x5F, 0x60, 0x7C, 0x7E:
            return true
        default:
            return false
        }
    }
}
