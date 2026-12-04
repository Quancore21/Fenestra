# Symbol gaps — static factory report

Target: `C:\Users\Admin\Downloads\Baldis.Basics.Plus.v0.14.6.MacOS-U2B\BALDI.app`.  Imports are grouped by the framework the two-level
ordinal binds to; tiers: **shim-real** (hand-written code), **shim-stub** (weak stub /
overlay forwarding — resolves but does not behave), **unknown** (real iOS framework —
macOS-only symbols here are device blockers).

5 images parsed, 1523 undefined imports.

## Per-library summary

| library | tier | imports | shim-real | shim-stub | unknown |
|---|---|---|---|---|---|
| libSystem | unknown — binds to the real iOS framework | 487 | 10 | 0 | 477 |
| unknown | unknown — binds to the real iOS framework | 343 | 9 | 0 | 334 |
| libc++ | unknown — binds to the real iOS framework | 90 | 0 | 0 | 90 |
| CoreFoundation | unknown — binds to the real iOS framework | 83 | 3 | 14 | 66 |
| IOKit | unknown — binds to the real iOS framework | 50 | 0 | 0 | 50 |
| libobjc | unknown — binds to the real iOS framework | 34 | 0 | 2 | 32 |
| CoreVideo | overlay (re-export + transparent forwarding) | 33 | 0 | 0 | 33 |
| CoreGraphics | overlay (re-export + transparent forwarding) | 32 | 1 | 0 | 31 |
| AVFoundation | overlay (re-export + transparent forwarding) | 27 | 0 | 11 | 16 |
| AppKit | shim (real code + weak stubs) | 26 | 8 | 13 | 5 |
| Foundation | unknown — binds to the real iOS framework | 25 | 2 | 11 | 12 |
| OpenGL | stub framework (log + return 0) | 19 | 0 | 0 | 19 |
| CoreMedia | unknown — binds to the real iOS framework | 18 | 0 | 0 | 18 |
| Security | overlay (re-export + transparent forwarding) | 16 | 0 | 0 | 16 |
| Carbon | stub framework (log + return 0) | 11 | 0 | 0 | 11 |
| AudioUnit | redirected to AudioToolbox by the converter (iOS AudioUnit lives there; the API surface matches) | 10 | 0 | 0 | 10 |
| CoreAudio | unknown — binds to the real iOS framework | 8 | 0 | 0 | 8 |
| CoreServices | overlay (re-export + transparent forwarding) | 8 | 0 | 0 | 8 |
| libz | unknown — binds to the real iOS framework | 8 | 0 | 0 | 8 |
| CFNetwork | unknown — binds to the real iOS framework | 6 | 0 | 0 | 6 |
| IOSurface | unknown — binds to the real iOS framework | 5 | 0 | 0 | 5 |
| GameController | unknown — binds to the real iOS framework | 3 | 0 | 1 | 2 |
| MediaToolbox | unknown — binds to the real iOS framework | 3 | 0 | 0 | 3 |
| libiconv | unknown — binds to the real iOS framework | 3 | 0 | 0 | 3 |
| QuartzCore | unknown — binds to the real iOS framework | 2 | 0 | 1 | 1 |
| SystemConfiguration | unknown — binds to the real iOS framework | 2 | 0 | 0 | 2 |
| libcharset | unknown — binds to the real iOS framework | 1 | 0 | 0 | 1 |

## Batch 1 — window / events / lifecycle (first-frame gate)


### window/screen (2)

`_NSApplicationDidChangeScreenParametersNotification`, `_OBJC_CLASS_$_NSScreen`

### events (4)

`_NSTextInputContextKeyboardSelectionDidChangeNotification`, `_OBJC_CLASS_$_NSCursor`, `_OBJC_CLASS_$_NSEvent`, `_OBJC_CLASS_$_NSTrackingArea`

### views/drawing (6)

