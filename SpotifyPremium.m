//
//  SpotifyPremium.m
//  Client-side unlock tweak for Spotify iOS (arm64)
//
//  Không dùng Substrate / Logos. Hook trực tiếp bằng Objective-C runtime
//  => chạy được trên máy KHÔNG jailbreak sau khi chèn vào ipa và ký lại (ESign).
//
//  Chức năng:
//   1. Fake premium state (NSUserDefaults + các method isPremium/hasPremium...)
//   2. Chặn quảng cáo (kill ad model + chặn request ad-logic)
//   3. Bỏ giới hạn skip
//   4. Ép chất lượng audio lên mức cao nhất client cho phép
//   5. Rewrite JSON trả về từ API account/product để app tự nhận là premium
//
//  Build: xem README.md
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>

#pragma mark - ============================ log ============================

static BOOL gVerbose = YES;
#define LOG(...) do { if (gVerbose) NSLog(@"[SPTweak] " __VA_ARGS__); } while (0)
#define LOGF(...) do { if (gVerbose) NSLog(@"[SPTweak] " __VA_ARGS__); } while (0)

#pragma mark - ======================= runtime helpers =======================

static NSMutableSet<NSString *> *gHooked;          // "Class::sel"
static NSMutableDictionary<NSString *, NSNumber *> *gFakeNum;   // sel -> số
static NSMutableDictionary<NSString *, id> *gFakeObj;           // sel -> object

static inline NSString *Key(Class cls, SEL sel) {
    return [NSString stringWithFormat:@"%s::%s", class_getName(cls), sel_getName(sel)];
}

// Trả về IMP gốc nếu hook thành công, NULL nếu method không tồn tại.
static IMP HookMethod(Class cls, SEL sel, IMP newIMP, BOOL isClassMethod) {
    if (!cls || !sel) return NULL;
    Class target = isClassMethod ? object_getClass(cls) : cls;
    if (!target) return NULL;

    Method m = class_getInstanceMethod(target, sel);
    if (!m) return NULL;

    IMP orig = method_getImplementation(m);
    const char *types = method_getTypeEncoding(m);

    if (class_addMethod(target, sel, newIMP, types)) {
        // method kế thừa từ superclass -> đã add riêng vào class này
        return orig;
    }
    return method_setImplementation(m, newIMP);
}

static BOOL AlreadyHooked(Class cls, SEL sel) {
    return [gHooked containsObject:Key(cls, sel)];
}

// Kiểu trả về của method: 'B' bool, 'N' số, 'O' object, 'D' double, 0 = không hỗ trợ
static char ReturnKind(Method m) {
    const char *t = method_getTypeEncoding(m);
    if (!t) return 0;
    // bỏ offset số ở đầu (ví dụ "12@0:8B16")
    while (*t >= '0' && *t <= '9') t++;
    char c = *t;
    switch (c) {
        case 'c': case 'B': return 'B';                       // BOOL / char
        case 'i': case 's': case 'l': case 'q':
        case 'I': case 'S': case 'L': case 'Q': return 'N';    // số nguyên
        case 'f': case 'd': return 'D';
        case '@': case '#': return 'O';
        default: return 0;
    }
}

// ---------- các IMP giả lập, tra giá trị theo tên selector ----------

static BOOL FakeBoolIMP(id self, SEL _cmd) {
    NSNumber *n = gFakeNum[NSStringFromSelector(_cmd)];
    return n ? n.boolValue : NO;
}
static long long FakeIntIMP(id self, SEL _cmd) {
    NSNumber *n = gFakeNum[NSStringFromSelector(_cmd)];
    return n ? n.longLongValue : 0;
}
static id FakeObjIMP(id self, SEL _cmd) {
    id v = gFakeObj[NSStringFromSelector(_cmd)];
    return (v == [NSNull null]) ? nil : v;
}
static double FakeDoubleIMP(id self, SEL _cmd) {
    NSNumber *n = gFakeNum[NSStringFromSelector(_cmd)];
    return n ? n.doubleValue : 0;
}

