#import <Preferences/PSListController.h>
#import <notify.h>

@interface FUPRootListController : PSListController
@end

@implementation FUPRootListController

- (NSArray *)specifiers {
	if (!_specifiers) {
		_specifiers = [self loadSpecifiersFromPlistName:@"Root" target:self];
	}
	return _specifiers;
}

// Kamera ve şifre işleri SpringBoard'da yapılır; buradan sadece tetikliyoruz.
- (void)enrollFace  { notify_post("com.faceunlock5s/enroll"); }
- (void)setPasscode { notify_post("com.faceunlock5s/setpasscode"); }
- (void)clearData   { notify_post("com.faceunlock5s/clear"); }

@end
