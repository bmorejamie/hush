APP_NAME := Hush
VERSION  := 1.0.4
DIST     := dist
APP_DIR  := $(DIST)/$(APP_NAME).app
ZIP_FILE := $(DIST)/$(APP_NAME)-$(VERSION).zip
INSTALL_DIR := $(HOME)/Applications
SIGN_IDENTITY ?= -

.PHONY: app install zip clean

app:
	swift build -c release --build-system native --disable-sandbox
	rm -rf "$(APP_DIR)"
	mkdir -p "$(APP_DIR)/Contents/MacOS" "$(APP_DIR)/Contents/Resources"
	cp .build/release/Hush "$(APP_DIR)/Contents/MacOS/Hush"
	cp Resources/Info.plist "$(APP_DIR)/Contents/Info.plist"
	codesign --force --deep --sign "$(SIGN_IDENTITY)" --identifier dev.jjux.hush "$(APP_DIR)"
	@echo "Built $(APP_DIR)"

install: app
	mkdir -p "$(INSTALL_DIR)"
	rm -rf "$(INSTALL_DIR)/$(APP_NAME).app"
	cp -R "$(APP_DIR)" "$(INSTALL_DIR)/$(APP_NAME).app"
	@echo "Installed to $(INSTALL_DIR)/$(APP_NAME).app"

zip: app
	rm -f "$(ZIP_FILE)"
	ditto -c -k --keepParent "$(APP_DIR)" "$(ZIP_FILE)"
	@echo "Packaged $(ZIP_FILE)"

clean:
	rm -rf .build "$(DIST)"
