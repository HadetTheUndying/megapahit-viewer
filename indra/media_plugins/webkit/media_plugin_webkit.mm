/**
 * @file media_plugin_webkit.mm
 * @brief macOS web media plugin backed by the system WKWebView
 *
 * $LicenseInfo:firstyear=2026&license=viewerlgpl$
 * Second Life Viewer Source Code
 * Copyright (C) 2026, Linden Research, Inc.
 *
 * This library is free software; you can redistribute it and/or
 * modify it under the terms of the GNU Lesser General Public
 * License as published by the Free Software Foundation;
 * version 2.1 of the License only.
 *
 * This library is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the GNU
 * Lesser General Public License for more details.
 *
 * You should have received a copy of the GNU Lesser General Public
 * License along with this library; if not, write to the Free Software
 * Foundation, Inc., 51 Franklin Street, Fifth Floor, Boston, MA  02110-1301  USA
 * $/LicenseInfo$
 */

// Cocoa goes first: linden headers define names that collide with Apple's.
#import <Cocoa/Cocoa.h>
#import <WebKit/WebKit.h>
#import <Network/Network.h>

// stdtypes.h declares its own BOOL (an S32 alias), which clashes with Objective-C's.
#define BOOL LLBOOL
#include "linden_common.h"

#include "llglheaders.h" // for GL_* constants
#include "llplugininstance.h"
#include "llpluginmessage.h"
#include "llpluginmessageclasses.h"
#include "media_plugin_base.h"
#undef BOOL

#include <vector>

// Two snapshots in flight roughly triples the frame rate on heavy pages.
static const int MAX_SNAPSHOTS_IN_FLIGHT = 2;
// How long after real input a link activation still counts as a user click.
static const NSTimeInterval USER_GESTURE_SECONDS = 1.0;

// Settings the viewer may send before the web view exists.
struct LLWebKitSettings
{
    std::string userAgent;
    std::string proxyHost;
    int proxyPort = 0;
    bool proxyEnabled = false;
    bool cookiesEnabled = true;
    bool javascriptEnabled = true;
    double volume = 1.0;
    double zoom = 1.0;
};

// Runs in an isolated content world: page script cannot see it or call its message handler.
static NSString *const PAGE_HELPER =
    @"(function(){"
     "var vol=1,last='';"
     "function post(o){window.webkit.messageHandlers.llMedia.postMessage(o);}"
     "function clamp(m){if(m instanceof HTMLMediaElement&&m.volume>vol)m.volume=vol;}"
     "window.llSetVolume=function(v){vol=v;document.querySelectorAll('video,audio').forEach(function(m){m.volume=v;});};"
     "['loadstart','play','volumechange'].forEach(function(n){document.addEventListener(n,function(e){clamp(e.target);},true);});"
     "document.addEventListener('mouseover',function(e){"
       "var el=e.target;if(!(el instanceof Element))return;"
       "var a=el.closest('a[href]'),t=el.closest('[title]'),c=getComputedStyle(el).cursor;"
       "if(c==='auto')c=a?'pointer':(el.isContentEditable||el.matches('textarea,input:not([type=button]):not([type=submit]):not([type=checkbox]):not([type=radio]):not([type=range])'))?'text':'default';"
       "var o={cursor:c,status:a?String(a.href):'',tooltip:t?t.title:''},k=JSON.stringify(o);"
       "if(k!==last){last=k;post(o);}"
     "},true);"
     "post({ready:true});"
     "})();";

static const char *cursorName(NSString *css)
{
    static NSDictionary<NSString *, NSString *> *names = @{
        @"default": @"UI_CURSOR_ARROW",      @"pointer": @"UI_CURSOR_HAND",
        @"text": @"UI_CURSOR_IBEAM",         @"crosshair": @"UI_CURSOR_CROSS",
        @"wait": @"UI_CURSOR_WAIT",          @"progress": @"UI_CURSOR_WORKING",
        @"move": @"UI_CURSOR_SIZEALL",       @"copy": @"UI_CURSOR_ARROWCOPY",
        @"not-allowed": @"UI_CURSOR_NOLOCKED", @"no-drop": @"UI_CURSOR_NOLOCKED",
        @"grab": @"UI_CURSOR_TOOLGRAB",      @"zoom-in": @"UI_CURSOR_TOOLZOOMIN",
        @"zoom-out": @"UI_CURSOR_TOOLZOOMOUT",
        @"ns-resize": @"UI_CURSOR_SIZENS",   @"row-resize": @"UI_CURSOR_SIZENS",
        @"ew-resize": @"UI_CURSOR_SIZEWE",   @"col-resize": @"UI_CURSOR_SIZEWE",
        @"nesw-resize": @"UI_CURSOR_SIZENESW", @"nwse-resize": @"UI_CURSOR_SIZENWSE",
    };
    return (names[css] ?: @"UI_CURSOR_ARROW").UTF8String;
}

@interface LLWebKitWindow : NSWindow
@end

@implementation LLWebKitWindow
// WebKit ignores mouse movement (hover, cursor) unless the window reports itself as key.
// This never takes focus: the window cannot actually become key.
- (BOOL)isKeyWindow { return YES; }
- (BOOL)canBecomeKeyWindow { return NO; }
- (BOOL)canBecomeMainWindow { return NO; }
- (NSRect)constrainFrameRect:(NSRect)frameRect toScreen:(NSScreen *)screen { return frameRect; }
@end

// Owns the web view. Completion blocks and delegate callbacks only record state here;
// the plugin drains it from its idle message, so nothing outlives the C++ object unsafely.
@interface LLWebKitHost : NSObject <WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler, WKDownloadDelegate>
@property (nonatomic, strong) LLWebKitWindow *window;
@property (nonatomic, strong) WKWebView *webView;
@property (nonatomic, strong) NSImage *frame;
@property (nonatomic) int snapshotsInFlight;
@property (nonatomic) NSTimeInterval lastUserInput;
- (std::vector<LLPluginMessage> &)pending;
@end

