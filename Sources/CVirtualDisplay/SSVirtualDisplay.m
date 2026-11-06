#import "SSVirtualDisplay.h"
#import <objc/message.h>
#import <objc/runtime.h>

static NSString *const SSVirtualDisplayErrorDomain = @"SSVirtualDisplayErrorDomain";

// Private CoreGraphics class and selector names (macOS 11+).
static NSString *const kDescriptorClass = @"CGVirtualDisplayDescriptor";
static NSString *const kDisplayClass = @"CGVirtualDisplay";
static NSString *const kSettingsClass = @"CGVirtualDisplaySettings";
static NSString *const kModeClass = @"CGVirtualDisplayMode";

static NSError *SSMakeError(NSInteger code, NSString *message) {
    return [NSError errorWithDomain:SSVirtualDisplayErrorDomain code:code userInfo:@{NSLocalizedDescriptionKey: message}];
}

@implementation SSVirtualDisplayMode
- (instancetype)initWithWidth:(NSUInteger)width height:(NSUInteger)height refreshRate:(double)refreshRate {
    if ((self = [super init])) {
        _width = width;
        _height = height;
        _refreshRate = refreshRate;
    }
    return self;
}
@end

@implementation SSVirtualDisplay {
    id _display; // CGVirtualDisplay
}

+ (BOOL)isSupported {
    Class descriptor = NSClassFromString(kDescriptorClass);
    Class display = NSClassFromString(kDisplayClass);
    Class settings = NSClassFromString(kSettingsClass);
    Class mode = NSClassFromString(kModeClass);
    if (!descriptor || !display || !settings || !mode) {
        return NO;
    }
    return [display instancesRespondToSelector:NSSelectorFromString(@"initWithDescriptor:")] &&
           [display instancesRespondToSelector:NSSelectorFromString(@"applySettings:")] &&
           [display instancesRespondToSelector:NSSelectorFromString(@"displayID")] &&
           [mode instancesRespondToSelector:NSSelectorFromString(@"initWithWidth:height:refreshRate:")] &&
           [settings instancesRespondToSelector:NSSelectorFromString(@"setModes:")] &&
           [settings instancesRespondToSelector:NSSelectorFromString(@"setHiDPI:")] &&
           [descriptor instancesRespondToSelector:NSSelectorFromString(@"setMaxPixelsWide:")] &&
           [descriptor instancesRespondToSelector:NSSelectorFromString(@"setSizeInMillimeters:")];
}

