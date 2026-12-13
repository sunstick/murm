import Darwin
import Foundation

/// Emit one slow response per expected GET. Duplicate downloads cannot complete this fixture.
func startSlowServer(in root: URL) -> UInt16 {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    precondition(fd >= 0)
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    var length = socklen_t(address.sin_len)
    withUnsafeMutablePointer(to: &address) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            precondition(bind(fd, $0, length) == 0)
            precondition(getsockname(fd, $0, &length) == 0)
        }
    }
    precondition(listen(fd, 2) == 0)
    DispatchQueue.global().async {
        defer { close(fd) }
        for name in ["shared.gguf", "alone.gguf"] {
            let client = accept(fd, nil, nil)
            precondition(client >= 0)
            defer { close(client) }
            var flag: Int32 = 1
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &flag, socklen_t(MemoryLayout.size(ofValue: flag)))
            var buffer = [UInt8](repeating: 0, count: 4096)
            var request = ""
            while !request.contains("\r\n\r\n") {
                let n = recv(client, &buffer, 4096, 0)
                precondition(n > 0)
                request += String(decoding: buffer.prefix(n), as: UTF8.self)
            }
            precondition(request.hasPrefix("GET /test/slow/resolve/main/\(name) "))
            let header = "HTTP/1.1 200 OK\r\nContent-Length: 409600\r\nConnection: close\r\n\r\n"
            precondition(write(client, header, header.utf8.count) == header.utf8.count)
            for index in 0..<100 {
                if write(client, buffer, 4096) < 0 {
                    precondition(name == "alone.gguf")
                    try! Data().write(to: root.appendingPathComponent("closed"))
                    return
                }
                if index == 0 { try! Data().write(to: root.appendingPathComponent(name)) }
                usleep(10_000)
            }
        }
    }
    return UInt16(bigEndian: address.sin_port)
}