// Hook 1 method thành "luôn trả về giá trị X", tự chọn IMP theo kiểu trả về.
// Trả về YES nếu đã hook.
static BOOL FakeMethod(Class cls, NSString *selName, BOOL isClassMethod, id fakeValue) {
    SEL sel = NSSelectorFromString(selName);
    if (!sel) return NO;
    if (AlreadyHooked(cls, sel)) return YES;

    Class target = isClassMethod ? object_getClass(cls) : cls;
    Method m = class_getInstanceMethod(target, sel);
    if (!m) return NO;

    char kind = ReturnKind(m);
    if (!kind) return NO;

    IMP imp = NULL;
    switch (kind) {
        case 'B': imp = (IMP)FakeBoolIMP; break;
        case 'N': imp = (IMP)FakeIntIMP;  break;
        case 'D': imp = (IMP)FakeDoubleIMP; break;
        case 'O': imp = (IMP)FakeObjIMP;  break;
        default: return NO;
    }

    NSString *k = NSStringFromSelector(sel);
    if (kind == 'O') {
        gFakeObj[k] = fakeValue ?: [NSNull null];
    } else {
        NSNumber *num = [fakeValue isKindOfClass:[NSNumber class]] ? fakeValue
                       : ([fakeValue isKindOfClass:[NSString class]] ? @([fakeValue length]) : @1);
        gFakeNum[k] = num;
    }

    IMP prev = HookMethod(cls, sel, imp, isClassMethod);
    if (!prev) return NO;

    [gHooked addObject:Key(cls, sel)];
    return YES;
}

#pragma mark - ====================== key name matching ======================

static BOOL ContainsAny(NSString *s, NSArray<NSString *> *needles) {
    for (NSString *n in needles) if ([s containsString:n]) return YES;
    return NO;
}

// Key NSUserDefaults liên quan premium
static BOOL IsPremiumKey(NSString *key) {
    if (![key isKindOfClass:[NSString class]]) return NO;
    NSString *k = key.lowercaseString;
    return ContainsAny(k, @[@"ispremium", @"premiumuser", @"haspremium", @"is_premium",
                            @"premium_enabled", @"premiumenabled", @"premiumstate",
                            @"premium_state", @"premiumstatus", @"premium_status",
                            @"issubscriber", @"is_subscriber", @"hasactivesubscription"]);
}

static BOOL IsQualityKey(NSString *key) {
    if (![key isKindOfClass:[NSString class]]) return NO;
    NSString *k = key.lowercaseString;
    BOOL hasQuality = ContainsAny(k, @[@"quality", @"bitrate", @"streaming_level"]);
    BOOL audio = ContainsAny(k, @[@"audio", @"sound", @"stream", @"music"]);
    return hasQuality && audio;
}

#pragma mark - =================== 1. NSUserDefaults fake ===================

static IMP orig_boolForKey, orig_objectForKey, orig_integerForKey, orig_stringForKey, orig_arrayForKey;

static BOOL spt_boolForKey(id self, SEL _cmd, NSString *key) {
    @try {
        if (IsPremiumKey(key)) return YES;
    } @catch (__unused NSException *e) {}
    return ((BOOL (*)(id, SEL, NSString *))orig_boolForKey)(self, _cmd, key);
}

static id spt_objectForKey(id self, SEL _cmd, NSString *key) {
    @try {
        if (IsPremiumKey(key)) return @YES;
        if (IsQualityKey(key)) return @(3);
    } @catch (__unused NSException *e) {}
    return ((id (*)(id, SEL, NSString *))orig_objectForKey)(self, _cmd, key);
}

static NSInteger spt_integerForKey(id self, SEL _cmd, NSString *key) {
    @try {
        if (IsQualityKey(key)) return 3;
        if (IsPremiumKey(key)) return 1;
    } @catch (__unused NSException *e) {}
    return ((NSInteger (*)(id, SEL, NSString *))orig_integerForKey)(self, _cmd, key);
}

