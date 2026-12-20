// simctl spawn has no UIApplicationMain. Dispatch the real UIKit targets.
#import <UIKit/UIKit.h>

static void DispatchControlEvent(UIControl *control, UIControlEvents event) {
    for (id target in control.allTargets) {
        for (NSString *name in [control actionsForTarget:target forControlEvent:event]) {
            SEL action = NSSelectorFromString(name);
            void (*send)(id, SEL, id) = (void *)[target methodForSelector:action];
            send(target, action, control);
        }
    }
}

static void Tap(UIButton *button) {
    DispatchControlEvent(button, UIControlEventTouchUpInside);
}
