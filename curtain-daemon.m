#import <Cocoa/Cocoa.h>
#import <ApplicationServices/ApplicationServices.h>
#import <dlfcn.h>
#import <signal.h>
#import <sys/sysctl.h>
#import <sys/event.h>
#import "CurtainCore.h"

typedef int CGSSessionID;
CG_EXTERN CFDictionaryRef CGSCopyCurrentSessionDictionary(void);
CG_EXTERN CGError CGSSessionCreateSessionIDWithOptions(CFStringRef path,
                                                       CFArrayRef argv,
                                                       int flags,
                                                       CGSSessionID *outSession);
CG_EXTERN CGError CGSReleaseSession(CGSSessionID session);

static int gKq = -1;

static void real_log_msg(const char *msg) {
    FILE *f = fopen("/tmp/curtain-daemon.log", "a");
    if (!f) return;

    time_t now = time(NULL);
    struct tm *t = localtime(&now);
    char ts[32];
    strftime(ts, sizeof(ts), "%Y-%m-%d %H:%M:%S", t);
    fprintf(f, "[%s] %s\n", ts, msg);
    fclose(f);
}

static BOOL real_has_bypass_file(void) {
    NSString *path = [NSHomeDirectory() stringByAppendingPathComponent:@"Desktop/no-lock"];
    return [[NSFileManager defaultManager] fileExistsAtPath:path];
}

