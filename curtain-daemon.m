#import <Cocoa/Cocoa.h>
#import <ApplicationServices/ApplicationServices.h>
#import <dlfcn.h>
#import <signal.h>
#import <sys/sysctl.h>
#import <sys/stat.h>
#import <sys/event.h>
#import <sys/socketvar.h>
#import <netinet/in.h>
#import <netinet/in_pcb.h>
#import <netinet/tcp.h>
#import <netinet/tcp_fsm.h>
#import <netinet/tcp_var.h>
#import "CurtainCore.h"

typedef int CGSSessionID;
CG_EXTERN CFDictionaryRef CGSCopyCurrentSessionDictionary(void);
CG_EXTERN int CGSSessionCreateSessionIDWithOptions(CFStringRef path,
                                                   CFArrayRef argv,
                                                   int flags,
                                                   CGSSessionID *outSession);
CG_EXTERN CGError CGSReleaseSession(CGSSessionID session);

static NSString * const kPauseAutoLockKey = @"PauseAutoLock";
static int gKq = -1;

static NSString *log_file_path(void) {
    static NSString *path = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSString *logsDir = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Logs"];
        [[NSFileManager defaultManager] createDirectoryAtPath:logsDir
                                  withIntermediateDirectories:YES
                                                   attributes:nil
                                                        error:nil];
        path = [logsDir stringByAppendingPathComponent:@"curtain-daemon.log"];
    });
    return path;
}

static void real_log_msg(const char *msg) {
    const char *path = [log_file_path() UTF8String];
    struct stat st;
    if (stat(path, &st) == 0 && st.st_size > 1024 * 1024) {
        truncate(path, 0);
    }

    FILE *f = fopen(path, "a");
    if (!f) return;

    time_t now = time(NULL);
    struct tm t;
    localtime_r(&now, &t);
    char ts[32];
    strftime(ts, sizeof(ts), "%Y-%m-%d %H:%M:%S", &t);
    fprintf(f, "[%s] %s\n", ts, msg);
    fclose(f);
}

static BOOL real_has_bypass_file(void) {
    return [[NSUserDefaults standardUserDefaults] boolForKey:kPauseAutoLockKey];
}

static BOOL real_is_vnc_connected(void) {
    size_t len = 0;
    if (sysctlbyname("net.inet.tcp.pcblist", NULL, &len, NULL, 0) < 0 || len == 0) {
        return NO;
    }

    char *buf = malloc(len);
    if (!buf) return NO;

    BOOL connected = NO;
    if (sysctlbyname("net.inet.tcp.pcblist", buf, &len, NULL, 0) == 0 &&
        len >= sizeof(struct xinpgen)) {
        struct xinpgen *xig = (struct xinpgen *)buf;
        struct xinpgen *end = (struct xinpgen *)(buf + len);
        for (xig = (struct xinpgen *)((char *)xig + xig->xig_len);
             (char *)xig + sizeof(struct xinpgen) <= (char *)end && xig->xig_len > sizeof(struct xinpgen);
             xig = (struct xinpgen *)((char *)xig + xig->xig_len)) {
            if (xig->xig_len < sizeof(struct xtcpcb)) continue;
            struct xtcpcb *xt = (struct xtcpcb *)xig;
            if (xt->xt_tp.t_state == TCPS_ESTABLISHED &&
                ntohs(xt->xt_inp.inp_lport) == 5900) {
                connected = YES;
                break;
            }
        }
    }

    free(buf);
    return connected;
}

static pid_t real_find_process_pid(const char *prefix) {
    int mib[4] = { CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0 };
    size_t size = 0;
    if (sysctl(mib, 4, NULL, &size, NULL, 0) < 0) return 0;

    struct kinfo_proc *procs = malloc(size);
    if (!procs) return 0;

    pid_t found = 0;
    uid_t myUid = getuid();
    BOOL filterByUid = (strcmp(prefix, "LockScreen") != 0);
    size_t len = strlen(prefix);
    BOOL exact = (len < 15);

    if (sysctl(mib, 4, procs, &size, NULL, 0) == 0) {
        int count = (int)(size / sizeof(struct kinfo_proc));
        for (int i = 0; i < count; i++) {
            if (filterByUid && procs[i].kp_eproc.e_ucred.cr_uid != myUid) continue;
            BOOL match = exact
                ? (strcmp(procs[i].kp_proc.p_comm, prefix) == 0)
                : (strncmp(procs[i].kp_proc.p_comm, prefix, 15) == 0);
            if (match) {
                found = procs[i].kp_proc.p_pid;
                break;
            }
        }
    }
    free(procs);
    return found;
}

