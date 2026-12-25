APP_BUNDLE=Curtains.app

all: bundle

clean:
	-rm -rf *.o curtain-daemon test_curtain_daemon $(APP_BUNDLE)

bundle: curtain-daemon Info.plist
	mkdir -p $(APP_BUNDLE)/Contents/MacOS
	cp Info.plist $(APP_BUNDLE)/Contents/Info.plist
	cp curtain-daemon $(APP_BUNDLE)/Contents/MacOS/curtain-daemon

install: bundle
	./install.sh

uninstall:
	./uninstall.sh

curtain-daemon: CurtainCore.m curtain-daemon.m
	cc -Wall -Werror -fobjc-arc CurtainCore.m curtain-daemon.m -framework Cocoa -framework ApplicationServices -o curtain-daemon

test: CurtainCore.m test_curtain_daemon.m
	cc -Wall -Werror -fobjc-arc -fsanitize=address,undefined CurtainCore.m test_curtain_daemon.m -framework Foundation -o test_curtain_daemon
	./test_curtain_daemon
