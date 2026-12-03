// FaceUnlock 5s — iOS 12 (rootful, Chimera/Substitute)
// 2D ön kamera yüz tanıma (Vision yüz tespiti + LBP özellik karşılaştırma).
// Gerçek Face ID değildir; fotoğrafla kandırılabilir.

#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <Vision/Vision.h>
#import <CoreImage/CoreImage.h>
#import <Security/Security.h>
#import <AudioToolbox/AudioToolbox.h>
#import <objc/runtime.h>
#import <notify.h>

#define FU_DOMAIN  CFSTR("com.faceunlock5s.prefs")
#define FU_DIR     @"/var/mobile/Library/FaceUnlock5s"
#define FU_FACES   @"/var/mobile/Library/FaceUnlock5s/faces.plist"
#define FU_SVC     @"com.faceunlock5s"

#define FU_SZ    62   // yüz kırpması 62x62 gri
#define FU_GRID  3    // 3x3 hücre
#define FU_BINS  59   // uniform LBP
#define FU_ENROLL_SAMPLES 20

// ---------- Private arayüzler ----------
@interface SBLockScreenManager : NSObject
+ (instancetype)sharedInstance;
- (BOOL)isUILocked;
@end

@interface SBLockScreenManager (FU)
- (void)attemptUnlockWithPasscode:(id)pc finishUIUnlock:(BOOL)finish;
- (void)_attemptUnlockWithPasscode:(id)pc mesa:(BOOL)mesa finishUIUnlock:(BOOL)finish completion:(id)completion;
@end

// ---------- Ayarlar ----------
static id FUPref(NSString *key) {
	CFPreferencesAppSynchronize(FU_DOMAIN);
	return CFBridgingRelease(CFPreferencesCopyAppValue((__bridge CFStringRef)key, FU_DOMAIN));
}
static BOOL FUBool(NSString *key, BOOL def) {
	id v = FUPref(key);
	return v ? [v boolValue] : def;
}
static double FUDouble(NSString *key, double def) {
	id v = FUPref(key);
	return v ? [v doubleValue] : def;
}
#define FULog(...) do { if (FUBool(@"debug", NO)) NSLog(@"[FaceUnlock] " __VA_ARGS__); } while (0)

