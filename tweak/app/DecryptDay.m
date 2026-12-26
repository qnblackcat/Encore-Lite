#import "../Localization.h"
#import "DecryptDay.h"
#import <WebKit/WebKit.h>

static NSString *const kDecryptUA =
    @"Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36";
static NSString *const kDecryptLog = @"/private/var/tmp/encore-decrypt.log";

static void dlog(NSString *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    NSString *line = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    NSString *stamped = [NSString stringWithFormat:@"%@ %@\n", [NSDate date], line];
    fprintf(stderr, "encore-decrypt: %s", stamped.UTF8String);
    NSFileManager *fm = NSFileManager.defaultManager;
    if (![fm fileExistsAtPath:kDecryptLog]) {
        [stamped writeToFile:kDecryptLog atomically:YES encoding:NSUTF8StringEncoding error:nil];
        return;
    }
    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:kDecryptLog];
    if (fh) {
        [fh seekToEndOfFile];
        [fh writeData:[stamped dataUsingEncoding:NSUTF8StringEncoding]];
        [fh closeFile];
    }
}

static NSString *trimmed(NSString *s) {
    return [s stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] ?: @"";
}

static NSData *cborTextData(NSString *s) {
    NSData *utf8 = [s dataUsingEncoding:NSUTF8StringEncoding];
    NSUInteger n = utf8.length;
    NSMutableData *d = [NSMutableData data];
    if (n < 24) {
        uint8_t b = (uint8_t)(0x60 + n);
        [d appendBytes:&b length:1];
    } else if (n < 256) {
        uint8_t b[2] = {0x78, (uint8_t)n};
        [d appendBytes:b length:2];
    } else {
        uint8_t b[3] = {0x79, (uint8_t)(n >> 8), (uint8_t)(n & 0xff)};
        [d appendBytes:b length:3];
    }
    [d appendData:utf8];
    return d;
}

static NSString *cborPayloadCSV(NSString *appID, NSString *version) {
    NSMutableData *d = [NSMutableData data];
    uint8_t map = 0xA3;
    [d appendBytes:&map length:1];
    [d appendData:cborTextData(@"appId")];
    [d appendData:cborTextData(appID)];
    [d appendData:cborTextData(@"version")];
    [d appendData:cborTextData(version)];
    [d appendData:cborTextData(@"isPremier")];
    uint8_t undef = 0xF7;
    [d appendBytes:&undef length:1];
    NSMutableArray *nums = [NSMutableArray arrayWithCapacity:d.length];
    const uint8_t *bytes = d.bytes;
    for (NSUInteger i = 0; i < d.length; i++) [nums addObject:@(bytes[i])];
    return [nums componentsJoinedByString:@","];
}

@interface DecryptDayDownloader () <WKNavigationDelegate, WKScriptMessageHandler>
@end

@implementation DecryptDayDownloader {
    NSString *_appStoreID;
    NSString *_internalAppID;
    NSString *_version;
    NSString *_fileID;
    NSString *_signedURL;
    NSString *_appURL;
    NSString *_referer;
    NSURLSession *_session;
    WKWebView *_webView;
    UIWindow *_hostWindow;
    void (^_progress)(NSString *);
    void (^_completion)(NSString *, NSString *, NSString *);
    BOOL _finished;
    BOOL _clicked;
    BOOL _loadedDL;
    BOOL _downloadStarted;
    NSUInteger _pollCount;
}

