// SPDX-License-Identifier: GPL-3.0-or-later
// What `carryseed views` and `carryseed classes` answer from, shared by the program that is run
// in iOS (look.m) and the tweak that is loaded in SpringBoard and apps (Look.m): the classes of
// this process and one class's methods, properties and variables, read from the Objective-C
// runtime with its public functions.
#pragma once
#import <Foundation/Foundation.h>
#import <objc/runtime.h>

// Where a request to a running app is put, and its answer: the panel (docker/web-panel.py) makes
// the folder, for every user of iOS.
#define LOOK_FOLDER "/private/var/idroid/look"
#define LOOK_NOTE "com.carryseed.look"

static NSString *LookImageName(Class c) {
  const char *image = class_getImageName(c);
  return image ? @(image).lastPathComponent : @"?";
}

// A type's encoding as one reads it: "@\"UIView\"" is UIView *, "q" is long.
static NSString *LookType(const char *t) {
  if (!t) return @"?";
  while (*t && strchr("rnNoORVA", *t)) ++t;
  switch (*t) {
    case 'v': return @"void";
    case 'c': return @"char";
    case 'B': return @"BOOL";
    case 's': return @"short";
    case 'i': return @"int";
    case 'q': case 'l': return @"long";
    case 'C': return @"unsigned char";
    case 'S': return @"unsigned short";
    case 'I': return @"unsigned int";
    case 'Q': case 'L': return @"unsigned long";
    case 'f': return @"float";
    case 'd': return @"double";
    case '*': return @"char *";
    case '#': return @"Class";
    case ':': return @"SEL";
    case '@': {
      if (t[1] == '?') return @"block";
      if (t[1] != '"') return @"id";
      const char *end = strchr(t + 2, '"');
      if (!end) return @"id";
      NSString *name = [[NSString alloc] initWithBytes:t + 2 length:end - t - 2 encoding:NSUTF8StringEncoding];
      return [name hasPrefix:@"<"] ? [@"id" stringByAppendingString:name] : [name stringByAppendingString:@" *"];
    }
    case '^': return [LookType(t + 1) stringByAppendingString:@" *"];
    case '{': case '(': {
      size_t n = strcspn(t + 1, "=})");
      NSString *name = [[NSString alloc] initWithBytes:t + 1 length:n encoding:NSUTF8StringEncoding];
      return name.length && ![name isEqual:@"?"] ? [@"struct " stringByAppendingString:name] : @"struct";
    }
    default: return @(t);
  }
}

static void LookMethods(NSMutableString *out, Class c, char sign, NSString *match) {
  unsigned n = 0;
  Method *all = class_copyMethodList(c, &n);
  NSMutableArray *lines = [NSMutableArray array];
  for (unsigned i = 0; i < n; ++i) {
    NSString *name = NSStringFromSelector(method_getName(all[i]));
    if (match.length && [name rangeOfString:match options:NSCaseInsensitiveSearch].location == NSNotFound) continue;
    char type[512] = "";
    method_getReturnType(all[i], type, sizeof type);
    NSMutableString *line = [NSMutableString stringWithFormat:@"%c (%@)", sign, LookType(type)];
    NSArray *parts = [name componentsSeparatedByString:@":"];
    unsigned count = method_getNumberOfArguments(all[i]);
    if (count <= 2) [line appendString:name];
    for (unsigned a = 2; a < count; ++a) {
      method_getArgumentType(all[i], a, type, sizeof type);
      [line appendFormat:@"%@%@:(%@)", a > 2 ? @" " : @"", a - 2 < parts.count ? parts[a - 2] : @"", LookType(type)];
    }
    [lines addObject:line];
  }
  free(all);
  for (NSString *line in [lines sortedArrayUsingSelector:@selector(compare:)]) [out appendFormat:@"%@\n", line];
}

// One class, as a header of it would have it; `match` keeps the members whose name has it.
static NSString *LookClass(NSString *name, NSString *match) {
  Class c = NSClassFromString(name);
  if (!c) return nil;
  NSMutableString *out = [NSMutableString stringWithFormat:@"%@ (%@)", name, LookImageName(c)];
  for (Class up = class_getSuperclass(c); up; up = class_getSuperclass(up)) [out appendFormat:@" : %s", class_getName(up)];
  [out appendString:@"\n"];
  unsigned n = 0;
  Protocol *__unsafe_unretained *protocols = class_copyProtocolList(c, &n);
  for (unsigned i = 0; i < n; ++i) [out appendFormat:@"%s%s%s", i ? ", " : "<", protocol_getName(protocols[i]), i + 1 == n ? ">\n" : ""];
  free(protocols);
  BOOL (^wanted)(const char *) = ^BOOL(const char *s) {
    return !match.length || [@(s ?: "") rangeOfString:match options:NSCaseInsensitiveSearch].location != NSNotFound;
  };
  Ivar *ivars = class_copyIvarList(c, &n);
  for (unsigned i = 0; i < n; ++i)
    if (wanted(ivar_getName(ivars[i]))) [out appendFormat:@"ivar %@ %s\n", LookType(ivar_getTypeEncoding(ivars[i])), ivar_getName(ivars[i])];
  free(ivars);
  objc_property_t *properties = class_copyPropertyList(c, &n);
  for (unsigned i = 0; i < n; ++i) {
    if (!wanted(property_getName(properties[i]))) continue;
    char *type = property_copyAttributeValue(properties[i], "T");
    [out appendFormat:@"@property %@ %s\n", LookType(type), property_getName(properties[i])];
    free(type);
  }
  free(properties);
  LookMethods(out, object_getClass(c), '+', match);
  LookMethods(out, c, '-', match);
  return out;
}

// The names of the classes that have `match` in them (every one with an empty match), with the
// image each is in.
static NSString *LookClasses(NSString *match, NSString *image, NSUInteger limit) {
  unsigned n = 0;
  Class *all = objc_copyClassList(&n);
  NSMutableArray *names = [NSMutableArray array];
  for (unsigned i = 0; i < n; ++i) {
    NSString *name = @(class_getName(all[i]));
    if (match.length && [name rangeOfString:match options:NSCaseInsensitiveSearch].location == NSNotFound) continue;
    if (image.length && ![LookImageName(all[i]) isEqual:image]) continue;
    Class up = class_getSuperclass(all[i]);
    [names addObject:[NSString stringWithFormat:@"%@ : %s (%@)", name, up ? class_getName(up) : "-", LookImageName(all[i])]];
  }
  free(all);
  [names sortUsingSelector:@selector(compare:)];
  NSUInteger found = names.count;
  if (found > limit) [names removeObjectsInRange:NSMakeRange(limit, found - limit)];
  NSString *text = [names componentsJoinedByString:@"\n"];
  return found > limit ? [text stringByAppendingFormat:@"\n… %lu more: match a longer part of the name", (unsigned long)(found - limit)] : text;
}
