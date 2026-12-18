SDK = $(shell xcrun --sdk iphoneos --show-sdk-path)
CC = $(shell xcrun --sdk iphoneos --find clang)

all: XiaoHuaBiao.dylib

XiaoHuaBiao.dylib: XiaoHuaBiao.m
	$(CC) -arch arm64 -isysroot $(SDK) -mios-version-min=14.0 \
		-dynamiclib -fobjc-arc -O2 \
		-framework Foundation -framework WebKit -framework UIKit \
		-install_name @executable_path/Frameworks/XiaoHuaBiao.dylib \
		XiaoHuaBiao.m -o XiaoHuaBiao.dylib
	ldid -S XiaoHuaBiao.dylib 2>/dev/null || codesign -f -s - XiaoHuaBiao.dylib 2>/dev/null || true

clean:
	rm -f XiaoHuaBiao.dylib
