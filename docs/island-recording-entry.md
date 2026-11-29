# Mac recording entry

The Island opens `app.mitama.os.mac.menu://record` in mitama.app to start or stop recording. When that URL handler is unavailable, it shows guidance to open mitama instead of starting an Island microphone session. An already enabled legacy ambient session can still be stopped from the header.

The Settings voice section uses the same recording action. Island hold-to-talk request transcription and its preference have been removed. Text handoffs remain available for other Island features.

`VoiceCommandSession` remains for answering pending permission/question cards and Linkstart. It does not create new requests. Ambient recording and `AmbientLiveTranscription` remain opt-in; both default to off. Existing explicitly saved preferences are preserved.