static void real_get_session_state(BOOL *onConsole, BOOL *screenLocked, int *sessionID) {
    *onConsole = NO;
    *screenLocked = YES;
    *sessionID = 0;

    CFDictionaryRef dict = CGSCopyCurrentSessionDictionary();
    if (!dict) return;

    CFBooleanRef consoleVal = CFDictionaryGetValue(dict, CFSTR("kCGSSessionOnConsoleKey"));
    if (consoleVal) *onConsole = CFBooleanGetValue(consoleVal);

    CFBooleanRef lockVal = CFDictionaryGetValue(dict, CFSTR("CGSSessionScreenIsLocked"));
    *screenLocked = (lockVal != NULL && CFBooleanGetValue(lockVal));

    CFNumberRef idVal = CFDictionaryGetValue(dict, CFSTR("kCGSSessionIDKey"));
    if (idVal) CFNumberGetValue(idVal, kCFNumberIntType, sessionID);

    CFRelease(dict);
}

static void real_lock_underlying_session(void) {
    typedef void (*LockFn)(void);
    static LockFn lockFn = NULL;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        void *handle = dlopen("/System/Library/PrivateFrameworks/login.framework/login", RTLD_LAZY);
        if (handle) {
            lockFn = (LockFn)dlsym(handle, "SACLockScreenImmediate");
        }
    });
    if (lockFn) {
        real_log_msg("Calling SACLockScreenImmediate()");
        lockFn();
    }
}

static int real_start_curtain_session(int currentSession, const char *message) {
    const char *msg = message ? message : "";
    size_t len = strlen(msg);
    CFMutableStringRef msgHex = CFStringCreateMutable(NULL, len * 2);
    for (size_t i = 0; i < len; i++) {
        CFStringAppendFormat(msgHex, NULL, CFSTR("%02x"), (unsigned char)msg[i]);
    }

    CFStringRef lockCmd = CFSTR("/System/Library/CoreServices/RemoteManagement"
                                "/AppleVNCServer.bundle/Contents/Support"
                                "/LockScreen.app/Contents/MacOS/LockScreen");
    CFStringRef sessionStr = CFStringCreateWithFormat(NULL, NULL, CFSTR("%i"), currentSession);

    CFMutableArrayRef args = CFArrayCreateMutable(NULL, 0, NULL);
    CFArrayAppendValue(args, lockCmd);
    CFArrayAppendValue(args, CFSTR("-session"));
    CFArrayAppendValue(args, sessionStr);
    CFArrayAppendValue(args, CFSTR("-msgHex"));
    CFArrayAppendValue(args, msgHex);

    CGSSessionID newLockSession = 0;
    int ret = CGSSessionCreateSessionIDWithOptions(lockCmd, args, 3, &newLockSession);
    if (newLockSession <= 0 && ret > 0 && ret != currentSession) {
        newLockSession = ret;
    }
    if (newLockSession <= 0) {
        char errBuf[128];
        snprintf(errBuf, sizeof(errBuf),
                 "CGSSessionCreateSessionIDWithOptions failed ret=%d, session=%d",
                 ret, newLockSession);
        real_log_msg(errBuf);
        newLockSession = 0;
    }

    CFRelease(sessionStr);
    CFRelease(args);
    CFRelease(msgHex);
    return newLockSession;
}

static void real_stop_curtain_session(int lockSession) {
    CFNotificationCenterRef dc = CFNotificationCenterGetDistributedCenter();
    CFNotificationCenterPostNotificationWithOptions(
        dc,
        CFSTR("com.apple.remotedesktop.stopLockScreen"),
        NULL,
        NULL,
        kCFNotificationPostToAllSessions
    );
    if (lockSession > 0) {
        CGSReleaseSession((CGSSessionID)lockSession);
    }
}

