#import "FlutterPcmSoundPlugin.h"
#import <AudioToolbox/AudioToolbox.h>
#import <pthread.h>

#if TARGET_OS_IOS
#import <AVFoundation/AVFoundation.h>
#endif

#define kOutputBus 0
#define NAMESPACE @"flutter_pcm_sound"

typedef NS_ENUM(NSUInteger, LogLevel) {
    none = 0,
    error = 1,
    standard = 2,
    verbose = 3,
};

// Each AudioUnit gets its own sample buffer and an opaque, process-unique ID.
// A late RemoteIO invocation can look up the ID without touching freed memory.
@interface FlutterPCMRenderState : NSObject
@property(nonatomic, weak) FlutterPcmSoundPlugin *owner;
@property(nonatomic) NSMutableData *samples;
@property(nonatomic) int channels;
@property(nonatomic) int feedThreshold;
@property(nonatomic) NSUInteger totalFeeds;
@property(nonatomic) NSUInteger lastLowBufferFeed;
@property(nonatomic) NSUInteger lastZeroFeed;
@end

@implementation FlutterPCMRenderState
@end

static pthread_rwlock_t statesLock = PTHREAD_RWLOCK_INITIALIZER;
static CFMutableDictionaryRef activeStates;
static uintptr_t lastRenderID;

static void *RegisterRenderState(FlutterPCMRenderState *state) {
    pthread_rwlock_wrlock(&statesLock);
    if (!activeStates) {
        activeStates = CFDictionaryCreateMutable(NULL, 0, NULL, &kCFTypeDictionaryValueCallBacks);
    }
    void *renderID = NULL;
    if (lastRenderID < UINTPTR_MAX) {
        renderID = (void *)++lastRenderID;
        CFDictionarySetValue(activeStates, renderID, (__bridge const void *)state);
    }
    pthread_rwlock_unlock(&statesLock);
    return renderID;
}

static FlutterPCMRenderState *StateForRender(void *renderID) {
    // Never wait for setup/teardown of another unit on the audio thread.
    if (pthread_rwlock_tryrdlock(&statesLock) != 0) return nil;
    FlutterPCMRenderState *state = (__bridge FlutterPCMRenderState *)CFDictionaryGetValue(activeStates, renderID);
    pthread_rwlock_unlock(&statesLock);
    return state;
}

static void RetireRenderState(void *renderID) {
    pthread_rwlock_wrlock(&statesLock);
    CFDictionaryRemoveValue(activeStates, renderID);
    pthread_rwlock_unlock(&statesLock);
}

static void LogAudioUnitError(NSString *operation, OSStatus status) {
    if (status != noErr) NSLog(@"flutter_pcm_sound: %@ failed (%d)", operation, (int)status);
}

#if TARGET_OS_IOS
// destroyContext can release the method handler while the engine still holds
// its published plugins. Tie playback to the handler as well as engine detach.
@interface FlutterPCMChannelBinding : NSObject
@property(nonatomic) FlutterPcmSoundPlugin *plugin;
@end
#endif

@interface FlutterPcmSoundPlugin () {
    void *_renderID;
}
#if TARGET_OS_IOS
@property(nonatomic, weak) FlutterPCMChannelBinding *binding;
- (void)shutDown;
#endif
@property(nonatomic) FlutterMethodChannel *mMethodChannel;
@property(nonatomic) LogLevel mLogLevel;
@property(nonatomic) AudioComponentInstance mAudioUnit;
@property(nonatomic) FlutterPCMRenderState *playback;

@property(nonatomic) int mFeedThreshold;
@property(nonatomic) BOOL initialized;
@property(atomic) BOOL shuttingDown;
@property(nonatomic) BOOL mIsAppActive;
@property(nonatomic) BOOL mAllowBackgroundAudio;
@end

#if TARGET_OS_IOS
@implementation FlutterPCMChannelBinding
- (void)dealloc {
    [_plugin shutDown];
}
@end
#endif

@implementation FlutterPcmSoundPlugin

