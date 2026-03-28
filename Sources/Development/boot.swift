import SebbuIOCP
import Foundation

struct NonCopyable: Sendable, ~Copyable {
    let a: Int

    deinit {
        print("Deiniting...")
    }
}

func test() {
    let val = NonCopyable(a: 1)
    Thread.detachNewThread {
        Thread.sleep(forTimeInterval: Double.random(in: 0.1 ... 0.5))
        print(1, val.a)
    }
    Thread.detachNewThread {
        Thread.sleep(forTimeInterval: Double.random(in: 1.0 ... 2.0))
        print(2, val.a)
    }
}

@main
struct Driver {
    public static func main() throws {
        #if os(Windows)
        try readFileExample(usingWaitMany: true)
        try eventloopExample()
        try tcpEchoServerExample()
        #endif
        test()
        print("?")
        Thread.sleep(forTimeInterval: 2.1)
    }
}