`_NSCalibratedRGBColorSpace`, `_OBJC_CLASS_$_NSBitmapImageRep`, `_OBJC_CLASS_$_NSColor`, `_OBJC_CLASS_$_NSImage`, `_OBJC_CLASS_$_NSViewController`, `_OBJC_METACLASS_$_NSViewController`

### app lifecycle (2)

`_NSApplicationDidBecomeActiveNotification`, `_OBJC_CLASS_$_NSWorkspace`

### panels/dialogs (1)

`_OBJC_CLASS_$_NSOpenGLContext`

### peripheral/other (3)

`_NSPasteboardTypeString`, `_OBJC_CLASS_$_NSInputManager`, `_OBJC_CLASS_$_NSPasteboard`

## Libraries binding to real iOS frameworks (no shim, stub or overlay)

### libSystem — 487 imports (10 already implemented in shims)

`_CCRandomGenerateBytes`, `_CC_SHA1`, `_CC_SHA256_Final`, `_CC_SHA256_Init`, `_CC_SHA256_Update`, `_NDR_record`, `_OSAtomicAdd32Barrier`, `_OSAtomicAdd64Barrier`, `_OSAtomicCompareAndSwap32Barrier`, `_OSAtomicCompareAndSwapPtrBarrier`, `_OSMemoryBarrier`, `_OSSpinLockLock`, `_OSSpinLockUnlock`, `__Block_object_assign`, `__Block_object_dispose`, `__DefaultRuneLocale`, `__NSConcreteGlobalBlock`, `__NSConcreteStackBlock`, `__NSGetArgc`, `__NSGetArgv`, `__NSGetEnviron`, `__NSGetExecutablePath`, `__Unwind_Resume`, `___assert_rtn`, `___chkstk_darwin`, `___cxa_atexit`, `___darwin_check_fd_set_overflow`, `___error`, `___exp10f`, `___maskrune`, `___mb_cur_max`, `___memcpy_chk`, `___memmove_chk`, `___memset_chk`, `___sincos_stret`, `___sincosf_stret`, `___sprintf_chk`, `___stack_chk_fail`, `___stack_chk_guard`, `___stderrp`, `… 447 more`

### libc++ — 90 imports