@implementation LLWebKitHost
{
    std::vector<LLPluginMessage> mPending;
    NSInteger mStatusCode;
    double mVolume;
    NSMutableArray<WKFrameInfo *> *mFrames;
    // Loads wait until cookie and rule changes have landed.
    int mSetupPending;
    NSURLRequest *mDeferredRequest;
    WKContentRuleList *mCookieBlocker;
    void (^mAuthReply)(NSURLSessionAuthChallengeDisposition, NSURLCredential *);
    void (^mFileReply)(NSArray<NSURL *> *);
}

- (std::vector<LLPluginMessage> &)pending { return mPending; }

- (instancetype)initWithSize:(NSSize)size settings:(const LLWebKitSettings &)settings
{
    self = [super init];
    if (!self) return nil;

    mVolume = settings.volume;
    mFrames = [NSMutableArray new];

    NSRect rect = NSMakeRect(0, 0, size.width, size.height);

    // An on-screen but fully transparent window: WebKit stops rendering offscreen or covered windows.
    _window = [[LLWebKitWindow alloc] initWithContentRect:rect
                                               styleMask:NSWindowStyleMaskBorderless
                                                 backing:NSBackingStoreBuffered
                                                   defer:NO];
    _window.releasedWhenClosed = NO;
    _window.alphaValue = 0.0;
    _window.ignoresMouseEvents = YES;
    _window.hasShadow = NO;
    _window.level = NSStatusWindowLevel;
    _window.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces |
                                 NSWindowCollectionBehaviorFullScreenAuxiliary |
                                 NSWindowCollectionBehaviorStationary |
                                 NSWindowCollectionBehaviorIgnoresCycle;

    WKWebViewConfiguration *config = [WKWebViewConfiguration new];
    config.mediaTypesRequiringUserActionForPlayback = WKAudiovisualMediaTypeNone;
    // In memory only, like the CEF plugin's per-session cache.
    config.websiteDataStore = WKWebsiteDataStore.nonPersistentDataStore;
    [config.userContentController addUserScript:[[WKUserScript alloc] initWithSource:PAGE_HELPER
                                                                       injectionTime:WKUserScriptInjectionTimeAtDocumentStart
                                                                    forMainFrameOnly:NO
                                                                      inContentWorld:WKContentWorld.defaultClientWorld]];
    [config.userContentController addScriptMessageHandler:self contentWorld:WKContentWorld.defaultClientWorld name:@"llMedia"];
    // WebKit refuses script-initiated autoplay here, but allows play() evaluated by the app.
    NSString *autoplay = @"document.addEventListener('canplay',function(e){var m=e.target;"
                          "if(m.autoplay&&m.paused&&!m.__llAutoplay){m.__llAutoplay=true;"
                          "window.webkit.messageHandlers.llAutoplay.postMessage('');}},true);";
    [config.userContentController addUserScript:[[WKUserScript alloc] initWithSource:autoplay
                                                                       injectionTime:WKUserScriptInjectionTimeAtDocumentStart
                                                                    forMainFrameOnly:NO]];
    [config.userContentController addScriptMessageHandler:self name:@"llAutoplay"];

    _webView = [[WKWebView alloc] initWithFrame:rect configuration:config];
    _webView.navigationDelegate = self;
    _webView.UIDelegate = self;
    _window.contentView = _webView;
    [_window setFrameOrigin:NSZeroPoint];
    [_window orderFrontRegardless];

    [_webView addObserver:self forKeyPath:@"title" options:NSKeyValueObservingOptionNew context:NULL];
    [_webView addObserver:self forKeyPath:@"URL" options:NSKeyValueObservingOptionNew context:NULL];

    _webView.pageZoom = settings.zoom;
    [self setUserAgent:settings.userAgent];
    [self setJavascriptEnabled:settings.javascriptEnabled];
    [self setProxyEnabled:settings.proxyEnabled host:settings.proxyHost port:settings.proxyPort];
    [self setCookiesEnabled:settings.cookiesEnabled];

    return self;
}

- (void)setUserAgent:(const std::string &)addition
{
    // WebKit's embedded default. Do not claim to be Safari: YouTube then serves a stream that
    // snapshots at about a fifth of the frame rate.
    NSString *agent = @"Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko)";
    NSString *extra = [NSString stringWithUTF8String:addition.c_str()];
    if (extra.length) agent = [agent stringByAppendingFormat:@" %@", extra];
    _webView.customUserAgent = agent;
}

- (void)setJavascriptEnabled:(bool)enabled
{
    _webView.configuration.defaultWebpagePreferences.allowsContentJavaScript = enabled;
}

- (void)setProxyEnabled:(bool)enabled host:(const std::string &)host port:(int)port
{
    if (@available(macOS 14.0, *))
    {
        NSArray *proxies = @[];
        if (enabled && !host.empty() && port > 0)
        {
            nw_endpoint_t endpoint = nw_endpoint_create_host(host.c_str(), std::to_string(port).c_str());
            proxies = @[ nw_proxy_config_create_http_connect(endpoint, nil) ];
        }
        _webView.configuration.websiteDataStore.proxyConfigurations = proxies;
    }
}

- (void)setupFinished
{
    if (--mSetupPending > 0 || !mDeferredRequest) return;
    NSURLRequest *request = mDeferredRequest;
    mDeferredRequest = nil;
    [self load:request];
}

- (void)load:(NSURLRequest *)request
{
    if (mSetupPending > 0)
    {
        mDeferredRequest = request;
    }
    else if (request.URL.isFileURL)
    {
        [_webView loadFileURL:request.URL allowingReadAccessToURL:request.URL.URLByDeletingLastPathComponent];
    }
    else
    {
        [_webView loadRequest:request];
    }
}

