#import "CurtainCore.h"
#include <stdarg.h>

@interface CurtainController () {
    CurtainOps _ops;
    NSTimeInterval _lastDisconnectTime;
    NSTimeInterval _lastUnlockTime;
}
@property (nonatomic, assign, readwrite) int lockSession;
@property (nonatomic, assign, readwrite) pid_t lockScreenPid;
@property (nonatomic, assign, readwrite) pid_t dockPid;
@property (nonatomic, assign, readwrite) BOOL isShuttingDown;
@property (nonatomic, assign, readwrite) BOOL didInitialBootLock;
@property (nonatomic, assign, readwrite) BOOL manualHide;
@property (nonatomic, assign, readwrite) BOOL manualShow;
@end

@implementation CurtainController

- (instancetype)initWithOps:(const CurtainOps *)ops {
    self = [super init];
    if (self) {
        _ops = *ops;
    }
    return self;
}

- (void)log:(const char *)fmt, ... __attribute__((format(printf, 1, 2))) {
    if (!_ops.logMsg) return;
    char buf[512];
    va_list args;
    va_start(args, fmt);
    vsnprintf(buf, sizeof(buf), fmt, args);
    va_end(args);
    _ops.logMsg(buf);
}

- (void)watchPid:(pid_t)pid slot:(pid_t *)slot label:(const char *)label {
    if (pid <= 0 || pid == *slot || !_ops.watchPid) return;
    if (_ops.watchPid(pid)) {
        *slot = pid;
        [self log:"Attached NOTE_EXIT watcher to %s PID %d", label, pid];
    } else {
        [self log:"Failed to attach NOTE_EXIT watcher to %s PID %d", label, pid];
    }
}

- (void)lockUnderlyingIfAllowed {
    if (self.isShuttingDown) {
        [self log:"Skipping lockUnderlyingSession (shuttingDown=1)"];
        return;
    }
    if (_ops.hasBypassFile()) {
        [self log:"Skipping lockUnderlyingSession (bypass enabled)"];
        return;
    }
    if (_ops.findProcessPid("Dock") == 0) {
        [self log:"Skipping lockUnderlyingSession (Dock not running — logout in progress)"];
        return;
    }
    _ops.lockUnderlyingSession();
}

- (void)dismissCurtainOnly:(const char *)reason {
    [self log:"Dismissing curtain (%s), lockSession=%d, lockPid=%d",
              reason, self.lockSession, self.lockScreenPid];
    _ops.stopCurtainSession(self.lockSession);
    self.lockSession = 0;
    self.lockScreenPid = 0;
}

- (void)engageCurtainWithMessage:(const char *)message {
    self.manualHide = NO;
    if (self.isShuttingDown || _ops.findProcessPid("LockScreen") > 0) {
        return;
    }

    BOOL onConsole = NO, screenLocked = YES;
    int currentSession = 0;
    _ops.getSessionState(&onConsole, &screenLocked, &currentSession);

    if (!onConsole || screenLocked || currentSession == 0) {
        [self log:"Skipping engageCurtain (onConsole=%d, locked=%d, session=%d)",
                  onConsole, screenLocked, currentSession];
        return;
    }

    int newSession = _ops.startCurtainSession(currentSession, message ? message : "");
    if (newSession > 0) {
        self.lockSession = newSession;
        [self log:"Curtain ON (currentSession=%d, lockSession=%d)", currentSession, self.lockSession];
    } else {
        [self log:"startCurtainSession returned 0 — checking if LockScreen spawned anyway"];
    }

    /* Verify LockScreen.app stayed alive; if it exited, release session to prevent empty loginwindow */
    __weak typeof(self) weakSelf = self;
    _ops.scheduleAfter(0.4, ^{
        __strong typeof(self) strongSelf = weakSelf;
        if (!strongSelf) return;

        pid_t pid = strongSelf->_ops.findProcessPid("LockScreen");
        if (pid > 0) {
            [strongSelf watchPid:pid slot:&strongSelf->_lockScreenPid label:"LockScreen"];
        } else if (strongSelf.lockSession != 0) {
            [strongSelf log:"LockScreen.app did not persist — releasing orphaned session %d",
                            strongSelf.lockSession];
            strongSelf->_ops.stopCurtainSession(strongSelf.lockSession);
            strongSelf.lockSession = 0;
            if (!strongSelf->_ops.isVncConnected()) {
                [strongSelf lockUnderlyingIfAllowed];
            }
        }
    });
}

- (void)disengageCurtainAndLock:(const char *)reason {
    [self lockUnderlyingIfAllowed];
    [self dismissCurtainOnly:reason];
}

- (void)onScreenUnlocked {
    if (self.isShuttingDown || _ops.hasBypassFile()) return;

    NSTimeInterval now = _ops.now();
    if (now - _lastDisconnectTime < 3.0) {
        [self log:"Ignoring screenIsUnlocked during 3s disconnect cooldown"];
        return;
    }

    _lastUnlockTime = now;
    BOOL connected = _ops.isVncConnected();
    [self log:"Event: com.apple.screenIsUnlocked (vncConnected=%d)", connected];

    if (connected) {
        __weak typeof(self) weakSelf = self;
        _ops.scheduleAfter(0.5, ^{
            __strong typeof(self) strongSelf = weakSelf;
            if (!strongSelf) return;
            if (!strongSelf.isShuttingDown &&
                !strongSelf->_ops.hasBypassFile() &&
                strongSelf->_ops.isVncConnected()) {
                [strongSelf engageCurtainWithMessage:"Remote Session Active"];
            }
        });
    }
}

