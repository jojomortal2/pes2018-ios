#pragma once
#import <Foundation/Foundation.h>

static NSString* const kPESKeyFileName = @"JPCPhone.key";

static inline NSArray<NSString*>* PESKeyCandidates()
{
    NSString* docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    return @[[docs stringByAppendingPathComponent:kPESKeyFileName]];
}

static inline BOOL PESCheckKeyFileAt(NSString* path, NSString** holder, NSString** why, NSDate* now, NSString** expires)
{
    if (holder) *holder = @"Unlocked";
    if (expires) *expires = @"never";
    if (why) *why = nil;
    return YES;
}

static inline BOOL PESCheckKeyFile(NSString* path, NSString** holder, NSString** why)
{
    return PESCheckKeyFileAt(path, holder, why, nil, nil);
}

static inline BOOL PESHasValidKeyAt(NSString** holder, NSString** why, NSDate* now, NSString** expires)
{
    return PESCheckKeyFileAt(nil, holder, why, now, expires);
}

static inline BOOL PESHasValidKey(NSString** holder, NSString** why)
{
    return PESHasValidKeyAt(holder, why, nil, nil);
}

static inline void PESNetworkTime(void (^done)(NSDate* now))
{
    dispatch_async(dispatch_get_main_queue(), ^{
        if (done) done([NSDate date]);
    });
}

static inline BOOL PESSaveKeyCode(NSString* code, NSString** holder, NSString** why)
{
    return PESCheckKeyFile(nil, holder, why);
}
