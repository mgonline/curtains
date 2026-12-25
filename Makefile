DAEMON_BIN_DIR=$(HOME)/Work/bin
LAUNCH_AGENTS_DIR=$(HOME)/Library/LaunchAgents
PLIST_NAME=com.local.curtaindaemon.plist

all: curtain-daemon

clean:
	-rm -f *.o curtain-daemon test_curtain_daemon

install: curtain-daemon
	install -d $(DAEMON_BIN_DIR) $(LAUNCH_AGENTS_DIR)
	install curtain-daemon $(DAEMON_BIN_DIR)/curtain-daemon
	sed 's|\$$HOME|$(HOME)|g' $(PLIST_NAME) > $(LAUNCH_AGENTS_DIR)/$(PLIST_NAME)

curtain-daemon: CurtainCore.m curtain-daemon.m
	cc -Wall -Werror -fobjc-arc CurtainCore.m curtain-daemon.m -framework Cocoa -framework ApplicationServices -o curtain-daemon

test: CurtainCore.m test_curtain_daemon.m
	cc -Wall -Werror -fobjc-arc -fsanitize=address,undefined CurtainCore.m test_curtain_daemon.m -framework Foundation -o test_curtain_daemon
	./test_curtain_daemon
