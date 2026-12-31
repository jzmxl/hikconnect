import CoreImage
import ImageIO
import Security
import UIKit
import os

let log = Logger(subsystem: "app.cameras.viewer", category: "stream")

/// Storage that the app and its widgets both reach, when whatever installed the
/// app allows it.
enum Shared {
    /// Tools that install apps give the group a name of their own.
    static let group: String? = {
        let name = "group.app.cameras.viewer"
        let given = Bundle.main.object(forInfoDictionaryKey: "ALTAppGroups") as? [String] ?? []
        let ours = (given + signed).filter { $0.contains(name) }
        return (ours + [name] + given + signed).first { FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: $0) != nil }
    }()

    /// The groups in the profile that the app was signed with.
    private static var signed: [String] {
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"), let data = try? Data(contentsOf: url),
              let start = data.range(of: Data("<?xml".utf8)), let end = data.range(of: Data("</plist>".utf8)), start.lowerBound < end.upperBound,
              let profile = try? PropertyListSerialization.propertyList(from: data[start.lowerBound..<end.upperBound], format: nil) as? [String: Any],
              let entitlements = profile["Entitlements"] as? [String: Any] else { return [] }
        return entitlements["com.apple.security.application-groups"] as? [String] ?? []
    }

    private static let library = group.flatMap { FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: $0) }?.appending(path: "Library")

    /// The app's own, if there's nothing shared.
    static let caches = library?.appending(path: "Caches") ?? .cachesDirectory
    static let settings = library?.appending(path: "Application Support") ?? .applicationSupportDirectory
}

/// What widgets, Siri and Shortcuts know about the cameras.
struct SharedCameras: Codable, Equatable {
    var sites: [SavedSite] = []
    /// How the cameras are arranged when they're all together.
    var order: [Int]?
    /// The app asks for Face ID, so nothing may be seen outside it.
    var isPrivate = false
    var theme = ""
    var accent: String?
    var hint: Hint?

    private static let file = Shared.settings.appending(path: "cameras.json")

    static func read() -> SharedCameras {
        (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(SharedCameras.self, from: $0) } ?? SharedCameras()
    }

    func write() {
        do {
            try FileManager.default.createDirectory(at: Shared.settings, withIntermediateDirectories: true)
            // Widgets are updated while the phone is locked too.
            try JSONEncoder().encode(self).write(to: Self.file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch { log.error("sharing: \(error)") }
    }
}

/// The last picture from each camera, so there's something to see at once.
enum Stills {
    private static let folder = Shared.caches.appending(path: "stills")
    private static let context = CIContext(options: [.cacheIntermediates: false])

    private static func file(_ id: Int) -> URL { folder.appending(path: "\(id).jpg") }

    static func load(_ id: Int) -> (UIImage?, Date?) {
        guard let image = UIImage(contentsOfFile: file(id).path(percentEncoded: false)) else { return (nil, nil) }
        return (image, takenAt(id))
    }

    /// No more than so many pixels across, for widgets.
    static func load(_ id: Int, width: Int) -> (UIImage?, Date?) {
        guard let source = CGImageSourceCreateWithURL(file(id) as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: width,
              ] as CFDictionary) else { return (nil, nil) }
        return (UIImage(cgImage: image), takenAt(id))
    }

    private static func takenAt(_ id: Int) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: file(id).path(percentEncoded: false)))?[.modificationDate] as? Date
    }

    static func image(from picture: CVPixelBuffer) -> UIImage? {
        let image = CIImage(cvPixelBuffer: picture)
        return context.createCGImage(image, from: image.extent).map { UIImage(cgImage: $0) }
    }

    /// Large enough for a frame of the filmstrip, and for the one in the glass.
    static func small(from picture: CVPixelBuffer, width: Double = 300) -> UIImage? {
        let image = CIImage(cvPixelBuffer: picture)
        guard !image.extent.isEmpty else { return nil }
        let part = min(1, width / image.extent.width), small = image.transformed(by: CGAffineTransform(scaleX: part, y: part))
        return context.createCGImage(small, from: small.extent.integral).map { UIImage(cgImage: $0) }
    }

    /// Only a picture's colours, very small and blurred.
    static func light(from picture: CVPixelBuffer) -> UIImage? {
        let image = CIImage(cvPixelBuffer: picture)
        guard !image.extent.isEmpty else { return nil }
        let area = CGRect(x: 0, y: 0, width: 32, height: 18)
        let small = image.transformed(by: CGAffineTransform(scaleX: area.width / image.extent.width, y: area.height / image.extent.height))
            .clampedToExtent().applyingGaussianBlur(sigma: 3)
            .applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 1.5])
        return context.createCGImage(small, from: area).map { UIImage(cgImage: $0) }
    }

    static func save(_ image: UIImage, _ id: Int) {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? image.jpegData(compressionQuality: 0.8)?.write(to: file(id), options: .atomic)
    }

    static func remove(_ id: Int) { try? FileManager.default.removeItem(at: file(id)) }
}

/// Each recorder's password. Widgets have copies of their own, which are there
/// only while they may show pictures.
enum Keychain {
    private static func item(_ site: Int, _ isShared: Bool) -> [CFString: Any]? {
        // The first recorder's is where it was when there was only one.
        var item: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword, kSecAttrService: isShared ? "nvr-widget" : "nvr",
            kSecAttrAccount: site == 0 ? "password" : "password-\(site)",
        ]
        if isShared {
            guard let group = Shared.group else { return nil }
            item[kSecAttrAccessGroup] = group
        }
        return item
    }

    static func password(for site: Int, isShared: Bool = false) -> String? {
        var result: CFTypeRef?
        guard let query = item(site, isShared)?.merging([kSecReturnData: true], uniquingKeysWith: { $1 }),
              SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func set(_ password: String?, for site: Int, isShared: Bool = false) {
        guard let item = item(site, isShared) else { return }
        SecItemDelete(item as CFDictionary)
        guard let password else { return }
        let new = item.merging([
            kSecValueData: Data(password.utf8),
            // Widgets are updated while the phone is locked too.
            kSecAttrAccessible: isShared ? kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly : kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
        ]) { $1 }
        let status = SecItemAdd(new as CFDictionary, nil)
        if status != errSecSuccess { log.error("keeping a password: \(status)") }
    }
}
