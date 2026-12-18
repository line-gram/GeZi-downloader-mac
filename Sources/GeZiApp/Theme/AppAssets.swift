import AppKit
import SwiftUI

public enum AppAssets {
    public static func loadLogoNSImage() -> NSImage? {
        if let url = Bundle.main.url(forResource: "app-logo", withExtension: "png"),
           let img = NSImage(contentsOf: url) {
            return img
        }
        if let bundleURL = Bundle.main.resourceURL?.appendingPathComponent("GeZi_GeZiApp.bundle/app-logo.png"),
           let img = NSImage(contentsOf: bundleURL) {
            return img
        }
        if let directURL = Bundle.main.resourceURL?.appendingPathComponent("app-logo.png"),
           let img = NSImage(contentsOf: directURL) {
            return img
        }
        // Only touch Bundle.module when NOT inside a standalone .app bundle
        if Bundle.main.bundleURL.pathExtension != "app",
           let modURL = Bundle.module.url(forResource: "app-logo", withExtension: "png"),
           let img = NSImage(contentsOf: modURL) {
            return img
        }
        return nil
    }

    public static var logoImage: Image {
        if let nsImg = loadLogoNSImage() {
            return Image(nsImage: nsImg)
        }
        return Image(systemName: "arrow.down.circle.fill")
    }
}