- (void)downloadApp:(NSString *)appStoreID
              inHost:(UIWindow *)hostWindow
            progress:(void (^)(NSString *))progress
          completion:(void (^)(NSString *, NSString *, NSString *))completion {
    _appStoreID = trimmed(appStoreID);
    _hostWindow = hostWindow;
    _progress = [progress copy];
    _completion = [completion copy];
    _finished = NO;
    _clicked = NO;
    _loadedDL = NO;
    _downloadStarted = NO;
    _pollCount = 0;
    // Each download starts without cookies and cache: a leftover of an earlier one cannot break it.
    _session = [NSURLSession sessionWithConfiguration:NSURLSessionConfiguration.ephemeralSessionConfiguration];
    dlog(@"start app id=%@", _appStoreID);
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 90 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        typeof(self) me = weakSelf;
        if (me && !me->_downloadStarted) [me fail:EL(@"download.timeout")];
    });
    [self report:EL(@"download.lookup")];
    NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:@"https://decrypt.day/app/%@", _appStoreID]];
    if (!url) { [self fail:EL(@"download.badId")]; return; }
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    req.timeoutInterval = 30;
    [req setValue:kDecryptUA forHTTPHeaderField:@"User-Agent"];
    [req setValue:@"text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8" forHTTPHeaderField:@"Accept"];
    [req setValue:@"https://decrypt.day/" forHTTPHeaderField:@"Referer"];
    [[_session dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        NSHTTPURLResponse *h = (NSHTTPURLResponse *)resp;
        NSString *html = data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
        dlog(@"app page http=%ld len=%lu err=%@", (long)h.statusCode, (unsigned long)data.length, err ?: @"none");
        if (err || !html.length) {
            dispatch_async(dispatch_get_main_queue(), ^{ [self fail:[NSString stringWithFormat:EL(@"download.pageError"), err.localizedDescription ?: EL(@"download.empty")]]; });
            return;
        }
        if (h.statusCode != 200) {
            NSString *reason = h.statusCode == 403 ? EL(@"download.denied")
                : h.statusCode == 404 ? EL(@"download.missing") : [NSString stringWithFormat:EL(@"download.http"), (long)h.statusCode];
            dispatch_async(dispatch_get_main_queue(), ^{ [self fail:reason]; });
            return;
        }
        NSString *appID = nil, *ver = nil;
        NSRange appRange = [html rangeOfString:[NSString stringWithFormat:@"app_id:\"%@\"", _appStoreID]];
        if (appRange.location != NSNotFound) {
            NSRange windowRange = NSMakeRange(appRange.location > 400 ? appRange.location - 400 : 0,
                MIN(html.length - (appRange.location > 400 ? appRange.location - 400 : 0), 800));
            NSString *window = [html substringWithRange:windowRange];
            NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:@"id:\"([^\"]+)\",app_id:" options:0 error:nil];
            NSArray<NSTextCheckingResult *> *ms = [re matchesInString:window options:0 range:NSMakeRange(0, window.length)];
            if (ms.count) appID = [window substringWithRange:[ms.lastObject rangeAtIndex:1]];
        }
        // Versions are closure assignments like a.id="...";a.name="1.0" (the latest comes first on the page).
        NSRegularExpression *vre = [NSRegularExpression regularExpressionWithPattern:@"[A-Za-z_$]\\.id=\"([^\"]{8,80})\";[A-Za-z_$]\\.name=\"([^\"]+)\"" options:0 error:nil];
        for (NSTextCheckingResult *m in [vre matchesInString:html options:0 range:NSMakeRange(0, html.length)]) {
            NSString *name = [html substringWithRange:[m rangeAtIndex:2]];
            NSRegularExpression *num = [NSRegularExpression regularExpressionWithPattern:@"^[0-9]+(\\.[0-9]+)*$" options:0 error:nil];
            if ([num numberOfMatchesInString:name options:0 range:NSMakeRange(0, name.length)] > 0) {
                ver = name;
                break;
            }
        }
        dlog(@"metadata internal=%@ version=%@", appID, ver);
        if (!appID.length || !ver.length) {
            dispatch_async(dispatch_get_main_queue(), ^{ [self fail:EL(@"download.metadata")]; });
            return;
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_internalAppID = appID;
            self->_version = ver;
            self->_appURL = [NSString stringWithFormat:@"https://decrypt.day/app/%@", self->_appStoreID];
            self->_referer = self->_appURL;
            [self fetchFileList];
        });
    }] resume];
}

