#import "SSUSBAccessory.h"

#import <IOKit/IOKitLib.h>
#import <IOKit/IOCFPlugIn.h>
#import <IOKit/usb/IOUSBLib.h>

// Android Open Accessory protocol constants.
static const uint8_t kAOAGetProtocol = 51;
static const uint8_t kAOASendString = 52;
static const uint8_t kAOAStart = 53;
static const uint16_t kSSGoogleVendorID = 0x18D1;
static const uint16_t kAccessoryPIDFirst = 0x2D00;
static const uint16_t kAccessoryPIDLast = 0x2D05;
static const uint16_t kSSAppleVendorID = 0x05AC;

// Android's f_accessory driver completes a read when 16 KiB arrive or a short packet ends the transfer.
static const NSUInteger kAndroidReadSize = 16384;
// Largest single bulk OUT transfer. Must be a multiple of kAndroidReadSize.
static const NSUInteger kMaxOutTransfer = 16 * kAndroidReadSize;

static NSString *const SSUSBErrorDomain = @"SSUSBAccessoryErrorDomain";

static NSError *SSUSBError(NSInteger code, NSString *message) {
    return [NSError errorWithDomain:SSUSBErrorDomain code:code userInfo:@{NSLocalizedDescriptionKey: message}];
}

static id SSCopyProperty(io_service_t service, NSString *key) {
    CFTypeRef value = IORegistryEntryCreateCFProperty(service, (__bridge CFStringRef)key, kCFAllocatorDefault, 0);
    return CFBridgingRelease(value);
}

static NSString *SSStringProperty(io_service_t service, NSArray<NSString *> *keys) {
    for (NSString *key in keys) {
        id value = SSCopyProperty(service, key);
        if ([value isKindOfClass:[NSString class]] && [(NSString *)value length] > 0) {
            return value;
        }
    }
    return @"";
}

static uint32_t SSNumberProperty(io_service_t service, NSString *key) {
    id value = SSCopyProperty(service, key);
    return [value isKindOfClass:[NSNumber class]] ? [(NSNumber *)value unsignedIntValue] : 0;
}

#pragma mark - Pipe

@implementation SSUSBAccessoryPipe {
    IOUSBDeviceInterface650 **_device;
    IOUSBInterfaceInterface650 **_interface;
    UInt8 _pipeIn;
    UInt8 _pipeOut;
    NSCondition *_condition;
    BOOL _closed;
    NSInteger _inUse;
}

- (instancetype)initWithDevice:(IOUSBDeviceInterface650 **)device
                     interface:(IOUSBInterfaceInterface650 **)interface
                        pipeIn:(UInt8)pipeIn
                       pipeOut:(UInt8)pipeOut
                     packetIn:(NSUInteger)packetIn
                    packetOut:(NSUInteger)packetOut {
    if ((self = [super init])) {
        _device = device;
        _interface = interface;
        _pipeIn = pipeIn;
        _pipeOut = pipeOut;
        _maxPacketSizeIn = packetIn > 0 ? packetIn : 512;
        _maxPacketSizeOut = packetOut > 0 ? packetOut : 512;
        _condition = [[NSCondition alloc] init];
    }
    return self;
}

/// Marks a transfer as in progress. Returns NO once the pipe is closed (the interface may already be released).
- (BOOL)beginUse {
    [_condition lock];
    BOOL usable = !_closed;
    if (usable) _inUse++;
    [_condition unlock];
    return usable;
}

- (void)endUse {
    [_condition lock];
    _inUse--;
    if (_inUse == 0) [_condition broadcast];
    [_condition unlock];
}

- (NSInteger)readInto:(void *)buffer maxLength:(NSUInteger)maxLength {
    // Reading exactly one max-size packet per transfer means every read completes as soon as a packet arrives,
    // regardless of whether the Android side terminates its writes with a short packet.
    UInt32 size = (UInt32)MIN(maxLength, _maxPacketSizeIn);
    for (int attempt = 0; attempt < 2; attempt++) {
        if (![self beginUse]) {
            return -1;
        }
        UInt32 got = size;
        IOReturn kr = (*_interface)->ReadPipe(_interface, _pipeIn, buffer, &got);
        if (kr == kIOUSBPipeStalled && attempt == 0) {
            (*_interface)->ClearPipeStallBothEnds(_interface, _pipeIn);
        }
        [self endUse];
        if (kr == kIOReturnSuccess) {
            return (NSInteger)got;
        }
        if (kr != kIOUSBPipeStalled) {
            return -1;
        }
    }
    return -1;
}

