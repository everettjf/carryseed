// SPDX-License-Identifier: GPL-3.0-or-later
// CarryseedLook, a tweak for the one who writes tweaks: loaded in SpringBoard and in apps, it does
// nothing until `carryseed views` (or `classes bundle=`) asks. It then writes down the views the
// app shows, with their classes, or its classes. docker/web-panel.py puts it in when it is first
// needed; `carryseed tweak remove name=CarryseedLook` takes it out.
#import "look.h"
#import <UIKit/UIKit.h>
#import <notify.h>

static NSString *text(UIView *view) {
  for (NSString *key in @[@"text", @"currentTitle", @"accessibilityLabel", @"accessibilityIdentifier"]) {
    if (![view respondsToSelector:NSSelectorFromString(key)]) continue;
    id value = nil;
    @try { value = [view valueForKey:key]; } @catch (NSException *) {}
    if ([value isKindOfClass:NSAttributedString.class]) value = [value string];
    if ([value isKindOfClass:NSString.class] && [value length]) {
      NSString *line = [value stringByReplacingOccurrencesOfString:@"\n" withString:@" "];
      return line.length > 80 ? [[line substringToIndex:80] stringByAppendingString:@"…"] : line;
    }
  }
  return nil;
}

// A Swift generic's name can go on for a page.
static NSString *named(id object) {
  NSString *name = @(object_getClassName(object));
  return name.length > 120 ? [[name substringToIndex:120] stringByAppendingString:@"…"] : name;
}

static NSString *line(UIView *view, int depth) {
  CGRect r = [view convertRect:view.bounds toView:nil];
  if (view.window) r = [view.window convertRect:r toWindow:nil];
  NSMutableString *out = [NSMutableString stringWithFormat:@"%*s%@ (%.0f, %.0f, %.0f, %.0f)", depth, "", named(view),
                          r.origin.x, r.origin.y, r.size.width, r.size.height];
  UIResponder *next = view.nextResponder;
  if ([next isKindOfClass:UIViewController.class] && ((UIViewController *)next).viewIfLoaded == view)
    [out appendFormat:@" of %@", named(next)];
  NSString *words = text(view);
  if (words) [out appendFormat:@" \"%@\"", words];
  if (view.hidden) [out appendString:@" hidden"];
  else if (view.alpha < 0.01) [out appendString:@" clear"];
  return out;
}

// The keys of `read` (setter names' other half, or paths of them) on a view: what each holds, its
// class first. A key it has not is left out.
static void values(NSMutableArray *out, UIView *view, int depth, NSString *keys) {
  for (NSString *key in [keys componentsSeparatedByString:@","]) {
    if (!key.length) continue;
    @try {
      id value = [view valueForKeyPath:key];
      NSString *said = [[value description] ?: @"nil" stringByReplacingOccurrencesOfString:@"\n" withString:@" "];
      if (said.length > 300) said = [[said substringToIndex:300] stringByAppendingString:@"…"];
      [out addObject:[NSString stringWithFormat:@"%*s.%@ = %@%@", depth + 1, "", key, value ? [named(value) stringByAppendingString:@" "] : @"", said]];
    } @catch (NSException *) {}
  }
}

static BOOL onScreen(UIView *view) {
  if (!view.window || CGRectIsEmpty(view.bounds)) return YES;
  CGRect r = [view.window convertRect:[view convertRect:view.bounds toView:nil] toWindow:nil];
  return CGRectIntersectsRect(r, view.window.screen.bounds);
}

static void tree(NSMutableArray *out, UIView *view, int depth, BOOL all, NSString *keys) {
  if (!all && (view.hidden || view.alpha < 0.01 || (view.clipsToBounds && !onScreen(view)))) return;
  if (all || onScreen(view)) {
    [out addObject:line(view, depth)];
    values(out, view, depth, keys);
  }
  for (UIView *child in view.subviews) tree(out, child, depth + 1, all, keys);
}

// The views at a point, each with the ones it is in: those that draw something of their own there.
// A view as large as its window that only holds others, or nothing, is left out unless one of
// them is kept.
static BOOL at(NSMutableArray *out, UIView *view, CGPoint p, int depth, CGSize whole, NSString *keys) {
  if (view.hidden || view.alpha < 0.01) return NO;
  BOOL inside = CGRectContainsPoint(view.bounds, p);
  if (view.clipsToBounds && !inside) return NO;
  NSUInteger place = out.count;
  BOOL kept = NO;
  for (UIView *child in view.subviews)
    kept |= at(out, child, [view convertPoint:p toView:child], depth + 1, whole, keys);
  CGSize size = view.bounds.size;
  kept |= inside && (size.width < whole.width || size.height < whole.height || text(view) || view.layer.contents);
  if (kept) {
    NSMutableArray *own = [NSMutableArray arrayWithObject:line(view, depth)];
    values(own, view, depth, keys);
    [out insertObjects:own atIndexes:[NSIndexSet indexSetWithIndexesInRange:NSMakeRange(place, own.count)]];
  }
  return kept;
}

