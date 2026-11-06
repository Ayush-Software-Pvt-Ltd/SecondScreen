#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>

NS_ASSUME_NONNULL_BEGIN

/// One display mode offered by a virtual display.
/// For HiDPI displays the size is in points; the backing framebuffer is twice as large in each dimension.
@interface SSVirtualDisplayMode : NSObject
@property (nonatomic, readonly) NSUInteger width;
@property (nonatomic, readonly) NSUInteger height;
@property (nonatomic, readonly) double refreshRate;
- (instancetype)initWithWidth:(NSUInteger)width height:(NSUInteger)height refreshRate:(double)refreshRate;
@end

/// A virtual monitor attached to this Mac, backed by the private CGVirtualDisplay API.
/// The display exists for as long as this object is alive (or until -invalidate is called).
@interface SSVirtualDisplay : NSObject

/// YES when the private CoreGraphics classes this wrapper needs are present and respond to the expected selectors.
+ (BOOL)isSupported;

@property (nonatomic, readonly) CGDirectDisplayID displayID;

- (nullable instancetype)initWithName:(NSString *)name
                             vendorID:(uint32_t)vendorID
                            productID:(uint32_t)productID
                         serialNumber:(uint32_t)serialNumber
                    sizeInMillimeters:(CGSize)sizeInMillimeters
                        maxPixelsWide:(uint32_t)maxPixelsWide
                        maxPixelsHigh:(uint32_t)maxPixelsHigh
                                queue:(dispatch_queue_t)queue
                   terminationHandler:(nullable void (^)(void))terminationHandler
                                error:(NSError **)error NS_SWIFT_NAME(init(name:vendorID:productID:serialNumber:sizeInMillimeters:maxPixelsWide:maxPixelsHigh:queue:terminationHandler:));

- (instancetype)init NS_UNAVAILABLE;

/// Replaces the list of modes. The first mode becomes the preferred (default) mode.
- (BOOL)applyModes:(NSArray<SSVirtualDisplayMode *> *)modes hiDPI:(BOOL)hiDPI;

/// Removes the display from the system immediately.
- (void)invalidate;

@end

NS_ASSUME_NONNULL_END
