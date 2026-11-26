#import "TCUDeskSPI.h"

// Private interfaces (macOS 14-26, from ObjC runtime introspection). Only messaged through instances made with
// NSClassFromString, never named as a class receiver, so no private class symbol is linked.
@interface CGVirtualDisplayMode : NSObject
- (instancetype)initWithWidth:(unsigned int)width height:(unsigned int)height refreshRate:(double)refreshRate;
@end

@interface CGVirtualDisplayDescriptor : NSObject
@property (retain, nonatomic, nullable) dispatch_queue_t queue;
@property (retain, nonatomic, nullable) NSString *name;
@property (nonatomic) unsigned int maxPixelsWide;
@property (nonatomic) unsigned int maxPixelsHigh;
@property (nonatomic) CGSize sizeInMillimeters;
@property (nonatomic) unsigned int productID;
@property (nonatomic) unsigned int vendorID;
@property (nonatomic) unsigned int serialNum;
@property (copy, nonatomic, nullable) void (^terminationHandler)(id _Nullable display, id _Nullable error);
@end

@interface CGVirtualDisplaySettings : NSObject
@property (nonatomic) unsigned int hiDPI;
@property (retain, nonatomic) NSArray *modes;
@end

@interface CGVirtualDisplay : NSObject
- (nullable instancetype)initWithDescriptor:(CGVirtualDisplayDescriptor *)descriptor;
- (BOOL)applySettings:(CGVirtualDisplaySettings *)settings;
@property (readonly, nonatomic) CGDirectDisplayID displayID;
@end

BOOL TCUDeskVirtualDisplayAvailable(void) {
    return NSClassFromString(@"CGVirtualDisplay") && NSClassFromString(@"CGVirtualDisplayDescriptor")
        && NSClassFromString(@"CGVirtualDisplaySettings") && NSClassFromString(@"CGVirtualDisplayMode");
}

NSObject *TCUDeskVirtualDisplayCreate(NSString *name, uint32_t vendorID, uint32_t productID, uint32_t serial,
                                      uint32_t width, uint32_t height, BOOL hiDPI, dispatch_queue_t queue,
                                      void (^onTerminate)(void)) {
    if (!TCUDeskVirtualDisplayAvailable()) return nil;
    CGVirtualDisplayDescriptor *d = [[NSClassFromString(@"CGVirtualDisplayDescriptor") alloc] init];
    d.queue = queue;
    d.name = name;
    d.maxPixelsWide = hiDPI ? width * 2 : width;
    d.maxPixelsHigh = hiDPI ? height * 2 : height;
    d.sizeInMillimeters = CGSizeMake(width * 0.2222, height * 0.2222);  // ~114 dpi
    d.vendorID = vendorID;
    d.productID = productID;
    d.serialNum = serial;
    if (onTerminate) {
        void (^handler)(void) = [onTerminate copy];
        d.terminationHandler = ^(id display, id error) { handler(); };
    }
    CGVirtualDisplay *display = [[NSClassFromString(@"CGVirtualDisplay") alloc] initWithDescriptor:d];
    if (!display) return nil;
    CGVirtualDisplaySettings *s = [[NSClassFromString(@"CGVirtualDisplaySettings") alloc] init];
    s.hiDPI = hiDPI ? 1 : 0;
    // HiDPI: the backing mode (2x pixels) and the plain one; the caller picks the 2x mode that looks like
    // width x height points (TCUDeskSelectMode), so it does not depend on which of the two macOS starts in.
    Class modeClass = NSClassFromString(@"CGVirtualDisplayMode");
    s.modes = hiDPI ? @[[[modeClass alloc] initWithWidth:width * 2 height:height * 2 refreshRate:60],
                        [[modeClass alloc] initWithWidth:width height:height refreshRate:60]]
                    : @[[[modeClass alloc] initWithWidth:width height:height refreshRate:60]];
    if (![display applySettings:s]) return nil;
    return display;
}

CGDirectDisplayID TCUDeskVirtualDisplayID(NSObject *display) {
    return [display respondsToSelector:@selector(displayID)] ? ((CGVirtualDisplay *)display).displayID : 0;
}