+ (void)registerWithRegistrar:(NSObject<FlutterPluginRegistrar> *)registrar
{
    FlutterMethodChannel *methodChannel = [FlutterMethodChannel methodChannelWithName:NAMESPACE @"/methods"
                                                                    binaryMessenger:[registrar messenger]];

    FlutterPcmSoundPlugin *instance = [[FlutterPcmSoundPlugin alloc] init];
    instance.mMethodChannel = methodChannel;
    instance.mLogLevel = verbose;
    instance.mFeedThreshold = 8000;
    instance.mIsAppActive = true;
    instance.mAllowBackgroundAudio = false;

#if TARGET_OS_IOS
    [registrar publish:instance];
    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    [nc addObserver:instance selector:@selector(onWillTerminate:) name:UIApplicationWillTerminateNotification object:nil];
    [nc addObserver:instance selector:@selector(onWillResignActive:) name:UIApplicationWillResignActiveNotification object:nil];
    [nc addObserver:instance selector:@selector(onDidBecomeActive:) name:UIApplicationDidBecomeActiveNotification object:nil];
    FlutterPCMChannelBinding *binding = [FlutterPCMChannelBinding new];
    binding.plugin = instance;
    instance.binding = binding;
    [methodChannel setMethodCallHandler:^(FlutterMethodCall *call, FlutterResult result) {
        [binding.plugin handleMethodCall:call result:result];
    }];
#else
    [registrar addMethodCallDelegate:instance channel:methodChannel];
#endif
}

#if TARGET_OS_IOS
- (void)onWillTerminate:(NSNotification *)note {
    [self shutDown];
}

- (void)detachFromEngineForRegistrar:(NSObject<FlutterPluginRegistrar> *)registrar {
    [self shutDown];
}

- (void)shutDown {
    self.shuttingDown = YES;
    if (!NSThread.isMainThread) {
        // The engine may release the channel handler on a worker. Serialize
        // AudioUnit control with platform messages without blocking that worker.
        dispatch_async(dispatch_get_main_queue(), ^{ [self shutDown]; });
        return;
    }
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    [self cleanup];
    self.mMethodChannel = nil;
}

- (void)onWillResignActive:(NSNotification *)note {
  self.mIsAppActive = NO;
}

- (void)onDidBecomeActive:(NSNotification *)note {
  self.mIsAppActive = YES;
}
#endif

