#import "updatestandin.h"

NSString *const KAUpdateUpdaterClassName = @"KAUpdater";

static NSString *const kSparkleErrorDomain = @"SUSparkleErrorDomain";
static const NSInteger kSUAppcastParseError = 1000;
static const NSInteger kSUNoUpdateError = 1001;
static const NSInteger kSUDownloadError = 2001;
static const NSInteger kSUInstallationError = 4005;
static const NSInteger kNoUpdateOnLatestVersion = 1;
static const NSInteger kNoUpdateSystemIsTooOld = 3;
static const NSInteger kCheckUserInitiated = 0;
static const NSInteger kCheckInBackground = 1;
static const NSInteger kCheckInformation = 2;

static NSString *const kNotesBase = @"https://arc.axu.dev/release-notes/";
static NSString *const kFallbackAssetURL = @"https://github.com/AdamEXu/arc-alive/releases/latest";
static const NSUInteger kNotesMaximumBytes = 32 * 1024;

static const NSTimeInterval kQuitDelayAfterInstallingUI = 0.066;
static const NSTimeInterval kQuitDelayAfterImmediateBlock = 0.08;
static const NSTimeInterval kOverdueCheckDelay = 20;
static const NSTimeInterval kMinimumCheckInterval = 60 * 60;
static const NSTimeInterval kLaunchAnnouncementDelay = 1;
static const NSTimeInterval kFollowPollInterval = 2;
static const NSTimeInterval kRelaunchNoticeWindow = 10 * 60;
static const NSTimeInterval kRetryWhileBusyDelay = 10 * 60;
static NSString *const kAnnouncedInstallFailed = @"install_failed";
static const NSUInteger kAnnouncedInstallFailedLimit = 20;

static NSString *KASparkleText(NSString *english) {
    Class updater = objc_getClass("SPUUpdater");
    NSBundle *bundle = updater ? [NSBundle bundleForClass:updater] : nil;
    return bundle ? [bundle localizedStringForKey:english value:english table:@"Sparkle"] : english;
}

static NSError *KASparkleError(NSInteger code, NSString *description, NSDictionary *extra) {
    NSMutableDictionary *info = [NSMutableDictionary dictionaryWithObject:description forKey:NSLocalizedDescriptionKey];
    if (extra) [info addEntriesFromDictionary:extra];
    return [NSError errorWithDomain:kSparkleErrorDomain code:code userInfo:info];
}

static NSString *const kRetrievingText = @"An error occurred in retrieving update information. Please try again later.";
static NSString *const kParsingText = @"An error occurred while parsing the update feed.";
static NSString *const kDownloadingText = @"An error occurred while downloading the update. Please try again later.";
static NSString *const kSignatureText = @"The update is improperly signed and could not be validated. Please try again later or contact the app developer.";

static NSString *KAOwnText(NSString *reason) {
    if ([reason isEqualToString:@"low_disk_space"]) return @"Not enough disk space to update Arc. Free about 2 GB, then choose Arc > Check for Updates.";
    if ([reason isEqualToString:@"shell_format"]) return @"This update needs the Arc Alive installer. Download the new installer to keep Arc up to date.";
    if ([reason isEqualToString:@"not_owner"]) return @"Arc is updated from another account on this Mac.";
    if ([reason isEqualToString:@"unsupported_arc_build"] || [reason isEqualToString:@"architecture"])
        return @"This update does not support this copy of Arc. Download the Arc Alive installer to keep Arc up to date.";
    if ([reason isEqualToString:@"macos_too_old"]) return @"Arc can no longer be updated on this version of macOS. Update macOS to keep receiving security updates.";
    return nil;
}

static BOOL KAReasonNeedsInstaller(NSString *reason) {
    return [reason isEqualToString:@"shell_format"] || [reason isEqualToString:@"unsupported_arc_build"] || [reason isEqualToString:@"architecture"] ||
           [reason isEqualToString:@"not_owner"];
}

static BOOL KAReasonIsDownloadFailure(NSString *reason) {
    return [reason isEqualToString:@"download_failed"] || [reason isEqualToString:@"offline"] || [reason isEqualToString:@"low_disk_space"];
}

static NSError *KACheckPhaseError(NSString *reason, NSString *message) {
    if (KAReasonNeedsInstaller(reason)) return KASparkleError(kSUInstallationError, KAOwnText(reason), nil);
    if ([reason isEqualToString:@"low_disk_space"]) return KASparkleError(kSUDownloadError, KAOwnText(reason), nil);
    BOOL unreachable = [reason isEqualToString:@"offline"] || [reason isEqualToString:@"download_failed"] ||
                       ([reason isEqualToString:@"manifest_invalid"] && [message rangeOfString:@"HTTP "].location != NSNotFound);
    if (unreachable || (![reason isEqualToString:@"manifest_invalid"] && ![reason isEqualToString:@"manifest_expired"]))
        return KASparkleError(kSUDownloadError, KASparkleText(kRetrievingText), nil);
    return KASparkleError(kSUAppcastParseError, KASparkleText(kParsingText), nil);
}

static NSError *KADownloadPhaseError(NSString *reason) {
    if ([reason isEqualToString:@"verification_failed"]) return KASparkleError(kSUInstallationError, KASparkleText(kSignatureText), nil);
    if (KAReasonNeedsInstaller(reason)) return KASparkleError(kSUInstallationError, KAOwnText(reason), nil);
    if ([reason isEqualToString:@"low_disk_space"]) return KASparkleError(kSUDownloadError, KAOwnText(reason), nil);
    return KASparkleError(kSUDownloadError, KASparkleText(kDownloadingText), nil);
}

static NSError *KAUnderlyingDownloadError(NSString *reason) {
    if ([reason isEqualToString:@"low_disk_space"]) return [NSError errorWithDomain:NSCocoaErrorDomain code:NSFileWriteOutOfSpaceError userInfo:nil];
    NSInteger code = [reason isEqualToString:@"offline"] ? NSURLErrorNotConnectedToInternet : NSURLErrorNetworkConnectionLost;
    return [NSError errorWithDomain:NSURLErrorDomain code:code userInfo:nil];
}

static id KAJSONValue(id value, Class cls) {
    return [value isKindOfClass:cls] ? value : nil;
}

static NSString *KAAllowedNotes(NSString *html) {
    if (!html.length) return nil;
    if (KAUpdateNotesAllowed(html)) return html;
    KALog(@"update ui: release notes refused by the stand-in allowlist; Arc shows its fallback text");
    return nil;
}

NSDictionary *KAUpdateReleaseFromEvent(NSDictionary *event) {
    NSDictionary *release = KAJSONValue(event[@"release"], [NSDictionary class]);
    NSString *identifier = KAJSONValue(release[@"id"], [NSString class]);
    if (!identifier.length) return nil;
    NSDictionary *engine = KAJSONValue(event[@"engine"], [NSDictionary class]);
    NSMutableDictionary *result = [NSMutableDictionary dictionaryWithObject:identifier forKey:@"id"];
    NSNumber *build = KAJSONValue(release[@"build"], [NSNumber class]);
    result[@"build"] = build ?: @0;
    result[@"critical"] = @([KAJSONValue(release[@"critical"], [NSNumber class]) boolValue]);
    NSString *notes = KAAllowedNotes(KAJSONValue(release[@"notes_html"], [NSString class]));
    if (notes) result[@"notes_html"] = notes;
    NSString *minimum = KAJSONValue(engine[@"min_macos"], [NSString class]);
    if (minimum.length) result[@"min_macos"] = minimum;
    NSNumber *bytes = KAJSONValue(event[@"download_bytes"], [NSNumber class]);
    result[@"download_bytes"] = bytes ?: @0;
    NSString *asset = KAJSONValue(event[@"first_asset_url"], [NSString class]);
    if (asset.length) result[@"first_asset_url"] = asset;
    return result;
}

NSDictionary *KAUpdateReleaseFromGeneration(NSString *directory) {
    NSData *data = [NSData dataWithContentsOfFile:[directory stringByAppendingPathComponent:@"generation.json"]];
    NSDictionary *generation = data ? KAJSONValue([NSJSONSerialization JSONObjectWithData:data options:0 error:nil], [NSDictionary class]) : nil;
    NSString *identifier = KAJSONValue(generation[@"release_id"], [NSString class]);
    if (!identifier.length) return nil;
    NSMutableDictionary *result = [NSMutableDictionary dictionaryWithObject:identifier forKey:@"id"];
    result[@"build"] = KAJSONValue(generation[@"release_build"], [NSNumber class]) ?: @0;
    result[@"critical"] = @([KAJSONValue(generation[@"critical"], [NSNumber class]) boolValue]);
    result[@"download_bytes"] = @0;
    NSString *notes = [NSString stringWithContentsOfFile:[directory stringByAppendingPathComponent:@"release-notes.html"] encoding:NSUTF8StringEncoding error:nil];
    notes = KAAllowedNotes(notes);
    if (notes) result[@"notes_html"] = notes;
    return result;
}

static NSString *KAXMLEscape(NSString *text) {
    NSMutableString *out = [NSMutableString stringWithCapacity:text.length];
    for (NSUInteger i = 0; i < text.length; i++) {
        unichar c = [text characterAtIndex:i];
        switch (c) {
            case '&': [out appendString:@"&amp;"]; break;
            case '<': [out appendString:@"&lt;"]; break;
            case '>': [out appendString:@"&gt;"]; break;
            case '"': [out appendString:@"&quot;"]; break;
            case '\'': [out appendString:@"&apos;"]; break;
            default: [out appendFormat:@"%C", c];
        }
    }
    return out;
}

static NSString *KAReleaseTitle(NSDictionary *release) {
    return [@"Arc Alive " stringByAppendingString:release[@"id"]];
}

static NSString *KANotesURL(NSString *releaseID) {
    return releaseID.length ? [kNotesBase stringByAppendingString:releaseID] : kNotesBase;
}

static NSString *KAAssetURL(NSDictionary *release) {
    NSURL *url = [NSURL URLWithString:release[@"first_asset_url"] ?: @""];
    return [url.scheme isEqualToString:@"https"] && url.host.length ? url.absoluteString : kFallbackAssetURL;
}

