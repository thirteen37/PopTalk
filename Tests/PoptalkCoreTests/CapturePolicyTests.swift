import Testing
@testable import PoptalkCore

@Test func secureFieldIsSensitive() {
    #expect(CapturePolicy.isSensitive(subrole: "AXSecureTextField", bundleID: "com.apple.Safari"))
    #expect(!CapturePolicy.isSensitive(subrole: "AXTextField", bundleID: "com.apple.Safari"))
    #expect(!CapturePolicy.isSensitive(subrole: nil, bundleID: nil))
}

@Test func passwordManagersAreSensitive() {
    for id in ["com.1password.1password", "com.bitwarden.desktop", "com.apple.keychainaccess",
               "com.apple.Passwords", "me.proton.pass.electron"] {
        #expect(CapturePolicy.isSensitive(subrole: nil, bundleID: id), "\(id)")
    }
}

@Test func morePasswordManagersAreSensitive() {  // #178: the IDs in Cotypist's skip list
    for id in ["com.agilebits.onepassword", "com.lastpass.lastpassmacdesktop", "com.dashlane.Dashlane",
               "com.keepersecurity.passwordmanager", "com.callpod.keepermac.lite", "com.sibersystems.RoboFormMac",
               "com.nordsec.nordpass", "com.ascendo.DataVaultMac", "com.mseven.msecuremac",
               "com.symantec.NortonPasswordManager.combined", "org.keepassx.keepassx", "com.selznick.PasswordWallet",
               "com.outercorner.Secrets", "com.outercorner.osx.Secrets", "com.outercorner.Secrets-setapp"] {
        #expect(CapturePolicy.isSensitive(subrole: nil, bundleID: id), "\(id)")
    }
}

@Test func safariPrivateWindowsByAddressField() {  // #178: Safari's title has no marker; its address field says so
    #expect(CapturePolicy.isPrivateWindow(bundleID: "com.apple.Safari", title: "Start Page",
                                          addressField: "smart search field in a private window"))
    #expect(!CapturePolicy.isPrivateWindow(bundleID: "com.apple.Safari", title: "Start Page", addressField: "smart search field"))
    #expect(!CapturePolicy.isPrivateWindow(bundleID: "com.apple.Safari", title: "Start Page", addressField: nil))
    #expect(!CapturePolicy.isPrivateWindow(bundleID: "com.apple.Notes", title: "Notes", addressField: "in a private window"))
}

@Test func privateBrowserWindowsByTitle() {
    #expect(CapturePolicy.isPrivateWindow(bundleID: "com.google.Chrome", title: "New Tab - Google Chrome (Incognito)"))
    #expect(CapturePolicy.isPrivateWindow(bundleID: "org.mozilla.firefox", title: "Mozilla — Private Browsing"))
    #expect(CapturePolicy.isPrivateWindow(bundleID: "com.microsoft.edgemac", title: "Bing - [InPrivate] - Microsoft Edge"))
    #expect(CapturePolicy.isPrivateWindow(bundleID: "com.brave.Browser", title: "New Private Window - Brave"))
    #expect(!CapturePolicy.isPrivateWindow(bundleID: "com.google.Chrome", title: "Inbox - Gmail"))
}

@Test func privateTitleOutsideBrowsersIsNotPrivate() {
    #expect(!CapturePolicy.isPrivateWindow(bundleID: "com.apple.Notes", title: "Incognito mode notes"))
    #expect(!CapturePolicy.isPrivateWindow(bundleID: nil, title: "Private Browsing"))
}

@Test func electronGetsManualAccessibilityOnly() {
    #expect(CapturePolicy.axEnableAttributes(bundleID: "com.tinyspeck.slackmacgap", isElectron: true) == ["AXManualAccessibility"])
}

@Test func chromiumBrowsersFallBackToEnhancedUserInterface() {
    #expect(CapturePolicy.axEnableAttributes(bundleID: "com.google.Chrome", isElectron: false)
        == ["AXManualAccessibility", "AXEnhancedUserInterface"])
}

@Test func otherAppsGetNothingSet() {
    #expect(CapturePolicy.axEnableAttributes(bundleID: "com.apple.Safari", isElectron: false).isEmpty)
    #expect(CapturePolicy.axEnableAttributes(bundleID: "org.mozilla.firefox", isElectron: false).isEmpty)
    #expect(CapturePolicy.axEnableAttributes(bundleID: nil, isElectron: false).isEmpty)
}
