#import "CodecastBT.h"
#import <CoreBluetooth/CoreBluetooth.h>
#import <CoreAudio/CoreAudio.h>
#import <IOBluetooth/IOBluetooth.h>
#include <poll.h>
#include <signal.h>
#include <spawn.h>
#include <sys/socket.h>
#include <sys/wait.h>
#include <unistd.h>

extern char **environ;

#pragma mark - Private interfaces

@interface IOBluetoothDevice (CodecastPrivate)
- (id)classicPeer;
- (void)setHighPriority:(BOOL)on;
@end
@interface CodecastPeerShim : NSObject
- (void)setConnectL2CAPCallback:(void (^)(CBL2CAPChannel *channel, long code))callback;
- (void)openL2CAPChannel:(uint16_t)psm;
- (void)closeL2CAPChannel:(uint16_t)psm;
- (void)setConnectRFCOMMCallback:(void (^)(id channel, long code))callback;
- (void)openRFCOMMChannel:(uint8_t)channel;
- (void)closeRFCOMMChannel:(uint8_t)channel;
@end
@interface CBL2CAPChannel (CodecastPrivate)
- (int)socketFD;
- (unsigned short)outgoingMTU;
@end

BOOL CCPrivateAPIAvailable(void) {
    Class peer = NSClassFromString(@"CBClassicPeer"), ch = NSClassFromString(@"CBL2CAPChannel");
    return [IOBluetoothDevice instancesRespondToSelector:@selector(classicPeer)] && peer && ch &&
        [peer instancesRespondToSelector:@selector(setConnectL2CAPCallback:)] &&
        [peer instancesRespondToSelector:@selector(openL2CAPChannel:)] &&
        [peer instancesRespondToSelector:@selector(closeL2CAPChannel:)] &&
        [ch instancesRespondToSelector:@selector(socketFD)] && [ch instancesRespondToSelector:@selector(outgoingMTU)];
}

#pragma mark - Devices

@implementation CodecastDevice
- (instancetype)initWith:(IOBluetoothDevice *)d {
    if ((self = [super init])) {
        _address = d.addressString ?: @"";
        _name = d.name ?: _address;
        _connected = d.isConnected;
    }
    return self;
}
@end

NSArray<CodecastDevice *> *CCPairedAudioDevices(void) {
    NSMutableArray *out = [NSMutableArray array];
    for (IOBluetoothDevice *d in [IOBluetoothDevice pairedDevices] ?: @[])
        if (d.deviceClassMajor == kBluetoothDeviceClassMajorAudio) [out addObject:[[CodecastDevice alloc] initWith:d]];
    return out;
}

#pragma mark - Helper side

typedef struct { int32_t code; uint16_t mtu; } Reply;

@interface CodecastWaiter : NSObject
@property (nonatomic) BOOL done;
@property (nonatomic) int status;
@end
@implementation CodecastWaiter
- (void)connectionComplete:(IOBluetoothDevice *)device status:(IOReturn)status { self.status = status; self.done = YES; }
- (void)sdpQueryComplete:(IOBluetoothDevice *)device status:(IOReturn)status { self.status = status; self.done = YES; }
@end

static BOOL Spin(NSDate *deadline, BOOL (^until)(void)) {
    while (!until()) {
        if (deadline.timeIntervalSinceNow <= 0) return NO;
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.02, true);
    }
    return YES;
}

static BOOL gByHand;       // a verb ending in "-test", started from a terminal

static BOOL ParentGone(void) {
    if (gByHand) return NO;
    struct pollfd p = { .fd = 3, .events = POLLIN };
    char c;
    return poll(&p, 1, 0) > 0 && ((p.revents & (POLLHUP | POLLERR)) || recv(3, &c, 1, MSG_PEEK | MSG_DONTWAIT) == 0);
}

static BOOL Connect(IOBluetoothDevice *dev, NSDate *deadline) {
    if (dev.isConnected) return [dev openConnection] == kIOReturnSuccess || dev.isConnected;
    CodecastWaiter *w = [CodecastWaiter new];
    if ([dev openConnection:w] != kIOReturnSuccess) return NO;
    // Do not wait for connectionComplete: it comes after the service lookup, and by then macOS has
    // already opened its own audio channel (seen on a WF-1000XM6: 0.3 s too late).
    if (!Spin(deadline, ^BOOL { return w.done || dev.isConnected; })) return NO;
    return dev.isConnected || w.status == 0;
}

