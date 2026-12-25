#import <Foundation/Foundation.h>

typedef struct {
    BOOL (*hasBypassFile)(void);
    BOOL (*isVncConnected)(void);
    pid_t (*findProcessPid)(const char *prefix);
    void (*getSessionState)(BOOL *onConsole, BOOL *screenLocked, int *sessionID);
    void (*lockUnderlyingSession)(void);
    int (*startCurtainSession)(int currentSession, const char *message);
    void (*stopCurtainSession)(int lockSession);
    void (*watchPid)(pid_t pid, void *context);
    NSTimeInterval (*now)(void);
    void (*scheduleAfter)(NSTimeInterval delaySeconds, dispatch_block_t block);
    void (*logMsg)(const char *msg);
} CurtainOps;

@interface CurtainController : NSObject

@property (nonatomic, assign, readonly) int lockSession;
@property (nonatomic, assign, readonly) pid_t lockScreenPid;
@property (nonatomic, assign, readonly) pid_t vncPid;
@property (nonatomic, assign, readonly) pid_t dockPid;
@property (nonatomic, assign, readonly) BOOL isShuttingDown;
@property (nonatomic, assign, readonly) BOOL sessionInactive;
@property (nonatomic, assign, readonly) BOOL didInitialBootLock;

- (instancetype)initWithOps:(const CurtainOps *)ops;

- (void)performInitialBootLock;
- (void)onScreenUnlocked;
- (void)evaluateState;

- (void)handleWillPowerOff:(NSString *)reason;
- (void)handleSessionResignActive:(NSString *)reason;
- (void)handleSessionBecomeActive:(NSString *)reason;
- (void)handleWatchedPidExited:(pid_t)exitedPid;
- (void)handleTerminationSignal:(long)sig;

- (void)engageCurtainWithMessage:(const char *)message;
- (void)disengageCurtainAndLock:(const char *)reason;

@end