static NSString *spt_stringForKey(id self, SEL _cmd, NSString *key) {
    @try {
        if (IsQualityKey(key)) return @"3";
    } @catch (__unused NSException *e) {}
    return ((NSString *(*)(id, SEL, NSString *))orig_stringForKey)(self, _cmd, key);
}

static NSArray *spt_arrayForKey(id self, SEL _cmd, NSString *key) {
    @try {
        if (IsQualityKey(key)) return @[@"0", @"1", @"2", @"3"];
    } @catch (__unused NSException *e) {}
    return ((NSArray *(*)(id, SEL, NSString *))orig_arrayForKey)(self, _cmd, key);
}

static void HookUserDefaults(void) {
    Class C = [NSUserDefaults class];
    orig_boolForKey    = HookMethod(C, @selector(boolForKey:),    (IMP)spt_boolForKey,    NO);
    orig_objectForKey  = HookMethod(C, @selector(objectForKey:),  (IMP)spt_objectForKey,  NO);
    orig_integerForKey = HookMethod(C, @selector(integerForKey:), (IMP)spt_integerForKey, NO);
    orig_stringForKey  = HookMethod(C, @selector(stringForKey:),  (IMP)spt_stringForKey,  NO);
    orig_arrayForKey   = HookMethod(C, @selector(arrayForKey:),   (IMP)spt_arrayForKey,   NO);
    LOG(@"userdefaults hooked: %d%d%d%d%d",
        !!orig_boolForKey, !!orig_objectForKey, !!orig_integerForKey,
        !!orig_stringForKey, !!orig_arrayForKey);
}

#pragma mark - ============ 2. quét class, fake method theo tên ============

static NSArray<NSString *> *PremiumSels(void) {
    return @[@"isPremium", @"isPremiumUser", @"hasPremium", @"isPremiumEnabled",
             @"hasActivePremium", @"isSubscribed", @"hasSubscription", @"isPro",
             @"isPremiumAccount", @"isPremiumSubscriber", @"hasPremiumFeatures",
             @"canUsePremiumFeatures", @"isAdFree", @"isAdFreeUser"];
}

static NSArray<NSString *> *FreeSels(void) {
    return @[@"isFree", @"isFreeUser", @"isFreeAccount", @"isFreeTier",
             @"isAdSupported", @"isAdSupportedUser"];
}

static NSArray<NSString *> *SkipSels(void) {
    return @[@"skipsRemaining", @"remainingSkips", @"skipLimit", @"skipQuota",
             @"remainingSkipCount", @"availableSkips", @"numberOfSkipsLeft",
             @"canSkip", @"canSkipTrack", @"canSkipCurrentTrack", @"isSkipAllowed",
             @"hasUnlimitedSkips", @"unlimitedSkipsEnabled", @"shouldLimitSkips"];
}

static NSArray<NSString *> *QualitySels(void) {
    return @[@"maxAudioQuality", @"maximumAudioQuality", @"audioQualityLimit",
             @"highestAudioQuality", @"allowedAudioQuality", @"supportedAudioQuality",
             @"maxStreamingQuality", @"preferredAudioQuality", @"audioQualityOption",
             @"canPlayVeryHigh", @"canStreamVeryHigh", @"canPlayHiFi", @"canStreamLossless",
             @"supportsVeryHighQuality", @"isVeryHighQualityAvailable"];
}

static NSArray<NSString *> *AdSels(void) {
    return @[@"isAdsEnabled", @"adsEnabled", @"isAdEnabled", @"adEnabled",
             @"shouldShowAd", @"shouldShowAds", @"shouldDisplayAd",
             @"isPlayingAd", @"isAdPlaying", @"isPlayingAdvertisement",
             @"hasAd", @"isAd", @"isSponsored", @"isSponsoredContent",
             @"adsAreEnabled", @"canShowAds", @"isAdFree"];
}

