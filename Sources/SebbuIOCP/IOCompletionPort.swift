#if os(Windows)
import WinSDK

/// A wrapper around a Windows I/O Completion Port (IOCP).
///
/// `IOCompletionPort` provides a Swift interface for submitting and receiving
/// asynchronous I/O completions from Windows handles such as sockets, files,
/// and other overlapped I/O objects.
///
/// Use an instance of this type to:
/// - create a completion port,
/// - associate sockets or handles with it,
/// - start overlapped operations,
/// - wait for completion notifications,
/// - manually post user-defined completion packets.
///
/// The type is marked `@unchecked Sendable` because the underlying Windows
/// completion port handle is safe to share across threads, but Swift cannot
/// verify that automatically.
///
/// ## Overview
///
/// A typical workflow looks like this:
///
/// 1. Create an `IOCompletionPort`.
/// 2. Create one or more overlapped sockets or handles.
/// 3. Associate those handles with the completion port using ``associate(_:key:)``.
/// 4. Start asynchronous I/O such as ``send(socket:buffers:flags:overlapped:)``
///    or ``readFile(handle:buffer:offset:overlapped:)``.
/// 5. Call ``wait(timeout:)`` or ``wait(into:timeout:)`` to retrieve completions.
///
/// Each completion is reported as an instance of ``Completion``.
///
/// ## Notes
///
/// - Handles and sockets must generally be opened for overlapped I/O in order
///   to be used correctly with IOCP.
/// - Completion delivery is governed by the Windows I/O completion port model,
///   including API-specific rules for when completion packets are queued.
/// - The caller is responsible for allocating and managing the lifetime of any
///   `OVERLAPPED` values passed into the API.
public final class IOCompletionPort: @unchecked Sendable {
    @usableFromInline
    internal let handle: HANDLE

    /// Creates a new I/O completion port.
    ///
    /// - Parameter numberOfConcurrentThreads:
    ///   The maximum number of runnable threads the system should allow to
    ///   process packets for this completion port concurrently.
    ///
    ///   Pass `0` to let the system choose a default based on the number of
    ///   processors.
    ///
    /// - Throws: `IOCPError.error` if the completion port cannot be created.
    ///
    /// ## Discussion
    ///
    /// This initializer creates a brand new completion port that is not yet
    /// associated with any file handle or socket. Use `associate(_:key:)`
    /// afterward to attach I/O objects to the port.
    public init(numberOfConcurrentThreads: Int = 0) throws(IOCPError) {
        guard let handle = CreateIoCompletionPort(INVALID_HANDLE_VALUE, nil, 0, DWORD(numberOfConcurrentThreads)) else {
            throw IOCPError.error(DWORD(GetLastError()))
        }
        self.handle = handle
    }

    deinit { CloseHandle(handle) }

    @inlinable
    internal final func timeoutMilliseconds(_ timeout: Duration?) -> DWORD {
        guard let timeout else { return INFINITE }
        let ms = timeout.attoseconds / 1_000_000_000_000_000
        if ms >= Int128(UInt64(INFINITE)) { return INFINITE }
        return DWORD(ms)
    }

    @inlinable
    internal static func requiredAcceptExAddressBufferSize() -> Int {
        let addressSize = MemoryLayout<sockaddr_storage>.size + 16
        return addressSize * 2
    }

    /// Waits for a single completion packet to be dequeued from the completion port.
    ///
    /// - Parameter timeout:
    ///   The maximum amount of time to wait for a completion.
    ///   Pass `nil` to wait indefinitely.
    ///
    /// - Returns: A ``Completion`` describing the completed operation.
    ///
    /// - Throws:
    ///   - `IOCPError.waitTimeout` if the timeout expires before a completion arrives.
    ///   - `IOCPError.error` if the wait fails for another Windows error.
    ///
    /// ## Discussion
    ///
    /// This method wraps `GetQueuedCompletionStatus`.
    ///
    /// The returned ``Completion`` contains:
    /// - the number of bytes transferred,
    /// - the completion key associated with the handle,
    /// - the `OVERLAPPED` pointer for the operation,
    /// - the operation status code reported by Windows.
    ///
    /// A completion may represent either a successful or failed I/O operation.
    /// Check ``Completion/status`` or ``Completion/wasError`` to determine whether
    /// the underlying operation completed with an error.
    @inlinable
    public final func wait(timeout: Duration? = nil) throws(IOCPError) -> Completion {
        var bytes: DWORD = 0
        var key: ULONG_PTR = 0
        var overlapped: UnsafeMutablePointer<OVERLAPPED>? = nil
        let timeout = timeoutMilliseconds(timeout)
        let ok = GetQueuedCompletionStatus(handle, &bytes, &key, &overlapped, timeout)
        let hasOverlapped = overlapped != nil
        if !ok && !hasOverlapped {
            let err = GetLastError()
            if err == WAIT_TIMEOUT { throw IOCPError.waitTimeout }
            throw IOCPError.error(err)
        }
        let status = UInt32(truncatingIfNeeded: overlapped?.pointee.Internal ?? 0)
        return Completion(bytes: Int(bytes), key: key, overlapped: overlapped, status: status)
    }

