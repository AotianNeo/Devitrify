import Darwin
import Dispatch

@_silgen_name("dv_wm_acquire_expose_disable_assertion")
private func dv_wm_acquire_expose_disable_assertion(
    _ sharedFn: UnsafeMutableRawPointer,
    _ createFn: UnsafeMutableRawPointer
) -> UnsafeMutableRawPointer?

@_silgen_name("dv_wm_release_object")
private func dv_wm_release_object(_ object: UnsafeMutableRawPointer)

private enum RealWindowManagerSymbols {
    struct Pair: Sendable {
        let sharedBits: UInt
        let createBits: UInt
    }

    static let resolved: Pair? = {
        let path = "/System/Library/PrivateFrameworks/WindowManager.framework/Versions/A/WindowManager"
        guard let handle = dlopen(path, RTLD_LAZY | RTLD_NOLOAD) ?? dlopen(path, RTLD_LAZY) else {
            return nil
        }
        guard
            let sharedSym = dlsym(handle, "$s13WindowManagerAAC6sharedABvgZ"),
            let createSym = dlsym(handle, "$s13WindowManagerAAC28createExposeDisableAssertionAA0deF0CyKF")
        else {
            return nil
        }
        return Pair(
            sharedBits: UInt(bitPattern: sharedSym),
            createBits: UInt(bitPattern: createSym)
        )
    }()

    static func acquireExposeDisableAssertion() -> UnsafeMutableRawPointer? {
        guard
            let pair = resolved,
            let sharedFn = UnsafeMutableRawPointer(bitPattern: pair.sharedBits),
            let createFn = UnsafeMutableRawPointer(bitPattern: pair.createBits)
        else {
            return nil
        }
        return dv_wm_acquire_expose_disable_assertion(sharedFn, createFn)
    }
}

public class ExposeGestureAssertion {
    public enum Direction { case radial }

    private let backingAssertion: UnsafeMutableRawPointer?

    public init() {
        self.backingAssertion = RealWindowManagerSymbols.acquireExposeDisableAssertion()
    }

    deinit {
        guard let ptr = backingAssertion else { return }
        // Keep the WindowManager.ExposeDisableAssertion alive briefly after Dock ends the
        // radial pinch gesture so residual trackpad inertia does not immediately trigger
        // Show Desktop / Mission Control.
        let rawAddr = UInt(bitPattern: ptr)
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(250)) {
            if let assertion = UnsafeMutableRawPointer(bitPattern: rawAddr) {
                dv_wm_release_object(assertion)
            }
        }
    }
}

@_cdecl("dv_wm_make_expose_gesture_assertion")
internal func dv_wm_make_expose_gesture_assertion() -> UnsafeMutableRawPointer {
    return Unmanaged.passRetained(ExposeGestureAssertion()).toOpaque()
}
