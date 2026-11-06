#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Android Open Accessory string indices (AOA protocol v1).
typedef NS_ENUM(uint16_t, SSAccessoryStringIndex) {
    SSAccessoryStringManufacturer = 0,
    SSAccessoryStringModel = 1,
    SSAccessoryStringDescription = 2,
    SSAccessoryStringVersion = 3,
    SSAccessoryStringURI = 4,
    SSAccessoryStringSerial = 5,
};

@class SSUSBAccessoryPipe;

/// A USB device attached to this Mac (a snapshot of its IORegistry properties plus control-request helpers).
@interface SSUSBDevice : NSObject
@property (nonatomic, readonly) uint16_t vendorID;
@property (nonatomic, readonly) uint16_t productID;
@property (nonatomic, readonly) uint8_t deviceClass;
@property (nonatomic, readonly) uint32_t locationID;
@property (nonatomic, readonly) uint64_t registryEntryID;
@property (nonatomic, readonly, copy) NSString *productName;
@property (nonatomic, readonly, copy) NSString *manufacturerName;
@property (nonatomic, readonly, copy) NSString *serialNumber;

/// YES when the device has already switched to Android accessory mode (Google VID 0x18D1, PID 0x2D00-0x2D05).
@property (nonatomic, readonly) BOOL isAccessoryMode;

/// YES when the device could plausibly be an Android device worth probing (not a hub, not Apple, not a pure HID/audio/storage device).
@property (nonatomic, readonly) BOOL isAccessoryCandidate;

/// Sends AOA "get protocol". Returns the protocol version (1 or 2) or 0 when the device does not support accessory mode.
- (int)queryAccessoryProtocol;

/// Sends one AOA identification string.
- (BOOL)sendAccessoryString:(NSString *)value index:(SSAccessoryStringIndex)index;

/// Asks the device to re-enumerate in accessory mode.
- (BOOL)startAccessoryMode;

/// Opens the accessory interface's bulk endpoints. Only valid when isAccessoryMode is YES.
- (nullable SSUSBAccessoryPipe *)openAccessoryPipeWithError:(NSError **)error;

@end

/// Bulk IN/OUT pipe pair of an Android accessory.
/// Reads and writes are blocking and must each happen on their own dedicated thread.
@interface SSUSBAccessoryPipe : NSObject
@property (nonatomic, readonly) NSUInteger maxPacketSizeIn;
@property (nonatomic, readonly) NSUInteger maxPacketSizeOut;

/// Blocks until data arrives. Returns the number of bytes read, or -1 when the pipe is closed or failed.
- (NSInteger)readInto:(void *)buffer maxLength:(NSUInteger)maxLength;

/// Writes all bytes. Transfers are split so that the Android side's 16 KiB reads always complete
/// (every transfer either fills a whole 16 KiB block or ends with a short packet).
- (BOOL)write:(const void *)bytes length:(NSUInteger)length;

/// Aborts pending transfers and releases the interface. Safe to call from any thread, more than once.
- (void)close;
@end

/// Watches USB device arrival and removal.
@interface SSUSBMonitor : NSObject
- (instancetype)initWithQueue:(dispatch_queue_t)queue
                        added:(void (^)(SSUSBDevice *device))added
                      removed:(void (^)(uint64_t registryEntryID))removed;
- (instancetype)init NS_UNAVAILABLE;
- (BOOL)start;
- (void)stop;
@end

NS_ASSUME_NONNULL_END