    /// Waits for multiple completion packets and appends them into a caller-provided span.
    ///
    /// - Parameters:
    ///   - span:
    ///     The destination buffer that receives dequeued completions.
    ///     If the span is already full, this method returns immediately.
    ///   - timeout:
    ///     The maximum amount of time to wait for at least one completion.
    ///     Pass `nil` to wait indefinitely.
    ///
    /// - Throws:
    ///   - `IOCPError.waitTimeout` if the timeout expires before a completion arrives.
    ///   - `IOCPError.error` if the underlying Windows call fails for another reason.
    ///
    /// ## Discussion
    ///
    /// This method wraps `GetQueuedCompletionStatusEx` and may dequeue more than
    /// one completion at a time, appending each completion to `span`.
    ///
    /// The number of appended completions depends on:
    /// - how many packets are currently available,
    /// - the remaining capacity of `span`,
    /// - the behavior of the Windows scheduler.
    ///
    /// This method is useful when batching completion retrieval for higher throughput.
    @inlinable
    public final func wait(into span: inout OutputSpan<Completion>, timeout: Duration? = nil) throws(IOCPError) {
        if span.isFull { return }
        let timeout = timeoutMilliseconds(timeout)
        try withUnsafeTemporaryAllocation(of: OVERLAPPED_ENTRY.self, capacity: span.capacity) { (buffer) throws(IOCPError) -> Void in
            var entriesRemoved: UInt32 = 0
            let ok = GetQueuedCompletionStatusEx(handle, buffer.baseAddress, UInt32(buffer.count), &entriesRemoved, timeout, false)
            if !ok {
                let err = GetLastError()
                if err == WAIT_TIMEOUT { throw IOCPError.waitTimeout }
                throw IOCPError.error(err)
            }
            for i in 0..<Int(entriesRemoved) {
                let entry = buffer[i]
                let status = UInt32(truncatingIfNeeded: entry.lpOverlapped?.pointee.Internal ?? 0)
                let completion = Completion(
                    bytes: Int(entry.dwNumberOfBytesTransferred),
                    key: entry.lpCompletionKey,
                    overlapped: entry.lpOverlapped,
                    status: status
                )
                span.append(completion)
            }
        }
    }

    /// Associates a Winsock socket with this completion port.
    ///
    /// - Parameters:
    ///   - socket: The socket to associate.
    ///   - key:
    ///     A user-defined completion key that will be returned in
    ///     ``Completion/key`` for completions originating from this socket.
    ///
    /// - Throws: `IOCPError.error` if the association fails.
    ///
    /// ## Discussion
    ///
    /// The socket should typically be created with overlapped I/O enabled.
    /// Once associated, asynchronous operations started on the socket may
    /// deliver completion packets to this port.
    @inlinable
    public final func associate(_ socket: SOCKET, key: UInt64 = 0) throws(IOCPError) {
        let handle = HANDLE(bitPattern: UInt(socket))
        try associate(handle, key: key)
    }

    /// Associates an arbitrary Windows handle with this completion port.
    ///
    /// - Parameters:
    ///   - handle: The handle to associate, such as a file, pipe, or other I/O handle.
    ///   - key:
    ///     A user-defined completion key that will be returned in
    ///     ``Completion/key`` for completions originating from this handle.
    ///
    /// - Throws: `IOCPError.error` if the association fails.
    ///
    /// ## Discussion
    ///
    /// The handle must support overlapped I/O to participate in completion-port-based
    /// asynchronous operations.
    @inlinable
    public final func associate(_ handle: HANDLE, key: UInt64 = 0) throws(IOCPError) {
        if CreateIoCompletionPort(handle, self.handle, key, 0) == nil {
            throw IOCPError.error(GetLastError())
        }
    }

    @inlinable
    internal final func associate(_ handle: HANDLE?, key: UInt64 = 0) throws(IOCPError) {
        if CreateIoCompletionPort(handle, self.handle, key, 0) == nil {
            throw IOCPError.error(GetLastError())
        }
    }

