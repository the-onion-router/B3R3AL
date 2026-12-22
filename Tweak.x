#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <Photos/Photos.h>
#import <PhotosUI/PhotosUI.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <CoreImage/CoreImage.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <CoreGraphics/CoreGraphics.h>
#import <ImageIO/ImageIO.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <os/log.h>
#import <stdatomic.h>
#import <math.h>

// ===========================================================================
// BeRealGU
//   1) 写真アプリの画像/動画をカメラ画面に重ね、BeReal 自身のカメラパイプライン
//      とエンコーダへフレームを流し込む（AVFoundation のシステムクラスのみフック）
//      - アウトカメラ（背面）用とインカメラ（前面）用の 2 スロットを個別に設定可能
//   2) 未投稿でも友だちの投稿を見られる（Post to view バイパス / ブラー解除）
// ===========================================================================

static os_log_t BRTLogObject(void) {
    static os_log_t object;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        object = os_log_create("jp.superbot.berealgu", "tweak");
    });
    return object;
}

#define BRTLog(fmt, ...) os_log_info(BRTLogObject(), "[BeRealGU] " fmt, ##__VA_ARGS__)
#define BRTLogError(fmt, ...) os_log_error(BRTLogObject(), "[BeRealGU] " fmt, ##__VA_ARGS__)

static NSString *const kBRTSettingUnblur = @"jp.superbot.berealgu.unblurEnabled";
static NSString *const kBRTSettingGallery = @"jp.superbot.berealgu.galleryEnabled";
static NSString *const kBRTSettingUnblurLegacy = @"jp.superbot.bereal.gallery";

static BOOL BRTBoolSetting(NSString *key) {
    id value = [[NSUserDefaults standardUserDefaults] objectForKey:key];
    return value ? [value boolValue] : YES;
}
static void BRTSetBoolSetting(NSString *key, BOOL value) {
    [[NSUserDefaults standardUserDefaults] setBool:value forKey:key];
}

static BOOL BRTUnblurEnabled = YES;
static BOOL BRTGalleryEnabled = YES;

static NSString *BRTPositionName(AVCaptureDevicePosition position) {
    if (position == AVCaptureDevicePositionFront) return @"front";
    if (position == AVCaptureDevicePositionBack) return @"back";
    return @"unknown";
}

// ===========================================================================
// 共通ヘルパー
// ===========================================================================

static CVPixelBufferRef BRTCreatePixelBuffer(size_t width, size_t height, OSType format) {
    if (width == 0 || height == 0) return NULL;
    NSDictionary *attrs = @{
        (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
        (id)kCVPixelBufferMetalCompatibilityKey: @YES,
    };
    CVPixelBufferRef buffer = NULL;
    CVReturn result = CVPixelBufferCreate(kCFAllocatorDefault, width, height, format,
                                          (__bridge CFDictionaryRef)attrs, &buffer);
    if (result != kCVReturnSuccess || !buffer) {
        buffer = NULL;
        result = CVPixelBufferCreate(kCFAllocatorDefault, width, height, format,
                                     (__bridge CFDictionaryRef)@{(id)kCVPixelBufferIOSurfacePropertiesKey: @{}}, &buffer);
    }
    return (result == kCVReturnSuccess) ? buffer : NULL;
}

static UIWindow *BRTActiveWindow(void) {
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) continue;
        UIWindowScene *windowScene = (UIWindowScene *)scene;
        if (windowScene.activationState != UISceneActivationStateForegroundActive) continue;
        UIWindow *fallback = nil;
        for (UIWindow *window in windowScene.windows) {
            if (window.hidden || window.alpha <= 0.01) continue;
            if (window.isKeyWindow) return window;
            if (!fallback && window.windowLevel == UIWindowLevelNormal) fallback = window;
        }
        if (fallback) return fallback;
    }
    return nil;
}

static UIViewController *BRTTopViewController(void) {
    UIViewController *controller = BRTActiveWindow().rootViewController;
    while (controller.presentedViewController) controller = controller.presentedViewController;
    return controller;
}

// ===========================================================================
// 1. ブラー解除（未投稿でも他の人の投稿を見る）
// ===========================================================================

@interface CAFilter : NSObject
@property (nonatomic, copy) NSString *name;
@end

typedef struct {
    Method method;
    IMP original;
} BRTMethodEdit;

static BRTMethodEdit *gBRTMethodEdits = NULL;
static size_t gBRTMethodEditCount = 0;
static size_t gBRTMethodEditCapacity = 0;
static BOOL BRTUnblurHooksInstalled = NO;

static BOOL BRTImpReturnNO(id self, SEL _cmd) { return NO; }
static id BRTImpReturnNil(id self, SEL _cmd) { return nil; }

static BOOL BRTMethodReturnsBOOL(Method method) {
    if (!method) return NO;
    char *type = method_copyReturnType(method);
    if (!type) return NO;
    BOOL ok = (type[0] == 'B' || type[0] == 'c' || type[0] == 'C');
    free(type);
    return ok;
}

static BOOL BRTMethodReturnsObject(Method method) {
    if (!method) return NO;
    char *type = method_copyReturnType(method);
    if (!type) return NO;
    BOOL ok = (type[0] == '@');
    free(type);
    return ok;
}

static BOOL BRTMethodAlreadyHooked(Method method) {
    for (size_t i = 0; i < gBRTMethodEditCount; i++) {
        if (gBRTMethodEdits[i].method == method) return YES;
    }
    return NO;
}

static void BRTRecordMethodEdit(Method method, IMP newImp) {
    if (!method || BRTMethodAlreadyHooked(method)) return;
    if (gBRTMethodEditCount == gBRTMethodEditCapacity) {
        size_t newCapacity = gBRTMethodEditCapacity ? gBRTMethodEditCapacity * 2 : 16;
        BRTMethodEdit *newArray = (BRTMethodEdit *)realloc(gBRTMethodEdits, newCapacity * sizeof(BRTMethodEdit));
        if (!newArray) return;
        gBRTMethodEdits = newArray;
        gBRTMethodEditCapacity = newCapacity;
    }
    IMP original = method_setImplementation(method, newImp);
    gBRTMethodEdits[gBRTMethodEditCount].method = method;
    gBRTMethodEdits[gBRTMethodEditCount].original = original;
    gBRTMethodEditCount++;
}

// Swift クラスは "_TtC6BeReal20BlurStateUseCaseImpl" だったり
// "BeReal.BlurStateUseCaseImpl" だったりするため、完全一致ではなく
// 部分文字列で実行時に解決する（MiniBea の AGENTS.md の教訓）。
static void BRTInstallUnblurHooks(void) {
    if (BRTUnblurHooksInstalled) return;
    BRTUnblurHooksInstalled = YES;

    NSArray<NSString *> *fragments = @[@"BlurStateUseCaseImpl", @"NewDoubleMediaViewModel"];
    NSArray<NSString *> *boolSelectors = @[@"isBlurred", @"isBlurredState", @"blurred"];

    int classCount = objc_getClassList(NULL, 0);
    if (classCount <= 0) return;
    Class *classes = (Class *)malloc(sizeof(Class) * (size_t)classCount);
    if (!classes) return;
    classCount = objc_getClassList(classes, classCount);

    NSInteger installed = 0;
    NSInteger matchedClasses = 0;
    for (int i = 0; i < classCount; i++) {
        Class cls = classes[i];
        const char *name = class_getName(cls);
        if (!name) continue;
        NSString *className = [NSString stringWithUTF8String:name];
        BOOL matched = NO;
        for (NSString *fragment in fragments) {
            if ([className containsString:fragment]) { matched = YES; break; }
        }
        if (!matched) continue;
        matchedClasses++;
        for (NSString *selectorName in boolSelectors) {
            Method method = class_getInstanceMethod(cls, NSSelectorFromString(selectorName));
            if (!BRTMethodReturnsBOOL(method)) continue;
            if (BRTMethodAlreadyHooked(method)) continue;
            BRTRecordMethodEdit(method, (IMP)BRTImpReturnNO);
            installed++;
        }
        Method blurStateMethod = class_getInstanceMethod(cls, NSSelectorFromString(@"blurState"));
        if (BRTMethodReturnsObject(blurStateMethod) && !BRTMethodAlreadyHooked(blurStateMethod)) {
            BRTRecordMethodEdit(blurStateMethod, (IMP)BRTImpReturnNil);
            installed++;
        }
    }
    free(classes);
    BRTLog("unblur hooks: %ld method(s) on %ld class(es)", (long)installed, (long)matchedClasses);
}

static void BRTRestoreUnblurHooks(void) {
    if (!BRTUnblurHooksInstalled) return;
    for (size_t i = 0; i < gBRTMethodEditCount; i++) {
        if (gBRTMethodEdits[i].method) method_setImplementation(gBRTMethodEdits[i].method, gBRTMethodEdits[i].original);
    }
    gBRTMethodEditCount = 0;
    BRTUnblurHooksInstalled = NO;
}

// ---- ゲート（"Post to view" オーバーレイ）の非表示 ------------------------
// BeReal 4.88 はオーバーレイを UIView ではなく CALayer で描くため、
// 写真の上に積まれた「背景色付きスクリム + その上の描画レイヤー群」を
// スタッキング順で見つけて hidden にする（MiniBea の BeaDownloader と同じ判定）。

@interface BRTGatingEdit : NSObject
@property (nonatomic, weak) CALayer *layer;
@property (nonatomic, assign) BOOL originalHidden;
@end
@implementation BRTGatingEdit
@end

static NSMutableArray<BRTGatingEdit *> *gBRTGatingEdits = nil;

static BOOL BRTRectMostlyInside(CGRect inner, CGRect outer) {
    CGFloat innerArea = inner.size.width * inner.size.height;
    if (innerArea <= 0) return NO;
    CGRect overlap = CGRectIntersection(inner, outer);
    if (CGRectIsNull(overlap)) return NO;
    return (overlap.size.width * overlap.size.height) / innerArea >= 0.9;
}

static BOOL BRTViewIsOnScreen(UIView *view) {
    UIWindow *window = view.window;
    if (!window) return NO;
    CGRect frame = [view convertRect:view.bounds toView:nil];
    return CGRectIntersectsRect(frame, window.bounds);
}

