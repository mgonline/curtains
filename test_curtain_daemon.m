#import <Foundation/Foundation.h>
#import "CurtainCore.h"
#include <assert.h>
#include <stdio.h>

@interface ScheduledTask : NSObject
@property (nonatomic, assign) NSTimeInterval fireAt;
@property (nonatomic, copy) dispatch_block_t block;
@end
@implementation ScheduledTask
@end

static BOOL gBypass = NO;
static BOOL gVncConnected = NO;
static pid_t gDockPid = 100;
static pid_t gVncPid = 0;
static pid_t gLockScreenPid = 0;
static BOOL gOnConsole = YES;
static BOOL gScreenLocked = NO;
static int gSessionId = 256;
static int gNextLockSession = 500;

static int gLockCalls = 0;
static int gStartCurtainCalls = 0;
static int gStopCurtainCalls = 0;
static int gLastStoppedSession = 0;
static NSTimeInterval gNow = 1000.0;
static NSMutableArray<ScheduledTask *> *gTimers = nil;

static void reset_mocks(void) {
    gBypass = NO;
    gVncConnected = NO;
    gDockPid = 100;
    gVncPid = 0;
    gLockScreenPid = 0;
    gOnConsole = YES;
    gScreenLocked = NO;
    gSessionId = 256;
    gNextLockSession = 500;
    gLockCalls = 0;
    gStartCurtainCalls = 0;
    gStopCurtainCalls = 0;
    gLastStoppedSession = 0;
    gNow = 1000.0;
    gTimers = [NSMutableArray array];
}

static BOOL mock_has_bypass(void) { return gBypass; }
static BOOL mock_is_vnc_connected(void) { return gVncConnected; }

static pid_t mock_find_pid(const char *prefix) {
    if (strcmp(prefix, "Dock") == 0) return gDockPid;
    if (strcmp(prefix, "ScreensharingAgent") == 0) return gVncPid;
    if (strcmp(prefix, "LockScreen") == 0) return gLockScreenPid;
    return 0;
}

static void mock_get_session(BOOL *onConsole, BOOL *screenLocked, int *sessionID) {
    *onConsole = gOnConsole;
    *screenLocked = gScreenLocked;
    *sessionID = gSessionId;
}

static void mock_lock(void) {
    gLockCalls++;
    gScreenLocked = YES;
}

static int mock_start_curtain(int currentSession, const char *message) {
    (void)currentSession; (void)message;
    gStartCurtainCalls++;
    gLockScreenPid = 300;
    return gNextLockSession++;
}

static void mock_stop_curtain(int lockSession) {
    gStopCurtainCalls++;
    gLastStoppedSession = lockSession;
    gLockScreenPid = 0;
}

static BOOL mock_watch_pid(pid_t pid) { (void)pid; return YES; }
static NSTimeInterval mock_now(void) { return gNow; }

static void mock_schedule(NSTimeInterval delay, dispatch_block_t block) {
    ScheduledTask *t = [[ScheduledTask alloc] init];
    t.fireAt = gNow + delay;
    t.block = block;
    [gTimers addObject:t];
}

static void advance_time(NSTimeInterval delta) {
    NSTimeInterval target = gNow + delta;
    while (YES) {
        ScheduledTask *earliest = nil;
        for (ScheduledTask *t in gTimers) {
            if (t.fireAt <= target && (!earliest || t.fireAt < earliest.fireAt)) {
                earliest = t;
            }
        }
        if (!earliest) break;
        [gTimers removeObject:earliest];
        gNow = earliest.fireAt;
        earliest.block();
    }
    gNow = target;
}

static CurtainController *make_controller(void) {
    CurtainOps ops = {
        .hasBypassFile = mock_has_bypass,
        .isVncConnected = mock_is_vnc_connected,
        .findProcessPid = mock_find_pid,
        .getSessionState = mock_get_session,
        .lockUnderlyingSession = mock_lock,
        .startCurtainSession = mock_start_curtain,
        .stopCurtainSession = mock_stop_curtain,
        .watchPid = mock_watch_pid,
        .now = mock_now,
        .scheduleAfter = mock_schedule,
        .logMsg = NULL,
    };
    return [[CurtainController alloc] initWithOps:&ops];
}

