import Testing
import Contacts
@testable import ContactLocationManager

@Suite struct HistoryTokenErrorTests {
    @Test(arguments: [CNError.Code.changeHistoryExpired, .changeHistoryInvalidAnchor])
    func anExpiredOrInvalidTokenIsUnusable(code: CNError.Code) {
        #expect(isUnusableChangeHistoryToken(NSError(domain: CNErrorDomain, code: code.rawValue)))
    }

    @Test(arguments: [CNError.Code.communicationError, .authorizationDenied, .changeHistoryInvalidFetchRequest])
    func otherContactsErrorsKeepTheToken(code: CNError.Code) {
        #expect(!isUnusableChangeHistoryToken(NSError(domain: CNErrorDomain, code: code.rawValue)))
    }

    @Test func aCodeFromAnotherDomainKeepsTheToken() {
        #expect(!isUnusableChangeHistoryToken(NSError(domain: NSURLErrorDomain, code: CNError.Code.changeHistoryExpired.rawValue)))
    }
}