    @inlinable
    internal func loadAcceptEx(for socket: SOCKET) throws(IOCPError) -> LPFN_ACCEPTEX {
        var acceptExPtr: LPFN_ACCEPTEX? = nil
        // Following line corresponds to this C code: GUID guidAcceptEx = WSAID_ACCEPTEX;
        var guidAcceptEx = GUID(Data1: 0xb5367df1, Data2: 0xcbac, Data3: 0x11cf, Data4: (0x95, 0xca, 0x00, 0x80, 0x5f, 0x48, 0xa1, 0x92))
        var bytes: DWORD = 0
        // The following is defined as a too complicated macro for ClangImporter to import directly
        let SIO_GET_EXTENSION_FUNCTION_POINTER: DWORD = 0xc8000006
        let result = WSAIoctl(
            socket,
            SIO_GET_EXTENSION_FUNCTION_POINTER,
            &guidAcceptEx,
            DWORD(MemoryLayout.size(ofValue: guidAcceptEx)),
            &acceptExPtr,
            DWORD(MemoryLayout.size(ofValue: acceptExPtr)),
            &bytes,
            nil,
            nil
        )
        if result == SOCKET_ERROR {
            throw IOCPError.wsaError(WSAGetLastError())
        }
        guard let acceptExPtr else {
            throw IOCPError.acceptExUnavailable
        }
        return acceptExPtr
    }

    /// Starts an asynchronous accept operation using `AcceptEx`.
    ///
    /// - Parameters:
    ///   - listenSocket: A listening socket.
    ///   - acceptSocket:
    ///     A socket that will receive the accepted connection.
    ///     The caller is responsible for creating this socket beforehand.
    ///   - addressBuffer:
    ///     A mutable buffer that receives the local and remote socket addresses.
    ///     The buffer must be large enough to store both addresses plus the extra
    ///     padding required by `AcceptEx`.
    ///   - overlapped:
    ///     The `OVERLAPPED` structure used for the operation.
    ///
    /// - Throws:
    ///   - `IOCPError.error` if `addressBuffer` is too small.
    ///   - `IOCPError.wsaError` if the operation fails immediately with an error
    ///     other than `WSA_IO_PENDING`.
    ///   - `IOCPError.acceptExUnavailable` if the extension function pointer cannot be obtained.
    ///
    /// ## Discussion
    ///
    /// This method initiates an overlapped accept operation. If the function returns
    /// with `WSA_IO_PENDING`, the operation has been successfully queued and its
    /// completion will later be delivered to the completion port.
    ///
    /// After the accept completes successfully, call `finishAccept(listenSocket:acceptSocket:key:)`
    /// before using the accepted socket normally.
    ///
    /// The address buffer must have room for two socket addresses plus 16 bytes of
    /// extra storage for each address, matching the requirements of `AcceptEx`.
    public final func accept(
        listenSocket: SOCKET,
        acceptSocket: SOCKET,
        addressBuffer: UnsafeMutableRawBufferPointer,
        overlapped: UnsafeMutablePointer<OVERLAPPED>
    ) throws(IOCPError) -> SubmissionResult {
        let AcceptEx = try loadAcceptEx(for: listenSocket)
        let addressSize = MemoryLayout<sockaddr_storage>.size + 16
        let bufferSize = Self.requiredAcceptExAddressBufferSize()
        if addressBuffer.count < bufferSize {
            throw IOCPError.acceptBufferTooSmall(required: bufferSize, actual: addressBuffer.count)
        }
        var bytes: DWORD = 0
        let result: WindowsBool = AcceptEx(
            listenSocket,
            acceptSocket,
            addressBuffer.baseAddress,
            0,
            DWORD(addressSize),
            DWORD(addressSize),
            &bytes,
            overlapped
        )
        if !result.boolValue {
            let err = WSAGetLastError()
            if err != WSA_IO_PENDING {
                throw IOCPError.wsaError(err)
            }
            return .enqueued
        }
        return .completed
    }

    /// Finalizes a socket that has been accepted with `accept(listenSocket:acceptSocket:addressBuffer:overlapped:)`.
    ///
    /// - Parameters:
    ///   - listenSocket: The listening socket used for the accept operation.
    ///   - acceptSocket: The accepted socket.
    ///   - key:
    ///     The completion key to associate with the accepted socket when it is
    ///     registered with this completion port.
    ///
    /// - Throws:
    ///   - `IOCPError.wsaError` if the accepted socket cannot be updated with
    ///     `SO_UPDATE_ACCEPT_CONTEXT`.
    ///   - `IOCPError.error` if associating the accepted socket with the completion
    ///     port fails.
    ///
    /// ## Discussion
    ///
    /// This method performs the post-accept setup required by Winsock and then
    /// associates the accepted socket with this completion port.
    ///
    /// If this method throws after the accept completed, the caller is generally
    /// responsible for closing `acceptSocket`.
    public final func finishAccept(
        listenSocket: SOCKET,
        acceptSocket: SOCKET,
        key: UInt64
    ) throws(IOCPError) {
        let result = withUnsafeBytes(of: listenSocket) { listenSocketPointer in
            setsockopt(
                acceptSocket,
                SOL_SOCKET,
                SO_UPDATE_ACCEPT_CONTEXT,
                listenSocketPointer.baseAddress,
                Int32(MemoryLayout<SOCKET>.size)
            )
        }
        if result == SOCKET_ERROR {
            // Now the user should close the acceptSocket
            throw IOCPError.wsaError(WSAGetLastError())
        }
        try associate(acceptSocket, key: key)
    }

