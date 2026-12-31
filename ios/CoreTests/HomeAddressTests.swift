import XCTest
@testable import Core

final class HomeAddressTests: XCTestCase {
    func testWhichAddressesAreAtHome() {
        for host in ["192.168.1.10", "10.0.0.5", "172.16.0.1", "172.31.255.1", "100.64.0.1", "100.127.3.4", "nvr", "NVR.local", "home.tail1234.ts.net"] {
            XCTAssertTrue(isHomeAddress(host), host)
        }
        for host in ["8.8.8.8", "172.32.0.1", "100.63.0.1", "100.128.0.1", "192.169.1.1", "nvr.example.com", "127.0.0.1"] {
            XCTAssertFalse(isHomeAddress(host), host)
        }
    }

    func testWhatANetworkLeadsTo() {
        let networks = ["192.168.1.0/24", "10.1.0.0/16", "nonsense", "fd7a::/48"]
        for host in ["192.168.1.0", "192.168.1.255", "10.1.200.3", "100.101.102.103", "nvr"] { XCTAssertTrue(leads(networks, to: host), host) }
        for host in ["192.168.2.1", "10.2.0.1", "8.8.8.8", "100.128.0.1"] { XCTAssertFalse(leads(networks, to: host), host) }
        XCTAssertFalse(leads([], to: "192.168.1.10"))
        XCTAssertTrue(leads(["192.168.1.10/32"], to: "192.168.1.10"))
    }
}
