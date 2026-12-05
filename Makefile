.PHONY: lint format dmg

lint:
	swiftlint lint --strict --cache-path DerivedData/SwiftLint FireVoice FireVoiceTests
	xcrun swift-format lint --strict --recursive FireVoice FireVoiceTests

format:
	xcrun swift-format format --in-place --recursive FireVoice FireVoiceTests

dmg:
	@bash scripts/build-dmg.sh