    @inlinable
    internal func loadConnectEx(for socket: SOCKET) throws(IOCPError) -> LPFN_CONNECTEX {
        var connectExPtr: LPFN_CONNECTEX? = nil
        // Following line correponds to this C code: GUID guidConnectEx = WSAID_CONNECTEX;
        var guidConnectEx = GUID(Data1: 0x25a207b9, Data2: 0xddf3, Data3: 0x4660, Data4: (0x8e, 0xe9, 0x76, 0xe5, 0x8c, 0x74, 0x06, 0x3e))
        var bytes: DWORD = 0
        // The following is defined as a too complicated macro for ClangImporter to import directly
        let SIO_GET_EXTENSION_FUNCTION_POINTER: DWORD = 0xc8000006
        let result = WSAIoctl(
            socket,
            SIO_GET_EXTENSION_FUNCTION_POINTER,
            &guidConnectEx,
            DWORD(MemoryLayout.size(ofValue: guidConnectEx)),
            &connectExPtr,
            DWORD(MemoryLayout.size(ofValue: connectExPtr)),
            &bytes,
            nil,
            nil
        )
        if result == SOCKET_ERROR {
            throw IOCPError.wsaError(WSAGetLastError())
        }
        guard let connectExPtr else {
            throw IOCPError.connectExUnavailable
        }
        return connectExPtr
    }

    /// Starts an asynchronous connect operation using `ConnectEx`.
    ///
    /// - Parameters:
    ///   - socket: The socket that will initiate the connection.
    ///   - destination: The destination socket address.
    ///   - destinationLength: The size, in bytes, of the destination address.
    ///   - overlapped: The `OVERLAPPED` structure used for the operation.
    ///
    /// - Throws:
    ///   - `IOCPError.wsaError` if the operation fails immediately with an error
    ///     other than `WSA_IO_PENDING`.
    ///   - `IOCPError.connectExUnavailable` if the extension function pointer cannot be obtained.
    ///
    /// ## Discussion
    ///
    /// This method initiates an overlapped connect operation. If it returns with
    /// `WSA_IO_PENDING`, the connection attempt has been successfully queued and
    /// will later complete through the completion port.
    ///
    /// After a successful completion, call `finishConnect(socket:)` before using
    /// the socket for normal I/O.
    public final func connect(
        socket: SOCKET,
        destination: UnsafePointer<sockaddr_storage>,
        destinationLength: Int,
        overlapped: UnsafeMutablePointer<OVERLAPPED>
    ) throws(IOCPError) -> SubmissionResult {
        let ConnectEx = try loadConnectEx(for: socket)
        let result: WindowsBool = destination.withMemoryRebound(to: sockaddr.self, capacity: 1) { destinationPointer in
            ConnectEx(socket, destinationPointer, Int32(destinationLength), nil, 0, nil, overlapped)
        }
        if !result.boolValue {
            let err = WSAGetLastError()
            if err != WSA_IO_PENDING {
                throw IOCPError.wsaError(err)
            }
            return .enqueued
        }
        return .completed
    }

    /// Finalizes a socket that has connected using `connect(socket:destination:destinationLength:overlapped:)`.
    ///
    /// - Parameter socket: The connected socket.
    ///
    /// - Throws: `IOCPError.wsaError` if `SO_UPDATE_CONNECT_CONTEXT` fails.
    ///
    /// ## Discussion
    ///
    /// Winsock requires this step after a successful `ConnectEx` operation before
    /// certain socket operations behave as expected.
    ///
    /// If this method throws, the caller is generally responsible for closing
    /// the socket.
    public final func finishConnect(
        socket: SOCKET
    ) throws(IOCPError) {
        var option: Int32 = 0
        let result = setsockopt(socket, SOL_SOCKET, SO_UPDATE_CONNECT_CONTEXT, &option, Int32(MemoryLayout<Int32>.size))
        if result == SOCKET_ERROR {
            // User should close the socket
            throw IOCPError.wsaError(WSAGetLastError())
        }
    }

    /// Starts an asynchronous send operation on a connected socket.
    ///
    /// - Parameters:
    ///   - socket: The destination socket.
    ///   - buffers: One or more buffers containing the bytes to send.
    ///   - flags: Winsock send flags.
    ///   - overlapped: The `OVERLAPPED` structure used for the operation.
    ///
    /// - Throws: `IOCPError.wsaError` if the call fails immediately with an error
    ///   other than `WSA_IO_PENDING`.
    ///
    /// ## Discussion
    ///
    /// This method wraps `WSASend`. A return of `WSA_IO_PENDING` is treated as
    /// successful initiation of an asynchronous operation.
    ///
    /// The caller must ensure that the memory referenced by `buffers` remains valid
    /// until the send operation completes.
    public final func send(
        socket: SOCKET,
        buffers: UnsafeBufferPointer<WSABUF>,
        bytesSent: UnsafeMutablePointer<UInt32>?,
        flags: UInt32,
        overlapped: UnsafeMutablePointer<OVERLAPPED>
    ) throws(IOCPError) -> SubmissionResult {
        let result = WSASend(socket, .init(mutating: buffers.baseAddress), DWORD(buffers.count), bytesSent, flags, overlapped, nil)
        if result == SOCKET_ERROR {
            let err = WSAGetLastError()
            if err != WSA_IO_PENDING { throw IOCPError.wsaError(WSAGetLastError()) }
            return .enqueued
        }
        return .completed
    }

