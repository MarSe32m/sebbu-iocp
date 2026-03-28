#if os(Windows)
import SebbuIOCP
import WinSDK
import Foundation

func readFileExample(usingWaitMany: Bool) throws {
    let iocp: IOCompletionPort = try IOCompletionPort(numberOfConcurrentThreads: 2)
    let file = CreateFileA("Package.swift", GENERIC_READ, DWORD(FILE_SHARE_READ), nil, DWORD(OPEN_EXISTING), DWORD(FILE_ATTRIBUTE_NORMAL | FILE_FLAG_OVERLAPPED), nil)!
    defer { CloseHandle(file) }
    try iocp.associate(file)
    let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 128, alignment: 1)
    var offset: UInt64 = 0
    var overlapped = OVERLAPPED()
    let _ = try iocp.readFile(handle: file, buffer: buffer, bytesRead: nil, offset: offset, overlapped: &overlapped)
    if usingWaitMany {
        var done = false
        while !done {
            try withUnsafeTemporaryAllocation(of: IOCompletionPort.Completion.self, capacity: 2) { completionBuffer in 
                var outputSpan = OutputSpan(buffer: completionBuffer, initializedCount: 0)
                try iocp.wait(into: &outputSpan)
                var span = outputSpan.mutableSpan
                for i in span.indices {
                    if span[i].wasError {
                        var bytesTransferred: DWORD = 0
                        if let overlapped = span[i].overlapped.take() {
                            let ok = GetOverlappedResult(file, overlapped, &bytesTransferred, false)
                            if !ok { 
                                let err = GetLastError()
                                if err == ERROR_HANDLE_EOF { done = true}
                                else { print("Error:", err) }
                            }
                        }
                    } else {
                        if let overlapped = span[i].overlapped.take() {
                            offset += UInt64(span[i].bytes)
                            //if span[i].bytes < buffer.count || span[i].bytes == 0 { 
                            //    done = true
                            //    continue
                            //}
                            let _ = try iocp.readFile(handle: file, buffer: buffer, bytesRead: nil, offset: offset, overlapped: overlapped)
                        }
                    }
                }
                let _ = outputSpan.finalize(for: completionBuffer)
            }
            
        }
    } else {
        while true {
            var completion = try iocp.wait()
            if completion.wasError {
                let err = GetLastError()
                if err == ERROR_HANDLE_EOF {
                    break
                } 
                print("Error:", GetLastError())
            }
            if let overlapped = completion.overlapped.take() {
                offset += UInt64(completion.bytes)
                //if completion.bytes < buffer.count { break }
                //if completion.bytes == 0 { break }
                let _ = try iocp.readFile(handle: file, buffer: buffer, bytesRead: nil, offset: offset, overlapped: overlapped)
            }
        }
    }
    
    print("Reading done! Bytes read: \(offset)")
}
#endif
