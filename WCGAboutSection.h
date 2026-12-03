#import <UIKit/UIKit.h>
#define WCGVersion @"1.0.3+11~dev1+wechat8079.1"
typedef NS_ENUM(NSInteger, WCGAboutRow) {
    kFNSourceEntry, kFNTelegramEntry, kFNCoffeeEntry, WCGAboutRowCount
};
NSString *WCGAboutTitle(NSInteger item);
NSString *WCGAboutSubtitle(NSInteger item);
void WCGAboutHandleTapFromView(NSInteger item, UIViewController *page, UIView *source);
UIView *WCGAboutFooterView(void);
CGFloat WCGAboutFooterHeight(void);