- (void)setCookiesEnabled:(bool)enabled
{
    WKUserContentController *controller = _webView.configuration.userContentController;
    if (mCookieBlocker) [controller removeContentRuleList:mCookieBlocker];
    mCookieBlocker = nil;
    if (enabled) return;

    mSetupPending++;
    [WKContentRuleListStore.defaultStore
        compileContentRuleListForIdentifier:@"llBlockCookies"
                     encodedContentRuleList:@"[{\"trigger\":{\"url-filter\":\".*\"},\"action\":{\"type\":\"block-cookies\"}}]"
                          completionHandler:^(WKContentRuleList *list, NSError *error) {
        if (list)
        {
            self->mCookieBlocker = list;
            [controller addContentRuleList:list];
        }
        [self setupFinished];
    }];
}

- (void)setCookie:(NSDictionary<NSHTTPCookiePropertyKey, id> *)properties
{
    NSHTTPCookie *cookie = [NSHTTPCookie cookieWithProperties:properties];
    if (!cookie) return;
    mSetupPending++;
    [_webView.configuration.websiteDataStore.httpCookieStore setCookie:cookie completionHandler:^{
        [self setupFinished];
    }];
}

- (void)removeData:(NSSet<NSString *> *)types
{
    mSetupPending++;
    [_webView.configuration.websiteDataStore removeDataOfTypes:types
                                                 modifiedSince:NSDate.distantPast
                                             completionHandler:^{ [self setupFinished]; }];
}

- (void)applyVolumeToFrame:(WKFrameInfo *)frame
{
    [_webView evaluateJavaScript:[NSString stringWithFormat:@"window.llSetVolume&&llSetVolume(%f)", mVolume]
                         inFrame:frame
                  inContentWorld:WKContentWorld.defaultClientWorld
               completionHandler:nil];
}

- (void)setVolume:(double)volume
{
    mVolume = MIN(MAX(volume, 0.0), 1.0);
    for (WKFrameInfo *frame in mFrames) [self applyVolumeToFrame:frame];
}

- (void)answerAuth:(bool)ok username:(const std::string &)username password:(const std::string &)password
{
    if (!mAuthReply) return;
    auto reply = mAuthReply;
    mAuthReply = nil;
    if (ok)
    {
        reply(NSURLSessionAuthChallengeUseCredential,
              [NSURLCredential credentialWithUser:[NSString stringWithUTF8String:username.c_str()] ?: @""
                                         password:[NSString stringWithUTF8String:password.c_str()] ?: @""
                                      persistence:NSURLCredentialPersistenceForSession]);
    }
    else
    {
        reply(NSURLSessionAuthChallengeCancelAuthenticationChallenge, nil);
    }
}

- (void)answerFiles:(NSArray<NSURL *> *)files
{
    if (!mFileReply) return;
    auto reply = mFileReply;
    mFileReply = nil;
    reply(files.count ? files : nil);
}

- (void)shutdown
{
    if (!_webView) return;
    // WebKit requires every completion handler to be called.
    [self answerAuth:false username:"" password:""];
    [self answerFiles:nil];
    mDeferredRequest = nil;
    [mFrames removeAllObjects];
    [_webView.configuration.userContentController removeScriptMessageHandlerForName:@"llMedia"
                                                                      contentWorld:WKContentWorld.defaultClientWorld];
    [_webView removeObserver:self forKeyPath:@"title"];
    [_webView removeObserver:self forKeyPath:@"URL"];
    [_webView stopLoading];
    [_webView.configuration.userContentController removeScriptMessageHandlerForName:@"llAutoplay"];
    _webView.navigationDelegate = nil;
    _webView.UIDelegate = nil;
    [_window orderOut:nil];
    [_window close];
    _webView = nil;
    _window = nil;
    _frame = nil;
}

- (void)userContentController:(WKUserContentController *)controller didReceiveScriptMessage:(WKScriptMessage *)message
{
    if ([message.name isEqualToString:@"llMedia"])
    {
        [self handlePageHelper:message];
        return;
    }
    [_webView evaluateJavaScript:@"document.querySelectorAll('video[autoplay],audio[autoplay]')"
                                  ".forEach(function(m){if(m.paused&&!m.ended)m.play().catch(function(){});});"
                         inFrame:message.frameInfo
                  inContentWorld:WKContentWorld.pageWorld
               completionHandler:nil];
}

- (void)handlePageHelper:(WKScriptMessage *)message
{
    NSDictionary *body = [message.body isKindOfClass:NSDictionary.class] ? message.body : nil;
    if (body[@"ready"])
    {
        if (message.frameInfo.mainFrame) [mFrames removeAllObjects];
        [mFrames addObject:message.frameInfo];
        [self applyVolumeToFrame:message.frameInfo];
        return;
    }

    NSString *cursor = body[@"cursor"], *status = body[@"status"], *tooltip = body[@"tooltip"];
    if (!cursor || !status || !tooltip) return;

    LLPluginMessage cursor_message(LLPLUGIN_MESSAGE_CLASS_MEDIA, "cursor_changed");
    cursor_message.setValue("name", cursorName(cursor));
    mPending.push_back(cursor_message);

    LLPluginMessage status_message(LLPLUGIN_MESSAGE_CLASS_MEDIA_BROWSER, "status_text");
    status_message.setValue("status", status.UTF8String ?: "");
    mPending.push_back(status_message);

    LLPluginMessage tooltip_message(LLPLUGIN_MESSAGE_CLASS_MEDIA, "tooltip_text");
    tooltip_message.setValue("tooltip", tooltip.UTF8String ?: "");
    mPending.push_back(tooltip_message);
}

