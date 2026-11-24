// Loaded into /usr/bin/perl (Apple-signed), which is allowed to use MediaRemote.
#include <dispatch/dispatch.h>
#include <CoreFoundation/CoreFoundation.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

extern void MRMediaRemoteGetNowPlayingInfo(dispatch_queue_t, void (^)(CFDictionaryRef));
extern void MRMediaRemoteGetNowPlayingClient(dispatch_queue_t, void (^)(CFTypeRef));
extern CFStringRef MRNowPlayingClientGetBundleIdentifier(CFTypeRef);
extern void MRMediaRemoteSetElapsedTime(double);
extern Boolean MRMediaRemoteSendCommand(uint32_t, CFDictionaryRef);

static void str(CFDictionaryRef d, const char *key) {
    CFStringRef k = CFStringCreateWithCString(NULL, key, kCFStringEncodingUTF8);
    CFStringRef v = d ? CFDictionaryGetValue(d, k) : NULL;
    char buf[1024] = "";
    if (v && CFGetTypeID(v) == CFStringGetTypeID()) CFStringGetCString(v, buf, sizeof buf, kCFStringEncodingUTF8);
    printf("%s\n", buf);
    CFRelease(k);
}

static double num(CFDictionaryRef d, CFStringRef key) {
    double v = 0;
    CFNumberRef n = d ? CFDictionaryGetValue(d, key) : NULL;
    if (n && CFGetTypeID(n) == CFNumberGetTypeID()) CFNumberGetValue(n, kCFNumberDoubleType, &v);
    return v;
}

__attribute__((constructor)) static void go(void) {
    const char *cmd = getenv("NP_CMD");
    const char *seek = getenv("NP_SEEK");
    if (seek) {
        MRMediaRemoteSetElapsedTime(atof(seek));
        usleep(300000);
        exit(0);
    }
    if (cmd) {
        MRMediaRemoteSendCommand(atoi(cmd), NULL);
        usleep(300000);
        exit(0);
    }
    dispatch_queue_t q = dispatch_get_global_queue(0, 0);
    MRMediaRemoteGetNowPlayingInfo(q, ^(CFDictionaryRef d) {
      {
        double rate = 0;
        CFNumberRef r = d ? CFDictionaryGetValue(d, CFSTR("kMRMediaRemoteNowPlayingInfoPlaybackRate")) : NULL;
        if (r && CFGetTypeID(r) == CFNumberGetTypeID()) CFNumberGetValue(r, kCFNumberDoubleType, &rate);
        int playing = rate > 0;
        str(d, "kMRMediaRemoteNowPlayingInfoTitle");
        str(d, "kMRMediaRemoteNowPlayingInfoArtist");
        printf("%d\n", playing);
        // bundle id of the playing app (empty when unknown)
        static char bundle[256];
        dispatch_semaphore_t sem = dispatch_semaphore_create(0);
        MRMediaRemoteGetNowPlayingClient(q, ^(CFTypeRef client) {
            CFStringRef id = client ? MRNowPlayingClientGetBundleIdentifier(client) : NULL;
            if (id) CFStringGetCString(id, bundle, sizeof bundle, kCFStringEncodingUTF8);
            dispatch_semaphore_signal(sem);
        });
        dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC));
        printf("%s\n", bundle);
        // elapsed seconds, duration, and the unix time the elapsed value was recorded
        CFDateRef ts = d ? CFDictionaryGetValue(d, CFSTR("kMRMediaRemoteNowPlayingInfoTimestamp")) : NULL;
        double unix = ts && CFGetTypeID(ts) == CFDateGetTypeID() ? CFDateGetAbsoluteTime(ts) + kCFAbsoluteTimeIntervalSince1970 : 0;
        printf("%f\n%f\n%f\n", num(d, CFSTR("kMRMediaRemoteNowPlayingInfoElapsedTime")), num(d, CFSTR("kMRMediaRemoteNowPlayingInfoDuration")), unix);
        const char *path = getenv("NP_ART");
        CFDataRef art = d ? CFDictionaryGetValue(d, CFSTR("kMRMediaRemoteNowPlayingInfoArtworkData")) : NULL;
        if (path && art && CFGetTypeID(art) == CFDataGetTypeID()) {
            FILE *f = fopen(path, "wb");
            if (f) { fwrite(CFDataGetBytePtr(art), 1, CFDataGetLength(art), f); fclose(f); }
            printf("art\n");
        }
        fflush(stdout);
        exit(0);
      }
    });
}