- (void)fetchFileList {
    if (_finished) return;
    [self report:EL(@"download.find")];
    NSString *csv = cborPayloadCSV(_internalAppID, _version);
    NSString *boundary = [[NSUUID UUID].UUIDString stringByReplacingOccurrencesOfString:@"-" withString:@""];
    NSMutableData *body = [NSMutableData data];
    [body appendData:[[NSString stringWithFormat:@"--%@\r\nContent-Disposition: form-data; name=\"data\"\r\n\r\n%@\r\n--%@--\r\n",
                       boundary, csv, boundary] dataUsingEncoding:NSUTF8StringEncoding]];
    NSURL *url = [NSURL URLWithString:[_appURL stringByAppendingString:@"?/files"]];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    req.HTTPMethod = @"POST";
    req.HTTPBody = body;
    req.timeoutInterval = 30;
    [req setValue:kDecryptUA forHTTPHeaderField:@"User-Agent"];
    [req setValue:[NSString stringWithFormat:@"multipart/form-data; boundary=%@", boundary] forHTTPHeaderField:@"Content-Type"];
    [req setValue:@"https://decrypt.day" forHTTPHeaderField:@"Origin"];
    [req setValue:_appURL forHTTPHeaderField:@"Referer"];
    [req setValue:@"*/*" forHTTPHeaderField:@"Accept"];
    [[_session dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        NSHTTPURLResponse *h = (NSHTTPURLResponse *)resp;
        dlog(@"files http=%ld len=%lu err=%@", (long)h.statusCode, (unsigned long)data.length, err ?: @"none");
        NSString *fileID = nil;
        if (data.length) {
            NSError *jerr = nil;
            id outer = [NSJSONSerialization JSONObjectWithData:data options:0 error:&jerr];
            dlog(@"files raw=%.500@", [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding]);
            if ([outer isKindOfClass:NSDictionary.class] && [outer[@"data"] isKindOfClass:NSString.class]) {
                NSData *innerData = [outer[@"data"] dataUsingEncoding:NSUTF8StringEncoding];
                id flat = [NSJSONSerialization JSONObjectWithData:innerData options:0 error:&jerr];
                if ([flat isKindOfClass:NSArray.class] && [(NSArray *)flat count] > 3) {
                    NSArray *a = flat;
                    id filesInfo = a[3];
                    if ([filesInfo isKindOfClass:NSDictionary.class]) {
                        id filesIndex = filesInfo[@"files"];
                        NSArray *entries = nil;
                        if ([filesIndex isKindOfClass:NSNumber.class]) {
                            NSInteger idx = [filesIndex integerValue];
                            if (idx >= 0 && (NSUInteger)idx < a.count && [a[idx] isKindOfClass:NSArray.class]) entries = a[idx];
                        } else if ([filesIndex isKindOfClass:NSArray.class]) {
                            entries = filesIndex;
                        }
                        for (id entry in entries) {
                            if (![entry isKindOfClass:NSNumber.class]) continue;
                            NSInteger idx = [entry integerValue];
                            if (idx < 0 || (NSUInteger)idx >= a.count) continue;
                            id fileObj = a[idx];
                            if (![fileObj isKindOfClass:NSDictionary.class]) continue;
                            id idIndex = fileObj[@"id"];
                            if ([idIndex isKindOfClass:NSNumber.class]) {
                                NSInteger fi = [idIndex integerValue];
                                if (fi >= 0 && (NSUInteger)fi < a.count && [a[fi] isKindOfClass:NSString.class]) {
                                    fileID = a[fi];
                                    break;
                                }
                            } else if ([idIndex isKindOfClass:NSString.class]) {
                                fileID = idIndex;
                                break;
                            }
                        }
                    }
                }
            }
        }
        if (!fileID.length) {
            dispatch_async(dispatch_get_main_queue(), ^{ [self fail:EL(@"download.noFile")]; });
            return;
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_fileID = fileID;
            [self startWebView];
        });
    }] resume];
}

