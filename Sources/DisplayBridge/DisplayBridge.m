#import "DisplayBridge.h"
#import <CoreGraphics/CoreGraphics.h>

// CoreGraphics virtual displays have no public SDK declaration. Resolve
// everything at runtime so the rest of the app works if macOS removes them.
@protocol MCDescriptor
- (void)setName:(NSString *)value;
- (void)setVendorID:(uint32_t)value;
- (void)setProductID:(uint32_t)value;
- (void)setSerialNum:(uint32_t)value;
- (void)setMaxPixelsWide:(uint32_t)value;
- (void)setMaxPixelsHigh:(uint32_t)value;
- (void)setSizeInMillimeters:(CGSize)value;
- (void)setDispatchQueue:(dispatch_queue_t)value;
@end
@protocol MCMode
- (instancetype)initWithWidth:(uint32_t)w height:(uint32_t)h refreshRate:(double)hz;
@end
@protocol MCSettings
- (void)setModes:(NSArray *)modes;
- (void)setHiDPI:(uint32_t)enabled;
@end
@protocol MCDevice
- (instancetype)initWithDescriptor:(id)description;
- (BOOL)applySettings:(id)settings;
- (uint32_t)displayID;
@end

@implementation MCDisplay {
    id<MCDevice> _device;
}
- (instancetype)initWithWidth:(uint32_t)width height:(uint32_t)height {
    if (!(self = [super init])) return nil;
    @try {
        id<MCDescriptor> descriptor = [NSClassFromString(@"CGVirtualDisplayDescriptor") new];
        id<MCSettings> settings = [NSClassFromString(@"CGVirtualDisplaySettings") new];
        id<MCMode> mode = [(id<MCMode>)[NSClassFromString(@"CGVirtualDisplayMode") alloc]
                            initWithWidth:width height:height refreshRate:60.0];
        if (!descriptor || !mode || !settings) return nil;
        [descriptor setName:@"Mac Build Tools"];
        [descriptor setVendorID:0x4d43];
        [descriptor setProductID:0x1001];
        [descriptor setSerialNum:(arc4random() | 1)];
        [descriptor setMaxPixelsWide:width];
        [descriptor setMaxPixelsHigh:height];
        [descriptor setSizeInMillimeters:CGSizeMake(width * 0.235, height * 0.235)];
        [descriptor setDispatchQueue:dispatch_get_main_queue()];
        [settings setHiDPI:0];
        [settings setModes:@[mode]];
        _device = [(id<MCDevice>)[NSClassFromString(@"CGVirtualDisplay") alloc] initWithDescriptor:descriptor];
        if (![_device applySettings:settings] || !_device.displayID) return nil;
        _identifier = _device.displayID;
    } @catch (NSException *exception) {
        return nil;
    }
    return self;
}
@end