static BOOL ClassNameLooksLikeAd(NSString *name) {
    // Chỉ bắt các class thật sự thuộc hệ thống quảng cáo của Spotify
    static NSArray *pats;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        pats = @[@"AdsManager", @"AdManager", @"AdSlot", @"AdService", @"AdModel",
                 @"AdPlayer", @"AdState", @"AdsService", @"AdsModel", @"AdEntity",
                 @"AdRequest", @"AdResponse", @"AdBreaks", @"AdBreak", @"AdScheduler",
                 @"AdTracker", @"AdView", @"AdController", @"AdProvider", @"AdLoader"];
    });
    for (NSString *p in pats) if ([name containsString:p]) return YES;
    return NO;
}

static void ScanAndHook(void) {
    int classes = objc_getClassList(NULL, 0);
    if (classes <= 0) return;
    Class *list = (Class *)calloc(classes, sizeof(Class));
    if (!list) return;
    classes = objc_getClassList(list, classes);

    int hookedPremium = 0, hookedAd = 0, hookedSkip = 0, hookedQuality = 0;

    for (int i = 0; i < classes; i++) {
        Class cls = list[i];
        const char *cname = class_getName(cls);
        if (!cname) continue;
        NSString *name = @(cname);
        if ([name hasPrefix:@"SPTweak"]) continue;

        @try {
            // ---- premium ----
            unsigned int n = 0;
            Method *methods = class_copyMethodList(cls, &n);
            NSMutableSet *mnames = [NSMutableSet setWithCapacity:n];
            for (unsigned int j = 0; j < n; j++) {
                [mnames addObject:NSStringFromSelector(method_getName(methods[j]))];
            }
            free(methods);

            BOOL matchedAny = NO;
            for (NSString *s in PremiumSels()) {
                if ([mnames containsObject:s] && FakeMethod(cls, s, NO, @YES)) {
                    hookedPremium++; matchedAny = YES;
                }
            }
            for (NSString *s in FreeSels()) {
                if ([mnames containsObject:s] && FakeMethod(cls, s, NO, @NO)) {
                    hookedPremium++; matchedAny = YES;
                }
            }
            if (matchedAny) LOG(@"premium class: %@", name);

            // ---- skip ----
            for (NSString *s in SkipSels()) {
                if (![mnames containsObject:s]) continue;
                BOOL isCan = [s.lowercaseString containsString:@"can"];
                BOOL isShouldLimit = [s.lowercaseString containsString:@"shouldlimit"];
                id v = isShouldLimit ? @NO : (isCan ? @YES : @9999);
                if (FakeMethod(cls, s, NO, v)) { hookedSkip++; }
            }

            // ---- audio quality ----
            for (NSString *s in QualitySels()) {
                if (![mnames containsObject:s]) continue;
                BOOL isCan = [s.lowercaseString containsString:@"can"];
                BOOL isSupports = [s.lowercaseString containsString:@"support"]
                                || [s.lowercaseString containsString:@"available"]
                                || [s.lowercaseString containsString:@"hifi"]
                                || [s.lowercaseString containsString:@"lossless"];
                id v = (isCan || isSupports) ? @YES : @3;
                if (FakeMethod(cls, s, NO, v)) { hookedQuality++; }
            }

            // ---- ads ----
            if (ClassNameLooksLikeAd(name)) {
                for (NSString *s in AdSels()) {
                    if (![mnames containsObject:s]) continue;
                    BOOL positive = ![s.lowercaseString containsString:@"adsfree"];
                    // isAdsEnabled -> NO, isPlayingAd -> NO, isAdFree -> YES
                    id v = ([s.lowercaseString containsString:@"adfree"] && positive) ? @YES : @NO;
                    if (FakeMethod(cls, s, NO, v)) {
                        hookedAd++;
                        LOG(@"ad method hooked: -[%@ %@]", name, s);
                    }
                }
            }
        } @catch (__unused NSException *e) {
            LOG(@"scan error on %@", name);
        }
    }
    free(list);

    LOG(@"scan done: premium+=%d ads=%d skips=%d quality=%d totalHook=%lu",
        hookedPremium, hookedAd, hookedSkip, hookedQuality, (unsigned long)gHooked.count);
}

