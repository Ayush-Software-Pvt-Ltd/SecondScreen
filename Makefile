# SecondScreen build entry points. See README.md.

.PHONY: all mac dmg mac-debug android android-debug test test-mac test-android dist clean

all: dist

mac:
	scripts/build-app.sh release

dmg: mac

mac-debug:
	scripts/build-app.sh debug

android:
	scripts/build-android.sh release

android-debug:
	scripts/build-android.sh debug

test: test-mac test-android

test-mac:
	swift test

test-android:
	scripts/build-android.sh debug

dist: test mac android
	@echo "Release artifacts in dist/"
	@ls -1 dist/*.zip dist/*.dmg dist/*.apk

clean:
	rm -rf .build dist android/app/build android/build
