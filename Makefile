APP_NAME := Wakamurasaki
BUNDLE_NAME := $(APP_NAME).app
BUILD_DIR := build
APP_BUNDLE := $(BUILD_DIR)/$(BUNDLE_NAME)
INSTALL_DIR := $(HOME)/Library/Input Methods
MODEL_DIR := Resources/Model
HF_REPO := https://huggingface.co/Miwa-Keita/zenz-v3.5-xsmall/resolve/main

SWIFT_BUILD_FLAGS := -c release --disable-sandbox

.PHONY: all model build app install uninstall test cli clean

all: app

model:
	@mkdir -p "$(MODEL_DIR)"
	@for f in config.json vocab.json merges.txt tokenizer_config.json special_tokens_map.json model.safetensors; do \
		if [ ! -f "$(MODEL_DIR)/$$f" ]; then \
			echo "[若紫] Downloading $$f from Hugging Face..."; \
			curl -fL "$(HF_REPO)/$$f" -o "$(MODEL_DIR)/$$f"; \
		fi; \
	done
	@if [ ! -f "$(MODEL_DIR)/system_dictionary.bin" ]; then \
		python3 Scripts/build_system_dict.py --mozc-dir "$(BUILD_DIR)/mozc_oss" --output "$(MODEL_DIR)/system_dictionary.bin"; \
	fi

build: model
	swift build $(SWIFT_BUILD_FLAGS)

app: build
	@echo "[若紫] Packaging $(APP_BUNDLE)..."
	@rm -rf "$(APP_BUNDLE)"
	@mkdir -p "$(APP_BUNDLE)/Contents/MacOS"
	@mkdir -p "$(APP_BUNDLE)/Contents/Resources/Model"
	@mkdir -p "$(APP_BUNDLE)/Contents/Resources/ja.lproj"
	@mkdir -p "$(APP_BUNDLE)/Contents/Resources/en.lproj"
	@cp ".build/release/$(APP_NAME)" "$(APP_BUNDLE)/Contents/MacOS/$(APP_NAME)"
	@chmod +x "$(APP_BUNDLE)/Contents/MacOS/$(APP_NAME)"
	@cp "Resources/Info.plist" "$(APP_BUNDLE)/Contents/Info.plist"
	@cp "Resources/AppIcon.icns" "$(APP_BUNDLE)/Contents/Resources/AppIcon.icns"
	@cp "Resources/wakamurasakiTemplate.tiff" "$(APP_BUNDLE)/Contents/Resources/wakamurasakiTemplate.tiff"
	@cp "Resources/wakamurasakiEnTemplate.tiff" "$(APP_BUNDLE)/Contents/Resources/wakamurasakiEnTemplate.tiff"
	@cp "Resources/ja.lproj/InfoPlist.strings" "$(APP_BUNDLE)/Contents/Resources/ja.lproj/InfoPlist.strings"
	@cp "Resources/en.lproj/InfoPlist.strings" "$(APP_BUNDLE)/Contents/Resources/en.lproj/InfoPlist.strings"
	@cp $(MODEL_DIR)/config.json $(MODEL_DIR)/vocab.json $(MODEL_DIR)/merges.txt $(MODEL_DIR)/tokenizer_config.json $(MODEL_DIR)/special_tokens_map.json $(MODEL_DIR)/model.safetensors $(MODEL_DIR)/system_dictionary.bin "$(APP_BUNDLE)/Contents/Resources/Model/"
	@codesign --force --deep --sign - "$(APP_BUNDLE)"
	@echo "[若紫] Built $(APP_BUNDLE) successfully."

install: app
	@echo "[若紫] Installing to $(INSTALL_DIR)/$(BUNDLE_NAME)..."
	@mkdir -p "$(INSTALL_DIR)"
	@rm -rf "$(INSTALL_DIR)/$(BUNDLE_NAME)"
	@cp -R "$(APP_BUNDLE)" "$(INSTALL_DIR)/$(BUNDLE_NAME)"
	@codesign --force --deep --sign - "$(INSTALL_DIR)/$(BUNDLE_NAME)"
	@/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$(INSTALL_DIR)/$(BUNDLE_NAME)" || true
	@killall "$(APP_NAME)" 2>/dev/null || true
	@killall TextInputMenuAgent 2>/dev/null || true
	@echo "[若紫] Installed! Open 'システム設定 > キーボード > 入力ソース > 編集 > +' から「日本語 > 若紫」を追加してください。"

uninstall:
	@killall "$(APP_NAME)" 2>/dev/null || true
	@rm -rf "$(INSTALL_DIR)/$(BUNDLE_NAME)"
	@echo "[若紫] Uninstalled $(INSTALL_DIR)/$(BUNDLE_NAME)."

test: model
	swift test $(SWIFT_BUILD_FLAGS)

cli: build
	./.build/release/wakamurasaki-cli --bench

clean:
	swift package clean
	rm -rf "$(BUILD_DIR)"