static void SendReply(Reply reply, int fd) {
    struct iovec iov = { &reply, sizeof reply };
    union { struct cmsghdr h; char b[CMSG_SPACE(sizeof(int))]; } ctl;
    struct msghdr msg = { .msg_iov = &iov, .msg_iovlen = 1 };
    if (fd >= 0) {
        msg.msg_control = ctl.b; msg.msg_controllen = sizeof ctl.b;
        struct cmsghdr *c = CMSG_FIRSTHDR(&msg);
        c->cmsg_level = SOL_SOCKET; c->cmsg_type = SCM_RIGHTS; c->cmsg_len = CMSG_LEN(sizeof(int));
        memcpy(CMSG_DATA(c), &fd, sizeof fd);
    }
    sendmsg(3, &msg, 0);
}

static int HelperOpen(IOBluetoothDevice *dev, uint16_t psm, NSDate *deadline) {
    BOOL timeoutIsLong = deadline.timeIntervalSinceNow > 20;
    if (!Connect(dev, deadline)) { SendReply((Reply){ .code = -20 }, -1); return 1; }
    CodecastPeerShim *peer = (CodecastPeerShim *)[dev classicPeer];
    __block CBL2CAPChannel *channel = nil;
    __block BOOL answered = NO;
    __block long code = -1;
    [peer setConnectL2CAPCallback:^(CBL2CAPChannel *ch, long c) {
        if (answered || (ch && ch.PSM != psm)) return;
        answered = YES; code = c; channel = c == 0 ? ch : nil;
    }];
    [peer openL2CAPChannel:psm];
    int empty = 0;
    while (!channel) {
        // An unanswered request must never be repeated (it wedges the session); an empty answer may be.
        BOOL ok = Spin(deadline, ^BOOL { return answered || ParentGone(); });
        if (ParentGone()) return 2;
        if (!ok || (code != 0 && answered)) break;
        if (!channel) {
            // Empty answers to the signaling request mean macOS holds the channel: start over soon.
            // The media channel may need longer.
            if (++empty >= (timeoutIsLong ? 60 : 4)) { code = -22; break; }
            answered = NO;
            Spin([NSDate dateWithTimeIntervalSinceNow:0.2], ^BOOL { return NO; });
            [peer openL2CAPChannel:psm];
        }
    }
    if (!channel) { SendReply((Reply){ .code = answered ? (int32_t)code : -21 }, -1); return 1; }
    if ([dev respondsToSelector:@selector(setHighPriority:)]) [dev setHighPriority:YES];
    SendReply((Reply){ .code = 0, .mtu = [channel outgoingMTU] }, [channel socketFD]);
    char b;
    while (read(3, &b, 1) > 0) {}      // hold the channel until the app closes its end or dies
    [peer closeL2CAPChannel:psm];
    CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.1, false);
    return 0;
}

#pragma mark Taking the signaling channel

static NSDate *gStart;
static void Trace(NSString *format, ...) {
    va_list v; va_start(v, format);
    NSString *t = [[NSString alloc] initWithFormat:format arguments:v];
    va_end(v);
    fprintf(stderr, "%6.0f ms  %s\n", -gStart.timeIntervalSinceNow * 1000, t.UTF8String);
}

/// Whether macOS still has an audio device for these headphones. It goes away in the same moment as
/// macOS's own audio channel.
static BOOL HasAudioDevice(IOBluetoothDevice *dev) {
    AudioObjectPropertyAddress a = { kAudioHardwarePropertyDevices, kAudioObjectPropertyScopeGlobal, 0 };
    UInt32 size = 0;
    if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &a, 0, NULL, &size) || !size) return NO;
    NSMutableData *ids = [NSMutableData dataWithLength:size];
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &a, 0, NULL, &size, ids.mutableBytes)) return NO;
    for (UInt32 i = 0; i < size / sizeof(AudioObjectID); i++) {
        AudioObjectPropertyAddress u = { kAudioDevicePropertyDeviceUID, kAudioObjectPropertyScopeGlobal, 0 };
        CFStringRef uid = NULL;
        UInt32 n = sizeof uid;
        if (AudioObjectGetPropertyData(((AudioObjectID *)ids.mutableBytes)[i], &u, 0, NULL, &n, &uid) || !uid) continue;
        NSString *s = CFBridgingRelease(uid);
        if ([s rangeOfString:dev.addressString options:NSCaseInsensitiveSearch | NSAnchoredSearch].location != NSNotFound) return YES;
    }
    return NO;
}