static NSString *views(NSDictionary *request) {
  NSMutableArray<UIWindow *> *windows = [NSMutableArray array];
  for (UIScene *scene in UIApplication.sharedApplication.connectedScenes)
    if ([scene isKindOfClass:UIWindowScene.class])
      for (UIWindow *window in ((UIWindowScene *)scene).windows)
        if (!window.hidden) [windows addObject:window];
  [windows sortUsingComparator:^NSComparisonResult(UIWindow *a, UIWindow *b) {
    return a.windowLevel < b.windowLevel ? NSOrderedAscending : a.windowLevel > b.windowLevel ? NSOrderedDescending : NSOrderedSame;
  }];
  __block NSMutableArray *out = [NSMutableArray array];
  NSNumber *x = request[@"x"], *y = request[@"y"];
  if (x && y) {
    // (The frontmost window last, and in it the frontmost view: as they are drawn.)
    for (UIWindow *window in windows) {
      CGRect screen = window.screen.bounds;
      CGPoint p = CGPointMake(screen.size.width * x.doubleValue, screen.size.height * y.doubleValue);
      at(out, window, [window convertPoint:p fromWindow:nil], 0, window.bounds.size, request[@"read"]);
    }
  } else {
    for (UIWindow *window in windows) tree(out, window, 0, [request[@"all"] boolValue], request[@"read"]);
  }
  // Those with `match` in their line, marked, each with the views it is in and the values read of it.
  NSString *match = request[@"match"];
  if (match.length && !(x && y)) {
    NSMutableIndexSet *keep = [NSMutableIndexSet indexSet], *marked = [NSMutableIndexSet indexSet];
    NSInteger (^depth)(NSString *) = ^NSInteger(NSString *s) { return s.length - [s stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet].length; };
    for (NSUInteger i = 0; i < out.count; ++i) {
      if ([out[i] rangeOfString:match options:NSCaseInsensitiveSearch].location == NSNotFound) continue;
      if ([[out[i] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet] hasPrefix:@"."]) continue;  // a value
      [keep addIndex:i];
      for (NSUInteger k = i + 1; k < out.count && [[out[k] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet] hasPrefix:@"."]; ++k)
        [keep addIndex:k];
      [marked addIndex:i];
      NSInteger d = depth(out[i]);
      for (NSInteger j = (NSInteger)i - 1; j >= 0 && d > 0; --j)
        if (depth(out[j]) < d) [keep addIndex:j], d = depth(out[j]);
    }
    [marked enumerateIndexesUsingBlock:^(NSUInteger i, BOOL *stop) { out[i] = [out[i] stringByAppendingString:@"  <--"]; }];
    out = [[out objectsAtIndexes:keep] mutableCopy];
  }
  NSUInteger limit = MAX(1, [request[@"limit"] integerValue]), count = out.count;
  if (count > limit) {
    [out removeObjectsInRange:NSMakeRange(limit, count - limit)];
    [out addObject:[NSString stringWithFormat:@"… %lu more: use match, or x and y", (unsigned long)(count - limit)]];
  }
  return [out componentsJoinedByString:@"\n"];
}

static void answer(void) {
  NSData *data = [NSData dataWithContentsOfFile:@LOOK_FOLDER "/request"];
  NSDictionary *request = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
  if (![request isKindOfClass:NSDictionary.class] || ![request[@"bundle"] isEqual:NSBundle.mainBundle.bundleIdentifier]) return;
  NSString *what = request[@"what"], *said = nil;
  @try {
    if ([what isEqual:@"views"]) said = views(request);
    else if ([what isEqual:@"class"]) said = LookClass(request[@"class"], request[@"match"]);
    else said = LookClasses(request[@"match"], request[@"framework"], MAX(1, [request[@"limit"] integerValue]));
  } @catch (NSException *problem) {
    said = [@"Could not look: " stringByAppendingString:problem.description];
  }
  [[said ?: @"" dataUsingEncoding:NSUTF8StringEncoding] writeToFile:[NSString stringWithFormat:@"%s/%@", LOOK_FOLDER, request[@"token"]] atomically:YES];
}

__attribute__((constructor)) static void start(void) {
  static int token;
  notify_register_dispatch(LOOK_NOTE, &token, dispatch_get_main_queue(), ^(int t) { answer(); });
}
