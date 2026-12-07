/*
 * trackpointd.m — ThinkPad TrackPoint macOS menu bar app
 *
 * Key remap: per-device hidutil — modifier swap and Right Option -> F18,
 *            then F18 -> a configurable shortcut (per frontmost app)
 * Unified CGEventTap at kCGHIDEventTap:
 *   - Native middle-button filtering (firmware owns wheel generation)
 *   - Software sensitivity fallback
 * Exact-device HID value callback: pointer-origin confirmation
 * Detection/config: IOHIDManager, exact TrackPoint Keyboard II USB/BLE IDs
 *
 * Compile:
 *   clang -O2 -fobjc-arc -o trackpointd trackpointd.m \
 *     -framework Cocoa -framework ApplicationServices -framework CoreAudio \
 *     -framework IOKit -lm
 */

#import <Cocoa/Cocoa.h>
#import <ApplicationServices/ApplicationServices.h>
#import <CoreAudio/CoreAudio.h>
#import <IOKit/hid/IOHIDManager.h>
#import <IOKit/hidsystem/IOHIDLib.h>
#import <math.h>
#import <mach/mach_time.h>
#import <assert.h>
#import <float.h>
#import <dlfcn.h>
#import "version.h"
#import "updates.h"
#import "upgrade.h"
#import "icon.h"
#import "scrolling.h"

/* ── Config ───────────────────────────────────────────────────── */
#define TP_SENSITIVITY_DEFAULT  5   /* 1-9 scale, 5 = neutral */
#define LENOVO_VID              0x17EF
#define TP_USB_PID              0x60EE
#define TP_BLE_PID              0x60E1
#define TP_COMPACT_PID          0x6048  /* ThinkPad Compact Bluetooth Keyboard with TrackPoint */
/* ─────────────────────────────────────────────────────────────── */

#define HID_LEFT_OPTION   "0x7000000E2"
#define HID_LEFT_CMD      "0x7000000E3"
#define HID_RIGHT_OPTION  "0x7000000E6"
#define HID_F18           "0x70000006D"

#define PREF_SENSITIVITY  @"tpSensitivity"
#define PREF_F18          @"tpF18Enabled"
#define PREF_SWAP         @"tpSwapEnabled"
#define PREF_SCROLL       @"tpPreferredScroll"
#define PREF_FN_LOCK      @"tpFnLock"
#define PREF_F12_MODE     @"tpF12Mode"
#define PREF_F12_URL      @"tpF12URL"
#define PREF_F12_TEXT     @"tpF12Text"
#define PREF_F12_FILES    @"tpF12Files"
#define PREF_ENABLED      @"tpEnabled"
#define PREF_BLOCK_MIDDLE @"tpBlockMiddleClick"
#define PREF_RO_SHORTCUT  @"tpRightOptionShortcut"
#define PREF_RO_APPS      @"tpRightOptionApps"

/* hidutil turns Right Option into F18 on the matched keyboard only; the event
 * tap then turns that device's F18 into the configured shortcut. */
#define TP_KEY_F18        79
#define TP_SHORTCUT_FLAGS (kCGEventFlagMaskShift | kCGEventFlagMaskControl | \
                           kCGEventFlagMaskAlternate | kCGEventFlagMaskCommand)
#define TP_PENDING_KEYBOARD_RO (-3) /* recorder: Keyboard II Right Option (F18) held */
#define TP_RO_APPS_MAX    32

#define LOG(fmt, ...) fprintf(stderr, "[tp] " fmt "\n", ##__VA_ARGS__)

static CFMachPortRef     s_tap        = NULL;   /* unified event tap */
static CFRunLoopSourceRef s_tapSource = NULL;
static uint64_t          s_lastMiddleClickTime = 0;

static bool    s_f18Enabled  = true;
static bool    s_swapEnabled = true;
static bool    s_enabled     = true;
static bool    s_blockMiddle = false;  /* swallow the middle-button click (opens links in new tabs) */
static int     s_sensitivity = TP_SENSITIVITY_DEFAULT;  /* 1-9 */
static bool    s_preferredScroll = true;
static bool    s_fnLock = false;
static bool    s_naturalScroll = false;
static NSTimer      *s_imTimer = nil;       /* Input Monitoring permission poll timer */
static IOHIDManagerRef s_hidManager = NULL;

/* ── Right Option shortcut ─────────────────────────────────────
 * A shortcut is {key, flags, label}; app overrides add {bundle, name}.
 * A modifier key alone (e.g. Right Option for Windows App) has flags 0. */
static NSDictionary *s_roShortcut = nil;
static NSArray<NSDictionary *> *s_roApps = nil;
static bool s_roRecording = false;     /* settings recorder sees raw F18 */
static bool s_roActive = false;        /* a converted press is held */
static CGKeyCode s_roActiveKey = 0;
static CGEventFlags s_roActiveMods = 0; /* modifiers synthesized for the press */

static bool tp_is_modifier_key(CGKeyCode key) {
    return key >= 54 && key <= 62 && key != 57; /* excludes Caps Lock */
}

static CGEventFlags tp_modifier_key_flag(CGKeyCode key) {
    switch (key) {
        case 54: case 55: return kCGEventFlagMaskCommand;
        case 56: case 60: return kCGEventFlagMaskShift;
        case 58: case 61: return kCGEventFlagMaskAlternate;
        case 59: case 62: return kCGEventFlagMaskControl;
        default: return 0;
    }
}

/* Device-dependent side bits (NX_DEVICE*KEYMASK) so apps can tell left from right. */
static CGEventFlags tp_modifier_side_flag(CGKeyCode key) {
    switch (key) {
        case 59: return 0x01;   case 56: return 0x02;   case 60: return 0x04;
        case 55: return 0x08;   case 54: return 0x10;   case 58: return 0x20;
        case 61: return 0x40;   case 62: return 0x2000;
        default: return 0;
    }
}

static NSString *tp_shortcut_label(CGKeyCode key, CGEventFlags flags, NSString *chars) {
    static NSDictionary<NSNumber *, NSString *> *names;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        names = @{@49:@"Space", @36:@"Return", @48:@"Tab", @51:@"Delete", @53:@"Esc",
            @123:@"←", @124:@"→", @125:@"↓", @126:@"↑", @102:@"英数", @104:@"かな",
            @122:@"F1", @120:@"F2", @99:@"F3", @118:@"F4", @96:@"F5", @97:@"F6",
            @98:@"F7", @100:@"F8", @101:@"F9", @109:@"F10", @103:@"F11", @111:@"F12",
            @105:@"F13", @107:@"F14", @113:@"F15", @106:@"F16", @64:@"F17", @79:@"F18",
            @80:@"F19", @90:@"F20", @54:@"Right ⌘", @55:@"Left ⌘", @56:@"Left ⇧",
            @60:@"Right ⇧", @58:@"Left ⌥", @61:@"Right ⌥", @59:@"Left ⌃", @62:@"Right ⌃"};
    });
    NSMutableString *label = [NSMutableString string];
    if (flags & kCGEventFlagMaskControl) [label appendString:@"⌃"];
    if (flags & kCGEventFlagMaskAlternate) [label appendString:@"⌥"];
    if (flags & kCGEventFlagMaskShift) [label appendString:@"⇧"];
    if (flags & kCGEventFlagMaskCommand) [label appendString:@"⌘"];
    NSString *name = names[@(key)];
    NSString *typed = [chars stringByTrimmingCharactersInSet:
        NSCharacterSet.whitespaceAndNewlineCharacterSet].uppercaseString;
    if (!name) name = typed.length == 1 ? typed : [NSString stringWithFormat:@"Key %u", key];
    [label appendString:name];
    return label;
}

/* Right Option stays Right Option unless the user picks something else. */
static NSDictionary *tp_default_shortcut(void) {
    return @{@"key":@61, @"flags":@0, @"label":@"Right ⌥"};
}

/* Stored preferences are untrusted: reject wrong types and unusable keys. */
static NSDictionary *tp_valid_shortcut(id value) {
    if (![value isKindOfClass:NSDictionary.class]) return nil;
    id key = value[@"key"], flags = value[@"flags"], label = value[@"label"];
    if (![key isKindOfClass:NSNumber.class] || ![flags isKindOfClass:NSNumber.class]) return nil;
    NSInteger code = [key integerValue];
    if (code < 0 || code > 127 || code == 57 || code == 63) return nil; /* Caps Lock, Fn */
    CGEventFlags mask = tp_is_modifier_key((CGKeyCode)code)
        ? 0 : ([flags unsignedLongLongValue] & TP_SHORTCUT_FLAGS);
    NSString *text = [label isKindOfClass:NSString.class] && [label length] &&
        [label length] <= 32 ? label : tp_shortcut_label((CGKeyCode)code, mask, nil);
    NSMutableDictionary *result = [@{@"key":@(code), @"flags":@(mask), @"label":text} mutableCopy];
    for (NSString *field in @[@"bundle", @"name"])
        if ([value[field] isKindOfClass:NSString.class] && [value[field] length])
            result[field] = value[field];
    return result;
}

static NSArray<NSDictionary *> *tp_valid_app_shortcuts(id value) {
    NSMutableArray *apps = [NSMutableArray array];
    NSMutableSet *seen = [NSMutableSet set];
    if (![value isKindOfClass:NSArray.class]) return apps;
    for (id item in value) {
        NSDictionary *app = tp_valid_shortcut(item);
        if (!app[@"bundle"] || [seen containsObject:app[@"bundle"]]) continue;
        [seen addObject:app[@"bundle"]];
        [apps addObject:app];
        if (apps.count >= TP_RO_APPS_MAX) break;
    }
    return apps;
}

static NSDictionary *tp_shortcut_for_app(NSString *bundle) {
    if (bundle)
        for (NSDictionary *app in s_roApps)
            if ([app[@"bundle"] isEqualToString:bundle]) return app;
    return s_roShortcut ?: tp_default_shortcut();
}

static bool tp_is_plain_right_option(NSDictionary *shortcut) {
    return [shortcut[@"key"] intValue] == 61 && [shortcut[@"flags"] unsignedLongLongValue] == 0;
}

/* Remap Right Option to F18 only when some shortcut differs from Right Option
 * itself; otherwise the real key goes through untouched. */
static bool tp_right_option_remapped(void) {
    if (!tp_is_plain_right_option(s_roShortcut ?: tp_default_shortcut())) return true;
    for (NSDictionary *app in s_roApps)
        if (!tp_is_plain_right_option(app)) return true;
    return false;
}

typedef NS_ENUM(NSInteger, TPF12Mode) {
    TPF12Disabled = 0,
    TPF12OpenFiles = 1,
    TPF12OpenURL = 2,
    TPF12TypeText = 3,
};

static TPF12Mode s_f12Mode = TPF12OpenURL;
static NSString *s_f12URL = @"https://support.lenovo.com/accessories/trackpoint_keyboard";
static NSString *s_f12Text = @"";
static NSArray<NSString *> *s_f12Files = @[];
static bool s_accessibilityRequestAttempted = false;

/* If a fresh ThinkPad HID value was seen within this window, treat the
 * corresponding CG event as coming from that exact device. */
#define TP_RECENCY_NS  50000000ULL   /* 50ms */

@interface TPHIDDevice : NSObject {
@public
    IOHIDDeviceRef device;
    bool inputConfirmed;
    bool hardwareSensitivityApplied;
    uint64_t lastPointerTime;
    TPWheelBatch wheelBatch;
    NSTimer *wheelTimer;
    uint64_t lastNativeMiddleTime;
    uint16_t lastHotkey;
    bool nativeMiddleDown;
    bool nativeScrolled;
    bool rawMiddleDown;
}
- (instancetype)initWithDevice:(IOHIDDeviceRef)hidDevice;
- (void)resetAfterWake;
@end

/* These optional system SPI expose the original (unaccelerated) HID wheel and
 * its registry sender, which public Quartz fields do not identify. No timing
 * guesses: unavailable SPI or an unknown sender leaves the native event alone. */
static CFTypeRef (*s_copyHIDWheel)(CGEventRef);
static uint64_t (*s_HIDWheelSender)(CFTypeRef);
static double (*s_HIDWheelValue)(CFTypeRef, uint32_t);
static void load_wheel_source_api(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        s_copyHIDWheel=dlsym(RTLD_DEFAULT,"CGEventCopyIOHIDEvent");
        s_HIDWheelSender=dlsym(RTLD_DEFAULT,"IOHIDEventGetSenderID");
        s_HIDWheelValue=dlsym(RTLD_DEFAULT,"IOHIDEventGetFloatValue");
    });
}

static NSMutableArray<TPHIDDevice *> *s_tpDevices;

static int tp_count(void) {
    return (int)s_tpDevices.count;
}

static TPHIDDevice *tp_context_for_device(IOHIDDeviceRef device) {
    for (TPHIDDevice *ctx in s_tpDevices)
        if (ctx->device == device) return ctx;
    return nil;
}

static bool tp_has_direct_input(void) {
    for (TPHIDDevice *ctx in s_tpDevices)
        if (ctx->inputConfirmed) return true;
    return false;
}

/* Only interfaces that actually delivered pointer input determine the UI status. */
static NSString *pointer_sensitivity_status(void) {
    bool hardware = false, software = false;
    for (TPHIDDevice *ctx in s_tpDevices) {
        if (!ctx->inputConfirmed) continue;
        if (ctx->hardwareSensitivityApplied) hardware = true;
        else software = true;
    }
    if (hardware && software) return @"hardware + software";
    if (hardware) return @"hardware";
    if (software) return @"software fallback";
    return @"unverified";
}

static IOHIDAccessType input_monitoring_access(void) {
    return IOHIDCheckAccess(kIOHIDRequestTypeListenEvent);
}

static bool input_monitoring_granted(void) {
    return input_monitoring_access() == kIOHIDAccessTypeGranted;
}

/* sensitivity 1-9 -> scale factor via exponential curve
   1 -> ~0.37x, 5 -> 1.0x, 9 -> ~2.72x */
static double sensitivity_factor(void) {
    return exp((s_sensitivity - 5) * 0.25);
}

static void try_create_event_tap(void);
static void setup_hid(void);
static void refresh_ui(void);
static void apply_key_remap(void);
static void apply_hardware_settings(void);
static void reset_gesture_state(void);
static void release_right_option(CGEventTapProxy proxy, CGEventFlags base);
static bool tp_f18_from_keyboard(CGEventRef event);
static void set_block_middle(bool on);
static NSURL *validated_http_url(NSString *value);
static void run_f12_action(void);
static bool toggle_default_input_mute(void);
static void show_notification_center(void);
static void open_privacy_settings(NSString *pane);
static void handle_hotkey(uint16_t usage);
static void post_middle_click(CGPoint point);
static uint64_t elapsed_ns(uint64_t now, uint64_t then);
static void native_middle_changed(TPHIDDevice *ctx, bool down);
static void stop_wheel_timer(TPHIDDevice *ctx);
static void start_wheel_timer(TPHIDDevice *ctx);

typedef struct {
    IOHIDReportType type;
    uint8_t reportID;
} TPReportSpec;

static bool report_spec_for_pid(int productID, TPReportSpec *spec) {
    if (productID == TP_USB_PID) {
        spec->type = kIOHIDReportTypeFeature;
        spec->reportID = 0x13;
        return true;
    }
    if (productID == TP_BLE_PID) {
        spec->type = kIOHIDReportTypeOutput;
        spec->reportID = 0x18;
        return true;
    }
    return false;
}

static bool build_config_report(int productID, uint8_t command, uint8_t value,
                                TPReportSpec *spec, uint8_t report[8],
                                CFIndex *reportLength) {
    if (!report_spec_for_pid(productID, spec)) return false;
    *reportLength = productID == TP_USB_PID ? 8 : 3;
    memset(report, 0, 8);
    report[0] = spec->reportID;
    report[1] = command;
    report[2] = value;
    return true;
}

static int device_number(IOHIDDeviceRef dev, CFStringRef key) {
    CFTypeRef value = IOHIDDeviceGetProperty(dev, key);
    int number = 0;
    if (value && CFGetTypeID(value) == CFNumberGetTypeID())
        CFNumberGetValue((CFNumberRef)value, kCFNumberIntType, &number);
    return number;
}

static bool is_trackpoint_keyboard_ii(IOHIDDeviceRef dev) {
    int vid = device_number(dev, CFSTR(kIOHIDVendorIDKey));
    int pid = device_number(dev, CFSTR(kIOHIDProductIDKey));
    return vid == LENOVO_VID && (pid == TP_USB_PID || pid == TP_BLE_PID || pid == TP_COMPACT_PID);
}

static bool send_config_command(IOHIDDeviceRef dev, uint8_t command, uint8_t value) {
    TPReportSpec spec;
    int pid = device_number(dev, CFSTR(kIOHIDProductIDKey));
    uint8_t report[8];
    CFIndex reportLength;
    if (!build_config_report(pid, command, value, &spec, report, &reportLength))
        return false;
    /* USB collections share a PID but do not share configuration reports. */
    NSDictionary *match = @{
        @kIOHIDElementTypeKey: @(spec.type == kIOHIDReportTypeFeature
            ? kIOHIDElementTypeFeature : kIOHIDElementTypeOutput),
        @kIOHIDElementReportIDKey: @(spec.reportID),
    };
    CFArrayRef elements = IOHIDDeviceCopyMatchingElements(dev,
        (__bridge CFDictionaryRef)match, kIOHIDOptionsTypeNone);
    bool supported = elements && CFArrayGetCount(elements) > 0;
    if (elements) CFRelease(elements);
    if (!supported) return false;
    IOReturn ret = IOHIDDeviceSetReport(dev, spec.type, spec.reportID,
                                         report, reportLength);
    LOG("HID config pid=%04X report=%02X cmd=%02X value=%u: 0x%08X",
        (unsigned int)pid, spec.reportID, command, value, (unsigned int)ret);
    return ret == kIOReturnSuccess;
}

static CFIndex input_payload_offset(uint32_t reportID, const uint8_t *report,
                                    CFIndex reportLength,
                                    CFIndex expectedLength) {
    if (!report || reportID > UINT8_MAX || reportLength != expectedLength ||
        report[0] != (uint8_t)reportID)
        return -1;
    return 1;
}

static bool decode_hotkey_report(int pid, uint32_t reportID,
                                 const uint8_t *report, CFIndex reportLength,
                                 uint16_t *usage) {
    if (reportID != 0x05) return false;
    CFIndex expectedLength;
    if (pid == TP_USB_PID) expectedLength = 2;
    else if (pid == TP_BLE_PID) expectedLength = 3;
    else return false;
    CFIndex offset = input_payload_offset(reportID, report, reportLength,
                                          expectedLength);
    if (offset < 0) return false;
    *usage = report[offset];
    return true;
}