- (BOOL)writeTransfer:(const uint8_t *)bytes length:(UInt32)length {
    for (int attempt = 0; attempt < 2; attempt++) {
        if (![self beginUse]) {
            return NO;
        }
        IOReturn kr = (*_interface)->WritePipeTO(_interface, _pipeOut, (void *)bytes, length, 3000, 10000);
        if (kr == kIOUSBPipeStalled && attempt == 0) {
            (*_interface)->ClearPipeStallBothEnds(_interface, _pipeOut);
        }
        [self endUse];
        if (kr == kIOReturnSuccess) {
            return YES;
        }
        if (kr != kIOUSBPipeStalled) {
            return NO;
        }
    }
    return NO;
}

- (BOOL)write:(const void *)bytes length:(NSUInteger)length {
    const uint8_t *cursor = bytes;
    NSUInteger remaining = length;
    while (remaining > 0) {
        NSUInteger chunk = MIN(remaining, kMaxOutTransfer);
        NSUInteger tail = chunk % kAndroidReadSize;
        if (tail != 0 && tail % _maxPacketSizeOut == 0) {
            // The final Android read of this transfer would not see a short packet and would wait for more data.
            // End the transfer one byte early so it terminates with a short packet; the byte goes out next.
            chunk -= 1;
        }
        if (![self writeTransfer:cursor length:(UInt32)chunk]) {
            return NO;
        }
        cursor += chunk;
        remaining -= chunk;
    }
    return YES;
}

- (void)close {
    [_condition lock];
    if (_closed) {
        [_condition unlock];
        return;
    }
    _closed = YES;
    [_condition unlock];
    if (!_interface) {
        return;
    }
    // Abort to unblock transfers in progress, wait until they returned, then release the interface right away so
    // the accessory can be opened again (for example when the tablet app reconnects).
    (*_interface)->AbortPipe(_interface, _pipeIn);
    (*_interface)->AbortPipe(_interface, _pipeOut);
    [_condition lock];
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:5];
    while (_inUse > 0 && [_condition waitUntilDate:deadline]) {}
    BOOL idle = _inUse == 0;
    [_condition unlock];
    if (idle) {
        [self releaseResources];
    }
}

- (void)releaseResources {
    if (_interface) {
        (*_interface)->USBInterfaceClose(_interface);
        (*_interface)->Release(_interface);
        _interface = NULL;
    }
    if (_device) {
        (*_device)->USBDeviceClose(_device);
        (*_device)->Release(_device);
        _device = NULL;
    }
}

- (void)dealloc {
    [self close];
    [self releaseResources];
}

@end

#pragma mark - Device

@implementation SSUSBDevice {
    io_service_t _service;
    IOUSBDeviceInterface650 **_deviceInterface;
}

- (instancetype)initWithService:(io_service_t)service {
    if ((self = [super init])) {
        IOObjectRetain(service);
        _service = service;
        _vendorID = (uint16_t)SSNumberProperty(service, @"idVendor");
        _productID = (uint16_t)SSNumberProperty(service, @"idProduct");
        _deviceClass = (uint8_t)SSNumberProperty(service, @"bDeviceClass");
        _locationID = SSNumberProperty(service, @"locationID");
        uint64_t entryID = 0;
        IORegistryEntryGetRegistryEntryID(service, &entryID);
        _registryEntryID = entryID;
        _productName = SSStringProperty(service, @[@"kUSBProductString", @"USB Product Name", @"Product Name"]);
        _manufacturerName = SSStringProperty(service, @[@"kUSBVendorString", @"USB Vendor Name"]);
        _serialNumber = SSStringProperty(service, @[@"kUSBSerialNumberString", @"USB Serial Number"]);
        if (_productName.length == 0) {
            io_name_t name;
            if (IORegistryEntryGetName(service, name) == KERN_SUCCESS) {
                _productName = [NSString stringWithUTF8String:name] ?: @"";
            }
        }
    }
    return self;
}

- (void)dealloc {
    if (_deviceInterface) {
        (*_deviceInterface)->Release(_deviceInterface);
        _deviceInterface = NULL;
    }
    if (_service) {
        IOObjectRelease(_service);
    }
}

- (NSString *)description {
    return [NSString stringWithFormat:@"<SSUSBDevice %04x:%04x '%@' '%@' loc=0x%08x>", _vendorID, _productID, _manufacturerName, _productName, _locationID];
}

- (BOOL)isAccessoryMode {
    return _vendorID == kSSGoogleVendorID && _productID >= kAccessoryPIDFirst && _productID <= kAccessoryPIDLast;
}

