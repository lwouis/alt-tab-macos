#import "AppCenterApplication.h"
#import "ObjCExceptionCatcher.h"

// AltTab uses the file-based login Keychain. LAContext alone cannot suppress
// its unlock and ACL dialogs. Only the standalone process changes this flag.
#import <Security/Security.h>
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
static inline bool prepareUnattendedKeychain(void) {
    SecKeychainRef keychain = NULL;
    if (SecKeychainSetUserInteractionAllowed(false) != errSecSuccess ||
        SecKeychainCopyDefault(&keychain) != errSecSuccess || !keychain) return false;
    SecKeychainStatus status = 0;
    OSStatus result = SecKeychainGetStatus(keychain, &status);
    CFRelease(keychain);
    return result == errSecSuccess && (status & kSecUnlockStateStatus);
}
#pragma clang diagnostic pop
