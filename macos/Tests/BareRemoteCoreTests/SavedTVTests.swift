import Foundation
import Security
import XCTest
@testable import BareRemoteCore

final class SavedTVTests: XCTestCase {
    func testPersistenceValidatesBeforeReplacingTrustAndForgetRetainsIdentity() throws {
        let namespace = "uy.nico.bareremote.tests.\(UUID().uuidString)"
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            try? ClientIdentity.delete(namespace: namespace)
            try? FileManager.default.removeItem(at: directory)
        }
        let identity = try ClientIdentity.loadOrCreate(namespace: namespace)
        let pin = SecCertificateCopyData(identity.certificate) as Data
        let path = directory.appendingPathComponent("tv.json")
        XCTAssertNil(try SavedTV.load(from: path))
        let saved = SavedTV(host: "192.168.1.40", name: "Living room", certificate: pin)
        try saved.save(to: path)
        XCTAssertEqual(try SavedTV.load(from: path), saved)
        let attributes = try FileManager.default.attributesOfItem(atPath: path.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        for host in ["tv.local", "127.0.0.1:6466", "192.168.1.999", "192.168.01.1", " 192.168.1.40"] {
            XCTAssertThrowsError(try SavedTV(host: host, name: "TV", certificate: pin).save(to: path))
            XCTAssertEqual(try SavedTV.load(from: path), saved, "Invalid host must retain saved trust")
        }
        XCTAssertThrowsError(try SavedTV(host: saved.host, name: "TV\nInjected", certificate: pin).save(to: path))
        XCTAssertThrowsError(try SavedTV(host: saved.host, name: "TV", certificate: Data([1, 2, 3])).save(to: path))
        XCTAssertEqual(try SavedTV.load(from: path), saved)
        try SavedTV.forget(at: path)
        try SavedTV.forget(at: path)
        XCTAssertNil(try SavedTV.load(from: path))
        let reloaded = try ClientIdentity.loadOrCreate(namespace: namespace)
        XCTAssertEqual(SecCertificateCopyData(reloaded.certificate) as Data, pin)
    }

    func testCorruptOrOversizedStorageFailsClosed() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        for malformed in [Data("{}".utf8), Data("not JSON".utf8), Data(repeating: 0x20, count: 128 * 1024 + 1)] {
            try malformed.write(to: path)
            XCTAssertThrowsError(try SavedTV.load(from: path), "Corrupt trust must require a deliberate user repair")
        }
    }

    func testHomeHotelHomeKeepsEachExactPinAndSwapsCurrentTV() {
        let homePin = Data([1]), hotelPin = Data([2])
        let home = SavedTV(host: "192.168.1.9", name: "Living room", certificate: homePin)
        let hotel = home.pairing(host: "10.20.30.40", name: "Hotel", certificate: hotelPin)
        XCTAssertEqual(hotel.certificate, hotelPin)
        XCTAssertEqual(hotel.previous, [KnownTV(host: "192.168.1.9", name: "Living room", certificate: homePin)],
                       "Pairing a second TV keeps the first TV's exact pin")
        let back = hotel.adopting(previous: 0, at: "192.168.1.31")
        XCTAssertEqual(back.host, "192.168.1.31")
        XCTAssertEqual(back.name, "Living room")
        XCTAssertEqual(back.certificate, homePin)
        XCTAssertEqual(back.previous, [KnownTV(host: "10.20.30.40", name: "Hotel", certificate: hotelPin)],
                       "The hotel TV is remembered after returning home")
        // Pairing the same TV again does not duplicate it in the list.
        XCTAssertEqual(back.pairing(host: "192.168.1.32", name: "Living room", certificate: homePin).previous, back.previous)
    }

    func testEarlierTVListIsBoundedAndHoldsEachPinOnce() {
        var tv = SavedTV(host: "192.168.1.1", name: "TV 1", certificate: Data([1]))
        for index in 2...7 { tv = tv.pairing(host: "192.168.1.\(index)", name: "TV \(index)", certificate: Data([UInt8(index)])) }
        XCTAssertEqual(tv.certificate, Data([7]))
        XCTAssertEqual(tv.previous.map(\.certificate), [Data([6]), Data([5]), Data([4]), Data([3])])
        // Re-pairing an earlier TV moves it to current and keeps the others.
        let again = tv.pairing(host: "192.168.1.50", name: "TV 4", certificate: Data([4]))
        XCTAssertEqual(again.previous.map(\.certificate), [Data([7]), Data([6]), Data([5]), Data([3])])
    }

    func testEarlierTVsPersistAtomicallyValidateAndForgetClearsThem() throws {
        let namespaces = ["uy.nico.bareremote.tests.\(UUID().uuidString)", "uy.nico.bareremote.tests.\(UUID().uuidString)"]
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            namespaces.forEach { try? ClientIdentity.delete(namespace: $0) }
            try? FileManager.default.removeItem(at: directory)
        }
        let pins = try namespaces.map { SecCertificateCopyData(try ClientIdentity.loadOrCreate(namespace: $0).certificate) as Data }
        let path = directory.appendingPathComponent("tv.json")
        let home = SavedTV(host: "192.168.1.9", name: "Living room", certificate: pins[0])
        let hotel = home.pairing(host: "10.20.30.40", name: "Hotel", certificate: pins[1])
        try hotel.save(to: path)
        XCTAssertEqual(try SavedTV.load(from: path), hotel)

        // A file written before the list existed loads with no earlier TVs.
        try JSONEncoder().encode(["host": "192.168.1.9", "name": "Living room", "certificate": pins[0].base64EncodedString()])
            .write(to: path)
        XCTAssertEqual(try SavedTV.load(from: path), home)

        try hotel.save(to: path)
        var duplicate = hotel; duplicate.previous.append(duplicate.previous[0])
        var containsCurrent = hotel; containsCurrent.previous = [KnownTV(host: "192.168.1.9", name: "", certificate: pins[1])]
        var badHost = hotel; badHost.previous[0].host = "tv.local"
        var badPin = hotel; badPin.previous[0].certificate = Data([1, 2, 3])
        var tooMany = hotel; tooMany.previous = Array(repeating: hotel.previous[0], count: 5)
        for invalid in [duplicate, containsCurrent, badHost, badPin, tooMany] {
            XCTAssertThrowsError(try invalid.save(to: path))
            XCTAssertEqual(try SavedTV.load(from: path), hotel, "An invalid list must retain saved trust")
        }
        try SavedTV.forget(at: path)
        XCTAssertNil(try SavedTV.load(from: path), "Forget clears the current and earlier TVs")
    }
}