- (void)webView:(WKWebView *)webView didReceiveAuthenticationChallenge:(NSURLAuthenticationChallenge *)challenge
completionHandler:(void (^)(NSURLSessionAuthChallengeDisposition, NSURLCredential *))completionHandler
{
    NSURLProtectionSpace *space = challenge.protectionSpace;
    NSString *method = space.authenticationMethod;
    if (![method isEqualToString:NSURLAuthenticationMethodHTTPBasic] &&
        ![method isEqualToString:NSURLAuthenticationMethodHTTPDigest] &&
        ![method isEqualToString:NSURLAuthenticationMethodNTLM])
    {
        // Certificate validation and the rest stay with the system.
        completionHandler(NSURLSessionAuthChallengePerformDefaultHandling, nil);
        return;
    }
    if (mAuthReply)
    {
        completionHandler(NSURLSessionAuthChallengeCancelAuthenticationChallenge, nil);
        return;
    }
    mAuthReply = [completionHandler copy];

    LLPluginMessage message(LLPLUGIN_MESSAGE_CLASS_MEDIA, "auth_request");
    message.setValue("url", space.host.UTF8String ?: "");
    message.setValue("realm", space.realm.UTF8String ?: "");
    mPending.push_back(message);
}

- (void)webView:(WKWebView *)webView runOpenPanelWithParameters:(WKOpenPanelParameters *)parameters
initiatedByFrame:(WKFrameInfo *)frame completionHandler:(void (^)(NSArray<NSURL *> *))completionHandler
{
    [self answerFiles:nil];
    mFileReply = [completionHandler copy];

    LLPluginMessage message(LLPLUGIN_MESSAGE_CLASS_MEDIA, "pick_file");
    message.setValueBoolean("multiple_files", parameters.allowsMultipleSelection);
    mPending.push_back(message);
}

// Downloads are reported to the viewer but never written to disk.
- (void)webView:(WKWebView *)webView navigationResponse:(WKNavigationResponse *)response didBecomeDownload:(WKDownload *)download
{
    download.delegate = self;
}

- (void)webView:(WKWebView *)webView navigationAction:(WKNavigationAction *)action didBecomeDownload:(WKDownload *)download
{
    download.delegate = self;
}

- (void)download:(WKDownload *)download decideDestinationUsingResponse:(NSURLResponse *)response
suggestedFilename:(NSString *)suggestedFilename completionHandler:(void (^)(NSURL *))completionHandler
{
    LLPluginMessage message(LLPLUGIN_MESSAGE_CLASS_MEDIA, "file_download");
    message.setValue("filename", suggestedFilename.UTF8String ?: "");
    mPending.push_back(message);
    completionHandler(nil);
}

- (void)addHistoryState:(LLPluginMessage &)message
{
    message.setValueBoolean("history_back_available", _webView.canGoBack);
    message.setValueBoolean("history_forward_available", _webView.canGoForward);
}

- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object change:(NSDictionary *)change context:(void *)context
{
    if ([keyPath isEqualToString:@"title"])
    {
        LLPluginMessage message(LLPLUGIN_MESSAGE_CLASS_MEDIA, "name_text");
        message.setValue("name", _webView.title.UTF8String ?: "");
        [self addHistoryState:message];
        mPending.push_back(message);
    }
    else if (_webView.URL)
    {
        LLPluginMessage message(LLPLUGIN_MESSAGE_CLASS_MEDIA_BROWSER, "location_changed");
        message.setValue("uri", _webView.URL.absoluteString.UTF8String ?: "");
        mPending.push_back(message);
    }
}

- (void)webView:(WKWebView *)webView didStartProvisionalNavigation:(WKNavigation *)navigation
{
    mStatusCode = 200;
    LLPluginMessage message(LLPLUGIN_MESSAGE_CLASS_MEDIA_BROWSER, "navigate_begin");
    [self addHistoryState:message];
    mPending.push_back(message);
}

- (void)navigationEnded:(NSInteger)code
{
    LLPluginMessage message(LLPLUGIN_MESSAGE_CLASS_MEDIA_BROWSER, "navigate_complete");
    message.setValueS32("result_code", (S32)code);
    [self addHistoryState:message];
    message.setValue("uri", _webView.URL.absoluteString.UTF8String ?: "");
    mPending.push_back(message);
}

- (void)webView:(WKWebView *)webView didFinishNavigation:(WKNavigation *)navigation
{
    [self navigationEnded:mStatusCode];
}

- (void)webView:(WKWebView *)webView didFailNavigation:(WKNavigation *)navigation withError:(NSError *)error
{
    if (error.code != NSURLErrorCancelled) [self navigationEnded:error.code];
}

- (void)webView:(WKWebView *)webView didFailProvisionalNavigation:(WKNavigation *)navigation withError:(NSError *)error
{
    if (error.code != NSURLErrorCancelled) [self navigationEnded:error.code];
}

- (void)webViewWebContentProcessDidTerminate:(WKWebView *)webView
{
    [webView reload];
}

- (void)webView:(WKWebView *)webView decidePolicyForNavigationResponse:(WKNavigationResponse *)response
decisionHandler:(void (^)(WKNavigationResponsePolicy))decisionHandler
{
    if (response.forMainFrame && [response.response isKindOfClass:NSHTTPURLResponse.class])
    {
        mStatusCode = ((NSHTTPURLResponse *)response.response).statusCode;
    }
    NSString *disposition = [response.response isKindOfClass:NSHTTPURLResponse.class]
        ? [(NSHTTPURLResponse *)response.response valueForHTTPHeaderField:@"Content-Disposition"] : nil;
    bool download = !response.canShowMIMEType || [disposition.lowercaseString hasPrefix:@"attachment"];
    decisionHandler(download ? WKNavigationResponsePolicyDownload : WKNavigationResponsePolicyAllow);
}

- (void)webView:(WKWebView *)webView decidePolicyForNavigationAction:(WKNavigationAction *)action
decisionHandler:(void (^)(WKNavigationActionPolicy))decisionHandler
{
    NSURL *url = action.request.URL;
    if ([url.scheme caseInsensitiveCompare:@"secondlife"] != NSOrderedSame)
    {
        decisionHandler(WKNavigationActionPolicyAllow);
        return;
    }

    // Script can synthesize a link activation, so also require recent real input.
    bool clicked = action.navigationType == WKNavigationTypeLinkActivated &&
                   NSProcessInfo.processInfo.systemUptime - _lastUserInput < USER_GESTURE_SECONDS;

    LLPluginMessage message(LLPLUGIN_MESSAGE_CLASS_MEDIA_BROWSER, "click_nofollow");
    message.setValue("uri", url.absoluteString.UTF8String ?: "");
    message.setValue("nav_type", clicked ? "clicked" : "navigated");
    message.setValueBoolean("is_redirect", false);
    mPending.push_back(message);
    decisionHandler(WKNavigationActionPolicyCancel);
}