`__ZNKSt3__112basic_stringIcNS_11char_traitsIcEENS_9allocatorIcEEE7compareEmmPKcm`, `__ZNKSt3__119__shared_weak_count13__get_deleterERKSt9type_info`, `__ZNKSt3__120__vector_base_commonILb1EE20__throw_length_errorEv`, `__ZNKSt3__120__vector_base_commonILb1EE20__throw_out_of_rangeEv`, `__ZNKSt3__121__basic_string_commonILb1EE20__throw_length_errorEv`, `__ZNKSt3__123__match_any_but_newlineIcE6__execERNS_7__stateIcEE`, `__ZNKSt3__16locale4nameEv`, `__ZNKSt3__16locale9use_facetERNS0_2idE`, `__ZNKSt3__18ios_base6getlocEv`, `__ZNSt3__111this_thread9sleep_forERKNS_6chrono8durationIxNS_5ratioILl1ELl1000000000EEEEE`, `__ZNSt3__112basic_stringIcNS_11char_traitsIcEENS_9allocatorIcEEE5eraseEmm`, `__ZNSt3__112basic_stringIcNS_11char_traitsIcEENS_9allocatorIcEEE6resizeEmc`, `__ZNSt3__112basic_stringIcNS_11char_traitsIcEENS_9allocatorIcEEE9__grow_byEmmmmmm`, `__ZNSt3__112basic_stringIcNS_11char_traitsIcEENS_9allocatorIcEEE9push_backEc`, `__ZNSt3__112basic_stringIcNS_11char_traitsIcEENS_9allocatorIcEEEC1ERKS5_`, `__ZNSt3__112basic_stringIcNS_11char_traitsIcEENS_9allocatorIcEEEaSERKS5_`, `__ZNSt3__112basic_stringIcNS_11char_traitsIcEENS_9allocatorIcEEEaSEc`, `__ZNSt3__113basic_istreamIcNS_11char_traitsIcEEED0Ev`, `__ZNSt3__113basic_istreamIcNS_11char_traitsIcEEED1Ev`, `__ZNSt3__113basic_ostreamIcNS_11char_traitsIcEEE6sentryC1ERS3_`, `__ZNSt3__113basic_ostreamIcNS_11char_traitsIcEEE6sentryD1Ev`, `__ZNSt3__113basic_ostreamIcNS_11char_traitsIcEEED0Ev`, `__ZNSt3__113basic_ostreamIcNS_11char_traitsIcEEED1Ev`, `__ZNSt3__113basic_ostreamIcNS_11char_traitsIcEEED2Ev`, `__ZNSt3__113basic_ostreamIcNS_11char_traitsIcEEElsEi`, `__ZNSt3__113basic_ostreamIcNS_11char_traitsIcEEElsEj`, `__ZNSt3__114basic_iostreamIcNS_11char_traitsIcEEED0Ev`, `__ZNSt3__114basic_iostreamIcNS_11char_traitsIcEEED1Ev`, `__ZNSt3__114basic_iostreamIcNS_11char_traitsIcEEED2Ev`, `__ZNSt3__115__get_classnameEPKcb`, `__ZNSt3__115basic_streambufIcNS_11char_traitsIcEEE4syncEv`, `__ZNSt3__115basic_streambufIcNS_11char_traitsIcEEE5imbueERKNS_6localeE`, `__ZNSt3__115basic_streambufIcNS_11char_traitsIcEEE5uflowEv`, `__ZNSt3__115basic_streambufIcNS_11char_traitsIcEEE6setbufEPcl`, `__ZNSt3__115basic_streambufIcNS_11char_traitsIcEEE6xsgetnEPcl`, `__ZNSt3__115basic_streambufIcNS_11char_traitsIcEEE6xsputnEPKcl`, `__ZNSt3__115basic_streambufIcNS_11char_traitsIcEEE7seekoffExNS_8ios_base7seekdirEj`, `__ZNSt3__115basic_streambufIcNS_11char_traitsIcEEE7seekposENS_4fposI11__mbstate_tEEj`, `__ZNSt3__115basic_streambufIcNS_11char_traitsIcEEE9pbackfailEi`, `__ZNSt3__115basic_streambufIcNS_11char_traitsIcEEE9showmanycEv`, `… 50 more`

### CoreFoundation — 83 imports (3 already implemented in shims)

`_CFArrayAppendValue`, `_CFArrayCreate`, `_CFArrayCreateMutable`, `_CFArrayGetCount`, `_CFArrayGetValueAtIndex`, `_CFArraySortValues`, `_CFBundleCopyExecutableURL`, `_CFBundleCopyPrivateFrameworksURL`, `_CFBundleCreate`, `_CFBundleGetIdentifier`, `_CFBundleGetMainBundle`, `_CFDataGetBytePtr`, `_CFDataGetLength`, `_CFDictionaryCreate`, `_CFDictionaryCreateMutable`, `_CFDictionaryGetValue`, `_CFDictionaryGetValueIfPresent`, `_CFDictionarySetValue`, `_CFEqual`, `_CFGetTypeID`, `_CFNotificationCenterAddObserver`, `_CFNotificationCenterGetDistributedCenter`, `_CFNumberCreate`, `_CFNumberGetTypeID`, `_CFNumberGetValue`, `_CFPreferencesCopyAppValue`, `_CFPreferencesGetAppBooleanValue`, `_CFPreferencesGetAppIntegerValue`, `_CFRelease`, `_CFRunLoopAddSource`, `_CFRunLoopGetCurrent`, `_CFRunLoopRun`, `_CFRunLoopStop`, `_CFSetApplyFunction`, `_CFSetGetCount`, `_CFSetGetValues`, `_CFStringCompare`, `_CFStringCreateWithCString`, `_CFStringCreateWithCharacters`, `_CFStringGetCString`, `… 43 more`