static bool decode_wheel_report(uint32_t reportID, const uint8_t *report,
                                CFIndex reportLength, int8_t *horizontal,
                                int8_t *vertical) {
    /* Both transports use wire report ID 0x16 (22 decimal). */
    if (reportID != 0x16) return false;
    CFIndex offset = input_payload_offset(reportID, report, reportLength, 3);
    if (offset < 0 || reportLength - offset < 2) return false;
    *horizontal = (int8_t)report[offset];
    *vertical = (int8_t)report[offset + 1];
    return true;
}

static bool decode_middle_report(uint32_t reportID, const uint8_t *report,
                                 CFIndex reportLength, bool *down) {
    if (reportID != 0x15) return false;
    CFIndex offset = input_payload_offset(reportID, report, reportLength, 9);
    if (offset < 0 || reportLength - offset < 2) return false;
    *down = (report[offset + 1] & 0x04) != 0;
    return true;
}

static void hid_report(void *context, IOReturn result, void *sender,
                       IOHIDReportType type, uint32_t reportID,
                       uint8_t *report, CFIndex reportLength) {
    (void)context;
    if (result != kIOReturnSuccess || type != kIOHIDReportTypeInput) return;
    TPHIDDevice *ctx = tp_context_for_device((IOHIDDeviceRef)sender);
    if (!ctx) return;
    if (!s_enabled) return;

    /* Report 5 carries a Lenovo hotkey usage (second byte is padding on BLE). */
    if (reportID == 0x05) {
        uint16_t usage;
        int pid = device_number(ctx->device, CFSTR(kIOHIDProductIDKey));
        if (!decode_hotkey_report(pid, reportID, report, reportLength, &usage))
            return;
        if (usage == 0) {
            ctx->lastHotkey = 0;
        } else if (usage != ctx->lastHotkey) {
            ctx->lastHotkey = usage;
            handle_hotkey(usage);
        }
        return;
    }

    /* Native Preferred Scrolling report: horizontal byte, then vertical byte. */
    int8_t horizontal, vertical;
    if (s_preferredScroll && decode_wheel_report(reportID, report, reportLength,
                                                 &horizontal, &vertical)) {
        if (horizontal == 0 && vertical == 0) return;
        bool isBLE = device_number(ctx->device, CFSTR(kIOHIDProductIDKey)) == TP_BLE_PID;
        /* BLE vertical is owned by its identified native wheel below. Feeding
         * the same vendor vertical here would count each report twice. */
        TPWheelBatch nativeBLE={0};
        int horizontalUnits=tp_wheel_feed(isBLE && vertical ? &nativeBLE : &ctx->wheelBatch,
            (uint8_t)horizontal,(uint8_t)vertical);
        if (horizontalUnits) {
            int sign=s_naturalScroll ? -1 : 1;
            CGEventRef scroll=CGEventCreateScrollWheelEvent(NULL,kCGScrollEventUnitLine,
                2,0,horizontalUnits*sign);
            if (scroll) { CGEventPost(kCGSessionEventTap,scroll); CFRelease(scroll); }
        }
        if (ctx->wheelBatch.pending) start_wheel_timer(ctx);
        ctx->nativeScrolled = true;
        return;
    }

    /* BLE native middle-button report (usage 4 in report 0x15). */
    bool down;
    if (s_preferredScroll &&
        decode_middle_report(reportID, report, reportLength, &down)) {
        native_middle_changed(ctx, down);
    }
}

static void hid_value(void *context, IOReturn result, void *sender,
                      IOHIDValueRef value) {
    (void)context; (void)sender;
    if (result != kIOReturnSuccess) return;
    IOHIDElementRef element = IOHIDValueGetElement(value);
    TPHIDDevice *ctx = tp_context_for_device(IOHIDElementGetDevice(element));
    if (!ctx) return;
    uint32_t page = IOHIDElementGetUsagePage(element);
    uint32_t usage = IOHIDElementGetUsage(element);
    CFIndex integerValue = IOHIDValueGetIntegerValue(value);

    if (page == kHIDPage_GenericDesktop &&
        (usage == kHIDUsage_GD_X || usage == kHIDUsage_GD_Y) &&
        integerValue != 0) {
        uint64_t now = mach_absolute_time();
        ctx->lastPointerTime = now;
        if (!ctx->inputConfirmed) {
            ctx->inputConfirmed = true;
            LOG("direct HID input confirmed — exact-device filtering active");
            dispatch_async(dispatch_get_main_queue(), ^{ refresh_ui(); });
        }
        return;
    }

    if (!s_enabled) return;

    if (page == kHIDPage_Button && usage == 3) {
        ctx->rawMiddleDown = integerValue != 0;
        if (s_preferredScroll && ctx->rawMiddleDown) start_wheel_timer(ctx);
        else if (!ctx->rawMiddleDown) stop_wheel_timer(ctx);
    }

    if (page == 0xFFA0 && usage == 0xFB) {
        if (s_preferredScroll)
            native_middle_changed(ctx, integerValue != 0);
    }
}

static void stop_wheel_timer(TPHIDDevice *ctx) {
    [ctx->wheelTimer invalidate]; ctx->wheelTimer=nil;
    ctx->wheelBatch=(TPWheelBatch){0};
}
static void start_wheel_timer(TPHIDDevice *ctx) {
    if (!ctx->device || ctx->wheelTimer || (device_number(ctx->device,CFSTR(kIOHIDProductIDKey))!=TP_USB_PID &&
        device_number(ctx->device,CFSTR(kIOHIDProductIDKey))!=TP_BLE_PID)) return;
    __weak TPHIDDevice *weakContext=ctx;
    ctx->wheelTimer=[NSTimer timerWithTimeInterval:.080 repeats:YES block:^(NSTimer *timer) {
        TPHIDDevice *device=weakContext;
        if (!device) { [timer invalidate]; return; }
        int32_t units=tp_wheel_take(&device->wheelBatch);
        if (s_enabled && s_preferredScroll && units) {
            int sign=s_naturalScroll ? -1 : 1;
            int32_t directed=units==INT32_MIN && sign<0 ? INT32_MAX : units*sign;
            CGEventRef scroll=CGEventCreateScrollWheelEvent(NULL,kCGScrollEventUnitLine,1,directed);
            if (scroll) { CGEventPost(kCGSessionEventTap,scroll); CFRelease(scroll); }
        }
        if (!device->nativeMiddleDown && !device->rawMiddleDown) stop_wheel_timer(device);
    }];
    [[NSRunLoop mainRunLoop] addTimer:ctx->wheelTimer forMode:NSRunLoopCommonModes];
}

static void native_middle_changed(TPHIDDevice *ctx, bool down) {
    if (down && !ctx->nativeMiddleDown) {
        ctx->nativeMiddleDown = true;
        ctx->nativeScrolled = false;
        stop_wheel_timer(ctx);
        start_wheel_timer(ctx);
        ctx->lastNativeMiddleTime = mach_absolute_time();
    } else if (!down && ctx->nativeMiddleDown) {
        ctx->nativeMiddleDown = false;
        stop_wheel_timer(ctx);
        ctx->lastNativeMiddleTime = mach_absolute_time();
        if (!ctx->nativeScrolled && s_preferredScroll) {
            CGEventRef current = CGEventCreate(NULL);
            CGPoint point = current ? CGEventGetLocation(current) : CGPointZero;
            if (current) CFRelease(current);
            post_middle_click(point);
        }
    }
}

@implementation TPHIDDevice

- (instancetype)initWithDevice:(IOHIDDeviceRef)hidDevice {
    self = [super init];
    if (!self) return nil;
    device = (IOHIDDeviceRef)CFRetain(hidDevice);
    inputConfirmed = false;
    hardwareSensitivityApplied = false;
    lastPointerTime = 0;
    wheelBatch=(TPWheelBatch){0};
    lastNativeMiddleTime = 0;
    lastHotkey = 0;
    nativeMiddleDown = false;
    nativeScrolled = false;
    rawMiddleDown = false;
    return self;
}

- (void)resetAfterWake {
    inputConfirmed = false;
    lastPointerTime = 0;
    stop_wheel_timer(self);
    lastNativeMiddleTime = 0;
    lastHotkey = 0;
}

- (void)dealloc {
    [wheelTimer invalidate];
    if (device) CFRelease(device);
}

@end

/* ══════════════════════════════════════════════════════════════
   Settings Window
   ══════════════════════════════════════════════════════════════ */
/* A file URL drag lets System Settings register the actual running bundle. */
@interface TPPermissionIcon : NSImageView <NSDraggingSource>
@property (strong) NSURL *applicationURL;
@end
@implementation TPPermissionIcon
- (void)mouseDown:(NSEvent *)event {
    if (!self.applicationURL) return;
    NSDraggingItem *item = [[NSDraggingItem alloc] initWithPasteboardWriter:self.applicationURL];
    [item setDraggingFrame:self.bounds contents:self.image];
    [self beginDraggingSessionWithItems:@[item] event:event source:self];
}
- (NSDragOperation)draggingSession:(NSDraggingSession *)session
    sourceOperationMaskForDraggingContext:(NSDraggingContext)context {
    (void)session; (void)context;
    return NSDragOperationCopy;
}
@end

static NSRect permission_guide_frame(NSRect settings, NSRect screen, NSSize size) {
    CGFloat x = NSMidX(settings) - size.width / 2;
    x = MAX(NSMinX(screen), MIN(x, NSMaxX(screen) - size.width));
    CGFloat y = MAX(NSMinY(screen), MIN(NSMinY(settings) - size.height - 12,
                                      NSMaxY(screen) - size.height));
    return NSMakeRect(x, y, size.width, size.height);
}

@interface TPPermissionGuide : NSPanel
@property BOOL forAccessibility;
@property BOOL sawSettingsWindow;
@property (strong) NSTimer *permissionTimer;
@property (strong) NSTextField *instructions;
@property (strong) TPPermissionIcon *applicationIcon;
- (void)showForAccessibility:(BOOL)accessibility;
- (void)updatePermissionGuide;
@end
@implementation TPPermissionGuide
- (instancetype)init {
    self = [super initWithContentRect:NSMakeRect(0,0,320,294)
        styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskNonactivatingPanel
        backing:NSBackingStoreBuffered defer:NO];
    if (!self) return nil;
    self.title = @"Allow TrackPointD";
    self.releasedWhenClosed = NO;
    self.level = NSFloatingWindowLevel;
    self.hidesOnDeactivate = NO;
    self.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorFullScreenAuxiliary;
    self.applicationIcon = [[TPPermissionIcon alloc] initWithFrame:NSMakeRect(124,196,72,72)];
    NSURL *bundleURL = NSBundle.mainBundle.bundleURL;
    if ([bundleURL.pathExtension.lowercaseString isEqualToString:@"app"])
        self.applicationIcon.applicationURL = bundleURL;
    self.applicationIcon.image = NSApp.applicationIconImage;
    self.applicationIcon.imageScaling = NSImageScaleProportionallyUpOrDown;
    [self.applicationIcon setAccessibilityLabel:@"Drag TrackPointD to the permission list"];
    [self.contentView addSubview:self.applicationIcon];
    self.instructions = [NSTextField wrappingLabelWithString:@""];
    self.instructions.frame = NSMakeRect(18,48,284,138);
    self.instructions.alignment = NSTextAlignmentCenter;
    [self.contentView addSubview:self.instructions];
    NSButton *reveal = [NSButton buttonWithTitle:@"Show in Finder" target:self action:@selector(revealApplication:)];
    reveal.frame = NSMakeRect(90,12,140,28);
    [self.contentView addSubview:reveal];
    return self;
}
- (void)revealApplication:(id)sender {
    (void)sender;
    if (self.applicationIcon.applicationURL)
        [[NSWorkspace sharedWorkspace] activateFileViewerSelectingURLs:@[self.applicationIcon.applicationURL]];
}
- (void)showForAccessibility:(BOOL)accessibility {
    self.forAccessibility = accessibility;
    self.sawSettingsWindow = NO;
    self.instructions.stringValue = [NSString stringWithFormat:
        @"Drag this app into the %@ list, then turn it on.\nAlready enabled but still not allowed? Remove the old TrackPointD entry with −, then drag this app in again.\nmacOS may ask you to reopen the app.",
        accessibility ? @"Accessibility" : @"Input Monitoring"];
    [self.permissionTimer invalidate];
    [self center];
    [self orderFront:nil];
    __weak TPPermissionGuide *weakSelf = self;
    self.permissionTimer = [NSTimer scheduledTimerWithTimeInterval:0.5 repeats:YES block:^(NSTimer *timer) {
        (void)timer; [weakSelf updatePermissionGuide];
    }];
    [self updatePermissionGuide];
}
- (void)updatePermissionGuide {
    BOOL allowed = self.forAccessibility ? AXIsProcessTrusted() :
        input_monitoring_access() == kIOHIDAccessTypeGranted;
    if (allowed || !self.visible) { [self close]; return; }
    NSArray<NSRunningApplication *> *settingsApps =
        [NSRunningApplication runningApplicationsWithBundleIdentifier:@"com.apple.systempreferences"];
    pid_t settingsPID = settingsApps.firstObject.processIdentifier;
    /* Window bounds only; no screen recording, AX access or TCC database reads. */
    NSArray *windows = CFBridgingRelease(CGWindowListCopyWindowInfo(
        kCGWindowListOptionAll, kCGNullWindowID));
    for (NSDictionary *window in windows) {
        if (!settingsPID || [window[(__bridge id)kCGWindowOwnerPID] intValue] != settingsPID ||
            [window[(__bridge id)kCGWindowLayer] intValue] != 0) continue;
        self.sawSettingsWindow = YES;
        CGRect bounds;
        if (!CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)
                window[(__bridge id)kCGWindowBounds], &bounds)) continue;
        NSRect frame = NSRectFromCGRect(bounds);
        frame.origin.y = NSMaxY(NSScreen.screens.firstObject.frame) - CGRectGetMaxY(bounds);
        for (NSScreen *screen in NSScreen.screens) {
            if (!NSPointInRect(NSMakePoint(NSMidX(frame), NSMidY(frame)), screen.frame)) continue;
            [self setFrame:permission_guide_frame(frame, screen.visibleFrame, self.frame.size) display:YES];
            return;
        }
        return;
    }
    // Allow System Settings to open before treating a missing window as closed.
    if (self.sawSettingsWindow) [self close];
}

- (void)close {
    [self.permissionTimer invalidate];
    self.permissionTimer = nil;
    [super close];
}
@end

#import "windows-theme.h"

@interface SettingsWindowController : NSWindowController <NSTextFieldDelegate,
    NSTableViewDataSource, NSTableViewDelegate, NSWindowDelegate>
@property (strong) NSTabView *propertyTabs;
@property (strong) NSArray<NSButton *> *propertyTabButtons;
@property (copy) NSDictionary *windowsBaseline;
@property (strong) NSButton *windowsApplyButton;
@property (strong) TPPermissionGuide *permissionGuide;
@property (strong) NSTextField *keyboardStatus;
@property (strong) NSTextField *accessStatus;
@property (strong) NSTextField *inputStatus;
@property (strong) NSButton    *f18Check;
@property (strong) NSButton    *roDefaultButton;
@property (strong) NSTableView *roAppsTable;
@property (strong) NSButton    *roRemoveBtn;
@property (strong) NSButton    *roRecordBtn;
@property (strong) NSButton    *roF18Btn;
@property (strong) NSImageView *roF18Info;
@property (strong) id          roMonitor;
@property (assign) NSInteger   roRecordRow;      /* -1 default, -2 idle */
@property (assign) NSInteger   roPendingModifier;
@property (strong) NSButton    *swapCheck;
@property (strong) NSButton    *fnLockCheck;
@property (strong) NSButton    *preferredCheck;
@property (strong) NSButton    *blockMiddleCheck;
@property (strong) NSSlider    *slider;
@property (strong) NSTextField *valueLabel;
@property (strong) NSTextField *applyStatus;
@property (strong) NSButton    *accessibilityBtn;
@property (strong) NSButton    *inputMonitoringBtn;
@property (strong) NSTextField *f12Summary;
@property (strong) NSTextField *f12DetailLabel;
@property (strong) NSTextField *f12DetailValue;
@property (strong) NSPanel     *f12Panel;
@property (strong) NSPopUpButton *f12Popup;
@property (strong) NSTextField *f12EditorLabel;
@property (strong) NSTextField *f12Value;
@property (strong) NSScrollView *f12FilesScroll;
@property (strong) NSTableView *f12FilesTable;
@property (strong) NSButton    *f12ChooseBtn;
@property (strong) NSButton    *f12RemoveBtn;
@property (strong) NSTextField *f12Warning;
@property (assign) TPF12Mode   f12DraftMode;
@property (copy) NSString      *f12DraftURL;
@property (copy) NSString      *f12DraftText;
@property (copy) NSArray<NSString *> *f12DraftFiles;
- (void)syncState;
@end

static SettingsWindowController *g_settings = nil;

@implementation SettingsWindowController

- (instancetype)init {
    NSWindow *win = [[TPWindowsPropertyWindow alloc]
        initWithContentRect:NSMakeRect(0, 0, 500, 516)
        styleMask:NSWindowStyleMaskBorderless
        backing:NSBackingStoreBuffered
        defer:NO];
    win.title = @"Keyboard Properties";
    win.appearance = [NSAppearance appearanceNamed:NSAppearanceNameAqua];
    win.backgroundColor = [NSColor colorWithWhite:.94 alpha:1];
    win.releasedWhenClosed = NO;
    win.hasShadow = YES;
    win.movableByWindowBackground = YES;
    self = [super initWithWindow:win];
    if (!self) return nil;
    win.delegate = self;
    [self buildUI];
    return self;
}