static void test_boot_lock_waits_for_dock_and_locks(void) {
    reset_mocks();
    gDockPid = 0;
    CurtainController *c = make_controller();
    [c performInitialBootLock];
    assert(!c.didInitialBootLock);
    assert(gLockCalls == 0);

    gDockPid = 100;
    advance_time(1.0);
    assert(c.didInitialBootLock);
    assert(gLockCalls == 1);
    assert(gStartCurtainCalls == 0);
}

static void test_unlock_with_vnc_engages_curtain_and_disconnect_locks(void) {
    reset_mocks();
    CurtainController *c = make_controller();
    [c performInitialBootLock];
    assert(gLockCalls == 1);

    /* Remote user connects and unlocks */
    gVncConnected = YES;
    gVncPid = 200;
    gScreenLocked = NO;
    [c onScreenUnlocked];
    advance_time(0.5);
    assert(gStartCurtainCalls == 1);
    assert(c.lockSession == 500);
    advance_time(0.4);
    assert(c.lockScreenPid == 300);

    /* VNC disconnects -> LockScreen exits -> 1s later underlying session locks */
    gVncConnected = NO;
    gLockScreenPid = 0;
    [c handleWatchedPidExited:300];
    assert(gStopCurtainCalls == 1);
    assert(gLastStoppedSession == 500);
    assert(c.lockSession == 0);
    assert(gLockCalls == 1);

    advance_time(1.0);
    assert(gLockCalls == 2);
}

static void test_closing_screensharing_app_while_agent_lingers(void) {
    reset_mocks();
    CurtainController *c = make_controller();
    [c performInitialBootLock];

    /* Connect & unlock, then Screen Sharing.app closes while ScreensharingAgent PID 200 stays alive */
    gVncConnected = YES;
    gVncPid = 200;
    gScreenLocked = NO;
    [c onScreenUnlocked];
    advance_time(1.0);
    assert(c.lockScreenPid == 300);
    int locksBefore = gLockCalls;

    /* TCP 5900 drops even though ScreensharingAgent (200) is still running and startCurtain returned 0 case */
    gVncConnected = NO;
    [c evaluateState];
    assert(gLockCalls == locksBefore + 1);
    assert(gStopCurtainCalls == 1);
    assert(gLockScreenPid == 0);
}

static void test_vnc_connects_while_already_unlocked(void) {
    reset_mocks();
    CurtainController *c = make_controller();
    [c performInitialBootLock];

    /* User unlocks locally, then VNC connects later */
    gScreenLocked = NO;
    gVncConnected = YES;
    gVncPid = 200;
    [c evaluateState];
    assert(gStartCurtainCalls == 1);
    advance_time(0.4);
    assert(c.lockScreenPid == 300);
}

static void test_logout_dock_exit_does_not_hang_or_lock(void) {
    reset_mocks();
    CurtainController *c = make_controller();
    [c performInitialBootLock];
    gVncConnected = YES;
    gVncPid = 200;
    gScreenLocked = NO;
    [c onScreenUnlocked];
    advance_time(1.0);
    assert(c.lockScreenPid == 300);
    int locksBeforeLogout = gLockCalls;

    /* Logout begins: Dock exits while curtain is active */
    gDockPid = 0;
    [c handleWatchedPidExited:100];
    assert(c.isShuttingDown);
    assert(gStopCurtainCalls == 1);
    assert(c.lockSession == 0);

    /* Even if LockScreen/VNC exit right after, must NOT call SACLockScreenImmediate */
    gVncConnected = NO;
    gLockScreenPid = 0;
    [c handleWatchedPidExited:300];
    gVncPid = 0;
    [c handleWatchedPidExited:200];
    advance_time(2.0);
    assert(gLockCalls == locksBeforeLogout);
}

static void test_will_power_off_prevents_lock_on_lockscreen_exit(void) {
    reset_mocks();
    CurtainController *c = make_controller();
    [c performInitialBootLock];
    gVncConnected = YES;
    gVncPid = 200;
    gScreenLocked = NO;
    [c onScreenUnlocked];
    advance_time(1.0);
    int locksBefore = gLockCalls;

    /* LockScreen exits first during shutdown, then WillPowerOff arrives within 1s */
    gVncConnected = NO;
    gLockScreenPid = 0;
    [c handleWatchedPidExited:300];
    advance_time(0.3);
    [c handleWillPowerOff:@"NSWorkspaceWillPowerOffNotification"];
    advance_time(1.0);
    assert(gLockCalls == locksBefore);
}