NSString *KAUpdateAppcastXML(NSDictionary *release, NSDate *date) {
    NSDateFormatter *formatter = [NSDateFormatter new];
    formatter.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    formatter.timeZone = [NSTimeZone timeZoneForSecondsFromGMT:0];
    formatter.dateFormat = @"EEE, dd MMM yyyy HH:mm:ss Z";
    NSMutableString *xml = [NSMutableString stringWithString:
        @"<rss version=\"2.0\" xmlns:sparkle=\"http://www.andymatuschak.org/xml-namespaces/sparkle\"><channel><item>"];
    [xml appendFormat:@"<title>%@</title>", KAXMLEscape(KAReleaseTitle(release))];
    [xml appendFormat:@"<pubDate>%@</pubDate>", [formatter stringFromDate:date ?: [NSDate date]]];
    [xml appendFormat:@"<sparkle:version>%llu</sparkle:version>", [release[@"build"] unsignedLongLongValue]];
    [xml appendFormat:@"<sparkle:shortVersionString>%@</sparkle:shortVersionString>", KAXMLEscape(release[@"id"])];
    NSString *minimum = release[@"min_macos"];
    if ([minimum isKindOfClass:[NSString class]] && [minimum rangeOfString:@"^[0-9]+(\\.[0-9]+){0,2}$" options:NSRegularExpressionSearch].location != NSNotFound)
        [xml appendFormat:@"<sparkle:minimumSystemVersion>%@</sparkle:minimumSystemVersion>", minimum];
    [xml appendFormat:@"<sparkle:fullReleaseNotesLink>%@</sparkle:fullReleaseNotesLink>", KAXMLEscape(KANotesURL(release[@"id"]))];
    if ([release[@"critical"] boolValue]) [xml appendString:@"<sparkle:criticalUpdate></sparkle:criticalUpdate>"];
    NSString *notes = release[@"notes_html"];
    if (notes.length && KAUpdateNotesAllowed(notes)) [xml appendFormat:@"<description><![CDATA[%@]]></description>", notes];
    [xml appendFormat:@"<enclosure url=\"%@\" length=\"%llu\" type=\"application/octet-stream\"/>", KAXMLEscape(KAAssetURL(release)),
                      [release[@"download_bytes"] unsignedLongLongValue]];
    [xml appendString:@"</item></channel></rss>"];
    return xml;
}

static id KAStandardComparator(void) {
    Class cls = objc_getClass("SUStandardVersionComparator");
    SEL shared = NSSelectorFromString(@"defaultComparator");
    if (cls && [cls respondsToSelector:shared]) return ((id(*)(id, SEL))objc_msgSend)(cls, shared);
    return cls ? [cls new] : nil;
}

id KAUpdateMakeAppcastItem(NSDictionary *release, id applicationComparator, NSString *hostVersion, NSString **how) {
    if (!release[@"id"]) return nil;
    NSData *xml = [KAUpdateAppcastXML(release, nil) dataUsingEncoding:NSUTF8StringEncoding];
    NSURL *base = [NSURL URLWithString:@"https://arc.axu.dev/update/v1/"];
    Class appcastClass = objc_getClass("SUAppcast");
    Class resolverClass = objc_getClass("SPUAppcastItemStateResolver");
    id standard = KAStandardComparator();
    id resolver = nil;
    SEL resolverInit = NSSelectorFromString(@"initWithHostVersion:applicationVersionComparator:standardVersionComparator:");
    if (resolverClass && standard && [resolverClass instancesRespondToSelector:resolverInit]) {
        resolver = ((id(*)(id, SEL, id, id, id))objc_msgSend)([resolverClass alloc], resolverInit, hostVersion ?: @"0", applicationComparator ?: standard, standard);
    }
    SEL withStatus = NSSelectorFromString(@"initWithXMLData:relativeToURL:stateResolver:signingValidationStatus:error:");
    SEL withoutStatus = NSSelectorFromString(@"initWithXMLData:relativeToURL:stateResolver:error:");
    NSError *error = nil;
    id appcast = nil;
    if (resolver && [appcastClass instancesRespondToSelector:withStatus]) {
        appcast = ((id(*)(id, SEL, id, id, id, NSInteger, NSError **))objc_msgSend)([appcastClass alloc], withStatus, xml, base, resolver, 0, &error);
        if (how) *how = @"appcast";
    } else if (resolver && [appcastClass instancesRespondToSelector:withoutStatus]) {
        appcast = ((id(*)(id, SEL, id, id, id, NSError **))objc_msgSend)([appcastClass alloc], withoutStatus, xml, base, resolver, &error);
        if (how) *how = @"appcast without signing status";
    }
    NSArray *items = [appcast respondsToSelector:@selector(items)] ? [appcast valueForKey:@"items"] : nil;
    if ([items isKindOfClass:[NSArray class]] && items.count == 1) return items.firstObject;
    if (appcast || error) KALog(@"update ui: appcast parser gave no item (%@)", error.localizedDescription ?: @"empty");

    Class itemClass = objc_getClass("SUAppcastItem");
    SEL fromDictionary = NSSelectorFromString(@"initWithDictionary:relativeToURL:failureReason:");
    if (![itemClass instancesRespondToSelector:fromDictionary]) return nil;
    NSMutableDictionary *dictionary = [@{
        @"title" : KAReleaseTitle(release),
        @"sparkle:version" : [NSString stringWithFormat:@"%llu", [release[@"build"] unsignedLongLongValue]],
        @"sparkle:shortVersionString" : release[@"id"],
        @"sparkle:fullReleaseNotesLink" : KANotesURL(release[@"id"]),
        @"enclosure" : @{
            @"url" : KAAssetURL(release),
            @"length" : [NSString stringWithFormat:@"%llu", [release[@"download_bytes"] unsignedLongLongValue]],
            @"type" : @"application/octet-stream"
        }
    } mutableCopy];
    NSString *notes = release[@"notes_html"];
    if (notes.length && KAUpdateNotesAllowed(notes)) dictionary[@"description"] = notes;
    NSString *reason = nil;
    id item = ((id(*)(id, SEL, id, id, NSString **))objc_msgSend)([itemClass alloc], fromDictionary, dictionary, base, &reason);
    if (how) *how = @"item dictionary";
    if (!item) KALog(@"update ui: appcast item dictionary refused (%@)", reason ?: @"no reason");
    return item;
}

id KAUpdateMakeUserUpdateState(NSInteger stage, BOOL userInitiated) {
    Class cls = objc_getClass("SPUUserUpdateState");
    SEL init = NSSelectorFromString(@"initWithStage:userInitiated:");
    if (![cls instancesRespondToSelector:init]) return nil;
    return ((id(*)(id, SEL, NSInteger, BOOL))objc_msgSend)([cls alloc], init, stage, userInitiated);
}

BOOL KAUpdateNotesAllowed(NSString *html) {
    if (![html isKindOfClass:[NSString class]]) return NO;
    if ([html lengthOfBytesUsingEncoding:NSUTF8StringEncoding] > kNotesMaximumBytes) return NO;
    if ([html rangeOfString:@"]]>"].location != NSNotFound) return NO;
    static NSSet *allowed;
    static NSRegularExpression *openTag, *closeTag, *entity;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        allowed = [NSSet setWithArray:@[ @"a", @"code", @"em", @"h1", @"h2", @"h3", @"h4", @"h5", @"h6", @"li", @"ol", @"p", @"strong", @"ul" ]];
        openTag = [NSRegularExpression regularExpressionWithPattern:@"\\A<([a-z][a-z0-9]*)(?:[ \\t\\r\\n]+href[ \\t\\r\\n]*=[ \\t\\r\\n]*(?:\"([^\"<>]*)\"|'([^'<>]*)'))?[ \\t\\r\\n]*>"
                                                            options:0
                                                              error:nil];
        closeTag = [NSRegularExpression regularExpressionWithPattern:@"\\A</([a-z][a-z0-9]*)[ \\t\\r\\n]*>" options:0 error:nil];
        entity = [NSRegularExpression regularExpressionWithPattern:@"\\A&(?:[A-Za-z][A-Za-z0-9]{0,30}|#[0-9]{1,7}|#[xX][0-9A-Fa-f]{1,6});" options:0 error:nil];
    });
    NSMutableArray *stack = [NSMutableArray array];
    NSUInteger index = 0;
    while (index < html.length) {
        unichar c = [html characterAtIndex:index];
        NSRange rest = NSMakeRange(index, html.length - index);
        if (c == '<') {
            NSTextCheckingResult *close = [closeTag firstMatchInString:html options:NSMatchingAnchored range:rest];
            if (close) {
                NSString *name = [html substringWithRange:[close rangeAtIndex:1]];
                if (![stack.lastObject isEqualToString:name]) return NO;
                [stack removeLastObject];
                index = NSMaxRange(close.range);
                continue;
            }
            NSTextCheckingResult *open = [openTag firstMatchInString:html options:NSMatchingAnchored range:rest];
            if (!open) return NO;
            NSString *name = [html substringWithRange:[open rangeAtIndex:1]];
            if (![allowed containsObject:name]) return NO;
            NSRange hrefRange = [open rangeAtIndex:2].location != NSNotFound ? [open rangeAtIndex:2] : [open rangeAtIndex:3];
            BOOL hasHref = hrefRange.location != NSNotFound;
            if (hasHref != [name isEqualToString:@"a"]) return NO;
            if (hasHref) {
                NSURL *target = [NSURL URLWithString:[html substringWithRange:hrefRange]];
                if (![target.scheme isEqualToString:@"https"] || !target.host.length) return NO;
            }
            [stack addObject:name];
            index = NSMaxRange(open.range);
        } else if (c == '&') {
            NSTextCheckingResult *match = [entity firstMatchInString:html options:NSMatchingAnchored range:rest];
            if (!match) return NO;
            index = NSMaxRange(match.range);
        } else if (c == '>') {
            return NO;
        } else {
            index++;
        }
    }
    return stack.count == 0;
}

static NSString *KAURLKey(NSString *string) {
    while ([string hasSuffix:@"/"]) string = [string substringToIndex:string.length - 1];
    return string.lowercaseString;
}

NSURL *KAUpdateRewriteURL(NSURL *url, NSDictionary *table, NSString *releaseID) {
    if (![url isKindOfClass:[NSURL class]] || ![table isKindOfClass:[NSDictionary class]] || !table.count) return nil;
    if ([url.scheme caseInsensitiveCompare:@"https"] != NSOrderedSame || url.absoluteString.length > 2048) return nil;
    NSString *key = KAURLKey(url.absoluteString);
    for (NSString *source in table) {
        NSString *target = table[source];
        if (![source isKindOfClass:[NSString class]] || ![target isKindOfClass:[NSString class]]) continue;
        if (![KAURLKey(source) isEqualToString:key]) continue;
        NSString *rendered = [target stringByReplacingOccurrencesOfString:@"{release_id}" withString:releaseID ?: @""];
        NSURL *result = [NSURL URLWithString:rendered];
        if (![result.scheme isEqualToString:@"https"]) return nil;
        return result;
    }
    return nil;
}

