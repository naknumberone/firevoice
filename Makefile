.PHONY: lint format

lint:
	swiftlint lint --strict --cache-path DerivedData/SwiftLint FireVoice FireVoiceTests
	xcrun swift-format lint --strict --recursive FireVoice FireVoiceTests

format:
	xcrun swift-format format --in-place --recursive FireVoice FireVoiceTests