- (void)handleWillPowerOff:(NSString *)reason {
    self.isShuttingDown = YES;
    const char *cReason = reason ? [reason UTF8String] : "WillPowerOff";
    [self log:"Event: %s — releasing curtain for clean logout/restart/shutdown", cReason];
    if (self.lockSession != 0 || _ops.findProcessPid("LockScreen") > 0) {
        [self dismissCurtainOnly:cReason];
    }
}

- (void)handleSessionResignActive:(NSString *)reason {
    const char *cReason = reason ? [reason UTF8String] : "SessionResignActive";
    [self log:"Event: %s (lockSession=%d)", cReason, self.lockSession];
}

- (void)handleSessionBecomeActive:(NSString *)reason {
    const char *cReason = reason ? [reason UTF8String] : "SessionBecomeActive";
    [self log:"Event: %s — evaluating state on active console session", cReason];
    [self evaluateState];
}

- (void)showCurtainManually:(const char *)message {
    self.manualShow = YES;
    self.manualHide = NO;
    [self engageCurtainWithMessage:message];
}

- (void)hideCurtainManually {
    self.manualHide = YES;
    self.manualShow = NO;
    if (self.lockSession != 0 || _ops.findProcessPid("LockScreen") > 0) {
        [self dismissCurtainOnly:"manual hide"];
    }
}

- (void)clearManualOverrides {
    self.manualHide = NO;
    self.manualShow = NO;
}

- (void)evaluateState {
    if (self.isShuttingDown) return;

    if (_ops.hasBypassFile()) {
        if (!_ops.isVncConnected()) {
            self.manualShow = NO;
            self.manualHide = NO;
        }
        if (!self.manualShow &&
            (self.lockSession != 0 || _ops.findProcessPid("LockScreen") > 0)) {
            [self dismissCurtainOnly:(_ops.isVncConnected() ? "auto-show paused" : "VNC disconnected")];
        }
        return;
    }

    if (!self.didInitialBootLock) return;

    if (self.dockPid == 0) {
        pid_t dock = _ops.findProcessPid("Dock");
        if (dock > 0) {
            [self watchPid:dock slot:&_dockPid label:"Dock"];
        }
    }

    if (_ops.isVncConnected()) {
        if (self.manualHide) {
            return;
        }
        NSTimeInterval now = _ops.now();
        if (now - _lastDisconnectTime < 3.0 || now - _lastUnlockTime < 0.6) {
            return;
        }

        BOOL onConsole = NO, screenLocked = YES;
        int sessionID = 0;
        _ops.getSessionState(&onConsole, &screenLocked, &sessionID);

        if (onConsole && !screenLocked && sessionID != 0 && _ops.findProcessPid("LockScreen") == 0) {
            [self engageCurtainWithMessage:"Remote Session Active"];
        }
    } else {
        self.manualHide = NO;
        self.manualShow = NO;
        if (self.lockSession != 0 || _ops.findProcessPid("LockScreen") > 0) {
            NSTimeInterval now = _ops.now();
            if (now - _lastDisconnectTime >= 3.0) {
                _lastDisconnectTime = now;
                [self lockUnderlyingIfAllowed];
                [self dismissCurtainOnly:"VNC disconnected"];
            }
        }
    }
}

- (void)performInitialBootLock {
    if (self.isShuttingDown || _ops.hasBypassFile()) return;

    BOOL onConsole = NO, screenLocked = YES;
    int sessionID = 0;
    _ops.getSessionState(&onConsole, &screenLocked, &sessionID);

    pid_t dock = _ops.findProcessPid("Dock");
    if (dock == 0 || !onConsole || sessionID == 0) {
        __weak typeof(self) weakSelf = self;
        _ops.scheduleAfter(1.0, ^{
            [weakSelf performInitialBootLock];
        });
        return;
    }

    [self watchPid:dock slot:&_dockPid label:"Dock"];
    self.didInitialBootLock = YES;

    if (!_ops.isVncConnected()) {
        [self log:"Initial login ready (session=%d, no VNC) — locking console", sessionID];
        [self lockUnderlyingIfAllowed];
    } else if (!screenLocked) {
        [self log:"Initial login ready with active VNC (session=%d) — engaging curtain", sessionID];
        [self engageCurtainWithMessage:"Remote Session Active"];
    }
}

- (void)handleWatchedPidExited:(pid_t)exitedPid {
    if (exitedPid == 0) return;

    if (exitedPid == self.dockPid) {
        [self log:"Event: Dock PID %d exited — logout/shutdown in progress", exitedPid];
        self.dockPid = 0;
        self.isShuttingDown = YES;
        if (self.lockSession != 0 || _ops.findProcessPid("LockScreen") > 0) {
            [self dismissCurtainOnly:"Dock exited (logout)"];
        }
        return;
    }

    if (exitedPid == self.lockScreenPid) {
        [self log:"Event: LockScreen PID %d exited", exitedPid];
        self.lockScreenPid = 0;
        _lastDisconnectTime = _ops.now();

        if (self.lockSession != 0) {
            _ops.stopCurtainSession(self.lockSession);
            self.lockSession = 0;
        }

        __weak typeof(self) weakSelf = self;
        _ops.scheduleAfter(1.0, ^{
            [weakSelf lockUnderlyingIfAllowed];
        });
    }
}

- (void)handleTerminationSignal:(long)sig {
    [self log:"Event: Signal %ld received — releasing curtain", sig];
    self.isShuttingDown = YES;
    if (self.lockSession != 0 || _ops.findProcessPid("LockScreen") > 0) {
        [self dismissCurtainOnly:"SIGTERM/SIGINT"];
    }
}

@end