    /// Starts an asynchronous datagram send operation to a specific destination address.
    ///
    /// - Parameters:
    ///   - socket: The socket used to send the datagram.
    ///   - buffers: One or more buffers containing the bytes to send.
    ///   - flags: Winsock send flags.
    ///   - address: The destination socket address.
    ///   - addressLength: The size, in bytes, of `address`.
    ///   - overlapped: The `OVERLAPPED` structure used for the operation.
    ///
    /// - Throws: `IOCPError.wsaError` if the call fails immediately with an error
    ///   other than `WSA_IO_PENDING`.
    ///
    /// ## Discussion
    ///
    /// This method wraps `WSASendTo`. A return of `WSA_IO_PENDING` indicates that
    /// the operation was successfully queued for asynchronous completion.
    ///
    /// The caller must keep the buffer memory valid until completion.
    public final func send(
        socket: SOCKET,
        buffers: UnsafeBufferPointer<WSABUF>,
        bytesSent: UnsafeMutablePointer<UInt32>?,
        flags: UInt32,
        address: UnsafePointer<sockaddr>,
        addressLength: Int,
        overlapped: UnsafeMutablePointer<OVERLAPPED>
    ) throws(IOCPError) -> SubmissionResult {
        let result = WSASendTo(socket, .init(mutating: buffers.baseAddress), DWORD(buffers.count), bytesSent, flags, address, Int32(addressLength), overlapped, nil)
        if result == SOCKET_ERROR {
            let err = WSAGetLastError()
            if err != WSA_IO_PENDING { throw IOCPError.wsaError(WSAGetLastError()) }
            return .enqueued
        }
        return .completed
    }

    /// Starts an asynchronous receive operation on a socket.
    ///
    /// - Parameters:
    ///   - socket: The socket to receive from.
    ///   - buffers: One or more writable buffers that receive incoming bytes.
    ///   - flags: Winsock receive flags.
    ///   - overlapped: The `OVERLAPPED` structure used for the operation.
    ///
    /// - Throws: `IOCPError.wsaError` if the call fails immediately with an error
    ///   other than `WSA_IO_PENDING`.
    ///
    /// ## Discussion
    ///
    /// This method wraps `WSARecv`. A return of `WSA_IO_PENDING` indicates that
    /// the receive operation was successfully queued for asynchronous completion.
    ///
    /// The caller must ensure that the storage referenced by `buffers` remains valid
    /// until completion.
    public final func receive(
        socket: SOCKET,
        buffers: UnsafeMutableBufferPointer<WSABUF>,
        bytesReceived: UnsafeMutablePointer<UInt32>?,
        flags: UInt32,
        overlapped: UnsafeMutablePointer<OVERLAPPED>
    ) throws(IOCPError) -> SubmissionResult {
        var flags = flags
        let result = WSARecv(socket, buffers.baseAddress, DWORD(buffers.count), bytesReceived, &flags, overlapped, nil)
        if result == SOCKET_ERROR {
            let err = WSAGetLastError()
            if err != WSA_IO_PENDING { throw IOCPError.wsaError(WSAGetLastError()) }
            return .enqueued
        }
        return .completed
    }

    /// Starts an asynchronous receive-from operation on a datagram socket.
    ///
    /// - Parameters:
    ///   - socket: The socket to receive from.
    ///   - buffers: One or more writable buffers that receive incoming bytes.
    ///   - flags: Winsock receive flags.
    ///   - address:
    ///     A writable buffer that receives the source address of the datagram.
    ///   - addressLength:
    ///     On input, the size of `address`; on output, the actual size of the
    ///     received address.
    ///   - overlapped: The `OVERLAPPED` structure used for the operation.
    ///
    /// - Throws: `IOCPError.wsaError` if the call fails immediately with an error
    ///   other than `WSA_IO_PENDING`.
    ///
    /// ## Discussion
    ///
    /// This method wraps `WSARecvFrom`. A return of `WSA_IO_PENDING` indicates that
    /// the operation was successfully queued for asynchronous completion.
    ///
    /// The caller must keep both the receive buffers and address storage valid
    /// until the operation completes.
    public final func receiveFrom(
        socket: SOCKET,
        buffers: UnsafeMutableBufferPointer<WSABUF>,
        bytesReceived: UnsafeMutablePointer<UInt32>?,
        flags: UInt32,
        address: UnsafeMutablePointer<sockaddr_storage>,
        addressLength: UnsafeMutablePointer<Int32>,
        overlapped: UnsafeMutablePointer<OVERLAPPED>
    ) throws(IOCPError) -> SubmissionResult {
        var flags = flags
        let result = address.withMemoryRebound(to: sockaddr.self, capacity: 1) { addressPointer in
            WSARecvFrom(socket, buffers.baseAddress, DWORD(buffers.count), bytesReceived, &flags, addressPointer, addressLength, overlapped, nil)
        }
        if result == SOCKET_ERROR {
            let err = WSAGetLastError()
            if err != WSA_IO_PENDING { throw IOCPError.wsaError(WSAGetLastError()) }
            return .enqueued
        }
        return .completed
    }

