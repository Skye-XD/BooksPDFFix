TARGET := iphone:clang:16.5:15.0
ARCHS = arm64
THEOS_PACKAGE_SCHEME = rootless
THEOS_PLATFORM_DEB_COMPRESSION_TYPE = gzip
INSTALL_TARGET_PROCESSES = Books

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = BooksPDFFix
BooksPDFFix_FILES = Tweak.x Compactor.cpp
BooksPDFFix_CFLAGS = -fobjc-arc
# qpdf 11.9.1 and libjpeg-turbo 3.0.4, built as static arm64 libraries (see vendor/README)
BooksPDFFix_CCFLAGS = -std=c++17 -DPOINTERHOLDER_TRANSITION=4 -Ivendor/include
BooksPDFFix_LDFLAGS = -Lvendor/lib -lqpdf -ljpeg -lz -lc++
BooksPDFFix_FRAMEWORKS = Foundation UIKit PDFKit

include $(THEOS_MAKE_PATH)/tweak.mk
