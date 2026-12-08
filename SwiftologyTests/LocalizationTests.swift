import Foundation
import Testing
@testable import Swiftology

// English ships: the built en.lproj holds the catalog, and representative strings (a view literal, a
// String(localized:) helper, a plural variation) resolve to English.

@Test func englishShips() throws {
    let path = try #require(Bundle.main.path(forResource: "en", ofType: "lproj"))
    let en = try #require(Bundle(path: path))
    func english(_ key: String) -> String { en.localizedString(forKey: key, value: "<missing>", table: nil) }
    #expect(english("Restaurer des fichiers…") == "Restore Files…")
    #expect(english("Accès refusé") == "Access denied")  // issueLabel
    #expect(String(format: english("%lld problèmes"), 1) == "1 issue")
    #expect(String(format: english("%lld problèmes"), 3) == "3 issues")

    // The source catalog is not read here: the test host may not open the source tree (Documents privacy prompt).
    #expect(NSDictionary(contentsOfFile: "\(path)/Localizable.strings")?.count ?? 0 > 400)
}