- (void)buildUI {
    NSView *cv = self.window.contentView;
    NSTabView *tabs = [[TPWindowsTabView alloc] initWithFrame:NSMakeRect(8, 38, 484, 418)];
    tabs.tabViewType = NSNoTabsNoBorder;
    self.propertyTabs = tabs;
    [cv addSubview:tabs];

    /* Lenovo's Windows property page keeps its three settings together. */
    NSTabViewItem *windowsItem = [[NSTabViewItem alloc] initWithIdentifier:@"windows"];
    windowsItem.label = @"TrackPoint";
    NSView *windowsView = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 488, 460)];
    windowsItem.view = windowsView;
    [tabs addTabViewItem:windowsItem];

    NSImageView *keyboardImage = [[NSImageView alloc] initWithFrame:NSMakeRect(96, 248, 296, 160)];
    keyboardImage.image = [[NSBundle mainBundle] imageForResource:@"keyboard-windows"];
    keyboardImage.imageScaling = NSImageScaleAxesIndependently;
    keyboardImage.accessibilityLabel = @"ThinkPad TrackPoint Keyboard II";
    [windowsView addSubview:keyboardImage];

    TPWindowsGroupBox *pointerBox = [[TPWindowsGroupBox alloc] initWithFrame:NSMakeRect(18, 182, 448, 52)];
    pointerBox.title = @"Pointer speed";
    [windowsView addSubview:pointerBox];

    NSTextField *minLbl = [NSTextField labelWithString:@"Slow"];
    minLbl.font = [NSFont systemFontOfSize:11];
    minLbl.frame = NSMakeRect(14, 14, 38, 16);
    [pointerBox addSubview:minLbl];

    NSTextField *maxLbl = [NSTextField labelWithString:@"Fast"];
    maxLbl.font = [NSFont systemFontOfSize:11];
    maxLbl.alignment = NSTextAlignmentRight;
    maxLbl.frame = NSMakeRect(280, 14, 38, 16);
    [pointerBox addSubview:maxLbl];

    self.slider = [[NSSlider alloc] initWithFrame:NSMakeRect(72, 10, 200, 24)];
    self.slider.minValue = 1;
    self.slider.maxValue = 9;
    self.slider.numberOfTickMarks = 9;
    self.slider.allowsTickMarkValuesOnly = YES;
    self.slider.integerValue = s_sensitivity;
    self.slider.continuous = NO;
    self.slider.target = self;
    self.slider.action = @selector(sliderChanged:);
    self.slider.accessibilityLabel = @"Pointer speed";
    [pointerBox addSubview:self.slider];

    self.valueLabel = [NSTextField labelWithString:
        [NSString stringWithFormat:@"%d / 9", s_sensitivity]];
    self.valueLabel.hidden = YES;

    self.applyStatus = [NSTextField labelWithString:@""];
    self.applyStatus.font = [NSFont systemFontOfSize:11];
    self.applyStatus.frame = NSMakeRect(12, 12, 270, 16);
    self.applyStatus.hidden = YES;
    [pointerBox addSubview:self.applyStatus];

    self.preferredCheck = [NSButton checkboxWithTitle:@"ThinkPad Preferred Scrolling"
                           target:self action:@selector(togglePreferredScroll:)];
    self.preferredCheck.frame = NSMakeRect(32, 146, 420, 22);
    [windowsView addSubview:self.preferredCheck];

    NSBox *separator = [[NSBox alloc] initWithFrame:NSMakeRect(20, 190, 448, 1)];
    separator.boxType = NSBoxSeparator;
    separator.hidden = YES;
    [windowsView addSubview:separator];

    NSImageView *star = [[NSImageView alloc] initWithFrame:NSMakeRect(32, 32, 62, 42)];
    star.image = [[NSBundle mainBundle] imageForResource:@"f12-windows"];
    star.imageScaling = NSImageScaleAxesIndependently;
    star.accessibilityLabel = @"F12 User Defined Key";
    [windowsView addSubview:star];

    NSTextField *f12Help = [NSTextField wrappingLabelWithString:
        @"The key represented by the star icon allows you to set a user-defined function."];
    f12Help.font = [NSFont systemFontOfSize:11];
    f12Help.frame = NSMakeRect(30, 90, 140, 42);
    [windowsView addSubview:f12Help];

    NSTextField *f12ActionLabel = [NSTextField wrappingLabelWithString:
        @"The action for the User Defined Key:"];
    f12ActionLabel.font = [NSFont systemFontOfSize:11];
    f12ActionLabel.frame = NSMakeRect(256, 108, 180, 30);
    [windowsView addSubview:f12ActionLabel];

    self.f12Summary = [NSTextField labelWithString:@""];
    self.f12Summary.font = [NSFont systemFontOfSize:12 weight:NSFontWeightSemibold];
    self.f12Summary.frame = NSMakeRect(280, 90, 184, 18);
    [windowsView addSubview:self.f12Summary];

    self.f12DetailLabel = [NSTextField labelWithString:@""];
    self.f12DetailLabel.font = [NSFont systemFontOfSize:11];
    self.f12DetailLabel.frame = NSMakeRect(256, 68, 208, 18);
    [windowsView addSubview:self.f12DetailLabel];

    self.f12DetailValue = [NSTextField labelWithString:@""];
    self.f12DetailValue.font = [NSFont systemFontOfSize:11];
    self.f12DetailValue.lineBreakMode = NSLineBreakByTruncatingTail;
    self.f12DetailValue.frame = NSMakeRect(280, 42, 184, 18);
    [windowsView addSubview:self.f12DetailValue];

    NSButton *modifyButton = [NSButton buttonWithTitle:@"Modify" target:self
                                                 action:@selector(showF12Editor:)];
    modifyButton.bezelStyle = NSBezelStyleRounded;
    modifyButton.frame = NSMakeRect(366, 8, 94, 32);
    [windowsView addSubview:modifyButton];

    /* macOS-only requirements and conveniences stay out of Lenovo's page. */
    NSTabViewItem *macItem = [[NSTabViewItem alloc] initWithIdentifier:@"permissions"];
    macItem.label = @"Permissions";
    NSView *macView = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 488, 460)];
    self.applyStatus.hidden = NO;
    self.applyStatus.frame = NSMakeRect(32, 16, 260, 16);
    [macView addSubview:self.applyStatus];
    macItem.view = macView;
    [tabs addTabViewItem:macItem];

    TPWindowsGroupBox *deviceBox = [[TPWindowsGroupBox alloc] initWithFrame:NSMakeRect(18, 382, 452, 58)];
    deviceBox.title = @"Device";
    [macView addSubview:deviceBox];
    self.keyboardStatus = [NSTextField labelWithString:@""];
    self.keyboardStatus.font = [NSFont systemFontOfSize:12];
    self.keyboardStatus.frame = NSMakeRect(14, 16, 424, 18);
    self.keyboardStatus.lineBreakMode = NSLineBreakByTruncatingTail;
    [deviceBox addSubview:self.keyboardStatus];

    TPWindowsGroupBox *permissionsBox = [[TPWindowsGroupBox alloc] initWithFrame:NSMakeRect(18, 242, 452, 128)];
    permissionsBox.title = @"macOS Permissions";
    [macView addSubview:permissionsBox];

    self.accessStatus = [NSTextField labelWithString:@""];
    self.accessStatus.font = [NSFont systemFontOfSize:12];
    self.accessStatus.frame = NSMakeRect(14, 75, 280, 18);
    [permissionsBox addSubview:self.accessStatus];
    self.accessibilityBtn = [NSButton buttonWithTitle:@"Request Access…" target:self
                                               action:@selector(requestAccessibility:)];
    self.accessibilityBtn.bezelStyle = NSBezelStyleRounded;
    self.accessibilityBtn.frame = NSMakeRect(300, 70, 136, 28);
    [permissionsBox addSubview:self.accessibilityBtn];

    self.inputStatus = [NSTextField labelWithString:@""];
    self.inputStatus.font = [NSFont systemFontOfSize:12];
    self.inputStatus.frame = NSMakeRect(14, 42, 280, 18);
    [permissionsBox addSubview:self.inputStatus];
    self.inputMonitoringBtn = [NSButton buttonWithTitle:@"Request Access…" target:self
                                                 action:@selector(requestInputMonitoring:)];
    self.inputMonitoringBtn.bezelStyle = NSBezelStyleRounded;
    self.inputMonitoringBtn.frame = NSMakeRect(300, 37, 136, 28);
    [permissionsBox addSubview:self.inputMonitoringBtn];

    NSTextField *permissionHelp = [NSTextField labelWithString:
        @"Drag the app from the helper window into Settings, then allow it."];
    permissionHelp.font = [NSFont systemFontOfSize:10];
    permissionHelp.textColor = [NSColor secondaryLabelColor];
    permissionHelp.frame = NSMakeRect(14, 13, 422, 16);
    [permissionsBox addSubview:permissionHelp];

    TPWindowsGroupBox *keysBox = [[TPWindowsGroupBox alloc] initWithFrame:NSMakeRect(18, 126, 452, 104)];
    keysBox.title = @"Keyboard Options";
    [macView addSubview:keysBox];

    self.fnLockCheck = [NSButton checkboxWithTitle:@"Fn Lock (F1–F12 standard keys)"
                       target:self action:@selector(toggleFnLock:)];
    self.fnLockCheck.frame = NSMakeRect(14, 58, 410, 20);
    [keysBox addSubview:self.fnLockCheck];
    self.swapCheck = [NSButton checkboxWithTitle:@"Left Option ↔ Left Command"
                      target:self action:@selector(toggleSwap:)];
    self.swapCheck.frame = NSMakeRect(224, 35, 214, 20);
    [keysBox addSubview:self.swapCheck];
    self.blockMiddleCheck = [NSButton checkboxWithTitle:@"Block Middle Click"
                             target:self action:@selector(toggleBlockMiddleSetting:)];
    self.blockMiddleCheck.frame = NSMakeRect(14, 12, 410, 20);
    self.blockMiddleCheck.toolTip = @"Block middle clicks from all pointing devices while a supported keyboard is connected. TrackPoint scrolling remains enabled.";
    [keysBox addSubview:self.blockMiddleCheck];

    TPWindowsGroupBox *extrasBox = [[TPWindowsGroupBox alloc] initWithFrame:NSMakeRect(18, 56, 452, 58)];
    extrasBox.title = @"macOS TrackPoint Extras";
    [macView addSubview:extrasBox];

    NSTabViewItem *supportItem = [[NSTabViewItem alloc] initWithIdentifier:@"support"];
    supportItem.label = @"Supported Models";
    NSView *supportView = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 488, 460)];
    supportItem.view = supportView;
    [tabs addTabViewItem:supportItem];

    NSTextField *models = [NSTextField wrappingLabelWithString:
        @"TrackPoint Keyboard II\n"
         "USB receiver: 17EF:60EE · Bluetooth LE: 17EF:60E1\n"
         "Hardware speed, Fn Lock, F12 actions and device-only key remaps.\n\n"
         "ThinkPad Compact Bluetooth Keyboard with TrackPoint\n"
         "Bluetooth: 17EF:6048 · Experimental support\n"
         "Device detection and software pointer sensitivity; scrolling needs hardware verification. "
         "Hardware settings, F12 actions and key remaps are not implemented for this model."];
    models.font = [NSFont systemFontOfSize:12];
    models.frame = NSMakeRect(20, 210, 448, 230);
    [supportView addSubview:models];

    NSTextField *warning = [NSTextField wrappingLabelWithString:
        @"Compact has NOT been verified on physical hardware. Please test connection/reconnection, "
         "pointer levels 1 and 9, middle click, and vertical/horizontal scrolling at different speeds. "
         "Report results with your macOS version and model/VID:PID at:\n"
         "github.com/hoyaaaa/trackpoint-daemon-macos/issues\n\n"
         "With multiple keyboards, sensitivity is applied per device. If their movement overlaps, "
         "software scaling is skipped to avoid scaling a hardware-adjusted event twice."];
    warning.font = [NSFont systemFontOfSize:12];
    warning.textColor = [NSColor secondaryLabelColor];
    warning.selectable = YES;
    warning.frame = NSMakeRect(20, 20, 448, 180);
    [supportView addSubview:warning];

    // Group by what the setting controls, rather than by the OS implementing it.
    NSTabViewItem *keyboardItem=[[NSTabViewItem alloc] initWithIdentifier:@"keyboard"];
    keyboardItem.label=@"Keyboard";
    NSView *keyboardView=[[NSView alloc] initWithFrame:NSMakeRect(0,0,484,418)];
    keyboardItem.view=keyboardView;
    [tabs insertTabViewItem:keyboardItem atIndex:1];

    keysBox.frame=NSMakeRect(18,314,452,88);
    [keyboardView addSubview:keysBox];
    self.fnLockCheck.frame=NSMakeRect(14,42,424,20);
    self.swapCheck.frame=NSMakeRect(14,12,424,20);

    NSTabViewItem *extrasItem=[[NSTabViewItem alloc] initWithIdentifier:@"extras"];
    extrasItem.label=@"Extras";
    NSView *extrasView=[[NSView alloc] initWithFrame:NSMakeRect(0,0,484,418)];
    extrasItem.view=extrasView;
    [tabs insertTabViewItem:extrasItem atIndex:2];
    [self buildRightOptionBox:extrasView];

    TPWindowsGroupBox *f12Box=[[TPWindowsGroupBox alloc] initWithFrame:NSMakeRect(18,64,452,220)];
    f12Box.title=@"F12 User Defined Key";
    [keyboardView addSubview:f12Box];
    star.frame=NSMakeRect(14,76,62,42); [f12Box addSubview:star];
    f12Help.frame=NSMakeRect(14,138,160,60); [f12Box addSubview:f12Help];
    f12ActionLabel.frame=NSMakeRect(228,166,200,32); [f12Box addSubview:f12ActionLabel];
    self.f12Summary.frame=NSMakeRect(244,140,194,18); [f12Box addSubview:self.f12Summary];
    self.f12DetailLabel.frame=NSMakeRect(228,114,208,18); [f12Box addSubview:self.f12DetailLabel];
    self.f12DetailValue.frame=NSMakeRect(244,88,194,18); [f12Box addSubview:self.f12DetailValue];
    modifyButton.frame=NSMakeRect(340,34,94,32); [f12Box addSubview:modifyButton];

    extrasBox.frame=NSMakeRect(18,64,452,64);
    extrasBox.title=@"Middle Button";
    self.blockMiddleCheck.frame=NSMakeRect(14,18,424,20);
    [extrasBox addSubview:self.blockMiddleCheck];
    [windowsView addSubview:extrasBox];
    [windowsView addSubview:self.applyStatus];

    macView.frame=NSMakeRect(0,0,484,418);
    deviceBox.frame=NSMakeRect(18,340,452,58);
    permissionsBox.frame=NSMakeRect(18,196,452,128);

    for (NSView *page in @[windowsView,keyboardView,extrasView,macView,supportView])
        tp_apply_windows_theme(page);
    // Fit explanatory text after applying the final font, then stack with one gap.
    supportView.frame=NSMakeRect(0,0,484,418);
    CGFloat modelsHeight=ceil([models.cell cellSizeForBounds:NSMakeRect(0,0,448,1000)].height);
    CGFloat warningHeight=ceil([warning.cell cellSizeForBounds:NSMakeRect(0,0,448,1000)].height);
    models.frame=NSMakeRect(18,418-18-modelsHeight,448,modelsHeight);
    warning.frame=NSMakeRect(18,NSMinY(models.frame)-16-warningHeight,448,warningHeight);
    f12ActionLabel.font=[NSFont fontWithName:@"Tahoma-Bold" size:11];
    self.f12DetailLabel.font=[NSFont fontWithName:@"Tahoma-Bold" size:11];
    NSArray *actions=@[NSStringFromSelector(@selector(acceptWindowsSettings:)),
        NSStringFromSelector(@selector(cancelWindowsSettings:)),
        NSStringFromSelector(@selector(applyWindowsSettings:))];
    NSArray *titles=@[@"OK",@"Cancel",@"Apply"];
    for (NSUInteger i=0;i<3;i++) {
        NSButton *button=[NSButton buttonWithTitle:titles[i] target:self action:NSSelectorFromString(actions[i])];
        button.frame=NSMakeRect(258+i*81,6,74,26);
        button.keyEquivalent=i==0 ? @"\r" : (i==1 ? @"\e" : @"");
        [cv addSubview:button];
        if (i==2) self.windowsApplyButton=button;
        tp_apply_windows_theme(button);
    }
    // Native macOS extensions remain scrollable without changing the Windows page size.
    for (NSTabViewItem *item in @[keyboardItem,extrasItem,macItem,supportItem]) {
        NSView *document=item.view;
        NSScrollView *scroll=[[NSScrollView alloc] initWithFrame:NSMakeRect(0,0,484,418)];
        scroll.hasVerticalScroller=YES; scroll.drawsBackground=YES;
        scroll.backgroundColor=NSColor.whiteColor; scroll.documentView=document;
        item.view=scroll;
        [scroll.contentView scrollToPoint:NSMakePoint(0,MAX(0,document.frame.size.height-418))];
    }
    TPWindowsTitleBar *titleBar=[[TPWindowsTitleBar alloc] initWithFrame:NSMakeRect(0,486,500,30)];
    [cv addSubview:titleBar];
    NSButton *close=[NSButton buttonWithTitle:@"Close" target:self action:@selector(cancelWindowsSettings:)];
    close.cell=[[TPWindowsCloseCell alloc] initTextCell:@"Close"];
    close.target=self;close.action=@selector(cancelWindowsSettings:);
    close.frame=NSMakeRect(460,0,40,30);close.accessibilityLabel=@"Close";
    [titleBar addSubview:close];
    NSMutableArray *tabButtons=[NSMutableArray array];
    NSArray *widths=@[@100,@88,@72,@100,@124];
    CGFloat tabX=8;
    for (NSUInteger i=0;i<tabs.numberOfTabViewItems;i++) {
        NSButton *button=[NSButton buttonWithTitle:[tabs tabViewItemAtIndex:i].label target:self action:@selector(selectPropertyTab:)];
        button.cell=[[TPWindowsTabCell alloc] initTextCell:button.title];
        button.target=self;button.action=@selector(selectPropertyTab:);
        button.tag=i;button.frame=NSMakeRect(tabX,456,[widths[i] doubleValue],22);
        button.state=i==0;[cv addSubview:button];[tabButtons addObject:button];
        tabX+=button.frame.size.width;
    }
    self.propertyTabButtons=tabButtons;
    [tabs selectTabViewItem:windowsItem];
    [self syncState];
}

