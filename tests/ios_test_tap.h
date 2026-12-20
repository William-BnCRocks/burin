// simctl spawn has no UIApplicationMain. Dispatch the real UIKit targets.
#import <UIKit/UIKit.h>

static void Tap(UIButton *button) {
    for (id target in button.allTargets) {
        for (NSString *name in [button actionsForTarget:target forControlEvent:UIControlEventTouchUpInside]) {
            SEL action = NSSelectorFromString(name);
            void (*send)(id, SEL, UIButton *) = (void *)[target methodForSelector:action];
            send(target, action, button);
        }
    }
}
