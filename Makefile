# Makefile for libscrtlhook.dylib — StarCraft Remastered RTL enabler.
#
# The host process (StarCraft) is x86_64 (runs under Rosetta on Apple
# Silicon). DYLD_INSERT_LIBRARIES requires the inserted dylib to match
# the host's architecture exactly, so we always build x86_64 — even
# when ‘make‘ itself is running on arm64.

TARGET     := libscrtlhook.dylib
SRC_DIR    := src
INCLUDE    := include
BUILD_DIR  := build

CC         := clang

# x86_64 dylib, ObjC ARC, ObjC method calls go through the runtime,
# fno-common to keep symbol resolution boring, hidden visibility so
# only the interpose entries leak out.
CFLAGS     := -arch x86_64 \
              -fobjc-arc \
              -O2 -g \
              -Wall -Wextra -Wno-unused-parameter \
              -fno-common \
              -fvisibility=hidden \
              -I$(INCLUDE) \
              -mmacosx-version-min=10.14

LDFLAGS    := -arch x86_64 \
              -dynamiclib \
              -framework Foundation \
              -framework CoreFoundation \
              -framework IOKit \
              -mmacosx-version-min=10.14 \
              -Wl,-install_name,@rpath/$(TARGET)

SRCS       := $(SRC_DIR)/init.m \
              $(SRC_DIR)/hook_iokit.m \
              $(SRC_DIR)/logging.c

OBJS       := $(patsubst $(SRC_DIR)/%.m,$(BUILD_DIR)/%.o,$(filter %.m,$(SRCS))) \
              $(patsubst $(SRC_DIR)/%.c,$(BUILD_DIR)/%.o,$(filter %.c,$(SRCS)))

.PHONY: all clean sign install uninstall reinstall

all: $(TARGET)

# Install: bake the hook into StarCraft via LC_LOAD_WEAK_DYLIB patch.
install: $(TARGET)
	./install.sh

# Uninstall: restore the original Blizzard-signed binary.
uninstall:
	./uninstall.sh

# Iterative development: rebuild dylib, copy into bundle, re-sign.
# Skips the binary patching step (the LC entry already points at our
# dylib in the bundle, so we just need to update the file there).
reinstall: $(TARGET)
	@if [ ! -f /Applications/StarCraft/x86_64/StarCraft.original ]; then \
		echo "error: not installed (no StarCraft.original backup found)." >&2; \
		echo "       Run './install.sh' first." >&2; \
		exit 1; \
	fi
	cp -p $(TARGET) /Applications/StarCraft/x86_64/StarCraft.app/Contents/Frameworks/$(TARGET)
	codesign --force --sign - /Applications/StarCraft/x86_64/StarCraft.app/Contents/Frameworks/$(TARGET)
	@echo "[reinstall] dylib refreshed in bundle"

$(BUILD_DIR):
	@mkdir -p $@

$(BUILD_DIR)/%.o: $(SRC_DIR)/%.m | $(BUILD_DIR)
	$(CC) $(CFLAGS) -c $< -o $@

$(BUILD_DIR)/%.o: $(SRC_DIR)/%.c | $(BUILD_DIR)
	$(CC) $(CFLAGS) -c $< -o $@

$(TARGET): $(OBJS)
	$(CC) $(LDFLAGS) $^ -o $@
	# Ad-hoc sign so dyld is happy. The host binary has no library
	# validation, so any signature (or none) works — but signing keeps
	# Gatekeeper / extended attributes tidy.
	codesign --force --sign - $@
	@echo
	@echo "Built $(TARGET):"
	@file $@
	@echo
	@echo "Symbols (top of __TEXT,__interpose tables, sanity check):"
	@otool -s __DATA __interpose $@ | head -10 || true

sign:
	codesign --force --sign - $(TARGET)

clean:
	rm -rf $(BUILD_DIR) $(TARGET)
