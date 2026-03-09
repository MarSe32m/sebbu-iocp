#if os(Windows)
import WinSDK

public extension IOCompletionPort {
    /// Errors thrown by ``IOCompletionPort`` operations.
    ///
    /// `IOCPError` groups together failures originating from either the Win32 API
    /// or Winsock, along with wrapper-specific error conditions such as unavailable
    /// extension functions or invalid buffer sizing.
    ///
    /// ## Discussion
    ///
    /// Some cases wrap raw system error codes:
    /// - Use ``wsaError(_:)`` for Winsock errors returned by `WSAGetLastError()`.
    /// - Use ``error(_:)`` for Win32 errors returned by `GetLastError()`.
    ///
    /// Other cases describe higher-level conditions detected by the wrapper itself.
    enum IOCPError: Error, CustomStringConvertible {
        /// A Winsock-specific error.
        ///
        /// - Parameter Int32:
        ///   The error code returned by `WSAGetLastError()`.
        ///
        /// ## Discussion
        ///
        /// This case is used for socket-related operations such as:
        /// - `AcceptEx`
        /// - `ConnectEx`
        /// - `WSASend`
        /// - `WSARecv`
        /// - `WSARecvFrom`
        /// - `setsockopt`
        ///
        /// Interpret the associated value using Winsock error constants such as
        /// `WSA_IO_PENDING`, `WSAECONNRESET`, and related socket error codes.
        case wsaError(Int32)

        /// A Win32 error.
        ///
        /// - Parameter DWORD:
        ///   The error code returned by `GetLastError()`.
        ///
        /// ## Discussion
        ///
        /// This case is used for non-Winsock Windows API failures such as:
        /// - completion port creation or association,
        /// - waiting for queued completions,
        /// - overlapped file I/O,
        /// - posting completion packets.
        ///
        /// Interpret the associated value using Win32 error constants such as
        /// `ERROR_IO_PENDING`, `ERROR_INSUFFICIENT_BUFFER`, and related system errors.
        case error(DWORD)

        /// The `AcceptEx` extension function could not be obtained for the socket.
        ///
        /// ## Discussion
        ///
        /// `AcceptEx` is a Winsock extension function that must be queried dynamically
        /// through `WSAIoctl`. This error indicates that the function pointer could
        /// not be loaded, even though the wrapper attempted to retrieve it.
        ///
        /// When this error occurs, asynchronous accepts using
        /// `accept(listenSocket:acceptSocket:addressBuffer:overlapped:)`
        /// are unavailable for the socket.
        case acceptExUnavailable

        /// The `ConnectEx` extension function could not be obtained for the socket.
        ///
        /// ## Discussion
        ///
        /// `ConnectEx` is a Winsock extension function that must be queried dynamically
        /// through `WSAIoctl`. This error indicates that the function pointer could
        /// not be loaded, even though the wrapper attempted to retrieve it.
        ///
        /// When this error occurs, asynchronous connects using
        /// `connect(socket:destination:destinationLength:overlapped:)`
        /// are unavailable for the socket.
        case connectExUnavailable

        /// A wait for a completion packet timed out before any completion arrived.
        ///
        /// ## Discussion
        ///
        /// This error is thrown by wait operations when a finite timeout expires
        /// without dequeuing a completion packet from the completion port.
        ///
        /// It corresponds to the Windows `WAIT_TIMEOUT` condition.
        case waitTimeout

        /// The current platform does not support this IOCP-based implementation.
        ///
        /// ## Discussion
        ///
        /// This case can be used when the API is referenced on a platform where
        /// Windows I/O completion ports are not available.
        case unsupportedPlatform

        /// The address buffer supplied to `AcceptEx` is too small.
        ///
        /// - Parameters:
        ///   - required: The minimum buffer size required by the operation.
        ///   - actual: The size of the buffer actually provided by the caller.
        ///
        /// ## Discussion
        ///
        /// `AcceptEx` requires enough storage for both the local and remote socket
        /// addresses, plus extra padding mandated by Winsock.
        ///
        /// This error is thrown when the buffer passed to
        /// `accept(listenSocket:acceptSocket:addressBuffer:overlapped:)`
        /// does not satisfy that minimum size requirement.
        case acceptBufferTooSmall(required: Int, actual: Int)

        /// A human-readable description of the error.
        public var description: String {
            switch self {
            case .wsaError(let code):
                return "Winsock error (WSAGetLastError): \(code) — \(Self.systemMessage(code: DWORD(bitPattern: code)))"

            case .error(let code):
                return "Windows error (GetLastError): \(code) — \(Self.systemMessage(code: code))"

            case .acceptExUnavailable:
                return "AcceptEx extension function is unavailable for this socket"

            case .connectExUnavailable:
                return "ConnectEx extension function is unavailable for this socket"

            case .waitTimeout:
                return "Waiting for IO completion timed out"

            case .unsupportedPlatform:
                return "IOCompletionPort is unsupported on this platform"

            case .acceptBufferTooSmall(let required, let actual):
                return "AcceptEx address buffer too small (required: \(required), actual: \(actual))"
            }
        }

        private static func systemMessage(code: DWORD) -> String {
            let flags: DWORD =
                DWORD(FORMAT_MESSAGE_ALLOCATE_BUFFER) |
                DWORD(FORMAT_MESSAGE_FROM_SYSTEM) |
                DWORD(FORMAT_MESSAGE_IGNORE_INSERTS)

            var buffer: UnsafeMutablePointer<WCHAR>? = nil

            let length = withUnsafeMutablePointer(to: &buffer) { bufferPointer in
                bufferPointer.withMemoryRebound(to: WCHAR.self, capacity: 1) { widePointer in
                    FormatMessageW(
                        flags,
                        nil,
                        code,
                        0,
                        widePointer,
                        0,
                        nil
                    )
                }
            }

            guard length > 0, let buffer else {
                return "Unknown error"
            }

            defer {
                _ = LocalFree(HLOCAL(buffer))
            }

            let message = String(decodingCString: buffer, as: UTF16.self)
            return trimASCIIWhitespaceAndNewlines(message)
        }

        private static func trimASCIIWhitespaceAndNewlines(_ string: String) -> String {
            var start = string.startIndex
            var end = string.endIndex

            while start < end {
                let c = string[start]
                if c == " " || c == "\t" || c == "\n" || c == "\r" {
                    start = string.index(after: start)
                } else {
                    break
                }
            }

            while start < end {
                let i = string.index(before: end)
                let c = string[i]
                if c == " " || c == "\t" || c == "\n" || c == "\r" {
                    end = i
                } else {
                    break
                }
            }

            return String(string[start..<end])
        }
    }
}
#else
public extension IOCompletionPort {
    enum IOCPError: Error {
        case unsupportedPlatform
    }
}
#endif