typedef NS_ENUM(NSInteger, KAPhase) {
    KAPhaseIdle,
    KAPhaseManualChecking,
    KAPhaseManualFound,
    KAPhaseManualDownloading,
    KAPhaseManualReady,
    KAPhaseManualStagedFound,
    KAPhaseAcknowledging,
    KAPhaseAutomatic,
    KAPhaseFollowing,
    KAPhaseInstalling,
};

typedef NS_ENUM(NSInteger, KARunKind) {
    KARunManualCheck,
    KARunManualDownload,
    KARunAutomatic,
    KARunInformation,
};

@interface KAUpdateSession ()
@property(nonatomic, weak) id updater;
@property(nonatomic, weak) id delegate;
@property(nonatomic, strong) id userDriver;
@property(nonatomic, strong) id<KAUpdateHost> host;
@property(nonatomic) KAPhase phase;
@property(nonatomic) BOOL started;
@property(nonatomic, readwrite) BOOL disabled;
@property(nonatomic) BOOL publishedCanCheck;
@property(nonatomic) BOOL publishedInProgress;
@property(nonatomic, strong) NSDate *publishedLastCheck;
@property(nonatomic, strong) id<KAUpdateHelperRun> run;
@property(nonatomic) NSUInteger runToken;
@property(nonatomic) KARunKind runKind;
@property(nonatomic) BOOL runUserInitiated;
@property(nonatomic) BOOL runStages;
@property(nonatomic, copy) NSDictionary *releaseInfo;
@property(nonatomic, strong) id item;
@property(nonatomic, strong) id comparator;
@property(nonatomic) BOOL announcedFound;
@property(nonatomic) BOOL expectedLengthSent;
@property(nonatomic) unsigned long long receivedBytes;
@property(nonatomic) BOOL preparingSent;
@property(nonatomic) BOOL stagedInRun;
@property(nonatomic, strong) id stagedItem;
@property(nonatomic) BOOL immediateBlockOffered;
@property(nonatomic) BOOL holdsStagedUpdate;
@property(nonatomic) BOOL installRequested;
@property(nonatomic) NSUInteger scheduleToken;
@property(nonatomic) NSUInteger followToken;
@end

@implementation KAUpdateSession {
    NSDictionary *_httpHeaders;
}

- (instancetype)initWithUpdater:(id)updater delegate:(id)delegate userDriver:(id)userDriver host:(id<KAUpdateHost>)host {
    if (!(self = [super init])) return nil;
    _updater = updater;
    _delegate = delegate;
    _userDriver = userDriver;
    _host = host;
    _publishedCanCheck = YES;
    return self;
}

- (void)guarded:(NSString *)entry perform:(dispatch_block_t)block {
    if (self.disabled) return;
    @try {
        block();
    } @catch (NSException *exception) {
        [self disableAfter:entry exception:exception];
    }
}

- (void)disableAfter:(NSString *)entry exception:(NSException *)exception {
    KALog(@"update ui: exception in %@ (%@: %@); switching to minimal mode for this run", entry, exception.name, exception.reason);
    BOOL onScreen = self.onScreen;
    self.disabled = YES;
    self.runToken++;
    self.scheduleToken++;
    self.followToken++;
    self.run = nil;
    self.phase = KAPhaseIdle;
    @try {
        if (onScreen) [self driver:@"dismissUpdateInstallation"];
        [self publishState];
    } @catch (NSException *ignored) {
    }
    [self.host fallBackToMinimal:[NSString stringWithFormat:@"exception in %@", entry]];
}

- (BOOL)onScreen {
    switch (self.phase) {
        case KAPhaseManualChecking:
        case KAPhaseManualFound:
        case KAPhaseManualDownloading:
        case KAPhaseManualReady:
        case KAPhaseManualStagedFound:
        case KAPhaseAcknowledging:
            return YES;
        default:
            return NO;
    }
}

- (BOOL)working {
    return self.phase == KAPhaseAutomatic || self.phase == KAPhaseFollowing;
}

- (BOOL)canCheckForUpdates {
    return self.disabled || self.publishedCanCheck;
}

- (BOOL)sessionInProgress {
    return !self.disabled && self.publishedInProgress;
}

- (NSDate *)lastUpdateCheckDate {
    return self.publishedLastCheck;
}

- (void)setPhase:(KAPhase)phase {
    _phase = phase;
    [self publishState];
}

- (void)setHoldsStagedUpdate:(BOOL)holds {
    _holdsStagedUpdate = holds;
    [self publishState];
}

// Stock Sparkle keeps canCheckForUpdates NO from the automatic check that
// staged an update until the relaunch; Arc then answers "Update Available..."
// with its own "Restart required." dialog instead of a check.
- (void)publishState {
    id updater = self.updater;
    BOOL canCheck = self.onScreen || (!self.working && !self.holdsStagedUpdate);
    BOOL inProgress = self.onScreen || self.working;
    if (canCheck != _publishedCanCheck) {
        [updater willChangeValueForKey:@"canCheckForUpdates"];
        _publishedCanCheck = canCheck;
        [updater didChangeValueForKey:@"canCheckForUpdates"];
    }
    if (inProgress != _publishedInProgress) {
        [updater willChangeValueForKey:@"sessionInProgress"];
        _publishedInProgress = inProgress;
        [updater didChangeValueForKey:@"sessionInProgress"];
    }
}

- (void)refreshLastCheckDate {
    NSDictionary *state = [self storeState];
    NSString *text = KAJSONValue(state[@"last_check_at"], [NSString class]);
    NSDate *date = text ? [[NSISO8601DateFormatter new] dateFromString:text] : nil;
    if ((date == nil && _publishedLastCheck == nil) || [date isEqualToDate:_publishedLastCheck]) return;
    id updater = self.updater;
    [updater willChangeValueForKey:@"lastUpdateCheckDate"];
    _publishedLastCheck = date;
    [updater didChangeValueForKey:@"lastUpdateCheckDate"];
}

- (NSDictionary *)httpHeaders {
    return _httpHeaders;
}

- (void)setHttpHeaders:(NSDictionary *)headers {
    _httpHeaders = [headers copy];
}

- (NSDictionary *)readJSON:(NSString *)relative {
    NSString *root = self.host.storeRoot;
    if (!root) return nil;
    NSData *data = [NSData dataWithContentsOfFile:[root stringByAppendingPathComponent:relative]];
    return data ? KAJSONValue([NSJSONSerialization JSONObjectWithData:data options:0 error:nil], [NSDictionary class]) : nil;
}

- (NSDictionary *)storeState {
    return [self readJSON:@"state.json"];
}

- (NSDictionary *)stagedRelease {
    NSDictionary *state = [self storeState];
    if (![state[@"phase"] isEqual:@"staged"]) return nil;
    NSNumber *generation = KAJSONValue(state[@"staged_generation"], [NSNumber class]);
    if (!generation) return nil;
    NSString *directory = [self.host.storeRoot stringByAppendingPathComponent:[NSString stringWithFormat:@"Generations/%@", generation]];
    return KAUpdateReleaseFromGeneration(directory);
}

- (NSDictionary *)installedRelease {
    NSString *root = self.host.storeRoot;
    return root ? KAUpdateReleaseFromGeneration([root stringByAppendingPathComponent:@"Active"]) : nil;
}

- (void)delegateCall:(NSString *)selectorName, ... NS_REQUIRES_NIL_TERMINATION {
    id delegate = self.delegate;
    SEL selector = NSSelectorFromString(selectorName);
    if (![delegate respondsToSelector:selector]) {
        KALog(@"update ui: D %@ (not implemented by Arc)", selectorName);
        return;
    }
    NSMutableArray *arguments = [NSMutableArray array];
    va_list ap;
    va_start(ap, selectorName);
    for (id argument = va_arg(ap, id); argument; argument = va_arg(ap, id)) [arguments addObject:argument];
    va_end(ap);
    KALog(@"update ui: D %@", selectorName);
    id updater = self.updater;
    switch (arguments.count) {
        case 0: ((void (*)(id, SEL, id))objc_msgSend)(delegate, selector, updater); break;
        case 1: ((void (*)(id, SEL, id, id))objc_msgSend)(delegate, selector, updater, arguments[0]); break;
        case 2: ((void (*)(id, SEL, id, id, id))objc_msgSend)(delegate, selector, updater, arguments[0], arguments[1]); break;
    }
}

- (void)didNotFindUpdate:(NSError *)error {
    id delegate = self.delegate;
    SEL withError = NSSelectorFromString(@"updaterDidNotFindUpdate:error:");
    if ([delegate respondsToSelector:withError]) {
        KALog(@"update ui: D updaterDidNotFindUpdate:error:");
        ((void (*)(id, SEL, id, id))objc_msgSend)(delegate, withError, self.updater, error);
    } else {
        [self delegateCall:@"updaterDidNotFindUpdate:", nil];
    }
}

- (BOOL)mayPerformCheck:(NSInteger)kind error:(NSError **)error {
    id delegate = self.delegate;
    SEL selector = NSSelectorFromString(@"updater:mayPerformUpdateCheck:error:");
    if (![delegate respondsToSelector:selector]) return YES;
    BOOL allowed = ((BOOL(*)(id, SEL, id, NSInteger, NSError **))objc_msgSend)(delegate, selector, self.updater, kind, error);
    KALog(@"update ui: D updater:mayPerformUpdateCheck:error: kind %ld -> %d", (long)kind, allowed);
    return allowed;
}

- (void)askDelegateForFeedAndComparator {
    id delegate = self.delegate;
    id updater = self.updater;
    SEL feed = NSSelectorFromString(@"feedURLStringForUpdater:");
    if ([delegate respondsToSelector:feed]) ((id(*)(id, SEL, id))objc_msgSend)(delegate, feed, updater);
    SEL channels = NSSelectorFromString(@"allowedChannelsForUpdater:");
    if ([delegate respondsToSelector:channels]) ((id(*)(id, SEL, id))objc_msgSend)(delegate, channels, updater);
    SEL comparator = NSSelectorFromString(@"versionComparatorForUpdater:");
    self.comparator = [delegate respondsToSelector:comparator] ? ((id(*)(id, SEL, id))objc_msgSend)(delegate, comparator, updater) : nil;
}

