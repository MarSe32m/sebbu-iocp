#include "include/include.h"
#include <stdlib.h>

void CSebbuIOCPWSAStartup(void) {
    WSADATA wsa;
    WORD wVersionRequested = MAKEWORD(2, 2);
    int startup = WSAStartup(wVersionRequested, &wsa);
    if (startup != 0) {
        _exit(EXIT_FAILURE);
    }
}

// The function pointer type for C initializers
typedef void (__cdecl *CSebbuIOCPWindowsStartup)(void);

// Declare a function pointer to your function, and put it in the .CRT$XCU section
#pragma section(".CRT$XCU", read)
__declspec(allocate(".CRT$XCU")) CSebbuIOCPWindowsStartup SystemWSAStartup_ptr = CSebbuIOCPWSAStartup;