static BOOL BRTAnchorDisplayedProminently(UIView *anchor) {
    UIWindow *window = anchor.window;
    if (!window) return NO;
    CGRect frame = [anchor convertRect:anchor.bounds toView:nil];
    CGRect intersection = CGRectIntersection(frame, window.bounds);
    if (CGRectIsNull(intersection)) return NO;
    return intersection.size.width >= window.bounds.size.width * 0.6;
}

static void BRTCollectImageViews(UIView *view, NSMutableArray<UIImageView *> *result) {
    if (!view) return;
    if ([view isKindOfClass:[UIImageView class]]) {
        UIImageView *imageView = (UIImageView *)view;
        // BeReal の投稿写真は 1200〜1500pt 幅。アバターやアイコンを除外。
        if (imageView.image && imageView.image.size.width >= 400) [result addObject:imageView];
    }
    for (UIView *subview in view.subviews) BRTCollectImageViews(subview, result);
}

static NSArray<UIImageView *> *BRTQualifyingImages(UIView *root) {
    NSMutableArray<UIImageView *> *all = [NSMutableArray array];
    BRTCollectImageViews(root, all);
    NSMutableArray<UIImageView *> *onScreen = [NSMutableArray array];
    for (UIImageView *imageView in all) {
        if (BRTViewIsOnScreen(imageView)) [onScreen addObject:imageView];
    }
    [onScreen sortUsingComparator:^NSComparisonResult(UIImageView *a, UIImageView *b) {
        CGRect frameA = [a convertRect:a.bounds toView:nil];
        CGRect frameB = [b convertRect:b.bounds toView:nil];
        CGFloat areaA = frameA.size.width * frameA.size.height;
        CGFloat areaB = frameB.size.width * frameB.size.height;
        if (areaA > areaB) return NSOrderedAscending;
        if (areaA < areaB) return NSOrderedDescending;
        return NSOrderedSame;
    }];
    return onScreen;
}

static UIView *BRTGatingCardForPhoto(UIView *photo, NSArray<UIImageView *> *images) {
    UIView *candidate = photo.superview;
    for (NSInteger depth = 0; candidate && depth < 8; depth++) {
        NSInteger contained = 0;
        for (UIImageView *imageView in images) {
            if ([imageView isDescendantOfView:candidate]) contained++;
        }
        if (contained >= 2) return candidate;
        candidate = candidate.superview;
    }
    return nil;
}

static NSArray<CALayer *> *BRTGatingLayerCluster(UIView *photo, UIView *card) {
    CALayer *cardLayer = card.layer;
    CALayer *photoLayer = photo.layer;
    if (!cardLayer || !photoLayer) return @[];

    NSInteger photoBranch = -1;
    NSArray<CALayer *> *sublayers = cardLayer.sublayers;
    for (NSInteger i = 0; i < (NSInteger)sublayers.count && photoBranch < 0; i++) {
        for (CALayer *walk = photoLayer; walk; walk = walk.superlayer) {
            if (walk == sublayers[i]) { photoBranch = i; break; }
        }
    }
    if (photoBranch < 0) return @[];

    CGRect photoInCard = [photoLayer convertRect:photoLayer.bounds toLayer:cardLayer];
    CGFloat photoArea = MAX(photoInCard.size.width * photoInCard.size.height, 1.0);

    NSInteger scrimIndex = -1;
    for (NSInteger i = photoBranch + 1; i < (NSInteger)sublayers.count; i++) {
        CALayer *layer = sublayers[i];
        if ([layer.delegate isKindOfClass:[UIView class]]) continue; // view-backed = 写真やボタン
        if (!layer.backgroundColor) continue;
        CGRect frameInCard = [layer convertRect:layer.bounds toLayer:cardLayer];
        if (frameInCard.size.width * frameInCard.size.height < photoArea * 0.5) continue;
        if (!BRTRectMostlyInside(frameInCard, photoInCard)) continue;
        scrimIndex = i;
        break;
    }
    if (scrimIndex < 0) return @[];

    NSMutableArray<CALayer *> *cluster = [NSMutableArray array];
    for (NSInteger i = scrimIndex; i < (NSInteger)sublayers.count && cluster.count < 24; i++) {
        CALayer *layer = sublayers[i];
        if ([layer.delegate isKindOfClass:[UIView class]]) continue;
        CGRect frameInCard = [layer convertRect:layer.bounds toLayer:cardLayer];
        if (frameInCard.size.width < 1 || frameInCard.size.height < 1) continue;
        if (!BRTRectMostlyInside(frameInCard, photoInCard)) continue;
        [cluster addObject:layer];
    }
    return cluster;
}

static void BRTRestoreGatingLayers(void) {
    for (BRTGatingEdit *edit in gBRTGatingEdits) {
        CALayer *layer = edit.layer;
        if (layer) layer.hidden = edit.originalHidden;
    }
    [gBRTGatingEdits removeAllObjects];
}

static void BRTHideGatingLayersInRoot(UIView *root) {
    if (!BRTUnblurEnabled || !root) return;
    NSArray<UIImageView *> *images = BRTQualifyingImages(root);
    if (images.count == 0) return;
    if (!gBRTGatingEdits) gBRTGatingEdits = [NSMutableArray array];
    if (gBRTGatingEdits.count > 512) {
        NSMutableArray<BRTGatingEdit *> *live = [NSMutableArray array];
        for (BRTGatingEdit *edit in gBRTGatingEdits) if (edit.layer) [live addObject:edit];
        gBRTGatingEdits = live;
    }
    for (UIImageView *photo in images) {
        if (!BRTAnchorDisplayedProminently(photo)) continue;
        UIView *card = BRTGatingCardForPhoto(photo, images);
        if (!card) continue;
        NSArray<CALayer *> *cluster = BRTGatingLayerCluster(photo, card);
        for (CALayer *layer in cluster) {
            if (layer.hidden) continue;
            BRTGatingEdit *edit = [BRTGatingEdit new];
            edit.layer = layer;
            edit.originalHidden = layer.hidden;
            [gBRTGatingEdits addObject:edit];
            layer.hidden = YES;
        }
    }
}

static void BRTApplyUnblurEnabled(void) {
    if (BRTUnblurEnabled) {
        BRTInstallUnblurHooks();
        for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
            if (![scene isKindOfClass:[UIWindowScene class]]) continue;
            for (UIWindow *window in ((UIWindowScene *)scene).windows) BRTHideGatingLayersInRoot(window);
        }
    } else {
        BRTRestoreUnblurHooks();
        BRTRestoreGatingLayers();
    }
}

static const void *BRTLastLayoutScanKey = &BRTLastLayoutScanKey;
static BOOL BRTInsideLayoutScan = NO;

