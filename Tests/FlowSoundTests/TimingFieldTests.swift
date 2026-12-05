import Foundation
import Testing
@testable import FlowSound

@MainActor
@Test func preciseTimingInputRoundTripsWithRegionalDecimalSeparators() {
    for locale in [Locale(identifier: "en_US"), Locale(identifier: "de_DE")] {
        for value in [0.001, 0.123456789012345, 1.23456, 30.0] {
            let text = PreferencesWindowController.format(value, locale: locale)
            #expect(PreferencesWindowController.numericValue(text, locale: locale) == value)
        }
    }
    let german = Locale(identifier: "de_DE")
    #expect(PreferencesWindowController.numericValue("1,5", locale: german) == 1.5)
    for invalid in ["1,2,3", "nan", "inf", ""] {
        #expect(PreferencesWindowController.numericValue(invalid, locale: german) == nil)
    }
}