    /// Starts an asynchronous file read at a specific byte offset.
    ///
    /// - Parameters:
    ///   - handle: The file handle to read from.
    ///   - buffer: The destination buffer that receives the file data.
    ///   - offset: The byte offset within the file where reading begins.
    ///   - overlapped: The `OVERLAPPED` structure used for the operation.
    ///
    /// - Throws: `IOCPError.error` if the call fails immediately with an error
    ///   other than `ERROR_IO_PENDING`.
    ///
    /// ## Discussion
    ///
    /// This method wraps `ReadFile` for overlapped I/O. The provided `offset`
    /// is written into `overlapped.Offset` and `overlapped.OffsetHigh` before
    /// the operation is started.
    ///
    /// The caller must ensure that `buffer` remains valid until the operation completes.
    public final func readFile(
        handle: HANDLE,
        buffer: UnsafeMutableRawBufferPointer,
        bytesRead: UnsafeMutablePointer<UInt32>?,
        offset: UInt64,
        overlapped: UnsafeMutablePointer<OVERLAPPED>
    ) throws(IOCPError) -> SubmissionResult {
        let offsetLow = DWORD(offset & 0xFFFFFFFF)
        let offsetHigh = DWORD((offset >> 32) & 0xFFFFFFFF)
        overlapped.pointee.Offset = offsetLow
        overlapped.pointee.OffsetHigh = offsetHigh
        let result = ReadFile(handle, buffer.baseAddress, DWORD(buffer.count), bytesRead, overlapped)
        if !result {
            let error = GetLastError()
            if error != ERROR_IO_PENDING {
                throw IOCPError.error(error)
            }
            return .enqueued
        }
        return .completed
    }

    /// Starts an asynchronous file write at a specific byte offset.
    ///
    /// - Parameters:
    ///   - handle: The file handle to write to.
    ///   - buffer: The source buffer containing the bytes to write.
    ///   - offset: The byte offset within the file where writing begins.
    ///   - overlapped: The `OVERLAPPED` structure used for the operation.
    ///
    /// - Throws: `IOCPError.error` if the call fails immediately with an error
    ///   other than `ERROR_IO_PENDING`.
    ///
    /// ## Discussion
    ///
    /// This method wraps `WriteFile` for overlapped I/O. The provided `offset`
    /// is written into `overlapped.Offset` and `overlapped.OffsetHigh` before
    /// the operation is started.
    ///
    /// The caller must ensure that `buffer` remains valid until the operation completes.
    public final func writeFile(
        handle: HANDLE,
        buffer: UnsafeRawBufferPointer,
        bytesWritten: UnsafeMutablePointer<UInt32>?,
        offset: UInt64,
        overlapped: UnsafeMutablePointer<OVERLAPPED>
    ) throws(IOCPError) -> SubmissionResult {
        let offsetLow = DWORD(offset & 0xFFFFFFFF)
        let offsetHigh = DWORD((offset >> 32) & 0xFFFFFFFF)
        overlapped.pointee.Offset = offsetLow
        overlapped.pointee.OffsetHigh = offsetHigh
        let result = WriteFile(handle, buffer.baseAddress, DWORD(buffer.count), bytesWritten, overlapped)
        if !result {
            let error = GetLastError()
            if error != ERROR_IO_PENDING {
                throw IOCPError.error(error)
            }
            return .enqueued
        }
        return .completed
    }