%hook UIViewController
- (void)viewDidLayoutSubviews {
    %orig;
    if (!BRTUnblurEnabled) return;
    NSString *className = NSStringFromClass([self class]);
    if ([className hasPrefix:@"BRT"]) return; // 自前の UI は除外
    UIView *root = self.view;
    if (!root || !root.window) return;
    CFTimeInterval now = CACurrentMediaTime();
    NSNumber *lastScan = objc_getAssociatedObject(self, BRTLastLayoutScanKey);
    if (lastScan && now - lastScan.doubleValue < 0.1) return;
    objc_setAssociatedObject(self, BRTLastLayoutScanKey, @(now), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (BRTInsideLayoutScan) return;
    BRTInsideLayoutScan = YES;
    BRTHideGatingLayersInRoot(root);
    BRTInsideLayoutScan = NO;
}
%end

// BeReal が gaussianBlur フィルタを適用する箇所を無効化（MiniBea と同じ条件）。
%hook CAFilter
- (void)setValue:(id)value forKey:(NSString *)key {
    if (BRTUnblurEnabled && self.name && [self.name isEqualToString:@"gaussianBlur"] &&
        [value isKindOfClass:[NSNumber class]] &&
        ([value isEqual:@(13)] || [value isEqual:@(8)])) {
        %orig(@0, key);
        return;
    }
    %orig;
}
%end

// ===========================================================================
// 2. 写真アプリの素材をカメラ画面・エンコーダへ流し込む
//    - アウトカメラ（背面）用とインカメラ（前面）用の 2 スロット
// ===========================================================================

typedef NS_ENUM(NSInteger, BRTMaterialKind) {
    BRTMaterialKindNone = 0,
    BRTMaterialKindImage,
    BRTMaterialKindVideo,
};

static CGImagePropertyOrientation BRTExifOrientationFromUIImageOrientation(UIImageOrientation orientation) {
    switch (orientation) {
        case UIImageOrientationUp: return kCGImagePropertyOrientationUp;
        case UIImageOrientationDown: return kCGImagePropertyOrientationDown;
        case UIImageOrientationLeft: return kCGImagePropertyOrientationLeft;
        case UIImageOrientationRight: return kCGImagePropertyOrientationRight;
        case UIImageOrientationUpMirrored: return kCGImagePropertyOrientationUpMirrored;
        case UIImageOrientationDownMirrored: return kCGImagePropertyOrientationDownMirrored;
        case UIImageOrientationLeftMirrored: return kCGImagePropertyOrientationLeftMirrored;
        case UIImageOrientationRightMirrored: return kCGImagePropertyOrientationRightMirrored;
    }
    return kCGImagePropertyOrientationUp;
}

static CIImage *BRTUprightCIImageFromUIImage(UIImage *image) {
    if (!image || !image.CGImage) return nil;
    CIImage *image2 = [CIImage imageWithCGImage:image.CGImage];
    if (image.imageOrientation != UIImageOrientationUp) {
        image2 = [image2 imageByApplyingOrientation:BRTExifOrientationFromUIImageOrientation(image.imageOrientation)];
    }
    return image2;
}

// 画像を dstW x dstH にアスペクトフィル（中央クロップ）し、必要なら回転して返す。
// rotationDegreesCCW は Core Image 座標系（y 上向き）での反時計回り角度。
static CIImage *BRTAspectFilledImage(CIImage *image, CGFloat dstW, CGFloat dstH, CGFloat rotationDegreesCCW) {
    CGRect extent = image.extent;
    if (!image || CGRectIsEmpty(extent)) return nil;

    CGFloat rotation = fmod(rotationDegreesCCW, 360.0);
    if (rotation < 0) rotation += 360.0;
    NSInteger quadrant = (NSInteger)llround(rotation / 90.0) % 4;
    BOOL swap = (quadrant == 1 || quadrant == 3);
    CGFloat uprightW = swap ? dstH : dstW;
    CGFloat uprightH = swap ? dstW : dstH;

    CGFloat scale = MAX(uprightW / extent.size.width, uprightH / extent.size.height);
    CGFloat tx = (uprightW - extent.size.width * scale) * 0.5;
    CGFloat ty = (uprightH - extent.size.height * scale) * 0.5;
    CGAffineTransform transform = CGAffineTransformMakeScale(scale, scale);
    transform = CGAffineTransformTranslate(transform, tx / scale - extent.origin.x, ty / scale - extent.origin.y);

    CIImage *filled = [[image imageByClampingToExtent] imageByApplyingTransform:transform];
    CIImage *canvas = [filled imageByCroppingToRect:CGRectMake(0, 0, uprightW, uprightH)];

    if (quadrant == 1) {
        canvas = [canvas imageByApplyingTransform:CGAffineTransformMakeRotation(M_PI_2)];
        canvas = [canvas imageByApplyingTransform:CGAffineTransformMakeTranslation(uprightH, 0)];
    } else if (quadrant == 2) {
        canvas = [canvas imageByApplyingTransform:CGAffineTransformMakeRotation(M_PI)];
        canvas = [canvas imageByApplyingTransform:CGAffineTransformMakeTranslation(uprightW, uprightH)];
    } else if (quadrant == 3) {
        canvas = [canvas imageByApplyingTransform:CGAffineTransformMakeRotation(-M_PI_2)];
        canvas = [canvas imageByApplyingTransform:CGAffineTransformMakeTranslation(0, uprightW)];
    }
    return canvas;
}

@interface BRTMediaOverride : NSObject
@property (nonatomic, assign, readonly) AVCaptureDevicePosition cameraPosition; // Back = アウトカメラ / Front = インカメラ
@property (nonatomic, strong) UIImage *stillImage;      // 画像、または動画のポスター
@property (nonatomic, strong) NSData *stillImageJPEG;
@property (nonatomic, copy) NSURL *videoFileURL;
+ (instancetype)overrideForPosition:(AVCaptureDevicePosition)position;
+ (instancetype)backOverride;
+ (instancetype)frontOverride;
- (BOOL)isActive;
- (BOOL)isVideo;
- (void)activateWithImage:(UIImage *)image;
- (void)activateWithVideoURL:(NSURL *)url posterImage:(UIImage *)poster;
- (void)deactivate;
- (BOOL)renderIntoPixelBuffer:(CVPixelBufferRef)dst presentationTime:(CMTime)pts preRotation:(CGFloat)degreesCCW;
- (CVPixelBufferRef)newStillPixelBuffer CF_RETURNS_RETAINED;
@end

@interface BRTMediaOverride ()
@property (nonatomic, assign, readwrite) AVCaptureDevicePosition cameraPosition;
- (void)resetInternal;
- (BOOL)startVideoReader;
- (BOOL)readNextVideoFrameIntoCache;
- (CMSampleBufferRef)copyVideoSampleBufferForElapsed:(NSTimeInterval)elapsed CF_RETURNS_RETAINED;
- (BOOL)renderCIImage:(CIImage *)source intoPixelBuffer:(CVPixelBufferRef)dst rotationCCW:(CGFloat)degrees;
@end

@implementation BRTMediaOverride {
    BRTMaterialKind _kind;
    CIImage *_stillCIImage;
    AVAsset *_videoAsset;
    AVAssetTrack *_videoTrack;
    CGAffineTransform _videoTransform;
    NSTimeInterval _videoDuration;
    NSTimeInterval _videoFrameInterval;
    AVAssetReader *_videoReader;
    AVAssetReaderTrackOutput *_videoReaderOutput;
    CMSampleBufferRef _cachedVideoFrame;
    NSTimeInterval _cachedVideoFrameTime;
    BOOL _hasVideoAnchor;
    CMTime _videoAnchorPTS;
    CIContext *_ciContext;
    CGColorSpaceRef _colorSpace;
    NSURL *_ownedVideoFileURL;
}

+ (instancetype)overrideForPosition:(AVCaptureDevicePosition)position {
    return (position == AVCaptureDevicePositionFront) ? [self frontOverride] : [self backOverride];
}

+ (instancetype)backOverride {
    static BRTMediaOverride *instance;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[BRTMediaOverride alloc] init];
        instance.cameraPosition = AVCaptureDevicePositionBack;
    });
    return instance;
}

+ (instancetype)frontOverride {
    static BRTMediaOverride *instance;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[BRTMediaOverride alloc] init];
        instance.cameraPosition = AVCaptureDevicePositionFront;
    });
    return instance;
}

- (BOOL)isActive { return _kind != BRTMaterialKindNone; }
- (BOOL)isVideo { return _kind == BRTMaterialKindVideo; }

- (void)resetInternal {
    _kind = BRTMaterialKindNone;
    if (_cachedVideoFrame) { CFRelease(_cachedVideoFrame); _cachedVideoFrame = NULL; }
    _cachedVideoFrameTime = 0;
    _videoReaderOutput = nil;
    if (_videoReader) { [_videoReader cancelReading]; _videoReader = nil; }
    _videoAsset = nil;
    _videoTrack = nil;
    _videoDuration = 0;
    _videoFrameInterval = 1.0 / 30.0;
    _hasVideoAnchor = NO;
    self.stillImage = nil;
    self.stillImageJPEG = nil;
    _stillCIImage = nil;
    if (_ownedVideoFileURL) {
        NSURL *owned = _ownedVideoFileURL;
        _ownedVideoFileURL = nil;
        if ([owned.path hasPrefix:NSTemporaryDirectory()]) [[NSFileManager defaultManager] removeItemAtURL:owned error:nil];
    }
    self.videoFileURL = nil;
}

- (void)activateWithImage:(UIImage *)image {
    if (!image) return;
    @synchronized(self) {
        [self resetInternal];
        _kind = BRTMaterialKindImage;
        self.stillImage = image;
        self.stillImageJPEG = UIImageJPEGRepresentation(image, 0.92);
        _stillCIImage = BRTUprightCIImageFromUIImage(image);
        _hasVideoAnchor = NO;
        BRTLog("material[%{public}@]: image %.0fx%.0f pt", BRTPositionName(self.cameraPosition), image.size.width, image.size.height);
    }
}

- (void)activateWithVideoURL:(NSURL *)url posterImage:(UIImage *)poster {
    if (!url) return;
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:url options:@{AVURLAssetPreferPreciseDurationAndTimingKey: @YES}];
    AVAssetTrack *track = [asset tracksWithMediaType:AVMediaTypeVideo].firstObject;
    NSTimeInterval duration = CMTimeGetSeconds(asset.duration);
    if (!track || !isfinite(duration) || duration <= 0.01) {
        BRTLogError("video unusable: track=%{public}@ duration=%f", track, duration);
        return;
    }
    @synchronized(self) {
        [self resetInternal];
        _kind = BRTMaterialKindVideo;
        _ownedVideoFileURL = url;
        self.videoFileURL = url;
        _videoAsset = asset;
        _videoTrack = track;
        _videoTransform = track.preferredTransform;
        _videoDuration = duration;
        double frameDuration = CMTimeGetSeconds(track.minFrameDuration);
        _videoFrameInterval = (isfinite(frameDuration) && frameDuration > 0.001 && frameDuration < 1.0) ? frameDuration : (1.0 / 30.0);
        self.stillImage = poster;
        self.stillImageJPEG = poster ? UIImageJPEGRepresentation(poster, 0.92) : nil;
        _stillCIImage = poster ? BRTUprightCIImageFromUIImage(poster) : nil;
        _hasVideoAnchor = NO;
        BRTLog("material[%{public}@]: video %.2fs %.0fx%.0f", BRTPositionName(self.cameraPosition), duration, track.naturalSize.width, track.naturalSize.height);
    }
}

- (void)deactivate {
    @synchronized(self) {
        if (_kind == BRTMaterialKindNone) return;
        [self resetInternal];
        BRTLog("material[%{public}@]: cleared", BRTPositionName(self.cameraPosition));
    }
}

- (void)dealloc {
    if (_cachedVideoFrame) CFRelease(_cachedVideoFrame);
    if (_videoReader) [_videoReader cancelReading];
    if (_colorSpace) CGColorSpaceRelease(_colorSpace);
}

- (BOOL)startVideoReader {
    if (!_videoAsset || !_videoTrack) return NO;
    if (_videoReader) { [_videoReader cancelReading]; _videoReader = nil; _videoReaderOutput = nil; }
    if (_cachedVideoFrame) { CFRelease(_cachedVideoFrame); _cachedVideoFrame = NULL; }
    NSError *error = nil;
    AVAssetReader *reader = [[AVAssetReader alloc] initWithAsset:_videoAsset error:&error];
    if (!reader) { BRTLogError("AVAssetReader init: %{public}@", error.localizedDescription); return NO; }
    NSDictionary *settings = @{(id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA)};
    AVAssetReaderTrackOutput *output = [[AVAssetReaderTrackOutput alloc] initWithTrack:_videoTrack outputSettings:settings];
    output.alwaysCopiesSampleData = NO;
    if (![reader canAddOutput:output]) { BRTLogError("AVAssetReader cannot add video output"); return NO; }
    [reader addOutput:output];
    if (![reader startReading]) { BRTLogError("AVAssetReader startReading: %{public}@", reader.error.localizedDescription); return NO; }
    _videoReader = reader;
    _videoReaderOutput = output;
    return YES;
}

- (BOOL)readNextVideoFrameIntoCache {
    if (!_videoReaderOutput) return NO;
    CMSampleBufferRef sampleBuffer = [_videoReaderOutput copyNextSampleBuffer];
    if (!sampleBuffer) return NO;
    if (_cachedVideoFrame) CFRelease(_cachedVideoFrame);
    _cachedVideoFrame = sampleBuffer; // +1
    double pts = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sampleBuffer));
    _cachedVideoFrameTime = isfinite(pts) ? pts : 0;
    return YES;
}

