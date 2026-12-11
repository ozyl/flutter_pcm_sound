#import <XCTest/XCTest.h>
#import <AudioToolbox/AudioToolbox.h>
#import "FlutterPcmSoundPlugin.h"

@protocol PCMBufferForTesting <NSObject>
@property(nonatomic, readonly) NSData *samples;
@end

// Observe the actual RemoteIO instance while keeping the plugin alive across engine teardown.
@interface FlutterPcmSoundPlugin (LifecycleTests)
- (AudioUnit)mAudioUnit;
- (id<PCMBufferForTesting>)playback;
- (void)setMMethodChannel:(FlutterMethodChannel *)channel;
@end

@interface PCMTestChannel : FlutterMethodChannel
@property(nonatomic) NSUInteger drainedEvents;
@end

@implementation PCMTestChannel
- (void)invokeMethod:(NSString *)method arguments:(id)arguments {
    if ([method isEqualToString:@"OnFeedSamples"] && [arguments[@"remaining_frames"] isEqual:@0]) {
        self.drainedEvents++;
    }
}
@end

@interface FlutterPcmSoundLifecycleTests : XCTestCase
@end

@implementation FlutterPcmSoundLifecycleTests

- (id)call:(NSString *)name arguments:(id)arguments on:(FlutterPcmSoundPlugin *)plugin {
    __block id value;
    [plugin handleMethodCall:[FlutterMethodCall methodCallWithMethodName:name arguments:arguments]
                      result:^(id result) { value = result; }];
    return value;
}

- (void)startPlayback:(FlutterPcmSoundPlugin *)plugin {
    NSDictionary *format = @{@"sample_rate": @24000, @"num_channels": @1, @"ios_audio_category": @"playback"};
    XCTAssertEqualObjects([self call:@"setup" arguments:format on:plugin], @YES);
    // Keep several seconds queued so the zero-buffer path cannot stop the unit before teardown.
    AudioUnit unit = plugin.mAudioUnit;
    XCTAssertTrue(unit != NULL);
    if (!unit) return;
    NSData *pcm = [NSMutableData dataWithLength:24000 * sizeof(int16_t) * 5];
    NSDictionary *feed = @{@"buffer": [FlutterStandardTypedData typedDataWithBytes:pcm]};
    XCTAssertEqualObjects([self call:@"feed" arguments:feed on:plugin], @YES);
    id<PCMBufferForTesting> state = plugin.playback;
    NSPredicate *consumedSamples = [NSPredicate predicateWithBlock:^BOOL(id object, NSDictionary *bindings) {
        @synchronized (state) { return state.samples.length > 0 && state.samples.length < pcm.length; }
    }];
    XCTestExpectation *rendered = [self expectationForPredicate:consumedSamples evaluatedWithObject:nil handler:nil];
    [self waitForExpectations:@[rendered] timeout:3];

    UInt32 running = 0;
    UInt32 size = sizeof(running);
    XCTAssertEqual(AudioUnitGetProperty(unit, kAudioOutputUnitProperty_IsRunning,
                                         kAudioUnitScope_Global, 0, &running, &size), noErr);
    XCTAssertNotEqual(running, 0u);
}

- (FlutterPcmSoundPlugin *)registerInEngine:(FlutterEngine *)engine {
    XCTAssertTrue([engine run]);
    NSString *key = NSStringFromClass(FlutterPcmSoundPlugin.class);
    [FlutterPcmSoundPlugin registerWithRegistrar:[engine registrarForPlugin:key]];
    id plugin = [engine valuePublishedByPlugin:key];
    XCTAssertTrue([plugin isKindOfClass:FlutterPcmSoundPlugin.class]);
    return [plugin isKindOfClass:FlutterPcmSoundPlugin.class] ? plugin : nil;
}

- (void)assertShutDown:(FlutterPcmSoundPlugin *)plugin {
    XCTAssertTrue(plugin.mAudioUnit == NULL);
    NSDictionary *format = @{@"sample_rate": @24000, @"num_channels": @1};
    XCTAssertTrue([[self call:@"setup" arguments:format on:plugin]
                   isKindOfClass:FlutterError.class]);
    XCTAssertTrue([[self call:@"feed" arguments:nil on:plugin] isKindOfClass:FlutterError.class]);
    XCTAssertEqualObjects([self call:@"release" arguments:nil on:plugin], @YES);
}

