#pragma once
#import <Foundation/Foundation.h>
#import <CoreText/CoreText.h>

// Optional helper. Link CoreText, register a trusted local file before
// creating views and unregister after retiring the last view. Family names
// match the embedded font metadata. Never interpret web src as a file URL.
static inline bool BurinRegisterFont(NSURL *file, CFErrorRef *error) {
    return file.isFileURL ?
        CTFontManagerRegisterFontsForURL((__bridge CFURLRef)file, kCTFontManagerScopeProcess, error) : false;
}
static inline bool BurinUnregisterFont(NSURL *file, CFErrorRef *error) {
    return file.isFileURL && CTFontManagerUnregisterFontsForURL((__bridge CFURLRef)file, kCTFontManagerScopeProcess, error);
}