static BOOL real_is_vnc_connected(void) {
    FILE *fp = popen("/usr/sbin/netstat -an -p tcp 2>/dev/null", "r");
    if (!fp) return NO;

    char line[512];
    BOOL connected = NO;
    while (fgets(line, sizeof(line), fp)) {
        if (strstr(line, ".5900 ") && strstr(line, "ESTABLISHED")) {
            connected = YES;
            break;
        }
    }
    pclose(fp);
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
    if (len > 15) len = 15;

    if (sysctl(mib, 4, procs, &size, NULL, 0) == 0) {
        int count = (int)(size / sizeof(struct kinfo_proc));
        for (int i = 0; i < count; i++) {
            if ((!filterByUid || procs[i].kp_eproc.e_ucred.cr_uid == myUid) &&
                strncmp(procs[i].kp_proc.p_comm, prefix, len) == 0) {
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
    void *handle = dlopen("/System/Library/PrivateFrameworks/login.framework/login", RTLD_LAZY);
    if (handle) {
        void (*SACLockScreenImmediate)(void) = dlsym(handle, "SACLockScreenImmediate");
        if (SACLockScreenImmediate) {
            real_log_msg("Calling SACLockScreenImmediate()");
            SACLockScreenImmediate();
        }
        dlclose(handle);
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

static void real_watch_pid(pid_t pid, void *context) {
    (void)context;
    if (pid <= 0 || gKq < 0) return;

    struct kevent kev;
    EV_SET(&kev, pid, EVFILT_PROC, EV_ADD | EV_ENABLE | EV_ONESHOT, NOTE_EXIT, 0, NULL);
    kevent(gKq, &kev, 1, NULL, 0, NULL);
}

static NSTimeInterval real_now(void) {
    return [[NSDate date] timeIntervalSince1970];
}

static void real_schedule_after(NSTimeInterval delaySeconds, dispatch_block_t block) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delaySeconds * NSEC_PER_SEC)),
                   dispatch_get_main_queue(),
                   block);
}

@interface WorkspaceBridge : NSObject <NSMenuDelegate>
@property (nonatomic, strong) CurtainController *controller;
@property (nonatomic, strong) NSStatusItem *statusItem;
@property (nonatomic, strong) NSMenuItem *stateMenuItem;
@property (nonatomic, strong) NSMenuItem *engageMenuItem;
@property (nonatomic, strong) NSMenuItem *bypassMenuItem;
@end

@implementation WorkspaceBridge

- (void)setupStatusBar {
    self.statusItem = [[NSStatusBar systemStatusBar] statusItemWithLength:NSVariableStatusItemLength];
    if (@available(macOS 11.0, *)) {
        NSImage *img = [NSImage imageWithSystemSymbolName:@"lock.shield"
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

    self.stateMenuItem = [[NSMenuItem alloc] initWithTitle:@"Screen Sharing: Checking..."
                                                    action:nil
                                             keyEquivalent:@""];
    self.stateMenuItem.enabled = NO;

    self.engageMenuItem = [[NSMenuItem alloc] initWithTitle:@"Engage Curtain"
                                                     action:@selector(onEngageCurtain:)
                                              keyEquivalent:@""];
    self.engageMenuItem.target = self;

    self.bypassMenuItem = [[NSMenuItem alloc] initWithTitle:@"Pause Auto-Lock"
                                                     action:@selector(onToggleBypass:)
                                              keyEquivalent:@""];
    self.bypassMenuItem.target = self;

    NSMenuItem *quitItem = [[NSMenuItem alloc] initWithTitle:@"Quit Curtains"
                                                      action:@selector(onQuit:)
                                               keyEquivalent:@"q"];
    quitItem.target = self;

    [menu addItem:self.stateMenuItem];
    [menu addItem:[NSMenuItem separatorItem]];
    [menu addItem:self.engageMenuItem];
    [menu addItem:self.bypassMenuItem];
    [menu addItem:[NSMenuItem separatorItem]];
    [menu addItem:quitItem];

    self.statusItem.menu = menu;
}

- (void)menuNeedsUpdate:(NSMenu *)menu {
    (void)menu;
    BOOL vnc = real_is_vnc_connected();
    BOOL bypass = real_has_bypass_file();
    BOOL curtained = (self.controller.lockSession != 0 || real_find_process_pid("LockScreen") > 0);

    if (bypass) {
        self.stateMenuItem.title = vnc ? @"Screen Sharing: Connected (Paused)"
                                       : @"Screen Sharing: Disconnected (Paused)";
    } else if (curtained) {
        self.stateMenuItem.title = @"Screen Sharing: Connected (Curtained)";
    } else {
        self.stateMenuItem.title = vnc ? @"Screen Sharing: Connected"
                                       : @"Screen Sharing: Disconnected";
    }

    /* Safety: only allow manual Engage Curtain when Screen Sharing is actively connected */
    self.engageMenuItem.enabled = (vnc && !bypass && !curtained);
    self.bypassMenuItem.state = bypass ? NSControlStateValueOn : NSControlStateValueOff;
}

- (void)onEngageCurtain:(id)sender {
    (void)sender;
    if (real_is_vnc_connected()) {
        [self.controller engageCurtainWithMessage:"Remote Session Active"];
    }
}

- (void)onToggleBypass:(id)sender {
    (void)sender;
    NSString *path = [NSHomeDirectory() stringByAppendingPathComponent:@"Desktop/no-lock"];
    NSFileManager *fm = [NSFileManager defaultManager];
    if ([fm fileExistsAtPath:path]) {
        [fm removeItemAtPath:path error:nil];
    } else {
        [fm createFileAtPath:path contents:[NSData data] attributes:nil];
    }
    [self.controller evaluateState];
}

- (void)onQuit:(id)sender {
    (void)sender;
    pid_t lockPid = real_find_process_pid("LockScreen");
    [self.controller handleTerminationSignal:0];
    CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.25, false);
    if (lockPid > 0 && real_find_process_pid("LockScreen") == lockPid) {
        kill(lockPid, SIGTERM);
    }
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
            pid_t lockPid = real_find_process_pid("LockScreen");
            [controller handleTerminationSignal:(long)kev.ident];
            /* Flush distributed notification IPC to distnoted before exiting */
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.25, false);
            if (lockPid > 0 && real_find_process_pid("LockScreen") == lockPid) {
                kill(lockPid, SIGTERM);
            }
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
                return 0;
            } else if (strcmp(argv[1], "off") == 0) {
                [controller disengageCurtainAndLock:"manual CLI off"];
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

        /* 3. Set up kqueue for Dock / LockScreen / ScreensharingAgent exit & termination signals */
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

        /* 4. Lightweight 2s check to catch VNC connecting while already unlocked */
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