- (void)handleMethodCall:(FlutterMethodCall *)call result:(FlutterResult)result
{
    @try
    {
        if ([@"setLogLevel" isEqualToString:call.method])
        {
            NSDictionary *args = (NSDictionary*)call.arguments;
            NSNumber *logLevelNumber  = args[@"log_level"];

            self.mLogLevel = (LogLevel)[logLevelNumber integerValue];

            result(@YES);
        }
        else if ([@"setup" isEqualToString:call.method])
        {
            NSDictionary *args = (NSDictionary*)call.arguments;
            NSNumber *sampleRate       = args[@"sample_rate"];
            NSNumber *numChannels      = args[@"num_channels"];
#if TARGET_OS_IOS
            NSString *iosAudioCategory = args[@"ios_audio_category"];
            self.mAllowBackgroundAudio = [args[@"ios_allow_background_audio"] boolValue];
#endif

            if (self.shuttingDown) {
                result([FlutterError errorWithCode:@"Setup" message:@"PCM plugin is shutting down" details:nil]);
                return;
            }
            int channels = numChannels.intValue;
            if (channels <= 0) {
                result([FlutterError errorWithCode:@"AudioUnitError" message:@"channel count must be positive" details:numChannels]);
                return;
            }

#if TARGET_OS_IOS
            // iOS audio category
            AVAudioSessionCategory category = AVAudioSessionCategorySoloAmbient;
            if ([iosAudioCategory isEqualToString:@"ambient"]) {
                category = AVAudioSessionCategoryAmbient;
            } else if ([iosAudioCategory isEqualToString:@"soloAmbient"]) {
                category = AVAudioSessionCategorySoloAmbient;
            } else if ([iosAudioCategory isEqualToString:@"playback"]) {
                category = AVAudioSessionCategoryPlayback;
            }
            else if ([iosAudioCategory isEqualToString:@"playAndRecord"]) {
                category = AVAudioSessionCategoryPlayAndRecord;
            }
            
            // Set the AVAudioSession category based on the string value
            NSError *error = nil;
            [[AVAudioSession sharedInstance] setCategory:category error:&error];
            if (error) {
                NSLog(@"Error setting AVAudioSession category: %@", error);
                result([FlutterError errorWithCode:@"AVAudioSessionError" 
                                        message:@"Error setting AVAudioSession category" 
                                        details:[error localizedDescription]]);
                return;
            }
            
            // Activate the audio session
            [[AVAudioSession sharedInstance] setActive:YES error:&error];
            if (error) {
                NSLog(@"Error activating AVAudioSession: %@", error);
                result([FlutterError errorWithCode:@"AVAudioSessionError" 
                                        message:@"Error activating AVAudioSession" 
                                        details:[error localizedDescription]]);
                return;
            }
#endif

            // cleanup
            OSStatus cleanupStatus = [self cleanup];
            if (cleanupStatus != noErr) {
                result([FlutterError errorWithCode:@"AudioUnitError" message:@"Could not dispose previous AudioUnit" details:@(cleanupStatus)]);
                return;
            }

            // create
            AudioComponentDescription desc;
            desc.componentType = kAudioUnitType_Output;
#if TARGET_OS_IOS
            desc.componentSubType = kAudioUnitSubType_RemoteIO;
#else // MacOS
            desc.componentSubType = kAudioUnitSubType_DefaultOutput;
#endif
            desc.componentFlags = 0;
            desc.componentFlagsMask = 0;
            desc.componentManufacturer = kAudioUnitManufacturer_Apple;

            AudioComponent inputComponent = AudioComponentFindNext(NULL, &desc);
            OSStatus status = AudioComponentInstanceNew(inputComponent, &_mAudioUnit);
            if (status != noErr) {
                NSString* message = [NSString stringWithFormat:@"AudioComponentInstanceNew failed. OSStatus: %@", @(status)];
                result([FlutterError errorWithCode:@"AudioUnitError" message:message details:nil]);
                return;
            }

            // set stream format
            AudioStreamBasicDescription audioFormat = {0};
            audioFormat.mSampleRate = [sampleRate intValue];
            audioFormat.mFormatID = kAudioFormatLinearPCM;
            audioFormat.mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked;
            audioFormat.mFramesPerPacket = 1;
            audioFormat.mChannelsPerFrame = channels;
            audioFormat.mBitsPerChannel = 16;
            audioFormat.mBytesPerFrame = channels * (audioFormat.mBitsPerChannel / 8);
            audioFormat.mBytesPerPacket = audioFormat.mBytesPerFrame * audioFormat.mFramesPerPacket;

            status = AudioUnitSetProperty(_mAudioUnit,
                                    kAudioUnitProperty_StreamFormat,
                                    kAudioUnitScope_Input,
                                    kOutputBus,
                                    &audioFormat,
                                    sizeof(audioFormat));
            if (status != noErr) {
                [self cleanup];
                NSString* message = [NSString stringWithFormat:@"AudioUnitSetProperty StreamFormat failed. OSStatus: %@", @(status)];
                result([FlutterError errorWithCode:@"AudioUnitError" message:message details:nil]);
                return;
            }

            // set callback
            FlutterPCMRenderState *state = [FlutterPCMRenderState new];
            state.owner = self;
            state.samples = [NSMutableData data];
            state.channels = channels;
            state.feedThreshold = self.mFeedThreshold;
            _renderID = RegisterRenderState(state);
            if (!_renderID) {
                [self cleanup];
                result([FlutterError errorWithCode:@"AudioUnitError" message:@"No render IDs available" details:nil]);
                return;
            }
            AURenderCallbackStruct callback;
            callback.inputProc = RenderCallback;
            callback.inputProcRefCon = _renderID;

            status = AudioUnitSetProperty(_mAudioUnit,
                                kAudioUnitProperty_SetRenderCallback,
                                kAudioUnitScope_Global,
                                kOutputBus,
                                &callback,
                                sizeof(callback));
            if (status != noErr) {
                [self cleanup];
                NSString* message = [NSString stringWithFormat:@"AudioUnitSetProperty SetRenderCallback failed. OSStatus: %@", @(status)];
                result([FlutterError errorWithCode:@"AudioUnitError" message:message details:nil]);
                return;
            }

            // initialize
            status = AudioUnitInitialize(_mAudioUnit);
            if (status != noErr) {
                [self cleanup];
                NSString* message = [NSString stringWithFormat:@"AudioUnitInitialize failed. OSStatus: %@", @(status)];
                result([FlutterError errorWithCode:@"AudioUnitError" message:message details:nil]);
                return;
            }

            self.initialized = YES;
            self.playback = state;
            
            result(@YES);
        }
        else if ([@"feed" isEqualToString:call.method])
        {
            // setup check
            FlutterPCMRenderState *state = self.playback;
            if (!state || self.shuttingDown) {
                result([FlutterError errorWithCode:@"Setup" message:@"must call setup first" details:nil]);
                return;
            }

            // If background audio is not allowed, feeding immediately after a lock→unlock
            // can cause AudioOutputUnitStart to fail with code 561015905 because the app is not
            // fully active yet. Rather than surfacing this transient error, we report success
            // and tell Dart the frames were consumed, prompting it to continue feeding.
            // This hides the temporary failure and keeps the API simple.
            if (!self.mIsAppActive && !self.mAllowBackgroundAudio) {
                @synchronized (state) {[state.samples setLength:0];}
                [self.mMethodChannel invokeMethod:@"OnFeedSamples" arguments:@{@"remaining_frames": @(0)}];
                result(@YES);
                return;
            }

            NSDictionary *args = (NSDictionary*)call.arguments;
            FlutterStandardTypedData *buffer = args[@"buffer"];

            @synchronized (state) {
                [state.samples appendData:buffer.data];
                state.totalFeeds += 1;
            }

            // start
            OSStatus status = AudioOutputUnitStart(_mAudioUnit);
            if (status != noErr) {
                NSString* message = [NSString stringWithFormat:@"AudioOutputUnitStart failed. OSStatus: %@", @(status)];
                result([FlutterError errorWithCode:@"AudioUnitError" message:message details:nil]);
                return;
            }

            result(@YES);
        }
        else if ([@"setFeedThreshold" isEqualToString:call.method])
        {
            NSDictionary *args = (NSDictionary*)call.arguments;
            NSNumber *feedThreshold = args[@"feed_threshold"];

            self.mFeedThreshold = feedThreshold.intValue;
            FlutterPCMRenderState *state = self.playback;
            @synchronized (state) {
                state.feedThreshold = self.mFeedThreshold;
            }

            result(@YES);
        }
        else if([@"release" isEqualToString:call.method])
        {
            OSStatus status = [self cleanup];
            if (status != noErr) {
                result([FlutterError errorWithCode:@"AudioUnitError" message:@"Could not dispose AudioUnit" details:@(status)]);
                return;
            }
            result(@YES);
        }
        else
        {
            result([FlutterError errorWithCode:@"functionNotImplemented" message:call.method details:nil]);
        }
    }
    @catch (NSException *e)
    {
        NSString *stackTrace = [[e callStackSymbols] componentsJoinedByString:@"\n"];
        NSDictionary *details = @{@"stackTrace": stackTrace};
        result([FlutterError errorWithCode:@"iosException" message:[e reason] details:details]);
    }
}