static BOOL real_watch_pid(pid_t pid) {
    if (pid <= 0 || gKq < 0) return NO;

    struct kevent kev;
    EV_SET(&kev, pid, EVFILT_PROC, EV_ADD | EV_ENABLE | EV_ONESHOT, NOTE_EXIT, 0, NULL);
    return (kevent(gKq, &kev, 1, NULL, 0, NULL) == 0);
}

static NSTimeInterval real_now(void) {
    return [[NSDate date] timeIntervalSince1970];
}

static void real_schedule_after(NSTimeInterval delaySeconds, dispatch_block_t block) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delaySeconds * NSEC_PER_SEC)),
                   dispatch_get_main_queue(),
                   block);
}

static void cleanup_curtain_for_exit(CurtainController *controller, long sig) {
    pid_t lockPid = real_find_process_pid("LockScreen");
    [controller handleTerminationSignal:sig];
    /* Flush distributed notification IPC to distnoted before exiting */
    CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.25, false);
    if (lockPid > 0 && real_find_process_pid("LockScreen") == lockPid) {
        kill(lockPid, SIGTERM);
    }
}

@interface WorkspaceBridge : NSObject <NSMenuDelegate>
@property (nonatomic, strong) CurtainController *controller;
@property (nonatomic, strong) NSStatusItem *statusItem;
@property (nonatomic, strong) NSMenuItem *stateMenuItem;
@property (nonatomic, strong) NSMenuItem *curtainMenuItem;
@property (nonatomic, strong) NSMenuItem *autoShowMenuItem;
@end

@implementation WorkspaceBridge

- (void)setupStatusBar {
    self.statusItem = [[NSStatusBar systemStatusBar] statusItemWithLength:NSVariableStatusItemLength];
    if (@available(macOS 11.0, *)) {
        NSImage *img = [NSImage imageWithSystemSymbolName:@"lock.fill"
                                 accessibilityDescription:@"Curtains"];
        [img setTemplate:YES];
        self.statusItem.button.image = img;
    }
    if (!self.statusItem.button.image) {
        self.statusItem.button.title = @"Curtains";
    }

    NSMenu *menu = [[NSMenu alloc] initWithTitle:@"Curtains"];
    menu.delegate = self;
    menu.autoenablesItems = NO;

    self.stateMenuItem = [[NSMenuItem alloc] initWithTitle:@"Checking..."
                                                    action:nil
                                             keyEquivalent:@""];
    self.stateMenuItem.enabled = NO;

    self.curtainMenuItem = [[NSMenuItem alloc] initWithTitle:@"Show Curtain Now"
                                                      action:@selector(onToggleCurtain:)
                                               keyEquivalent:@""];
    self.curtainMenuItem.target = self;

    self.autoShowMenuItem = [[NSMenuItem alloc] initWithTitle:@"Pause Auto-Show Curtain"
                                                       action:@selector(onToggleAutoShow:)
                                                keyEquivalent:@""];
    self.autoShowMenuItem.target = self;

    NSMenuItem *openLogItem = [[NSMenuItem alloc] initWithTitle:@"Open Log..."
                                                         action:@selector(onOpenLog:)
                                                  keyEquivalent:@""];
    openLogItem.target = self;

    NSMenuItem *quitItem = [[NSMenuItem alloc] initWithTitle:@"Quit Curtains"
                                                      action:@selector(onQuit:)
                                               keyEquivalent:@"q"];
    quitItem.target = self;

    [menu addItem:self.stateMenuItem];
    [menu addItem:[NSMenuItem separatorItem]];
    [menu addItem:self.curtainMenuItem];
    [menu addItem:self.autoShowMenuItem];
    [menu addItem:[NSMenuItem separatorItem]];
    [menu addItem:openLogItem];
    [menu addItem:quitItem];

    self.statusItem.menu = menu;
}