- (void)startWebView {
    if (_finished) return;
    [self report:EL(@"download.load")];
    WKWebViewConfiguration *config = [WKWebViewConfiguration new];
    config.websiteDataStore = [WKWebsiteDataStore nonPersistentDataStore];
    config.preferences.javaScriptCanOpenWindowsAutomatically = YES;
    WKUserContentController *ucc = [WKUserContentController new];
    [ucc addScriptMessageHandler:self name:@"encore"];
    // Installed at document start so the site's SvelteKit fetch POST can be observed without touching its page code.
    NSString *hook =
        @"(function(){"
         "function send(o){try{window.webkit.messageHandlers.encore.postMessage(JSON.stringify(o));}catch(e){}}"
         "if(window.__encoreHooked)return;window.__encoreHooked=true;"
         "var of=window.fetch;"
         "if(of){window.fetch=function(input,init){"
           "var url=(typeof input==='string')?input:((input&&input.url)||(init&&init.url)||'');"
           "try{url=new URL(String(url),location.href).href;}catch(e){}"
           "var method=String((init&&init.method)||(input&&input.method)||'GET').toUpperCase();"
           "var p=of.apply(this,arguments);"
           "try{if(method==='POST'&&String(url).indexOf('/dl/')!==-1){"
             "p.then(function(resp){"
               "try{resp.clone().text().then(function(t){send({kind:'verifyResponse',url:String(url),status:resp.status,body:t});},function(e){send({kind:'verifyReadError',error:String(e)});});}"
               "catch(e){send({kind:'cloneError',error:String(e)});}"
             "},function(e){send({kind:'fetchError',url:String(url),error:String(e)});});"
           "}}catch(e){}"
           "return p;"
         "};}"
         "window.open=function(u){var v=String(u);try{v=new URL(v,location.href).href;}catch(e){}send({kind:'windowOpen',url:v});return null;};"
         "var ox=XMLHttpRequest.prototype.open,os=XMLHttpRequest.prototype.send;"
         "XMLHttpRequest.prototype.open=function(m,u){this.__encoreMethod=m;this.__encoreUrl=u;return ox.apply(this,arguments);};"
         "XMLHttpRequest.prototype.send=function(){var x=this;try{if(String(x.__encoreMethod).toUpperCase()==='POST'&&String(x.__encoreUrl).indexOf('/dl/')!==-1){"
           "x.addEventListener('load',function(){send({kind:'xhrResponse',url:String(x.__encoreUrl),status:x.status,body:String(x.responseText)});});"
         "} }catch(e){}return os.apply(this,arguments);};"
         "window.addEventListener('error',function(e){send({kind:'jsError',message:String(e.message),source:String(e.filename),line:e.lineno});});"
         "window.addEventListener('unhandledrejection',function(e){send({kind:'jsRejection',reason:String(e.reason)});});"
         "send({kind:'hookInstalled',ua:navigator.userAgent});"
        "})();";
    [ucc addUserScript:[[WKUserScript alloc] initWithSource:hook injectionTime:WKUserScriptInjectionTimeAtDocumentStart forMainFrameOnly:YES]];
    [config setUserContentController:ucc];
    _webView = [[WKWebView alloc] initWithFrame:_hostWindow.bounds configuration:config];
    _webView.navigationDelegate = self;
    _webView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _webView.userInteractionEnabled = NO;
    // Keep it below the control app's root view so it is in a window (timers and WebKit run) but never visible.
    [_hostWindow insertSubview:_webView atIndex:0];
    [_webView loadRequest:[NSURLRequest requestWithURL:[NSURL URLWithString:_appURL]]];
}

- (void)userContentController:(WKUserContentController *)ucc didReceiveScriptMessage:(WKScriptMessage *)message {
    if (![message.body isKindOfClass:NSString.class]) return;
    NSString *body = message.body;
    dlog(@"JSMSG %@", [body length] > 4000 ? [body substringToIndex:4000] : body);
    NSData *d = [body dataUsingEncoding:NSUTF8StringEncoding];
    NSDictionary *msg = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
    if (![msg isKindOfClass:NSDictionary.class]) return;
    NSString *kind = msg[@"kind"];
    if ([kind isEqualToString:@"verifyResponse"]) {
        NSString *resp = msg[@"body"];
        [self handleVerifyResponse:resp];
    } else if ([kind isEqualToString:@"windowOpen"]) {
        NSString *u = msg[@"url"];
        if ([u isKindOfClass:NSString.class] && [u containsString:@"/fs/dl/"]) {
            _signedURL = u;
            [self beginDownload];
        }
    }
}

