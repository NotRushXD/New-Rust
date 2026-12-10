# Changes in this version
- Fixed text-to-speech setup aborting on Android (iOS-only call removed) so voices, speaking state and Voice Picker load correctly.
- Continuous listening now restarts after silence/timeouts, not only after speaking.
- Calling another persona's name clearly (e.g. "Hey Kite" while Rust is active) switches persona.
- Importing a backup now re-schedules the real alarms and re-applies background/wake/briefing settings.
- Voice: delete alarm by name, delete calendar event ("delete dentist from calendar").
- Flashlight on/off detection no longer misfires on words containing "on".
- Unit tests no longer block the APK build.
- NEW: Locked-Screen Safety (Settings toggle, ON by default) + setup-guide section on wake word while locked.
- Launcher icon replaced with a recreation of the old Rust icon (white rounded square, blue split-X).