- (CMSampleBufferRef)copyVideoSampleBufferForElapsed:(NSTimeInterval)elapsed {
    if (_videoDuration <= 0.01) return NULL;
    double target = fmod(elapsed, _videoDuration);
    if (target < 0) target += _videoDuration;

    if (!_videoReader) { if (![self startVideoReader]) return NULL; }
    if (_cachedVideoFrame && target < _cachedVideoFrameTime - 0.05) {
        // ループして先頭に戻った
        if (![self startVideoReader]) return NULL;
    }
    if (!_cachedVideoFrame) {
        if (![self readNextVideoFrameIntoCache]) {
            if (![self startVideoReader] || ![self readNextVideoFrameIntoCache]) return NULL;
        }
    }
    NSInteger guard = 0;
    while (_cachedVideoFrameTime + _videoFrameInterval * 0.5 < target && guard++ < 2000) {
        if (![self readNextVideoFrameIntoCache]) {
            // 終端に達したら先頭からループ
            if (![self startVideoReader] || ![self readNextVideoFrameIntoCache]) break;
        }
    }
    return _cachedVideoFrame ? (CMSampleBufferRef)CFRetain(_cachedVideoFrame) : NULL;
}

- (BOOL)renderCIImage:(CIImage *)source intoPixelBuffer:(CVPixelBufferRef)dst rotationCCW:(CGFloat)degrees {
    if (!source || !dst) return NO;
    size_t width = CVPixelBufferGetWidth(dst);
    size_t height = CVPixelBufferGetHeight(dst);
    if (width == 0 || height == 0) return NO;
    CIImage *output = BRTAspectFilledImage(source, (CGFloat)width, (CGFloat)height, degrees);
    if (!output) return NO;
    if (!_ciContext) _ciContext = [CIContext contextWithOptions:nil];
    if (!_colorSpace) _colorSpace = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    @try {
        [_ciContext render:output toCVPixelBuffer:dst bounds:CGRectMake(0, 0, (CGFloat)width, (CGFloat)height) colorSpace:_colorSpace];
    } @catch (NSException *exception) {
        BRTLogError("CIContext render exception: %{public}@", exception.reason);
        return NO;
    }
    return YES;
}

- (BOOL)renderIntoPixelBuffer:(CVPixelBufferRef)dst presentationTime:(CMTime)pts preRotation:(CGFloat)degreesCCW {
    @autoreleasepool {
        @synchronized(self) {
            if (_kind == BRTMaterialKindNone || !dst) return NO;

            if (_kind == BRTMaterialKindImage) {
                return [self renderCIImage:_stillCIImage intoPixelBuffer:dst rotationCCW:degreesCCW];
            }

            double elapsed = 0;
            if (CMTIME_IS_VALID(pts)) {
                if (!_hasVideoAnchor) { _hasVideoAnchor = YES; _videoAnchorPTS = pts; }
                double delta = CMTimeGetSeconds(CMTimeSubtract(pts, _videoAnchorPTS));
                if (isfinite(delta) && delta > 0) elapsed = delta;
            }
            CMSampleBufferRef sampleBuffer = [self copyVideoSampleBufferForElapsed:elapsed];
            if (!sampleBuffer) return NO;
            CVImageBufferRef pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer);
            CIImage *frame = pixelBuffer ? [CIImage imageWithCVPixelBuffer:pixelBuffer] : nil;
            BOOL rendered = NO;
            if (frame) {
                CIImage *oriented = [frame imageByApplyingTransform:_videoTransform];
                CGRect extent = oriented.extent;
                if (!CGRectIsEmpty(extent)) {
                    oriented = [oriented imageByApplyingTransform:CGAffineTransformMakeTranslation(-extent.origin.x, -extent.origin.y)];
                    rendered = [self renderCIImage:oriented intoPixelBuffer:dst rotationCCW:degreesCCW];
                }
            }
            CFRelease(sampleBuffer);
            return rendered;
        }
    }
}

- (CVPixelBufferRef)newStillPixelBuffer {
    @synchronized(self) {
        CIImage *image = _stillCIImage;
        if (!image) return NULL;
        CGRect extent = image.extent;
        if (CGRectIsEmpty(extent)) return NULL;
        CGFloat maxDimension = 2048.0;
        CGFloat scale = MIN(1.0, maxDimension / MAX(extent.size.width, extent.size.height));
        size_t width = MAX((size_t)1, (size_t)llround(extent.size.width * scale));
        size_t height = MAX((size_t)1, (size_t)llround(extent.size.height * scale));
        CVPixelBufferRef buffer = BRTCreatePixelBuffer(width, height, kCVPixelFormatType_32BGRA);
        if (!buffer) return NULL;
        if (![self renderCIImage:image intoPixelBuffer:buffer rotationCCW:0]) {
            CVPixelBufferRelease(buffer);
            return NULL;
        }
        return buffer;
    }
}

@end

// ---- カメラ活動の記録 ------------------------------------------------------
static _Atomic(CFTimeInterval) gBRTLastCameraActivity = 0;
static _Atomic(int) gBRTCaptureSessionCount = 0;
static _Atomic(CFTimeInterval) gBRTLastProxyReplacement = 0;
static _Atomic(int) gBRTMainPreviewPosition = AVCaptureDevicePositionBack;
static const void *BRTSessionRunningKey = &BRTSessionRunningKey;

static inline void BRTNoteCameraActivity(void) {
    atomic_store_explicit(&gBRTLastCameraActivity, CACurrentMediaTime(), memory_order_relaxed);
}
static inline CFTimeInterval BRTLastCameraActivity(void) {
    return atomic_load_explicit(&gBRTLastCameraActivity, memory_order_relaxed);
}
static inline BOOL BRTCaptureSessionRunning(void) {
    return atomic_load_explicit(&gBRTCaptureSessionCount, memory_order_relaxed) > 0;
}