- (BOOL)offerImmediateInstall:(id)item {
    id delegate = self.delegate;
    SEL selector = NSSelectorFromString(@"updater:willInstallUpdateOnQuit:immediateInstallationBlock:");
    if (![delegate respondsToSelector:selector]) return NO;
    __weak KAUpdateSession *weakSelf = self;
    void (^block)(void) = ^{
        dispatch_async(dispatch_get_main_queue(), ^{
            KAUpdateSession *session = weakSelf;
            KALog(@"update ui: R immediate installation block");
            [session guarded:@"immediateInstallationBlock" perform:^{
                [session installWithDriverUI:NO];
            }];
        });
    };
    BOOL accepted = ((BOOL(*)(id, SEL, id, id, id))objc_msgSend)(delegate, selector, self.updater, item, block);
    KALog(@"update ui: D updater:willInstallUpdateOnQuit:immediateInstallationBlock: -> %d", accepted);
    return accepted;
}

- (void)driver:(NSString *)selectorName {
    KALog(@"update ui: UD %@", selectorName);
    ((void (*)(id, SEL))objc_msgSend)(self.userDriver, NSSelectorFromString(selectorName));
}

- (void)driver:(NSString *)selectorName object:(id)object {
    KALog(@"update ui: UD %@", selectorName);
    ((void (*)(id, SEL, id))objc_msgSend)(self.userDriver, NSSelectorFromString(selectorName), object);
}

- (void)driver:(NSString *)selectorName object:(id)first object:(id)second {
    KALog(@"update ui: UD %@", selectorName);
    ((void (*)(id, SEL, id, id))objc_msgSend)(self.userDriver, NSSelectorFromString(selectorName), first, second);
}

- (void)driverLength:(NSString *)selectorName value:(uint64_t)value {
    ((void (*)(id, SEL, uint64_t))objc_msgSend)(self.userDriver, NSSelectorFromString(selectorName), value);
}

- (dispatch_block_t)onceBlock:(NSString *)name body:(dispatch_block_t)body {
    __block BOOL used = NO;
    __weak KAUpdateSession *weakSelf = self;
    return ^{
        dispatch_block_t run = ^{
            KAUpdateSession *session = weakSelf;
            if (used || !session) return;
            used = YES;
            KALog(@"update ui: R %@", name);
            [session guarded:name perform:body];
        };
        if ([NSThread isMainThread]) run();
        else dispatch_async(dispatch_get_main_queue(), run);
    };
}

- (void (^)(NSInteger))choiceBlock:(NSString *)name body:(void (^)(NSInteger choice))body {
    __block BOOL used = NO;
    __weak KAUpdateSession *weakSelf = self;
    return ^(NSInteger choice) {
        dispatch_block_t run = ^{
            KAUpdateSession *session = weakSelf;
            if (used || !session) return;
            used = YES;
            KALog(@"update ui: R %@ choice %ld", name, (long)choice);
            [session guarded:name perform:^{
                body(choice);
            }];
        };
        if ([NSThread isMainThread]) run();
        else dispatch_async(dispatch_get_main_queue(), run);
    };
}

- (id)itemFor:(NSDictionary *)release {
    if (!release) return nil;
    NSString *how = nil;
    id item = KAUpdateMakeAppcastItem(release, self.comparator, self.host.hostInfo[@"CFBundleVersion"], &how);
    if (!item) [NSException raise:@"KAUpdateItem" format:@"no appcast item for release %@", release[@"id"]];
    return item;
}

- (NSMutableURLRequest *)downloadRequest {
    NSURL *url = [self.item valueForKey:@"fileURL"] ?: [NSURL URLWithString:kFallbackAssetURL];
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
    id updater = self.updater;
    NSString *agent = [updater respondsToSelector:@selector(userAgentString)] ? ((id(*)(id, SEL))objc_msgSend)(updater, @selector(userAgentString)) : nil;
    if ([agent isKindOfClass:[NSString class]] && agent.length) [request setValue:agent forHTTPHeaderField:@"User-Agent"];
    return request;
}

- (BOOL)startUpdater {
    if (self.started) return YES;
    self.started = YES;
    KALog(@"update ui: startUpdater: (stand-in, owner %d)", self.host.isStoreOwner);
    if ([self.host respondsToSelector:@selector(updaterStarted)]) [self.host updaterStarted];
    [self refreshLastCheckDate];
    [self markActivationAnnounced];
    __weak KAUpdateSession *weakSelf = self;
    [self.host after:kLaunchAnnouncementDelay perform:^{
        KAUpdateSession *session = weakSelf;
        [session guarded:@"launch" perform:^{
            [session announceAfterLaunch];
        }];
    }];
    [self scheduleAutomaticCheckAfter:[self delayUntilNextCheck]];
    return YES;
}

- (void)markActivationAnnounced {
    NSDictionary *activation = KAJSONValue(self.host.userState[@"last_activation"], [NSDictionary class]);
    if (!activation || [activation[@"announced"] boolValue]) return;
    [self.host mutateUserState:^BOOL(NSMutableDictionary *state) {
        NSMutableDictionary *record = [KAJSONValue(state[@"last_activation"], [NSDictionary class]) mutableCopy];
        if (!record) return NO;
        record[@"announced"] = @YES;
        state[@"last_activation"] = record;
        return YES;
    }];
}

- (NSString *)unannouncedInstallFailure {
    NSDictionary *userState = self.host.userState;
    NSDictionary *announcedScopes = KAJSONValue(userState[@"announced"], [NSDictionary class]);
    NSArray *announced = KAJSONValue(announcedScopes[kAnnouncedInstallFailed], [NSArray class]) ?: @[];
    NSDictionary *notice = KAJSONValue(userState[@"pending_notice"], [NSDictionary class]);
    if ([notice[@"kind"] isEqual:@"rollback"]) {
        NSString *key = [@"rollback:" stringByAppendingString:KAJSONValue(notice[@"at"], [NSString class]) ?: @"?"];
        if (![announced containsObject:key]) return key;
    }
    NSString *requested = KAJSONValue(userState[@"relaunch_requested_at"], [NSString class]);
    NSISO8601DateFormatter *formatter = [NSISO8601DateFormatter new];
    NSDate *requestedAt = requested ? [formatter dateFromString:requested] : nil;
    if (!requestedAt || -requestedAt.timeIntervalSinceNow > kRelaunchNoticeWindow || requestedAt.timeIntervalSinceNow > 60) return nil;
    NSString *key = [@"relaunch:" stringByAppendingString:requested];
    if ([announced containsObject:key]) return nil;
    NSDictionary *activation = KAJSONValue(userState[@"last_activation"], [NSDictionary class]);
    NSString *activatedText = KAJSONValue(activation[@"at"], [NSString class]);
    NSDate *activatedAt = activatedText ? [formatter dateFromString:activatedText] : nil;
    if (activatedAt && [activatedAt compare:requestedAt] != NSOrderedAscending) return nil;
    return key;
}

- (void)announceAfterLaunch {
    if (self.phase != KAPhaseIdle) return;
    NSString *failure = [self unannouncedInstallFailure];
    if (failure) {
        [self.host mutateUserState:^BOOL(NSMutableDictionary *state) {
            NSMutableDictionary *announced = [KAJSONValue(state[@"announced"], [NSDictionary class]) mutableCopy] ?: [NSMutableDictionary dictionary];
            NSMutableArray *list = [KAJSONValue(announced[kAnnouncedInstallFailed], [NSArray class]) mutableCopy] ?: [NSMutableArray array];
            [list addObject:failure];
            if (list.count > kAnnouncedInstallFailedLimit) [list removeObjectsInRange:NSMakeRange(0, list.count - kAnnouncedInstallFailedLimit)];
            announced[kAnnouncedInstallFailed] = list;
            state[@"announced"] = announced;
            NSDictionary *notice = KAJSONValue(state[@"pending_notice"], [NSDictionary class]);
            NSString *noticeKey = [notice[@"kind"] isEqual:@"rollback"] ? [@"rollback:" stringByAppendingString:KAJSONValue(notice[@"at"], [NSString class]) ?: @"?"] : nil;
            if ([noticeKey isEqualToString:failure]) [state removeObjectForKey:@"pending_notice"];
            return YES;
        }];
        // A launch-time updater:didAbortWithError: (4005) shows nothing in Arc
        // 1.174.3, and no stock trace shows which callback raises Arc's
        // install-failed toast, so the failed update is only logged.
        KALog(@"update ui: install failure %@ not shown (Arc has no verified launch-time notice)", failure);
    }
    if (self.host.isStoreOwner && self.host.helperBusy) {
        [self startFollowing];
        return;
    }
    NSDictionary *staged = [self stagedRelease];
    if (staged) [self offerStagedRelease:staged announceFound:YES];
}

- (void)checkForUpdates {
    KALog(@"update ui: S checkForUpdates");
    if (self.onScreen) {
        [self driver:@"showUpdateInFocus"];
        return;
    }
    if (self.phase != KAPhaseIdle) {
        KALog(@"update ui: manual check ignored while %ld", (long)self.phase);
        return;
    }
    NSError *refusal = nil;
    if (![self mayPerformCheck:kCheckUserInitiated error:&refusal]) {
        NSError *error = refusal ?: KASparkleError(kSUInstallationError, KASparkleText(kRetrievingText), nil);
        [self presentError:error];
        return;
    }
    [self askDelegateForFeedAndComparator];
    NSDictionary *staged = [self stagedRelease];
    if (staged) {
        self.releaseInfo = staged;
        self.item = [self itemFor:staged];
        self.stagedItem = self.item;
        [self delegateCall:@"updater:didFindValidUpdate:", self.item, nil];
        [self showStagedUpdateUserInitiated:YES];
        return;
    }
    self.phase = KAPhaseManualChecking;
    [self driver:@"showUserInitiatedUpdateCheckWithCancellation:" object:[self onceBlock:@"check cancellation" body:^{
        [self cancelManualCheck];
    }]];
    if (!self.host.isStoreOwner) {
        __weak KAUpdateSession *weakSelf = self;
        [self.host after:0 perform:^{
            KAUpdateSession *session = weakSelf;
            [session guarded:@"not owner" perform:^{
                if (session.phase != KAPhaseManualChecking) return;
                [session driver:@"dismissUserInitiatedUpdateCheck"];
                [session presentError:KACheckPhaseError(@"not_owner", nil)];
            }];
        }];
        return;
    }
    NSMutableArray *command = [[self.host checkCommandForKind:@"manual"] mutableCopy];
    [command addObjectsFromArray:@[ @"--no-stage", @"--events" ]];
    [self startRun:KARunManualCheck command:command userInitiated:YES];
}

