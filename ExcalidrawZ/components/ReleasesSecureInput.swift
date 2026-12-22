//
//  ReleasesSecureInput.swift
//  ExcalidrawZ
//
//  Under Mac Catalyst, a secure field that has had focus turns on macOS's secure event input and
//  never turns it off again, even after it loses focus or goes away. While it's on, every app's
//  keyboard utilities, input methods and assistive tools are cut off, ExcalidrawZ in the
//  background or not. So when a secure field leaves the screen, this lets go of the responder and,
//  on the Mac, of the secure input this process turned on.
//

#if canImport(UIKit)
import SwiftUI
import UIKit

extension View {
    func releasesSecureInput() -> some View {
        onDisappear {
            UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
            #if targetEnvironment(macCatalyst)
            SecureEventInput.release()
            #endif
        }
    }
}

#if targetEnvironment(macCatalyst)
/// HIToolbox's switch for secure event input, which Catalyst can't import: looked up at run time.
/// Each enable needs a disable; this only takes back what this process turned on.
enum SecureEventInput {
    private typealias Disable = @convention(c) () -> Int32
    private typealias IsEnabled = @convention(c) () -> UInt8

    private static let functions: (disable: Disable, isEnabled: IsEnabled)? = {
        guard let handle = dlopen("/System/Library/Frameworks/Carbon.framework/Frameworks/HIToolbox.framework/HIToolbox", RTLD_LAZY),
              let disable = dlsym(handle, "DisableSecureEventInput"),
              let isEnabled = dlsym(handle, "IsSecureEventInputEnabled") else { return nil }
        return (unsafeBitCast(disable, to: Disable.self), unsafeBitCast(isEnabled, to: IsEnabled.self))
    }()

    static func release() {
        guard let functions else { return }
        // A field focused several times may have turned it on more than once.
        for _ in 0..<8 where functions.isEnabled() != 0 { _ = functions.disable() }
    }
}
#endif
#endif