static void BRTNoteSessionDidStart(AVCaptureSession *session) {
    BOOL wasRunning = [objc_getAssociatedObject(session, BRTSessionRunningKey) boolValue];
    if (!wasRunning) {
        objc_setAssociatedObject(session, BRTSessionRunningKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        atomic_fetch_add_explicit(&gBRTCaptureSessionCount, 1, memory_order_relaxed);
    }
    BRTNoteCameraActivity();
}

static void BRTNoteSessionDidStop(AVCaptureSession *session) {
    BOOL wasRunning = [objc_getAssociatedObject(session, BRTSessionRunningKey) boolValue];
    if (wasRunning) {
        objc_setAssociatedObject(session, BRTSessionRunningKey, @NO, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        int previous = atomic_fetch_sub_explicit(&gBRTCaptureSessionCount, 1, memory_order_relaxed);
        if (previous <= 0) atomic_store_explicit(&gBRTCaptureSessionCount, 0, memory_order_relaxed);
    }
}

%hook AVCaptureSession
- (void)startRunning {
    %orig;
    BRTNoteSessionDidStart(self);
}
- (void)stopRunning {
    %orig;
    BRTNoteSessionDidStop(self);
}
%end

// BeReal の同時撮影（フロント + 背面）は AVCaptureMultiCamSession の場合があるため
%hook AVCaptureMultiCamSession
- (void)startRunning {
    %orig;
    BRTNoteSessionDidStart(self);
}
- (void)stopRunning {
    %orig;
    BRTNoteSessionDidStop(self);
}
%end

// ---- カメラのフレームを差し替える（AVCaptureVideoDataOutput 委譲プロキシ） ----

static AVCaptureDevicePosition BRTDevicePositionForConnection(AVCaptureConnection *connection) {
    for (AVCaptureInputPort *port in connection.inputPorts) {
        AVCaptureInput *input = port.input;
        if ([input isKindOfClass:[AVCaptureDeviceInput class]]) {
            return ((AVCaptureDeviceInput *)input).device.position;
        }
    }
    return AVCaptureDevicePositionUnspecified;
}

static CMSampleBufferRef BRTCreateReplacementVideoSampleBuffer(CMSampleBufferRef original,
                                                                AVCaptureConnection *connection,
                                                                BRTMediaOverride *material) {
    CVImageBufferRef source = CMSampleBufferGetImageBuffer(original);
    if (!source) return NULL;
    size_t width = CVPixelBufferGetWidth(source);
    size_t height = CVPixelBufferGetHeight(source);
    OSType format = CVPixelBufferGetPixelFormatType(source);

    // 接続がポートレート向けに物理回転済みなら buffer は既に縦。横のままなら
    // BeReal 側が行う表示回転（時計回り）を打ち消すよう、先に反時計回りで描く。
    CGFloat preRotation = 0;
    if (width > height) {
        CGFloat displayCW = 90.0;
        if (NSProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 17) {
            SEL angleSelector = NSSelectorFromString(@"videoRotationAngle");
            if ([connection respondsToSelector:angleSelector]) {
                CGFloat angle = [[connection valueForKey:@"videoRotationAngle"] doubleValue];
                if (angle == 90.0 || angle == 180.0 || angle == 270.0) displayCW = angle;
            }
        } else {
            AVCaptureVideoOrientation orientation = connection.videoOrientation;
            if (orientation == AVCaptureVideoOrientationPortraitUpsideDown) displayCW = 270.0;
            else if (orientation == AVCaptureVideoOrientationLandscapeRight) displayCW = 180.0;
            else if (orientation == AVCaptureVideoOrientationLandscapeLeft) displayCW = 0.0;
        }
        preRotation = displayCW;
    }

    CMTime pts = CMSampleBufferGetOutputPresentationTimeStamp(original);
    if (!CMTIME_IS_VALID(pts)) pts = CMSampleBufferGetPresentationTimeStamp(original);

    CVPixelBufferRef destination = BRTCreatePixelBuffer(width, height, format);
    BOOL rendered = (destination != NULL) && [material renderIntoPixelBuffer:destination presentationTime:pts preRotation:preRotation];
    if (!rendered) {
        if (destination) { CVPixelBufferRelease(destination); destination = NULL; }
        // 最終手段: Core Image が必ず描ける BGRA で届ける
        destination = BRTCreatePixelBuffer(width, height, kCVPixelFormatType_32BGRA);
        rendered = (destination != NULL) && [material renderIntoPixelBuffer:destination presentationTime:pts preRotation:preRotation];
    }
    if (!rendered) { if (destination) CVPixelBufferRelease(destination); return NULL; }

    CMVideoFormatDescriptionRef formatDescription = NULL;
    if (CMVideoFormatDescriptionCreateForImageBuffer(kCFAllocatorDefault, destination, &formatDescription) != noErr || !formatDescription) {
        CVPixelBufferRelease(destination);
        return NULL;
    }
    CMSampleTimingInfo timing = {0};
    CMTime duration = CMSampleBufferGetOutputDuration(original);
    double durationSeconds = CMTimeGetSeconds(duration);
    timing.duration = (CMTIME_IS_VALID(duration) && isfinite(durationSeconds) && durationSeconds > 0) ? duration : CMTimeMake(1, 30);
    timing.presentationTimeStamp = CMTIME_IS_VALID(pts) ? pts : kCMTimeZero;
    timing.decodeTimeStamp = kCMTimeInvalid;

    CMSampleBufferRef output = NULL;
    OSStatus status = CMSampleBufferCreateReadyWithImageBuffer(kCFAllocatorDefault, destination, formatDescription, &timing, &output);
    CFRelease(formatDescription);
    CVPixelBufferRelease(destination);
    if (status != noErr) {
        BRTLogError("sample buffer create failed: %d", (int)status);
        return NULL;
    }
    return output;
}

@interface BRTFrameProxy : NSObject
@property (nonatomic, strong) id<AVCaptureVideoDataOutputSampleBufferDelegate> originalDelegate;
@end

@implementation BRTFrameProxy
- (void)captureOutput:(AVCaptureOutput *)output didOutputSampleBuffer:(CMSampleBufferRef)sampleBuffer fromConnection:(AVCaptureConnection *)connection {
    BRTNoteCameraActivity();
    id<AVCaptureVideoDataOutputSampleBufferDelegate> original = self.originalDelegate;
    if (!original) return;

    AVCaptureDevicePosition position = BRTDevicePositionForConnection(connection);
    BRTMediaOverride *material = [BRTMediaOverride overrideForPosition:position];
    if ([material isActive]) {
        CMSampleBufferRef replacement = BRTCreateReplacementVideoSampleBuffer(sampleBuffer, connection, material);
        if (replacement) {
            atomic_store_explicit(&gBRTLastProxyReplacement, CACurrentMediaTime(), memory_order_relaxed);
            [original captureOutput:output didOutputSampleBuffer:replacement fromConnection:connection];
            CFRelease(replacement);
            return;
        }
    }
    [original captureOutput:output didOutputSampleBuffer:sampleBuffer fromConnection:connection];
}

- (void)captureOutput:(AVCaptureOutput *)output didDropSampleBuffer:(CMSampleBufferRef)sampleBuffer fromConnection:(AVCaptureConnection *)connection {
    id<AVCaptureVideoDataOutputSampleBufferDelegate> original = self.originalDelegate;
    if ([original respondsToSelector:@selector(captureOutput:didDropSampleBuffer:fromConnection:)]) {
        [original captureOutput:output didDropSampleBuffer:sampleBuffer fromConnection:connection];
    }
}
@end

static const void *BRTFrameProxyKey = &BRTFrameProxyKey;

%hook AVCaptureVideoDataOutput
- (void)setSampleBufferDelegate:(id<AVCaptureVideoDataOutputSampleBufferDelegate>)sampleBufferDelegate queue:(dispatch_queue_t)sampleBufferCallbackQueue {
    if (!sampleBufferDelegate || [sampleBufferDelegate isKindOfClass:[BRTFrameProxy class]]) {
        %orig(sampleBufferDelegate, sampleBufferCallbackQueue);
        return;
    }
    // videoSettings が nil（既定の YUV）なら BGRA に固定し、差し替えフレームと
    // 実カメラフレームの形式を一致させる。既に BeReal が形式を指定している場合は触らない。
    if (self.videoSettings == nil) {
        @try {
            self.videoSettings = @{(id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA)};
        } @catch (NSException *exception) {
            BRTLogError("set videoSettings failed: %{public}@", exception.reason);
        }
    }
    BRTFrameProxy *proxy = [[BRTFrameProxy alloc] init];
    proxy.originalDelegate = sampleBufferDelegate;
    objc_setAssociatedObject(self, BRTFrameProxyKey, proxy, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    %orig((id<AVCaptureVideoDataOutputSampleBufferDelegate>)proxy, sampleBufferCallbackQueue);
}
%end

// ---- BeReal 自身のエンコーダ（AVAssetWriterInput / PixelBufferAdaptor）へ流す ----
// フレーム差し替えプロキシが動いている間は、その差し替え済みフレームが
// エンコーダへ渡っている可能性が高いので二重に上書きしない。
// プロキシが動いていない場合のみ、メインプレビューのカメラ位置の素材で補う。

static __thread BOOL tBRTInsideAdaptorAppend = NO;

static CMSampleBufferRef BRTCreateReplacementEncoderSampleBuffer(CMSampleBufferRef original, BRTMediaOverride *material) {
    CVImageBufferRef source = CMSampleBufferGetImageBuffer(original);
    if (!source) return NULL;
    size_t width = CVPixelBufferGetWidth(source);
    size_t height = CVPixelBufferGetHeight(source);
    OSType format = CVPixelBufferGetPixelFormatType(source);
    CMTime pts = CMSampleBufferGetOutputPresentationTimeStamp(original);
    if (!CMTIME_IS_VALID(pts)) pts = CMSampleBufferGetPresentationTimeStamp(original);

    CVPixelBufferRef destination = BRTCreatePixelBuffer(width, height, format);
    BOOL rendered = (destination != NULL) && [material renderIntoPixelBuffer:destination presentationTime:pts preRotation:0];
    if (!rendered) {
        if (destination) { CVPixelBufferRelease(destination); destination = NULL; }
        destination = BRTCreatePixelBuffer(width, height, kCVPixelFormatType_32BGRA);
        rendered = (destination != NULL) && [material renderIntoPixelBuffer:destination presentationTime:pts preRotation:0];
    }
    if (!rendered) { if (destination) CVPixelBufferRelease(destination); return NULL; }

    CMVideoFormatDescriptionRef formatDescription = NULL;
    if (CMVideoFormatDescriptionCreateForImageBuffer(kCFAllocatorDefault, destination, &formatDescription) != noErr || !formatDescription) {
        CVPixelBufferRelease(destination);
        return NULL;
    }
    CMSampleTimingInfo timing = {0};
    CMTime duration = CMSampleBufferGetOutputDuration(original);
    double durationSeconds = CMTimeGetSeconds(duration);
    timing.duration = (CMTIME_IS_VALID(duration) && isfinite(durationSeconds) && durationSeconds > 0) ? duration : CMTimeMake(1, 30);
    timing.presentationTimeStamp = CMTIME_IS_VALID(pts) ? pts : kCMTimeZero;
    timing.decodeTimeStamp = kCMTimeInvalid;

    CMSampleBufferRef output = NULL;
    OSStatus status = CMSampleBufferCreateReadyWithImageBuffer(kCFAllocatorDefault, destination, formatDescription, &timing, &output);
    CFRelease(formatDescription);
    CVPixelBufferRelease(destination);
    return (status == noErr) ? output : NULL;
}

static BRTMediaOverride *BRTEncoderFallbackMaterial(void) {
    CFTimeInterval lastReplacement = atomic_load_explicit(&gBRTLastProxyReplacement, memory_order_relaxed);
    if (lastReplacement > 0 && (CACurrentMediaTime() - lastReplacement) < 1.0) return nil;
    AVCaptureDevicePosition mainPosition = (AVCaptureDevicePosition)atomic_load_explicit(&gBRTMainPreviewPosition, memory_order_relaxed);
    BRTMediaOverride *mainMaterial = [BRTMediaOverride overrideForPosition:mainPosition];
    if ([mainMaterial isActive]) return mainMaterial;
    AVCaptureDevicePosition otherPosition = (mainPosition == AVCaptureDevicePositionFront) ? AVCaptureDevicePositionBack : AVCaptureDevicePositionFront;
    BRTMediaOverride *otherMaterial = [BRTMediaOverride overrideForPosition:otherPosition];
    return [otherMaterial isActive] ? otherMaterial : nil;
}

%hook AVAssetWriterInput
- (BOOL)appendSampleBuffer:(CMSampleBufferRef)sampleBuffer {
    if (!tBRTInsideAdaptorAppend && sampleBuffer && [self.mediaType isEqualToString:AVMediaTypeVideo] &&
        CMSampleBufferGetImageBuffer(sampleBuffer) != NULL) {
        BRTMediaOverride *material = BRTEncoderFallbackMaterial();
        if (material) {
            CMSampleBufferRef replacement = BRTCreateReplacementEncoderSampleBuffer(sampleBuffer, material);
            if (replacement) {
                BRTLog("encoder frame replaced (appendSampleBuffer:) [%{public}@]", BRTPositionName(material.cameraPosition));
                BOOL ok = %orig(replacement);
                CFRelease(replacement);
                return ok;
            }
        }
    }
    return %orig(sampleBuffer);
}
%end

%hook AVAssetWriterInputPixelBufferAdaptor
- (BOOL)appendPixelBuffer:(CVPixelBufferRef)pixelBuffer withPresentationTime:(CMTime)presentationTime {
    AVAssetWriterInput *input = self.assetWriterInput;
    BRTMediaOverride *material = BRTEncoderFallbackMaterial();
    if (input && [input.mediaType isEqualToString:AVMediaTypeVideo] && material) {
        CVPixelBufferPoolRef pool = self.pixelBufferPool;
        CVPixelBufferRef destination = NULL;
        if (pool && CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &destination) == kCVReturnSuccess && destination) {
            if ([material renderIntoPixelBuffer:destination presentationTime:presentationTime preRotation:0]) {
                tBRTInsideAdaptorAppend = YES;
                BOOL ok = %orig(destination, presentationTime);
                tBRTInsideAdaptorAppend = NO;
                CVPixelBufferRelease(destination);
                return ok;
            }
            CVPixelBufferRelease(destination);
        }
    }
    return %orig(pixelBuffer, presentationTime);
}
%end

// ---- AVCapturePhotoOutput 経由の写真も差し替える（フォールバック経路） ----

static NSMutableDictionary<NSNumber *, NSNumber *> *BRTPhotoPositions(void) {
    static NSMutableDictionary *dictionary;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ dictionary = [NSMutableDictionary dictionary]; });
    return dictionary;
}

static void BRTRecordPhotoPosition(int64_t uniqueID, AVCaptureDevicePosition position) {
    NSMutableDictionary *dictionary = BRTPhotoPositions();
    @synchronized(dictionary) {
        if (dictionary.count > 32) [dictionary removeAllObjects];
        dictionary[@(uniqueID)] = @(position);
    }
}