- (instancetype)initWithName:(NSString *)name
                    vendorID:(uint32_t)vendorID
                   productID:(uint32_t)productID
                serialNumber:(uint32_t)serialNumber
           sizeInMillimeters:(CGSize)sizeInMillimeters
               maxPixelsWide:(uint32_t)maxPixelsWide
               maxPixelsHigh:(uint32_t)maxPixelsHigh
                       queue:(dispatch_queue_t)queue
          terminationHandler:(void (^)(void))terminationHandler
                       error:(NSError **)error {
    if (!(self = [super init])) {
        return nil;
    }
    if (![SSVirtualDisplay isSupported]) {
        if (error) *error = SSMakeError(1, @"This version of macOS does not provide the virtual display API.");
        return nil;
    }

    @try {
        id descriptor = [[NSClassFromString(kDescriptorClass) alloc] init];
        [descriptor setValue:name forKey:@"name"];
        [descriptor setValue:@(vendorID) forKey:@"vendorID"];
        [descriptor setValue:@(productID) forKey:@"productID"];
        [descriptor setValue:@(serialNumber) forKey:@"serialNum"];
        [descriptor setValue:@(maxPixelsWide) forKey:@"maxPixelsWide"];
        [descriptor setValue:@(maxPixelsHigh) forKey:@"maxPixelsHigh"];
        [descriptor setValue:[NSValue valueWithSize:NSSizeFromCGSize(sizeInMillimeters)] forKey:@"sizeInMillimeters"];

        // Display P3 primaries and D65 white point, matching Apple's built-in displays.
        // This makes the virtual display wide-gamut so colors survive the trip to the receiver's P3 panel.
        if ([descriptor respondsToSelector:NSSelectorFromString(@"setRedPrimary:")]) {
            [descriptor setValue:[NSValue valueWithPoint:NSMakePoint(0.6800, 0.3200)] forKey:@"redPrimary"];
            [descriptor setValue:[NSValue valueWithPoint:NSMakePoint(0.2650, 0.6900)] forKey:@"greenPrimary"];
            [descriptor setValue:[NSValue valueWithPoint:NSMakePoint(0.1500, 0.0600)] forKey:@"bluePrimary"];
            [descriptor setValue:[NSValue valueWithPoint:NSMakePoint(0.3127, 0.3290)] forKey:@"whitePoint"];
        }

        SEL setQueue = NSSelectorFromString(@"setDispatchQueue:");
        if ([descriptor respondsToSelector:setQueue]) {
            ((void (*)(id, SEL, id))objc_msgSend)(descriptor, setQueue, queue);
        } else {
            [descriptor setValue:queue forKey:@"queue"];
        }

        if (terminationHandler && [descriptor respondsToSelector:NSSelectorFromString(@"setTerminationHandler:")]) {
            void (^handler)(void) = [terminationHandler copy];
            id block = ^(id __unused sender, id __unused display) {
                handler();
            };
            [descriptor setValue:block forKey:@"terminationHandler"];
        }

        SEL initSel = NSSelectorFromString(@"initWithDescriptor:");
        id display = ((id (*)(id, SEL, id))objc_msgSend)([NSClassFromString(kDisplayClass) alloc], initSel, descriptor);
        if (!display) {
            if (error) *error = SSMakeError(2, @"macOS refused to create the virtual display.");
            return nil;
        }
        _display = display;
        _displayID = (CGDirectDisplayID)[[display valueForKey:@"displayID"] unsignedIntValue];
        if (_displayID == 0 || _displayID == kCGNullDirectDisplay) {
            _display = nil;
            if (error) *error = SSMakeError(3, @"The virtual display did not receive a display ID.");
            return nil;
        }
    } @catch (NSException *exception) {
        _display = nil;
        if (error) *error = SSMakeError(4, [NSString stringWithFormat:@"Virtual display API failed: %@", exception.reason]);
        return nil;
    }
    return self;
}

- (BOOL)applyModes:(NSArray<SSVirtualDisplayMode *> *)modes hiDPI:(BOOL)hiDPI {
    if (!_display || modes.count == 0) {
        return NO;
    }
    @try {
        Class modeClass = NSClassFromString(kModeClass);
        SEL modeInit = NSSelectorFromString(@"initWithWidth:height:refreshRate:");
        NSMutableArray *privateModes = [NSMutableArray arrayWithCapacity:modes.count];
        for (SSVirtualDisplayMode *mode in modes) {
            id m = ((id (*)(id, SEL, unsigned int, unsigned int, double))objc_msgSend)(
                [modeClass alloc], modeInit, (unsigned int)mode.width, (unsigned int)mode.height, mode.refreshRate);
            if (m) {
                [privateModes addObject:m];
            }
        }
        id settings = [[NSClassFromString(kSettingsClass) alloc] init];
        [settings setValue:@(hiDPI ? 1 : 0) forKey:@"hiDPI"];
        [settings setValue:privateModes forKey:@"modes"];
        SEL apply = NSSelectorFromString(@"applySettings:");
        return ((BOOL (*)(id, SEL, id))objc_msgSend)(_display, apply, settings);
    } @catch (NSException *exception) {
        return NO;
    }
}

- (void)invalidate {
    _display = nil;
}

- (void)dealloc {
    _display = nil;
}

@end