#pragma mark - =========== 3. rewrite JSON trả về từ API account ===========

static BOOL ShouldRewrite(NSURL *url) {
    NSString *s = url.absoluteString.lowercaseString;
    if (!s) return NO;
    if (![s containsString:@"spotify.com"]) return NO;
    return ContainsAny(s, @[@"user-info", @"/premium", @"product", @"account",
                            @"subscription", @"bootstrap", @"/me/", @"membership"]);
}

static id RewriteNode(id node);

static id RewriteDict(NSDictionary *d) {
    NSMutableDictionary *out = [NSMutableDictionary dictionaryWithCapacity:d.count];
    for (id k in d) {
        id v = d[k];
        if (![k isKindOfClass:[NSString class]]) { out[k] = v; continue; }
        NSString *lk = [k lowercaseString];

        if ([lk isEqualToString:@"ispremium"] || [lk isEqualToString:@"premium"] ||
            [lk containsString:@"premiumuser"] || [lk isEqualToString:@"is_premium"] ||
            [lk isEqualToString:@"haspremium"] || [lk containsString:@"hassubscription"] ||
            [lk isEqualToString:@"issubscriber"] || [lk isEqualToString:@"is_subscriber"]) {
            if ([v isKindOfClass:[NSNumber class]]) { out[k] = @YES; continue; }
        }
        if (([lk isEqualToString:@"product"] || [lk isEqualToString:@"producttype"] ||
             [lk isEqualToString:@"type"] || [lk isEqualToString:@"plan"] ||
             [lk isEqualToString:@"subscription_type"] ||
             [lk isEqualToString:@"accounttype"] || [lk isEqualToString:@"tier"]) &&
            [v isKindOfClass:[NSString class]]) {
            NSString *sv = [(NSString *)v lowercaseString];
            if ([sv containsString:@"free"] || [sv containsString:@"open"] ||
                [sv containsString:@"ad"] ) {
                out[k] = @"premium";
                continue;
            }
        }
        if (([lk containsString:@"bitrate"] || [lk containsString:@"quality"]) &&
            [v isKindOfClass:[NSNumber class]]) {
            long long num = [v longLongValue];
            if (num > 0 && num < 320000) out[k] = @(320000);
            else out[k] = RewriteNode(v);
            continue;
        }
        out[k] = RewriteNode(v);
    }
    return out;
}

static id RewriteNode(id node) {
    if ([node isKindOfClass:[NSDictionary class]]) return RewriteDict(node);
    if ([node isKindOfClass:[NSArray class]]) {
        NSMutableArray *arr = [NSMutableArray arrayWithCapacity:[node count]];
        for (id v in node) [arr addObject:RewriteNode(v)];
        return arr;
    }
    return node;
}

static NSData *RewriteBody(NSData *data) {
    if (!data || data.length < 2) return nil;
    @try {
        id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
        if (!json) return nil;
        id newJson = RewriteNode(json);
        return [NSJSONSerialization dataWithJSONObject:newJson options:0 error:NULL];
    } @catch (__unused NSException *e) {
        return nil;
    }
}

// URL nào là của hệ thống quảng cáo Spotify
static BOOL IsAdURL(NSURL *url) {
    NSString *s = url.absoluteString.lowercaseString;
    if (!s) return NO;
    return ContainsAny(s, @[@"ad-logic", @"/ads/", @"ads.spotify", @"ad.spotify",
                            @"sponsored", @"advertisement", @"ad-break", @"ads-config"]);
}

static IMP orig_dt_req, orig_dt_url;

// Request quảng cáo -> đẩy sang địa chỉ chết, connection fail ngay => không có ad
static NSURL *AdSinkURL(void) {
    return [NSURL URLWithString:@"https://0.0.0.0/adblock"];
}