- (void)buildRightOptionBox:(NSView *)page {
    self.roRecordRow=-2;
    TPWindowsGroupBox *box=[[TPWindowsGroupBox alloc] initWithFrame:NSMakeRect(18,20,452,382)];
    box.title=@"Right Option Key";
    [page addSubview:box];
    self.f18Check=[NSButton checkboxWithTitle:@"Use Right Option as a shortcut key"
                   target:self action:@selector(toggleF18:)];
    self.f18Check.frame=NSMakeRect(14,334,424,20);
    [box addSubview:self.f18Check];
    NSTextField *defaultLabel=[NSTextField labelWithString:@"Default shortcut:"];
    defaultLabel.frame=NSMakeRect(14,299,86,20);
    [box addSubview:defaultLabel];
    self.roDefaultButton=[NSButton buttonWithTitle:@"" target:self action:@selector(recordDefaultShortcut:)];
    self.roDefaultButton.frame=NSMakeRect(102,294,150,28);
    self.roDefaultButton.toolTip=@"Click, then press the key or key combination to send.";
    [box addSubview:self.roDefaultButton];
    self.roF18Btn=[NSButton buttonWithTitle:@"Use F18" target:self action:@selector(useF18:)];
    self.roF18Btn.bordered=NO;
    self.roF18Btn.identifier=TP_LINK_BUTTON; /* the Windows theme draws an underlined link */
    self.roF18Btn.frame=NSMakeRect(258,294,44,28);
    self.roF18Btn.toolTip=@"Better than ⌃Space for switching input sources: F18 is not dropped when pressed together with other keys, and switches faster.";
    [box addSubview:self.roF18Btn];
    self.roF18Info=[NSImageView imageViewWithImage:[NSImage imageWithSystemSymbolName:@"info.circle"
        accessibilityDescription:@"About Use F18"]];
    self.roF18Info.frame=NSMakeRect(302,300,16,16);
    self.roF18Info.contentTintColor=NSColor.secondaryLabelColor;
    self.roF18Info.toolTip=self.roF18Btn.toolTip;
    [box addSubview:self.roF18Info];
    NSTextField *help=[NSTextField wrappingLabelWithString:
        @"Click a shortcut, then press keys to record it, e.g. ⌃Space for your "
         "input-source switch, or click Use F18 while recording. Apps listed below get their own key instead, "
         "e.g. Windows App → Right ⌥ (Hangul key in Korean Windows)."];
    help.font=[NSFont systemFontOfSize:11];
    help.frame=NSMakeRect(14,236,424,52);
    [box addSubview:help];

    NSScrollView *scroll=[[NSScrollView alloc] initWithFrame:NSMakeRect(14,58,424,170)];
    scroll.hasVerticalScroller=YES; scroll.borderType=NSBezelBorder;
    self.roAppsTable=[[NSTableView alloc] initWithFrame:NSMakeRect(0,0,424,170)];
    NSTableColumn *appColumn=[[NSTableColumn alloc] initWithIdentifier:@"app"];
    appColumn.title=@"Application"; appColumn.width=250;
    NSTableColumn *keyColumn=[[NSTableColumn alloc] initWithIdentifier:@"key"];
    keyColumn.title=@"Shortcut"; keyColumn.width=150;
    [self.roAppsTable addTableColumn:appColumn];
    [self.roAppsTable addTableColumn:keyColumn];
    self.roAppsTable.dataSource=self; self.roAppsTable.delegate=self;
    self.roAppsTable.allowsMultipleSelection=YES;
    self.roAppsTable.accessibilityLabel=@"Applications with their own Right Option shortcut";
    scroll.documentView=self.roAppsTable;
    [box addSubview:scroll];

    NSButton *add=[NSButton buttonWithTitle:@"Add App…" target:self action:@selector(addShortcutApp:)];
    add.frame=NSMakeRect(14,18,100,28); [box addSubview:add];
    self.roRemoveBtn=[NSButton buttonWithTitle:@"Remove" target:self action:@selector(removeShortcutApps:)];
    self.roRemoveBtn.frame=NSMakeRect(120,18,86,28); [box addSubview:self.roRemoveBtn];
    self.roRecordBtn=[NSButton buttonWithTitle:@"Record Shortcut" target:self action:@selector(recordAppShortcut:)];
    self.roRecordBtn.frame=NSMakeRect(212,18,140,28); [box addSubview:self.roRecordBtn];
}

- (void)saveRightOptionShortcuts {
    NSUserDefaults *ud=NSUserDefaults.standardUserDefaults;
    [ud setObject:s_roShortcut ?: tp_default_shortcut() forKey:PREF_RO_SHORTCUT];
    [ud setObject:s_roApps ?: @[] forKey:PREF_RO_APPS];
    /* The remap may vanish under a held key, whose F18 key-up would never come. */
    release_right_option(NULL, CGEventSourceFlagsState(kCGEventSourceStateHIDSystemState) & TP_SHORTCUT_FLAGS);
    apply_key_remap(); /* the hidutil remap exists only while some app needs it */
}

- (void)recordDefaultShortcut:(id)sender { (void)sender; [self beginShortcutRecording:-1]; }

- (void)recordAppShortcut:(id)sender {
    (void)sender;
    NSInteger row=self.roAppsTable.selectedRow;
    if (row<0 || row>=(NSInteger)s_roApps.count) { NSBeep(); return; }
    [self beginShortcutRecording:row];
}

/* Keyboard II's own F18 records as Right ⌥, so the shortcut being recorded
 * (default or app row) becomes F18 with this link, shown only while recording. */
- (void)useF18:(id)sender {
    (void)sender;
    if (self.roRecordRow==-2) { NSBeep(); return; }
    [self finishShortcutRecording:TP_KEY_F18 flags:0 characters:nil];
}

- (void)beginShortcutRecording:(NSInteger)row {
    [self stopShortcutRecording];
    self.roRecordRow=row; self.roPendingModifier=-1;
    s_roRecording=true;
    [self.roAppsTable reloadData];
    __weak SettingsWindowController *weakSelf=self;
    self.roMonitor=[NSEvent addLocalMonitorForEventsMatchingMask:
        NSEventMaskKeyDown|NSEventMaskKeyUp|NSEventMaskFlagsChanged handler:^NSEvent *(NSEvent *event) {
            return [weakSelf recordShortcutEvent:event];
        }];
    [self syncState];
}

- (void)windowDidResignKey:(NSNotification *)notification {
    (void)notification;
    if (self.roRecordRow==-2) return;
    [self stopShortcutRecording];
    [self syncState];
}

- (void)stopShortcutRecording {
    if (self.roMonitor) [NSEvent removeMonitor:self.roMonitor];
    self.roMonitor=nil; self.roRecordRow=-2; s_roRecording=false;
    [self.roAppsTable reloadData];
}

/* A key with modifiers records on key-down; a lone modifier records on its release. */
- (NSEvent *)recordShortcutEvent:(NSEvent *)event {
    if (self.roRecordRow==-2 || (event.window && event.window!=self.window)) return event;
    CGKeyCode key=event.keyCode;
    if (event.type==NSEventTypeFlagsChanged) {
        if (!tp_is_modifier_key(key) || self.roPendingModifier==TP_PENDING_KEYBOARD_RO) return nil;
        if (event.modifierFlags & tp_modifier_key_flag(key)) self.roPendingModifier=key;
        else if (self.roPendingModifier==key) [self finishShortcutRecording:key flags:0 characters:nil];
        return nil;
    }
    CGEventFlags flags=event.modifierFlags & TP_SHORTCUT_FLAGS;
    /* hidutil turned this keyboard's Right Option into F18: record it as Right ⌥,
     * on release like a lone modifier, so the remap never changes under a held key. */
    BOOL keyboardF18=key==TP_KEY_F18 && event.CGEvent && tp_f18_from_keyboard(event.CGEvent);
    if (event.type==NSEventTypeKeyUp) {
        if (!keyboardF18) return event;
        if (self.roPendingModifier==TP_PENDING_KEYBOARD_RO) [self finishShortcutRecording:61 flags:0 characters:nil];
        return nil;
    }
    /* Right ⌥ is recorded alone: it carries no modifier flag, so combinations
     * with it cannot be recorded faithfully. */
    if (keyboardF18 && flags) { NSBeep(); return nil; }
    if (keyboardF18) { self.roPendingModifier=TP_PENDING_KEYBOARD_RO; return nil; }
    if (self.roPendingModifier==TP_PENDING_KEYBOARD_RO) { NSBeep(); return nil; }
    self.roPendingModifier=-1;
    if (key==53 && !flags) { [self stopShortcutRecording]; [self syncState]; return nil; }
    [self finishShortcutRecording:key flags:flags characters:event.charactersIgnoringModifiers];
    return nil;
}

- (void)finishShortcutRecording:(CGKeyCode)key flags:(CGEventFlags)flags characters:(NSString *)chars {
    NSInteger row=self.roRecordRow;
    [self stopShortcutRecording];
    NSDictionary *shortcut=tp_valid_shortcut(@{@"key":@(key), @"flags":@(flags),
        @"label":tp_shortcut_label(key, tp_is_modifier_key(key) ? 0 : flags, chars)});
    if (!shortcut) { NSBeep(); [self syncState]; return; }
    if (row<0) s_roShortcut=shortcut;
    else if (row<(NSInteger)s_roApps.count) {
        NSMutableDictionary *app=[shortcut mutableCopy];
        app[@"bundle"]=s_roApps[(NSUInteger)row][@"bundle"];
        if (s_roApps[(NSUInteger)row][@"name"]) app[@"name"]=s_roApps[(NSUInteger)row][@"name"];
        NSMutableArray *apps=[s_roApps mutableCopy];
        apps[(NSUInteger)row]=[app copy];
        s_roApps=[apps copy];
    }
    [self saveRightOptionShortcuts];
    [self.roAppsTable reloadData];
    LOG("Right Option shortcut %s -> %s", row<0 ? "default" : "app", [shortcut[@"label"] UTF8String]);
    [self syncState];
}

- (void)addShortcutApp:(id)sender {
    (void)sender;
    NSOpenPanel *panel=[NSOpenPanel openPanel];
    panel.canChooseFiles=YES;
    panel.canChooseDirectories=NO;
    panel.allowsMultipleSelection=NO;
    panel.message=@"Choose an application that should get its own Right Option shortcut";
    [panel beginSheetModalForWindow:self.window completionHandler:^(NSModalResponse result) {
        if (result!=NSModalResponseOK || !panel.URLs.firstObject) return;
        NSURL *url=panel.URLs.firstObject;
        NSString *bundle=[NSBundle bundleWithURL:url].bundleIdentifier;
        if (!bundle.length) { NSBeep(); return; }
        NSUInteger index=[s_roApps indexOfObjectPassingTest:^BOOL(NSDictionary *app, NSUInteger i, BOOL *stop) {
            (void)i; (void)stop; return [app[@"bundle"] isEqualToString:bundle];
        }];
        if (index==NSNotFound) {
            if (s_roApps.count>=TP_RO_APPS_MAX) { NSBeep(); return; }
            NSMutableDictionary *app=[(s_roShortcut ?: tp_default_shortcut()) mutableCopy];
            app[@"bundle"]=bundle;
            app[@"name"]=url.lastPathComponent.stringByDeletingPathExtension ?: bundle;
            s_roApps=[s_roApps ?: @[] arrayByAddingObject:[app copy]];
            index=s_roApps.count-1;
            [self saveRightOptionShortcuts];
        }
        [self.roAppsTable reloadData];
        [self.roAppsTable selectRowIndexes:[NSIndexSet indexSetWithIndex:index] byExtendingSelection:NO];
        [self beginShortcutRecording:(NSInteger)index];
    }];
}

- (void)removeShortcutApps:(id)sender {
    (void)sender;
    NSIndexSet *selection=self.roAppsTable.selectedRowIndexes;
    if (!selection.count) return;
    [self stopShortcutRecording];
    NSMutableArray *apps=[s_roApps mutableCopy];
    [apps removeObjectsAtIndexes:selection];
    s_roApps=[apps copy];
    [self saveRightOptionShortcuts];
    [self.roAppsTable reloadData];
    [self.roAppsTable deselectAll:nil];
    [self syncState];
}

- (void)selectPropertyTab:(NSButton *)sender {
    [self.propertyTabs selectTabViewItemAtIndex:sender.tag];
    for (NSButton *button in self.propertyTabButtons) button.state=button==sender;
}

- (NSDictionary *)windowsValues {
    return @{PREF_SENSITIVITY:@(s_sensitivity), PREF_SCROLL:@(s_preferredScroll),
        PREF_F12_MODE:@(s_f12Mode), PREF_F12_URL:s_f12URL ?: @"",
        PREF_F12_TEXT:s_f12Text ?: @"", PREF_F12_FILES:s_f12Files ?: @[]};
}

- (void)beginWindowsEditing {
    self.windowsBaseline = [self windowsValues];
    [self syncState];
}

- (void)applyWindowsSettings:(id)sender {
    (void)sender;
    self.windowsBaseline = [self windowsValues];
    for (NSString *key in self.windowsBaseline)
        [NSUserDefaults.standardUserDefaults setObject:self.windowsBaseline[key] forKey:key];
    [self syncState];
}

- (void)restoreWindowsSettings {
    if (!self.windowsBaseline) return;
    NSDictionary *values=self.windowsBaseline;
    s_sensitivity=[values[PREF_SENSITIVITY] intValue];
    s_preferredScroll=[values[PREF_SCROLL] boolValue];
    s_f12Mode=[values[PREF_F12_MODE] intValue];
    s_f12URL=values[PREF_F12_URL]; s_f12Text=values[PREF_F12_TEXT]; s_f12Files=values[PREF_F12_FILES];
    NSUserDefaults *defaults=NSUserDefaults.standardUserDefaults;
    for (NSString *key in values) [defaults setObject:values[key] forKey:key];
    reset_gesture_state(); apply_hardware_settings();
    self.windowsBaseline=nil;
    [self syncState];
}

- (void)acceptWindowsSettings:(id)sender {
    [self stopShortcutRecording];
    [self applyWindowsSettings:sender];
    self.windowsBaseline=nil;
    [self.window close];
}

- (void)cancelWindowsSettings:(id)sender {
    (void)sender;
    [self stopShortcutRecording];
    [self restoreWindowsSettings];
    [self.window close];
}

- (BOOL)windowShouldClose:(NSWindow *)sender {
    (void)sender;
    [self stopShortcutRecording];
    [self restoreWindowsSettings];
    return YES;
}

- (void)syncState {
    BOOL accessible = AXIsProcessTrusted();
    BOOL connected  = tp_count() > 0;
    BOOL directInput = tp_has_direct_input();
    NSString *sensitivityStatus = pointer_sensitivity_status();
    if (accessible) s_accessibilityRequestAttempted = true;

    if (!s_enabled) {
        self.keyboardStatus.stringValue = @"TrackPointD: Paused — basic pointer remains active";
        self.keyboardStatus.textColor = [NSColor secondaryLabelColor];
        self.keyboardStatus.toolTip = nil;
    } else if (!connected) {
        self.keyboardStatus.stringValue = @"Keyboard: Disconnected";
        self.keyboardStatus.textColor = [NSColor secondaryLabelColor];
        self.keyboardStatus.toolTip = nil;
    } else if (!directInput) {
        self.keyboardStatus.stringValue = @"Keyboard: Connected — move TrackPoint to verify input";
        self.keyboardStatus.textColor = [NSColor systemOrangeColor];
        self.keyboardStatus.toolTip = @"If this remains after moving the TrackPoint, turn off Modify events for this keyboard in Karabiner-Elements → Devices, then reopen TrackPointD.";
    } else {
        self.keyboardStatus.stringValue = [NSString stringWithFormat:
            @"Keyboard: Connected (%@ sensitivity)",
            sensitivityStatus];
        self.keyboardStatus.textColor = [NSColor systemGreenColor];
        self.keyboardStatus.toolTip = @"Based on devices with confirmed pointer input. Move each connected TrackPoint to verify it.";
    }

    IOHIDAccessType inputAccess = input_monitoring_access();
    BOOL inputAllowed = inputAccess == kIOHIDAccessTypeGranted;
    self.accessStatus.stringValue = accessible ? @"Accessibility: ✓ Allowed" :
        (s_accessibilityRequestAttempted ? @"Accessibility: Not allowed" : @"Accessibility: Not requested");
    self.accessStatus.textColor = accessible
        ? [NSColor systemGreenColor] : [NSColor systemOrangeColor];
    self.inputStatus.stringValue = inputAllowed ? @"Input Monitoring: ✓ Allowed" :
        (inputAccess == kIOHIDAccessTypeDenied
            ? @"Input Monitoring: Not allowed" : @"Input Monitoring: Not requested");
    self.inputStatus.textColor = inputAllowed
        ? [NSColor systemGreenColor] : [NSColor systemOrangeColor];
    self.accessibilityBtn.title = accessible || s_accessibilityRequestAttempted
        ? @"Open Settings…" : @"Request Access…";
    self.inputMonitoringBtn.title = inputAccess == kIOHIDAccessTypeUnknown
        ? @"Request Access…" : @"Open Settings…";

    self.f18Check.state  = s_f18Enabled  ? NSControlStateValueOn : NSControlStateValueOff;
    self.swapCheck.state = s_swapEnabled ? NSControlStateValueOn : NSControlStateValueOff;
    self.fnLockCheck.state = s_fnLock ? NSControlStateValueOn : NSControlStateValueOff;
    self.preferredCheck.state = s_preferredScroll ? NSControlStateValueOn : NSControlStateValueOff;
    self.blockMiddleCheck.state = s_blockMiddle ? NSControlStateValueOn : NSControlStateValueOff;

    self.slider.enabled = s_enabled;
    self.preferredCheck.enabled = s_enabled;
    self.blockMiddleCheck.enabled = s_enabled;
    self.fnLockCheck.enabled = s_enabled;
    self.f18Check.enabled = s_enabled;
    self.roDefaultButton.title = self.roRecordRow == -1 ? @"Press keys…"
        : ((s_roShortcut ?: tp_default_shortcut())[@"label"]);
    BOOL shortcutsEditable = s_enabled && s_f18Enabled;
    self.roDefaultButton.enabled = shortcutsEditable;
    self.roF18Btn.enabled = shortcutsEditable;
    self.roF18Btn.hidden = self.roF18Info.hidden = self.roRecordRow == -2;
    self.roAppsTable.enabled = shortcutsEditable;
    NSUInteger selectedApps = self.roAppsTable.selectedRowIndexes.count;
    self.roRemoveBtn.enabled = shortcutsEditable && selectedApps > 0;
    self.roRecordBtn.enabled = shortcutsEditable && selectedApps == 1;
    self.swapCheck.enabled = s_enabled;

    self.slider.integerValue = s_sensitivity;
    self.valueLabel.stringValue = [NSString stringWithFormat:@"%d / 9", s_sensitivity];
    if (!s_enabled)
        self.applyStatus.stringValue = @"Paused · hardware speed remains on keyboard";
    else if (!connected)
        self.applyStatus.stringValue = @"Saved · applies when keyboard reconnects";
    else if (!directInput)
        self.applyStatus.stringValue = @"";
    else if ([sensitivityStatus isEqualToString:@"hardware"])
        self.applyStatus.stringValue = [NSString stringWithFormat:
            @"Level %d · hardware sensitivity active", s_sensitivity];
    else if ([sensitivityStatus isEqualToString:@"hardware + software"])
        self.applyStatus.stringValue = [NSString stringWithFormat:
            @"Level %d · hardware + software per device", s_sensitivity];
    else
        self.applyStatus.stringValue = [NSString stringWithFormat:
            @"Level %d · software fallback active", s_sensitivity];

    [self updateF12Summary];
    self.windowsApplyButton.enabled = self.windowsBaseline &&
        ![self.windowsBaseline isEqualToDictionary:[self windowsValues]];
}

- (void)sliderChanged:(NSSlider *)slider {
    int val = (int)slider.integerValue;
    s_sensitivity = val;
    self.valueLabel.stringValue = [NSString stringWithFormat:@"%d / 9", val];
    if (!self.windowsBaseline)
        [[NSUserDefaults standardUserDefaults] setInteger:val forKey:PREF_SENSITIVITY];
    apply_hardware_settings();
    [self syncState];
    LOG("sensitivity -> %d (%s)", val,
        pointer_sensitivity_status().UTF8String);
}