- (void)menuNeedsUpdate:(NSMenu *)menu {
    (void)menu;
    BOOL vnc = real_is_vnc_connected();
    BOOL paused = real_has_bypass_file();
    BOOL curtained = (!self.controller.manualHide &&
                      (self.controller.lockSession != 0 || real_find_process_pid("LockScreen") > 0));

    if (paused && curtained) {
        self.stateMenuItem.title = @"Connected (Curtain Shown, Paused)";
    } else if (paused) {
        self.stateMenuItem.title = vnc ? @"Connected (Auto-Show Paused)"
                                       : @"Disconnected (Auto-Show Paused)";
    } else if (curtained) {
        self.stateMenuItem.title = @"Connected (Curtain Shown)";
    } else if (vnc && self.controller.manualHide) {
        self.stateMenuItem.title = @"Connected (Curtain Hidden)";
    } else {
        self.stateMenuItem.title = vnc ? @"Connected"
                                       : @"Disconnected";
    }

    if (curtained) {
        self.curtainMenuItem.title = @"Hide Curtain Now";
        self.curtainMenuItem.enabled = YES;
    } else {
        self.curtainMenuItem.title = @"Show Curtain Now";
        /* Safety: only allow Show Curtain Now when Screen Sharing is connected */
        self.curtainMenuItem.enabled = vnc;
    }

    self.autoShowMenuItem.title = paused ? @"Resume Auto-Show Curtain"
                                         : @"Pause Auto-Show Curtain";
}

- (void)onToggleCurtain:(id)sender {
    (void)sender;
    BOOL curtained = (!self.controller.manualHide &&
                      (self.controller.lockSession != 0 || real_find_process_pid("LockScreen") > 0));
    if (curtained) {
        [self.controller hideCurtainManually];
    } else if (real_is_vnc_connected()) {
        [self.controller showCurtainManually:"Remote Session Active"];
    }
}

- (void)onToggleAutoShow:(id)sender {
    (void)sender;
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    BOOL next = ![defaults boolForKey:kPauseAutoLockKey];
    [defaults setBool:next forKey:kPauseAutoLockKey];
    [defaults synchronize];
    [self.controller clearManualOverrides];
    [self.controller evaluateState];
}

- (void)onOpenLog:(id)sender {
    (void)sender;
    [[NSWorkspace sharedWorkspace] openURL:[NSURL fileURLWithPath:log_file_path()]];
}

- (void)onQuit:(id)sender {
    (void)sender;
    cleanup_curtain_for_exit(self.controller, 0);
    [NSApp terminate:nil];
}

- (void)onWillPowerOff:(NSNotification *)note {
    [self.controller handleWillPowerOff:note.name];
}
- (void)onSessionResignActive:(NSNotification *)note {
    [self.controller handleSessionResignActive:note.name];
}
- (void)onSessionBecomeActive:(NSNotification *)note {
    [self.controller handleSessionBecomeActive:note.name];
}
- (void)onEvaluateTimer:(NSTimer *)timer {
    (void)timer;
    [self.controller evaluateState];
}
@end

static void screen_unlocked_callback(CFNotificationCenterRef center,
                                     void *observer,
                                     CFNotificationName name,
                                     const void *object,
                                     CFDictionaryRef userInfo) {
    (void)center; (void)name; (void)object; (void)userInfo;
    CurtainController *controller = (__bridge CurtainController *)observer;
    [controller onScreenUnlocked];
}