// Popups are handed to the viewer rather than opened here.
- (WKWebView *)webView:(WKWebView *)webView createWebViewWithConfiguration:(WKWebViewConfiguration *)configuration
   forNavigationAction:(WKNavigationAction *)action windowFeatures:(WKWindowFeatures *)windowFeatures
{
    NSString *target = @"";
    LLPluginMessage message(LLPLUGIN_MESSAGE_CLASS_MEDIA_BROWSER, "click_href");
    message.setValue("uri", action.request.URL.absoluteString.UTF8String ?: "");
    message.setValue("target", target.UTF8String);
    mPending.push_back(message);
    return nil;
}

- (void)requestSnapshot
{
    if (!_webView || _snapshotsInFlight >= MAX_SNAPSHOTS_IN_FLIGHT) return;
    _snapshotsInFlight++;

    // snapshotWidth is in points; dividing by the backing scale yields one pixel per CSS pixel.
    WKSnapshotConfiguration *config = [WKSnapshotConfiguration new];
    config.snapshotWidth = @(_webView.bounds.size.width / _window.backingScaleFactor);
    [_webView takeSnapshotWithConfiguration:config completionHandler:^(NSImage *image, NSError *error) {
        self.snapshotsInFlight--;
        if (image) self.frame = image;
    }];
}
@end