- (void)toggleF18:(NSButton *)btn {
    s_f18Enabled = (btn.state == NSControlStateValueOn);
    [[NSUserDefaults standardUserDefaults] setBool:s_f18Enabled forKey:PREF_F18];
    apply_key_remap();
    if (!s_f18Enabled) {
        release_right_option(NULL, CGEventSourceFlagsState(kCGEventSourceStateHIDSystemState) &
                                   TP_SHORTCUT_FLAGS);
        [self stopShortcutRecording];
    }
    [self syncState];
    LOG("Right Option shortcut: %s", s_f18Enabled ? "ON" : "OFF");
}

- (void)toggleSwap:(NSButton *)btn {
    s_swapEnabled = (btn.state == NSControlStateValueOn);
    [[NSUserDefaults standardUserDefaults] setBool:s_swapEnabled forKey:PREF_SWAP];
    apply_key_remap();
    LOG("Left Opt<->Cmd swap: %s", s_swapEnabled ? "ON" : "OFF");
}

- (void)toggleFnLock:(NSButton *)btn {
    s_fnLock = (btn.state == NSControlStateValueOn);
    [[NSUserDefaults standardUserDefaults] setBool:s_fnLock forKey:PREF_FN_LOCK];
    apply_hardware_settings();
    LOG("Fn Lock: %s", s_fnLock ? "ON" : "OFF");
}

- (void)toggleBlockMiddleSetting:(NSButton *)btn {
    set_block_middle(btn.state == NSControlStateValueOn);
}

- (void)togglePreferredScroll:(NSButton *)btn {
    s_preferredScroll = (btn.state == NSControlStateValueOn);
    if (!self.windowsBaseline)
        [[NSUserDefaults standardUserDefaults] setBool:s_preferredScroll forKey:PREF_SCROLL];
    reset_gesture_state();
    apply_hardware_settings();
    [self syncState];
    LOG("Preferred Scrolling: %s", s_preferredScroll ? "ON" : "OFF");
}

- (void)updateF12Summary {
    NSString *summary = @"Please select";
    NSString *detailLabel = @"";
    NSString *detailValue = @"";
    NSString *toolTip = nil;

    switch (s_f12Mode) {
        case TPF12OpenFiles: {
            summary = @"Open applications or files";
            detailLabel = @"Applications or files to open:";
            NSMutableArray<NSString *> *names = [NSMutableArray array];
            for (NSString *path in s_f12Files)
                [names addObject:path.lastPathComponent.length ? path.lastPathComponent : path];
            detailValue = names.count
                ? [names componentsJoinedByString:@" · "] : @"No application or file selected";
            toolTip = s_f12Files.count ? [s_f12Files componentsJoinedByString:@"\n"] : nil;
            break;
        }
        case TPF12OpenURL:
            summary = @"Open web site";
            detailLabel = @"Web-site URL:";
            detailValue = s_f12URL ?: @"";
            toolTip = detailValue;
            break;
        case TPF12TypeText:
            summary = @"Enter text";
            detailLabel = @"Text to be entered:";
            detailValue = [s_f12Text ?: @"" stringByReplacingOccurrencesOfString:@"\n" withString:@" "];
            toolTip = detailValue;
            break;
        case TPF12Disabled:
            break;
    }

    self.f12Summary.stringValue = summary;
    self.f12DetailLabel.stringValue = detailLabel;
    self.f12DetailValue.stringValue = detailValue;
    self.f12DetailValue.textColor=s_f12Mode==TPF12OpenURL ? [NSColor colorWithSRGBRed:0 green:0 blue:.55 alpha:1] : NSColor.blackColor;
    self.f12DetailValue.toolTip = toolTip.length ? toolTip : nil;
}

- (void)buildF12Editor {
    self.f12Panel = [[TPWindowsPropertyPanel alloc]
        initWithContentRect:NSMakeRect(0, 0, 437, 322)
        styleMask:NSWindowStyleMaskBorderless
        backing:NSBackingStoreBuffered
        defer:NO];
    self.f12Panel.title = @"Lenovo Settings";
    self.f12Panel.releasedWhenClosed = NO;
    self.f12Panel.appearance = [NSAppearance appearanceNamed:NSAppearanceNameAqua];
    self.f12Panel.backgroundColor = [NSColor colorWithWhite:.94 alpha:1];
    NSView *view = self.f12Panel.contentView;

    NSTextField *instruction = [NSTextField labelWithString:
        @"Select the action for the User Defined Key:"];
    instruction.font = [NSFont systemFontOfSize:12];
    instruction.frame = NSMakeRect(27, 243, 377, 46);
    [view addSubview:instruction];

    self.f12Popup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(27, 220, 366, 24)];
    [self.f12Popup addItemsWithTitles:@[@"Please select",
        @"Open applications or files", @"Open web site", @"Enter text"]];
    self.f12Popup.target = self;
    self.f12Popup.action = @selector(f12ModeChanged:);
    self.f12Popup.accessibilityLabel = @"F12 action";
    [view addSubview:self.f12Popup];

    NSBox *separator = [[NSBox alloc] initWithFrame:NSMakeRect(20, 195, 430, 1)];
    separator.boxType = NSBoxSeparator;
    separator.hidden = YES;
    [view addSubview:separator];

    self.f12EditorLabel = [NSTextField labelWithString:@""];
    self.f12EditorLabel.font = [NSFont systemFontOfSize:12];
    self.f12EditorLabel.frame = NSMakeRect(29, 193, 345, 18);
    [view addSubview:self.f12EditorLabel];

    self.f12Value = [[NSTextField alloc] initWithFrame:NSMakeRect(29, 159, 345, 25)];
    self.f12Value.selectable = YES;
    self.f12Value.delegate = self;
    self.f12Value.target = self;
    self.f12Value.action = @selector(f12ValueChanged:);
    NSTextFieldCell *valueCell = (NSTextFieldCell *)self.f12Value.cell;
    valueCell.usesSingleLineMode = YES;
    valueCell.scrollable = YES;
    [view addSubview:self.f12Value];

    self.f12FilesTable = [[NSTableView alloc] initWithFrame:NSMakeRect(0, 0, 330, 74)];
    NSTableColumn *fileColumn = [[NSTableColumn alloc] initWithIdentifier:@"file"];
    fileColumn.width = 320;
    [self.f12FilesTable addTableColumn:fileColumn];
    self.f12FilesTable.headerView = nil;
    self.f12FilesTable.dataSource = self;
    self.f12FilesTable.delegate = self;
    self.f12FilesTable.allowsMultipleSelection = YES;
    self.f12FilesTable.accessibilityLabel = @"Applications or files to open";
    self.f12FilesScroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(32, 112, 345, 73)];
    self.f12FilesScroll.borderType = NSBezelBorder;
    self.f12FilesScroll.hasVerticalScroller = YES;
    self.f12FilesScroll.documentView = self.f12FilesTable;
    [view addSubview:self.f12FilesScroll];

    self.f12ChooseBtn = [NSButton buttonWithTitle:@"Add" target:self
                                            action:@selector(chooseF12Files:)];
    self.f12ChooseBtn.bezelStyle = NSBezelStyleRounded;
    self.f12ChooseBtn.frame = NSMakeRect(32, 66, 124, 29);
    [view addSubview:self.f12ChooseBtn];

    self.f12RemoveBtn = [NSButton buttonWithTitle:@"Remove" target:self
                                            action:@selector(removeF12Files:)];
    self.f12RemoveBtn.bezelStyle = NSBezelStyleRounded;
    self.f12RemoveBtn.frame = NSMakeRect(352, 190, 64, 22);
    [view addSubview:self.f12RemoveBtn];

    self.f12Warning = [NSTextField wrappingLabelWithString:@""];
    self.f12Warning.font = [NSFont systemFontOfSize:11];
    self.f12Warning.frame = NSMakeRect(29, 110, 345, 44);
    [view addSubview:self.f12Warning];

    NSButton *cancel = [NSButton buttonWithTitle:@"Cancel" target:self
                                           action:@selector(cancelF12Editor:)];
    cancel.bezelStyle = NSBezelStyleRounded;
    cancel.keyEquivalent = @"\e";
    cancel.frame = NSMakeRect(312, 22, 105, 35);
    [view addSubview:cancel];

    NSButton *ok = [NSButton buttonWithTitle:@"OK" target:self
                                       action:@selector(saveF12Editor:)];
    ok.bezelStyle = NSBezelStyleRounded;
    ok.keyEquivalent = @"\r";
    ok.frame = NSMakeRect(192, 22, 105, 35);
    [view addSubview:ok];
    tp_apply_windows_theme(view);
    TPWindowsTitleBar *titleBar=[[TPWindowsTitleBar alloc] initWithFrame:NSMakeRect(0,292,437,30)];
    titleBar.caption=@"Lenovo Settings";
    [view addSubview:titleBar];
}

- (void)showF12Editor:(id)sender {
    (void)sender;
    if (!self.f12Panel) [self buildF12Editor];
    if (self.f12Panel.visible) return;

    self.f12DraftMode = s_f12Mode;
    self.f12DraftURL = [s_f12URL copy] ?: @"";
    self.f12DraftText = [s_f12Text copy] ?: @"";
    self.f12DraftFiles = [s_f12Files copy] ?: @[];
    [self.f12Popup selectItemAtIndex:self.f12DraftMode];
    [self configureF12Controls];
    NSRect parent=self.window.frame;
    [self.f12Panel setFrameOrigin:NSMakePoint(NSMidX(parent)-self.f12Panel.frame.size.width/2,
        NSMidY(parent)-self.f12Panel.frame.size.height/2)];
    [self.f12Panel makeKeyAndOrderFront:nil];
    [NSApp runModalForWindow:self.f12Panel];
}

- (void)updateF12Validation {
    BOOL invalidURL = self.f12DraftMode == TPF12OpenURL &&
        self.f12Value.stringValue.length &&
        !validated_http_url(self.f12Value.stringValue);
    self.f12Value.textColor = invalidURL ? NSColor.systemRedColor : NSColor.controlTextColor;

    if (invalidURL) {
        self.f12Warning.hidden = NO;
        self.f12Warning.textColor = NSColor.systemRedColor;
        self.f12Warning.frame = NSMakeRect(29, 110, 345, 44);
        self.f12Warning.stringValue = @"Enter a valid http:// or https:// web-site URL.";
    } else if (self.f12DraftMode == TPF12TypeText) {
        self.f12Warning.hidden = NO;
        self.f12Warning.frame = NSMakeRect(29, 128, 345, 80);
        self.f12Warning.textColor = NSColor.blackColor;
        self.f12Warning.stringValue =
            @"This can be used to enter commonly entered text, such as e-mail or postal addresses.\n\nLenovo recommends never using this feature for storing and entering passwords or any other private information.";
    } else {
        self.f12Warning.hidden = YES;
        self.f12Warning.stringValue = @"";
    }
}

- (void)configureF12Controls {
    BOOL filesMode = self.f12DraftMode == TPF12OpenFiles;
    self.f12ChooseBtn.hidden = !filesMode;
    self.f12RemoveBtn.hidden = !filesMode;
    self.f12FilesScroll.hidden = !filesMode;
    self.f12EditorLabel.hidden = self.f12DraftMode == TPF12Disabled;
    self.f12Value.hidden = self.f12DraftMode == TPF12Disabled || filesMode;
    BOOL textMode = self.f12DraftMode == TPF12TypeText;
    self.f12Value.frame=NSMakeRect(29, textMode ? 74 : 159, 345, 25);
    self.f12EditorLabel.frame=NSMakeRect(29, textMode ? 101 : 193, 345, 18);
    self.f12Value.editable = YES;
    self.f12Value.toolTip = nil;
    self.f12Value.placeholderString = nil;

    switch (self.f12DraftMode) {
        case TPF12OpenFiles: {
            self.f12EditorLabel.stringValue = @"Applications or files to open:";
            [self.f12FilesTable reloadData];
            self.f12RemoveBtn.enabled = self.f12FilesTable.selectedRowIndexes.count > 0;
            break;
        }
        case TPF12OpenURL:
            self.f12EditorLabel.stringValue = @"Web-site URL:";
            self.f12Value.stringValue = self.f12DraftURL ?: @"";
            self.f12Value.placeholderString = @"https://example.com";
            break;
        case TPF12TypeText:
            self.f12EditorLabel.stringValue = @"Text to be entered:";
            self.f12Value.stringValue = self.f12DraftText ?: @"";
            self.f12Value.placeholderString = @"Text to type";
            break;
        case TPF12Disabled:
            self.f12EditorLabel.stringValue = @"";
            self.f12Value.stringValue = @"";
            break;
    }
    [self updateF12Validation];
}

- (void)f12ModeChanged:(NSPopUpButton *)sender {
    [self persistF12Value];
    self.f12DraftMode = (TPF12Mode)sender.indexOfSelectedItem;
    [self configureF12Controls];
}

- (void)persistF12Value {
    if (self.f12DraftMode == TPF12OpenURL) {
        self.f12DraftURL = self.f12Value.stringValue;
    } else if (self.f12DraftMode == TPF12TypeText) {
        self.f12DraftText = self.f12Value.stringValue;
    }
}

- (void)f12ValueChanged:(NSTextField *)sender {
    (void)sender;
    [self persistF12Value];
}

- (void)controlTextDidEndEditing:(NSNotification *)notification {
    if (notification.object == self.f12Value) [self persistF12Value];
}

- (void)controlTextDidChange:(NSNotification *)notification {
    if (notification.object == self.f12Value) {
        [self persistF12Value];
        [self updateF12Validation];
    }
}

- (void)saveF12Editor:(id)sender {
    (void)sender;
    [self persistF12Value];
    if (self.f12DraftMode == TPF12OpenURL && self.f12DraftURL.length &&
        !validated_http_url(self.f12DraftURL)) {
        NSBeep();
        [self.f12Panel makeFirstResponder:self.f12Value];
        [self updateF12Validation];
        return;
    }

    s_f12Mode = self.f12DraftMode;
    s_f12URL = [self.f12DraftURL copy] ?: @"";
    s_f12Text = [self.f12DraftText copy] ?: @"";
    s_f12Files = [self.f12DraftFiles copy] ?: @[];
    if (!self.windowsBaseline) {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    [defaults setInteger:s_f12Mode forKey:PREF_F12_MODE];
    [defaults setObject:s_f12URL forKey:PREF_F12_URL];
    [defaults setObject:s_f12Text forKey:PREF_F12_TEXT];
    [defaults setObject:s_f12Files forKey:PREF_F12_FILES];
    }
    [self dismissF12Editor];
    [self updateF12Summary];
    [self syncState];
}

- (void)dismissF12Editor {
    if (NSApp.modalWindow==self.f12Panel) [NSApp stopModal];
    [self.f12Panel orderOut:nil];
}

- (void)cancelF12Editor:(id)sender {
    (void)sender;
    [self dismissF12Editor];
}

- (NSInteger)numberOfRowsInTableView:(NSTableView *)tableView {
    if (tableView == self.roAppsTable) return (NSInteger)s_roApps.count;
    return (NSInteger)self.f12DraftFiles.count;
}

- (NSView *)tableView:(NSTableView *)tableView
   viewForTableColumn:(NSTableColumn *)tableColumn
                  row:(NSInteger)row {
    if (tableView == self.roAppsTable) {
        NSTextField *cell = [NSTextField labelWithString:@""];
        cell.font = [NSFont systemFontOfSize:12];
        cell.lineBreakMode = NSLineBreakByTruncatingTail;
        NSDictionary *app = s_roApps[(NSUInteger)row];
        if ([tableColumn.identifier isEqualToString:@"app"]) {
            cell.stringValue = app[@"name"] ?: app[@"bundle"];
            cell.toolTip = app[@"bundle"];
        } else {
            cell.stringValue = self.roRecordRow == row ? @"Press keys…" : app[@"label"];
        }
        return cell;
    }
    (void)tableColumn;
    NSTextField *field = [tableView makeViewWithIdentifier:@"F12File" owner:self];
    if (!field) {
        field = [NSTextField labelWithString:@""];
        field.identifier = @"F12File";
        field.font = [NSFont fontWithName:@"Tahoma" size:11];
        field.textColor = NSColor.blackColor;
        field.lineBreakMode = NSLineBreakByTruncatingMiddle;
    }
    NSString *path = self.f12DraftFiles[(NSUInteger)row];
    field.stringValue = path.lastPathComponent.length ? path.lastPathComponent : path;
    field.toolTip = path;
    return field;
}

- (void)tableViewSelectionDidChange:(NSNotification *)notification {
    if (notification.object == self.f12FilesTable)
        self.f12RemoveBtn.enabled = self.f12FilesTable.selectedRowIndexes.count > 0;
    if (notification.object == self.roAppsTable) {
        NSUInteger selected = self.roAppsTable.selectedRowIndexes.count;
        BOOL editable = s_enabled && s_f18Enabled;
        self.roRemoveBtn.enabled = editable && selected > 0;
        self.roRecordBtn.enabled = editable && selected == 1;
    }
}

- (void)removeF12Files:(id)sender {
    (void)sender;
    NSIndexSet *selection = self.f12FilesTable.selectedRowIndexes;
    if (!selection.count) return;
    NSMutableArray<NSString *> *files = [self.f12DraftFiles mutableCopy];
    [files removeObjectsAtIndexes:selection];
    self.f12DraftFiles = [files copy];
    [self.f12FilesTable reloadData];
    self.f12RemoveBtn.enabled = NO;
}

- (void)chooseF12Files:(id)sender {
    (void)sender;
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.canChooseFiles = YES;
    panel.canChooseDirectories = NO;
    panel.allowsMultipleSelection = YES;
    panel.message = @"Choose up to four applications or files";
    [panel beginSheetModalForWindow:self.f12Panel completionHandler:^(NSModalResponse result) {
        if (result != NSModalResponseOK) return;
        NSArray<NSURL *> *urls = panel.URLs;
        NSMutableArray<NSString *> *paths = [self.f12DraftFiles mutableCopy];
        BOOL omitted = NO;
        for (NSURL *url in urls) {
            NSString *path = url.path;
            if (!path.length || [paths containsObject:path]) continue;
            if (paths.count >= 4) {
                omitted = YES;
                continue;
            }
            [paths addObject:path];
        }
        self.f12DraftFiles = [paths copy];
        [self configureF12Controls];
        if (omitted) {
            NSAlert *alert = [NSAlert new];
            alert.messageText = @"Only the first four items were selected.";
            alert.informativeText = @"The Lenovo F12 action supports up to four files or applications.";
            [alert beginSheetModalForWindow:self.f12Panel completionHandler:nil];
        }
    }];
}

