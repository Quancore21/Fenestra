Drop iOS (arm64, iphoneos) builds of common cross-platform libraries here, using the SAME file name
the macOS game ships with (e.g. `libSDL2-2.0.0.dylib`, `libglfw.3.dylib`, `libopenal.1.dylib`).
When a converted app contains a dylib with that name, Fenestra swaps in your iOS build, so the game
talks to UIKit through SDL/GLFW's own iOS backend instead of needing AppKit at all.
This is the fastest route to a running game. Files in this folder are copied into
LiveContainer.app/Fenestra/Replacements by the CI script.