- (BOOL)isAccessoryCandidate {
    if (_vendorID == kSSAppleVendorID || _vendorID == 0) {
        return NO;
    }
    // Device classes that can never be an Android phone or tablet: hub, HID, wireless controller, billboard, video, audio.
    switch (_deviceClass) {
        case 0x00: case 0x02: case 0x06: case 0xEF: case 0xFF:
            break;
        default:
            return NO;
    }
    // Look at the interfaces that are currently published. Android devices expose a vendor-specific (MTP/ADB/accessory),
    // still-image (PTP/MTP) or CDC (tethering) interface. In charge-only mode some expose none at all, which is fine to probe.
    io_iterator_t iterator = IO_OBJECT_NULL;
    if (IORegistryEntryGetChildIterator(_service, kIOServicePlane, &iterator) != KERN_SUCCESS) {
        return YES;
    }
    BOOL sawInterface = NO;
    BOOL interesting = NO;
    io_service_t child;
    while ((child = IOIteratorNext(iterator))) {
        if (IOObjectConformsTo(child, "IOUSBHostInterface")) {
            sawInterface = YES;
            uint32_t cls = SSNumberProperty(child, @"bInterfaceClass");
            if (cls == 0xFF || cls == 0x06 || cls == 0x02 || cls == 0x0A || cls == 0xE0) {
                interesting = YES;
            }
        }
        IOObjectRelease(child);
    }
    IOObjectRelease(iterator);
    return interesting || !sawInterface;
}

- (IOUSBDeviceInterface650 **)deviceInterface {
    if (_deviceInterface) {
        return _deviceInterface;
    }
    IOCFPlugInInterface **plugin = NULL;
    SInt32 score = 0;
    kern_return_t kr = IOCreatePlugInInterfaceForService(_service, kIOUSBDeviceUserClientTypeID, kIOCFPlugInInterfaceID, &plugin, &score);
    if (kr != KERN_SUCCESS || !plugin) {
        return NULL;
    }
    IOUSBDeviceInterface650 **device = NULL;
    HRESULT result = (*plugin)->QueryInterface(plugin, CFUUIDGetUUIDBytes(kIOUSBDeviceInterfaceID650), (LPVOID *)&device);
    (*plugin)->Release(plugin);
    if (result != S_OK || !device) {
        return NULL;
    }
    _deviceInterface = device;
    return device;
}

- (IOReturn)controlRequestWithDirection:(UInt8)direction request:(UInt8)request value:(UInt16)value index:(UInt16)index data:(void *)data length:(UInt16)length transferred:(UInt32 *)transferred {
    IOUSBDeviceInterface650 **device = [self deviceInterface];
    if (!device) {
        return kIOReturnNoDevice;
    }
    IOUSBDevRequestTO req;
    memset(&req, 0, sizeof(req));
    req.bmRequestType = USBmakebmRequestType(direction, kUSBVendor, kUSBDevice);
    req.bRequest = request;
    req.wValue = value;
    req.wIndex = index;
    req.wLength = length;
    req.pData = data;
    req.noDataTimeout = 1000;
    req.completionTimeout = 2000;
    // Control requests on the default pipe do not require the device to be opened (another client may own it).
    IOReturn kr = (*device)->DeviceRequestTO(device, &req);
    if (kr == kIOReturnNotOpen || kr == kIOReturnExclusiveAccess) {
        if ((*device)->USBDeviceOpen(device) == kIOReturnSuccess) {
            kr = (*device)->DeviceRequestTO(device, &req);
            (*device)->USBDeviceClose(device);
        }
    }
    if (transferred) {
        *transferred = req.wLenDone;
    }
    return kr;
}

- (int)queryAccessoryProtocol {
    uint16_t version = 0;
    UInt32 done = 0;
    IOReturn kr = [self controlRequestWithDirection:kUSBIn request:kAOAGetProtocol value:0 index:0 data:&version length:sizeof(version) transferred:&done];
    if (kr != kIOReturnSuccess || done < 2) {
        return 0;
    }
    version = CFSwapInt16LittleToHost(version);
    return (version >= 1 && version <= 32) ? (int)version : 0;
}

- (BOOL)sendAccessoryString:(NSString *)value index:(SSAccessoryStringIndex)index {
    NSData *utf8 = [value dataUsingEncoding:NSUTF8StringEncoding] ?: [NSData data];
    NSMutableData *payload = [NSMutableData dataWithData:utf8];
    uint8_t terminator = 0;
    [payload appendBytes:&terminator length:1];
    IOReturn kr = [self controlRequestWithDirection:kUSBOut request:kAOASendString value:0 index:index data:payload.mutableBytes length:(UInt16)payload.length transferred:NULL];
    return kr == kIOReturnSuccess;
}

