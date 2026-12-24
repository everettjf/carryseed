// SPDX-License-Identifier: GPL-3.0-or-later
// carryseed-look, run in iOS as root by the panel (docker/web-panel.py, `carryseed classes` and
// `views`):
//   carryseed-look classes MATCH FRAMEWORK LIMIT  classes of the frameworks, loaded into this program
//   carryseed-look class NAME MATCH FRAMEWORK     one of them, with its methods
//   carryseed-look ask TOKEN                      has the app the request (LOOK_FOLDER/request) names
//                                                 answer it, and prints the answer
#import "look.h"
#import <dlfcn.h>
#import <notify.h>

// What the Home Screen, the Lock Screen and apps are made of, for a search with no framework named.
static const char *const kUsual[] = {"UIKitCore",       "SpringBoard",          "SpringBoardHome",     "SpringBoardUIServices",
                                     "SpringBoardUI",   "SpringBoardFoundation", "CoverSheet",          "CoverSheetKit",
                                     "ControlCenterUI", "ControlCenterUIKit",    "UserNotificationsUIKit", "MaterialKit",
                                     "PlatterKit",      "MediaControls",         "BatteryCenterUI"};

static bool load(NSString *name) {
  if ([name hasPrefix:@"/"]) return dlopen(name.UTF8String, RTLD_LAZY) != NULL;
  for (NSString *folder in @[@"PrivateFrameworks", @"Frameworks"]) {
    NSString *path = [NSString stringWithFormat:@"/System/Library/%@/%@.framework/%@", folder, name, name];
    if (dlopen(path.UTF8String, RTLD_LAZY)) return true;
  }
  return false;
}

int main(void) {
  @autoreleasepool {
    NSArray<NSString *> *args = NSProcessInfo.processInfo.arguments;
    NSString *what = args.count > 1 ? args[1] : @"";
    NSString *(^arg)(NSUInteger) = ^NSString *(NSUInteger i) { return i < args.count ? args[i] : @""; };
    if ([what isEqual:@"ask"]) {
      NSString *answer = [NSString stringWithFormat:@"%s/%@", LOOK_FOLDER, arg(2)];
      notify_post(LOOK_NOTE);
      for (int i = 0; i < 100; ++i) {
        NSData *data = [NSData dataWithContentsOfFile:answer];
        if (data) {
          fwrite(data.bytes, 1, data.length, stdout);
          return 0;
        }
        usleep(50000);
      }
      return 3;
    }
    NSString *framework = [what isEqual:@"classes"] ? arg(3) : arg(4);
    if (framework.length) {
      if (!load(framework)) {
        printf("There is no framework %s in iOS\n", framework.UTF8String);
        return 2;
      }
    } else {
      for (size_t i = 0; i < sizeof kUsual / sizeof *kUsual; ++i) load(@(kUsual[i]));
    }
    NSString *text = [what isEqual:@"classes"] ? LookClasses(arg(2), framework.lastPathComponent, MAX(1, arg(4).integerValue)) : LookClass(arg(2), arg(3));
    if (!text.length) {
      printf("No such class%s\n", framework.length ? " there" : " in the usual frameworks: name its framework, or the app it is in (bundle=)");
      return 2;
    }
    printf("%s\n", text.UTF8String);
  }
  return 0;
}
