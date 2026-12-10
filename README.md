# CDRevive iOS team voice (CI)

GitHub Actions builds `CDRTeamVoice.dylib` (arm64, iOS 15+) on a macOS runner from `voice/`.
Download the `CDRTeamVoice-dylib` artifact and pass it to `prepare_ipa.py` to make the voice IPA.
The game IPA itself is never uploaded here.