static BRTMediaOverride *BRTActiveMaterialForPhoto(AVCapturePhoto *photo) {
    AVCaptureDevicePosition position = AVCaptureDevicePositionBack; // 位置不明時は従来どおりアウトカメラ扱い
    if ([photo respondsToSelector:@selector(resolvedSettings)]) {
        AVCaptureResolvedPhotoSettings *settings = photo.resolvedSettings;
        if (settings) {
            NSNumber *recorded = nil;
            NSMutableDictionary *dictionary = BRTPhotoPositions();
            @synchronized(dictionary) { recorded = dictionary[@(settings.uniqueID)]; }
            if (recorded) position = (AVCaptureDevicePosition)recorded.integerValue;
        }
    }
    BRTMediaOverride *material = [BRTMediaOverride overrideForPosition:position];
    return [material isActive] ? material : nil;
}

%hook AVCapturePhotoOutput
- (void)capturePhotoWithSettings:(AVCapturePhotoSettings *)settings delegate:(id<AVCapturePhotoCaptureDelegate>)delegate {
    if (settings) {
        AVCaptureDevicePosition position = AVCaptureDevicePositionUnspecified;
        for (AVCaptureConnection *connection in self.connections) {
            AVCaptureDevicePosition candidate = BRTDevicePositionForConnection(connection);
            if (candidate != AVCaptureDevicePositionUnspecified) { position = candidate; break; }
        }
        BRTRecordPhotoPosition(settings.uniqueID, position);
    }
    %orig;
}
%end

%hook AVCapturePhoto
- (NSData *)fileDataRepresentation {
    BRTMediaOverride *material = BRTActiveMaterialForPhoto(self);
    if (material) {
        NSData *jpeg = material.stillImageJPEG;
        if (jpeg.length > 0) return jpeg;
    }
    return %orig;
}
- (CGImageRef)cgImageRepresentation {
    BRTMediaOverride *material = BRTActiveMaterialForPhoto(self);
    if (material) {
        CGImageRef image = material.stillImage.CGImage;
        if (image) return (CGImageRef)CFRetain(image);
    }
    return %orig;
}
- (CVPixelBufferRef)pixelBuffer {
    BRTMediaOverride *material = BRTActiveMaterialForPhoto(self);
    if (material) {
        CVPixelBufferRef buffer = [material newStillPixelBuffer];
        if (buffer) return buffer;
    }
    return %orig;
}
%end

// ===========================================================================
// 3. カメラ画面の UI（2 スロットの素材選択ボタン・プレビュー重ね表示・PHPicker）
// ===========================================================================

static UIImage *BRTPosterImageForVideoURL(NSURL *url) {
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:url options:@{AVURLAssetPreferPreciseDurationAndTimingKey: @YES}];
    AVAssetImageGenerator *generator = [[AVAssetImageGenerator alloc] initWithAsset:asset];
    generator.appliesPreferredTrackTransform = YES;
    generator.maximumSize = CGSizeMake(2048, 2048);
    NSTimeInterval duration = CMTimeGetSeconds(asset.duration);
    CMTime time = CMTimeMakeWithSeconds((isfinite(duration) && duration > 0.2) ? MIN(0.5, duration * 0.5) : 0.0, 600);
    NSError *error = nil;
    CGImageRef imageRef = [generator copyCGImageAtTime:time actualTime:NULL error:&error];
    if (!imageRef) {
        BRTLogError("poster frame failed: %{public}@", error.localizedDescription);
        return nil;
    }
    UIImage *image = [UIImage imageWithCGImage:imageRef];
    CGImageRelease(imageRef);
    return image;
}

static void BRTCollectPreviewLayers(CALayer *layer, NSMutableArray<AVCaptureVideoPreviewLayer *> *result) {
    if (!layer) return;
    if ([layer isKindOfClass:[AVCaptureVideoPreviewLayer class]]) [result addObject:(AVCaptureVideoPreviewLayer *)layer];
    for (CALayer *sublayer in layer.sublayers) BRTCollectPreviewLayers(sublayer, result);
}

static BOOL BRTLayerIsEffectivelyHidden(CALayer *layer) {
    for (CALayer *walk = layer; walk; walk = walk.superlayer) {
        if (walk.hidden || walk.opacity <= 0.01) return YES;
    }
    return NO;
}

static BOOL BRTLayerBelongsToLayer(CALayer *layer, CALayer *root) {
    for (CALayer *walk = layer; walk; walk = walk.superlayer) {
        if (walk == root) return YES;
    }
    return NO;
}

static AVCaptureDevicePosition BRTPositionForPreviewLayer(AVCaptureVideoPreviewLayer *layer) {
    if (!layer) return AVCaptureDevicePositionUnspecified;
    AVCaptureDevicePosition position = BRTDevicePositionForConnection(layer.connection);
    if (position != AVCaptureDevicePositionUnspecified) return position;
    NSMutableSet<NSNumber *> *positions = [NSMutableSet set];
    for (AVCaptureInput *input in layer.session.inputs) {
        if (![input isKindOfClass:[AVCaptureDeviceInput class]]) continue;
        AVCaptureDevice *device = ((AVCaptureDeviceInput *)input).device;
        if (device) [positions addObject:@(device.position)];
    }
    if (positions.count == 1) return (AVCaptureDevicePosition)positions.anyObject.integerValue;
    return AVCaptureDevicePositionUnspecified;
}

// フォアグラウンドの全ウィンドウから、表示中の AVCaptureVideoPreviewLayer を面積の大きい順に返す
static NSArray<AVCaptureVideoPreviewLayer *> *BRTVisiblePreviewLayers(void) {
    NSMutableArray<AVCaptureVideoPreviewLayer *> *all = [NSMutableArray array];
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) continue;
        UIWindowScene *windowScene = (UIWindowScene *)scene;
        if (windowScene.activationState != UISceneActivationStateForegroundActive) continue;
        for (UIWindow *window in windowScene.windows) {
            if (window.hidden || window.alpha <= 0.01) continue;
            if (!window.layer) continue;
            BRTCollectPreviewLayers(window.layer, all);
        }
    }
    NSMutableArray<AVCaptureVideoPreviewLayer *> *visible = [NSMutableArray array];
    for (AVCaptureVideoPreviewLayer *layer in all) {
        if (!layer.superlayer) continue;
        if (BRTLayerIsEffectivelyHidden(layer)) continue;
        CGSize size = layer.bounds.size;
        if (size.width < 2.0 || size.height < 2.0) continue;
        [visible addObject:layer];
    }
    [visible sortUsingComparator:^NSComparisonResult(AVCaptureVideoPreviewLayer *a, AVCaptureVideoPreviewLayer *b) {
        CGFloat areaA = a.bounds.size.width * a.bounds.size.height;
        CGFloat areaB = b.bounds.size.width * b.bounds.size.height;
        if (areaA > areaB) return NSOrderedAscending;
        if (areaA < areaB) return NSOrderedDescending;
        return NSOrderedSame;
    }];
    return visible;
}

// カメラ位置ごとのプレビュー重ね表示・フォールバック表示の状態
@interface BRTSlotOverlay : NSObject
@property (nonatomic, assign) AVCaptureDevicePosition position;
@property (nonatomic, strong) CALayer *imageLayer;
@property (nonatomic, strong) AVQueuePlayer *player;
@property (nonatomic, strong) id looper;
@property (nonatomic, strong) AVPlayerLayer *playerLayer;
@property (nonatomic, strong) UIView *fallbackContainer;
@property (nonatomic, strong) UIImageView *fallbackImageView;
@property (nonatomic, strong) UILabel *fallbackLabel;
@end

@implementation BRTSlotOverlay
@end

@interface BRTCameraUI : NSObject <PHPickerViewControllerDelegate>
+ (instancetype)shared;
- (void)start;
- (void)resetPreviewOverlayForPosition:(AVCaptureDevicePosition)position;
@end

@implementation BRTCameraUI {
    NSTimer *_timer;
    UIButton *_backButton;   // アウトカメラ用
    UIButton *_frontButton;  // インカメラ用
    NSMutableDictionary<NSNumber *, BRTSlotOverlay *> *_slotOverlays;
    CFTimeInterval _lastCameraUISeen;
    BOOL _pickerPresented;
    BOOL _menuPresented;
    BOOL _sawPreviewLayer;
    AVCaptureDevicePosition _pendingPickPosition;
}

+ (instancetype)shared {
    static BRTCameraUI *shared;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        shared = [[BRTCameraUI alloc] init];
    });
    return shared;
}

- (void)start {
    if (_timer) return;
    _timer = [NSTimer timerWithTimeInterval:0.25 target:self selector:@selector(brt_timerFired:) userInfo:nil repeats:YES];
    [[NSRunLoop mainRunLoop] addTimer:_timer forMode:NSRunLoopCommonModes];
    BRTLog("camera UI timer started");
}

- (void)brt_timerFired:(NSTimer *)timer { [self refresh]; }

- (void)refresh {
    if (!BRTGalleryEnabled) {
        [self teardownAllUI];
        return;
    }
    UIWindow *window = BRTActiveWindow();
    if (!window) return;

    NSArray<AVCaptureVideoPreviewLayer *> *previewLayers = BRTVisiblePreviewLayers();
    AVCaptureVideoPreviewLayer *largestPreview = previewLayers.firstObject;
    if (largestPreview) _sawPreviewLayer = YES;

    AVCaptureDevicePosition mainPosition = AVCaptureDevicePositionBack;
    if (largestPreview) {
        AVCaptureDevicePosition detected = BRTPositionForPreviewLayer(largestPreview);
        if (detected != AVCaptureDevicePositionUnspecified) mainPosition = detected;
    }
    atomic_store_explicit(&gBRTMainPreviewPosition, (int)mainPosition, memory_order_relaxed);

    CFTimeInterval now = CACurrentMediaTime();
    BOOL framesFlowing = (now - BRTLastCameraActivity()) < 2.0;
    BOOL cameraVisible = (previewLayers.count > 0) || (!_sawPreviewLayer && (BRTCaptureSessionRunning() || framesFlowing));
    BOOL modalUp = _pickerPresented || _menuPresented;

    if (cameraVisible) {
        _lastCameraUISeen = now;
        [self installButtonsWithPreview:largestPreview window:window modalUp:modalUp];
        [self syncOverlaysWithPreviewLayers:previewLayers window:window modalUp:modalUp];
    } else {
        [self removeButtons];
        [self removeAllOverlays];
        if (_lastCameraUISeen > 0 && (now - _lastCameraUISeen) > 3.5) {
            if (!_pickerPresented) {
                BRTMediaOverride *back = [BRTMediaOverride backOverride];
                BRTMediaOverride *front = [BRTMediaOverride frontOverride];
                if ([back isActive] || [front isActive]) {
                    [back deactivate];
                    [front deactivate];
                }
            }
            _lastCameraUISeen = 0;
            _sawPreviewLayer = NO;
        }
    }
}

