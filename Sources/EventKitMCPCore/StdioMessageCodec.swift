import Foundation

// Unchanged from upstream (alexchambers/calendar-mcp), apart from being public.
// Accepts both Content-Length framing and newline-delimited JSON on input.
public struct StdioMessageCodec {
    public init() {}
    private var buffer = Data()
    
    public mutating func append(_ data: Data) {
        buffer.append(data)
    }
    
    public mutating func nextMessage() -> Data? {
        while true {
            trimLeadingLineBreaks()
            
            if let message = nextFramedMessage() {
                return message
            }
            if discardInvalidFramedHeaderIfPresent() {
                continue
            }
            if startsWithContentLengthHeader() {
                return nil
            }
            
            let remainingBytes = buffer.count
            if let message = nextLineMessage() {
                return message
            }
            if buffer.count < remainingBytes {
                continue
            }
            
            return nil
        }
    }
    
    private mutating func nextFramedMessage() -> Data? {
        guard startsWithContentLengthHeader(),
              let headerRange = buffer.range(of: Data("\r\n\r\n".utf8)),
              let headerString = String(data: buffer[..<headerRange.lowerBound], encoding: .utf8),
              let contentLength = parseContentLength(from: headerString) else {
            return nil
        }
        
        let bodyStart = headerRange.upperBound
        guard buffer.count >= bodyStart + contentLength else { return nil }
        
        let message = Data(buffer[bodyStart..<(bodyStart + contentLength)])
        buffer.removeSubrange(0..<(bodyStart + contentLength))
        return message
    }
    
    private mutating func nextLineMessage() -> Data? {
        guard let newlineIndex = buffer.firstIndex(of: 0x0A) else { return nil }
        
        var line = Data(buffer[..<newlineIndex])
        buffer.removeSubrange(0...newlineIndex)
        
        while line.last == 0x0D {
            line.removeLast()
        }
        
        let trimmed = String(data: line, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmed.isEmpty {
            return nil
        }
        
        return Data(trimmed.utf8)
    }
    
    private mutating func trimLeadingLineBreaks() {
        while let first = buffer.first, first == 0x0A || first == 0x0D {
            buffer.removeFirst()
        }
    }
    
    private func startsWithContentLengthHeader() -> Bool {
        guard buffer.count >= 15 else { return false }
        let prefix = Data(buffer.prefix(15))
        guard let prefixString = String(data: prefix, encoding: .utf8) else { return false }
        return prefixString.lowercased() == "content-length:"
    }
    
    private func parseContentLength(from header: String) -> Int? {
        for line in header.components(separatedBy: "\r\n") {
            let parts = line.split(separator: ":", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { continue }
            
            if parts[0].trimmingCharacters(in: .whitespaces).lowercased() == "content-length" {
                guard let value = Int(parts[1].trimmingCharacters(in: .whitespaces)),
                      value >= 0 else {
                    return nil
                }
                return value
            }
        }
        return nil
    }
    
    private mutating func discardInvalidFramedHeaderIfPresent() -> Bool {
        guard startsWithContentLengthHeader(),
              let headerRange = buffer.range(of: Data("\r\n\r\n".utf8)),
              let headerString = String(data: buffer[..<headerRange.lowerBound], encoding: .utf8),
              parseContentLength(from: headerString) == nil else {
            return false
        }
        
        buffer.removeSubrange(0..<headerRange.upperBound)
        return true
    }
}
