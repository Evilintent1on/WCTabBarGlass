#ifndef WCGCompatibility79_h
#define WCGCompatibility79_h

#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#include <stdarg.h>
#include <stdlib.h>
#include <string.h>

// Verified against the supplied WeChat 8.0.79 headers. Never assume that a
// compatibility-forwarded respondsToSelector: proves a hookable method exists.
static BOOL WCG79NativeDesignReady = NO;

static const char *WCG79UnqualifiedType(const char *type) {
    while (type && *type && strchr("rnNoORV", *type)) type++;
    return type;
}

static BOOL WCG79TypeMatches(const char *actual, const char *expected) {
    actual = WCG79UnqualifiedType(actual);
    expected = WCG79UnqualifiedType(expected);
    if (!actual || !expected) return NO;
    // Object class names do not change the Objective-C messaging ABI.
    if (expected[0] == '@' && expected[1] == '\0')
        return actual[0] == '@' && actual[1] != '?';
    return strcmp(actual, expected) == 0;
}

static BOOL WCG79MethodMatches(Class cls, BOOL classMethod, SEL selector,
                               const char *returnType, unsigned int count, ...) {
    if (!cls || !selector) return NO;
    Class target = classMethod ? object_getClass(cls) : cls;
    Method method = class_getInstanceMethod(target, selector);
    if (!method || method_getNumberOfArguments(method) != count + 2) return NO;
    char *actual = method_copyReturnType(method);
    BOOL matches = WCG79TypeMatches(actual, returnType);
    free(actual);
    if (!matches) return NO;
    va_list arguments;
    va_start(arguments, count);
    for (unsigned int i = 0; i < count; i++) {
        const char *expected = va_arg(arguments, const char *);
        actual = method_copyArgumentType(method, i + 2);
        matches = WCG79TypeMatches(actual, expected);
        free(actual);
        if (!matches) break;
    }
    va_end(arguments);
    return matches;
}

// Startup-only and opt-in; no messages, contacts or payment data are logged.
static void WCG79LogGroup(NSString *name, BOOL ready) {
    if (![NSUserDefaults.standardUserDefaults boolForKey:@"com.mjh.wctabbarglass.diagnostics"]) return;
    NSLog(@"[WCTabBarGlass-8.0.79] %@: %@ (host %@, iOS %@)", name,
          ready ? @"enabled" : @"skipped: missing class/method or incompatible ABI",
          [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"unknown",
          NSProcessInfo.processInfo.operatingSystemVersionString);
}

#endif