    /// Starts an asynchronous file transmission over a socket using `TransmitFile`.
    ///
    /// - Parameters:
    ///   - socket: The connected socket that will send the file contents.
    ///   - file: The file handle whose contents will be transmitted.
    ///   - numberOfBytesToWrite:
    ///     The number of bytes to send. Pass `0` to send the entire file.
    ///   - numberOfBytesPerSend:
    ///     The size of each send request used internally by the system.
    ///     Pass `0` to let the system choose.
    ///   - overlapped: The `OVERLAPPED` structure used for the operation.
    ///
    /// - Throws: `IOCPError.error` if the call fails immediately with an error
    ///   other than `ERROR_IO_PENDING`.
    ///
    /// ## Discussion
    ///
    /// This method wraps `TransmitFile` and queues an overlapped transmission
    /// whose completion is reported through the completion port.
    public final func transmitFile(
        socket: SOCKET,
        file: HANDLE,
        numberOfBytesToWrite: Int = 0,
        numberOfBytesPerSend: Int = 0,
        overlapped: UnsafeMutablePointer<OVERLAPPED>
    ) throws(IOCPError) -> SubmissionResult {
        let result = TransmitFile(socket, file, DWORD(numberOfBytesToWrite), DWORD(numberOfBytesPerSend), overlapped, nil, 0)
        if !result {
            let error = GetLastError()
            if error != ERROR_IO_PENDING {
                throw IOCPError.error(error)
            }
            return .enqueued
        }
        return .completed
    }

    /// Posts a user-defined completion packet to the completion port.
    ///
    /// - Parameters:
    ///   - bytesTransferred:
    ///     An arbitrary byte count value to include in the completion packet.
    ///   - key:
    ///     An arbitrary completion key value to include in the completion packet.
    ///   - overlapped:
    ///     An optional `OVERLAPPED` pointer to include in the completion packet.
    ///
    /// - Throws: `IOCPError.error` if posting the packet fails.
    ///
    /// ## Discussion
    ///
    /// This method wraps `PostQueuedCompletionStatus`. It can be used to:
    /// - wake a worker thread,
    /// - inject control messages into the completion queue,
    /// - signal shutdown,
    /// - unify application-defined events with I/O completions.
    ///
    /// The posted packet is later retrieved by `wait(timeout:)` or
    /// `wait(into:timeout:)` like any other completion.
    public final func post(
        bytesTransferred: UInt32 = 0,
        key: UInt64 = 0,
        overlapped: UnsafeMutablePointer<OVERLAPPED>? = nil
    ) throws(IOCPError) -> SubmissionResult {
        let result = PostQueuedCompletionStatus(handle, bytesTransferred, key, overlapped)
        if !result { throw IOCPError.error(GetLastError()) }
        return .enqueued
    }
}

public extension IOCompletionPort {
    /// Information describing a single completion packet dequeued from an I/O completion port.
    struct Completion {
        /// The number of bytes transferred by the completed operation.
        ///
        /// For application-posted completions, this is the value supplied to
        /// `IOCompletionPort.post(bytesTransferred:key:overlapped:)`.
        public let bytes: Int

        /// The completion key associated with the originating handle.
        ///
        /// This is the key supplied when the handle or socket was associated
        /// with the completion port using `IOCompletionPort.associate(_:key:)`,
        /// or the key explicitly supplied to
        /// `IOCompletionPort.post(bytesTransferred:key:overlapped:)`.
        public let key: UInt64

        /// The `OVERLAPPED` pointer associated with the completed operation.
        ///
        /// This may be `nil` for certain failures or for manually posted completions.
        public var overlapped: UnsafeMutablePointer<OVERLAPPED>?

        /// The Windows status code reported for the completed operation.
        ///
        /// This value is taken from the `Internal` field of the completed
        /// `OVERLAPPED` structure when available.
        ///
        /// A value of `0` typically indicates success, while nonzero values
        /// should be interpreted according to Windows NTSTATUS / I/O completion
        /// conventions used by the underlying API.
        public let status: UInt32

        /// A Boolean value indicating whether the completion status represents an error.
        ///
        /// ## Discussion
        ///
        /// This property interprets `status` as a signed 32-bit integer and
        /// returns `true` when the value is negative, which matches the usual
        /// NTSTATUS convention for failure codes.
        public var wasError: Bool {
            Int32(bitPattern: status) < 0
        }

        @inlinable
        internal init(bytes: Int, key: UInt64, overlapped: UnsafeMutablePointer<OVERLAPPED>?, status: UInt32) {
            self.bytes = bytes
            self.key = key
            self.overlapped = overlapped
            self.status = status
        }
    }

    enum SubmissionResult: Sendable {
        /// The IO request was completed immediately and the referenced resources (buffers etc.)
        /// are modifiable by the caller. The exception is the OVERLAPPED pointer
        case completed

        /// The IO request was enqueued for processing and none of the referenced resources (buffers etc.)
        /// shall be modified before the corresponding completion has been dequeud from `IOCompletionPort.wait()`
        case enqueued
    }
}
#else
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#else
#warning("Unsupported platform")
#endif

public final class IOCompletionPort: Sendable {
    public init(numberOfConcurrentThreads: Int = 0) throws(IOCPError) {
        throw IOCPError.unsupportedPlatform
    }

    @inlinable
    public final func wait(timeout: Duration? = nil) throws(IOCPError) -> Completion {
        throw IOCPError.unsupportedPlatform
    }

    @inlinable
    public final func wait(into span: inout OutputSpan<Completion>, timeout: Duration? = nil) throws(IOCPError) {
        throw IOCPError.unsupportedPlatform
    }