static id spt_dt_req(id self, SEL _cmd, NSURLRequest *req,
                     void (^cb)(NSData *, NSURLResponse *, NSError *)) {
    if (!cb || !req.URL) {
        return ((id (*)(id, SEL, NSURLRequest *, id))orig_dt_req)(self, _cmd, req, cb);
    }
    if (IsAdURL(req.URL)) {
        NSMutableURLRequest *r = [req mutableCopy];
        r.URL = AdSinkURL();
        return ((id (*)(id, SEL, NSURLRequest *, id))orig_dt_req)(self, _cmd, r, cb);
    }
    if (!ShouldRewrite(req.URL)) {
        return ((id (*)(id, SEL, NSURLRequest *, id))orig_dt_req)(self, _cmd, req, cb);
    }
    void (^wrapped)(NSData *, NSURLResponse *, NSError *) =
    ^(NSData *data, NSURLResponse *resp, NSError *err) {
        NSData *nd = err ? nil : RewriteBody(data);
        cb(nd ?: data, resp, err);
    };
    return ((id (*)(id, SEL, NSURLRequest *, id))orig_dt_req)(self, _cmd, req, wrapped);
}

static id spt_dt_url(id self, SEL _cmd, NSURL *url,
                     void (^cb)(NSData *, NSURLResponse *, NSError *)) {
    if (!cb || !url) {
        return ((id (*)(id, SEL, NSURL *, id))orig_dt_url)(self, _cmd, url, cb);
    }
    if (IsAdURL(url)) {
        return ((id (*)(id, SEL, NSURL *, id))orig_dt_url)(self, _cmd, AdSinkURL(), cb);
    }
    if (!ShouldRewrite(url)) {
        return ((id (*)(id, SEL, NSURL *, id))orig_dt_url)(self, _cmd, url, cb);
    }
    void (^wrapped)(NSData *, NSURLResponse *, NSError *) =
    ^(NSData *data, NSURLResponse *resp, NSError *err) {
        NSData *nd = err ? nil : RewriteBody(data);
        cb(nd ?: data, resp, err);
    };
    return ((id (*)(id, SEL, NSURL *, id))orig_dt_url)(self, _cmd, url, wrapped);
}

static void HookNetworking(void) {
    Class C = [NSURLSession class];
    orig_dt_req = HookMethod(C, @selector(dataTaskWithRequest:completionHandler:),
                             (IMP)spt_dt_req, NO);
    orig_dt_url = HookMethod(C, @selector(dataTaskWithURL:completionHandler:),
                             (IMP)spt_dt_url, NO);
    LOG(@"networking hooked: req=%d url=%d", !!orig_dt_req, !!orig_dt_url);
}

#pragma mark - ========================= 5. entry =========================

static void RunHooks(void) {
    @autoreleasepool {
        static BOOL first = YES;
        if (first) {
            gHooked  = [NSMutableSet set];
            gFakeNum = [NSMutableDictionary dictionary];
            gFakeObj = [NSMutableDictionary dictionary];
            HookUserDefaults();
            HookNetworking();
            first = NO;
        }
        ScanAndHook();
    }
}

__attribute__((constructor))
static void SPTweakInit(void) {
    LOG(@"=== SpotifyPremium tweak loaded ===");
    RunHooks();

    // Spotify load khá nhiều class động sau khi app khởi động -> hook lại vài lần
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ RunHooks(); });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(4.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ RunHooks(); });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(9.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ RunHooks(); });

    // ghi log ra file trong container để dễ debug (đọc bằng ESign / Filza / Xcode)
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(12.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        NSString *dir = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
        NSString *txt = [NSString stringWithFormat:@"hooked methods: %lu\n%@",
                         (unsigned long)gHooked.count,
                         [[gHooked allObjects] componentsJoinedByString:@"\n"]];
        [txt writeToFile:[dir stringByAppendingPathComponent:@"sptweak.log"]
              atomically:YES encoding:NSUTF8StringEncoding error:NULL];
    });
}