- (OSStatus)cleanup
{
    _playback = nil; // Invalidate render events already queued on the main thread.
    if (_renderID) {
        RetireRenderState(_renderID);
        _renderID = NULL;
    }
    if (!_mAudioUnit) return noErr;

    if (_initialized) {
        LogAudioUnitError(@"stop", AudioOutputUnitStop(_mAudioUnit));
        OSStatus status = AudioUnitUninitialize(_mAudioUnit);
        LogAudioUnitError(@"uninitialize", status);
        if (status == noErr) _initialized = NO;
    }
    AURenderCallbackStruct empty = {0};
    LogAudioUnitError(@"clear render callback", AudioUnitSetProperty(_mAudioUnit,
        kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Global, kOutputBus, &empty, sizeof(empty)));
    OSStatus status = AudioComponentInstanceDispose(_mAudioUnit);
    LogAudioUnitError(@"dispose", status);
    if (status == noErr) {
        _mAudioUnit = NULL;
        _initialized = NO;
    }
    return status;
}

- (void)dealloc {
    [self cleanup];
}

- (void)stopAudioUnit
{
    if (_mAudioUnit != nil) {
        UInt32 isRunning = 0;
        UInt32 size = sizeof(isRunning);
        OSStatus status = AudioUnitGetProperty(_mAudioUnit,
                                            kAudioOutputUnitProperty_IsRunning,
                                            kAudioUnitScope_Global,
                                            0,
                                            &isRunning,
                                            &size);
        if (status != noErr) {
            NSLog(@"AudioUnitGetProperty IsRunning failed. OSStatus: %@", @(status));
            return;
        }
        if (isRunning) {
            status = AudioOutputUnitStop(_mAudioUnit);
            if (status != noErr) {
                NSLog(@"AudioOutputUnitStop failed. OSStatus: %@", @(status));
            } else {
                NSLog(@"AudioUnit stopped because no more samples");
            }
        }
    }
}