- (void)teardownAllUI {
    [self removeButtons];
    [self removeAllOverlays];
}

- (void)removeButtons {
    [_backButton removeFromSuperview];
    [_frontButton removeFromSuperview];
}

- (UIButton *)brt_makeButtonWithSymbol:(NSString *)symbolName
                        fallbackSymbol:(NSString *)fallbackSymbol
                                 label:(NSString *)label
                                action:(SEL)action
                       accessibilityID:(NSString *)accessibilityID {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    button.accessibilityIdentifier = accessibilityID;
    button.accessibilityLabel = label;
    button.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.55];
    UIImageSymbolConfiguration *configuration = [UIImageSymbolConfiguration configurationWithPointSize:19 weight:UIImageSymbolWeightSemibold];
    UIImage *image = [UIImage systemImageNamed:symbolName withConfiguration:configuration];
    if (!image) image = [UIImage systemImageNamed:fallbackSymbol withConfiguration:configuration];
    [button setImage:image forState:UIControlStateNormal];
    button.layer.cornerRadius = 21.0;
    button.layer.borderWidth = 1.0;
    button.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.35].CGColor;
    [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    UILongPressGestureRecognizer *press = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(brt_buttonLongPressed:)];
    [button addGestureRecognizer:press];
    return button;
}

- (void)installButtonsWithPreview:(AVCaptureVideoPreviewLayer *)preview window:(UIWindow *)window modalUp:(BOOL)modalUp {
    if (!_backButton) {
        _backButton = [self brt_makeButtonWithSymbol:@"photo.on.rectangle.angled"
                                       fallbackSymbol:@"photo"
                                                label:@"アウトカメラに写真アプリから素材を入れる"
                                               action:@selector(brt_backTapped)
                                      accessibilityID:@"BRTGalleryButton"];
    }
    if (!_frontButton) {
        _frontButton = [self brt_makeButtonWithSymbol:@"person.crop.square.badge.camera"
                                        fallbackSymbol:@"person.crop.square"
                                                 label:@"インカメラに写真アプリから素材を入れる"
                                                action:@selector(brt_frontTapped)
                                       accessibilityID:@"BRTFrontGalleryButton"];
    }
    if (_backButton.superview != window) [window addSubview:_backButton];
    if (_frontButton.superview != window) [window addSubview:_frontButton];
    if (!modalUp) {
        [window bringSubviewToFront:_backButton];
        [window bringSubviewToFront:_frontButton];
    }

    CGRect area = window.bounds;
    if (preview && preview.superlayer && BRTLayerBelongsToLayer(preview, window.layer)) {
        CGRect converted = [preview convertRect:preview.bounds toLayer:window.layer];
        if (converted.size.width > 1.0 && converted.size.height > 1.0) area = converted;
    }
    CGFloat maxX = fmin(CGRectGetMaxX(area), CGRectGetMaxX(window.bounds));
    CGFloat minY = fmax(CGRectGetMinY(area), window.safeAreaInsets.top);
    CGFloat size = 42.0;
    CGFloat margin = 12.0;
    CGFloat gap = 8.0;
    CGRect backFrame = CGRectMake(maxX - size - margin, minY + 10.0, size, size);
    CGRect frontFrame = CGRectMake(CGRectGetMinX(backFrame), CGRectGetMaxY(backFrame) + gap, size, size);
    if (!CGRectEqualToRect(_backButton.frame, backFrame)) _backButton.frame = backFrame;
    if (!CGRectEqualToRect(_frontButton.frame, frontFrame)) _frontButton.frame = frontFrame;

    BOOL backActive = [[BRTMediaOverride backOverride] isActive];
    BOOL frontActive = [[BRTMediaOverride frontOverride] isActive];
    UIColor *activeColor = [UIColor colorWithRed:1.0 green:0.83 blue:0.0 alpha:1.0];
    _backButton.tintColor = backActive ? activeColor : [UIColor whiteColor];
    _frontButton.tintColor = frontActive ? activeColor : [UIColor whiteColor];
    _backButton.accessibilityValue = backActive ? @"素材あり" : @"素材なし";
    _frontButton.accessibilityValue = frontActive ? @"素材あり" : @"素材なし";
}

- (BRTSlotOverlay *)overlayForPosition:(AVCaptureDevicePosition)position {
    if (!_slotOverlays) _slotOverlays = [NSMutableDictionary dictionary];
    NSNumber *key = @(position);
    BRTSlotOverlay *overlay = _slotOverlays[key];
    if (!overlay) {
        overlay = [[BRTSlotOverlay alloc] init];
        overlay.position = position;
        _slotOverlays[key] = overlay;
    }
    return overlay;
}

- (void)syncOverlaysWithPreviewLayers:(NSArray<AVCaptureVideoPreviewLayer *> *)previewLayers window:(UIWindow *)window modalUp:(BOOL)modalUp {
    NSArray<NSNumber *> *positions = @[@(AVCaptureDevicePositionBack), @(AVCaptureDevicePositionFront)];
    for (NSNumber *key in positions) {
        AVCaptureDevicePosition position = (AVCaptureDevicePosition)key.integerValue;
        BRTMediaOverride *material = [BRTMediaOverride overrideForPosition:position];
        BRTSlotOverlay *overlay = [self overlayForPosition:position];
        if (![material isActive]) {
            [self detachOverlay:overlay];
            overlay.fallbackContainer.hidden = YES;
            continue;
        }
        AVCaptureVideoPreviewLayer *target = nil;
        for (AVCaptureVideoPreviewLayer *layer in previewLayers) {
            if (BRTPositionForPreviewLayer(layer) == position) { target = layer; break; }
        }
        if (target) {
            [self attachOverlay:overlay toPreviewLayer:target material:material];
            overlay.fallbackContainer.hidden = YES;
        } else {
            [self detachOverlay:overlay];
            [self showFallbackForOverlay:overlay material:material window:window modalUp:modalUp];
        }
    }
}

- (void)attachOverlay:(BRTSlotOverlay *)overlay toPreviewLayer:(AVCaptureVideoPreviewLayer *)preview material:(BRTMediaOverride *)material {
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    if ([material isVideo]) {
        if (overlay.imageLayer.superlayer) [overlay.imageLayer removeFromSuperlayer];
        NSURL *url = material.videoFileURL;
        if (!url) { [CATransaction commit]; return; }
        if (!overlay.player) {
            AVQueuePlayer *player = [AVQueuePlayer queuePlayerWithItems:@[]];
            player.muted = YES;
            AVPlayerItem *item = [AVPlayerItem playerItemWithURL:url];
            overlay.looper = [AVPlayerLooper playerLooperWithPlayer:player templateItem:item];
            overlay.player = player;
            AVPlayerLayer *playerLayer = [AVPlayerLayer playerLayerWithPlayer:player];
            playerLayer.videoGravity = AVLayerVideoGravityResizeAspectFill;
            playerLayer.masksToBounds = YES;
            playerLayer.zPosition = 500.0;
            overlay.playerLayer = playerLayer;
        }
        if (overlay.playerLayer.superlayer != preview) [preview addSublayer:overlay.playerLayer];
        overlay.playerLayer.frame = preview.bounds;
        overlay.playerLayer.cornerRadius = preview.cornerRadius;
        if (overlay.player.timeControlStatus != AVPlayerTimeControlStatusPlaying) [overlay.player play];
    } else {
        if (overlay.playerLayer.superlayer) [overlay.playerLayer removeFromSuperlayer];
        CGImageRef imageRef = material.stillImage.CGImage;
        if (!imageRef) { [CATransaction commit]; return; }
        if (!overlay.imageLayer) {
            CALayer *imageLayer = [CALayer layer];
            imageLayer.masksToBounds = YES;
            imageLayer.contentsGravity = kCAGravityResizeAspectFill;
            imageLayer.zPosition = 500.0;
            overlay.imageLayer = imageLayer;
        }
        overlay.imageLayer.contents = (__bridge id)imageRef;
        overlay.imageLayer.contentsScale = UIScreen.mainScreen.scale;
        if (overlay.imageLayer.superlayer != preview) [preview addSublayer:overlay.imageLayer];
        overlay.imageLayer.frame = preview.bounds;
        overlay.imageLayer.cornerRadius = preview.cornerRadius;
    }
    [CATransaction commit];
}

- (void)detachOverlay:(BRTSlotOverlay *)overlay {
    if (overlay.imageLayer.superlayer) [overlay.imageLayer removeFromSuperlayer];
    overlay.imageLayer = nil;
    [overlay.player pause];
    overlay.player = nil;
    overlay.looper = nil;
    if (overlay.playerLayer.superlayer) [overlay.playerLayer removeFromSuperlayer];
    overlay.playerLayer = nil;
}

- (void)removeAllOverlays {
    for (BRTSlotOverlay *overlay in _slotOverlays.allValues) {
        [self detachOverlay:overlay];
        overlay.fallbackContainer.hidden = YES;
    }
}