### IOKit — 50 imports

`_IOAllowPowerChange`, `_IOBSDNameMatching`, `_IOCancelPowerChange`, `_IODisplayCreateInfoDictionary`, `_IOHIDDeviceCopyMatchingElements`, `_IOHIDDeviceGetProperty`, `_IOHIDDeviceRegisterInputReportCallback`, `_IOHIDDeviceSetProperty`, `_IOHIDDeviceSetReport`, `_IOHIDDeviceUnscheduleFromRunLoop`, `_IOHIDElementGetDevice`, `_IOHIDElementGetLogicalMax`, `_IOHIDElementGetLogicalMin`, `_IOHIDElementGetType`, `_IOHIDElementGetUsage`, `_IOHIDElementGetUsagePage`, `_IOHIDManagerClose`, `_IOHIDManagerCopyDevices`, `_IOHIDManagerCreate`, `_IOHIDManagerOpen`, `_IOHIDManagerRegisterDeviceMatchingCallback`, `_IOHIDManagerRegisterDeviceRemovalCallback`, `_IOHIDManagerScheduleWithRunLoop`, `_IOHIDManagerSetDeviceMatchingMultiple`, `_IOHIDManagerUnscheduleFromRunLoop`, `_IOHIDQueueAddElement`, `_IOHIDQueueContainsElement`, `_IOHIDQueueCopyNextValueWithTimeout`, `_IOHIDQueueCreate`, `_IOHIDQueueStart`, `_IOHIDQueueStop`, `_IOHIDValueGetElement`, `_IOHIDValueGetIntegerValue`, `_IOHIDValueGetLength`, `_IOIteratorNext`, `_IOMasterPort`, `_IONotificationPortGetRunLoopSource`, `_IOObjectRelease`, `_IOPSCopyPowerSourcesInfo`, `_IOPSCopyPowerSourcesList`, `… 10 more`

### libobjc — 34 imports

`_OBJC_CLASS_$_NSObject`, `_OBJC_METACLASS_$_NSObject`, `___objc_personality_v0`, `__objc_empty_cache`, `_objc_alloc`, `_objc_alloc_init`, `_objc_autorelease`, `_objc_autoreleasePoolPop`, `_objc_autoreleasePoolPush`, `_objc_autoreleaseReturnValue`, `_objc_begin_catch`, `_objc_copyWeak`, `_objc_destroyWeak`, `_objc_end_catch`, `_objc_enumerationMutation`, `_objc_initWeak`, `_objc_loadWeakRetained`, `_objc_msgSend`, `_objc_msgSendSuper2`, `_objc_opt_class`, `_objc_opt_isKindOfClass`, `_objc_opt_new`, `_objc_opt_respondsToSelector`, `_objc_release`, `_objc_retain`, `_objc_retainAutorelease`, `_objc_retainAutoreleaseReturnValue`, `_objc_retainAutoreleasedReturnValue`, `_objc_retainBlock`, `_objc_storeStrong`, `_objc_storeWeak`, `_objc_sync_enter`, `_objc_sync_exit`, `_objc_unsafeClaimAutoreleasedReturnValue`

### Foundation — 25 imports (2 already implemented in shims)