- (void)checkForUpdatesInBackground {
    KALog(@"update ui: S checkForUpdatesInBackground");
    [self runAutomaticCheck:NO];
}

- (void)checkForUpdateInformation {
    KALog(@"update ui: S checkForUpdateInformation");
    [self runAutomaticCheck:YES];
}

- (void)resetUpdateCycle {
    [self scheduleAutomaticCheckAfter:[self delayUntilNextCheck]];
}

- (id)preference:(NSString *)key {
    id value = [self.host.defaults objectForKey:key];
    return value ?: self.host.hostInfo[key];
}

- (BOOL)automaticallyChecksForUpdates {
    id value = [self preference:@"SUEnableAutomaticChecks"];
    return [value respondsToSelector:@selector(boolValue)] ? [value boolValue] : NO;
}

- (void)setAutomaticallyChecksForUpdates:(BOOL)value {
    [self.host.defaults setBool:value forKey:@"SUEnableAutomaticChecks"];
    [self resetUpdateCycle];
}

- (BOOL)automaticallyDownloadsUpdates {
    if (!self.allowsAutomaticUpdates) return NO;
    id value = [self preference:@"SUAutomaticallyUpdate"];
    return [value respondsToSelector:@selector(boolValue)] ? [value boolValue] : NO;
}

- (void)setAutomaticallyDownloadsUpdates:(BOOL)value {
    [self.host.defaults setBool:value forKey:@"SUAutomaticallyUpdate"];
}

- (BOOL)allowsAutomaticUpdates {
    return self.host.isStoreOwner;
}

- (NSTimeInterval)updateCheckInterval {
    id value = [self preference:@"SUScheduledCheckInterval"];
    NSTimeInterval interval = [value respondsToSelector:@selector(doubleValue)] ? [value doubleValue] : 24 * 60 * 60;
    return MAX(interval, kMinimumCheckInterval);
}

- (void)setUpdateCheckInterval:(NSTimeInterval)value {
    [self.host.defaults setDouble:value forKey:@"SUScheduledCheckInterval"];
    [self resetUpdateCycle];
}

- (NSURL *)feedURL {
    id delegate = self.delegate;
    SEL feed = NSSelectorFromString(@"feedURLStringForUpdater:");
    NSString *string = [delegate respondsToSelector:feed] ? ((id(*)(id, SEL, id))objc_msgSend)(delegate, feed, self.updater) : nil;
    if (![string isKindOfClass:[NSString class]]) string = self.host.hostInfo[@"SUFeedURL"];
    return [string isKindOfClass:[NSString class]] ? [NSURL URLWithString:string] : nil;
}

- (NSTimeInterval)delayUntilNextCheck {
    NSDate *last = self.publishedLastCheck;
    if (!last) return kOverdueCheckDelay;
    NSTimeInterval remaining = [last timeIntervalSinceNow] + self.updateCheckInterval;
    return remaining > kOverdueCheckDelay ? remaining : kOverdueCheckDelay;
}

// The helper answers every check with busy while an activation is in
// probation (until the commit about 45 s after launch) or rolling back.
- (BOOL)lifecycleBusy {
    NSString *phase = KAJSONValue([self storeState][@"phase"], [NSString class]);
    return [phase isEqualToString:@"activating"] || [phase isEqualToString:@"probation"] || [phase isEqualToString:@"rolling_back"];
}

- (void)scheduleAutomaticCheckAfter:(NSTimeInterval)delay {
    NSUInteger token = ++self.scheduleToken;
    __weak KAUpdateSession *weakSelf = self;
    [self.host after:delay perform:^{
        KAUpdateSession *session = weakSelf;
        if (!session || token != session.scheduleToken) return;
        [session guarded:@"scheduled check" perform:^{
            if (!session.automaticallyChecksForUpdates || !session.host.isStoreOwner) {
                [session scheduleAutomaticCheckAfter:session.updateCheckInterval];
                return;
            }
            if (session.phase != KAPhaseIdle) {
                [session scheduleAutomaticCheckAfter:kRetryWhileBusyDelay];
                return;
            }
            if (session.lifecycleBusy) {
                [session scheduleAutomaticCheckAfter:kFollowPollInterval];
                return;
            }
            [session runAutomaticCheck:NO];
        }];
    }];
}

- (void)runAutomaticCheck:(BOOL)informationOnly {
    if (self.phase != KAPhaseIdle || !self.host.isStoreOwner) return;
    NSError *refusal = nil;
    NSInteger kind = informationOnly ? kCheckInformation : kCheckInBackground;
    if (![self mayPerformCheck:kind error:&refusal]) {
        if (refusal) [self delegateCall:@"updater:didAbortWithError:", refusal, nil];
        [self scheduleAutomaticCheckAfter:self.updateCheckInterval];
        return;
    }
    [self askDelegateForFeedAndComparator];
    BOOL noStage = informationOnly || !self.automaticallyDownloadsUpdates;
    NSMutableArray *command = [[self.host checkCommandForKind:@"automatic"] mutableCopy];
    if (noStage) [command addObject:@"--no-stage"];
    [command addObject:@"--events"];
    self.phase = KAPhaseAutomatic;
    [self startRun:informationOnly ? KARunInformation : KARunAutomatic command:command userInitiated:NO];
}

- (void)startRun:(KARunKind)kind command:(NSArray *)command userInitiated:(BOOL)userInitiated {
    NSUInteger token = ++self.runToken;
    self.runKind = kind;
    self.runUserInitiated = userInitiated;
    self.runStages = ![command containsObject:@"--no-stage"];
    self.announcedFound = NO;
    self.expectedLengthSent = NO;
    self.receivedBytes = 0;
    self.preparingSent = NO;
    self.stagedInRun = NO;
    if (kind != KARunManualDownload) self.releaseInfo = nil;
    __block BOOL resultSeen = NO;
    __weak KAUpdateSession *weakSelf = self;
    self.run = [self.host runHelper:command onEvent:^(NSDictionary *event) {
        KAUpdateSession *session = weakSelf;
        if (!session || token != session.runToken) return;
        if ([event[@"event"] isEqual:@"result"]) resultSeen = YES;
        [session guarded:@"helper event" perform:^{
            [session handleEvent:event];
        }];
    } onExit:^(int status) {
        KAUpdateSession *session = weakSelf;
        if (!session || token != session.runToken || resultSeen) return;
        KALog(@"update ui: helper exited (%d) without a result", status);
        [session guarded:@"helper exit" perform:^{
            [session handleEvent:@{ @"event" : @"result", @"outcome" : @"error", @"reason" : @"error", @"message" : @"helper exited without a result" }];
        }];
    }];
    if (!self.run) {
        resultSeen = YES;
        __weak KAUpdateSession *weakSelf2 = self;
        [self.host after:0 perform:^{
            KAUpdateSession *session = weakSelf2;
            if (!session || token != session.runToken) return;
            [session guarded:@"helper spawn" perform:^{
                [session handleEvent:@{ @"event" : @"result", @"outcome" : @"error", @"reason" : @"error", @"message" : @"helper did not start" }];
            }];
        }];
    }
}

- (void)endRun {
    self.runToken++;
    self.run = nil;
    [self refreshLastCheckDate];
}

- (void)handleEvent:(NSDictionary *)event {
    NSString *name = KAJSONValue(event[@"event"], [NSString class]);
    if ([name isEqualToString:@"update_found"]) {
        NSDictionary *release = KAUpdateReleaseFromEvent(event);
        if (release) [self updateFound:release];
    } else if ([name isEqualToString:@"download_started"]) {
        [self downloadStarted:[KAJSONValue(event[@"total_bytes"], [NSNumber class]) unsignedLongLongValue]
                      resumed:[KAJSONValue(event[@"resumed_bytes"], [NSNumber class]) unsignedLongLongValue]];
    } else if ([name isEqualToString:@"download_progress"]) {
        [self downloadProgress:[KAJSONValue(event[@"received_bytes"], [NSNumber class]) unsignedLongLongValue]];
    } else if ([name isEqualToString:@"download_complete"]) {
        [self deliverPreparingStart];
    } else if ([name isEqualToString:@"verify_progress"]) {
        NSNumber *fraction = KAJSONValue(event[@"fraction"], [NSNumber class]);
        if (fraction && self.runKind == KARunManualDownload) {
            [self deliverPreparingStart];
            double value = MIN(MAX(fraction.doubleValue, 0.0), 1.0);
            ((void (*)(id, SEL, double))objc_msgSend)(self.userDriver, NSSelectorFromString(@"showExtractionReceivedProgress:"), value);
        }
    } else if ([name isEqualToString:@"staged"]) {
        self.stagedInRun = YES;
    } else if ([name isEqualToString:@"result"]) {
        NSString *outcome = KAJSONValue(event[@"outcome"], [NSString class]) ?: @"error";
        NSString *reason = KAJSONValue(event[@"reason"], [NSString class]) ?: @"";
        NSString *message = KAJSONValue(event[@"message"], [NSString class]) ?: @"";
        KALog(@"update ui: helper result %@ %@", outcome, reason);
        [self endRun];
        switch (self.runKind) {
            case KARunManualCheck: [self manualCheckResult:outcome reason:reason message:message]; break;
            case KARunManualDownload: [self manualDownloadResult:outcome reason:reason]; break;
            case KARunAutomatic:
            case KARunInformation: [self automaticResult:outcome reason:reason message:message]; break;
        }
    }
}

- (void)updateFound:(NSDictionary *)release {
    if (self.runKind == KARunManualDownload && self.releaseInfo) return;
    self.releaseInfo = release;
    if (self.runKind == KARunAutomatic && self.runStages && !self.announcedFound) {
        self.item = [self itemFor:release];
        self.announcedFound = YES;
        [self delegateCall:@"updater:didFindValidUpdate:", self.item, nil];
        [self delegateCall:@"updater:willDownloadUpdate:withRequest:", self.item, [self downloadRequest], nil];
    }
}

- (void)downloadStarted:(unsigned long long)total resumed:(unsigned long long)resumed {
    if (self.runKind != KARunManualDownload || self.expectedLengthSent) return;
    self.expectedLengthSent = YES;
    KALog(@"update ui: UD showDownloadDidReceiveExpectedContentLength: %llu", total);
    [self driverLength:@"showDownloadDidReceiveExpectedContentLength:" value:total];
    if (resumed > 0) {
        self.receivedBytes = resumed;
        [self driverLength:@"showDownloadDidReceiveDataOfLength:" value:resumed];
    }
}

