import ApplicationServices
import Foundation

/// Reads Space membership from the window server through private SkyLight calls,
/// loaded at run time. Every call returns nil when a symbol is missing, so a
/// future macOS that drops one only loses this extra check.
enum SpaceInspector {
    private typealias MainConnectionFn = @convention(c) () -> Int32
    private typealias CopySpacesForWindowsFn = @convention(c) (Int32, Int32, CFArray) -> Unmanaged<CFArray>?
    private typealias CopyManagedDisplaySpacesFn = @convention(c) (Int32) -> Unmanaged<CFArray>?
    private typealias GetWindowFn = @convention(c) (AXUIElement, UnsafeMutablePointer<UInt32>) -> AXError

    private static let skyLight = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY)

    private static let mainConnection: MainConnectionFn? = symbol("SLSMainConnectionID", in: skyLight)
    private static let copySpacesForWindows: CopySpacesForWindowsFn? = symbol("SLSCopySpacesForWindows", in: skyLight)
    private static let copyManagedDisplaySpaces: CopyManagedDisplaySpacesFn? = symbol("SLSCopyManagedDisplaySpaces", in: skyLight)
    private static let getWindow: GetWindowFn? = symbol("_AXUIElementGetWindow", in: dlopen(nil, RTLD_LAZY))

    /// IDs of the Spaces currently shown, one per display.
    static func visibleSpaceIDs() -> Set<Int>? {
        guard let mainConnection, let copyManagedDisplaySpaces,
              let displays = copyManagedDisplaySpaces(mainConnection())?.takeRetainedValue() as? [[String: Any]] else {
            return nil
        }

        let ids = displays.compactMap { display -> Int? in
            (display["Current Space"] as? [String: Any])?["ManagedSpaceID"] as? Int
        }
        return ids.isEmpty ? nil : Set(ids)
    }

    /// IDs of the Spaces an Accessibility window element is on.
    static func spaceIDs(of window: AXUIElement) -> Set<Int>? {
        guard let mainConnection, let copySpacesForWindows, let getWindow else {
            return nil
        }

        var windowID: UInt32 = 0
        guard getWindow(window, &windowID) == .success, windowID != 0,
              let spaces = copySpacesForWindows(mainConnection(), 0x7, [Int(windowID)] as CFArray)?
                .takeRetainedValue() as? [Int] else {
            return nil
        }
        return Set(spaces)
    }

    private static func symbol<T>(_ name: String, in handle: UnsafeMutableRawPointer?) -> T? {
        guard let handle, let pointer = dlsym(handle, name) else {
            return nil
        }
        return unsafeBitCast(pointer, to: T.self)
    }
}