- (void)requestAccessibility:(id)sender {
    (void)sender;
    if (!self.permissionGuide) self.permissionGuide = [TPPermissionGuide new];
    [self.permissionGuide showForAccessibility:YES];
    if (!AXIsProcessTrusted() && !s_accessibilityRequestAttempted) {
        s_accessibilityRequestAttempted = true;
        NSDictionary *options = @{(__bridge id)kAXTrustedCheckOptionPrompt: @YES};
        (void)AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)options);
        [self syncState];
    }
    open_privacy_settings(@"Privacy_Accessibility");
}

- (void)requestInputMonitoring:(id)sender {
    (void)sender;
    if (!self.permissionGuide) self.permissionGuide = [TPPermissionGuide new];
    [self.permissionGuide showForAccessibility:NO];
    if (input_monitoring_access() == kIOHIDAccessTypeUnknown) {
        (void)IOHIDRequestAccess(kIOHIDRequestTypeListenEvent);
        [self syncState];
    }
    open_privacy_settings(@"Privacy_ListenEvent");
}

@end

static void open_privacy_settings(NSString *pane) {
    NSString *base;
    if (@available(macOS 13.0, *))
        base = @"x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?";
    else
        base = @"x-apple.systempreferences:com.apple.preference.security?";
    NSString *url = [base stringByAppendingString:pane];
    NSURL *settingsURL = [NSURL URLWithString:url];
    if (settingsURL && [[NSWorkspace sharedWorkspace] openURL:settingsURL]) return;
    [[NSWorkspace sharedWorkspace] openURL:
        [NSURL URLWithString:@"x-apple.systempreferences:"]];
}

/* ══════════════════════════════════════════════════════════════
   Menu bar UI
   ══════════════════════════════════════════════════════════════ */
@interface AppDelegate : NSObject <NSApplicationDelegate>
@property BOOL checkingForUpdates;
@property BOOL upgrading;
- (void)upgradeToRelease:(NSDictionary *)release installation:(NSDictionary *)installation;
@property (strong) NSStatusItem *statusItem;
@property (strong) NSMenuItem   *connectionItem;
@property (strong) NSMenuItem   *enabledItem;
@property (strong) NSTimer      *accessTimer;
- (void)refresh;
- (void)openSettings:(id)sender;
@end

static AppDelegate *g_app = nil;

static NSImage *status_icon(NSColor *dotColor) {
    NSImage *image = [NSImage imageWithSize:NSMakeSize(18, 16)
        flipped:NO drawingHandler:^BOOL(NSRect dstRect) {
        draw_trackpoint_icon(dstRect, [NSColor colorWithWhite:1.0 alpha:0.96], dotColor);
        return YES;
    }];
    image.template = NO;
    return image;
}

@implementation AppDelegate

- (void)applicationDidFinishLaunching:(NSNotification *)n {
    g_app = self;
    g_settings = [SettingsWindowController new];
    [self buildMenu];
    /* Defer Input Monitoring's first request to the explicit settings button. */
    if (!input_monitoring_granted()) {
        LOG("Input Monitoring: not granted — waiting for user request.");
        s_imTimer = [NSTimer scheduledTimerWithTimeInterval:3.0 target:self
            selector:@selector(pollIM:) userInfo:nil repeats:YES];
    } else {
        LOG("Input Monitoring: already granted");
    }
    [self refresh];
    /* key absent = macOS default = natural scroll ON */
    NSNumber *scrollPref = [[NSUserDefaults standardUserDefaults]
        objectForKey:@"com.apple.swipescrolldirection"];
    s_naturalScroll = (scrollPref == nil) ? true : [scrollPref boolValue];
    [[[NSWorkspace sharedWorkspace] notificationCenter] addObserver:self
        selector:@selector(systemDidWake:) name:NSWorkspaceDidWakeNotification object:nil];
    if (input_monitoring_granted()) setup_hid();
    if (AXIsProcessTrusted()) try_create_event_tap();
}

- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)sender {
    (void)sender;
    return self.upgrading ? NSTerminateCancel : NSTerminateNow;
}

- (void)systemDidWake:(NSNotification *)notification {
    (void)notification;
    reset_gesture_state();
    for (TPHIDDevice *ctx in s_tpDevices) [ctx resetAfterWake];
    NSNumber *scrollPref = [[NSUserDefaults standardUserDefaults]
        objectForKey:@"com.apple.swipescrolldirection"];
    s_naturalScroll = (scrollPref == nil) ? true : scrollPref.boolValue;
    apply_hardware_settings();
    apply_key_remap();
    [self refresh];
    LOG("settings reapplied after wake");
}

- (void)applicationWillTerminate:(NSNotification *)notification {
    (void)notification;
    [self.accessTimer invalidate];
    [s_imTimer invalidate];
    [[[NSWorkspace sharedWorkspace] notificationCenter] removeObserver:self];
    reset_gesture_state();

    /* Reset the per-device mapping property only on this keyboard model. */
    bool oldF18 = s_f18Enabled, oldSwap = s_swapEnabled;
    s_f18Enabled = false; s_swapEnabled = false;
    apply_key_remap();
    s_f18Enabled = oldF18; s_swapEnabled = oldSwap;

    if (s_tap) CGEventTapEnable(s_tap, false);
    if (s_tapSource) {
        CFRunLoopRemoveSource(CFRunLoopGetMain(), s_tapSource, kCFRunLoopCommonModes);
        CFRelease(s_tapSource); s_tapSource = NULL;
    }
    if (s_tap) { CFRelease(s_tap); s_tap = NULL; }
    if (s_hidManager) {
        IOHIDManagerUnscheduleFromRunLoop(s_hidManager, CFRunLoopGetMain(),
                                           kCFRunLoopCommonModes);
        IOHIDManagerClose(s_hidManager, kIOHIDOptionsTypeNone);
        CFRelease(s_hidManager); s_hidManager = NULL;
    }
    [s_tpDevices removeAllObjects];
}

- (void)buildMenu {
    self.statusItem = [[NSStatusBar systemStatusBar]
                       statusItemWithLength:NSSquareStatusItemLength];
    self.statusItem.button.imageScaling = NSImageScaleProportionallyDown;
    NSMenu *menu = [NSMenu new];

    NSMenuItem *identityItem = [[NSMenuItem alloc]
        initWithTitle:@"TrackPointD" action:nil keyEquivalent:@""];
    identityItem.enabled = NO;
    NSImage *appIcon = [[[NSBundle mainBundle] imageForResource:@"TrackPointD"] copy];
    appIcon.size = NSMakeSize(18, 18);
    identityItem.image = appIcon;
    [menu addItem:identityItem];

    self.connectionItem = [[NSMenuItem alloc]
        initWithTitle:@"TrackPoint Keyboard II" action:nil keyEquivalent:@""];
    self.connectionItem.enabled = NO;
    [menu addItem:self.connectionItem];

    [menu addItem:[NSMenuItem separatorItem]];

    self.enabledItem = [[NSMenuItem alloc]
        initWithTitle:@"TrackPointD Enabled"
        action:@selector(toggleEnabled:) keyEquivalent:@""];
    self.enabledItem.target = self;
    [menu addItem:self.enabledItem];

    NSMenuItem *settingsItem = [[NSMenuItem alloc]
        initWithTitle:@"Settings..."
        action:@selector(openSettings:) keyEquivalent:@","];
    settingsItem.target = self;
    [menu addItem:settingsItem];

    NSMenuItem *updatesItem = [[NSMenuItem alloc]
        initWithTitle:@"Check for Updates…" action:@selector(checkForUpdates:) keyEquivalent:@""];
    updatesItem.target = self;
    [menu addItem:updatesItem];

    NSMenuItem *aboutItem = [[NSMenuItem alloc]
        initWithTitle:@"About TrackPointD"
        action:@selector(orderFrontStandardAboutPanel:) keyEquivalent:@""];
    aboutItem.target = NSApp;
    [menu addItem:aboutItem];

    [menu addItem:[NSMenuItem separatorItem]];

    NSMenuItem *quit = [[NSMenuItem alloc] initWithTitle:@"Quit TrackPointD"
                        action:@selector(terminate:) keyEquivalent:@"q"];
    quit.target = NSApp;
    [menu addItem:quit];

    self.statusItem.menu = menu;
}

- (void)checkForUpdates:(id)sender {
    (void)sender;
    if (self.checkingForUpdates || self.upgrading) return;
    self.checkingForUpdates = YES;
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:
        [NSURL URLWithString:@"https://api.github.com/repos/hoyaaaa/trackpoint-daemon-macos/releases/latest"]
        cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:15];
    [request setValue:@"application/vnd.github+json" forHTTPHeaderField:@"Accept"];
    [request setValue:@"TrackPointD/" TRACKPOINTD_VERSION forHTTPHeaderField:@"User-Agent"];
    [[[NSURLSession sharedSession] dataTaskWithRequest:request completionHandler:
        ^(NSData *data, NSURLResponse *response, NSError *networkError) {
        NSHTTPURLResponse *http = [response isKindOfClass:NSHTTPURLResponse.class] ? (id)response : nil;
        NSString *failure = nil;
        NSDictionary *update = nil;
        if (networkError || !http || http.statusCode != 200) {
            failure = http.statusCode == 404 ? @"No stable release has been published yet." :
                @"Could not check for updates. Please try again later.";
        } else if (data.length > 1024 * 1024) {
            failure = @"Release information is too large.";
        } else {
            id payload = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
            update = available_release(payload, @TRACKPOINTD_VERSION, &failure);
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            self.checkingForUpdates = NO;
            NSAlert *alert = [NSAlert new];
            alert.messageText = failure ? @"Update Check" : update ?
                [NSString stringWithFormat:@"TrackPointD %@ is available", update[@"version"]] : @"You’re up to date";
            alert.informativeText = failure ?: (update ?
                [NSString stringWithFormat:@"Installed: %@\nInstall with Homebrew and reopen automatically. Privacy permissions may need approval again.", @TRACKPOINTD_VERSION] :
                [NSString stringWithFormat:@"TrackPointD %@ is installed. No newer stable release is available.", @TRACKPOINTD_VERSION]);
            if (!failure) {
                id payload=data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
                NSString *notes=[payload isKindOfClass:NSDictionary.class] && [payload[@"body"] isKindOfClass:NSString.class] ? payload[@"body"] : @"";
                alert.accessoryView=release_notes_view(notes);
            }
            if (update) {
                NSDictionary *installation=homebrew_installation(NSBundle.mainBundle.bundlePath);
                NSButton *upgrade=[alert addButtonWithTitle:@"Upgrade and Reopen"];
                upgrade.enabled=installation && [NSFileManager.defaultManager isExecutableFileAtPath:installation[@"brew"]];
                if (!upgrade.enabled) alert.informativeText=@"This copy is not a supported Homebrew installation. Use the release page to install it. Release notes are shown below.";
                [alert addButtonWithTitle:@"Release Page"];
                [alert addButtonWithTitle:@"Later"];
                NSModalResponse choice = [alert runModal];
                if (choice == NSAlertFirstButtonReturn && upgrade.enabled)
                    [self upgradeToRelease:update installation:installation];
                else if (choice == NSAlertSecondButtonReturn)
                    [[NSWorkspace sharedWorkspace] openURL:[NSURL URLWithString:update[@"url"]]];
            } else {
                [alert addButtonWithTitle:@"OK"];
                [alert runModal];
            }
        });
    }] resume];
}

- (void)upgradeToRelease:(NSDictionary *)release installation:(NSDictionary *)installation {
    if (self.upgrading || !installation || !version_parts(release[@"version"])) return;
    self.upgrading=YES;
    BOOL wasEnabled=s_enabled;
    s_enabled=false; // Do not persist this temporary pause.
    reset_gesture_state();
    TPUpgradeController *controller=[TPUpgradeController new];
    NSString *failure=nil;
    BOOL installed=[controller runForInstallation:installation version:release[@"version"] error:&failure];
    BOOL restarting=installed && [controller relaunchForInstallation:installation error:&failure];
    self.upgrading=NO;
    if (restarting) { [NSApp terminate:nil]; return; }
    s_enabled=wasEnabled;
    [self refresh];
    NSAlert *alert=[NSAlert new];
    alert.messageText=installed ? @"Update installed — reopen TrackPointD" : @"Could not upgrade TrackPointD";
    alert.informativeText=installed ? @"Please reopen TrackPointD manually. Your settings are preserved." : @"The upgrade did not complete. Your settings are preserved. Details are shown below.";
    alert.accessoryView=plain_text_view(failure ?: @"No further details available.");
    [alert addButtonWithTitle:@"OK"]; [alert runModal];
}

- (void)refresh {
    BOOL accessible = AXIsProcessTrusted();
    BOOL inputAllowed = input_monitoring_granted();
    BOOL connected  = tp_count() > 0;
    BOOL directInput = !connected || tp_has_direct_input();

    BOOL needsAttention = s_enabled && (!accessible || !inputAllowed || !directInput);
    NSColor *dotColor = !s_enabled ? [NSColor colorWithWhite:0.35 alpha:1.0] :
                        needsAttention ? [NSColor systemOrangeColor] :
                        connected ? trackpoint_red() :
                                    [NSColor colorWithWhite:0.35 alpha:1.0];
    NSString *status = !s_enabled ? @"TrackPointD paused — basic pointer only" :
                       needsAttention ? @"TrackPointD needs attention" :
                       connected ? @"ThinkPad TrackPoint keyboard connected" :
                                   @"ThinkPad TrackPoint keyboard disconnected";
    self.statusItem.button.title = @"";
    self.statusItem.button.image = status_icon(dotColor);
    self.statusItem.button.toolTip = status;
    self.statusItem.button.accessibilityLabel = status;
    self.connectionItem.title = status;
    self.connectionItem.image = status_icon(dotColor);
    self.enabledItem.state = s_enabled ? NSControlStateValueOn : NSControlStateValueOff;
    [g_settings syncState];

    if (!accessible && !self.accessTimer) {
        self.accessTimer = [NSTimer scheduledTimerWithTimeInterval:3.0 target:self
            selector:@selector(pollAccess:) userInfo:nil repeats:YES];
    } else if (accessible && self.accessTimer) {
        [self.accessTimer invalidate]; self.accessTimer = nil;
        try_create_event_tap();
    }
}

- (void)toggleEnabled:(id)sender {
    (void)sender;
    s_enabled = !s_enabled;
    [[NSUserDefaults standardUserDefaults] setBool:s_enabled forKey:PREF_ENABLED];
    reset_gesture_state();

    if (s_enabled) {
        apply_hardware_settings();
        apply_key_remap();
        if (s_tap) CGEventTapEnable(s_tap, tp_count() > 0);
    } else {
        if (s_tap) CGEventTapEnable(s_tap, false);
        apply_key_remap();
        for (TPHIDDevice *ctx in s_tpDevices)
            send_config_command(ctx->device, 0x09, 0);
    }
    [self refresh];
    LOG("TrackPointD actions: %s", s_enabled ? "ON" : "PAUSED");
}

- (void)pollAccess:(NSTimer *)t {
    if (AXIsProcessTrusted()) {
        [t invalidate]; self.accessTimer = nil;
        try_create_event_tap();  /* tap 직접 생성 — refresh 경유 시 timer=nil로 조건 미충족 */
        [self refresh];
    }
}

- (void)pollIM:(NSTimer *)t {
    if (input_monitoring_granted()) {
        LOG("Input Monitoring: granted — starting direct device input");
        [t invalidate]; s_imTimer = nil;
        if (!s_hidManager) setup_hid();
        [self refresh];
    }
}

- (BOOL)applicationShouldHandleReopen:(NSApplication *)application hasVisibleWindows:(BOOL)visible {
    (void)application;
    if (!visible) [self openSettings:nil];
    return YES;
}

- (void)openSettings:(id)sender {
    if (!g_settings.window.visible) [g_settings beginWindowsEditing];
    [g_settings syncState];
    /* Switch to regular policy so window comes to front over other apps */
    NSApp.activationPolicy = NSApplicationActivationPolicyRegular;
    NSImage *icon = [[NSBundle mainBundle] imageForResource:@"TrackPointD"];
    if (icon) NSApp.applicationIconImage = icon;
    [NSApp activateIgnoringOtherApps:YES];
    [g_settings showWindow:nil];
    [g_settings.window center];
    [g_settings.window makeKeyAndOrderFront:nil];
    /* Watch for window close to revert to accessory (no Dock icon) */
    [[NSNotificationCenter defaultCenter]
        addObserver:self selector:@selector(settingsWindowClosed:)
        name:NSWindowWillCloseNotification object:g_settings.window];
}

- (void)settingsWindowClosed:(NSNotification *)n {
    [g_settings.permissionGuide close];
    [[NSNotificationCenter defaultCenter] removeObserver:self
        name:NSWindowWillCloseNotification object:g_settings.window];
    NSApp.activationPolicy = NSApplicationActivationPolicyAccessory;
}

@end

static void refresh_ui(void) {
    [g_app refresh];
}

static void set_block_middle(bool on) {
    s_blockMiddle = on;
    [[NSUserDefaults standardUserDefaults] setBool:on forKey:PREF_BLOCK_MIDDLE];
    reset_gesture_state();
    LOG("Block middle click: %s", on ? "ON" : "OFF");
    refresh_ui();
}

/* ══════════════════════════════════════════════════════════════
   hidutil — kernel-level key remap
   ══════════════════════════════════════════════════════════════ */
static void apply_key_remap(void) {
    if (tp_count() == 0) return;

    NSMutableArray<NSString *> *items = [NSMutableArray array];
    if (s_enabled && s_swapEnabled) {
        [items addObject:@"{\"HIDKeyboardModifierMappingSrc\":" HID_LEFT_OPTION
                         ",\"HIDKeyboardModifierMappingDst\":" HID_LEFT_CMD "}"];
        [items addObject:@"{\"HIDKeyboardModifierMappingSrc\":" HID_LEFT_CMD
                         ",\"HIDKeyboardModifierMappingDst\":" HID_LEFT_OPTION "}"];
    }
    if (s_enabled && s_f18Enabled && tp_right_option_remapped()) {
        [items addObject:@"{\"HIDKeyboardModifierMappingSrc\":" HID_RIGHT_OPTION
                         ",\"HIDKeyboardModifierMappingDst\":" HID_F18 "}"];
    }
    NSString *mapping = [NSString stringWithFormat:@"{\"UserKeyMapping\":[%@]}",
                         [items componentsJoinedByString:@","]];

    NSMutableSet<NSNumber *> *products = [NSMutableSet set];
    for (TPHIDDevice *ctx in s_tpDevices)
        [products addObject:@(device_number(ctx->device, CFSTR(kIOHIDProductIDKey)))];

    for (NSNumber *product in products) {
        if (product.intValue == TP_COMPACT_PID) continue; /* keep this keyboard's keys as-is */
        NSString *match = [NSString stringWithFormat:
            @"{\"VendorID\":%d,\"ProductID\":%d}", LENOVO_VID, product.intValue];
        NSTask *task = [NSTask new];
        task.launchPath = @"/usr/bin/hidutil";
        task.arguments = @[@"property", @"--matching", match, @"--set", mapping];
        task.standardOutput = [NSFileHandle fileHandleWithNullDevice];
        task.standardError = [NSFileHandle fileHandleWithNullDevice];
        [task launch];
        [task waitUntilExit];
        LOG("hidutil pid=%04X mappings=%lu: %s", (unsigned int)product.intValue,
            (unsigned long)items.count, task.terminationStatus == 0 ? "ok" : "failed");
    }
}