// Filza'dan okunabilir kayıt: /var/mobile/Library/FaceUnlock5s/log.txt
static void FUTrace(NSString *fmt, ...) NS_FORMAT_FUNCTION(1, 2);
static void FUTrace(NSString *fmt, ...) {
	va_list ap; va_start(ap, fmt);
	NSString *m = [[NSString alloc] initWithFormat:fmt arguments:ap];
	va_end(ap);
	static NSDateFormatter *df; static dispatch_once_t once;
	dispatch_once(&once, ^{ df = [NSDateFormatter new]; df.dateFormat = @"HH:mm:ss.SSS"; });
	NSString *line = [NSString stringWithFormat:@"%@ %@\n", [df stringFromDate:[NSDate date]], m];
	NSString *path = @"/var/mobile/Library/FaceUnlock5s/log.txt";
	[[NSFileManager defaultManager] createDirectoryAtPath:@"/var/mobile/Library/FaceUnlock5s" withIntermediateDirectories:YES attributes:nil error:nil];
	NSDictionary *at = [[NSFileManager defaultManager] attributesOfItemAtPath:path error:nil];
	if ([at fileSize] > 60000) [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
	if (![[NSFileManager defaultManager] fileExistsAtPath:path]) [[NSFileManager defaultManager] createFileAtPath:path contents:nil attributes:nil];
	NSFileHandle *h = [NSFileHandle fileHandleForWritingAtPath:path];
	[h seekToEndOfFile];
	[h writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
	[h closeFile];
}

// ---------- Keychain ----------
static NSMutableDictionary *FUKCQuery(void) {
	return [@{ (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
	           (__bridge id)kSecAttrService: FU_SVC,
	           (__bridge id)kSecAttrAccount: @"passcode" } mutableCopy];
}
static BOOL FUKCSet(NSString *pc) {
	NSMutableDictionary *q = FUKCQuery();
	SecItemDelete((__bridge CFDictionaryRef)q);
	if (!pc.length) return YES;
	q[(__bridge id)kSecValueData] = [pc dataUsingEncoding:NSUTF8StringEncoding];
	q[(__bridge id)kSecAttrAccessible] = (__bridge id)kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly;
	return SecItemAdd((__bridge CFDictionaryRef)q, NULL) == errSecSuccess;
}
static NSString *FUKCGet(void) {
	NSMutableDictionary *q = FUKCQuery();
	q[(__bridge id)kSecReturnData] = @YES;
	q[(__bridge id)kSecMatchLimit] = (__bridge id)kSecMatchLimitOne;
	CFTypeRef out = NULL;
	if (SecItemCopyMatching((__bridge CFDictionaryRef)q, &out) != errSecSuccess || !out) return nil;
	NSData *d = CFBridgingRelease(out);
	return [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
}

// ---------- Basit SpringBoard uyarı penceresi ----------
static UIWindow *gAlertWin;
static void FUShowAlert(NSString *title, NSString *msg, BOOL askPasscode, void (^done)(NSString *)) {
	dispatch_async(dispatch_get_main_queue(), ^{
		UIWindow *w = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
		w.windowLevel = UIWindowLevelAlert + 1000;
		w.rootViewController = [UIViewController new];
		w.hidden = NO;
		[w makeKeyAndVisible];
		gAlertWin = w;

		UIAlertController *a = [UIAlertController alertControllerWithTitle:title message:msg preferredStyle:UIAlertControllerStyleAlert];
		if (askPasscode) {
			[a addTextFieldWithConfigurationHandler:^(UITextField *tf) {
				tf.secureTextEntry = YES;
				tf.keyboardType = UIKeyboardTypeNumberPad;
				tf.placeholder = @"6 haneli şifre";
			}];
		}
		void (^close)(void) = ^{ gAlertWin.hidden = YES; gAlertWin = nil; };
		[a addAction:[UIAlertAction actionWithTitle:@"Tamam" style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) {
			NSString *t = askPasscode ? a.textFields.firstObject.text : nil;
			close();
			if (done) done(t);
		}]];
		if (askPasscode) {
			[a addAction:[UIAlertAction actionWithTitle:@"İptal" style:UIAlertActionStyleCancel handler:^(UIAlertAction *x) { close(); }]];
		}
		[w.rootViewController presentViewController:a animated:YES completion:nil];
	});
}

// ---------- LBP özellik çıkarma ----------
static uint8_t gUniMap[256];
static void FUInitMap(void) {
	int idx = 0;
	for (int c = 0; c < 256; c++) {
		int t = 0;
		for (int i = 0; i < 8; i++) {
			int b1 = (c >> i) & 1, b2 = (c >> ((i + 1) % 8)) & 1;
			if (b1 != b2) t++;
		}
		gUniMap[c] = (t <= 2) ? idx++ : 58;   // 58 uniform desen + 1 "diğer" = 59
	}
}

static NSData *FUFeature(CGImageRef img) {
	uint8_t *px = calloc(FU_SZ * FU_SZ, 1);
	CGColorSpaceRef cs = CGColorSpaceCreateDeviceGray();
	CGContextRef c = CGBitmapContextCreate(px, FU_SZ, FU_SZ, 8, FU_SZ, cs, kCGImageAlphaNone);
	CGContextSetInterpolationQuality(c, kCGInterpolationMedium);
	CGContextDrawImage(c, CGRectMake(0, 0, FU_SZ, FU_SZ), img);
	CGContextRelease(c);
	CGColorSpaceRelease(cs);

	// histogram eşitleme (ışık farkını azaltır)
	int h[256] = {0};
	for (int i = 0; i < FU_SZ * FU_SZ; i++) h[px[i]]++;
	int cdf[256], run = 0, cmin = 0;
	for (int i = 0; i < 256; i++) { run += h[i]; cdf[i] = run; if (!cmin && run) cmin = run; }
	int total = FU_SZ * FU_SZ;
	uint8_t lut[256];
	for (int i = 0; i < 256; i++) {
		lut[i] = (total > cmin) ? (uint8_t)(255.0 * (cdf[i] - cmin) / (total - cmin)) : (uint8_t)i;
	}
	for (int i = 0; i < total; i++) px[i] = lut[px[i]];

	float hist[FU_GRID * FU_GRID][FU_BINS];
	memset(hist, 0, sizeof(hist));
	static const int dx[8] = {-1, 0, 1, 1, 1, 0, -1, -1};
	static const int dy[8] = {-1, -1, -1, 0, 1, 1, 1, 0};
	int inner = FU_SZ - 2;
	for (int y = 1; y < FU_SZ - 1; y++) {
		for (int x = 1; x < FU_SZ - 1; x++) {
			uint8_t ctr = px[y * FU_SZ + x];
			int code = 0;
			for (int k = 0; k < 8; k++) {
				if (px[(y + dy[k]) * FU_SZ + (x + dx[k])] >= ctr) code |= (1 << k);
			}
			int cy = (y - 1) * FU_GRID / inner;
			int cx = (x - 1) * FU_GRID / inner;
			hist[cy * FU_GRID + cx][gUniMap[code]] += 1.0f;
		}
	}
	free(px);
	for (int i = 0; i < FU_GRID * FU_GRID; i++) {
		float s = 0;
		for (int b = 0; b < FU_BINS; b++) s += hist[i][b];
		if (s > 0) for (int b = 0; b < FU_BINS; b++) hist[i][b] /= s;
	}
	return [NSData dataWithBytes:hist length:sizeof(hist)];
}

// Hücre başına ortalama ki-kare uzaklığı (0 = aynı, ~0.5+ = farklı yüz; kalibrasyon gerekir)
static float FUDist(NSData *a, NSData *b) {
	const float *x = (const float *)a.bytes, *y = (const float *)b.bytes;
	int n = FU_GRID * FU_GRID * FU_BINS;
	if (a.length != sizeof(float) * n || b.length != a.length) return 99;
	float tot = 0;
	for (int i = 0; i < n; i++) {
		float s = x[i] + y[i];
		if (s > 1e-6f) { float d = x[i] - y[i]; tot += d * d / s; }
	}
	return tot / (FU_GRID * FU_GRID);
}

// ---------- Kilit açma ----------
static void FUUnlock(void) {
	NSString *pc = FUKCGet();
	if (!pc.length) { FUTrace(@"unlock: sifre yok"); return; }
	SBLockScreenManager *m = [objc_getClass("SBLockScreenManager") sharedInstance];
	if (![m isUILocked]) return;

	if (FUBool(@"haptic", YES)) AudioServicesPlaySystemSound(kSystemSoundID_Vibrate);

	if ([m respondsToSelector:@selector(attemptUnlockWithPasscode:finishUIUnlock:)]) {
		[m attemptUnlockWithPasscode:pc finishUIUnlock:YES];
	} else if ([m respondsToSelector:@selector(_attemptUnlockWithPasscode:mesa:finishUIUnlock:completion:)]) {
		[m _attemptUnlockWithPasscode:pc mesa:NO finishUIUnlock:YES completion:nil];
	} else {
		FUTrace(@"unlock: bilinen metot yok");
		// iOS 12.5.8'deki gerçek imzayı bulmak için günlüğe aday metotları yaz.
		unsigned int n = 0;
		Method *ms = class_copyMethodList([m class], &n);
		for (unsigned int i = 0; i < n; i++) {
			NSString *s = NSStringFromSelector(method_getName(ms[i]));
			if ([s rangeOfString:@"ttemptUnlock"].location != NSNotFound) NSLog(@"[FaceUnlock] aday: %@", s);
		}
		free(ms);
	}
}

// ---------- Tarayıcı ----------
static NSString *FUAuthName(AVAuthorizationStatus st) {
	switch (st) {
		case AVAuthorizationStatusNotDetermined: return @"sorulmadi";
		case AVAuthorizationStatusRestricted: return @"kisitli";
		case AVAuthorizationStatusDenied: return @"reddedildi";
		case AVAuthorizationStatusAuthorized: return @"izinli";
	}
	return @"?";
}

typedef NS_ENUM(NSInteger, FUMode) { FUModeIdle, FUModeScan, FUModeEnroll };

@interface FUScanner : NSObject <AVCaptureVideoDataOutputSampleBufferDelegate>
@property (nonatomic, strong) AVCaptureSession *session;
@property (nonatomic, strong) dispatch_queue_t q;
@property (nonatomic, strong) CIContext *ctx;
@property (nonatomic, assign) FUMode mode;
@property (nonatomic, assign) NSTimeInterval lastFrame;
@property (nonatomic, assign) NSInteger hits;
@property (nonatomic, assign) NSInteger frames;
@property (nonatomic, assign) NSInteger faces;
@property (nonatomic, assign) float minDist;
@property (nonatomic, assign) NSUInteger token;
@property (nonatomic, strong) NSMutableArray<NSData *> *samples;
@property (nonatomic, strong) NSArray<NSData *> *enrolled;
+ (instancetype)shared;
- (void)start:(FUMode)mode;
- (void)stopIfScanning;
- (void)stopAll;
@end

@implementation FUScanner

+ (instancetype)shared {
	static FUScanner *s; static dispatch_once_t once;
	dispatch_once(&once, ^{
		s = [FUScanner new];
		s.q = dispatch_queue_create("com.faceunlock5s.cam", DISPATCH_QUEUE_SERIAL);
		s.ctx = [CIContext contextWithOptions:nil];
	});
	return s;
}

- (AVCaptureDevice *)frontCamera {
	AVCaptureDeviceDiscoverySession *d = [AVCaptureDeviceDiscoverySession
		discoverySessionWithDeviceTypes:@[AVCaptureDeviceTypeBuiltInWideAngleCamera]
		mediaType:AVMediaTypeVideo position:AVCaptureDevicePositionFront];
	return d.devices.firstObject;
}

- (void)start:(FUMode)mode {
	dispatch_async(self.q, ^{
		if (self.mode != FUModeIdle) [self stopLocked];

		AVAuthorizationStatus st = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo];
		if (st == AVAuthorizationStatusDenied || st == AVAuthorizationStatusRestricted) {
			NSLog(@"[FaceUnlock] kamera izni yok (TCC). postinst'i kontrol et.");
			if (mode == FUModeEnroll) FUShowAlert(@"Kamera izni yok", [NSString stringWithFormat:@"SpringBoard kamera izni: %@", FUAuthName(st)], NO, nil);
			return;
		}
		AVCaptureDevice *dev = [self frontCamera];
		if (!dev) {
			NSLog(@"[FaceUnlock] ön kamera bulunamadı");
			if (mode == FUModeEnroll) FUShowAlert(@"Hata", @"Ön kamera bulunamadı.", NO, nil);
			return;
		}

		NSError *err = nil;
		AVCaptureDeviceInput *in = [AVCaptureDeviceInput deviceInputWithDevice:dev error:&err];
		if (!in) {
			NSLog(@"[FaceUnlock] input hatası: %@", err);
			if (mode == FUModeEnroll) FUShowAlert(@"Kamera açılamadı", err.localizedDescription ?: @"bilinmeyen hata", NO, nil);
			return;
		}

		AVCaptureSession *s = [AVCaptureSession new];
		s.sessionPreset = AVCaptureSessionPreset640x480;
		if ([s canAddInput:in]) [s addInput:in];

		AVCaptureVideoDataOutput *out = [AVCaptureVideoDataOutput new];
		out.videoSettings = @{ (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA) };
		out.alwaysDiscardsLateVideoFrames = YES;
		[out setSampleBufferDelegate:self queue:self.q];
		if ([s canAddOutput:out]) [s addOutput:out];

		AVCaptureConnection *c = [out connectionWithMediaType:AVMediaTypeVideo];
		if (c.isVideoOrientationSupported) c.videoOrientation = AVCaptureVideoOrientationPortrait;
		if (c.isVideoMirroringSupported) c.videoMirrored = YES;

		self.hits = 0;
		self.frames = 0;
		self.faces = 0;
		self.minDist = 99;
		self.lastFrame = 0;
		self.samples = [NSMutableArray array];
		if (mode == FUModeScan) {
			self.enrolled = [NSArray arrayWithContentsOfFile:FU_FACES];
			if (!self.enrolled.count) { FULog(@"kayıtlı yüz yok"); return; }
		}
		self.session = s;
		self.mode = mode;
		NSUInteger tok = ++self.token;
		[s startRunning];
		FUTrace(@"kamera basladi mod=%ld", (long)mode);

		double limit = (mode == FUModeEnroll) ? 20.0 : FUDouble(@"timeout", 4.0);
		dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(limit * NSEC_PER_SEC)), self.q, ^{
			if (self.token == tok && self.mode != FUModeIdle) {
				FULog(@"zaman aşımı");
				FUMode was = self.mode;
				NSInteger fr = self.frames, fa = self.faces, sm = (NSInteger)self.samples.count;
				AVAuthorizationStatus a = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo];
				[self stopLocked];
				FUTrace(@"zaman asimi mod=%ld kare=%ld yuz=%ld enKucukUzaklik=%.3f esik=%.3f", (long)was, (long)fr, (long)fa, self.minDist, (float)FUDouble(@"threshold", 0.2));
				if (was == FUModeEnroll) {
					FUShowAlert(@"Kayıt tamamlanamadı",
						[NSString stringWithFormat:@"Kamera karesi: %ld\nYüz bulunan kare: %ld\nKaydedilen örnek: %ld/%d\nKamera izni: %@\n\nKare 0 ise kamera izni sorunu; kare var yüz 0 ise yüzünü daha yakın ve aydınlıkta tut.",
							(long)fr, (long)fa, (long)sm, FU_ENROLL_SAMPLES, FUAuthName(a)], NO, nil);
				}
			}
		});
	});
}

