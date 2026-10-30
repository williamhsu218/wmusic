import Foundation
import Security
import Testing
@testable import Subsonic

@Suite("Login Keychain interaction policy", .serialized)
struct LoginKeychainAccessTests {
    @Test(arguments: [errSecSuccess, errSecAuthFailed])
    func backgroundOperationRestoresPolicy(_ result: OSStatus) {
        let returned = LoginKeychainAccess.perform(allowInteraction: true) {
            var before = DarwinBoolean(false)
            #expect(SecKeychainGetUserInteractionAllowed(&before) == errSecSuccess)
            let inner = LoginKeychainAccess.perform(allowInteraction: false) {
                var during = DarwinBoolean(true)
                #expect(SecKeychainGetUserInteractionAllowed(&during) == errSecSuccess)
                #expect(!during.boolValue)
                return result
            }
            var after = DarwinBoolean(false)
            #expect(SecKeychainGetUserInteractionAllowed(&after) == errSecSuccess)
            #expect(after.boolValue == before.boolValue)
            return inner
        }
        #expect(returned == result)
    }

    @Test(arguments: [errSecInteractionNotAllowed, errSecInteractionRequired, errSecAuthFailed, errSecUserCanceled])
    func authorizationFailuresRemainDistinctFromMissingCredentials(_ status: OSStatus) {
        let error = SubsonicError.keychain(status, "read")
        #expect(error.isCredentialAuthorizationRequired)
        #expect(!error.isCredentialMissing)
        #expect(!SubsonicError.keychain(errSecItemNotFound, "read").isCredentialAuthorizationRequired)
    }
}