static void test_fast_user_switching_resumes_daemon(void) {
    reset_mocks();
    CurtainController *c = make_controller();
    [c performInitialBootLock];

    [c handleSessionResignActive:@"SessionDidResignActive"];
    assert(!c.isShuttingDown);

    [c handleSessionBecomeActive:@"SessionDidBecomeActive"];

    gVncConnected = YES;
    gVncPid = 200;
    gScreenLocked = NO;
    [c evaluateState];
    assert(gStartCurtainCalls == 1);
}

static void test_orphan_lockscreen_cleanup_locks_if_vnc_gone(void) {
    reset_mocks();
    CurtainController *c = make_controller();
    [c performInitialBootLock];
    int locksBefore = gLockCalls;

    gVncConnected = YES;
    gVncPid = 200;
    gScreenLocked = NO;
    [c onScreenUnlocked];
    advance_time(0.5);
    assert(gStartCurtainCalls == 1);

    /* Simulate LockScreen failing to persist and VNC already disconnected */
    gLockScreenPid = 0;
    gVncConnected = NO;
    gVncPid = 0;
    advance_time(0.4);
    assert(gStopCurtainCalls == 1);
    assert(c.lockSession == 0);
    assert(gLockCalls == locksBefore + 1);
}

static void test_manual_hide_stays_hidden_until_disconnect(void) {
    reset_mocks();
    CurtainController *c = make_controller();
    [c performInitialBootLock];

    gVncConnected = YES;
    gScreenLocked = NO;
    [c onScreenUnlocked];
    advance_time(1.0);
    assert(c.lockScreenPid == 300);
    int locksBefore = gLockCalls;

    /* Manual hide dismisses curtain without locking, and evaluateState does not re-show */
    [c hideCurtainManually];
    assert(c.manualHide);
    assert(gLockScreenPid == 0);
    assert(gLockCalls == locksBefore);

    advance_time(5.0);
    [c evaluateState];
    assert(gLockScreenPid == 0);

    /* Next disconnect resets manualHide, so subsequent session auto-curtains again */
    gVncConnected = NO;
    [c evaluateState];
    assert(!c.manualHide);

    gVncConnected = YES;
    [c evaluateState];
    assert(gStartCurtainCalls == 2);
}

static void test_manual_show_works_while_auto_show_paused(void) {
    reset_mocks();
    CurtainController *c = make_controller();
    [c performInitialBootLock];

    gBypass = YES;
    gVncConnected = YES;
    gScreenLocked = NO;
    [c evaluateState];
    assert(gStartCurtainCalls == 0);

    /* Manual show works even while Auto-Show is paused */
    [c showCurtainManually:"Remote Session Active"];
    assert(c.manualShow);
    assert(gStartCurtainCalls == 1);
    advance_time(2.0);
    [c evaluateState];
    assert(gLockScreenPid == 300);

    /* Pausing Auto-Show after clearManualOverrides dismisses manual curtain */
    [c clearManualOverrides];
    [c evaluateState];
    assert(!c.manualShow);
    assert(gLockScreenPid == 0);

    /* Resuming Auto-Show after clearManualOverrides re-engages curtain */
    gBypass = NO;
    [c clearManualOverrides];
    [c evaluateState];
    assert(gStartCurtainCalls == 2);

    /* Disconnect resets manualShow and dismisses curtain */
    gVncConnected = NO;
    [c evaluateState];
    assert(!c.manualShow);
    assert(gLockScreenPid == 0);
}

int main(void) {
    @autoreleasepool {
        test_boot_lock_waits_for_dock_and_locks();
        test_unlock_with_vnc_engages_curtain_and_disconnect_locks();
        test_closing_screensharing_app_while_agent_lingers();
        test_vnc_connects_while_already_unlocked();
        test_logout_dock_exit_does_not_hang_or_lock();
        test_will_power_off_prevents_lock_on_lockscreen_exit();
        test_fast_user_switching_resumes_daemon();
        test_orphan_lockscreen_cleanup_locks_if_vnc_gone();
        test_manual_hide_stays_hidden_until_disconnect();
        test_manual_show_works_while_auto_show_paused();
        printf("All 10 curtain-daemon tests passed.\n");
    }
    return 0;
}