/// Takes the headphones over from macOS on the connection they already have (the method is Blue
/// Bloom's, MIT). A forced disconnect closes macOS's audio channel at once, but the link itself
/// stays for about two seconds, and a channel requested then is the first one again, which the
/// headphones treat as signaling. No reconnect, so no race against macOS.
/// Only one request is ever in flight: a second one on a live link makes the headphones ignore both.
static int HelperTake(IOBluetoothDevice *dev, uint16_t psm, NSDate *deadline) {
    if (!dev.isConnected) { if (!gByHand) SendReply((Reply){ .code = -20 }, -1); return 1; }
    CodecastPeerShim *peer = (CodecastPeerShim *)[dev classicPeer];
    __block CBL2CAPChannel *channel = nil;
    __block BOOL inFlight = NO;
    __block long last = 0;
    __block int asked = 0;
    [peer setConnectL2CAPCallback:^(CBL2CAPChannel *ch, long c) {
        if (ch && ch.PSM != psm) return;
        if (c != last || (c == 0 && ch) || asked <= 2) Trace(@"answer %ld%@ to request %d", c, ch ? @" with a channel" : @"", asked);
        inFlight = NO; last = c;
        if (c == 0 && ch) channel = ch;
    }];
    Trace(@"start");
    [dev openConnection];               // closeConnection only works for a client that asked for the link
    [dev closeConnection];
    BOOL gone = Spin([NSDate dateWithTimeIntervalSinceNow:1.6], ^BOOL { return !HasAudioDevice(dev); });
    Trace(@"macOS let go: %d, link %d", gone, dev.isConnected);
    NSDate *asking = nil, *sent = nil;
    int refused = 0;
    while (!channel && deadline.timeIntervalSinceNow > 0 && !ParentGone()) {
        if (!dev.isConnected) break;
        if (inFlight && -sent.timeIntervalSinceNow > 2) { Trace(@"request %d unanswered", asked); break; }
        if (!inFlight && (!asking || -asking.timeIntervalSinceNow >= 0.04)) {
            if (asked && ++refused > 40) { Trace(@"refused on a live link: %ld", last); break; }
            asking = sent = [NSDate date]; inFlight = YES; asked++;
            [peer openL2CAPChannel:psm];
        }
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.01, true);
    }
    if (ParentGone()) return 2;
    if (!channel) {
        Trace(@"no channel after %d requests, link %d, last %ld", asked, dev.isConnected, last);
        if (!gByHand) SendReply((Reply){ .code = !dev.isConnected ? -20 : inFlight ? -21 : -22 }, -1);
        return 1;
    }
    Trace(@"got the channel, MTU %d", [channel outgoingMTU]);
    if ([dev respondsToSelector:@selector(setHighPriority:)]) [dev setHighPriority:YES];
    if (gByHand) {        // run by hand: ask the headphones for their endpoints and stop
        uint8_t discover[2] = { 0x10, 0x01 }, r[256];
        write([channel socketFD], discover, 2);
        struct pollfd p = { .fd = [channel socketFD], .events = POLLIN };
        ssize_t n = poll(&p, 1, 2000) > 0 ? read(p.fd, r, sizeof r) : -1;
        Trace(@"DISCOVER answered with %zd bytes%@", n, n > 2 && r[0] == 0x12 && r[1] == 0x01 ? @": signaling is ours" : @"");
        [peer closeL2CAPChannel:psm];
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.3, false);
        return n > 2 ? 0 : 3;
    }
    SendReply((Reply){ .code = 0, .mtu = [channel outgoingMTU] }, [channel socketFD]);
    char b;
    while (read(3, &b, 1) > 0) {}
    [peer closeL2CAPChannel:psm];
    CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.1, false);
    return 0;
}

static uint8_t ServiceChannel(
IOBluetoothDevice *dev, NSString *uuid) {
    uuid_t raw;
    [[[NSUUID alloc] initWithUUIDString:uuid] getUUIDBytes:raw];
    BluetoothRFCOMMChannelID ch = 0;
    IOBluetoothSDPServiceRecord *r = [dev getServiceRecordForUUID:[IOBluetoothSDPUUID uuidWithBytes:raw length:16]];
    return r && [r getRFCOMMChannelID:&ch] == kIOReturnSuccess ? ch : 0;
}