static OSStatus RenderCallback(void *inRefCon,
                               AudioUnitRenderActionFlags *ioActionFlags,
                               const AudioTimeStamp *inTimeStamp,
                               UInt32 inBusNumber,
                               UInt32 inNumberFrames,
                               AudioBufferList *ioData)
{
    AudioBuffer *buffer = &ioData->mBuffers[0];
    memset(buffer->mData, 0, buffer->mDataByteSize);
    // This strong reference keeps only this unit's samples alive for this render.
    FlutterPCMRenderState *state = StateForRender(inRefCon);
    if (!state) {
        *ioActionFlags |= kAudioUnitRenderAction_OutputIsSilence;
        return noErr;
    }

    NSUInteger remainingFrames;
    BOOL notify;
    @synchronized (state) {
        NSUInteger length = MIN(buffer->mDataByteSize, state.samples.length);
        if (length) {
            memcpy(buffer->mData, state.samples.bytes, length);
            [state.samples replaceBytesInRange:NSMakeRange(0, length) withBytes:NULL length:0];
        }
        remainingFrames = state.samples.length / (state.channels * sizeof(int16_t));
        BOOL low = remainingFrames <= (NSUInteger)state.feedThreshold && state.lastLowBufferFeed != state.totalFeeds;
        BOOL empty = remainingFrames == 0 && state.lastZeroFeed != state.totalFeeds;
        if (low) state.lastLowBufferFeed = state.totalFeeds;
        if (empty) state.lastZeroFeed = state.totalFeeds;
        notify = low || empty;
    }

    if (remainingFrames == 0 || notify) {
        dispatch_async(dispatch_get_main_queue(), ^{
            FlutterPcmSoundPlugin *owner = state.owner;
            if (!owner || owner.shuttingDown || owner.playback != state) return;
#if TARGET_OS_IOS
            if (!owner.binding) return;
#endif
            if (remainingFrames == 0) {
                BOOL empty;
                @synchronized (state) { empty = state.samples.length == 0; }
                if (empty) [owner stopAudioUnit];
            }
            if (notify) {
                [owner.mMethodChannel invokeMethod:@"OnFeedSamples" arguments:@{@"remaining_frames": @(remainingFrames)}];
            }
        });
    }
    return noErr;
}

@end