    @inlinable
    public final func associate(_ handle: CInt, key: UInt64 = 0) throws(IOCPError) {
        throw IOCPError.unsupportedPlatform
    }

    /// Corresponds to AcceptEx
    public final func accept(
        listenSocket: CInt,
        acceptSocket: CInt,
        addressBuffer: UnsafeMutableRawBufferPointer,
        overlapped: UnsafeMutableRawPointer
    ) throws(IOCPError) {
        throw IOCPError.unsupportedPlatform
    }

    public final func finishAccept(
        listenSocket: CInt,
        acceptSocket: CInt,
        key: UInt64
    ) throws(IOCPError) {
        throw IOCPError.unsupportedPlatform
    }

    /// Corresponds to ConnectEx
    public final func connect(
        socket: CInt,
        destination: UnsafePointer<sockaddr_storage>,
        destinationLength: Int,
        overlapped: UnsafeMutableRawPointer
    ) throws(IOCPError) {
        throw IOCPError.unsupportedPlatform
    }

    public final func finishConnect(
        socket: CInt
    ) throws(IOCPError) {
        throw IOCPError.unsupportedPlatform
    }

    /// Corresponds WSASend
    public final func send(
        socket: CInt, 
        buffers: UnsafeBufferPointer<UnsafeRawBufferPointer>, 
        flags: UInt32,
        overlapped: UnsafeMutableRawPointer
    ) throws(IOCPError) {
        throw IOCPError.unsupportedPlatform
    }

    /// Corresponds to WSASendTo
    public final func send(
        socket: CInt,
        buffers: UnsafeBufferPointer<UnsafeRawBufferPointer>,
        flags: UInt32,
        address: UnsafePointer<sockaddr>,
        addressLength: Int,
        overlapped: UnsafeMutableRawPointer
    ) throws(IOCPError) {
        throw IOCPError.unsupportedPlatform
    }

    /// Corresponds to WSARecv
    public final func receive(
        socket: CInt,
        buffers: UnsafeMutableBufferPointer<UnsafeRawBufferPointer>,
        flags: UInt32,
        overlapped: UnsafeMutableRawPointer
    ) throws(IOCPError) {
        throw IOCPError.unsupportedPlatform
    }

    /// Corresponds to WSARecvFrom
    public final func receiveFrom(
        socket: CInt,
        buffers: UnsafeMutableBufferPointer<UnsafeRawBufferPointer>,
        flags: UInt32,
        address: UnsafeMutablePointer<sockaddr_storage>,
        addressLength: UnsafeMutablePointer<Int32>,
        overlapped: UnsafeMutableRawPointer
    ) throws(IOCPError) {
        throw IOCPError.unsupportedPlatform
    }

    /// Corresponds to ReadFile
    public final func readFile(
        handle: CInt,
        buffer: UnsafeMutableRawBufferPointer,
        offset: UInt64,
        overlapped: UnsafeMutableRawPointer
    ) throws(IOCPError) {
        throw IOCPError.unsupportedPlatform
    }

    /// Corresponds to WriteFile
    public final func writeFile(
        handle: CInt,
        buffer: UnsafeRawBufferPointer,
        offset: UInt64,
        overlapped: UnsafeMutableRawPointer
    ) throws(IOCPError) {
        throw IOCPError.unsupportedPlatform
    }

    /// Corresponds to TransmitFile
    public final func transmitFile(
        socket: CInt,
        file: CInt,
        numberOfBytesToWrite: Int = 0,
        numberOfBytesPerSend: Int = 0,
        overlapped: UnsafeMutableRawPointer
    ) throws(IOCPError) {
        throw IOCPError.unsupportedPlatform
    }

    public final func post(
        bytesTransferred: UInt32 = 0,
        key: UInt64 = 0,
        overlapped: UnsafeMutableRawPointer? = nil
    ) throws (IOCPError) {
        throw IOCPError.unsupportedPlatform
    }
}

public extension IOCompletionPort {
    struct Completion {
        public let bytes: Int
        public let key: UInt64
        public var overlapped: UnsafeMutableRawPointer?
        public let status: UInt32
        public var wasError: Bool {
            Int32(bitPattern: status) < 0
        }

        @inlinable
        internal init(bytes: Int, key: UInt64, overlapped: UnsafeMutableRawPointer?, status: UInt32) {
            self.bytes = bytes
            self.key = key
            self.overlapped = overlapped
            self.status = status
        }
    }

    enum SubmissionResult: Sendable {
        /// The IO request was completed immediately and the referenced resources (buffers etc.)
        /// are modifiable by the caller. The exception is the OVERLAPPED pointer
        case completed

        /// The IO request was enqueued for processing and none of the referenced resources (buffers etc.)
        /// shall be modified before the corresponding completion has been dequeud from `IOCompletionPort.wait()`
        case enqueued
    }
}
#endif