// Prim media addresses are often typed without a scheme ("example.com", "localhost:8000"),
// which NSURL would treat as a relative path that never loads.
static NSURL* urlFromAddress(NSString* address)
{
    NSString* trimmed = [address stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSRange scheme = [trimmed rangeOfString:@"^[A-Za-z][A-Za-z0-9+.-]*:(?![0-9]+(/|$))" options:NSRegularExpressionSearch];
    if (trimmed.length && scheme.location == NSNotFound)
    {
        trimmed = [@"https://" stringByAppendingString:trimmed];
    }
    return [NSURL URLWithString:trimmed];
}

////////////////////////////////////////////////////////////////////////////////
//
class MediaPluginWebKit : public MediaPluginBase
{
public:
    MediaPluginWebKit(LLPluginInstance::sendMessageFunction host_send_func, void *host_user_data);
    ~MediaPluginWebKit();

    void receiveMessage(const char* message_string) override;

private:
    void idle();
    void copyFrame();
    void resize(int width, int height);
    void mouseEvent(const std::string& event, int button, int x, int y);
    void scrollEvent(int x, int y, int clicks_x, int clicks_y);
    void sendKey(NSEventType type, NSString* chars, NSString* unmodified, NSUInteger modifiers,
                 unsigned short keycode, bool repeat);
    void keyEvent(const std::string& event, const LLSD& native_key_data);
    void textEvent(const std::string& text, const LLSD& native_key_data);
    void editCommand(SEL command);
    void ensureHost();
    void setCookie(const LLPluginMessage& message);
    NSPoint windowPoint(int x, int y) const;

    LLWebKitHost* mHost;
    LLWebKitSettings mSettings;
    id<NSObject> mActivity;
    std::vector<unsigned char> mScratch;
    bool mMouseDown;
};

MediaPluginWebKit::MediaPluginWebKit(LLPluginInstance::sendMessageFunction host_send_func, void *host_user_data) :
    MediaPluginBase(host_send_func, host_user_data),
    mHost(nil),
    mActivity(nil),
    mMouseDown(false)
{
    mDepth = 4;
}

MediaPluginWebKit::~MediaPluginWebKit()
{
    [mHost shutdown];
    if (mActivity) [NSProcessInfo.processInfo endActivity:mActivity];
}

void MediaPluginWebKit::idle()
{
    if (!mHost) return;

    std::vector<LLPluginMessage> pending;
    pending.swap([mHost pending]);
    for (const LLPluginMessage& message : pending)
    {
        sendMessage(message);
    }

    copyFrame();
    if (mPixels) [mHost requestSnapshot];
}

void MediaPluginWebKit::copyFrame()
{
    NSImage* image = mHost.frame;
    if (!image || !mPixels || mWidth <= 0 || mHeight <= 0) return;
    mHost.frame = nil;

    CGImageRef cg_image = [image CGImageForProposedRect:NULL context:nil hints:nil];
    // A snapshot requested before a resize is dropped.
    if (!cg_image || (int)CGImageGetWidth(cg_image) != mWidth || (int)CGImageGetHeight(cg_image) != mHeight) return;

    const size_t row_bytes = (size_t)mWidth * mDepth;
    mScratch.resize(row_bytes * mHeight);

    CGColorSpaceRef color_space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef context = CGBitmapContextCreate(mScratch.data(), mWidth, mHeight, 8, row_bytes, color_space,
                                                 (uint32_t)kCGImageAlphaPremultipliedFirst | (uint32_t)kCGBitmapByteOrder32Little);
    CGColorSpaceRelease(color_space);
    if (!context) return;

    // The viewer expects bottom-up rows (coords_opengl).
    CGContextTranslateCTM(context, 0, mHeight);
    CGContextScaleCTM(context, 1, -1);
    CGContextSetBlendMode(context, kCGBlendModeCopy);
    CGContextDrawImage(context, CGRectMake(0, 0, mWidth, mHeight), cg_image);
    CGContextRelease(context);

    if (memcmp(mPixels, mScratch.data(), mScratch.size()) != 0)
    {
        memcpy(mPixels, mScratch.data(), mScratch.size());
        setDirty(0, 0, mWidth, mHeight);
    }
}

void MediaPluginWebKit::resize(int width, int height)
{
    if (!mHost || width <= 0 || height <= 0) return;
    [mHost.window setContentSize:NSMakeSize(width, height)];
    [mHost.window setFrameOrigin:NSZeroPoint];
}

// Viewer coordinates have a top-left origin; AppKit window coordinates are bottom-left.
NSPoint MediaPluginWebKit::windowPoint(int x, int y) const
{
    return NSMakePoint(x, mHost.webView.bounds.size.height - y);
}

void MediaPluginWebKit::mouseEvent(const std::string& event, int button, int x, int y)
{
    // As with CEF, only the left button is forwarded; the viewer provides its own context menu.
    if (!mHost || (button != 0 && event != "move")) return;

    NSEventType type = NSEventTypeMouseMoved;
    NSInteger clicks = 0;
    if (event == "down" || event == "double_click")
    {
        type = NSEventTypeLeftMouseDown;
        clicks = event == "down" ? 1 : 2;
        mMouseDown = true;
    }
    else if (event == "up")
    {
        type = NSEventTypeLeftMouseUp;
        clicks = 1;
        mMouseDown = false;
    }
    else if (mMouseDown)
    {
        type = NSEventTypeLeftMouseDragged;
    }

    if (type != NSEventTypeMouseMoved) mHost.lastUserInput = NSProcessInfo.processInfo.systemUptime;

    NSEvent* ns_event = [NSEvent mouseEventWithType:type
                                           location:windowPoint(x, y)
                                      modifierFlags:0
                                          timestamp:NSProcessInfo.processInfo.systemUptime
                                       windowNumber:mHost.window.windowNumber
                                            context:nil
                                        eventNumber:0
                                         clickCount:clicks
                                           pressure:mMouseDown ? 1.0 : 0.0];

    // The window ignores real mouse events, so deliver straight to the view.
    switch (type)
    {
        case NSEventTypeLeftMouseDown:
            [mHost.window makeFirstResponder:mHost.webView];
            [mHost.webView mouseDown:ns_event];
            break;
        case NSEventTypeLeftMouseUp:      [mHost.webView mouseUp:ns_event];      break;
        case NSEventTypeLeftMouseDragged: [mHost.webView mouseDragged:ns_event]; break;
        default:
            // WebKit tracks movement through its tracking area's owner, not the view's own mouseMoved:.
            for (NSTrackingArea* area in mHost.webView.trackingAreas)
            {
                if ([area.owner respondsToSelector:@selector(mouseMoved:)])
                {
                    [(NSResponder*)area.owner mouseMoved:ns_event];
                    break;
                }
            }
            break;
    }
}

void MediaPluginWebKit::scrollEvent(int x, int y, int clicks_x, int clicks_y)
{
    if (!mHost) return;

    const int pixels_per_click = 40;
    CGEventRef cg_event = CGEventCreateScrollWheelEvent(NULL, kCGScrollEventUnitPixel, 2,
                                                        -clicks_y * pixels_per_click,
                                                        -clicks_x * pixels_per_click);
    if (!cg_event) return;

    // CGEvent locations are global with a top-left origin on the primary display.
    NSPoint screen_point = [mHost.window convertPointToScreen:windowPoint(x, y)];
    CGFloat primary_height = NSScreen.screens.firstObject.frame.size.height;
    CGEventSetLocation(cg_event, CGPointMake(screen_point.x, primary_height - screen_point.y));

    NSEvent* ns_event = [NSEvent eventWithCGEvent:cg_event];
    CFRelease(cg_event);
    [mHost.webView scrollWheel:ns_event];
}

void MediaPluginWebKit::sendKey(NSEventType type, NSString* chars, NSString* unmodified, NSUInteger modifiers,
                                unsigned short keycode, bool repeat)
{
    NSEvent* ns_event = [NSEvent keyEventWithType:type
                                         location:NSZeroPoint
                                    modifierFlags:modifiers
                                        timestamp:NSProcessInfo.processInfo.systemUptime
                                     windowNumber:mHost.window.windowNumber
                                          context:nil
                                       characters:chars
                      charactersIgnoringModifiers:unmodified
                                        isARepeat:repeat
                                          keyCode:keycode];
    mHost.lastUserInput = NSProcessInfo.processInfo.systemUptime;
    [mHost.window makeFirstResponder:mHost.webView];
    if (type == NSEventTypeKeyDown) [mHost.webView keyDown:ns_event];
    else [mHost.webView keyUp:ns_event];
}

// Non-printable keys only; printable characters arrive as text_event.
void MediaPluginWebKit::keyEvent(const std::string& event, const LLSD& native_key_data)
{
    if (!mHost) return;

    unichar chars = (unichar)native_key_data["event_chars"].asInteger();
    unichar unmodified = (unichar)native_key_data["event_umodchars"].asInteger();
    bool up = event != "down" && event != "repeat";

    bool escape = unmodified == 27;
    bool tab_key_up = unmodified == 9 && up;
    bool printable = (unsigned char)chars >= 0x10 && (unsigned char)chars < 0x7f;
    if ((!escape && printable) || tab_key_up) return;

    sendKey(up ? NSEventTypeKeyUp : NSEventTypeKeyDown,
            [NSString stringWithCharacters:&chars length:1],
            [NSString stringWithCharacters:&unmodified length:1],
            (NSUInteger)native_key_data["event_modifiers"].asInteger(),
            (unsigned short)native_key_data["event_keycode"].asInteger(),
            event == "repeat");
}

void MediaPluginWebKit::textEvent(const std::string& text, const LLSD& native_key_data)
{
    if (!mHost) return;

    NSString* string = [NSString stringWithUTF8String:text.c_str()];
    // Control characters are already handled by keyEvent.
    if (!string.length || [string characterAtIndex:0] < 0x20 || [string characterAtIndex:0] == 0x7f) return;

    unsigned short keycode = (unsigned short)native_key_data["event_keycode"].asInteger();
    NSUInteger modifiers = (NSUInteger)native_key_data["event_modifiers"].asInteger() & NSEventModifierFlagShift;
    sendKey(NSEventTypeKeyDown, string, string, modifiers, keycode, false);
    sendKey(NSEventTypeKeyUp, string, string, modifiers, keycode, false);
}

void MediaPluginWebKit::editCommand(SEL command)
{
    if (!mHost) return;
    mHost.lastUserInput = NSProcessInfo.processInfo.systemUptime;
    [NSApp sendAction:command to:mHost.webView from:nil];
}

void MediaPluginWebKit::ensureHost()
{
    if (mHost) return;
    mHost = [[LLWebKitHost alloc] initWithSize:NSMakeSize(1024, 1024) settings:mSettings];
    // Keeps App Nap from throttling this background-only process.
    mActivity = [NSProcessInfo.processInfo
                    beginActivityWithOptions:NSActivityUserInitiatedAllowingIdleSystemSleep
                                      reason:@"Rendering viewer web media"];
}

void MediaPluginWebKit::setCookie(const LLPluginMessage& message)
{
    ensureHost();
    auto value = [&message](const char* key)
    {
        return [NSString stringWithUTF8String:message.getValue(key).c_str()] ?: @"";
    };

    NSMutableDictionary<NSHTTPCookiePropertyKey, id>* properties = [NSMutableDictionary new];
    properties[NSHTTPCookieName] = value("name");
    properties[NSHTTPCookieValue] = value("value");
    properties[NSHTTPCookiePath] = value("path").length ? value("path") : @"/";
    NSString* domain = value("domain").length ? value("domain") : [NSURL URLWithString:value("uri")].host;
    if (domain) properties[NSHTTPCookieDomain] = domain;
    if (message.getValueBoolean("secure")) properties[NSHTTPCookieSecure] = @"TRUE";
    if (message.getValueBoolean("httponly")) properties[@"HttpOnly"] = @"TRUE";
    [mHost setCookie:properties];
}

void MediaPluginWebKit::receiveMessage(const char* message_string)
{
    @autoreleasepool
    {
        LLPluginMessage message_in;
        if (message_in.parse(message_string) < 0) return;

        const std::string message_class = message_in.getClass();
        const std::string message_name = message_in.getName();

        if (message_class == LLPLUGIN_MESSAGE_CLASS_BASE)
        {
            if (message_name == "init")
            {
                LLPluginMessage message("base", "init_response");
                LLSD versions = LLSD::emptyMap();
                versions[LLPLUGIN_MESSAGE_CLASS_BASE] = LLPLUGIN_MESSAGE_CLASS_BASE_VERSION;
                versions[LLPLUGIN_MESSAGE_CLASS_MEDIA] = LLPLUGIN_MESSAGE_CLASS_MEDIA_VERSION;
                versions[LLPLUGIN_MESSAGE_CLASS_MEDIA_BROWSER] = LLPLUGIN_MESSAGE_CLASS_MEDIA_BROWSER_VERSION;
                message.setValueLLSD("versions", versions);
                message.setValue("plugin_version", "WebKit plugin 0.2");
                sendMessage(message);
            }
            else if (message_name == "idle")
            {
                idle();
            }
            else if (message_name == "cleanup")
            {
                sendMessage(LLPluginMessage("base", "goodbye"));
                mDeleteMe = true;
            }
            else if (message_name == "force_exit")
            {
                mDeleteMe = true;
            }
            else if (message_name == "shm_added")
            {
                SharedSegmentInfo info;
                info.mAddress = message_in.getValuePointer("address");
                info.mSize = (size_t)message_in.getValueS32("size");
                mSharedSegments.insert(SharedSegmentMap::value_type(message_in.getValue("name"), info));
            }
            else if (message_name == "shm_remove")
            {
                const std::string name = message_in.getValue("name");
                SharedSegmentMap::iterator iter = mSharedSegments.find(name);
                if (iter != mSharedSegments.end())
                {
                    if (mPixels == iter->second.mAddress)
                    {
                        mPixels = NULL;
                        mTextureSegmentName.clear();
                    }
                    mSharedSegments.erase(iter);
                }

                LLPluginMessage message("base", "shm_remove_response");
                message.setValue("name", name);
                sendMessage(message);
            }
        }
        else if (message_class == LLPLUGIN_MESSAGE_CLASS_MEDIA)
        {
            if (message_name == "init")
            {
                F32 factor = (F32)message_in.getValueReal("factor");
                if (factor > 0.f) mSettings.zoom = factor;
                ensureHost();
                mHost.webView.pageZoom = mSettings.zoom;

                LLPluginMessage message(LLPLUGIN_MESSAGE_CLASS_MEDIA, "texture_params");
                message.setValueS32("default_width", 1024);
                message.setValueS32("default_height", 1024);
                message.setValueS32("depth", mDepth);
                message.setValueU32("internalformat", GL_RGB);
                message.setValueU32("format", GL_BGRA);
                message.setValueU32("type", GL_UNSIGNED_BYTE);
                message.setValueBoolean("coords_opengl", true);
                sendMessage(message);

                LLPluginMessage edit_state(LLPLUGIN_MESSAGE_CLASS_MEDIA, "edit_state");
                for (const char* key : { "undo", "redo", "cut", "copy", "paste", "delete", "select_all" })
                {
                    edit_state.setValueBoolean(key, true);
                }
                sendMessage(edit_state);
            }
            else if (message_name == "size_change")
            {
                const std::string name = message_in.getValue("name");
                const S32 width = message_in.getValueS32("width");
                const S32 height = message_in.getValueS32("height");
                const S32 texture_width = message_in.getValueS32("texture_width");
                const S32 texture_height = message_in.getValueS32("texture_height");

                SharedSegmentMap::iterator iter = mSharedSegments.find(name);
                if (iter != mSharedSegments.end() && width > 0 && height > 0 &&
                    (size_t)width * height * mDepth <= iter->second.mSize)
                {
                    mPixels = (unsigned char*)iter->second.mAddress;
                    mWidth = width;
                    mHeight = height;
                    mTextureWidth = texture_width;
                    mTextureHeight = texture_height;
                    resize(width, height);
                }

                LLPluginMessage message(LLPLUGIN_MESSAGE_CLASS_MEDIA, "size_change_response");
                message.setValue("name", name);
                message.setValueS32("width", width);
                message.setValueS32("height", height);
                message.setValueS32("texture_width", texture_width);
                message.setValueS32("texture_height", texture_height);
                sendMessage(message);
            }
            else if (message_name == "load_uri")
            {
                NSString* uri = [NSString stringWithUTF8String:message_in.getValue("uri").c_str()];
                NSURL* url = uri ? urlFromAddress(uri) : nil;
                if (url) [mHost load:[NSURLRequest requestWithURL:url]];
            }
            else if (message_name == "set_cookie")
            {
                setCookie(message_in);
            }
            else if (message_name == "auth_response")
            {
                [mHost answerAuth:message_in.getValueBoolean("ok")
                         username:message_in.getValue("username")
                         password:message_in.getValue("password")];
            }
            else if (message_name == "pick_file_response")
            {
                NSMutableArray<NSURL*>* files = [NSMutableArray new];
                const LLSD list = message_in.getValueLLSD("file_list");
                for (LLSD::array_const_iterator it = list.beginArray(); it != list.endArray(); ++it)
                {
                    NSString* path = [NSString stringWithUTF8String:it->asString().c_str()];
                    if (path.length) [files addObject:[NSURL fileURLWithPath:path]];
                }
                [mHost answerFiles:files];
            }
            else if (message_name == "execute_javascript")
            {
                NSString* code = [NSString stringWithUTF8String:message_in.getValue("code").c_str()];
                if (code) [mHost.webView evaluateJavaScript:code completionHandler:nil];
            }
            else if (message_name == "mouse_event")
            {
                mouseEvent(message_in.getValue("event"), message_in.getValueS32("button"),
                           message_in.getValueS32("x"), message_in.getValueS32("y"));
            }
            else if (message_name == "scroll_event")
            {
                scrollEvent(message_in.getValueS32("x"), message_in.getValueS32("y"),
                            message_in.getValueS32("clicks_x"), message_in.getValueS32("clicks_y"));
            }
            else if (message_name == "key_event")
            {
                keyEvent(message_in.getValue("event"), message_in.getValueLLSD("native_key_data"));
            }
            else if (message_name == "text_event")
            {
                textEvent(message_in.getValue("text"), message_in.getValueLLSD("native_key_data"));
            }
            else if (message_name == "edit_undo")       editCommand(NSSelectorFromString(@"undo:"));
            else if (message_name == "edit_redo")       editCommand(NSSelectorFromString(@"redo:"));
            else if (message_name == "edit_cut")        editCommand(@selector(cut:));
            else if (message_name == "edit_copy")       editCommand(@selector(copy:));
            else if (message_name == "edit_paste")      editCommand(@selector(paste:));
            else if (message_name == "edit_delete")     editCommand(@selector(delete:));
            else if (message_name == "edit_select_all") editCommand(@selector(selectAll:));
        }
        else if (message_class == LLPLUGIN_MESSAGE_CLASS_MEDIA_BROWSER)
        {
            if (message_name == "set_page_zoom_factor")
            {
                F32 factor = (F32)message_in.getValueReal("factor");
                if (factor > 0.f) mHost.webView.pageZoom = mSettings.zoom = factor;
            }
            else if (message_name == "set_user_agent")
            {
                mSettings.userAgent = message_in.getValue("user_agent");
                [mHost setUserAgent:mSettings.userAgent];
            }
            else if (message_name == "javascript_enabled")
            {
                mSettings.javascriptEnabled = message_in.getValueBoolean("enable");
                [mHost setJavascriptEnabled:mSettings.javascriptEnabled];
            }
            else if (message_name == "cookies_enabled")
            {
                mSettings.cookiesEnabled = message_in.getValueBoolean("enable");
                [mHost setCookiesEnabled:mSettings.cookiesEnabled];
            }
            else if (message_name == "proxy_setup")
            {
                mSettings.proxyEnabled = message_in.getValueBoolean("enable");
                mSettings.proxyHost = message_in.getValue("host");
                mSettings.proxyPort = message_in.getValueS32("port");
                [mHost setProxyEnabled:mSettings.proxyEnabled host:mSettings.proxyHost port:mSettings.proxyPort];
            }
            else if (message_name == "clear_cookies")
            {
                [mHost removeData:[NSSet setWithObject:WKWebsiteDataTypeCookies]];
            }
            else if (message_name == "clear_cache")
            {
                [mHost removeData:[NSSet setWithObjects:WKWebsiteDataTypeDiskCache, WKWebsiteDataTypeMemoryCache, nil]];
            }
            else if (message_name == "browse_stop")    [mHost.webView stopLoading];
            else if (message_name == "browse_reload")  [mHost.webView reload];
            else if (message_name == "browse_forward") [mHost.webView goForward];
            else if (message_name == "browse_back")    [mHost.webView goBack];
        }
        else if (message_class == LLPLUGIN_MESSAGE_CLASS_MEDIA_TIME)
        {
            if (message_name == "set_volume")
            {
                mSettings.volume = message_in.getValueReal("volume");
                [mHost setVolume:mSettings.volume];
            }
        }
    }
}

int init_media_plugin(LLPluginInstance::sendMessageFunction host_send_func,
    void* host_user_data,
    LLPluginInstance::sendMessageFunction *plugin_send_func,
    void **plugin_user_data)
{
    MediaPluginWebKit* self = new MediaPluginWebKit(host_send_func, host_user_data);
    *plugin_send_func = MediaPluginWebKit::staticReceiveMessage;
    *plugin_user_data = (void*)self;

    return 0;
}