- (void)testApplicationTerminationDuringPlayback {
    FlutterEngine *engine = [[FlutterEngine alloc] initWithName:@"pcm-termination"];
    FlutterPcmSoundPlugin *plugin = [self registerInEngine:engine];
    [self startPlayback:plugin];
    [[NSNotificationCenter defaultCenter] postNotificationName:UIApplicationWillTerminateNotification
                                                        object:UIApplication.sharedApplication];
    [self assertShutDown:plugin];
    [engine destroyContext];
}

- (void)testEngineDeallocationDuringPlayback {
    __weak FlutterEngine *weakEngine;
    FlutterPcmSoundPlugin *plugin;
    @autoreleasepool {
        FlutterEngine *engine = [[FlutterEngine alloc] initWithName:@"pcm-detach"];
        plugin = [self registerInEngine:engine];
        [self startPlayback:plugin];
        weakEngine = engine;
    }
    XCTAssertNil(weakEngine);
    [self assertShutDown:plugin];
}

- (void)testEngineContextDestroyedWhileEngineIsRetained {
    FlutterEngine *engine = [[FlutterEngine alloc] initWithName:@"pcm-context"];
    FlutterPcmSoundPlugin *plugin = [self registerInEngine:engine];
    [self startPlayback:plugin];
    [engine destroyContext];
    [self assertShutDown:plugin];
    XCTAssertEqualObjects([engine valuePublishedByPlugin:NSStringFromClass(FlutterPcmSoundPlugin.class)], plugin);
}

- (void)testRepeatedReleaseAndSetup {
    FlutterEngine *engine = [[FlutterEngine alloc] initWithName:@"pcm-restart"];
    FlutterPcmSoundPlugin *plugin = [self registerInEngine:engine];
    for (int i = 0; i < 10; i++) {
        [self startPlayback:plugin];
        XCTAssertEqualObjects([self call:@"release" arguments:nil on:plugin], @YES);
        XCTAssertTrue(plugin.mAudioUnit == NULL);
        XCTAssertEqualObjects([self call:@"release" arguments:nil on:plugin], @YES);
    }
    [engine destroyContext];
}

- (void)testQueuedDrainFromPreviousPlayback {
    FlutterEngine *engine = [[FlutterEngine alloc] initWithName:@"pcm-queued-drain"];
    FlutterPcmSoundPlugin *plugin = [self registerInEngine:engine];
    PCMTestChannel *channel = [[PCMTestChannel alloc] initWithName:@"pcm-test" binaryMessenger:engine.binaryMessenger
                                                            codec:FlutterStandardMethodCodec.sharedInstance];
    [plugin setMMethodChannel:channel];
    NSDictionary *format = @{@"sample_rate": @24000, @"num_channels": @1};
    NSDictionary *oneFrame = @{@"buffer": [FlutterStandardTypedData typedDataWithBytes:[NSMutableData dataWithLength:sizeof(int16_t)]]};
    XCTAssertEqualObjects([self call:@"setup" arguments:format on:plugin], @YES);
    XCTAssertEqualObjects([self call:@"feed" arguments:oneFrame on:plugin], @YES);

    // Hold the platform queue until the audio thread consumes A's only frame.
    // Its queued stop/OnFeedSamples will run after B has been set up.
    id<PCMBufferForTesting> state = plugin.playback;
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:3];
    BOOL drained = NO;
    do {
        @synchronized (state) { drained = state.samples.length == 0; }
        if (!drained) [NSThread sleepForTimeInterval:0.002];
    } while (!drained && deadline.timeIntervalSinceNow > 0);
    XCTAssertTrue(drained);
    [self startPlayback:plugin];
    XCTAssertEqual(channel.drainedEvents, 0u);

    // A current unit's normal completion must still reach the same channel.
    XCTAssertEqualObjects([self call:@"setup" arguments:format on:plugin], @YES);
    XCTAssertEqualObjects([self call:@"feed" arguments:oneFrame on:plugin], @YES);
    NSPredicate *delivered = [NSPredicate predicateWithFormat:@"drainedEvents == 1"];
    XCTestExpectation *event = [self expectationForPredicate:delivered evaluatedWithObject:channel handler:nil];
    [self waitForExpectations:@[event] timeout:3];
    [engine destroyContext];
}

@end