- (void)downloadProgress:(unsigned long long)received {
    if (self.runKind != KARunManualDownload || self.preparingSent) return;
    if (!self.expectedLengthSent) [self downloadStarted:[self.releaseInfo[@"download_bytes"] unsignedLongLongValue] resumed:0];
    if (received <= self.receivedBytes) return;
    unsigned long long delta = received - self.receivedBytes;
    self.receivedBytes = received;
    [self driverLength:@"showDownloadDidReceiveDataOfLength:" value:delta];
}

- (void)deliverPreparingStart {
    if (self.preparingSent) return;
    if (self.runKind == KARunManualDownload) {
        self.preparingSent = YES;
        [self delegateCall:@"updater:didDownloadUpdate:", self.item, nil];
        [self delegateCall:@"updater:willExtractUpdate:", self.item, nil];
        [self driver:@"showDownloadDidStartExtractingUpdate"];
        [self delegateCall:@"updater:didExtractUpdate:", self.item, nil];
    } else if (self.runKind == KARunAutomatic && self.announcedFound) {
        self.preparingSent = YES;
        [self delegateCall:@"updater:didDownloadUpdate:", self.item, nil];
        [self delegateCall:@"updater:willExtractUpdate:", self.item, nil];
        [self delegateCall:@"updater:didExtractUpdate:", self.item, nil];
    }
}

- (void)cancelManualCheck {
    if (self.phase != KAPhaseManualChecking) return;
    [self.run cancel];
    [self endRun];
    [self driver:@"dismissUserInitiatedUpdateCheck"];
    self.phase = KAPhaseIdle;
    [self driver:@"dismissUpdateInstallation"];
}

- (void)manualCheckResult:(NSString *)outcome reason:(NSString *)reason message:(NSString *)message {
    if (self.phase != KAPhaseManualChecking) return;
    [self driver:@"dismissUserInitiatedUpdateCheck"];
    if ([outcome isEqualToString:@"available"] && self.releaseInfo) {
        self.item = [self itemFor:self.releaseInfo];
        [self delegateCall:@"updater:didFindValidUpdate:", self.item, nil];
        [self showUpdateFound:self.item stage:KAUpdateUserStageNotDownloaded userInitiated:YES];
    } else if ([outcome isEqualToString:@"staged"] && [self stagedRelease]) {
        self.releaseInfo = [self stagedRelease];
        self.item = [self itemFor:self.releaseInfo];
        self.stagedItem = self.item;
        [self delegateCall:@"updater:didFindValidUpdate:", self.item, nil];
        [self showStagedUpdateUserInitiated:YES];
    } else if ([outcome isEqualToString:@"no_update"] || [outcome isEqualToString:@"staged"] || [outcome isEqualToString:@"available"]) {
        if (KAReasonNeedsInstaller(reason)) {
            [self presentError:KACheckPhaseError(reason, message)];
        } else {
            [self presentNoUpdate:reason];
        }
    } else if ([reason isEqualToString:@"busy"]) {
        self.phase = KAPhaseIdle;
        [self driver:@"dismissUpdateInstallation"];
        [self startFollowing];
    } else if (![reason isEqualToString:@"cancelled"]) {
        [self presentError:KACheckPhaseError(reason, message)];
    } else {
        self.phase = KAPhaseIdle;
        [self driver:@"dismissUpdateInstallation"];
    }
}

- (void)showUpdateFound:(id)item stage:(KAUpdateUserStage)stage userInitiated:(BOOL)userInitiated {
    self.phase = stage == KAUpdateUserStageNotDownloaded ? KAPhaseManualFound : KAPhaseManualStagedFound;
    id state = KAUpdateMakeUserUpdateState(stage, userInitiated);
    KALog(@"update ui: UD showUpdateFoundWithAppcastItem:state:reply: stage %ld userInitiated %d", (long)stage, userInitiated);
    void (^reply)(NSInteger) = [self choiceBlock:@"update found reply" body:^(NSInteger choice) {
        if (choice == KAUpdateChoiceInstall) {
            if (stage == KAUpdateUserStageNotDownloaded) [self startManualDownload];
            else [self installWithDriverUI:YES];
        } else {
            self.phase = KAPhaseIdle;
            [self driver:@"dismissUpdateInstallation"];
        }
    }];
    ((void (*)(id, SEL, id, id, id))objc_msgSend)(self.userDriver, NSSelectorFromString(@"showUpdateFoundWithAppcastItem:state:reply:"), item, state, reply);
}

- (void)showStagedUpdateUserInitiated:(BOOL)userInitiated {
    [self showUpdateFound:self.stagedItem stage:KAUpdateUserStageInstalling userInitiated:userInitiated];
}

- (void)presentNoUpdate:(NSString *)reason {
    NSDictionary *installed = [self installedRelease];
    id latest = installed ? [self itemFor:installed] : nil;
    BOOL tooOld = [reason isEqualToString:@"macos_too_old"];
    NSMutableDictionary *info = [@{
        @"SUNoUpdateFoundReason" : @(tooOld ? kNoUpdateSystemIsTooOld : kNoUpdateOnLatestVersion),
        @"SPUNoUpdateUserInitiated" : @(self.runUserInitiated)
    } mutableCopy];
    if (latest) info[@"SULatestAppcastItemFound"] = latest;
    if (tooOld) {
        info[NSLocalizedRecoverySuggestionErrorKey] = KAOwnText(reason);
    } else if (installed) {
        NSString *format = KASparkleText(@"%1$@ %2$@ is currently the newest version available.");
        NSString *name = self.host.hostInfo[@"CFBundleName"] ?: @"Arc";
        info[NSLocalizedRecoverySuggestionErrorKey] = [NSString stringWithFormat:format, name, installed[@"id"]];
    }
    NSError *error = KASparkleError(kSUNoUpdateError, KASparkleText(@"You\u2019re up to date!"), info);
    [self didNotFindUpdate:error];
    self.phase = KAPhaseAcknowledging;
    KALog(@"update ui: UD showUpdateNotFoundWithError:acknowledgement: 1001");
    dispatch_block_t acknowledgement = [self onceBlock:@"no update acknowledgement" body:^{
        self.phase = KAPhaseIdle;
        [self driver:@"dismissUpdateInstallation"];
        [self delegateCall:@"updater:didAbortWithError:", error, nil];
    }];
    ((void (*)(id, SEL, id, id))objc_msgSend)(self.userDriver, NSSelectorFromString(@"showUpdateNotFoundWithError:acknowledgement:"), error, acknowledgement);
}

- (void)presentError:(NSError *)error {
    self.phase = KAPhaseAcknowledging;
    KALog(@"update ui: UD showUpdaterError:acknowledgement: %@ %ld", error.domain, (long)error.code);
    dispatch_block_t acknowledgement = [self onceBlock:@"error acknowledgement" body:^{
        self.phase = KAPhaseIdle;
        [self driver:@"dismissUpdateInstallation"];
        [self delegateCall:@"updater:didAbortWithError:", error, nil];
    }];
    ((void (*)(id, SEL, id, id))objc_msgSend)(self.userDriver, NSSelectorFromString(@"showUpdaterError:acknowledgement:"), error, acknowledgement);
}

- (void)startManualDownload {
    if (!self.item) [NSException raise:@"KAUpdateItem" format:@"download without an item"];
    self.phase = KAPhaseManualDownloading;
    [self delegateCall:@"updater:willDownloadUpdate:withRequest:", self.item, [self downloadRequest], nil];
    [self driver:@"showDownloadInitiatedWithCancellation:" object:[self onceBlock:@"download cancellation" body:^{
        [self cancelManualDownload];
    }]];
    NSMutableArray *command = [[self.host checkCommandForKind:@"manual"] mutableCopy];
    [command addObject:@"--events"];
    [self startRun:KARunManualDownload command:command userInitiated:self.runUserInitiated];
}

- (void)cancelManualDownload {
    if (self.phase != KAPhaseManualDownloading || self.preparingSent) return;
    [self.run cancel];
    [self endRun];
    [self delegateCall:@"userDidCancelDownload:", nil];
    self.phase = KAPhaseIdle;
    [self driver:@"dismissUpdateInstallation"];
}

- (void)manualDownloadResult:(NSString *)outcome reason:(NSString *)reason {
    if (self.phase != KAPhaseManualDownloading) return;
    NSDictionary *staged = [outcome isEqualToString:@"staged"] ? [self stagedRelease] : nil;
    if (staged) {
        [self deliverPreparingStart];
        self.stagedItem = self.item;
        self.phase = KAPhaseManualReady;
        KALog(@"update ui: UD showReadyToInstallAndRelaunch:");
        void (^reply)(NSInteger) = [self choiceBlock:@"ready to install reply" body:^(NSInteger choice) {
            if (choice == KAUpdateChoiceInstall) {
                [self installWithDriverUI:YES];
            } else {
                self.phase = KAPhaseIdle;
                [self driver:@"dismissUpdateInstallation"];
            }
        }];
        ((void (*)(id, SEL, id))objc_msgSend)(self.userDriver, NSSelectorFromString(@"showReadyToInstallAndRelaunch:"), reply);
        return;
    }
    if ([reason isEqualToString:@"cancelled"]) {
        self.phase = KAPhaseIdle;
        [self driver:@"dismissUpdateInstallation"];
        return;
    }
    if ([reason isEqualToString:@"busy"]) {
        self.phase = KAPhaseIdle;
        [self driver:@"dismissUpdateInstallation"];
        [self startFollowing];
        return;
    }
    NSString *effective = reason.length && ![outcome isEqualToString:@"staged"] ? reason : @"download_failed";
    if ([effective isEqualToString:@"verification_failed"]) {
        [self deliverPreparingStart];
    } else if (KAReasonIsDownloadFailure(effective) && !self.preparingSent) {
        [self delegateCall:@"updater:failedToDownloadUpdate:error:", self.item, KAUnderlyingDownloadError(effective), nil];
    }
    [self presentError:KADownloadPhaseError(effective)];
}