/// Sony names its settings service; Bose answers on RFCOMM channel 2.
static int FindControl(IOBluetoothDevice *dev, uint8_t *channel) {
    if ((*channel = ServiceChannel(dev, @"956C7B26-D49A-4BA8-B03F-B17D393CB6E2"))) return 1;
    if ([dev.name rangeOfString:@"Bose" options:NSCaseInsensitiveSearch].location != NSNotFound ||
        ServiceChannel(dev, @"00000000-DECA-FADE-DECA-DEAFDECACAFF")) { *channel = 2; return 2; }
    return 0;
}

static int HelperControl(IOBluetoothDevice *dev, NSDate *deadline) {
    // Never pages the headphones: that would let macOS take the audio.
    if (!dev.isConnected) { SendReply((Reply){ .code = -20 }, -1); return 1; }
    CodecastPeerShim *peer = (CodecastPeerShim *)[dev classicPeer];
    if (![peer respondsToSelector:@selector(openRFCOMMChannel:)] || ![peer respondsToSelector:@selector(setConnectRFCOMMCallback:)]) {
        SendReply((Reply){ .code = -31 }, -1); return 1;
    }
    uint8_t number = 0;
    int kind = FindControl(dev, &number);
    if (!kind) {
        CodecastWaiter *w = [CodecastWaiter new];
        if ([dev performSDPQuery:w] == kIOReturnSuccess)
            Spin([NSDate dateWithTimeIntervalSinceNow:4], ^BOOL { return w.done || ParentGone(); });
        kind = FindControl(dev, &number);
    }
    if (!kind) { SendReply((Reply){ .code = -30 }, -1); return 1; }
    __block id channel = nil;
    __block BOOL answered = NO;
    __block long code = -1;
    [peer setConnectRFCOMMCallback:^(id ch, long c) {
        if (answered) return;
        answered = YES; code = c; channel = c == 0 ? ch : nil;
    }];
    [peer openRFCOMMChannel:number];
    Spin(deadline, ^BOOL { return answered || ParentGone(); });
    int fd = [channel respondsToSelector:@selector(socketFD)] ? [channel socketFD] : -1;
    if (fd < 0) { SendReply((Reply){ .code = !answered ? -21 : code ? (int32_t)code : -22 }, -1); return 1; }
    SendReply((Reply){ .code = 0, .mtu = (uint16_t)kind }, fd);
    char b;
    while (read(3, &b, 1) > 0) {}
    if ([peer respondsToSelector:@selector(closeRFCOMMChannel:)]) [peer closeRFCOMMChannel:number];
    CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.1, false);
    return 0;
}

int CCHelperMain(NSArray<NSString *> *a) {
    if (a.count < 6 || !CCPrivateAPIAvailable()) return 64;
    gStart = [NSDate date];
    gByHand = [a[2] hasSuffix:@"-test"];
    signal(SIGPIPE, SIG_IGN);
    NSString *verb = a[2];
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:MAX(2, a[5].doubleValue)];
    CBCentralManager *central = [[CBCentralManager alloc] initWithDelegate:nil queue:nil];
    (void)central;
    IOBluetoothDevice *dev = [IOBluetoothDevice deviceWithAddressString:a[3]];
    if (!dev) return 65;
    if ([verb isEqualToString:@"state"]) return dev.isConnected ? 0 : 1;
    if ([verb isEqualToString:@"connect"]) return Connect(dev, deadline) ? 0 : 1;
    if ([verb isEqualToString:@"drop"]) {
        if (!dev.isConnected) return 0;
        [dev openConnection];           // closeConnection only works for a client that asked for the link
        [dev closeConnection];
        return Spin(deadline, ^BOOL { return !dev.isConnected; }) ? 0 : 1;
    }
    if ([verb hasPrefix:@"take"]) return HelperTake(dev, (uint16_t)a[4].intValue, deadline);
    if ([verb isEqualToString:@"open"]) return HelperOpen(dev, (uint16_t)a[4].intValue, deadline);
    if ([verb isEqualToString:@"control"]) return HelperControl(dev, deadline);
    return 64;
}

#pragma mark - App side