- (BOOL)startAccessoryMode {
    IOReturn kr = [self controlRequestWithDirection:kUSBOut request:kAOAStart value:0 index:0 data:NULL length:0 transferred:NULL];
    // The device drops off the bus as it switches; a "no device" result after the request was delivered is still success.
    return kr == kIOReturnSuccess || kr == kIOReturnNoDevice || kr == kIOReturnNotResponding;
}

- (SSUSBAccessoryPipe *)openAccessoryPipeWithError:(NSError **)error {
    if (!self.isAccessoryMode) {
        if (error) *error = SSUSBError(1, @"The device is not in accessory mode.");
        return nil;
    }
    IOUSBDeviceInterface650 **device = [self deviceInterface];
    if (!device) {
        if (error) *error = SSUSBError(2, @"Could not access the USB device.");
        return nil;
    }
    IOReturn kr = (*device)->USBDeviceOpen(device);
    BOOL deviceOpened = (kr == kIOReturnSuccess);
    if (!deviceOpened) {
        kr = (*device)->USBDeviceOpenSeize(device);
        deviceOpened = (kr == kIOReturnSuccess);
    }

    UInt8 configuration = 0;
    (*device)->GetConfiguration(device, &configuration);
    if (configuration == 0) {
        IOUSBConfigurationDescriptorPtr descriptor = NULL;
        if (!deviceOpened || (*device)->GetConfigurationDescriptorPtr(device, 0, &descriptor) != kIOReturnSuccess || !descriptor ||
            (*device)->SetConfiguration(device, descriptor->bConfigurationValue) != kIOReturnSuccess) {
            if (deviceOpened) (*device)->USBDeviceClose(device);
            if (error) *error = SSUSBError(3, @"Could not configure the accessory.");
            return nil;
        }
    }

    IOUSBFindInterfaceRequest request = {
        .bInterfaceClass = kIOUSBFindInterfaceDontCare,
        .bInterfaceSubClass = kIOUSBFindInterfaceDontCare,
        .bInterfaceProtocol = kIOUSBFindInterfaceDontCare,
        .bAlternateSetting = kIOUSBFindInterfaceDontCare,
    };
    io_iterator_t iterator = IO_OBJECT_NULL;
    if ((*device)->CreateInterfaceIterator(device, &request, &iterator) != kIOReturnSuccess) {
        if (deviceOpened) (*device)->USBDeviceClose(device);
        if (error) *error = SSUSBError(4, @"Could not enumerate accessory interfaces.");
        return nil;
    }

    SSUSBAccessoryPipe *pipe = nil;
    io_service_t service;
    while (!pipe && (service = IOIteratorNext(iterator))) {
        IOCFPlugInInterface **plugin = NULL;
        SInt32 score = 0;
        IOUSBInterfaceInterface650 **interface = NULL;
        if (IOCreatePlugInInterfaceForService(service, kIOUSBInterfaceUserClientTypeID, kIOCFPlugInInterfaceID, &plugin, &score) == KERN_SUCCESS && plugin) {
            (*plugin)->QueryInterface(plugin, CFUUIDGetUUIDBytes(kIOUSBInterfaceInterfaceID650), (LPVOID *)&interface);
            (*plugin)->Release(plugin);
        }
        IOObjectRelease(service);
        if (!interface) {
            continue;
        }
        UInt8 cls = 0, sub = 0, proto = 0;
        (*interface)->GetInterfaceClass(interface, &cls);
        (*interface)->GetInterfaceSubClass(interface, &sub);
        (*interface)->GetInterfaceProtocol(interface, &proto);
        // The accessory interface is vendor specific 0xFF/0xFF/0x00. 0xFF/0x42/0x01 is ADB, which we leave alone.
        if (!(cls == 0xFF && sub == 0xFF && proto == 0x00)) {
            (*interface)->Release(interface);
            continue;
        }
        if ((*interface)->USBInterfaceOpen(interface) != kIOReturnSuccess &&
            (*interface)->USBInterfaceOpenSeize(interface) != kIOReturnSuccess) {
            (*interface)->Release(interface);
            continue;
        }
        UInt8 endpoints = 0;
        (*interface)->GetNumEndpoints(interface, &endpoints);
        UInt8 pipeIn = 0, pipeOut = 0;
        UInt16 packetIn = 0, packetOut = 0;
        for (UInt8 ref = 1; ref <= endpoints; ref++) {
            UInt8 direction = 0, number = 0, transferType = 0, interval = 0;
            UInt16 maxPacket = 0;
            if ((*interface)->GetPipeProperties(interface, ref, &direction, &number, &transferType, &maxPacket, &interval) != kIOReturnSuccess) {
                continue;
            }
            if (transferType != kUSBBulk) continue;
            if (direction == kUSBIn && pipeIn == 0) { pipeIn = ref; packetIn = maxPacket; }
            if (direction == kUSBOut && pipeOut == 0) { pipeOut = ref; packetOut = maxPacket; }
        }
        if (pipeIn == 0 || pipeOut == 0) {
            (*interface)->USBInterfaceClose(interface);
            (*interface)->Release(interface);
            continue;
        }
        // The pipe takes over the device interface reference (and the open, if we got one).
        IOUSBDeviceInterface650 **ownedDevice = device;
        if (!deviceOpened) {
            (*ownedDevice)->USBDeviceOpen(ownedDevice); // best effort so the pipe's close is balanced
        }
        _deviceInterface = NULL;
        pipe = [[SSUSBAccessoryPipe alloc] initWithDevice:ownedDevice interface:interface pipeIn:pipeIn pipeOut:pipeOut packetIn:packetIn packetOut:packetOut];
    }
    IOObjectRelease(iterator);

    if (!pipe) {
        if (deviceOpened) (*device)->USBDeviceClose(device);
        if (error) *error = SSUSBError(5, @"The accessory interface was not found or could not be opened.");
    }
    return pipe;
}