- (void)automaticResult:(NSString *)outcome reason:(NSString *)reason message:(NSString *)message {
    if (self.phase != KAPhaseAutomatic) return;
    BOOL information = self.runKind == KARunInformation;
    NSDictionary *staged = [self stagedRelease];
    self.holdsStagedUpdate = self.holdsStagedUpdate ? staged != nil : [outcome isEqualToString:@"staged"] && staged;
    self.phase = KAPhaseIdle;
    [self scheduleAutomaticCheckAfter:self.updateCheckInterval];
    if ([outcome isEqualToString:@"staged"]) {
        if (!staged) return;
        if (self.stagedInRun || !self.immediateBlockOffered) [self offerStagedRelease:staged announceFound:!self.announcedFound];
        return;
    }
    if ([outcome isEqualToString:@"available"] && self.releaseInfo) {
        self.item = [self itemFor:self.releaseInfo];
        [self delegateCall:@"updater:didFindValidUpdate:", self.item, nil];
        if (!information) [self showUpdateFound:self.item stage:KAUpdateUserStageNotDownloaded userInitiated:NO];
        return;
    }
    if ([outcome isEqualToString:@"no_update"]) {
        NSDictionary *installed = [self installedRelease];
        id latest = installed ? [self itemFor:installed] : nil;
        NSMutableDictionary *info = [@{
            @"SUNoUpdateFoundReason" : @([reason isEqualToString:@"macos_too_old"] ? kNoUpdateSystemIsTooOld : kNoUpdateOnLatestVersion),
            @"SPUNoUpdateUserInitiated" : @NO
        } mutableCopy];
        if (latest) info[@"SULatestAppcastItemFound"] = latest;
        NSError *error = KASparkleError(kSUNoUpdateError, KASparkleText(@"You\u2019re up to date!"), info);
        [self didNotFindUpdate:error];
        [self delegateCall:@"updater:didAbortWithError:", error, nil];
        return;
    }
    if ([reason isEqualToString:@"cancelled"]) return;
    if ([reason isEqualToString:@"busy"]) {
        if (self.lifecycleBusy) [self scheduleAutomaticCheckAfter:kFollowPollInterval];
        else [self startFollowing];
        return;
    }
    if (self.announcedFound) {
        if ([reason isEqualToString:@"verification_failed"]) {
            [self deliverPreparingStart];
        } else if (KAReasonIsDownloadFailure(reason) && !self.preparingSent) {
            [self delegateCall:@"updater:failedToDownloadUpdate:error:", self.item, KAUnderlyingDownloadError(reason), nil];
        }
        [self delegateCall:@"updater:didAbortWithError:", KADownloadPhaseError(reason), nil];
    } else {
        [self delegateCall:@"updater:didAbortWithError:", KACheckPhaseError(reason, message), nil];
    }
}

- (void)offerStagedRelease:(NSDictionary *)staged announceFound:(BOOL)announceFound {
    self.releaseInfo = staged;
    self.stagedItem = [self itemFor:staged];
    self.item = self.stagedItem;
    if (announceFound) [self delegateCall:@"updater:didFindValidUpdate:", self.stagedItem, nil];
    else [self deliverPreparingStart];
    self.immediateBlockOffered = YES;
    [self offerImmediateInstall:self.stagedItem];
    self.holdsStagedUpdate = YES;
}

- (void)startFollowing {
    self.followToken++;
    self.phase = KAPhaseFollowing;
    KALog(@"update ui: following an update helper this process did not start");
    [self scheduleFollowPoll:self.followToken];
}

- (void)scheduleFollowPoll:(NSUInteger)token {
    __weak KAUpdateSession *weakSelf = self;
    [self.host after:kFollowPollInterval perform:^{
        KAUpdateSession *session = weakSelf;
        if (!session || token != session.followToken || session.phase != KAPhaseFollowing) return;
        [session guarded:@"follow" perform:^{
            [session followPoll:token];
        }];
    }];
}

- (void)followPoll:(NSUInteger)token {
    if (self.host.helperBusy) {
        [self scheduleFollowPoll:token];
        return;
    }
    NSDictionary *staged = [self stagedRelease];
    self.holdsStagedUpdate = staged != nil;
    self.phase = KAPhaseIdle;
    [self refreshLastCheckDate];
    if (staged) [self offerStagedRelease:staged announceFound:YES];
    [self scheduleAutomaticCheckAfter:[self delayUntilNextCheck]];
}

- (void)installWithDriverUI:(BOOL)driverUI {
    if (self.phase == KAPhaseInstalling) {
        [self requestTermination];
        return;
    }
    id item = self.stagedItem ?: self.item;
    if (!item) {
        NSDictionary *staged = [self stagedRelease];
        item = staged ? [self itemFor:staged] : nil;
    }
    if (!item) [NSException raise:@"KAUpdateItem" format:@"install without an item"];
    self.phase = KAPhaseInstalling;
    [self delegateCall:@"updater:willInstallUpdate:", item, nil];
    [self delegateCall:@"updaterWillRelaunchApplication:", nil];
    if (driverUI) {
        KALog(@"update ui: UD showInstallingUpdateWithApplicationTerminated:retryTerminatingApplication: NO");
        __weak KAUpdateSession *weakSelf = self;
        void (^retry)(void) = ^{
            dispatch_async(dispatch_get_main_queue(), ^{
                KAUpdateSession *session = weakSelf;
                KALog(@"update ui: R retryTerminatingApplication");
                [session guarded:@"retryTerminatingApplication" perform:^{
                    [session requestTermination];
                }];
            });
        };
        ((void (*)(id, SEL, BOOL, id))objc_msgSend)(self.userDriver, NSSelectorFromString(@"showInstallingUpdateWithApplicationTerminated:retryTerminatingApplication:"), NO, retry);
    }
    [self requestTerminationAfter:driverUI ? kQuitDelayAfterInstallingUI : kQuitDelayAfterImmediateBlock];
}

- (void)requestTermination {
    [self requestTerminationAfter:0];
}

- (void)requestTerminationAfter:(NSTimeInterval)delay {
    if (![self.host spawnRelaunchWaiter]) {
        KALog(@"update ui: relaunch waiter did not start; Arc stays open and the update installs at the next launch");
        return;
    }
    __weak KAUpdateSession *weakSelf = self;
    [self.host after:delay perform:^{
        KAUpdateSession *session = weakSelf;
        [session guarded:@"quit request" perform:^{
            KALog(@"update ui: asking Arc to quit with a quit event");
            [session.host requestQuit];
        }];
    }];
}

@end

static char kSessionKey;
static Class gStandInClass;
static NSMutableSet *gTrappedSelectors;
static NSSet *gImplementedSelectors;

KAUpdateSession *KAUpdateSessionForUpdater(id updater) {
    return updater ? objc_getAssociatedObject(updater, &kSessionKey) : nil;
}

NSArray<NSString *> *KAUpdateTrappedSelectors(void) {
    @synchronized(gTrappedSelectors) {
        return [[gTrappedSelectors allObjects] sortedArrayUsingSelector:@selector(compare:)];
    }
}

static void KATrapForwardInvocation(__unsafe_unretained id self, SEL _cmd, NSInvocation *invocation) {
    NSString *name = NSStringFromSelector(invocation.selector);
    BOOL first = NO;
    @synchronized(gTrappedSelectors) {
        if (![gTrappedSelectors containsObject:name]) {
            [gTrappedSelectors addObject:name];
            first = YES;
        }
    }
    if (first) KALog(@"update ui: trapped -[SPUUpdater %@]", name);
    NSUInteger length = invocation.methodSignature.methodReturnLength;
    if (length) {
        void *zero = calloc(1, length);
        [invocation setReturnValue:zero];
        free(zero);
    }
}

static NSDictionary *KAStandInImplementations(void) {
    return @{
        @"startUpdater:" : ^BOOL(id self, NSError **error) {
            KAUpdateSession *session = KAUpdateSessionForUpdater(self);
            __block BOOL result = YES;
            [session guarded:@"startUpdater:" perform:^{
                result = [session startUpdater];
            }];
            return result;
        },
        @"checkForUpdates" : ^(id self) {
            KAUpdateSession *session = KAUpdateSessionForUpdater(self);
            [session guarded:@"checkForUpdates" perform:^{
                [session checkForUpdates];
            }];
        },
        @"checkForUpdatesInBackground" : ^(id self) {
            KAUpdateSession *session = KAUpdateSessionForUpdater(self);
            [session guarded:@"checkForUpdatesInBackground" perform:^{
                [session checkForUpdatesInBackground];
            }];
        },
        @"checkForUpdateInformation" : ^(id self) {
            KAUpdateSession *session = KAUpdateSessionForUpdater(self);
            [session guarded:@"checkForUpdateInformation" perform:^{
                [session checkForUpdateInformation];
            }];
        },
        @"canCheckForUpdates" : ^BOOL(id self) {
            KAUpdateSession *session = KAUpdateSessionForUpdater(self);
            return session ? session.canCheckForUpdates : YES;
        },
        @"sessionInProgress" : ^BOOL(id self) {
            return KAUpdateSessionForUpdater(self).sessionInProgress;
        },
        @"lastUpdateCheckDate" : ^id(id self) {
            return KAUpdateSessionForUpdater(self).lastUpdateCheckDate;
        },
        @"httpHeaders" : ^id(id self) {
            return KAUpdateSessionForUpdater(self).httpHeaders;
        },
        @"setHttpHeaders:" : ^(id self, NSDictionary *headers) {
            KAUpdateSessionForUpdater(self).httpHeaders = [headers isKindOfClass:[NSDictionary class]] ? headers : nil;
        },
        @"automaticallyChecksForUpdates" : ^BOOL(id self) {
            return [KAUpdateSessionForUpdater(self) automaticallyChecksForUpdates];
        },
        @"setAutomaticallyChecksForUpdates:" : ^(id self, BOOL value) {
            KAUpdateSession *session = KAUpdateSessionForUpdater(self);
            [session guarded:@"setAutomaticallyChecksForUpdates:" perform:^{
                [session setAutomaticallyChecksForUpdates:value];
            }];
        },
        @"automaticallyDownloadsUpdates" : ^BOOL(id self) {
            return [KAUpdateSessionForUpdater(self) automaticallyDownloadsUpdates];
        },
        @"setAutomaticallyDownloadsUpdates:" : ^(id self, BOOL value) {
            [KAUpdateSessionForUpdater(self) setAutomaticallyDownloadsUpdates:value];
        },
        @"allowsAutomaticUpdates" : ^BOOL(id self) {
            return [KAUpdateSessionForUpdater(self) allowsAutomaticUpdates];
        },
        @"updateCheckInterval" : ^double(id self) {
            KAUpdateSession *session = KAUpdateSessionForUpdater(self);
            return session ? [session updateCheckInterval] : 0;
        },
        @"setUpdateCheckInterval:" : ^(id self, double value) {
            KAUpdateSession *session = KAUpdateSessionForUpdater(self);
            [session guarded:@"setUpdateCheckInterval:" perform:^{
                [session setUpdateCheckInterval:value];
            }];
        },
        @"feedURL" : ^id(id self) {
            KAUpdateSession *session = KAUpdateSessionForUpdater(self);
            __block NSURL *url = nil;
            [session guarded:@"feedURL" perform:^{
                url = [session feedURL];
            }];
            return url;
        },
        @"setFeedURL:" : ^(id self, NSURL *url) {
        },
        @"clearFeedURLFromUserDefaults" : ^id(id self) {
            return nil;
        },
        @"resetUpdateCycle" : ^(id self) {
            KAUpdateSession *session = KAUpdateSessionForUpdater(self);
            [session guarded:@"resetUpdateCycle" perform:^{
                [session resetUpdateCycle];
            }];
        },
        @"resetUpdateCycleAfterShortDelay" : ^(id self) {
            KAUpdateSession *session = KAUpdateSessionForUpdater(self);
            [session guarded:@"resetUpdateCycleAfterShortDelay" perform:^{
                [session resetUpdateCycle];
            }];
        },
        @"sendsSystemProfile" : ^BOOL(id self) {
            return NO;
        },
        @"setSendsSystemProfile:" : ^(id self, BOOL value) {
        },
        @"systemProfileArray" : ^id(id self) {
            return @[];
        },
    };
}

