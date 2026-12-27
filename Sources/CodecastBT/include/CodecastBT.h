// Bluetooth access for Codecast. The channel-opening approach (CBClassicPeer, one helper process per
// channel, fd passed back with SCM_RIGHTS) follows Fidelis (MIT, see Licenses/).
#import <Foundation/Foundation.h>
NS_ASSUME_NONNULL_BEGIN

@interface CodecastDevice : NSObject
@property (nonatomic, readonly) NSString *address;
@property (nonatomic, readonly) NSString *name;
@property (nonatomic, readonly) BOOL connected;
@end

/// Paired audio devices. Main thread.
NSArray<CodecastDevice *> *CCPairedAudioDevices(void);
/// Whether this macOS still has the private interfaces we rely on.
BOOL CCPrivateAPIAvailable(void);

/// Entry point of the helper process: argv = [exe, "--bt-helper", verb, address, psm, timeout].
/// Verbs: open (sends the channel over fd 3 and holds it), control (the same for the settings
/// channel), take (see CCTakeChannel; "take-test" prints what happens and stops), drop, connect, state.
int CCHelperMain(NSArray<NSString *> *args);

/// Runs a helper verb and waits. Returns its exit status, or -1. Any thread but main.
int CCRunHelper(NSString *verb, NSString *address, double timeout);

/// An L2CAP channel held by a helper process.
@interface CodecastChannel : NSObject
@property (nonatomic, readonly) int fd;
@property (nonatomic, readonly) uint16_t mtu;
- (void)close;
@end
/// Opens a channel through a new helper process. Blocks; any thread but main.
CodecastChannel *_Nullable CCOpenChannel(NSString *address, uint16_t psm, double timeout, int *code);

/// Makes macOS let go of the headphones and opens the channel on the same connection, in about a
/// second. They must be connected. Code -20: the connection is gone; -21, -22: as for CCOpenChannel.
CodecastChannel *_Nullable CCTakeChannel(NSString *address, uint16_t psm, double timeout, int *code);

/// The headphones' settings channel (RFCOMM). Only opens on an existing connection. `kind` is
/// 1 for Sony, 2 for Bose; code -30 means the headphones have no channel we know.
CodecastChannel *_Nullable CCOpenControl(NSString *address, double timeout, int *kind, int *code);

NS_ASSUME_NONNULL_END
