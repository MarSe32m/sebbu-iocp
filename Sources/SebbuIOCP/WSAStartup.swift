#if os(Windows)
import WinSDK

@section(".CRT$XCU,read")
@used
private let startupFunction: @convention(c) () -> Void = SebbuIOCPWSAStartup

private func SebbuIOCPWSAStartup() {
    var wsa = WSADATA()
    let wVersionRequested = WORD(2) | (WORD(2) << 8) // MAKEWORD(2, 2)
    let startup = WSAStartup(wVersionRequested, &wsa)
    if startup != 0 { _exit(EXIT_FAILURE) }
}
#endif