- (void)handleVerifyResponse:(NSString *)bodyStr {
    if (_signedURL.length || _finished) return;
    NSDictionary *outer = [NSJSONSerialization JSONObjectWithData:[bodyStr dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
    if (![outer isKindOfClass:NSDictionary.class]) return;
    NSArray *flat = nil;
    if ([outer[@"data"] isKindOfClass:NSString.class]) {
        flat = [NSJSONSerialization JSONObjectWithData:[outer[@"data"] dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
        if (![flat isKindOfClass:NSArray.class]) flat = nil;
    }
    if ([outer[@"type"] isEqualToString:@"success"] && flat.count > 3 && [flat[0] isKindOfClass:NSDictionary.class]) {
        id urlIndex = ((NSDictionary *)flat[0])[@"url"];
        if ([urlIndex isKindOfClass:NSNumber.class]) {
            NSInteger idx = [urlIndex integerValue];
            if (idx >= 0 && (NSUInteger)idx < flat.count && [flat[idx] isKindOfClass:NSString.class]) {
                _signedURL = flat[idx];
            }
        }
    }
    if (_signedURL.length) {
        dlog(@"signed URL=%@", _signedURL);
        [self beginDownload];
        return;
    }
    if (![outer[@"type"] isEqualToString:@"success"]) {
        // flatten-serialised errors end with the human-readable message (e.g. "You are not authorized...")
        NSString *message = nil;
        for (id value in [flat reverseObjectEnumerator]) {
            if ([value isKindOfClass:NSString.class] && ![(NSString *)value isEqualToString:@"verify"]) { message = value; break; }
        }
        if (!message.length) message = [NSString stringWithFormat:EL(@"download.verifyError"), outer[@"status"] ?: EL(@"download.error")];
        dlog(@"verify failed: %@", message);
        dispatch_async(dispatch_get_main_queue(), ^{ [self fail:message]; });
        return;
    }
    dlog(@"verify response had no URL: %@", bodyStr);
}

- (void)webView:(WKWebView *)webView didFinishNavigation:(WKNavigation *)nav {
    NSString *url = webView.URL.absoluteString ?: @"";
    dlog(@"didFinish %@", url);
    if (!_loadedDL) {
        if ([url containsString:@"/dl/"]) {
            _loadedDL = YES;
            [self report:EL(@"download.check")];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(4.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                [self pollAndClick];
            });
        } else {
            // Navigate from the app page so the request carries the same-origin app Referer decrypt.day expects.
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                NSString *dlPath = [NSString stringWithFormat:@"/app/%@/dl/%@", self->_appStoreID, self->_fileID];
                dlog(@"navigating to %@", dlPath);
                NSString *js = [NSString stringWithFormat:@"window.location.href = '%@';", dlPath];
                [webView evaluateJavaScript:js completionHandler:nil];
            });
        }
    }
}

- (void)webView:(WKWebView *)webView didFailNavigation:(WKNavigation *)nav withError:(NSError *)error {
    dlog(@"nav fail %@ %@", webView.URL.absoluteString, error);
    [self pageFailed:error];
}

- (void)webView:(WKWebView *)webView didFailProvisionalNavigation:(WKNavigation *)nav withError:(NSError *)error {
    dlog(@"prov nav fail %@ %@", webView.URL.absoluteString, error);
    [self pageFailed:error];
}

- (void)pageFailed:(NSError *)error {
    // A page that navigates on before it has loaded reports the first load as cancelled.
    if ([error.domain isEqualToString:NSURLErrorDomain] && error.code == NSURLErrorCancelled) return;
    if (!_downloadStarted) [self fail:[NSString stringWithFormat:EL(@"download.loadError"), error.localizedDescription]];
}

- (void)webViewWebContentProcessDidTerminate:(WKWebView *)webView {
    if (!_downloadStarted) [self fail:EL(@"download.stopped")];
}

- (void)pollAndClick {
    if (_finished || _downloadStarted) return;
    if (_clicked) {
        _pollCount++;
        // The download page turns the verified button into a plain "Download" button; clicking it calls window.open with the signed URL.
        NSString *clickJS = @"(function(){"
            "var b=[...document.querySelectorAll('button')].find(function(x){return !x.disabled && x.innerText.trim()==='Download';});"
            "if(!b)return JSON.stringify({ok:0,title:document.title});"
            "var t=b.innerText.trim();b.click();"
            "return JSON.stringify({ok:1,clicked:t,title:document.title});"
            "})()";
        [_webView evaluateJavaScript:clickJS completionHandler:^(id result, NSError *err) {
            if (err) { dlog(@"download click JS error %@", err); return; }
            NSDictionary *state = nil;
            if ([result isKindOfClass:NSString.class]) {
                state = [NSJSONSerialization JSONObjectWithData:[result dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
            }
            if ([state isKindOfClass:NSDictionary.class] && [state[@"ok"] intValue]) {
                dlog(@"download click %@", result);
            }
        }];
        if (_pollCount % 6 == 0) {
            [_webView evaluateJavaScript:@"(function(){var b=[...document.querySelectorAll('button')].map(function(x){return x.innerText.trim()}).slice(0,12); return JSON.stringify({title:document.title, buttons:b, tail:(document.body?document.body.innerText.slice(-300):'')});})()" completionHandler:^(id result, NSError *err) {
                dlog(@"poll %@", result ?: err);
            }];
        }
        if (_pollCount > 90) { [self fail:EL(@"download.linkTimeout")]; return; }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ [self pollAndClick]; });
        return;
    }
    NSString *js = @"(function(){"
        "var e=document.querySelector('ins.adsbygoogle[data-ad-status]');"
        "if(!e){e=document.createElement('ins');e.className='adsbygoogle';e.setAttribute('data-adsbygoogle-status','done');e.setAttribute('data-ad-status','filled');e.style.display='none';document.body.appendChild(e);}"
        "var n=0;var v=String(Date.now());"
        "var all=document.querySelectorAll('*');"
        "for(var i=0;i<all.length;i++){try{all[i].setAttribute('data-encore',v);n++;}catch(x){}}"
        "var btns=[...document.querySelectorAll('button')];"
        "var b=btns.find(function(x){return x.innerText.trim().indexOf('Get download link')>=0;});"
        "if(!b)b=btns.find(function(x){return x.innerText.trim()==='Download';});"
        "if(!b)return JSON.stringify({ok:0,n:n,title:document.title,btns:btns.map(function(x){return x.innerText.trim()}).slice(0,10),text:(document.body?document.body.innerText.slice(0,500):'')});"
        "var t=b.innerText.trim();b.click();"
        "return JSON.stringify({ok:1,n:n,clicked:t,title:document.title});"
        "})()";
    [_webView evaluateJavaScript:js completionHandler:^(id result, NSError *err) {
        if (err) { dlog(@"click JS error %@", err); return; }
        dlog(@"click state %@", result);
        NSDictionary *state = nil;
        if ([result isKindOfClass:NSString.class]) {
            state = [NSJSONSerialization JSONObjectWithData:[result dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
        }
        if ([state isKindOfClass:NSDictionary.class] && [state[@"ok"] intValue]) {
            self->_clicked = YES;
            [self report:EL(@"download.wait")];
        }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.7 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ [self pollAndClick]; });
    }];
}

- (void)beginDownload {
    if (_finished || _downloadStarted || !_signedURL.length) return;
    _downloadStarted = YES;
    [self report:EL(@"download.ipa")];
    dlog(@"begin download %@", _signedURL);
    NSURL *url = [NSURL URLWithString:_signedURL];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    req.timeoutInterval = 60;
    [req setValue:kDecryptUA forHTTPHeaderField:@"User-Agent"];
    [req setValue:_referer forHTTPHeaderField:@"Referer"];
    NSURLSessionDownloadTask *task = [_session downloadTaskWithRequest:req completionHandler:^(NSURL *location, NSURLResponse *resp, NSError *err) {
        NSHTTPURLResponse *h = (NSHTTPURLResponse *)resp;
        long status = [h isKindOfClass:NSHTTPURLResponse.class] ? (long)h.statusCode : 0;
        NSString *quota = [h isKindOfClass:NSHTTPURLResponse.class] ? (h.allHeaderFields[@"x-quota-exceeded"] ?: h.allHeaderFields[@"X-Quota-Exceeded"]) : nil;
        dlog(@"download done status=%ld quota=%@ err=%@ loc=%@", status, quota ?: @"no", err ?: @"none", location);
        if (err || !location) {
            dispatch_async(dispatch_get_main_queue(), ^{ [self fail:[NSString stringWithFormat:EL(@"download.failed"), err.localizedDescription ?: EL(@"download.network")]]; });
            return;
        }
        NSData *head = [[NSFileHandle fileHandleForReadingAtPath:location.path] readDataOfLength:4096];
        BOOL isZip = head.length >= 4 && memcmp(head.bytes, "PK\x03\x04", 4) == 0;
        NSNumber *size = [[NSFileManager.defaultManager attributesOfItemAtPath:location.path error:nil] objectForKey:NSFileSize];
        dlog(@"downloaded bytes=%@ zip=%d head=%.160@", size, isZip, head ? [[NSString alloc] initWithData:[head subdataWithRange:NSMakeRange(0, MIN(head.length, 160))] encoding:NSISOLatin1StringEncoding] : @"");
        if (status == 200 && isZip) {
            NSString *dir = @"/private/var/tmp/encore-downloads";
            [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
            NSString *name = url.lastPathComponent;
            if (!name.length || [name isEqualToString:@"/"]) name = [self->_appStoreID stringByAppendingString:@".ipa"];
            NSString *dest = [dir stringByAppendingPathComponent:name];
            if ([NSFileManager.defaultManager fileExistsAtPath:dest]) [NSFileManager.defaultManager removeItemAtPath:dest error:nil];
            NSError *moveErr = nil;
            BOOL ok = [NSFileManager.defaultManager moveItemAtURL:location toURL:[NSURL fileURLWithPath:dest] error:&moveErr];
            if (!ok) {
                dispatch_async(dispatch_get_main_queue(), ^{ [self fail:[NSString stringWithFormat:EL(@"download.saveError"), moveErr.localizedDescription]]; });
                return;
            }
            dlog(@"saved IPA %@ (%@ bytes)", dest, size);
            dispatch_async(dispatch_get_main_queue(), ^{ [self finishWithStatus:[NSString stringWithFormat:EL(@"download.complete"), dest, size] path:dest error:nil]; });
        } else {
            NSString *body = [[NSString alloc] initWithData:head encoding:NSISOLatin1StringEncoding] ?: @"";
            NSString *reason = quota ? EL(@"download.quota") : (status == 403 ? EL(@"download.rejected") : [NSString stringWithFormat:EL(@"download.response"), status]);
            if ([body containsString:@"Quota Exceeded"]) reason = EL(@"download.quota");
            dlog(@"download not IPA: %@", reason);
            dispatch_async(dispatch_get_main_queue(), ^{ [self fail:reason]; });
        }
    }];
    [task resume];
    [NSTimer scheduledTimerWithTimeInterval:0.5 repeats:YES block:^(NSTimer *timer) {
        if (self->_finished || task.state != NSURLSessionTaskStateRunning) { [timer invalidate]; return; }
        int64_t total = task.countOfBytesExpectedToReceive, done = task.countOfBytesReceived;
        if (total > 0 && self->_progress) self->_progress([NSString stringWithFormat:EL(@"download.progress"), (int)(done * 100 / total),
            [NSByteCountFormatter stringFromByteCount:total countStyle:NSByteCountFormatterCountStyleFile]]);
    }];
}

- (void)report:(NSString *)message {
    dlog(@"status: %@", message);
    if (_progress) dispatch_async(dispatch_get_main_queue(), ^{ if (self->_progress) self->_progress(message); });
}

- (void)tearDown {
    [_session invalidateAndCancel];
    [_webView stopLoading];
    _webView.navigationDelegate = nil;
    [_webView.configuration.userContentController removeAllScriptMessageHandlers];      // it retains this object
    [_webView removeFromSuperview];
    _webView = nil;
}

- (void)cancel {
    if (_finished) return;
    _finished = YES;
    dlog(@"cancelled");
    [self tearDown];
    _progress = nil;
    _completion = nil;
}

- (void)fail:(NSString *)reason {
    if (_finished) return;
    _finished = YES;
    dlog(@"FAIL %@", reason);
    [self tearDown];
    if (_completion) { void (^c)(NSString *, NSString *, NSString *) = _completion; _completion = nil; c(reason, nil, reason); }
}

- (void)finishWithStatus:(NSString *)status path:(NSString *)path error:(NSString *)error {
    if (_finished) return;
    _finished = YES;
    dlog(@"DONE %@", status);
    [self tearDown];
    if (_completion) { void (^c)(NSString *, NSString *, NSString *) = _completion; _completion = nil; c(status, path, error); }
}

@end
