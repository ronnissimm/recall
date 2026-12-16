import Foundation
import Testing
@testable import CallRecorder

@Suite struct ProfileBrowserTests {
    @Test func stripsTrackingBeforeOpeningOrSaving() throws {
        let profile = try #require(LinkedInTarget(" https://linkedin.com/in/example-123/?trk=tracking#details\n"))
        #expect(profile.id.absoluteString == "https://www.linkedin.com/in/example-123")
        #expect(profile.allows(URL(string: "https://www.linkedin.com/in/example-123/")))
        #expect(!profile.allows(URL(string: "https://www.linkedin.com/in/other")))
        #expect(!profile.allows(URL(string: "https://www.linkedin.com/login")))
        #expect(!profile.allows(nil))
        let review = try #require(LinkedInDetails(target: profile, notes: "  Café\nExample role  "))
        #expect(review.text == "https://www.linkedin.com/in/example-123\n\nCafé\nExample role\n")
        #expect(LinkedInDetails(target: profile, notes: "\n ") == nil)
        #expect(LinkedInDetails(target: nil, notes: "Unlinked") == nil)
    }

    @Test(arguments: [
        "http://linkedin.com/in/example", "https://linkedin.com.invalid/in/example",
        "https://user@linkedin.com/in/example", "https://linkedin.com:443/in/example",
        "https://www.linkedin.com/in/example/contact-info", "https://linkedin.com/in/..",
        "https://linkedin.com/in/example%2Fother", "https://linkedin.com/in/",
        "https://www.linkedin.com/company/example", "javascript:alert(0)", "file:///in/example"
    ])
    func rejectsOtherDestinations(_ value: String) {
        #expect(LinkedInTarget(value) == nil)
    }
}