@end

#pragma mark - Monitor

@implementation SSUSBMonitor {
    dispatch_queue_t _queue;
    void (^_added)(SSUSBDevice *);
    void (^_removed)(uint64_t);
    IONotificationPortRef _port;
    io_iterator_t _addedIterator;
    io_iterator_t _removedIterator;
}

static void SSDeviceAddedCallback(void *refcon, io_iterator_t iterator) {
    SSUSBMonitor *monitor = (__bridge SSUSBMonitor *)refcon;
    io_service_t service;
    while ((service = IOIteratorNext(iterator))) {
        SSUSBDevice *device = [[SSUSBDevice alloc] initWithService:service];
        IOObjectRelease(service);
        if (monitor->_added) monitor->_added(device);
    }
}

static void SSDeviceRemovedCallback(void *refcon, io_iterator_t iterator) {
    SSUSBMonitor *monitor = (__bridge SSUSBMonitor *)refcon;
    io_service_t service;
    while ((service = IOIteratorNext(iterator))) {
        uint64_t entryID = 0;
        IORegistryEntryGetRegistryEntryID(service, &entryID);
        IOObjectRelease(service);
        if (monitor->_removed) monitor->_removed(entryID);
    }
}

- (instancetype)initWithQueue:(dispatch_queue_t)queue added:(void (^)(SSUSBDevice *))added removed:(void (^)(uint64_t))removed {
    if ((self = [super init])) {
        _queue = queue;
        _added = [added copy];
        _removed = [removed copy];
    }
    return self;
}

- (BOOL)start {
    if (_port) {
        return YES;
    }
    _port = IONotificationPortCreate(kIOMainPortDefault);
    if (!_port) {
        return NO;
    }
    IONotificationPortSetDispatchQueue(_port, _queue);
    kern_return_t kr = IOServiceAddMatchingNotification(_port, kIOFirstMatchNotification, IOServiceMatching("IOUSBHostDevice"),
                                                        SSDeviceAddedCallback, (__bridge void *)self, &_addedIterator);
    if (kr != KERN_SUCCESS) {
        [self stop];
        return NO;
    }
    kr = IOServiceAddMatchingNotification(_port, kIOTerminatedNotification, IOServiceMatching("IOUSBHostDevice"),
                                          SSDeviceRemovedCallback, (__bridge void *)self, &_removedIterator);
    if (kr != KERN_SUCCESS) {
        [self stop];
        return NO;
    }
    // Arm the notifications and report devices that are already attached, on the monitor's queue.
    dispatch_async(_queue, ^{
        SSDeviceAddedCallback((__bridge void *)self, self->_addedIterator);
        SSDeviceRemovedCallback((__bridge void *)self, self->_removedIterator);
    });
    return YES;
}

- (void)stop {
    if (_addedIterator) { IOObjectRelease(_addedIterator); _addedIterator = IO_OBJECT_NULL; }
    if (_removedIterator) { IOObjectRelease(_removedIterator); _removedIterator = IO_OBJECT_NULL; }
    if (_port) { IONotificationPortDestroy(_port); _port = NULL; }
}

- (void)dealloc {
    [self stop];
}

@end