- (void)stopLocked {
	if (self.session) { [self.session stopRunning]; self.session = nil; }
	self.mode = FUModeIdle;
}
- (void)stopIfScanning { dispatch_async(self.q, ^{ if (self.mode == FUModeScan) [self stopLocked]; }); }
- (void)stopAll { dispatch_async(self.q, ^{ [self stopLocked]; }); }

- (void)captureOutput:(AVCaptureOutput *)o didOutputSampleBuffer:(CMSampleBufferRef)sb fromConnection:(AVCaptureConnection *)conn {
	FUMode mode = self.mode;
	if (mode == FUModeIdle) return;
	self.frames++;

	NSTimeInterval now = CACurrentMediaTime();
	if (now - self.lastFrame < (mode == FUModeEnroll ? 0.3 : 0.2)) return;
	self.lastFrame = now;

	CVPixelBufferRef pb = CMSampleBufferGetImageBuffer(sb);
	if (!pb) return;

	VNDetectFaceRectanglesRequest *req = [VNDetectFaceRectanglesRequest new];
	VNImageRequestHandler *h = [[VNImageRequestHandler alloc] initWithCVPixelBuffer:pb options:@{}];
	if (![h performRequests:@[req] error:nil]) return;

	VNFaceObservation *best = nil;
	for (VNFaceObservation *f in req.results) {
		if (!best || f.boundingBox.size.width > best.boundingBox.size.width) best = f;
	}
	if (!best || best.boundingBox.size.width < 0.25) { self.hits = 0; return; }
	self.faces++;

	size_t w = CVPixelBufferGetWidth(pb), ht = CVPixelBufferGetHeight(pb);
	CIImage *ci = [CIImage imageWithCVPixelBuffer:pb];
	CGRect r = VNImageRectForNormalizedRect(best.boundingBox, w, ht);
	r = CGRectInset(r, -r.size.width * 0.05, -r.size.height * 0.05);
	r = CGRectIntersection(r, ci.extent);
	if (CGRectIsEmpty(r)) return;
	CGImageRef cg = [self.ctx createCGImage:ci fromRect:r];
	if (!cg) return;
	NSData *feat = FUFeature(cg);
	CGImageRelease(cg);

	if (mode == FUModeEnroll) {
		[self.samples addObject:feat];
		if (self.samples.count >= FU_ENROLL_SAMPLES) {
			[[NSFileManager defaultManager] createDirectoryAtPath:FU_DIR withIntermediateDirectories:YES attributes:nil error:nil];
			BOOL ok = [self.samples writeToFile:FU_FACES atomically:YES];
			[self stopLocked];
			AudioServicesPlaySystemSound(kSystemSoundID_Vibrate);
			FUShowAlert(ok ? @"Yüz kaydedildi" : @"Hata", ok ? @"Şimdi 'Şifreyi Ayarla' ile şifreni gir." : @"Dosya yazılamadı.", NO, nil);
		}
		return;
	}

	// Tarama: en yakın 3 örneğin ortalaması
	NSMutableArray<NSNumber *> *ds = [NSMutableArray array];
	for (NSData *e in self.enrolled) [ds addObject:@(FUDist(feat, e))];
	[ds sortUsingSelector:@selector(compare:)];
	NSUInteger k = MIN((NSUInteger)3, ds.count);
	float sum = 0;
	for (NSUInteger i = 0; i < k; i++) sum += ds[i].floatValue;
	float d = k ? sum / k : 99;
	float thr = (float)FUDouble(@"threshold", 0.2);
	FULog(@"uzaklık=%.3f eşik=%.3f", d, thr);
	if (d < self.minDist) self.minDist = d;

	if (d < thr) self.hits++; else self.hits = 0;
	if (self.hits >= 2) {
		FUTrace(@"eslesti uzaklik=%.3f esik=%.3f -> kilit aciliyor", d, thr);
		[self stopLocked];
		dispatch_async(dispatch_get_main_queue(), ^{ FUUnlock(); });
	}
}
@end

