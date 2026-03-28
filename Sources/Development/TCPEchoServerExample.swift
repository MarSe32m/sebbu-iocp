#if os(Windows)
import SebbuIOCP
import Foundation
import WinSDK

fileprivate func clientFunction() {
    let socket = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP.rawValue)
    if socket < 0 { fatalError("Failed to create socket") }

    var serverAddress = sockaddr_in()
    serverAddress.sin_family = .init(AF_INET)
    serverAddress.sin_port = htons(25565)
    serverAddress.sin_addr.S_un.S_addr = htonl(.init(INADDR_LOOPBACK))
    
    let res = withUnsafePointer(to: &serverAddress) { ptr in 
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { addr in 
            connect(socket, addr, Int32(MemoryLayout<sockaddr_in>.size))
        }
    }
    if res < 0 { fatalError("Failed to connect to server") }

    Thread.detachNewThread {
        var buffer: [UInt8] = .init(repeating: 0, count: 4096)
        while true {
            let bytesReceived = buffer.withUnsafeMutableBytes { buffer in 
                recv(socket, buffer.baseAddress, Int32(buffer.count), 0)
            }
            // EOF = server closed connection
            if bytesReceived <= 0 { break }
            print("Bytes received \(bytesReceived):", buffer[0..<Int(bytesReceived)])
        }
    }

    while let line = readLine() {
        let bytesSent = line.utf8Span.span.bytes.withUnsafeBytes { buffer in 
            withUnsafePointer(to: serverAddress) { pointer in 
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { addr in 
                    send(socket, buffer.baseAddress, Int32(buffer.count), 0)
                }
            }
        }
        print(bytesSent)
    }
    if closesocket(socket) != 0 {
        fatalError("Failed to close socket")
    }
    print("Done!")
}

fileprivate func createIPv4Socket(port: UInt16 = 0) -> SOCKET {
    let socket = WSASocketW(AF_INET, SOCK_STREAM, IPPROTO_TCP.rawValue, nil, 0, DWORD(WSA_FLAG_OVERLAPPED))
    var localAddress = sockaddr_in()
    localAddress.sin_family =  .init(AF_INET)
    localAddress.sin_port = htons(port)
    localAddress.sin_addr.S_un.S_addr = htonl(INADDR_ANY)

    let res = withUnsafePointer(to: &localAddress) { ptr in 
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { addr in 
            bind(socket, addr, Int32(MemoryLayout<sockaddr_in>.size))
        }
    }
    if res < 0 {
        print(WSAGetLastError(), GetLastError())
        fatalError("Failed to bind socket")
    }
    return socket
}

class BagOfBytes {
    let buffer: UnsafeMutableRawBufferPointer
    let _wsaBuf: UnsafeMutableBufferPointer<WSABUF>

    var wsaBufForReceiving: UnsafeMutableBufferPointer<WSABUF> {
        _wsaBuf[0].buf = UnsafeMutableRawPointer(buffer.baseAddress! + writerIndex)?.assumingMemoryBound(to: CHAR.self)
        _wsaBuf[0].len = UInt32(buffer.count - writerIndex)
        return _wsaBuf
    }

    var wsaBufForSending: UnsafeBufferPointer<WSABUF> {
        _wsaBuf[0].buf = UnsafeMutableRawPointer(buffer.baseAddress! + readerIndex)?.assumingMemoryBound(to: CHAR.self)
        _wsaBuf[0].len = UInt32(count)
        return .init(_wsaBuf)
    }

    var readerIndex: Int = 0
    var writerIndex: Int = 0

    var count: Int { writerIndex - readerIndex }
    var isFull: Bool { writerIndex == buffer.count }

    init(byteCount: Int) {
        buffer = .allocate(byteCount: byteCount, alignment: 1)
        _wsaBuf = .allocate(capacity: 1)
        _wsaBuf.initializeElement(at: 0, to: WSABUF())
    }

    func resetIndices() {
        readerIndex = 0
        writerIndex = 0
    }

    deinit {
        buffer.deallocate()
        _wsaBuf.deallocate()
    }
}

fileprivate enum ConnectionState {
    case sending(buffer: BagOfBytes)
    case receiving(buffer: BagOfBytes)
}

