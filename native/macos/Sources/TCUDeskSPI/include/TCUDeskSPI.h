// Headless virtual displays through CoreGraphics' private CGVirtualDisplay classes (TCUDesk).
// The classes are looked up with NSClassFromString in TCUDeskSPI.m, so nothing links against a private symbol: a
// macOS without them gets nil here instead of a service that fails to launch.
#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>

NS_ASSUME_NONNULL_BEGIN

/// True when CGVirtualDisplay and its descriptor, settings and mode classes exist.
BOOL TCUDeskVirtualDisplayAvailable(void);

/// Creates a display of `width` x `height` points at 60 Hz. `hiDPI`: 2x backing (a Retina display); it offers both a
/// 2x and a 1x mode, and the caller selects the 2x one (CGDisplayCopyAllDisplayModes with duplicate low-res modes). Keep the returned object alive
/// for as long as the display should exist: releasing it (or this process ending) removes the display. macOS keeps
/// the arrangement per vendor/product/serial, so a stable triple per slot lands where it was parked last time.
/// `onTerminate` runs on `queue` if the window server ends the display. nil on failure.
NSObject *_Nullable TCUDeskVirtualDisplayCreate(NSString *name, uint32_t vendorID, uint32_t productID, uint32_t serial,
                                                uint32_t width, uint32_t height, BOOL hiDPI, dispatch_queue_t queue,
                                                void (^_Nullable onTerminate)(void));

/// The display id of an object from TCUDeskVirtualDisplayCreate (0 if it is not one).
CGDirectDisplayID TCUDeskVirtualDisplayID(NSObject *display);

NS_ASSUME_NONNULL_END