static BOOL KAPassesThrough(NSString *name) {
    static NSSet *names;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        names = [NSSet setWithArray:@[ @"hostBundle", @"sparkleBundle", @"userAgentString", @"setUserAgentString:", @"description", @"dealloc" ]];
    });
    return [names containsObject:name] || [name hasPrefix:@"init"] || [name hasPrefix:@"."];
}

Class KAUpdateStandInClass(void) {
    if (gStandInClass) return gStandInClass;
    Class base = objc_getClass("SPUUpdater");
    if (!base) return nil;
    Class existing = objc_getClass(KAUpdateUpdaterClassName.UTF8String);
    if (existing) return gStandInClass = existing;
    Class subclass = objc_allocateClassPair(base, KAUpdateUpdaterClassName.UTF8String, 0);
    if (!subclass) return nil;
    gTrappedSelectors = [NSMutableSet set];
    NSDictionary *implementations = KAStandInImplementations();
    NSMutableSet *implemented = [NSMutableSet set];
    for (NSString *name in implementations) {
        SEL selector = NSSelectorFromString(name);
        Method method = class_getInstanceMethod(base, selector);
        if (!method) continue;
        class_addMethod(subclass, selector, imp_implementationWithBlock(implementations[name]), method_getTypeEncoding(method));
        [implemented addObject:name];
    }
    unsigned count = 0;
    NSUInteger trapped = 0;
    for (Class cls = base; cls && cls != [NSObject class]; cls = class_getSuperclass(cls)) {
        Method *methods = class_copyMethodList(cls, &count);
        for (unsigned i = 0; i < count; i++) {
            SEL selector = method_getName(methods[i]);
            NSString *name = NSStringFromSelector(selector);
            if (KAPassesThrough(name) || [implemented containsObject:name]) continue;
            const char *types = method_getTypeEncoding(methods[i]);
            IMP forward = _objc_msgForward;
#if defined(__x86_64__)
            if (types && types[0] == '{') forward = (IMP)_objc_msgForward_stret;
#endif
            if (class_addMethod(subclass, selector, forward, types)) trapped++;
        }
        free(methods);
    }
    class_addMethod(subclass, @selector(forwardInvocation:), (IMP)KATrapForwardInvocation, "v@:@");
    objc_registerClassPair(subclass);
    gImplementedSelectors = implemented;
    KALog(@"update ui: %@ registered (%lu implemented, %lu trapped)", KAUpdateUpdaterClassName, (unsigned long)implemented.count, (unsigned long)trapped);
    return gStandInClass = subclass;
}

static NSArray *KARequiredDelegateSelectors(void) {
    return @[
        @"updater:mayPerformUpdateCheck:error:", @"updater:didFindValidUpdate:", @"updaterDidNotFindUpdate:", @"updater:willDownloadUpdate:withRequest:",
        @"userDidCancelDownload:", @"updater:didDownloadUpdate:", @"updater:willExtractUpdate:", @"updater:didExtractUpdate:",
        @"updater:failedToDownloadUpdate:error:", @"updater:willInstallUpdate:", @"updaterWillRelaunchApplication:", @"updater:didAbortWithError:",
        @"versionComparatorForUpdater:", @"updater:willInstallUpdateOnQuit:immediateInstallationBlock:"
    ];
}

static NSArray *KARequiredDriverSelectors(void) {
    return @[
        @"showUserInitiatedUpdateCheckWithCancellation:", @"dismissUserInitiatedUpdateCheck", @"showUpdateInFocus",
        @"showUpdateFoundWithAppcastItem:state:reply:", @"showUpdateNotFoundWithError:acknowledgement:", @"showUpdaterError:acknowledgement:",
        @"showDownloadInitiatedWithCancellation:", @"showDownloadDidReceiveExpectedContentLength:", @"showDownloadDidReceiveDataOfLength:",
        @"showDownloadDidStartExtractingUpdate", @"showExtractionReceivedProgress:", @"showReadyToInstallAndRelaunch:",
        @"showInstallingUpdateWithApplicationTerminated:retryTerminatingApplication:", @"dismissUpdateInstallation"
    ];
}

BOOL KAUpdateSparkleClassesUsable(NSString **reason) {
    for (NSString *name in @[ @"SPUUpdater", @"SUAppcast", @"SUAppcastItem", @"SPUUserUpdateState", @"SPUAppcastItemStateResolver", @"SUStandardVersionComparator" ]) {
        if (!NSClassFromString(name)) {
            if (reason) *reason = [@"missing class " stringByAppendingString:name];
            return NO;
        }
    }
    Class updater = objc_getClass("SPUUpdater");
    for (NSString *name in @[ @"initWithHostBundle:applicationBundle:userDriver:delegate:", @"startUpdater:", @"checkForUpdates", @"canCheckForUpdates" ]) {
        if (![updater instancesRespondToSelector:NSSelectorFromString(name)]) {
            if (reason) *reason = [@"SPUUpdater lacks " stringByAppendingString:name];
            return NO;
        }
    }
    NSDictionary *sample = @{
        @"id" : @"2026.1.1",
        @"build" : @100001,
        @"critical" : @YES,
        @"notes_html" : @"<p>Self-test</p>",
        @"download_bytes" : @42,
        @"first_asset_url" : @"https://github.com/AdamEXu/arc-alive/releases/download/self-test/a.zip"
    };
    NSString *how = nil;
    id item = KAUpdateMakeAppcastItem(sample, nil, @"91540", &how);
    BOOL itemOK = item && [[item valueForKey:@"title"] isEqual:@"Arc Alive 2026.1.1"] && [[item valueForKey:@"versionString"] isEqual:@"100001"] &&
                  [[item valueForKey:@"displayVersionString"] isEqual:@"2026.1.1"] && [[item valueForKey:@"itemDescription"] isEqual:@"<p>Self-test</p>"] &&
                  [item respondsToSelector:@selector(isCriticalUpdate)] && ((BOOL(*)(id, SEL))objc_msgSend)(item, @selector(isCriticalUpdate));
    if (!itemOK) {
        if (reason) *reason = [NSString stringWithFormat:@"sample appcast item unusable (%@)", how ?: @"no constructor"];
        return NO;
    }
    id state = KAUpdateMakeUserUpdateState(KAUpdateUserStageInstalling, YES);
    if (!state || [[state valueForKey:@"stage"] integerValue] != KAUpdateUserStageInstalling || ![[state valueForKey:@"userInitiated"] boolValue]) {
        if (reason) *reason = @"sample update state unusable";
        return NO;
    }
    return YES;
}

BOOL KAUpdateArcObjectsUsable(id delegate, id userDriver, NSString **reason) {
    for (NSString *name in KARequiredDelegateSelectors()) {
        if (![delegate respondsToSelector:NSSelectorFromString(name)]) {
            if (reason) *reason = [NSString stringWithFormat:@"%@ lacks %@", NSStringFromClass([delegate class]), name];
            return NO;
        }
    }
    for (NSString *name in KARequiredDriverSelectors()) {
        if (![userDriver respondsToSelector:NSSelectorFromString(name)]) {
            if (reason) *reason = [NSString stringWithFormat:@"%@ lacks %@", NSStringFromClass([userDriver class]), name];
            return NO;
        }
    }
    return YES;
}

BOOL KAUpdateInstallStandIn(id<KAUpdateHost> (^hostFactory)(void), void (^fallback)(NSString *reason)) {
    Class base = objc_getClass("SPUUpdater");
    Class subclass = KAUpdateStandInClass();
    SEL initSelector = NSSelectorFromString(@"initWithHostBundle:applicationBundle:userDriver:delegate:");
    Method method = base ? class_getInstanceMethod(base, initSelector) : NULL;
    if (!subclass || !method) {
        fallback(@"stand-in class or initializer unavailable");
        return NO;
    }
    __block IMP original = method_getImplementation(method);
    IMP replacement = imp_implementationWithBlock(^id(id self, id hostBundle, id applicationBundle, id userDriver, id delegate) {
        id updater = ((id(*)(id, SEL, id, id, id, id))original)(self, initSelector, hostBundle, applicationBundle, userDriver, delegate);
        if (!updater || object_getClass(updater) != base) return updater;
        @try {
            NSString *reason = nil;
            if (!KAUpdateArcObjectsUsable(delegate, userDriver, &reason)) {
                KALog(@"update ui: self-test failed at updater creation: %@", reason);
                fallback(reason);
                return updater;
            }
            id<KAUpdateHost> host = hostFactory();
            KAUpdateSession *session = [[KAUpdateSession alloc] initWithUpdater:updater delegate:delegate userDriver:userDriver host:host];
            objc_setAssociatedObject(updater, &kSessionKey, session, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            object_setClass(updater, subclass);
            KALog(@"update ui: SPUUpdater %p is now %@ (driver %@, delegate %@)", updater, KAUpdateUpdaterClassName, NSStringFromClass([userDriver class]),
                  NSStringFromClass([delegate class]));
        } @catch (NSException *exception) {
            objc_setAssociatedObject(updater, &kSessionKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            if (object_getClass(updater) == subclass) object_setClass(updater, base);
            KALog(@"update ui: exception while installing the stand-in (%@)", exception.reason);
            fallback(@"exception at updater creation");
        }
        return updater;
    });
    method_setImplementation(method, replacement);
    return YES;
}