func tcpEchoServerExample() throws {
    let bufferSize = 1024
    let iocp = try IOCompletionPort(numberOfConcurrentThreads: 1)
    let listenSocket = createIPv4Socket(port: 25565)
    if listen(listenSocket, 128) != 0 { fatalError("Failed to listen \(WSAGetLastError())") }
    try iocp.associate(listenSocket, key: listenSocket)
    var connections: [SOCKET: ConnectionState] = [:]

    var acceptSocket = WSASocketW(AF_INET, SOCK_STREAM, IPPROTO_TCP.rawValue, nil, 0, DWORD(WSA_FLAG_OVERLAPPED))
    let addressBuffer: UnsafeMutableRawBufferPointer = .allocate(byteCount: (MemoryLayout<sockaddr_storage>.size + 16) * 2, alignment: 1)
    var acceptOverlap: OVERLAPPED = OVERLAPPED()
    let _ = try iocp.accept(listenSocket: listenSocket, acceptSocket: acceptSocket, addressBuffer: addressBuffer, overlapped: &acceptOverlap)
    Thread.detachNewThread {
        clientFunction()
    }
    print("Listening")
    while true {
        let completion = try iocp.wait()
        if completion.key == listenSocket {
            print(acceptSocket, "connected.")
            // Finish accept
            try iocp.finishAccept(listenSocket: listenSocket, acceptSocket: acceptSocket, key: acceptSocket)
            
            // Post a receive
            let bagOfBytes = BagOfBytes(byteCount: bufferSize)
            connections[acceptSocket] = .receiving(buffer: bagOfBytes)
            let overlapped = UnsafeMutablePointer<OVERLAPPED>.allocate(capacity: 1)
            overlapped.initialize(to: OVERLAPPED())
            let _ = try iocp.receive(socket: acceptSocket, buffers: bagOfBytes.wsaBufForReceiving, bytesReceived: nil, flags: 0, overlapped: overlapped)

            // Post new accept
            acceptSocket = WSASocketW(AF_INET, SOCK_STREAM, IPPROTO_TCP.rawValue, nil, 0, DWORD(WSA_FLAG_OVERLAPPED))
            acceptOverlap = OVERLAPPED()
            let _ = try iocp.accept(listenSocket: listenSocket, acceptSocket: acceptSocket, addressBuffer: addressBuffer, overlapped: &acceptOverlap)
        } else {
            let socket = completion.key
            guard let connectionState = connections[socket] else {
                completion.overlapped?.deinitialize(count: 1)
                completion.overlapped?.deallocate()
                continue
            }
            guard let overlapped = completion.overlapped else {
                fatalError()
            }
            if completion.wasError {
                connections.removeValue(forKey: socket)
                closesocket(socket)
                overlapped.deallocate()
                print(socket, "disconnected.")
                continue
            }
            overlapped.initialize(to: OVERLAPPED())
            switch connectionState {
                case .receiving(let buffer):
                    if completion.bytes == 0 {
                        connections.removeValue(forKey: socket)
                        print(socket, "disconnected.")
                        continue
                    }
                    buffer.writerIndex = completion.bytes
                    buffer.readerIndex = 0
                    connections[socket] = .sending(buffer: buffer)
                    var bytesSent: UInt32 = 0
                    let result = try iocp.send(socket: socket, buffers: buffer.wsaBufForSending, bytesSent: &bytesSent, flags: 0, overlapped: overlapped)
                    if result == .completed {
                        print("Send completed synchronously")
                    }
                case .sending(let buffer):
                    buffer.readerIndex += completion.bytes
                    if buffer.count > 0 {
                        var bytesSent: UInt32 = 0
                        let result = try iocp.send(socket: socket, buffers: buffer.wsaBufForSending, bytesSent: &bytesSent, flags: 0, overlapped: overlapped)
                        if result == .completed {
                            print("Send completed synchronously")
                        }
                        continue
                    }
                    buffer.resetIndices()
                    connections[socket] = .receiving(buffer: buffer)
                    var bytesReceived: UInt32 = 0
                    let result = try iocp.receive(socket: socket, buffers: buffer.wsaBufForReceiving, bytesReceived: &bytesReceived, flags: 0, overlapped: overlapped)
                    if result == .completed {
                        print("Receive completed synchronously")
                    }
            }
        }
    }
}
#endif