// プレビューレイヤーが見つからないときは、左上に選択中素材のサムネイルを出す
- (void)showFallbackForOverlay:(BRTSlotOverlay *)overlay material:(BRTMediaOverride *)material window:(UIWindow *)window modalUp:(BOOL)modalUp {
    if (![material isActive]) return;
    if (!overlay.fallbackContainer) {
        UIView *container = [[UIView alloc] initWithFrame:CGRectZero];
        container.backgroundColor = [UIColor colorWithWhite:0.08 alpha:0.85];
        container.layer.cornerRadius = 12.0;
        container.layer.borderWidth = 1.5;
        container.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.5].CGColor;
        container.clipsToBounds = YES;
        container.userInteractionEnabled = NO;
        container.accessibilityIdentifier = (overlay.position == AVCaptureDevicePositionFront) ? @"BRTFrontFallbackPreview" : @"BRTFallbackPreview";
        UIImageView *imageView = [[UIImageView alloc] initWithFrame:CGRectZero];
        imageView.contentMode = UIViewContentModeScaleAspectFill;
        imageView.clipsToBounds = YES;
        imageView.userInteractionEnabled = NO;
        [container addSubview:imageView];
        UILabel *label = [[UILabel alloc] initWithFrame:CGRectZero];
        label.font = [UIFont systemFontOfSize:10.0 weight:UIFontWeightBold];
        label.textAlignment = NSTextAlignmentCenter;
        label.textColor = [UIColor whiteColor];
        label.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.55];
        label.text = (overlay.position == AVCaptureDevicePositionFront) ? @"インカメラ" : @"アウトカメラ";
        [container addSubview:label];
        overlay.fallbackContainer = container;
        overlay.fallbackImageView = imageView;
        overlay.fallbackLabel = label;
    }
    overlay.fallbackImageView.image = material.stillImage;
    if (overlay.fallbackContainer.superview != window) [window addSubview:overlay.fallbackContainer];
    CGFloat top = window.safeAreaInsets.top + 10.0;
    CGFloat itemWidth = 84.0, itemHeight = 112.0, spacing = 8.0;
    CGFloat y = top + ((overlay.position == AVCaptureDevicePositionFront) ? (itemHeight + spacing) : 0.0);
    overlay.fallbackContainer.frame = CGRectMake(12.0, y, itemWidth, itemHeight);
    overlay.fallbackImageView.frame = overlay.fallbackContainer.bounds;
    CGFloat labelHeight = 16.0;
    overlay.fallbackLabel.frame = CGRectMake(0.0, itemHeight - labelHeight, itemWidth, labelHeight);
    overlay.fallbackContainer.hidden = NO;
    if (!modalUp) [window bringSubviewToFront:overlay.fallbackContainer];
}

- (void)resetPreviewOverlayForPosition:(AVCaptureDevicePosition)position {
    dispatch_async(dispatch_get_main_queue(), ^{
        BRTSlotOverlay *overlay = [self overlayForPosition:position];
        [self detachOverlay:overlay];
        overlay.fallbackContainer.hidden = YES;
        _lastCameraUISeen = CACurrentMediaTime();
    });
}

// ---- ボタン操作 ------------------------------------------------------------

- (void)brt_backTapped { [self presentPickerForPosition:AVCaptureDevicePositionBack]; }
- (void)brt_frontTapped { [self presentPickerForPosition:AVCaptureDevicePositionFront]; }

- (void)presentPickerForPosition:(AVCaptureDevicePosition)position {
    if (_pickerPresented || _menuPresented) return;
    UIViewController *top = BRTTopViewController();
    if (!top) return;
    PHPickerConfiguration *configuration = [[PHPickerConfiguration alloc] initWithPhotoLibrary:[PHPhotoLibrary sharedPhotoLibrary]];
    configuration.filter = [PHPickerFilter anyFilterMatchingSubfilters:@[[PHPickerFilter imagesFilter], [PHPickerFilter videosFilter]]];
    configuration.selectionLimit = 1;
    if (NSProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 15) {
        configuration.preferredAssetRepresentationMode = PHPickerConfigurationAssetRepresentationModeCurrent;
    }
    PHPickerViewController *picker = [[PHPickerViewController alloc] initWithConfiguration:configuration];
    picker.delegate = self;
    _pendingPickPosition = position;
    _pickerPresented = YES;
    [top presentViewController:picker animated:YES completion:nil];
    BRTLog("picker presented for %{public}@ camera", BRTPositionName(position));
}

- (void)brt_buttonLongPressed:(UILongPressGestureRecognizer *)recognizer {
    if (recognizer.state != UIGestureRecognizerStateBegan || _menuPresented || _pickerPresented) return;
    UIViewController *top = BRTTopViewController();
    if (!top) return;
    __weak typeof(self) weakSelf = self;
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"BeRealGU" message:nil preferredStyle:UIAlertControllerStyleActionSheet];

    NSArray<NSNumber *> *positions = @[@(AVCaptureDevicePositionBack), @(AVCaptureDevicePositionFront)];
    for (NSNumber *key in positions) {
        AVCaptureDevicePosition position = (AVCaptureDevicePosition)key.integerValue;
        BRTMediaOverride *material = [BRTMediaOverride overrideForPosition:position];
        if (![material isActive]) continue;
        NSString *title = (position == AVCaptureDevicePositionFront) ? @"インカメラの素材を解除" : @"アウトカメラの素材を解除";
        [sheet addAction:[UIAlertAction actionWithTitle:title style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (strongSelf) strongSelf->_menuPresented = NO;
            [material deactivate];
            [[BRTCameraUI shared] resetPreviewOverlayForPosition:position];
        }]];
    }
    if ([[BRTMediaOverride backOverride] isActive] && [[BRTMediaOverride frontOverride] isActive]) {
        [sheet addAction:[UIAlertAction actionWithTitle:@"両方の素材を解除" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (strongSelf) strongSelf->_menuPresented = NO;
            [[BRTMediaOverride backOverride] deactivate];
            [[BRTMediaOverride frontOverride] deactivate];
            [[BRTCameraUI shared] resetPreviewOverlayForPosition:AVCaptureDevicePositionBack];
            [[BRTCameraUI shared] resetPreviewOverlayForPosition:AVCaptureDevicePositionFront];
        }]];
    }

    NSString *unblurTitle = [NSString stringWithFormat:@"ブラー解除（未投稿でも見る）: %@", BRTUnblurEnabled ? @"ON" : @"OFF"];
    [sheet addAction:[UIAlertAction actionWithTitle:unblurTitle style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (strongSelf) strongSelf->_menuPresented = NO;
        BRTUnblurEnabled = !BRTUnblurEnabled;
        BRTSetBoolSetting(kBRTSettingUnblur, BRTUnblurEnabled);
        BRTApplyUnblurEnabled();
    }]];
    NSString *galleryTitle = [NSString stringWithFormat:@"写真アプリから投稿: %@", BRTGalleryEnabled ? @"ON" : @"OFF"];
    [sheet addAction:[UIAlertAction actionWithTitle:galleryTitle style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (strongSelf) strongSelf->_menuPresented = NO;
        BRTGalleryEnabled = !BRTGalleryEnabled;
        BRTSetBoolSetting(kBRTSettingGallery, BRTGalleryEnabled);
        if (!BRTGalleryEnabled) {
            [[BRTMediaOverride backOverride] deactivate];
            [[BRTMediaOverride frontOverride] deactivate];
            [[BRTCameraUI shared] resetPreviewOverlayForPosition:AVCaptureDevicePositionBack];
            [[BRTCameraUI shared] resetPreviewOverlayForPosition:AVCaptureDevicePositionFront];
        }
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"閉じる" style:UIAlertActionStyleCancel handler:^(UIAlertAction *action) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (strongSelf) strongSelf->_menuPresented = NO;
    }]];
    UIView *sourceView = recognizer.view ?: _backButton;
    sheet.popoverPresentationController.sourceView = sourceView;
    sheet.popoverPresentationController.sourceRect = sourceView.bounds;
    _menuPresented = YES;
    [top presentViewController:sheet animated:YES completion:nil];
}

// ---- PHPickerViewControllerDelegate ---------------------------------------

- (void)picker:(PHPickerViewController *)picker didFinishPicking:(NSArray<PHPickerResult *> *)results {
    AVCaptureDevicePosition position = _pendingPickPosition;
    __weak typeof(self) weakSelf = self;
    [picker dismissViewControllerAnimated:YES completion:^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (strongSelf) strongSelf->_pickerPresented = NO;
    }];
    if (results.count == 0) return;
    NSItemProvider *provider = results.firstObject.itemProvider;
    if (!provider) return;
    BRTMediaOverride *material = [BRTMediaOverride overrideForPosition:position];

    if ([provider hasItemConformingToTypeIdentifier:UTTypeMovie.identifier]) {
        [provider loadFileRepresentationForTypeIdentifier:UTTypeMovie.identifier completionHandler:^(NSURL *url, NSError *error) {
            if (!url || error) {
                BRTLogError("video load failed: %{public}@", error.localizedDescription);
                return;
            }
            NSString *directory = [NSTemporaryDirectory() stringByAppendingPathComponent:@"BeRealGUMedia"];
            [[NSFileManager defaultManager] createDirectoryAtPath:directory withIntermediateDirectories:YES attributes:nil error:nil];
            NSString *extension = url.pathExtension.length > 0 ? url.pathExtension : @"mov";
            NSString *destinationPath = [directory stringByAppendingPathComponent:[NSString stringWithFormat:@"%@.%@", NSUUID.UUID.UUIDString, extension]];
            [[NSFileManager defaultManager] removeItemAtPath:destinationPath error:nil];
            NSError *copyError = nil;
            if (![[NSFileManager defaultManager] copyItemAtURL:url toURL:[NSURL fileURLWithPath:destinationPath] error:&copyError]) {
                BRTLogError("video copy failed: %{public}@", copyError.localizedDescription);
                return;
            }
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                NSURL *destinationURL = [NSURL fileURLWithPath:destinationPath];
                UIImage *poster = BRTPosterImageForVideoURL(destinationURL);
                dispatch_async(dispatch_get_main_queue(), ^{
                    [material activateWithVideoURL:destinationURL posterImage:poster];
                    [[BRTCameraUI shared] resetPreviewOverlayForPosition:position];
                });
            });
        }];
    } else {
        [provider loadObjectOfClass:[UIImage class] completionHandler:^(__kindof id<NSItemProviderReading> object, NSError *error) {
            UIImage *image = [object isKindOfClass:[UIImage class]] ? (UIImage *)object : nil;
            if (!image || error) {
                BRTLogError("image load failed: %{public}@", error.localizedDescription);
                return;
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                [material activateWithImage:image];
                [[BRTCameraUI shared] resetPreviewOverlayForPosition:position];
            });
        }];
    }
}

@end

// ===========================================================================
// 4. 初期化
// ===========================================================================

%ctor {
    BRTUnblurEnabled = BRTBoolSetting(kBRTSettingUnblur);
    BRTGalleryEnabled = BRTBoolSetting(kBRTSettingGallery);
    if (BRTUnblurEnabled) BRTInstallUnblurHooks();
    dispatch_async(dispatch_get_main_queue(), ^{
        [[BRTCameraUI shared] start];
    });
    BRTLog("initialised: unblur=%d gallery=%d", BRTUnblurEnabled, BRTGalleryEnabled);
}