// ---------- Tetikleyiciler ----------
static void FUMaybeScan(void) {
	if (!FUBool(@"enabled", YES)) { FUTrace(@"atlandi: kapali"); return; }
	SBLockScreenManager *m = [objc_getClass("SBLockScreenManager") sharedInstance];
	if (![m isUILocked]) { FUTrace(@"atlandi: kilitli degil"); return; }
	if (![[NSFileManager defaultManager] fileExistsAtPath:FU_FACES]) { FUTrace(@"atlandi: kayitli yuz yok"); return; }
	if (!FUKCGet().length) { FUTrace(@"atlandi: sifre yok/okunamadi"); return; }
	[[FUScanner shared] start:FUModeScan];
}

%ctor {
	@autoreleasepool {
		FUInitMap();
		dispatch_queue_t main = dispatch_get_main_queue();

		// Ekran açıldı / söndü
		static int t1;
		notify_register_dispatch("com.apple.springboard.hasBlankedScreen", &t1, main, ^(int t) {
			uint64_t st = 0;
			notify_get_state(t, &st);
			FUTrace(@"ekran durumu=%llu (0=acik)", st);
			if (st == 0) {
				dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), main, ^{ FUMaybeScan(); });
			} else {
				[[FUScanner shared] stopIfScanning];
			}
		});

		// Ayarlar paneli tetikleyicileri
		static int t2, t3, t4;
		notify_register_dispatch("com.faceunlock5s/enroll", &t2, main, ^(int t) {
			AudioServicesPlaySystemSound(kSystemSoundID_Vibrate);
			[[FUScanner shared] start:FUModeEnroll];   // ~6 sn: ön kameraya bak, başını hafifçe oynat
		});
		notify_register_dispatch("com.faceunlock5s/setpasscode", &t3, main, ^(int t) {
			FUShowAlert(@"Şifre", @"Cihaz şifreni gir. Keychain'e kaydedilecek.", YES, ^(NSString *pc) {
				if (pc.length) FUKCSet(pc);
			});
		});
		notify_register_dispatch("com.faceunlock5s/clear", &t4, main, ^(int t) {
			[[NSFileManager defaultManager] removeItemAtPath:FU_FACES error:nil];
			FUKCSet(nil);
			FUShowAlert(@"Silindi", @"Yüz verisi ve şifre silindi.", NO, nil);
		});
	}
}
