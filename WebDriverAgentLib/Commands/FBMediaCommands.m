/**
 * Copyright (c) 2015-present, Facebook, Inc.
 * All rights reserved.
 *
 * This source code is licensed under the BSD-style license found in the
 * LICENSE file in the root directory of this source tree.
 */

#import "FBMediaCommands.h"

#import <TargetConditionals.h>

#if TARGET_OS_IOS
#import <Photos/Photos.h>
#endif

#import "FBCommandStatus.h"
#import "FBResponsePayload.h"
#import "FBRouteRequest.h"

static NSString *const kWDAInboxDirName = @"wda_media_inbox";
static const int64_t kWDAMediaSaveTimeoutSec = 60;

@implementation FBMediaCommands

#pragma mark - <FBCommandHandler>

+ (NSArray *)routes
{
  return @[
    [[FBRoute POST:@"/wda/media/save"].withoutSession.standalone respondWithTarget:self action:@selector(handleSaveMedia:)],
    [[FBRoute POST:@"/wda/media/save"].standalone respondWithTarget:self action:@selector(handleSaveMedia:)],
  ];
}

#pragma mark - Commands

+ (id<FBResponsePayload>)handleSaveMedia:(FBRouteRequest *)request
{
#if !TARGET_OS_IOS
  (void)request;
  return FBResponseWithStatus([FBCommandStatus unsupportedOperationErrorWithMessage:@"Saving media to Photos is only supported on iOS"
                                                                          traceback:nil]);
#else
  id rawMediaType = request.arguments[@"mediaType"];
  if (![rawMediaType isKindOfClass:[NSString class]]) {
    return FBResponseWithStatus([FBCommandStatus invalidArgumentErrorWithMessage:@"mediaType must be 'image' or 'video'"
                                                                       traceback:nil]);
  }
  NSString *mediaType = [[(NSString *)rawMediaType stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] lowercaseString];
  BOOL isImage = [mediaType isEqualToString:@"image"];
  BOOL isVideo = [mediaType isEqualToString:@"video"];
  if (!isImage && !isVideo) {
    return FBResponseWithStatus([FBCommandStatus invalidArgumentErrorWithMessage:@"mediaType must be 'image' or 'video'"
                                                                       traceback:nil]);
  }

  NSString *ext = isImage ? @"jpg" : @"mp4";
  id rawFilename = request.arguments[@"filename"];
  if ([rawFilename isKindOfClass:[NSString class]]) {
    NSString *candidateExt = [[(NSString *)rawFilename pathExtension] lowercaseString];
    NSCharacterSet *allowed = [NSCharacterSet alphanumericCharacterSet];
    if (candidateExt.length > 0 && candidateExt.length <= 8
        && [[candidateExt stringByTrimmingCharactersInSet:allowed] length] == 0) {
      ext = candidateExt;
    }
  }

  BOOL cleanupInbox = YES;
  id rawCleanup = request.arguments[@"cleanup"];
  if ([rawCleanup isKindOfClass:[NSNumber class]]) {
    cleanupInbox = [(NSNumber *)rawCleanup boolValue];
  }

  NSFileManager *fileManager = [NSFileManager defaultManager];
  NSString *targetPath = nil;
  BOOL shouldDeleteFile = NO;

  id rawInboxFile = request.arguments[@"inboxFile"];
  if ([rawInboxFile isKindOfClass:[NSString class]]
      && [[(NSString *)rawInboxFile stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] length] > 0) {
    NSString *safeName = [[(NSString *)rawInboxFile lastPathComponent] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (safeName.length == 0 || [safeName isEqualToString:@"."] || [safeName isEqualToString:@".."]) {
      return FBResponseWithStatus([FBCommandStatus invalidArgumentErrorWithMessage:@"Invalid inboxFile"
                                                                         traceback:nil]);
    }
    NSString *docsDir = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    if (docsDir.length == 0) {
      return FBResponseWithStatus([FBCommandStatus unknownErrorWithMessage:@"Failed to locate Documents directory"
                                                                 traceback:nil]);
    }
    targetPath = [[docsDir stringByAppendingPathComponent:kWDAInboxDirName] stringByAppendingPathComponent:safeName];
    if (![fileManager fileExistsAtPath:targetPath]) {
      return FBResponseWithStatus([FBCommandStatus invalidArgumentErrorWithMessage:[NSString stringWithFormat:@"inboxFile not found: %@", safeName]
                                                                         traceback:nil]);
    }
    shouldDeleteFile = cleanupInbox;
  } else {
    id rawData = request.arguments[@"data"];
    if (![rawData isKindOfClass:[NSString class]] || [(NSString *)rawData length] == 0) {
      return FBResponseWithStatus([FBCommandStatus invalidArgumentErrorWithMessage:@"Either inboxFile or base64 data is required"
                                                                         traceback:nil]);
    }
    NSData *decoded = [[NSData alloc] initWithBase64EncodedString:(NSString *)rawData
                                                          options:NSDataBase64DecodingIgnoreUnknownCharacters];
    if (decoded.length == 0) {
      return FBResponseWithStatus([FBCommandStatus invalidArgumentErrorWithMessage:@"Invalid base64 media payload"
                                                                         traceback:nil]);
    }
    NSString *tempName = [NSString stringWithFormat:@"wda_media_%@.%@", [[NSUUID UUID] UUIDString], ext];
    targetPath = [NSTemporaryDirectory() stringByAppendingPathComponent:tempName];
    NSError *writeError = nil;
    if (![decoded writeToFile:targetPath options:NSDataWritingAtomic error:&writeError]) {
      return FBResponseWithUnknownError(writeError);
    }
    shouldDeleteFile = YES;
  }

  @try {
    NSError *authError = nil;
    if (![self ensurePhotoLibraryAddPermission:&authError]) {
      return FBResponseWithStatus([FBCommandStatus unknownErrorWithMessage:authError.localizedDescription ?: @"Photo library add permission denied"
                                                                 traceback:nil]);
    }

    NSURL *fileURL = [NSURL fileURLWithPath:targetPath];
    __block NSString *localIdentifier = nil;
    __block NSError *saveError = nil;
    __block BOOL saveSuccess = NO;

    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    [[PHPhotoLibrary sharedPhotoLibrary] performChanges:^{
      PHAssetChangeRequest *changeRequest = nil;
      if (isImage) {
        changeRequest = [PHAssetChangeRequest creationRequestForAssetFromImageAtFileURL:fileURL];
      } else {
        changeRequest = [PHAssetChangeRequest creationRequestForAssetFromVideoAtFileURL:fileURL];
      }
      localIdentifier = changeRequest.placeholderForCreatedAsset.localIdentifier;
    } completionHandler:^(BOOL success, NSError * _Nullable error) {
      saveSuccess = success;
      saveError = error;
      dispatch_semaphore_signal(sem);
    }];

    dispatch_time_t timeout = dispatch_time(DISPATCH_TIME_NOW, kWDAMediaSaveTimeoutSec * (int64_t)NSEC_PER_SEC);
    if (dispatch_semaphore_wait(sem, timeout) != 0) {
      return FBResponseWithStatus([FBCommandStatus timeoutErrorWithMessage:@"Timed out waiting for PHPhotoLibrary commit"
                                                                 traceback:nil]);
    }
    if (!saveSuccess) {
      NSString *errMsg = saveError.localizedDescription ?: @"Failed to save media to Photos library";
      return FBResponseWithStatus([FBCommandStatus unknownErrorWithMessage:errMsg traceback:nil]);
    }

    return FBResponseWithObject(@{
      @"saved": @YES,
      @"mediaType": mediaType,
      @"localIdentifier": localIdentifier ?: @"",
    });
  } @finally {
    if (shouldDeleteFile && targetPath.length > 0) {
      [fileManager removeItemAtPath:targetPath error:nil];
    }
  }
#endif
}

#if TARGET_OS_IOS
+ (BOOL)ensurePhotoLibraryAddPermission:(NSError **)error
{
  if (@available(iOS 14.0, *)) {
    PHAuthorizationStatus status = [PHPhotoLibrary authorizationStatusForAccessLevel:PHAccessLevelAddOnly];
    if (status == PHAuthorizationStatusNotDetermined) {
      __block PHAuthorizationStatus resolved = PHAuthorizationStatusDenied;
      dispatch_semaphore_t sem = dispatch_semaphore_create(0);
      [PHPhotoLibrary requestAuthorizationForAccessLevel:PHAccessLevelAddOnly handler:^(PHAuthorizationStatus newStatus) {
        resolved = newStatus;
        dispatch_semaphore_signal(sem);
      }];
      dispatch_time_t timeout = dispatch_time(DISPATCH_TIME_NOW, kWDAMediaSaveTimeoutSec * (int64_t)NSEC_PER_SEC);
      if (dispatch_semaphore_wait(sem, timeout) != 0) {
        if (error != nil) {
          *error = [NSError errorWithDomain:@"com.facebook.WebDriverAgentLib"
                                       code:1
                                   userInfo:@{NSLocalizedDescriptionKey: @"Timed out waiting for Photos permission prompt"}];
        }
        return NO;
      }
      status = resolved;
    }
    if (status == PHAuthorizationStatusAuthorized || status == PHAuthorizationStatusLimited) {
      return YES;
    }
  } else {
    PHAuthorizationStatus status = [PHPhotoLibrary authorizationStatus];
    if (status == PHAuthorizationStatusNotDetermined) {
      __block PHAuthorizationStatus resolved = PHAuthorizationStatusDenied;
      dispatch_semaphore_t sem = dispatch_semaphore_create(0);
      [PHPhotoLibrary requestAuthorization:^(PHAuthorizationStatus newStatus) {
        resolved = newStatus;
        dispatch_semaphore_signal(sem);
      }];
      dispatch_time_t timeout = dispatch_time(DISPATCH_TIME_NOW, kWDAMediaSaveTimeoutSec * (int64_t)NSEC_PER_SEC);
      if (dispatch_semaphore_wait(sem, timeout) != 0) {
        if (error != nil) {
          *error = [NSError errorWithDomain:@"com.facebook.WebDriverAgentLib"
                                       code:1
                                   userInfo:@{NSLocalizedDescriptionKey: @"Timed out waiting for Photos permission prompt"}];
        }
        return NO;
      }
      status = resolved;
    }
    if (status == PHAuthorizationStatusAuthorized) {
      return YES;
    }
  }

  if (error != nil) {
    *error = [NSError errorWithDomain:@"com.facebook.WebDriverAgentLib"
                                 code:2
                             userInfo:@{NSLocalizedDescriptionKey: @"Photo library add permission denied"}];
  }
  return NO;
}
#endif

@end