static void kqueue_callback(CFFileDescriptorRef fdref, CFOptionFlags callBackTypes, void *info) {
    (void)callBackTypes;
    CurtainController *controller = (__bridge CurtainController *)info;
    int kq = CFFileDescriptorGetNativeDescriptor(fdref);

    struct kevent kev;
    struct timespec zero = { 0, 0 };
    while (kevent(kq, NULL, 0, &kev, 1, &zero) > 0) {
        if (kev.filter == EVFILT_PROC) {
            [controller handleWatchedPidExited:(pid_t)kev.ident];
        } else if (kev.filter == EVFILT_SIGNAL) {
            cleanup_curtain_for_exit(controller, (long)kev.ident);
            exit(0);
        }
    }

    CFFileDescriptorEnableCallBacks(fdref, kCFFileDescriptorReadCallBack);
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        CurtainOps ops = {
            .hasBypassFile = real_has_bypass_file,
            .isVncConnected = real_is_vnc_connected,
            .findProcessPid = real_find_process_pid,
            .getSessionState = real_get_session_state,
            .lockUnderlyingSession = real_lock_underlying_session,
            .startCurtainSession = real_start_curtain_session,
            .stopCurtainSession = real_stop_curtain_session,
            .watchPid = real_watch_pid,
            .now = real_now,
            .scheduleAfter = real_schedule_after,
            .logMsg = real_log_msg,
        };

        CurtainController *controller = [[CurtainController alloc] initWithOps:&ops];

        if (argc >= 2) {
            if (strcmp(argv[1], "on") == 0) {
                [controller engageCurtainWithMessage:(argc >= 3 ? argv[2] : "Remote Session Active")];
                CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.45, false);
                return 0;
            } else if (strcmp(argv[1], "off") == 0) {
                [controller disengageCurtainAndLock:"manual CLI off"];
                CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.25, false);
                return 0;
            }
        }

        char startBuf[128];
        snprintf(startBuf, sizeof(startBuf), "=== curtain-daemon starting (PID %d) ===", getpid());
        real_log_msg(startBuf);

        NSApplication *app = [NSApplication sharedApplication];
        [app setActivationPolicy:NSApplicationActivationPolicyAccessory];

        WorkspaceBridge *bridge = [[WorkspaceBridge alloc] init];
        bridge.controller = controller;
        [bridge setupStatusBar];

        /* 1. Native macOS screen unlock notification */
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDistributedCenter(),
            (__bridge const void *)controller,
            screen_unlocked_callback,
            CFSTR("com.apple.screenIsUnlocked"),
            NULL,
            CFNotificationSuspensionBehaviorDeliverImmediately
        );

        /* 2. Power off vs session switch notifications */
        NSNotificationCenter *wsCenter = [[NSWorkspace sharedWorkspace] notificationCenter];
        [wsCenter addObserver:bridge
                     selector:@selector(onWillPowerOff:)
                         name:NSWorkspaceWillPowerOffNotification
                       object:nil];
        [wsCenter addObserver:bridge
                     selector:@selector(onSessionResignActive:)
                         name:NSWorkspaceSessionDidResignActiveNotification
                       object:nil];
        [wsCenter addObserver:bridge
                     selector:@selector(onSessionBecomeActive:)
                         name:NSWorkspaceSessionDidBecomeActiveNotification
                       object:nil];

        /* 3. Set up kqueue for Dock / LockScreen exit & termination signals */
        signal(SIGHUP, SIG_IGN);
        signal(SIGTERM, SIG_IGN);
        signal(SIGINT, SIG_IGN);
        gKq = kqueue();
        struct kevent sigs[2];
        EV_SET(&sigs[0], SIGTERM, EVFILT_SIGNAL, EV_ADD | EV_ENABLE, 0, 0, NULL);
        EV_SET(&sigs[1], SIGINT, EVFILT_SIGNAL, EV_ADD | EV_ENABLE, 0, 0, NULL);
        kevent(gKq, sigs, 2, NULL, 0, NULL);

        CFFileDescriptorContext ctx = { 0, (__bridge void *)controller, NULL, NULL, NULL };
        CFFileDescriptorRef fdref = CFFileDescriptorCreate(kCFAllocatorDefault, gKq, true, kqueue_callback, &ctx);
        CFRunLoopSourceRef source = CFFileDescriptorCreateRunLoopSource(kCFAllocatorDefault, fdref, 0);
        CFRunLoopAddSource(CFRunLoopGetCurrent(), source, kCFRunLoopCommonModes);
        CFFileDescriptorEnableCallBacks(fdref, kCFFileDescriptorReadCallBack);
        CFRelease(source);
        CFRelease(fdref);

        /* 4. Lightweight 2s check to catch VNC connecting/disconnecting */
        [NSTimer scheduledTimerWithTimeInterval:2.0
                                         target:bridge
                                       selector:@selector(onEvaluateTimer:)
                                       userInfo:nil
                                        repeats:YES];

        /* 5. Perform one-time boot/login lock once WindowServer settles */
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [controller performInitialBootLock];
        });

        [app run];
    }
    return 0;
}
