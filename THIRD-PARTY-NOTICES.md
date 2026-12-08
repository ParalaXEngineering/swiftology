# Third-party notices

Swiftology is licensed under the [Mozilla Public License 2.0](LICENSE). This file lists every third-party component in the
source tree, the app or its build, with its licence.

| Component | Version | Licence | How it is used | Where |
|---|---|---|---|---|
| SwiftNIO (Apple) | 2.104.0 | Apache-2.0 | Swift Package Manager dependency of `SprotoKit` (TLS channel to the NAS) | `SprotoKit/Package.swift` |
| SwiftNIO SSL (Apple), with BoringSSL | 2.37.5 | Apache-2.0; BoringSSL: OpenSSL / ISC licences | Swift Package Manager dependency of `SprotoKit` | `SprotoKit/Package.swift` |
| Swift Atomics, Swift Collections, Swift System (Apple) | 1.3.1, 1.7.2, 1.8.1 | Apache-2.0 | dependencies of SwiftNIO | `SprotoKit/Package.resolved` |
| ParalaXSwiftUI | 1.2.0 | ParalaX Engineering, MPL-2.0 | Swift Package Manager dependency of the app | `Swiftology.xcodeproj` (`Package.resolved`) |
| MD4 (RFC 1320) | | public domain, written from the RFC | C source compiled into `SprotoKit` | `SprotoKit/Sources/CMD4` |
| SQLite | system | public domain | Apple system library | `SwiftologyEngine` state database |

The licence texts are in each package's repository: Apache-2.0 at https://www.apache.org/licenses/LICENSE-2.0, BoringSSL
at https://github.com/apple/swift-nio-ssl/blob/main/LICENSE.txt.