static void apply_hardware_settings(void) {
    if (!s_enabled) return;
    for (TPHIDDevice *ctx in s_tpDevices) {
        ctx->hardwareSensitivityApplied = send_config_command(ctx->device, 0x02,
                                                               (uint8_t)s_sensitivity);
        send_config_command(ctx->device, 0x05, s_fnLock ? 1 : 0);
        send_config_command(ctx->device, 0x09, s_preferredScroll ? 1 : 0);
    }
    dispatch_async(dispatch_get_main_queue(), ^{ [g_settings syncState]; });
}

static void open_system_settings(NSString *pane) {
    NSString *url = pane.length
        ? [@"x-apple.systempreferences:" stringByAppendingString:pane]
        : @"x-apple.systempreferences:";
    NSURL *settingsURL = [NSURL URLWithString:url];
    if (settingsURL) [[NSWorkspace sharedWorkspace] openURL:settingsURL];
}

static NSURL *validated_http_url(NSString *value) {
    NSURLComponents *components = [NSURLComponents componentsWithString:value ?: @""];
    NSString *scheme = components.scheme.lowercaseString;
    if (!([scheme isEqualToString:@"http"] || [scheme isEqualToString:@"https"]) ||
        components.host.length == 0)
        return nil;
    return components.URL;
}

static void type_text(NSString *text) {
    NSUInteger length = MIN((NSUInteger)1000, text.length);
    if (length == 0 || !AXIsProcessTrusted()) return;
    UniChar *characters = calloc(length, sizeof(UniChar));
    if (!characters) return;
    [text getCharacters:characters range:NSMakeRange(0, length)];
    CGEventRef down = CGEventCreateKeyboardEvent(NULL, 0, true);
    CGEventRef up = CGEventCreateKeyboardEvent(NULL, 0, false);
    if (down && up) {
        CGEventKeyboardSetUnicodeString(down, length, characters);
        CGEventKeyboardSetUnicodeString(up, length, characters);
        CGEventPost(kCGSessionEventTap, down);
        CGEventPost(kCGSessionEventTap, up);
    }
    if (down) CFRelease(down);
    if (up) CFRelease(up);
    free(characters);
}

static void run_f12_action(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        switch (s_f12Mode) {
            case TPF12OpenFiles:
                for (NSString *path in s_f12Files) {
                    if ([[NSFileManager defaultManager] fileExistsAtPath:path])
                        [[NSWorkspace sharedWorkspace] openURL:[NSURL fileURLWithPath:path]];
                }
                break;
            case TPF12OpenURL: {
                NSURL *targetURL = validated_http_url(s_f12URL);
                if (targetURL) {
                    [[NSWorkspace sharedWorkspace] openURL:targetURL];
                } else {
                    NSBeep();
                    LOG("F12 URL rejected: only http/https is allowed");
                }
                break;
            }
            case TPF12TypeText:
                type_text(s_f12Text ?: @"");
                break;
            case TPF12Disabled:
                break;
        }
    });
}

static bool toggle_default_input_mute(void) {
    AudioObjectPropertyAddress defaultInput = {
        kAudioHardwarePropertyDefaultInputDevice,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    AudioDeviceID device = kAudioObjectUnknown;
    UInt32 size = sizeof(device);
    OSStatus status = AudioObjectGetPropertyData(kAudioObjectSystemObject,
        &defaultInput, 0, NULL, &size, &device);
    if (status != noErr || device == kAudioObjectUnknown) {
        LOG("default input lookup failed: %d", (int)status);
        return false;
    }

    AudioObjectPropertyAddress mute = {
        kAudioDevicePropertyMute,
        kAudioDevicePropertyScopeInput,
        kAudioObjectPropertyElementMain
    };
    Boolean settable = false;
    if (!AudioObjectHasProperty(device, &mute) ||
        AudioObjectIsPropertySettable(device, &mute, &settable) != noErr ||
        !settable) {
        LOG("default input device has no writable mute control");
        return false;
    }

    UInt32 muted = 0;
    size = sizeof(muted);
    status = AudioObjectGetPropertyData(device, &mute, 0, NULL, &size, &muted);
    if (status != noErr) {
        LOG("input mute read failed: %d", (int)status);
        return false;
    }
    muted = muted ? 0 : 1;
    status = AudioObjectSetPropertyData(device, &mute, 0, NULL,
                                        sizeof(muted), &muted);
    LOG("default input mute -> %s: %d", muted ? "ON" : "OFF", (int)status);
    return status == noErr;
}

static void show_notification_center(void) {
    if (!AXIsProcessTrusted()) return;
    const CGKeyCode nKey = 45;
    CGEventRef down = CGEventCreateKeyboardEvent(NULL, nKey, true);
    CGEventRef up = CGEventCreateKeyboardEvent(NULL, nKey, false);
    if (down && up) {
        CGEventSetFlags(down, kCGEventFlagMaskSecondaryFn);
        CGEventSetFlags(up, kCGEventFlagMaskSecondaryFn);
        CGEventPost(kCGSessionEventTap, down);
        CGEventPost(kCGSessionEventTap, up);
    }
    if (down) CFRelease(down);
    if (up) CFRelease(up);
}

static void handle_hotkey(uint16_t usage) {
    LOG("hotkey usage=0x%02X", usage);
    switch (usage) {
        case 0xB5: /* Fn-Esc */
            s_fnLock = !s_fnLock;
            [[NSUserDefaults standardUserDefaults] setBool:s_fnLock forKey:PREF_FN_LOCK];
            apply_hardware_settings();
            break;
        case 0xB6: /* Fn-F10 */
            dispatch_async(dispatch_get_main_queue(), ^{ open_system_settings(@"com.apple.BluetoothSettings"); });
            break;
        case 0xB7: /* Fn-F11 */
            dispatch_async(dispatch_get_main_queue(), ^{ [g_app openSettings:nil]; });
            break;
        case 0xB8: /* Fn-F12 */
            run_f12_action();
            break;
        case 0xB9: { /* Fn-PrtSc */
            dispatch_async(dispatch_get_main_queue(), ^{
                NSTask *task = [NSTask new];
                task.launchPath = @"/usr/sbin/screencapture";
                task.arguments = @[@"-i"];
                [task launch];
            });
            break;
        }
        case 0xBB: /* Fn-F4: microphone mute */
            dispatch_async(dispatch_get_main_queue(), ^{
                if (!toggle_default_input_mute()) NSBeep();
            });
            break;
        case 0xBC: /* Fn-F9 */
            dispatch_async(dispatch_get_main_queue(), ^{ open_system_settings(@""); });
            break;
        case 0xC1: /* Fn-F8: Windows Action Center */
            dispatch_async(dispatch_get_main_queue(), ^{ show_notification_center(); });
            break;
        default:
            break; /* macOS already handles standard media/brightness usages. */
    }
}

static void post_middle_click(CGPoint point) {
    if (s_blockMiddle) return; /* "Block Middle Click" option */
    uint64_t now = mach_absolute_time();
    if (elapsed_ns(now, s_lastMiddleClickTime) < 100000000ULL) return;
    s_lastMiddleClickTime = now;
    CGEventRef down = CGEventCreateMouseEvent(NULL, kCGEventOtherMouseDown,
                                               point, kCGMouseButtonCenter);
    CGEventRef up = CGEventCreateMouseEvent(NULL, kCGEventOtherMouseUp,
                                             point, kCGMouseButtonCenter);
    if (down && up) {
        /* Session-level injection is downstream of our HID tap: no recursion. */
        CGEventPost(kCGSessionEventTap, down);
        CGEventPost(kCGSessionEventTap, up);
    }
    if (down) CFRelease(down);
    if (up) CFRelease(up);
}

static void reset_gesture_state(void) {
    /* Outside the tap the event flags are unknown; keep only physically held modifiers. */
    if (s_roActive)
        release_right_option(NULL, CGEventSourceFlagsState(kCGEventSourceStateHIDSystemState) &
                                   TP_SHORTCUT_FLAGS);
    for (TPHIDDevice *ctx in s_tpDevices) {
        ctx->nativeMiddleDown = false;
        ctx->nativeScrolled = false;
        ctx->rawMiddleDown = false;
        stop_wheel_timer(ctx);
    }
}

typedef struct {
    bool fromTrackPoint;
    bool hardwareSensitivityRecent;
    bool nativeMiddleActive;
    bool nativeMiddleManaged;
} TPOrigin;

static uint64_t elapsed_ns(uint64_t now, uint64_t then) {
    static mach_timebase_info_data_t timebase;
    if (timebase.denom == 0) mach_timebase_info(&timebase);
    if (then == 0 || now < then) return UINT64_MAX;
    return (now - then) * timebase.numer / timebase.denom;
}

static TPOrigin poll_trackpoint_origin(void) {
    TPOrigin origin = {0};
    uint64_t now = mach_absolute_time();
    for (TPHIDDevice *ctx in s_tpDevices) {
        if (ctx->inputConfirmed &&
            elapsed_ns(now, ctx->lastPointerTime) < TP_RECENCY_NS) {
            origin.fromTrackPoint = true;
            origin.hardwareSensitivityRecent |= ctx->hardwareSensitivityApplied;
        }
        if (ctx->nativeMiddleDown) origin.nativeMiddleActive = true;
        if (ctx->nativeMiddleDown ||
            elapsed_ns(now, ctx->lastNativeMiddleTime) < TP_RECENCY_NS)
            origin.nativeMiddleManaged = true;
    }
    return origin;
}

static CGPoint clamp_to_active_display(CGPoint point) {
    CGDirectDisplayID displays[16];
    uint32_t count = 0;
    if (CGGetActiveDisplayList(16, displays, &count) != kCGErrorSuccess || count == 0)
        return point;

    CGPoint nearest = point;
    double bestDistance = DBL_MAX;
    for (uint32_t i = 0; i < count; i++) {
        CGRect bounds = CGDisplayBounds(displays[i]);
        if (CGRectContainsPoint(bounds, point)) return point;
        CGPoint candidate = {
            MAX(CGRectGetMinX(bounds), MIN(CGRectGetMaxX(bounds) - 1, point.x)),
            MAX(CGRectGetMinY(bounds), MIN(CGRectGetMaxY(bounds) - 1, point.y)),
        };
        double dx = candidate.x - point.x, dy = candidate.y - point.y;
        double distance = dx * dx + dy * dy;
        if (distance < bestDistance) {
            bestDistance = distance;
            nearest = candidate;
        }
    }
    return nearest;
}

/* A sender must be the matched HID device itself or its descendant, never
 * merely a device with the same VID/PID or a neighbour on the same USB hub. */
static TPHIDDevice *sender_device(uint64_t sender, int productID) {
    if (!sender) return nil;
    io_registry_entry_t entry=IOServiceGetMatchingService(kIOMainPortDefault,
        IORegistryEntryIDMatching(sender));
    TPHIDDevice *found=nil;
    for (int depth=0; entry && depth<16; depth++) {
        uint64_t registryID=0;
        if (IORegistryEntryGetRegistryEntryID(entry,&registryID)!=KERN_SUCCESS) break;
        for (TPHIDDevice *ctx in s_tpDevices) {
            if (!ctx->device || device_number(ctx->device,CFSTR(kIOHIDVendorIDKey))!=LENOVO_VID ||
                device_number(ctx->device,CFSTR(kIOHIDProductIDKey))!=productID) continue;
            uint64_t deviceID=0;
            io_service_t service=IOHIDDeviceGetService(ctx->device);
            if (service && IORegistryEntryGetRegistryEntryID(service,&deviceID)==KERN_SUCCESS &&
                deviceID && deviceID==registryID) { found=ctx; break; }
        }
        if (found) break;
        io_registry_entry_t parent=0;
        if (IORegistryEntryGetParentEntry(entry,kIOServicePlane,&parent)!=KERN_SUCCESS) break;
        IOObjectRelease(entry); entry=parent;
    }
    if (entry) IOObjectRelease(entry);
    return found;
}

static TPHIDDevice *ble_wheel_device(uint64_t sender) {
    return sender_device(sender, TP_BLE_PID);
}

/* Only F18 produced by a remapped Keyboard II (USB or BLE) is converted; F18 from
 * any other keyboard, or an unknown sender, passes through unchanged. */
static bool tp_f18_from_keyboard(CGEventRef event) {
    if (!s_copyHIDWheel || !s_HIDWheelSender) return false;
    CFTypeRef hid = s_copyHIDWheel(event);
    if (!hid) return false;
    uint64_t sender = s_HIDWheelSender(hid);
    CFRelease(hid);
    return sender_device(sender, TP_USB_PID) || sender_device(sender, TP_BLE_PID);
}

/* Inside the tap, post downstream of it; outside (cleanup), use the session tap. */
static void tp_post_key(CGEventTapProxy proxy, CGKeyCode key, bool down, CGEventFlags flags) {
    CGEventRef synthetic = CGEventCreateKeyboardEvent(NULL, key, down);
    if (!synthetic) return;
    if (tp_is_modifier_key(key)) CGEventSetType(synthetic, kCGEventFlagsChanged);
    CGEventSetFlags(synthetic, flags);
    if (proxy) CGEventTapPostEvent(proxy, synthetic);
    else CGEventPost(kCGSessionEventTap, synthetic);
    CFRelease(synthetic);
}

static const struct { CGEventFlags mask; CGKeyCode key; } s_shortcutModifiers[] = {
    {kCGEventFlagMaskControl, 59}, {kCGEventFlagMaskAlternate, 58},
    {kCGEventFlagMaskShift, 56}, {kCGEventFlagMaskCommand, 55},
};

/* Release whatever a converted press synthesized. Also used when the press can
 * no longer end normally (tap timeout, pause, disconnect, feature turned off). */
static void release_right_option(CGEventTapProxy proxy, CGEventFlags base) {
    if (!s_roActive) return;
    s_roActive = false;
    if (tp_is_modifier_key(s_roActiveKey)) {
        tp_post_key(proxy, s_roActiveKey, false, base);
        return;
    }
    CGEventFlags current = base;
    for (size_t i = 0; i < sizeof s_shortcutModifiers / sizeof *s_shortcutModifiers; i++)
        if (s_roActiveMods & s_shortcutModifiers[i].mask)
            current |= s_shortcutModifiers[i].mask | tp_modifier_side_flag(s_shortcutModifiers[i].key);
    tp_post_key(proxy, s_roActiveKey, false, current);
    for (size_t i = sizeof s_shortcutModifiers / sizeof *s_shortcutModifiers; i-- > 0;) {
        if (!(s_roActiveMods & s_shortcutModifiers[i].mask)) continue;
        current &= ~(s_shortcutModifiers[i].mask | tp_modifier_side_flag(s_shortcutModifiers[i].key));
        tp_post_key(proxy, s_shortcutModifiers[i].key, false, current);
    }
    s_roActiveMods = 0;
}

/* Replace the keyboard's F18 with the shortcut for the frontmost app. The press
 * keeps its target until release so a focus change cannot strand a modifier.
 * The sender is checked first: F18 from any other keyboard is never touched. */
static CGEventRef remap_right_option(CGEventTapProxy proxy, CGEventType type, CGEventRef event) {
    if (type == kCGEventFlagsChanged) {
        if (s_roActive && tp_is_modifier_key(s_roActiveKey) &&
            CGEventGetIntegerValueField(event, kCGKeyboardEventKeycode) != s_roActiveKey)
            CGEventSetFlags(event, CGEventGetFlags(event) |
                tp_modifier_key_flag(s_roActiveKey) | tp_modifier_side_flag(s_roActiveKey));
        return event;
    }
    if (type != kCGEventKeyDown && type != kCGEventKeyUp) return event;
    if (CGEventGetIntegerValueField(event, kCGKeyboardEventKeycode) != TP_KEY_F18 ||
        !tp_f18_from_keyboard(event)) {
        /* A synthesized modifier is not in the HID state: add it to keys typed
         * while it is held so chords (⌥E, AltGr-style input) keep working. */
        if (s_roActive && tp_is_modifier_key(s_roActiveKey))
            CGEventSetFlags(event, CGEventGetFlags(event) |
                tp_modifier_key_flag(s_roActiveKey) | tp_modifier_side_flag(s_roActiveKey));
        return event;
    }
    /* F-keys carry the Fn flag; it must not leak into the synthesized shortcut. */
    CGEventFlags base = CGEventGetFlags(event) & ~kCGEventFlagMaskSecondaryFn;
    if (type == kCGEventKeyUp) {
        if (!s_roActive) return event;
        release_right_option(proxy, base);
        return NULL;
    }
    if (CGEventGetIntegerValueField(event, kCGKeyboardEventAutorepeat))
        return s_roActive ? NULL : event; /* never start a press from a repeat */
    release_right_option(proxy, base);   /* a missed key-up must not stack presses */
    if (!s_f18Enabled || s_roRecording) return event;
    NSDictionary *shortcut = tp_shortcut_for_app(
        [NSWorkspace sharedWorkspace].frontmostApplication.bundleIdentifier);
    CGKeyCode key = [shortcut[@"key"] unsignedShortValue];
    CGEventFlags flags = [shortcut[@"flags"] unsignedLongLongValue];
    if (key == TP_KEY_F18 && !flags) return event;
    s_roActive = true; s_roActiveKey = key; s_roActiveMods = 0;
    if (tp_is_modifier_key(key)) {
        tp_post_key(proxy, key, true,
            base | tp_modifier_key_flag(key) | tp_modifier_side_flag(key));
        return NULL;
    }
    CGEventFlags current = base;
    for (size_t i = 0; i < sizeof s_shortcutModifiers / sizeof *s_shortcutModifiers; i++) {
        CGEventFlags mask = s_shortcutModifiers[i].mask;
        if (!(flags & mask) || (base & mask)) continue;
        s_roActiveMods |= mask;
        current |= mask | tp_modifier_side_flag(s_shortcutModifiers[i].key);
        tp_post_key(proxy, s_shortcutModifiers[i].key, true, current);
    }
    tp_post_key(proxy, key, true, current);
    return NULL;
}

static CGEventRef replace_ble_wheel(CGEventRef event) {
    if (!s_preferredScroll || !s_copyHIDWheel || !s_HIDWheelSender || !s_HIDWheelValue) return event;
    CFTypeRef hid=s_copyHIDWheel(event);
    if (!hid) return event;
    TPHIDDevice *ctx=ble_wheel_device(s_HIDWheelSender(hid));
    /* Scroll event type 6, fields X=0 and Y=1. The root HID event retains
     * firmware deltas before Quartz acceleration/natural-direction changes. */
    double x=s_HIDWheelValue(hid,(6u<<16)), y=s_HIDWheelValue(hid,(6u<<16)|1);
    CFRelease(hid);
    if (!ctx || x!=0 || !isfinite(y) || y==0 || y < -128 || y > 127 || trunc(y)!=y) return event;
    uint8_t raw=(uint8_t)(int8_t)y;
    if (!tp_wheel_units(raw)) return event;
    tp_wheel_feed(&ctx->wheelBatch,0,raw);
    start_wheel_timer(ctx);
    ctx->nativeScrolled=true;
    return NULL; /* Replace, never add to, the native event from this device. */
}

/* ══════════════════════════════════════════════════════════════
   Unified CGEventTap at kCGHIDEventTap
   Handles: native middle filtering, software sensitivity fallback and
   the Right Option shortcut
   ══════════════════════════════════════════════════════════════ */
static CGEventRef unified_callback(CGEventTapProxy proxy, CGEventType type,
                                    CGEventRef event, void *refcon) {
    (void)refcon;

    if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
        reset_gesture_state();
        if (s_tap && s_enabled && tp_count() > 0) CGEventTapEnable(s_tap, true);
        LOG("event tap recovered after %s",
            type == kCGEventTapDisabledByTimeout ? "timeout" : "user disable");
        return event;
    }

    if (!s_enabled) return event;

    if (type == kCGEventKeyDown || type == kCGEventKeyUp || type == kCGEventFlagsChanged)
        return remap_right_option(proxy, type, event);
    if (type == kCGEventScrollWheel) return replace_ble_wheel(event);

    /* Consume clicks only after the scrolling state machine has seen the button. */
    bool blockMiddle = s_blockMiddle && tp_count() > 0 &&
        (type == kCGEventOtherMouseDown || type == kCGEventOtherMouseUp ||
         type == kCGEventOtherMouseDragged) &&
        CGEventGetIntegerValueField(event, kCGMouseEventButtonNumber) == 2;

    bool isMove = type == kCGEventMouseMoved || type == kCGEventLeftMouseDragged ||
                  type == kCGEventRightMouseDragged || type == kCGEventOtherMouseDragged;
    bool isOtherButton = type == kCGEventOtherMouseDown || type == kCGEventOtherMouseUp;
    TPOrigin origin = (isMove || isOtherButton)
        ? poll_trackpoint_origin() : (TPOrigin){0};

    if (isOtherButton && s_preferredScroll && tp_count()>0 &&
        CGEventGetIntegerValueField(event,kCGMouseEventButtonNumber)==2 && origin.nativeMiddleManaged)
        return NULL;
    if (blockMiddle) return NULL;
    if (!isMove || tp_count()==0) return event;

    if (origin.nativeMiddleActive && origin.fromTrackPoint) return NULL;

    if (!origin.fromTrackPoint) return event;

    double dx = CGEventGetDoubleValueField(event, kCGMouseEventDeltaX);
    double dy = CGEventGetDoubleValueField(event, kCGMouseEventDeltaY);
    if (dx == 0.0 && dy == 0.0) return event;

    CGPoint newPosition = CGEventGetLocation(event);
    if (!origin.hardwareSensitivityRecent) {
        double factor = sensitivity_factor();
        double scaledX = dx * factor, scaledY = dy * factor;
        newPosition.x += scaledX - dx;
        newPosition.y += scaledY - dy;
        newPosition = clamp_to_active_display(newPosition);
        CGEventSetLocation(event, newPosition);
        CGEventSetDoubleValueField(event, kCGMouseEventDeltaX, scaledX);
        CGEventSetDoubleValueField(event, kCGMouseEventDeltaY, scaledY);
    }

    return event;
}