`_NSClassFromString`, `_NSFilePosixPermissions`, `_NSHomeDirectory`, `_NSKeyValueChangeNewKey`, `_NSLocalizedDescriptionKey`, `_NSLog`, `_NSMachErrorDomain`, `_NSPOSIXErrorDomain`, `_NSSearchPathForDirectoriesInDomains`, `_NSSetUncaughtExceptionHandler`, `_NSTemporaryDirectory`, `_NSUnderlyingErrorKey`, `_NSZeroRect`, `_OBJC_CLASS_$_NSAssertionHandler`, `_OBJC_CLASS_$_NSBundle`, `_OBJC_CLASS_$_NSError`, `_OBJC_CLASS_$_NSFileManager`, `_OBJC_CLASS_$_NSNotificationCenter`, `_OBJC_CLASS_$_NSNumber`, `_OBJC_CLASS_$_NSOperationQueue`, `_OBJC_CLASS_$_NSProcessInfo`, `_OBJC_CLASS_$_NSScanner`, `_OBJC_CLASS_$_NSString`, `_OBJC_CLASS_$_NSTask`, `_OBJC_CLASS_$_NSThread`

### CoreMedia — 18 imports

`_CMAudioFormatDescriptionGetRichestDecodableFormat`, `_CMFormatDescriptionGetExtension`, `_CMFormatDescriptionGetMediaSubType`, `_CMSampleBufferGetImageBuffer`, `_CMTimeCompare`, `_CMTimeGetSeconds`, `_CMTimeMake`, `_CMTimeMakeWithSeconds`, `_CMTimeMultiply`, `_CMTimeMultiplyByFloat64`, `_CMTimeRangeMake`, `_CMVideoFormatDescriptionGetDimensions`, `_CMVideoFormatDescriptionGetPresentationDimensions`, `_kCMFormatDescriptionExtension_Depth`, `_kCMTimeInvalid`, `_kCMTimeNegativeInfinity`, `_kCMTimePositiveInfinity`, `_kCMTimeZero`

### AudioUnit — 10 imports (converter handles this: redirected to AudioToolbox by the converter (iOS AudioUnit lives there; the API surface matches))

`_AudioComponentFindNext`, `_AudioComponentInstanceDispose`, `_AudioComponentInstanceNew`, `_AudioOutputUnitStart`, `_AudioOutputUnitStop`, `_AudioUnitGetProperty`, `_AudioUnitInitialize`, `_AudioUnitRender`, `_AudioUnitSetProperty`, `_AudioUnitUninitialize`

### CoreAudio — 8 imports

`_AudioDeviceGetProperty`, `_AudioDeviceGetPropertyInfo`, `_AudioDeviceSetProperty`, `_AudioHardwareAddPropertyListener`, `_AudioHardwareGetProperty`, `_AudioHardwareGetPropertyInfo`, `_AudioObjectGetPropertyData`, `_AudioObjectGetPropertyDataSize`

### libz — 8 imports

`_crc32`, `_deflate`, `_deflateEnd`, `_deflateInit2_`, `_get_crc_table`, `_inflate`, `_inflateEnd`, `_inflateInit2_`

### CFNetwork — 6 imports

`_CFNetworkCopyProxiesForURL`, `_CFNetworkCopySystemProxySettings`, `_kCFProxyHostNameKey`, `_kCFProxyPasswordKey`, `_kCFProxyPortNumberKey`, `_kCFProxyUsernameKey`

### IOSurface — 5 imports

`_IOSurfaceCreate`, `_kIOSurfaceBytesPerElement`, `_kIOSurfaceHeight`, `_kIOSurfaceIsGlobal`, `_kIOSurfaceWidth`

### GameController — 3 imports

`_GCControllerDidConnectNotification`, `_GCControllerDidDisconnectNotification`, `_OBJC_CLASS_$_GCController`

### MediaToolbox — 3 imports

`_MTAudioProcessingTapCreate`, `_MTAudioProcessingTapGetSourceAudio`, `_MTAudioProcessingTapGetStorage`

### libiconv — 3 imports

`_iconv`, `_iconv_close`, `_iconv_open`

### QuartzCore — 2 imports

`_OBJC_CLASS_$_CAMetalLayer`, `_kCAFilterNearest`

### SystemConfiguration — 2 imports

`_SCDynamicStoreCopyComputerName`, `_SCDynamicStoreCopyProxies`

### libcharset — 1 imports

`_locale_charset`