static pid_t SpawnHelper(NSString *verb, NSString *address, uint16_t psm, double timeout, int control) {
    NSArray *args = @[NSBundle.mainBundle.executablePath, @"--bt-helper", verb, address,
                      [NSString stringWithFormat:@"%u", psm], [NSString stringWithFormat:@"%.1f", timeout]];
    char *argv[8] = { 0 };
    for (NSUInteger i = 0; i < args.count; i++) argv[i] = (char *)[args[i] UTF8String];
    posix_spawn_file_actions_t fa;
    posix_spawn_file_actions_init(&fa);
    if (control >= 0) posix_spawn_file_actions_adddup2(&fa, control, 3);
    for (int fd = 0; fd <= 2; fd++) posix_spawn_file_actions_addopen(&fa, fd, "/dev/null", O_RDWR, 0);
    // Close everything else: a helper that inherited another one's control socket would keep that
    // one from ever seeing the app close it.
    posix_spawnattr_t attr;
    posix_spawnattr_init(&attr);
    posix_spawnattr_setflags(&attr, POSIX_SPAWN_CLOEXEC_DEFAULT);
    pid_t pid = 0;
    int err = posix_spawn(&pid, argv[0], &fa, &attr, argv, environ);
    posix_spawn_file_actions_destroy(&fa);
    posix_spawnattr_destroy(&attr);
    return err ? -1 : pid;
}

static int WaitExit(pid_t pid, double timeout) {
    int status = 0;
    for (double t = 0; t < timeout; t += 0.02) {
        pid_t r = waitpid(pid, &status, WNOHANG);
        if (r == pid) return WIFEXITED(status) ? WEXITSTATUS(status) : -1;
        if (r < 0) return -1;
        usleep(20000);
    }
    kill(pid, SIGKILL);
    waitpid(pid, &status, 0);
    return -1;
}

int CCRunHelper(NSString *verb, NSString *address, double timeout) {
    pid_t pid = SpawnHelper(verb, address, 0, timeout, -1);
    return pid > 0 ? WaitExit(pid, timeout + 3) : -1;
}

@implementation CodecastChannel { int _control; pid_t _pid; BOOL _closed; }
- (instancetype)initWithFD:(int)fd mtu:(uint16_t)mtu control:(int)control pid:(pid_t)pid {
    if ((self = [super init])) {
        _fd = fd; _mtu = mtu; _control = control; _pid = pid;
        int on = 1;
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, sizeof on);
    }
    return self;
}
- (void)close {
    @synchronized (self) { if (_closed) return; _closed = YES; }
    shutdown(_fd, SHUT_RDWR);
    close(_fd);
    close(_control);
    WaitExit(_pid, 3);
}
- (void)dealloc { [self close]; }
@end

static CodecastChannel *OpenThrough(NSString *verb, NSString *address, uint16_t psm, double timeout, int *code) {
    int sv[2];
    *code = -10;
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, sv)) return nil;
    pid_t pid = SpawnHelper(verb, address, psm, timeout, sv[1]);
    close(sv[1]);
    if (pid <= 0) { close(sv[0]); *code = -11; return nil; }
    struct pollfd p = { .fd = sv[0], .events = POLLIN };
    int fd = -1;
    Reply reply = { .code = -12 };
    if (poll(&p, 1, (int)((timeout + 3) * 1000)) > 0) {
        struct iovec iov = { &reply, sizeof reply };
        union { struct cmsghdr h; char b[CMSG_SPACE(sizeof(int))]; } ctl;
        struct msghdr msg = { .msg_iov = &iov, .msg_iovlen = 1, .msg_control = ctl.b, .msg_controllen = sizeof ctl.b };
        if (recvmsg(sv[0], &msg, 0) == sizeof reply) {
            struct cmsghdr *c = CMSG_FIRSTHDR(&msg);
            if (c && c->cmsg_type == SCM_RIGHTS) memcpy(&fd, CMSG_DATA(c), sizeof fd);
        }
    }
    *code = reply.code;
    if (fd < 0) { close(sv[0]); WaitExit(pid, 2); return nil; }
    return [[CodecastChannel alloc] initWithFD:fd mtu:reply.mtu control:sv[0] pid:pid];
}

CodecastChannel *CCOpenChannel(NSString *address, uint16_t psm, double timeout, int *code) {
    return OpenThrough(@"open", address, psm, timeout, code);
}

CodecastChannel *CCTakeChannel(NSString *address, uint16_t psm, double timeout, int *code) {
    return OpenThrough(@"take", address, psm, timeout, code);
}

CodecastChannel *CCOpenControl(NSString *address, double timeout, int *kind, int *code) {
    CodecastChannel *ch = OpenThrough(@"control", address, 0, timeout, code);
    *kind = ch ? ch.mtu : 0;
    return ch;
}