static void set_tap_enabled(bool enabled) {
    if (s_tap) CGEventTapEnable(s_tap, enabled && s_enabled);
    if (!enabled) reset_gesture_state();
    LOG("ThinkPad %s — tap %s", enabled ? "connected" : "disconnected",
        enabled && s_enabled ? "ON" : "OFF");
    if (enabled) apply_key_remap();
    dispatch_async(dispatch_get_main_queue(), ^{ [g_app refresh]; });
}

static void try_create_event_tap(void) {
    load_wheel_source_api();
    if (s_tap) return;

    CGEventMask mask =
        CGEventMaskBit(kCGEventOtherMouseDown)    |
        CGEventMaskBit(kCGEventOtherMouseUp)      |
        CGEventMaskBit(kCGEventScrollWheel)       |
        CGEventMaskBit(kCGEventMouseMoved)        |
        CGEventMaskBit(kCGEventLeftMouseDragged)  |
        CGEventMaskBit(kCGEventRightMouseDragged) |
        CGEventMaskBit(kCGEventOtherMouseDragged) |
        CGEventMaskBit(kCGEventKeyDown)           |
        CGEventMaskBit(kCGEventKeyUp)             |
        CGEventMaskBit(kCGEventFlagsChanged);

    s_tap = CGEventTapCreate(kCGHIDEventTap, kCGHeadInsertEventTap,
                              kCGEventTapOptionDefault, mask,
                              unified_callback, NULL);
    if (!s_tap) {
        LOG("unified tap failed — accessibility permission required");
        return;
    }
    s_tapSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, s_tap, 0);
    if (!s_tapSource) {
        CFRelease(s_tap); s_tap = NULL;
        LOG("event tap run-loop source creation failed");
        return;
    }
    CFRunLoopAddSource(CFRunLoopGetMain(), s_tapSource, kCFRunLoopCommonModes);
    CGEventTapEnable(s_tap, s_enabled && tp_count() > 0);
    LOG("unified tap created (kCGHIDEventTap) — %s",
        s_enabled && tp_count() > 0 ? "ON" : "waiting or paused");
    dispatch_async(dispatch_get_main_queue(), ^{ [g_app refresh]; });
}

/* ══════════════════════════════════════════════════════════════
   IOHIDManager — ThinkPad connection detection
   ══════════════════════════════════════════════════════════════ */

static void hid_added(void *ctx, IOReturn r, void *sender, IOHIDDeviceRef dev) {
    (void)ctx; (void)r; (void)sender;
    if (!is_trackpoint_keyboard_ii(dev)) return;
    for (TPHIDDevice *existing in s_tpDevices)
        if (existing->device == dev) return;

    TPHIDDevice *deviceContext = [[TPHIDDevice alloc] initWithDevice:dev];
    [s_tpDevices addObject:deviceContext];
    apply_hardware_settings();
    LOG("TrackPoint Keyboard II connected pid=%04X",
        (unsigned int)device_number(dev, CFSTR(kIOHIDProductIDKey)));
    set_tap_enabled(true);
}

static void hid_removed(void *ctx, IOReturn r, void *sender, IOHIDDeviceRef dev) {
    (void)ctx; (void)r; (void)sender;
    NSUInteger index = [s_tpDevices indexOfObjectPassingTest:
        ^BOOL(TPHIDDevice *candidate, NSUInteger idx, BOOL *stop) {
            (void)idx; (void)stop;
            return candidate->device == dev;
    }];
    if (index == NSNotFound) return;
    stop_wheel_timer(s_tpDevices[index]);
    [s_tpDevices removeObjectAtIndex:index];
    reset_gesture_state();
    if (tp_count() > 0) apply_hardware_settings();
    set_tap_enabled(tp_count() > 0);
    LOG("TrackPoint Keyboard II disconnected");
}

static void setup_hid(void) {
    s_tpDevices = [NSMutableArray array];
    s_hidManager = IOHIDManagerCreate(kCFAllocatorDefault, kIOHIDOptionsTypeNone);
    NSArray *matches = @[
        @{@kIOHIDVendorIDKey: @(LENOVO_VID), @kIOHIDProductIDKey: @(TP_USB_PID)},
        @{@kIOHIDVendorIDKey: @(LENOVO_VID), @kIOHIDProductIDKey: @(TP_BLE_PID)},
        @{@kIOHIDVendorIDKey: @(LENOVO_VID), @kIOHIDProductIDKey: @(TP_COMPACT_PID)},
    ];
    IOHIDManagerSetDeviceMatchingMultiple(s_hidManager, (__bridge CFArrayRef)matches);
    NSArray *inputMatches = @[
        @{@kIOHIDElementUsagePageKey: @(kHIDPage_GenericDesktop),
          @kIOHIDElementUsageKey: @(kHIDUsage_GD_X)},
        @{@kIOHIDElementUsagePageKey: @(kHIDPage_GenericDesktop),
          @kIOHIDElementUsageKey: @(kHIDUsage_GD_Y)},
        @{@kIOHIDElementUsagePageKey: @(kHIDPage_Button)},
        @{@kIOHIDElementUsagePageKey: @0xFFA0,
          @kIOHIDElementUsageKey: @0xFB},
    ];
    IOHIDManagerSetInputValueMatchingMultiple(s_hidManager,
                                               (__bridge CFArrayRef)inputMatches);
    IOHIDManagerRegisterDeviceMatchingCallback(s_hidManager, hid_added, NULL);
    IOHIDManagerRegisterDeviceRemovalCallback(s_hidManager, hid_removed, NULL);
    IOHIDManagerRegisterInputReportCallback(s_hidManager, hid_report, NULL);
    IOHIDManagerRegisterInputValueCallback(s_hidManager, hid_value, NULL);
    IOHIDManagerScheduleWithRunLoop(s_hidManager, CFRunLoopGetMain(),
                                     kCFRunLoopCommonModes);
    IOReturn result = IOHIDManagerOpen(s_hidManager, kIOHIDOptionsTypeNone);
    LOG("HID manager direct callbacks: 0x%08X", (unsigned int)result);
}

/* ══════════════════════════════════════════════════════════════
   main
   ══════════════════════════════════════════════════════════════ */
static int run_self_test(void) {
    TPReportSpec spec;
    uint8_t report[8];
    CFIndex length = 0;

    assert(build_config_report(TP_USB_PID, 0x02, 5, &spec, report, &length));
    assert(spec.type == kIOHIDReportTypeFeature && spec.reportID == 0x13);
    assert(length == 8 && report[0] == 0x13 && report[1] == 0x02 && report[2] == 5);
    for (CFIndex i = 3; i < length; i++) assert(report[i] == 0);

    assert(build_config_report(TP_BLE_PID, 0x09, 1, &spec, report, &length));
    assert(spec.type == kIOHIDReportTypeOutput && spec.reportID == 0x18);
    assert(length == 3 && report[0] == 0x18 && report[1] == 0x09 && report[2] == 1);
    assert(!build_config_report(0x1234, 0x02, 5, &spec, report, &length));

    int8_t horizontal = 0, vertical = 0;
    uint8_t wheelWithID[] = {0x16, 0xFE, 0x03};
    assert(decode_wheel_report(0x16, wheelWithID, 3, &horizontal, &vertical));
    assert(horizontal == -2 && vertical == 3);
    uint8_t usbWheel[] = {0x16, 0x7F, 0x80};
    assert(decode_wheel_report(0x16, usbWheel, 3, &horizontal, &vertical));
    assert(horizontal == 127 && vertical == -128);
    uint8_t wheelWithoutID[] = {0x16, 0xFF};
    assert(!decode_wheel_report(0x16, wheelWithoutID, 2, &horizontal, &vertical));
    uint8_t wheelWrongID[] = {0x22, 0x01, 0x02};
    assert(!decode_wheel_report(0x22, wheelWrongID, 3, &horizontal, &vertical));
    uint8_t wheelShort[] = {0x16, 0x01};
    assert(!decode_wheel_report(0x16, wheelShort, 2, &horizontal, &vertical));

    uint16_t hotkey = 0;
    uint8_t usbHotkey[] = {0x05, 0xB8};
    assert(decode_hotkey_report(TP_USB_PID, 0x05, usbHotkey, 2, &hotkey));
    assert(hotkey == 0xB8);
    uint8_t bleHotkey[] = {0x05, 0xB8, 0x00};
    assert(decode_hotkey_report(TP_BLE_PID, 0x05, bleHotkey, 3, &hotkey));
    assert(hotkey == 0xB8);
    assert(!decode_hotkey_report(TP_USB_PID, 0x05, bleHotkey, 3, &hotkey));
    assert(!decode_hotkey_report(TP_BLE_PID, 0x05, usbHotkey, 2, &hotkey));
    assert(!decode_hotkey_report(0x1234, 0x05, usbHotkey, 2, &hotkey));

    bool middleDown = false;
    uint8_t middleWithID[] = {0x15, 0x00, 0x04, 0, 0, 0, 0, 0, 0};
    assert(decode_middle_report(0x15, middleWithID, 9, &middleDown) && middleDown);
    uint8_t middleUp[] = {0x15, 0, 0, 0, 0, 0, 0, 0, 0};
    assert(decode_middle_report(0x15, middleUp, 9, &middleDown) && !middleDown);
    uint8_t notMiddle[] = {0x15, 0x05, 0, 0, 0, 0, 0, 0, 0};
    assert(decode_middle_report(0x15, notMiddle, 9, &middleDown) && !middleDown);
    uint8_t middleWithoutID[] = {0, 0x04, 0, 0, 0, 0, 0, 0};
    assert(!decode_middle_report(0x15, middleWithoutID, 8, &middleDown));



    /* Mixed models: only recent hardware-adjusted movement suppresses fallback. */
    s_tpDevices = [NSMutableArray array];
    TPHIDDevice *softwareDevice = [TPHIDDevice new];
    TPHIDDevice *hardwareDevice = [TPHIDDevice new];
    softwareDevice->inputConfirmed = hardwareDevice->inputConfirmed = true;
    hardwareDevice->hardwareSensitivityApplied = true;
    [s_tpDevices addObjectsFromArray:@[softwareDevice, hardwareDevice]];
    softwareDevice->lastPointerTime = mach_absolute_time();
    TPOrigin origin = poll_trackpoint_origin();
    assert(origin.fromTrackPoint && !origin.hardwareSensitivityRecent);
    hardwareDevice->lastPointerTime = mach_absolute_time();
    origin = poll_trackpoint_origin();
    assert(origin.fromTrackPoint && origin.hardwareSensitivityRecent);
    softwareDevice->lastPointerTime = 0;
    origin = poll_trackpoint_origin();
    assert(origin.fromTrackPoint && origin.hardwareSensitivityRecent);
    hardwareDevice->lastPointerTime = 0;
    origin = poll_trackpoint_origin();
    assert(!origin.fromTrackPoint && !origin.hardwareSensitivityRecent);
    s_tpDevices = nil;
    assert(!build_config_report(TP_COMPACT_PID, 0x02, 5, &spec, report, &length));
    assert(!decode_hotkey_report(TP_COMPACT_PID, 0x05, bleHotkey, 3, &hotkey));

    puts("trackpointd self-test: ok");
    return 0;
}

static void load_preferences(void) {
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    [ud registerDefaults:@{
        @"NSInitialToolTipDelay": @200, /* ms; e.g. the Use F18 ⓘ answers quickly */
        PREF_SENSITIVITY: @(TP_SENSITIVITY_DEFAULT),
        PREF_F18: @YES,
        PREF_SWAP: @YES,
        PREF_SCROLL: @YES,
        PREF_FN_LOCK: @NO,
        PREF_F12_MODE: @(TPF12OpenURL),
        PREF_F12_URL: @"https://support.lenovo.com/accessories/trackpoint_keyboard",
        PREF_F12_TEXT: @"",
        PREF_F12_FILES: @[],
        PREF_ENABLED: @YES,
        PREF_BLOCK_MIDDLE: @NO,
        PREF_RO_SHORTCUT: tp_default_shortcut(),
        PREF_RO_APPS: @[],
    }];
    s_enabled = [ud boolForKey:PREF_ENABLED];
    s_blockMiddle = [ud boolForKey:PREF_BLOCK_MIDDLE];
    s_sensitivity = (int)MAX(1, MIN(9, [ud integerForKey:PREF_SENSITIVITY]));
    s_f18Enabled = [ud boolForKey:PREF_F18];
    s_swapEnabled = [ud boolForKey:PREF_SWAP];
    s_roShortcut = tp_valid_shortcut([ud objectForKey:PREF_RO_SHORTCUT]) ?: tp_default_shortcut();
    s_roApps = tp_valid_app_shortcuts([ud objectForKey:PREF_RO_APPS]);
    s_preferredScroll = [ud boolForKey:PREF_SCROLL];
    s_fnLock = [ud boolForKey:PREF_FN_LOCK];
    s_f12Mode = (TPF12Mode)MAX(TPF12Disabled,
        MIN(TPF12TypeText, [ud integerForKey:PREF_F12_MODE]));
    if ([[ud objectForKey:PREF_F12_URL] isKindOfClass:NSString.class])
        s_f12URL = [ud stringForKey:PREF_F12_URL];
    if ([[ud objectForKey:PREF_F12_TEXT] isKindOfClass:NSString.class])
        s_f12Text = [ud stringForKey:PREF_F12_TEXT];
    NSArray *storedFiles = [ud arrayForKey:PREF_F12_FILES];
    if (storedFiles) {
        NSMutableArray<NSString *> *validFiles = [NSMutableArray array];
        for (id path in storedFiles)
            if ([path isKindOfClass:NSString.class] && validFiles.count < 4)
                [validFiles addObject:path];
        s_f12Files = [validFiles copy];
    }
}

int main(int argc, const char *argv[]) {
    if (argc == 2 && strcmp(argv[1], "--version") == 0) {
        puts(TRACKPOINTD_VERSION);
        return 0;
    }
    if (argc == 2 && strcmp(argv[1], "--self-test") == 0) return run_self_test();
    freopen("/tmp/trackpointd.log", "a", stderr);
    setvbuf(stderr, NULL, _IONBF, 0);

    @autoreleasepool {
        load_preferences();

        LOG("prefs: enabled=%s sensitivity=%d preferred=%s fnLock=%s rightOption=%s apps=%lu swap=%s",
            s_enabled ? "on" : "paused", s_sensitivity,
            s_preferredScroll ? "on" : "off",
            s_fnLock ? "on" : "off",
            s_f18Enabled ? [s_roShortcut[@"label"] UTF8String] : "off",
            (unsigned long)s_roApps.count, s_swapEnabled ? "on" : "off");

        NSApplication *app = [NSApplication sharedApplication];
        app.activationPolicy = NSApplicationActivationPolicyAccessory;
        AppDelegate *delegate = [AppDelegate new];
        app.delegate = delegate;
        [app run];
    }
    return 0;
}
