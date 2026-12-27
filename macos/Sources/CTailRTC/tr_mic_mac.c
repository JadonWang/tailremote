/* Plays the viewer's microphone into a loopback driver (BlackHole), whose input side
 * other apps can record. macOS lets no app create a microphone by itself. While the
 * viewer talks, the driver is also the default input. */
#include "include/tr_mic.h"
#include "../../../shared/tr_mic_buffer.h"

#include <AudioToolbox/AudioToolbox.h>
#include <CoreAudio/CoreAudio.h>
#include <dispatch/dispatch.h>
#include <pthread.h>
#include <time.h>

#define MIC_TAKEOVER_MS 1000
#define MIC_IDLE_MS     15000 /* long enough for the viewer to reconnect */
#define MIC_RETRY_MS    5000
#define MIC_FRAMES      320   /* 20 ms */
#define MIC_BUFFERS     4

static pthread_mutex_t g_mu = PTHREAD_MUTEX_INITIALIZER;
static AudioQueueRef g_queue;
static dispatch_source_t g_timer;
static AudioDeviceID g_device;
static AudioDeviceID g_previous_input;
static const void *g_owner;
static uint64_t g_last_write_ms;
static uint64_t g_failed_ms;
static tr_mic_buffer_t g_buf;

static uint64_t now_ms(void) {
    return clock_gettime_nsec_np(CLOCK_MONOTONIC) / 1000000u;
}

static AudioDeviceID find_driver(CFStringRef *uid_out) {
    static const CFStringRef uids[] = {
        CFSTR("BlackHole2ch_UID"), CFSTR("BlackHole16ch_UID"), CFSTR("BlackHole64ch_UID"),
    };
    const AudioObjectPropertyAddress addr = {
        kAudioHardwarePropertyTranslateUIDToDevice, kAudioObjectPropertyScopeGlobal, 0,
    };
    for (size_t i = 0; i < sizeof(uids) / sizeof(uids[0]); i++) {
        AudioDeviceID dev = kAudioObjectUnknown;
        UInt32 size = sizeof(dev);
        CFStringRef uid = uids[i];
        if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &addr, sizeof(uid), &uid,
                                       &size, &dev) == noErr && dev != kAudioObjectUnknown) {
            if (uid_out) *uid_out = uid;
            return dev;
        }
    }
    return kAudioObjectUnknown;
}

static const AudioObjectPropertyAddress k_default_input = {
    kAudioHardwarePropertyDefaultInputDevice, kAudioObjectPropertyScopeGlobal, 0,
};

static AudioDeviceID default_input(void) {
    AudioDeviceID dev = kAudioObjectUnknown;
    UInt32 size = sizeof(dev);
    (void)AudioObjectGetPropertyData(kAudioObjectSystemObject, &k_default_input, 0, NULL, &size, &dev);
    return dev;
}

static void set_default_input(AudioDeviceID dev) {
    (void)AudioObjectSetPropertyData(kAudioObjectSystemObject, &k_default_input, 0, NULL,
                                     sizeof(dev), &dev);
}

static void on_buffer(void *userdata, AudioQueueRef queue, AudioQueueBufferRef buffer) {
    (void)userdata;
    tr_mic_buffer_read(&g_buf, (int16_t *)buffer->mAudioData, MIC_FRAMES);
    buffer->mAudioDataByteSize = MIC_FRAMES * sizeof(int16_t);
    (void)AudioQueueEnqueueBuffer(queue, buffer, 0, NULL);
}

static void close_locked(void) {
    if (g_timer) {
        dispatch_source_cancel(g_timer);
        dispatch_release(g_timer);
        g_timer = NULL;
    }
    if (g_queue) {
        AudioQueueDispose(g_queue, true);
        g_queue = NULL;
    }
    /* Give the input back, unless the user has picked another one meanwhile. */
    if (g_previous_input != kAudioObjectUnknown && default_input() == g_device) {
        set_default_input(g_previous_input);
    }
    g_previous_input = kAudioObjectUnknown;
    g_device = kAudioObjectUnknown;
    g_owner = NULL;
}

static void on_timer(void *context) {
    (void)context;
    pthread_mutex_lock(&g_mu);
    if (g_queue && now_ms() - g_last_write_ms >= MIC_IDLE_MS) close_locked();
    pthread_mutex_unlock(&g_mu);
}

static bool open_locked(void) {
    CFStringRef uid = NULL;
    g_device = find_driver(&uid);
    if (g_device == kAudioObjectUnknown) return false;

    tr_mic_buffer_reset(&g_buf);
    const AudioStreamBasicDescription fmt = {
        .mSampleRate = TR_MIC_RATE,
        .mFormatID = kAudioFormatLinearPCM,
        .mFormatFlags = kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
        .mBytesPerPacket = 2,
        .mFramesPerPacket = 1,
        .mBytesPerFrame = 2,
        .mChannelsPerFrame = 1,
        .mBitsPerChannel = 16,
    };
    if (AudioQueueNewOutput(&fmt, on_buffer, NULL, NULL, NULL, 0, &g_queue) != noErr) {
        g_queue = NULL;
        return false;
    }
    bool ok = AudioQueueSetProperty(g_queue, kAudioQueueProperty_CurrentDevice, &uid, sizeof(uid)) == noErr;
    for (int i = 0; ok && i < MIC_BUFFERS; i++) {
        AudioQueueBufferRef buffer = NULL;
        ok = AudioQueueAllocateBuffer(g_queue, MIC_FRAMES * sizeof(int16_t), &buffer) == noErr;
        if (ok) on_buffer(NULL, g_queue, buffer);
    }
    if (!ok || AudioQueueStart(g_queue, NULL) != noErr) {
        close_locked();
        return false;
    }

    const AudioDeviceID current = default_input();
    if (current != g_device) {
        g_previous_input = current;
        set_default_input(g_device);
    }
    g_timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                     dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
    if (g_timer) {
        dispatch_source_set_timer(g_timer, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC),
                                  5 * NSEC_PER_SEC, NSEC_PER_SEC);
        dispatch_source_set_event_handler_f(g_timer, on_timer);
        dispatch_resume(g_timer);
    }
    return true;
}

bool tr_mic_available(void) {
    return find_driver(NULL) != kAudioObjectUnknown;
}

void tr_mic_write(const void *owner, const uint8_t *pcm_le, size_t samples) {
    const uint64_t now = now_ms();
    pthread_mutex_lock(&g_mu);
    if (g_owner && g_owner != owner && now - g_last_write_ms < MIC_TAKEOVER_MS) {
        pthread_mutex_unlock(&g_mu);
        return;
    }
    if (!g_queue && (!g_failed_ms || now - g_failed_ms >= MIC_RETRY_MS)) {
        g_failed_ms = open_locked() ? 0 : now;
    }
    if (g_queue) {
        g_owner = owner;
        g_last_write_ms = now;
        tr_mic_buffer_write(&g_buf, pcm_le, samples);
    }
    pthread_mutex_unlock(&g_mu);
}

void tr_mic_stop(const void *owner) {
    pthread_mutex_lock(&g_mu);
    if (g_owner == owner) close_locked();
    pthread_mutex_unlock(&g_mu);
}

void tr_mic_shutdown(void) {
    pthread_mutex_lock(&g_mu);
    close_locked();
    pthread_mutex_unlock(&g_mu);
}
