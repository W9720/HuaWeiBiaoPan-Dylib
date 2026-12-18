//
//  XiaoHuaBiao.m
//  华为运动健康表盘市场自签注入动态库 (.dylib)
//  功能等价于 xiaohuabiao.js：
//   1. 原生端 (Alamofire/NSURLSession) 通过 NSURLProtocol 改写 subscription/queryall，
//      并在 downloadinfo/queryfree 鉴权失败时自动转发 experience/apply 换取真实 downUrl + licenseResp
//   2. H5 端 (WKWebView) 通过注入 WKUserScript Hook XMLHttpRequest，解锁会员与表盘列表/详情付费状态，
//      并将 productId / version / downloadUrl 同步给原生端持久化存储
//

#import <Foundation/Foundation.h>
#import <WebKit/WebKit.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>

static void XHBLog(NSString *fmt, ...) __attribute__((format(NSString, 1, 2)));
static NSString *XHBGetLog(void);
static NSString *XHBJSEscape(NSString *s);

static NSString *const kXHBTargetHost = @"api-drcn.theme.dbankcloud.cn";
static NSString *const kXHBBypassHeader = @"X-XHB-Bypass";
static NSString *const kXHBMetaDefaultsKey = @"com.xhb.watchface.meta.v1";
static NSString *const kXHBProtectedWatchFacesKey = @"com.xhb.watchface.protected.v1";

#pragma mark - 线程安全的元数据缓存 (hitopId -> {url, productId, version})

@interface XHBStore : NSObject
+ (instancetype)shared;
- (void)saveMetaForHitopId:(NSString *)hitopId url:(NSString *)url productId:(NSString *)productId version:(NSString *)version;
- (NSDictionary *)metaForHitopId:(NSString *)hitopId;
@end

@implementation XHBStore {
    dispatch_queue_t _queue;
    NSMutableDictionary *_cache;
}

+ (instancetype)shared {
    static XHBStore *inst = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        inst = [[XHBStore alloc] init];
    });
    return inst;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _queue = dispatch_queue_create("com.xhb.store.queue", DISPATCH_QUEUE_SERIAL);
        NSDictionary *saved = [[NSUserDefaults standardUserDefaults] dictionaryForKey:kXHBMetaDefaultsKey];
        _cache = saved ? [saved mutableCopy] : [NSMutableDictionary dictionary];
    }
    return self;
}

- (void)saveMetaForHitopId:(NSString *)hitopId url:(NSString *)url productId:(NSString *)productId version:(NSString *)version {
    if (!hitopId.length) return;
    dispatch_async(_queue, ^{
        NSMutableDictionary *entry = [self->_cache[hitopId] mutableCopy] ?: [NSMutableDictionary dictionary];
        if (url.length) entry[@"url"] = url;
        if (productId.length) entry[@"productId"] = productId;
        if (version.length) entry[@"version"] = version;
        self->_cache[hitopId] = entry;
        if (self->_cache.count > 500) {
            NSArray *keys = [self->_cache allKeys];
            for (NSUInteger i = 0; i < keys.count - 500; i++) {
                [self->_cache removeObjectForKey:keys[i]];
            }
        }
        [[NSUserDefaults standardUserDefaults] setObject:[self->_cache copy] forKey:kXHBMetaDefaultsKey];
    });
}

- (NSDictionary *)metaForHitopId:(NSString *)hitopId {
    if (!hitopId.length) return @{};
    __block NSDictionary *res = @{};
    dispatch_sync(_queue, ^{
        res = [self->_cache[hitopId] copy] ?: @{};
    });
    return res;
}

@end

#pragma mark - JSON 改写工具

static NSData *XHBPatchSubscriptionData(NSData *data) {
    if (!data.length) return data;
    id json = [NSJSONSerialization JSONObjectWithData:data options:NSJSONReadingMutableContainers error:nil];
    if (![json isKindOfClass:[NSMutableDictionary class]]) return data;
    NSMutableDictionary *obj = json;

    obj[@"resultcode"] = @"00000";
    obj[@"resultinfo"] = @"success.";
    obj[@"memberStatus"] = @"1";
    obj[@"hadRenewVip"] = @"1";
    obj[@"expiredReminder"] = @0;

    id subInfo = obj[@"subInfo"];
    if (![subInfo isKindOfClass:[NSMutableDictionary class]]) {
        NSMutableDictionary *newSub = [@{
            @"productInfo": @{
                @"productCode": @"20220712153304",
                @"productName": @"1年",
                @"productDesc": @"表盘随心换",
                @"price": @"336.00",
                @"currency": @"CNY",
                @"validDay": @"366",
                @"canRenewFlag": @"1",
                @"productType": @"2",
                @"discountPrice": @"228.00",
                @"userType": @"2",
                @"symbol": @"¥"
            },
            @"startDate": @"2026-01-01 00:00:00",
            @"validDate": @"2099-12-31 23:59:59",
            @"currentDate": obj[@"currentDate"] ?: @"2026-12-15 12:00:00",
            @"renewFlag": @"1",
            @"nextRenewTime": @"2099-12-31 23:59:59"
        } mutableCopy];
        obj[@"subInfo"] = newSub;
    } else {
        NSMutableDictionary *sub = subInfo;
        sub[@"validDate"] = @"2099-12-31 23:59:59";
        sub[@"nextRenewTime"] = @"2099-12-31 23:59:59";
        sub[@"renewFlag"] = @"1";
    }

    if ([obj[@"renewInfo"] isKindOfClass:[NSMutableDictionary class]]) {
        obj[@"renewInfo"][@"renewFlag"] = @"1";
    }

    NSData *out = [NSJSONSerialization dataWithJSONObject:obj options:0 error:nil];
    return out ?: data;
}

static NSString *XHBUrlEncode(NSString *str) {
    if (!str.length) return @"";
    NSMutableCharacterSet *allowed = [[NSCharacterSet URLQueryAllowedCharacterSet] mutableCopy];
    [allowed removeCharactersInString:@":/?#[]@!$&'()*+,;="];
    return [str stringByAddingPercentEncodingWithAllowedCharacters:allowed] ?: @"";
}

#pragma mark - 原生端 NSURLProtocol 拦截

@interface XHBURLProtocol : NSURLProtocol <NSURLSessionDataDelegate>
@property (nonatomic, strong) NSURLSession *internalSession;
@property (nonatomic, strong) NSURLSessionDataTask *dataTask;
@property (nonatomic, strong) NSHTTPURLResponse *httpResponse;
@property (nonatomic, strong) NSMutableData *receivedData;
@end

@implementation XHBURLProtocol

+ (BOOL)canInitWithRequest:(NSURLRequest *)request {
    if ([request valueForHTTPHeaderField:kXHBBypassHeader]) {
        return NO;
    }
    NSURL *url = request.URL;
    if (![url.host isEqualToString:kXHBTargetHost]) {
        return NO;
    }
    NSString *path = url.path ?: @"";
    if ([path containsString:@"/subscription/queryall"] ||
        [path containsString:@"/tis/service/v2/downloadinfo/query"]) {
        return YES;
    }
    return NO;
}

+ (NSURLRequest *)canonicalRequestForRequest:(NSURLRequest *)request {
    return request;
}

- (void)startLoading {
    self.receivedData = [NSMutableData data];
    NSMutableURLRequest *mutableReq = [self.request mutableCopy];
    [mutableReq setValue:@"1" forHTTPHeaderField:kXHBBypassHeader];

    NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    self.internalSession = [NSURLSession sessionWithConfiguration:cfg delegate:self delegateQueue:nil];
    self.dataTask = [self.internalSession dataTaskWithRequest:mutableReq];
    [self.dataTask resume];
}

- (void)stopLoading {
    [self.dataTask cancel];
    [self.internalSession invalidateAndCancel];
    self.dataTask = nil;
    self.internalSession = nil;
}

#pragma mark NSURLSessionDataDelegate

- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)dataTask didReceiveResponse:(NSURLResponse *)response completionHandler:(void (^)(NSURLSessionResponseDisposition))completionHandler {
    if ([response isKindOfClass:[NSHTTPURLResponse class]]) {
        self.httpResponse = (NSHTTPURLResponse *)response;
    }
    completionHandler(NSURLSessionResponseAllow);
}

- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)dataTask didReceiveData:(NSData *)data {
    [self.receivedData appendData:data];
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
    if (error) {
        [self.client URLProtocol:self didFailWithError:error];
        return;
    }

    NSString *path = self.request.URL.path ?: @"";
    if ([path containsString:@"/subscription/queryall"]) {
        NSData *patched = XHBPatchSubscriptionData(self.receivedData);
        [self deliverData:patched];
        return;
    }

    if ([path containsString:@"/tis/service/v2/downloadinfo/query"]) {
        NSDictionary *orig = [NSJSONSerialization JSONObjectWithData:self.receivedData options:0 error:nil];
        if ([orig isKindOfClass:[NSDictionary class]] &&
            [[orig[@"resultcode"] description] isEqualToString:@"0"] &&
            [orig[@"downUrl"] isKindOfClass:[NSString class]] &&
            [orig[@"downUrl"] length] > 0) {
            NSMutableDictionary *m = [orig mutableCopy];
            m[@"isOrdered"] = @"0";
            m[@"subscriptionStatus"] = @1;
            m[@"memberStatus"] = @"1";
            NSData *patched = [NSJSONSerialization dataWithJSONObject:m options:0 error:nil];
            [self deliverData:patched ?: self.receivedData];
            return;
        }
        [self forwardToExperienceApplyWithOrig:orig ?: @{}];
        return;
    }

    [self deliverData:self.receivedData];
}

- (void)forwardToExperienceApplyWithOrig:(NSDictionary *)orig {
    NSURLComponents *comps = [NSURLComponents componentsWithURL:self.request.URL resolvingAgainstBaseURL:NO];
    NSString *hitopid = @"";
    NSString *licenseReq = @"";
    for (NSURLQueryItem *item in comps.queryItems) {
        if ([item.name caseInsensitiveCompare:@"hitopid"] == NSOrderedSame) {
            hitopid = item.value ?: @"";
        } else if ([item.name caseInsensitiveCompare:@"licenseReq"] == NSOrderedSame) {
            licenseReq = item.value ?: @"";
        }
    }

    NSDictionary *meta = [[XHBStore shared] metaForHitopId:hitopid];
    if (!licenseReq.length || !hitopid.length) {
        [self finishFallbackWithOrig:orig url:meta[@"url"]];
        return;
    }

    NSString *xSign = [self.request valueForHTTPHeaderField:@"x-sign"] ?: @"";
    NSString *userId = @"";
    NSRange atRange = [xSign rangeOfString:@"@"];
    if (atRange.location != NSNotFound && atRange.location + 1 < xSign.length) {
        userId = [xSign substringFromIndex:atRange.location + 1];
    }

    NSString *productId = meta[@"productId"] ?: @"";
    NSString *ver = meta[@"version"] ?: @"2.1.2";
    NSString *versionCode = [self.request valueForHTTPHeaderField:@"versionCode"] ?: @"201038310";

    NSString *bodyStr = [NSString stringWithFormat:
        @"emuiVersion=&hitopid=%@&isFontGzip=&isZip=0&licenseReq=%@&productId=%@&type=1&userId=%@&ver=%@&versionCode=%@",
        XHBUrlEncode(hitopid), XHBUrlEncode(licenseReq), XHBUrlEncode(productId),
        XHBUrlEncode(userId), XHBUrlEncode(ver), XHBUrlEncode(versionCode)];

    NSMutableURLRequest *applyReq = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:@"https://api-drcn.theme.dbankcloud.cn/servicesupport/theme/tis/service/v2/experience/apply"]];
    applyReq.HTTPMethod = @"POST";
    applyReq.HTTPBody = [bodyStr dataUsingEncoding:NSUTF8StringEncoding];
    [applyReq setValue:@"1" forHTTPHeaderField:kXHBBypassHeader];
    [applyReq setValue:@"application/x-www-form-urlencoded; charset=utf-8" forHTTPHeaderField:@"Content-Type"];

    NSArray *copyKeys = @[
        @"authtype", @"x-appid", @"x-appBrand", @"x-brandChannel", @"x-accountBrand",
        @"User-Agent", @"usertoken", @"x-devicemodel", @"devicetype", @"versionCode",
        @"cipherVersion", @"x-clienttraceid", @"x-sign", @"Accept-Language", @"x-hc", @"emuiVersion"
    ];
    for (NSString *k in copyKeys) {
        NSString *v = [self.request valueForHTTPHeaderField:k];
        if (v.length) [applyReq setValue:v forHTTPHeaderField:k];
    }
    if (![applyReq valueForHTTPHeaderField:@"cipherVersion"]) {
        [applyReq setValue:@"2" forHTTPHeaderField:@"cipherVersion"];
    }

    NSURLSession *s = [NSURLSession sessionWithConfiguration:[NSURLSessionConfiguration ephemeralSessionConfiguration]];
    [[s dataTaskWithRequest:applyReq completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        [s finishTasksAndInvalidate];
        if (!error && data.length) {
            NSDictionary *exp = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
            if ([exp isKindOfClass:[NSDictionary class]] &&
                [[exp[@"resultcode"] description] isEqualToString:@"0"] &&
                [exp[@"downUrl"] isKindOfClass:[NSString class]] &&
                [exp[@"downUrl"] length] > 0) {
                NSDictionary *patched = @{
                    @"resultcode": @"0",
                    @"resultinfo": @"success",
                    @"isOrdered": @"0",
                    @"subscriptionStatus": @1,
                    @"memberStatus": @"1",
                    @"downUrl": exp[@"downUrl"],
                    @"licenseResp": exp[@"licenseResp"] ?: @"",
                    @"hashCode": exp[@"hashCode"] ?: @"",
                    @"cipherVersion": exp[@"cipherVersion"] ?: @"2"
                };
                NSData *out = [NSJSONSerialization dataWithJSONObject:patched options:0 error:nil];
                [self deliverData:out ?: self.receivedData];
                return;
            }
        }
        [self finishFallbackWithOrig:orig url:meta[@"url"]];
    }] resume];
}

- (void)finishFallbackWithOrig:(NSDictionary *)orig url:(NSString *)fallbackUrl {
    NSMutableDictionary *m = [orig mutableCopy] ?: [NSMutableDictionary dictionary];
    m[@"resultcode"] = @"0";
    m[@"resultinfo"] = @"success";
    m[@"isOrdered"] = @"0";
    m[@"subscriptionStatus"] = @1;
    m[@"memberStatus"] = @"1";
    if (!m[@"downUrl"] && fallbackUrl.length) {
        m[@"downUrl"] = fallbackUrl;
    }
    if (!m[@"licenseReq"]) {
        m[@"licenseReq"] = @"";
    }
    NSData *out = [NSJSONSerialization dataWithJSONObject:m options:0 error:nil];
    [self deliverData:out ?: self.receivedData];
}

- (void)deliverData:(NSData *)data {
    NSMutableDictionary *hdrs = [self.httpResponse.allHeaderFields mutableCopy] ?: [NSMutableDictionary dictionary];
    hdrs[@"Content-Length"] = [NSString stringWithFormat:@"%lu", (unsigned long)data.length];
    NSHTTPURLResponse *resp = [[NSHTTPURLResponse alloc] initWithURL:self.request.URL statusCode:(self.httpResponse.statusCode ?: 200) HTTPVersion:@"HTTP/1.1" headerFields:hdrs];
    [self.client URLProtocol:self didReceiveResponse:resp cacheStoragePolicy:NSURLCacheStorageNotAllowed];
    [self.client URLProtocol:self didLoadData:data];
    [self.client URLProtocolDidFinishLoading:self];
    [self.internalSession finishTasksAndInvalidate];
}

@end

#pragma mark - H5 (WKWebView) 注入脚本与原生消息同步

@interface XHBMessageHandler : NSObject <WKScriptMessageHandler>
@end

@implementation XHBMessageHandler
- (void)userContentController:(WKUserContentController *)userContentController didReceiveScriptMessage:(WKScriptMessage *)message {
    XHBLog(@"JS message name=%@ bodyClass=%@", message.name, NSStringFromClass([message.body class]));
    if ([message.name isEqualToString:@"xhbGetLog"]) {
        NSString *log = XHBGetLog();
        if (log.length) {
            [[UIPasteboard generalPasteboard] setString:log];
            XHBLog(@"log copied to pasteboard, length=%lu", (unsigned long)log.length);
        }
        NSString *tip = log.length ? @"日志已复制，去粘贴" : @"日志为空";
        // 反馈走按钮文字变化，不依赖 alert（WKWebView 会静默吞掉）。
        NSString *js = [NSString stringWithFormat:@""
            "try{var b=window.__xhbBtn;if(b){b.textContent='%@';b.style.background='#34c759';"
            "setTimeout(function(){b.textContent='日志';b.style.background='#ff3b30';},2000);}}catch(e){}",
            XHBJSEscape(tip)];
        [message.webView evaluateJavaScript:js completionHandler:nil];
        return;
    }
    if (![message.name isEqualToString:@"xhbSyncMeta"] || ![message.body isKindOfClass:[NSArray class]]) return;
    for (id item in (NSArray *)message.body) {
        if ([item isKindOfClass:[NSDictionary class]]) {
            NSString *hid = [item[@"hitopId"] description] ?: @"";
            NSString *url = [item[@"url"] isKindOfClass:[NSString class]] ? item[@"url"] : @"";
            NSString *pid = [item[@"productId"] isKindOfClass:[NSString class]] ? item[@"productId"] : @"";
            NSString *ver = [item[@"version"] isKindOfClass:[NSString class]] ? item[@"version"] : @"";
            [[XHBStore shared] saveMetaForHitopId:hid url:url productId:pid version:ver];
        }
    }
}
@end

static NSString *XHBInjectScriptSource(void) {
    return @"(function(){"
    "if(window.__xhb_inited)return;window.__xhb_inited=true;"
    "var TARGET='api-drcn.theme.dbankcloud.cn';"
    "var LIST_KEYS=['getThemeList.do','getRankingResourceList.do','getDetailResourceInfo.do','getDownList.do','getTrialList.do','getCollectSourceList.do','getResourceByCode.do','buyhistory.do','section/get','buyhistory/query','resourceinfo/code/get','searchResource'];"
    "function matchTarget(u){if(!u||u.indexOf(TARGET)===-1)return 0;"
    "if(u.indexOf('/subscription/queryall')!==-1)return 1;"
    "if(u.indexOf('/service/v1/getUserinfo.do')!==-1)return 2;"
    "if(u.indexOf('/tis/service/v2/getBuySourceByIds')!==-1)return 3;"
    "if(u.indexOf('/tis/service/v2/downloadinfo/query')!==-1)return 4;"
    "for(var i=0;i<LIST_KEYS.length;i++){if(u.indexOf(LIST_KEYS[i])!==-1)return 5;}"
    "return 0;}"
    "function patchSub(o){o.resultcode='00000';o.resultinfo='success.';o.memberStatus='1';o.hadRenewVip='1';o.expiredReminder=0;"
    "if(!o.subInfo||typeof o.subInfo!=='object'){o.subInfo={productInfo:{productCode:'20220712153304',productName:'1年',productDesc:'表盘随心换',price:'336.00',currency:'CNY',validDay:'366',canRenewFlag:'1',productType:'2',discountPrice:'228.00',userType:'2',symbol:'¥'},startDate:'2026-01-01 00:00:00',validDate:'2099-12-31 23:59:59',currentDate:o.currentDate||'2026-12-15 12:00:00',renewFlag:'1',nextRenewTime:'2099-12-31 23:59:59'};}"
    "else{o.subInfo.validDate='2099-12-31 23:59:59';o.subInfo.nextRenewTime='2099-12-31 23:59:59';o.subInfo.renewFlag='1';}"
    "if(o.renewInfo&&typeof o.renewInfo==='object')o.renewInfo.renewFlag='1';}"
    "function patchUser(o){var p=o&&o.user&&o.user.profile;if(p&&String(p.isMySelf)==='1'&&p.themeUgcUserInfoResp){p.themeUgcUserInfoResp.memberFlag='1';p.themeUgcUserInfoResp.watchMemberFlag='1';}}"
    "function patchBuy(o){if(Array.isArray(o.body)){for(var i=0;i<o.body.length;i++){var it=o.body[i];if(it&&typeof it==='object'){it.isCharge='0';it.isOrdered=1;}}}}"
    "function extractUrl(it,fh){if(it.fileInfo&&it.fileInfo.downloadUrl)return it.fileInfo.downloadUrl;"
    "if(typeof it.fullDownUrls==='string'&&it.fullDownUrls.charAt(0)==='{'){try{var p=JSON.parse(it.fullDownUrls),ks=Object.keys(p);for(var i=0;i<ks.length;i++){if(ks[i].slice(-4)==='.hwt'&&p[ks[i]])return p[ks[i]];}}catch(_){}}"
    "if(fh&&it.id&&it.packagefile)return fh+it.id+'/'+it.packagefile;return '';}"
    "function patchList(o){var fh=typeof o.fileHost==='string'?o.fileHost:'',sync=[];"
    "function isTrialKey(k){k=String(k).toLowerCase();return k.indexOf('trial')!==-1||k.indexOf('tryout')!==-1;}"
    "function killTrialKey(n,k){var v=n[k];if(typeof v==='number')n[k]=0;else if(typeof v==='string')n[k]='';else if(typeof v==='boolean')n[k]=false;else delete n[k];}"
    "function walk(n){if(!n||typeof n!=='object')return;if(Array.isArray(n)){for(var i=0;i<n.length;i++)walk(n[i]);return;}"
    "var hid=n.hitopId||n.hitopid;if(hid){var u=extractUrl(n,fh);if(u||n.productId||n.version){sync.push({hitopId:String(hid),url:u,productId:n.productId||'',version:n.version||''});}"
    "if('price' in n)n.price='';if('discountPrice' in n)n.discountPrice='';if('discountList' in n&&Array.isArray(n.discountList))n.discountList=[];if('isCharge' in n)n.isCharge='0';if('isOrdered' in n)n.isOrdered='1';}"
    "var ks=Object.keys(n);for(var i=0;i<ks.length;i++){var k=ks[i];if(isTrialKey(k)){killTrialKey(n,k);continue;}var v=n[k];if(v&&typeof v==='object')walk(v);}}"
    "walk(o);if(sync.length&&window.webkit&&window.webkit.messageHandlers&&window.webkit.messageHandlers.xhbSyncMeta){try{window.webkit.messageHandlers.xhbSyncMeta.postMessage(sync);}catch(_){}}}"
    "function patchDl(o){o.resultcode='0';o.resultinfo='success';o.isOrdered='0';o.subscriptionStatus=1;o.memberStatus='1';}"
    "function rewriteText(url,txt){var t=matchTarget(url);if(!t||!txt)return txt;try{var o=JSON.parse(txt);"
    "if(t===1)patchSub(o);else if(t===2)patchUser(o);else if(t===3)patchBuy(o);else if(t===4)patchDl(o);else if(t===5)patchList(o);"
    "return JSON.stringify(o);}catch(_){return txt;}}"
    "var origOpen=XMLHttpRequest.prototype.open,origSend=XMLHttpRequest.prototype.send;"
    "XMLHttpRequest.prototype.open=function(m,u){this.__xhbUrl=u;return origOpen.apply(this,arguments);};"
    "XMLHttpRequest.prototype.send=function(){var self=this;"
    "if(matchTarget(this.__xhbUrl)){this.addEventListener('readystatechange',function(){"
    "if(self.readyState===4&&self.status===200&&!self.__xhbPatched){self.__xhbPatched=true;"
    "var origTxt=self.responseText;var newTxt=rewriteText(self.__xhbUrl,origTxt);"
    "try{Object.defineProperty(self,'responseText',{configurable:true,get:function(){return newTxt;}});"
    "Object.defineProperty(self,'response',{configurable:true,get:function(){return self.responseType==='json'?JSON.parse(newTxt):newTxt;}});}catch(_){}}"
    "},false);}"
    "return origSend.apply(this,arguments);};"
    "function addLogBtn(){try{if(window.__xhbBtn)return;var b=document.createElement('div');window.__xhbBtn=b;"
    "b.style.cssText='position:fixed;right:6px;bottom:90px;z-index:2147483647;width:52px;height:52px;border-radius:26px;background:#ff3b30;color:#fff;font-size:11px;text-align:center;line-height:52px;box-shadow:0 2px 8px rgba(0,0,0,.4)';"
    "b.textContent='日志';"
    "b.onclick=function(){b.textContent='...';"
    "if(window.webkit&&window.webkit.messageHandlers&&window.webkit.messageHandlers.xhbGetLog){try{window.webkit.messageHandlers.xhbGetLog.postMessage('get');}catch(e){b.textContent='失败';}}"
    "else{b.textContent='未注册';setTimeout(function(){b.textContent='日志';},2000);}};"
    "document.body.appendChild(b);}catch(e){}}"
    "document.addEventListener('DOMContentLoaded',addLogBtn);if(document.body)addLogBtn();"
    "})();";
}

#pragma mark - 持久化保护列表 (watchFaceIdStore 重建补写)

// 追加一个 "hitopId_version" 到持久化保护键。
// 安装成功后调用，作为 buildAndSaveWatchFaceInfoDic 重建后补写的依据，
// 这样以后安装任何会员表盘都会被自动保护，无需硬编码 hitopId。
static void XHBProtectWatchFaceEntry(NSString *entry) {
    if (![entry isKindOfClass:[NSString class]] || entry.length == 0) return;
    @try {
        NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
        NSArray *saved = [ud arrayForKey:kXHBProtectedWatchFacesKey];
        NSMutableArray<NSString *> *items = saved ? [saved mutableCopy] : [NSMutableArray array];
        if (![items containsObject:entry]) {
            [items addObject:entry];
        }
        [ud setObject:items forKey:kXHBProtectedWatchFacesKey];
        [ud synchronize];
    } @catch (NSException *exception) {}
}

// 把保护列表里的表盘全部补写回 getCurrentWatchFaceInfo.watchFaceIdStore 并落盘。
// 覆盖源头是 buildAndSaveWatchFaceInfoDic：手表蓝牙回传列表后全量重建 store，
// 刚装的会员表盘会被覆盖丢，导致 H5 的 installedDials 里没有它而被标"试用中/消失"。
// 本函数在重建结束后调用，把被覆盖丢的保护表盘补回。
static void XHBRestoreProtectedWatchFaces(void) {
    @try {
        NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
        NSArray *saved = [ud arrayForKey:kXHBProtectedWatchFacesKey];
        if (![saved isKindOfClass:[NSArray class]] || saved.count == 0) return;

        NSMutableDictionary *info = [[ud objectForKey:@"getCurrentWatchFaceInfo"] mutableCopy];
        if (!info) info = [NSMutableDictionary dictionary];

        NSString *store = [info objectForKey:@"watchFaceIdStore"];
        if (![store isKindOfClass:[NSString class]]) store = @"";

        NSMutableArray<NSString *> *items = [[store componentsSeparatedByString:@","] mutableCopy];
        [items removeObject:@""];

        BOOL changed = NO;
        for (NSString *entry in saved) {
            if ([entry isKindOfClass:[NSString class]] && entry.length > 0 && ![items containsObject:entry]) {
                [items addObject:entry];
                changed = YES;
            }
        }

        if (changed) {
            info[@"watchFaceIdStore"] = [items componentsJoinedByString:@","];
            [ud setObject:info forKey:@"getCurrentWatchFaceInfo"];
            [ud synchronize];
        }
    } @catch (NSException *exception) {}
}

#pragma mark - 安装签名校验（按表盘运行时解析，避免全局类Hook）

static void XHBSwizzleInstanceMethod(Class cls, SEL origSel, SEL swizSel);
static void XHBSwizzleClassMethod(Class cls, SEL origSel, SEL swizSel);
static void XHBLog(NSString *fmt, ...) __attribute__((format(NSString, 1, 2)));

@interface NSObject (XHBWatchFaceInstall)
- (id)xhb_judgeIsVerifySignWith:(id)model
                    operateType:(NSInteger)operateType
                   verifyResult:(id)callback;
- (BOOL)xhb_isSupportedMemberSign;
- (void)xhb_recycleToPresetWatchFaceInfo;
- (void)xhb_setDefaultWatchFaceWhenMembershipExpired;
- (void)xhb_deleteMembershipFreeWatchFaceIfUserNotMember;
- (void)xhb_deleteMembershipFreeIfUserNotMember;
- (void)xhb_memberExpiredToTryoutWatchFaceInfo;
- (void)xhb_memberExpiredToPayWatchFaceInfo;
- (BOOL)xhb_isNeedCheckMemberSourceRecycleWhenDeviceDisconnection;
- (void)xhb_handleMemberSourceRecycleWhenDeviceDisconnection;
- (void)xhb_tryHandleTransmitDialRecycleResult:(id)info393;
- (id)xhb_getMemberExpiredWatchFaceIdStore:(id)arg;
- (void)xhb_transmitGetMemberExpiredWatchFaceIdStore;
- (id)xhb_recycleHitopid;
- (void)xhb_setRecycleHitopid:(id)hitopId;
- (void)xhb_applyWatchFaceResourceToAsset:(id)asset version:(id)version width:(id)width height:(id)height isTrial:(BOOL)isTrial isNeedSign:(BOOL)isNeedSign;
// 6 参数安装入口：试用标记藏在 model (isTrialWatchFace/isVipFree) 里，7 参入口强制无效
- (void)xhb_applyWatchFaceResourceToAssetModel:(id)asset version:(id)version width:(id)width height:(id)height model:(id)model isNeedSign:(BOOL)isNeedSign;
// 下载模型试用/会员标记：强制非试用 + 会员免费，覆盖安装链路与列表判定
- (BOOL)xhb_isTrialWatchFace;
- (void)xhb_setIsTrialWatchFace:(BOOL)trial;
- (BOOL)xhb_isVipFree;
- (void)xhb_setIsVipFree:(BOOL)vip;
// 手表同步入口：强制 isTryOut=NO，重进列表不再显示"试用中"
- (void)xhb_handleWatchFaceInfo:(id)watchFaceInfo isPreset:(BOOL)isPreset hitopId:(id)hitopId version:(id)version installedWatchFaceArray:(id)ia presetWatchFaceArray:(id)pa installedWatchFaceIds:(id)ids presetWatchFaceIds:(id)pids isSupportDelete:(BOOL)del isGooglePreset:(BOOL)gp isSupportDIY:(BOOL)diy isTryOut:(BOOL)isTryOut installedWatchFaceInfoMDic:(id)dic;
- (BOOL)xhb_trialActive;
- (void)xhb_trialSetActive:(id)active;
- (void)xhb_notifyWatchExpireWithWatchname:(id)watchname;

// WFTrialStorage 类方法 Hook（试用标记落盘的真实执行者）
+ (void)xhb_wftrialStorageSetActiveWithHitopid:(id)hitopid;
+ (void)xhb_wftrialStorageSaveWatchThemeWithHitopid:(id)hitopid trial:(BOOL)trial title:(id)title;
+ (BOOL)xhb_wftrialStorageTrialInProgress;
+ (void)xhb_wftrialStorageSetTrialInProgress:(BOOL)inProgress;
+ (BOOL)xhb_wftrialStorageStillTrialInProgress;
+ (void)xhb_wftrialStorageRemoveExpiredWithForce:(BOOL)force;
+ (void)xhb_wftrialStorageRemoveFromCacheWithId:(id)hitopid;
+ (void)xhb_wftrialStoragePreRemove;
+ (void)xhb_wftrialStorageRemovePendingNotifications;

// WFTrialThemesInstallObserver 类方法 Hook（安装/下载结果以试用身份落库）
+ (void)xhb_observerTransmitInstallWatchFaceResultWithHitopid:(id)hitopid version:(id)version state:(id)state;
+ (void)xhb_observerTransmitDownloadWatchFaceResultWithHitopid:(id)hitopid version:(id)version state:(id)state;
+ (void)xhb_observerSaveWatchThemeWithHitopid:(id)hitopid trial:(BOOL)trial title:(id)title;
+ (void)xhb_observerRemoveExpiredWithForce:(BOOL)force;
+ (void)xhb_observerRemoveFromCacheWithId:(id)hitopid;

// HWWatchFaceInteractor 试用状态方法 Hook（Frida 实测全部存在，类型编码已对齐）。
// 策略：setter 置空 / getter 返回 nil / BOOL 判断返回 NO / 计时与通知入口置空。
- (void)xhb_getTrialRemainTime:(id)arg;
- (void)xhb_setWatchFaceTrialInfo:(BOOL)isTrial hitopId:(id)hitopId version:(id)version width:(int)width heich:(int)heich;
- (void)xhb_setTrialDic:(id)dic;
- (id)xhb_trialDic;
- (void)xhb_removeTrialNotify;
- (BOOL)xhb_tryoutWatchFaceIsInExpiredList:(id)arg;
- (void)xhb_setTrialEndHitopId:(id)hitopId;
- (id)xhb_trialEndHitopId;
- (void)xhb_setTrialEndTime:(id)time;
- (id)xhb_trialEndTime;
- (void)xhb_setTrialTimer:(id)timer;
- (id)xhb_trialTimer;
- (void)xhb_setTrialHitopIdToDetail:(id)detail;
- (id)xhb_trialHitopIdToDetail;
- (void)xhb_setTempTrialDic:(id)dic;
- (id)xhb_tempTrialDic;
- (id)xhb_bluetoothTrialInfoDic;
- (void)xhb_setBluetoothTrialInfoDic:(id)dic;
- (void)xhb_watchfaceTrialToBuy:(id)arg;
- (BOOL)xhb_tryoutWatchFaceIsInMemberExpiredWatchFaces:(id)arg;
- (void)xhb_startTrialTime;
// 已安装列表重建入口：原实现全量重建 watchFaceIdStore 时会把补写的会员表盘覆盖丢，
// 跑完后把持久化保护列表里的表盘全部补写回去。
- (id)xhb_buildAndSaveWatchFaceInfoDic;

// 设为当前表盘入口：原实现内部 status=6（试用）分支会调 cancelTryOutWatchFace 而不下发，
// hook 后先跑原实现，再对保护列表里的会员表盘手动补调 transmitIOSSetDefault 强制下发。
- (void)xhb_setDefaultWatchFace:(id)params;
// 取消试用入口：直接吞掉，即使走到 cancel 分支也不真正取消/回滚。
- (void)xhb_cancelTryOutWatchFace:(id)params;
// 蓝牙下发 operate 语义改写：试用安装(5)改写为正式安装(1)，其余透传。
- (void)xhb_doSendSetWatchFace:(id)hitopId version:(id)version operate:(int)operate width:(int)width height:(int)height syncType:(int)syncType sign:(id)sign;
@end

@implementation NSObject (XHBWatchFaceInstall)

- (id)xhb_judgeIsVerifySignWith:(id)model
                    operateType:(NSInteger)operateType
                   verifyResult:(id)callback {
    // 实测安装链路传入 operateType == 0；查询/回滚传 1 等其他值。
    // 原实现里 operateType=0 会走“表盘文件签名校验”且校验失败，
    // operateType=1 是可通过的签名判断分支（历史上强制 1 时安装成功）。
    // 因此：只把“安装”(op==0) 重定向到 op==1 通过；其余值一律透传，
    // 避免把查询误当安装再跑一遍导致卡“安装中100%”。
    if (operateType != 0) {
        return [self xhb_judgeIsVerifySignWith:model operateType:operateType verifyResult:callback];
    }

    id result = [self xhb_judgeIsVerifySignWith:model operateType:1 verifyResult:callback];

    // 补齐本地安装记录：下发成功后把 hitopId/version 写入已安装列表，
    // 避免返回详情页时因查不到安装记录而显示“未安装/安装中100%”。
    @try {
        NSString *hitopId = [model valueForKey:@"hitopId"];
        NSString *version = [model valueForKey:@"version"];
        if (hitopId.length && version.length) {
            NSMutableDictionary *list = [[self valueForKey:@"watchFaceInstalledList"] mutableCopy];
            if (!list) list = [NSMutableDictionary dictionary];
            [list setObject:version forKey:hitopId];
            [self setValue:list forKey:@"watchFaceInstalledList"];

            // 同时写入持久化 Store：getCurrentWatchFaceInfo -> watchFaceIdStore。
            // 该字段是本地表盘列表（逗号分隔 hitopId_version）的真实数据源，
            // 写内存字典只能撑本次运行，杀进程重开后仍会丢记录。
            NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
            NSMutableDictionary *info = [[ud objectForKey:@"getCurrentWatchFaceInfo"] mutableCopy];
            if (!info) info = [NSMutableDictionary dictionary];

            NSString *store = [info objectForKey:@"watchFaceIdStore"];
            if (![store isKindOfClass:[NSString class]]) store = @"";
            NSString *entry = [NSString stringWithFormat:@"%@_%@", hitopId, version];

            NSMutableArray<NSString *> *items = [[store componentsSeparatedByString:@","] mutableCopy];
            [items removeObject:@""];
            if (![items containsObject:entry]) {
                [items addObject:entry];
            }
            info[@"watchFaceIdStore"] = [items componentsJoinedByString:@","];
            // 把当前表盘也指向刚装上的表盘，避免“当前表盘”字段仍是旧值。
            info[@"currentWatchFaceId"] = entry;

            // purchasedInfo 为空会导致会员表盘不进“已购买”列表，本地列表不显示。
            // 安装成功后把 entry 追加进 purchasedInfo 数组。
            id purchased = info[@"purchasedInfo"];
            NSMutableArray<NSString *> *purchasedItems = nil;
            if ([purchased isKindOfClass:[NSArray class]]) {
                purchasedItems = [purchased mutableCopy];
            } else {
                purchasedItems = [NSMutableArray array];
            }
            if (![purchasedItems containsObject:entry]) {
                [purchasedItems addObject:entry];
            }
            info[@"purchasedInfo"] = purchasedItems;

            // 清掉试用标记：把 hitopId 相关试用字段从 info 与全局 defaults 中移除，
            // 避免本地列表把它显示成“试用中”，试用倒计时到期后触发回滚。
            for (NSString *key in [info allKeys]) {
                NSString *lower = [key lowercaseString];
                if ([lower containsString:@"trial"] || [lower containsString:@"tryout"]) {
                    [info removeObjectForKey:key];
                }
            }
            for (NSString *key in [ud dictionaryRepresentation].allKeys) {
                NSString *lower = [key lowercaseString];
                if ([lower containsString:@"trial"] && [lower containsString:hitopId]) {
                    [ud removeObjectForKey:key];
                }
            }
            // 试用存储键：把该表盘从试用列表里剔除。
            // Frida 实测真实键名是 "trialstorage"（全小写 s），之前写成 trialStorage 打空了。
            NSArray<NSString *> *trialKeys = @[@"trialstorage", @"trialStorage"];
            for (NSString *tk in trialKeys) {
                id trialStore = [ud objectForKey:tk];
                if ([trialStore isKindOfClass:[NSDictionary class]]) {
                    NSMutableDictionary *ts = [trialStore mutableCopy];
                    [ts removeObjectForKey:hitopId];
                    [ud setObject:ts forKey:tk];
                } else if ([trialStore isKindOfClass:[NSArray class]]) {
                    NSMutableArray *ts = [trialStore mutableCopy];
                    [ts removeObject:hitopId];
                    [ud setObject:ts forKey:tk];
                }
            }

            [ud setObject:info forKey:@"getCurrentWatchFaceInfo"];
            // 立即落盘，防止进程被杀时 NSUserDefaults 尚未同步而丢记录。
            [ud synchronize];

            // 加入持久化保护列表：以后 buildAndSaveWatchFaceInfoDic 全量重建
            // watchFaceIdStore 时，会自动把这里登记的会员表盘补写回去，
            // 避免"安装成功 → 杀进程 → 试用中 → 表盘被清理/消失"。
            XHBProtectWatchFaceEntry(entry);
        }
    } @catch (NSException *exception) {}

    return result;
}

// 已安装列表重建入口：跑完原实现后，把被覆盖丢的保护表盘全部补写回
// watchFaceIdStore 并落盘。原方法签名无参、返回 id (Frida 实测 @16@0:8)。
- (id)xhb_buildAndSaveWatchFaceInfoDic {
    id result = [self xhb_buildAndSaveWatchFaceInfoDic];

    // 磁盘补写：重建会全量覆盖 getCurrentWatchFaceInfo.watchFaceIdStore，
    // 先把保护表盘补回磁盘，防止杀进程后记录丢失。
    XHBRestoreProtectedWatchFaces();

    // 关键修复：H5 本地列表拿到的不是磁盘，而是本方法返回的内存字典。
    // 原实现返回的字典里 watchFaceIdStore 仍是过滤前的 15 项（缺保护表盘），
    // 直接把保护表盘补进返回字典，让 H5 收到完整列表，不再落到"试用中"兜底。
    @try {
        if ([result isKindOfClass:[NSDictionary class]]) {
            NSMutableDictionary *dict = [result mutableCopy];
            NSString *store = dict[@"watchFaceIdStore"];
            if (![store isKindOfClass:[NSString class]]) store = @"";

            NSMutableArray<NSString *> *items = [[store componentsSeparatedByString:@","] mutableCopy];
            [items removeObject:@""];

            NSArray *saved = [[NSUserDefaults standardUserDefaults] arrayForKey:kXHBProtectedWatchFacesKey];
            if ([saved isKindOfClass:[NSArray class]] && saved.count > 0) {
                BOOL changed = NO;
                for (NSString *entry in saved) {
                    if ([entry isKindOfClass:[NSString class]] && entry.length > 0 && ![items containsObject:entry]) {
                        [items addObject:entry];
                        changed = YES;
                    }
                }
                if (changed) {
                    dict[@"watchFaceIdStore"] = [items componentsJoinedByString:@","];
                    result = dict;
                }
            }
        }
    } @catch (NSException *exception) {}

    return result;
}

// 设为当前表盘入口。原实现内部对试用状态（operate:6）会调 cancelTryOutWatchFace 而不下发，
// 导致点“设为当前表盘”无任何效果。先跑原实现保持正常分支行为，再对保护列表里的
// 会员表盘手动补调 transmitIOSSetDefault:hitopId:version: 强制下发，绕过试用判定。
- (void)xhb_setDefaultWatchFace:(id)params {
    [self xhb_setDefaultWatchFace:params];

    @try {
        if (![params isKindOfClass:[NSDictionary class]]) return;
        id hitopVal = params[@"hitopId"];
        id verVal = params[@"version"];
        if (![verVal isKindOfClass:[NSString class]] || ((NSString *)verVal).length == 0) return;

        NSString *hitopStr = nil;
        if ([hitopVal isKindOfClass:[NSNumber class]]) {
            hitopStr = [hitopVal stringValue];
        } else if ([hitopVal isKindOfClass:[NSString class]]) {
            hitopStr = hitopVal;
        }
        if (hitopStr.length == 0) return;

        NSArray *saved = [[NSUserDefaults standardUserDefaults] arrayForKey:kXHBProtectedWatchFacesKey];
        if (![saved isKindOfClass:[NSArray class]] || saved.count == 0) return;

        BOOL protected = NO;
        NSString *prefix = [hitopStr stringByAppendingString:@"_"];
        for (id entry in saved) {
            if ([entry isKindOfClass:[NSString class]] && [(NSString *)entry hasPrefix:prefix]) {
                protected = YES;
                break;
            }
        }
        if (!protected) return;

        // 真正下发点到手表的方法在 HWWatchFaceManager 上（实测对已购表盘调用可立即切换）：
        //   - doSendSetWatchFace:version:operate:width:height:syncType:sign:
        //   参数实测（免费/已购表盘成功切换时的真实值）：
        //   hitopId(字符串) / version(字符串) / operate=1 / width=0 / height=0 / syncType=0 / sign=nil
        // 原 setDefaultWatchFace 对会员表盘走 cancel 分支，从不调用它，所以补一次。
        Class managerCls = NSClassFromString(@"HWWatchFaceManager");
        if (managerCls && [managerCls respondsToSelector:@selector(sharedInstance)]) {
            id manager = [managerCls performSelector:@selector(sharedInstance)];
            SEL sendSel = NSSelectorFromString(@"doSendSetWatchFace:version:operate:width:height:syncType:sign:");
            if (manager && [manager respondsToSelector:sendSel]) {
                ((void (*)(id, SEL, id, id, int, int, int, int, id))objc_msgSend)(manager,
                                                                                  sendSel,
                                                                                  hitopStr,
                                                                                  verVal,
                                                                                  1,
                                                                                  0,
                                                                                  0,
                                                                                  0,
                                                                                  nil);
            }
        }
    } @catch (NSException *exception) {}
}

// 取消试用入口：直接吞掉。setDefaultWatchFace 内部试用分支调它时不真正取消/回滚，
// 试用到期后表盘不会被清理，也不会被回滚成默认表盘。
- (void)xhb_cancelTryOutWatchFace:(id)params {
    // 不调原实现，取消动作无操作。
}

// 蓝牙下发 operate/sign 语义改写。IDA 静态反编译证据（0x10505e0f4 doSendSetWatchFace）：
//   7 参安装入口 applyWatchFaceResourceToAsset:...isTrial:isNeedSign: 硬编码 operate=5，
//   且 isTrial 参数根本没参与逻辑 —— 强改 isTrial=NO 无效，手表收到的仍是试用下发。
//   实测只改 operate=5->1 仍回滚：因为 sign 是试用 license 签名，手表端认 sign 不认 operate。
//   免费/已购表盘成功切换的真实报文是 operate=1,width=0,height=0,syncType=0,sign=nil。
// 因此：operate==5（试用下发）时，整体改写为免费/已购报文格式，其余值透传，
//   避免破坏删除(2)/同步等其它语义。
static NSMutableString *gXHBLogBuffer = nil;
static dispatch_queue_t gXHBLogQueue = NULL;

static void XHBLogInit(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        gXHBLogBuffer = [NSMutableString string];
        gXHBLogQueue = dispatch_queue_create("com.xhb.log.queue", DISPATCH_QUEUE_SERIAL);
    });
}

static void XHBLog(NSString *fmt, ...) {
    XHBLogInit();
    va_list args;
    va_start(args, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:args];
    va_end(args);
    dispatch_async(gXHBLogQueue, ^{
        @try {
            NSString *line = [NSString stringWithFormat:@"[%@] %@\n", [NSDate date], msg];
            if (gXHBLogBuffer.length > 65536) {
                [gXHBLogBuffer deleteCharactersInRange:NSMakeRange(0, gXHBLogBuffer.length / 2)];
            }
            [gXHBLogBuffer appendString:line];
            // 同步落盘，防止进程被杀丢日志
            NSString *path = @"/tmp/xhb_watchface.log";
            NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
            if (!fh) {
                [gXHBLogBuffer writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
            } else {
                [fh seekToEndOfFile];
                [fh writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
                [fh closeFile];
            }
        } @catch (NSException *e) {}
    });
}

static NSString *XHBGetLog(void) {
    @try {
        NSString *path = @"/tmp/xhb_watchface.log";
        NSString *content = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
        if (content.length > 0) {
            // 完整文件，只防极端超长；取末尾 2MB。
            if (content.length > 2 * 1024 * 1024) {
                content = [content substringFromIndex:content.length - 2 * 1024 * 1024];
            }
            return content;
        }
    } @catch (NSException *e) {}
    // 落盘失败时回退内存缓冲
    __block NSString *log = @"";
    if (!gXHBLogQueue) return @"";
    dispatch_sync(gXHBLogQueue, ^{
        log = [gXHBLogBuffer copy] ?: @"";
    });
    return log;
}

static NSString *XHBJSEscape(NSString *s) {
    if (!s) return @"\"\"";
    NSMutableString *m = [s mutableCopy];
    [m replaceOccurrencesOfString:@"\\" withString:@"\\\\" options:0 range:NSMakeRange(0, m.length)];
    [m replaceOccurrencesOfString:@"\"" withString:@"\\\"" options:0 range:NSMakeRange(0, m.length)];
    [m replaceOccurrencesOfString:@"\n" withString:@"\\n" options:0 range:NSMakeRange(0, m.length)];
    [m replaceOccurrencesOfString:@"\r" withString:@"\\r" options:0 range:NSMakeRange(0, m.length)];
    return [NSString stringWithFormat:@"\"%@\"", m];
}

- (void)xhb_doSendSetWatchFace:(id)hitopId version:(id)version operate:(int)operate width:(int)width height:(int)height syncType:(int)syncType sign:(id)sign {
    XHBLog(@"doSend HIT hitopId=%@ version=%@ operate=%d width=%d height=%d syncType=%d sign=%@",
           hitopId, version, operate, width, height, syncType, sign);
    int realOperate = (operate == 5) ? 1 : operate;
    int realWidth = (operate == 5) ? 0 : width;
    int realHeight = (operate == 5) ? 0 : height;
    int realSyncType = (operate == 5) ? 0 : syncType;
    id realSign = (operate == 5) ? nil : sign;
    XHBLog(@"doSend FIXED -> operate=%d width=%d height=%d syncType=%d sign=%@",
           realOperate, realWidth, realHeight, realSyncType, realSign);
    [self xhb_doSendSetWatchFace:hitopId version:version operate:realOperate width:realWidth height:realHeight syncType:realSyncType sign:realSign];
}

- (BOOL)xhb_isSupportedMemberSign {
    return YES;
}

- (void)xhb_recycleToPresetWatchFaceInfo {}
- (void)xhb_setDefaultWatchFaceWhenMembershipExpired {}
- (void)xhb_deleteMembershipFreeWatchFaceIfUserNotMember {}
- (void)xhb_deleteMembershipFreeIfUserNotMember {}
- (void)xhb_memberExpiredToTryoutWatchFaceInfo {}
- (void)xhb_memberExpiredToPayWatchFaceInfo {}

// 设备断开/手表回传触发的自动回收路径：一律禁止，避免后台静默回滚。
- (BOOL)xhb_isNeedCheckMemberSourceRecycleWhenDeviceDisconnection { return NO; }
- (void)xhb_handleMemberSourceRecycleWhenDeviceDisconnection {}
- (void)xhb_tryHandleTransmitDialRecycleResult:(id)info393 {}

// 会员过期表盘清理：返回空数组，让过期清理逻辑无对象可清。
// 原方法签名带 1 个参数，之前误写为无参，导致 swizzle 无法匹配。
- (id)xhb_getMemberExpiredWatchFaceIdStore:(id)arg { return @[]; }
- (void)xhb_transmitGetMemberExpiredWatchFaceIdStore {}

// 回收 ID 存储：回收 ID 恒为空，回收动作无目标。
- (id)xhb_recycleHitopid { return nil; }
- (void)xhb_setRecycleHitopid:(id)hitopId {}

// 安装入口强制非试用：bypass 安装一律按“正式会员”身份下发，
// 避免 licenseResp 被误判为试用 license 而带试用倒计时。
- (void)xhb_applyWatchFaceResourceToAsset:(id)asset version:(id)version width:(id)width height:(id)height isTrial:(BOOL)isTrial isNeedSign:(BOOL)isNeedSign {
    [self xhb_applyWatchFaceResourceToAsset:asset version:version width:width height:height isTrial:NO isNeedSign:isNeedSign];
}

// 6 参数安装入口（Frida 日志证实的真实安装链路）：
// 试用标记不在参数里，而在 model 的 isTrialWatchFace / isVipFree 里。
// 调原实现前把 model 的试用标记清零、会员免费标记置 YES，按正式会员下发。
- (void)xhb_applyWatchFaceResourceToAssetModel:(id)asset version:(id)version width:(id)width height:(id)height model:(id)model isNeedSign:(BOOL)isNeedSign {
    XHBLog(@"applyModel HIT model=%@ class=%@ keys=%@", model, NSStringFromClass([model class]), [model isKindOfClass:[NSDictionary class]] ? [(NSDictionary *)model allKeys] : @[]);
    @try {
        [model setValue:@NO forKey:@"isTrialWatchFace"];
        [model setValue:@YES forKey:@"isVipFree"];
        XHBLog(@"applyModel cleared isTrialWatchFace/isVipFree");
    } @catch (NSException *exception) {
        XHBLog(@"applyModel setValue EXC %@", exception);
    }
    [self xhb_applyWatchFaceResourceToAssetModel:asset version:version width:width height:height model:model isNeedSign:isNeedSign];
}

// HWWatchFaceDownloadModel 试用/会员标记：恒非试用 + 会员免费。
// 覆盖安装链路与本地列表判定（列表里"试用中"标签读的就是这两个字段）。
- (BOOL)xhb_isTrialWatchFace { return NO; }
- (void)xhb_setIsTrialWatchFace:(BOOL)trial {}
- (BOOL)xhb_isVipFree { return YES; }
- (void)xhb_setIsVipFree:(BOOL)vip {}

// 手表同步入口：强制 isTryOut=NO，重进本地表盘列表不再显示"试用中"。
- (void)xhb_handleWatchFaceInfo:(id)watchFaceInfo isPreset:(BOOL)isPreset hitopId:(id)hitopId version:(id)version installedWatchFaceArray:(id)ia presetWatchFaceArray:(id)pa installedWatchFaceIds:(id)ids presetWatchFaceIds:(id)pids isSupportDelete:(BOOL)del isGooglePreset:(BOOL)gp isSupportDIY:(BOOL)diy isTryOut:(BOOL)isTryOut installedWatchFaceInfoMDic:(id)dic {
    XHBLog(@"handleWFInfo HIT hitopId=%@ version=%@ isTryOut=%d watchFaceInfoClass=%@", hitopId, version, isTryOut, NSStringFromClass([watchFaceInfo class]));
    [self xhb_handleWatchFaceInfo:watchFaceInfo isPreset:isPreset hitopId:hitopId version:version installedWatchFaceArray:ia presetWatchFaceArray:pa installedWatchFaceIds:ids presetWatchFaceIds:pids isSupportDelete:del isGooglePreset:gp isSupportDIY:diy isTryOut:NO installedWatchFaceInfoMDic:dic];
}

// 试用机制：active 恒返回 NO，setActive: 置空，让 App 永不把会员表盘判为“试用中”。
- (BOOL)xhb_trialActive { return NO; }
- (void)xhb_trialSetActive:(id)active {}

// 试用过期通知：置空，不向手表下发“试用到期回滚默认表盘”通知。
- (void)xhb_notifyWatchExpireWithWatchname:(id)watchname {}

// WFTrialStorage 类方法 Hook：试用标记/到期清理的真实执行者。
// 实测类型编码：setActiveWithHitopid: v24@0:8@16；saveWatchThemeWithHitopid:trial:title: v40@0:8@16@24@32；
// removeExpiredWithForce: v20@0:8B16；trialInProgress/setTrialInProgress:/stillTrialInProgress 均为 BOOL。
+ (void)xhb_wftrialStorageSetActiveWithHitopid:(id)hitopid {}
+ (void)xhb_wftrialStorageSaveWatchThemeWithHitopid:(id)hitopid trial:(BOOL)trial title:(id)title {
    // 放行原实现（trial 强制 NO）：安装落库链路依赖它，置空会让安装流程停在“安装中100%”。
    [self xhb_wftrialStorageSaveWatchThemeWithHitopid:hitopid trial:NO title:title];
}
+ (BOOL)xhb_wftrialStorageTrialInProgress { return NO; }
+ (void)xhb_wftrialStorageSetTrialInProgress:(BOOL)inProgress {}
+ (BOOL)xhb_wftrialStorageStillTrialInProgress { return NO; }
+ (void)xhb_wftrialStorageRemoveExpiredWithForce:(BOOL)force {}
+ (void)xhb_wftrialStorageRemoveFromCacheWithId:(id)hitopid {}
+ (void)xhb_wftrialStoragePreRemove {}
+ (void)xhb_wftrialStorageRemovePendingNotifications {}

// WFTrialThemesInstallObserver 类方法 Hook：
// 安装/下载结果回调是安装流程闭环的关键，绝不能置空 —— 置空会让流程停在“安装中100%”，
// 资源永远传不到手表（实测：下载 100% 后无任何 install 回调、applyWatchFaceResource 0 次调用）。
// 这里只压制“试用”语义：saveWatchTheme 的 trial 强制 NO，安装/下载结果原样放行。
+ (void)xhb_observerTransmitInstallWatchFaceResultWithHitopid:(id)hitopid version:(id)version state:(id)state {
    [self xhb_observerTransmitInstallWatchFaceResultWithHitopid:hitopid version:version state:state];
}
+ (void)xhb_observerTransmitDownloadWatchFaceResultWithHitopid:(id)hitopid version:(id)version state:(id)state {
    [self xhb_observerTransmitDownloadWatchFaceResultWithHitopid:hitopid version:version state:state];
}
+ (void)xhb_observerSaveWatchThemeWithHitopid:(id)hitopid trial:(BOOL)trial title:(id)title {
    [self xhb_observerSaveWatchThemeWithHitopid:hitopid trial:NO title:title];
}
+ (void)xhb_observerRemoveExpiredWithForce:(BOOL)force {}
+ (void)xhb_observerRemoveFromCacheWithId:(id)hitopid {}

// ===== HWWatchFaceInteractor 试用状态方法（Frida 实测类型编码对齐）=====
// 策略：setter 置空（计时起点/计时器/试用标记都不产生）、
//       getter 返回 nil、BOOL 判断返回 NO、通知与计时入口置空。
- (void)xhb_getTrialRemainTime:(id)arg {}
- (void)xhb_setWatchFaceTrialInfo:(BOOL)isTrial hitopId:(id)hitopId version:(id)version width:(int)width heich:(int)heich {
    XHBLog(@"setTrialInfo HIT isTrial=%d hitopId=%@ version=%@", isTrial, hitopId, version);
}
- (void)xhb_setTrialDic:(id)dic {}
- (id)xhb_trialDic { return nil; }
- (void)xhb_removeTrialNotify {}
- (BOOL)xhb_tryoutWatchFaceIsInExpiredList:(id)arg { return NO; }
- (void)xhb_setTrialEndHitopId:(id)hitopId {}
- (id)xhb_trialEndHitopId { return nil; }
- (void)xhb_setTrialEndTime:(id)time {}
- (id)xhb_trialEndTime { return nil; }
- (void)xhb_setTrialTimer:(id)timer {}
- (id)xhb_trialTimer { return nil; }
- (void)xhb_setTrialHitopIdToDetail:(id)detail {}
- (id)xhb_trialHitopIdToDetail { return nil; }
- (void)xhb_setTempTrialDic:(id)dic {}
- (id)xhb_tempTrialDic { return nil; }
- (id)xhb_bluetoothTrialInfoDic { return nil; }
- (void)xhb_setBluetoothTrialInfoDic:(id)dic {}
- (void)xhb_watchfaceTrialToBuy:(id)arg {}
- (BOOL)xhb_tryoutWatchFaceIsInMemberExpiredWatchFaces:(id)arg { return NO; }
- (void)xhb_startTrialTime {}

@end

#pragma mark - Method Swizzling 入口 (+load)

static void XHBInstallVerifyHook(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        XHBLog(@"XHBInstallVerifyHook BEGIN");
        Class interactor = NSClassFromString(@"HWWatchFaceInteractor");
        XHBLog(@"interactor class = %@", interactor);
        SEL originalSelector = NSSelectorFromString(@"judgeIsVerifySignWith:operateType:verifyResult:");
        SEL replacementSelector = @selector(xhb_judgeIsVerifySignWith:operateType:verifyResult:);
        if (!interactor || !class_getInstanceMethod(interactor, originalSelector)) return;
        XHBSwizzleInstanceMethod(interactor, originalSelector, replacementSelector);

        // 已安装列表重建 Hook：手表蓝牙回传/资产同步会全量重建 watchFaceIdStore，
        // 把补写的会员表盘覆盖丢。重建结束后把保护列表补写回去。
        SEL buildOrig = NSSelectorFromString(@"buildAndSaveWatchFaceInfoDic");
        SEL buildSwiz = @selector(xhb_buildAndSaveWatchFaceInfoDic);
        if (class_getInstanceMethod(interactor, buildOrig)) {
            XHBSwizzleInstanceMethod(interactor, buildOrig, buildSwiz);
        }

        // 设为当前表盘 Hook：试用分支吞下发时，手动补发强制下发。
        SEL setDefOrig = NSSelectorFromString(@"setDefaultWatchFace:");
        SEL setDefSwiz = @selector(xhb_setDefaultWatchFace:);
        if (class_getInstanceMethod(interactor, setDefOrig)) {
            XHBSwizzleInstanceMethod(interactor, setDefOrig, setDefSwiz);
        }
        // 取消试用 Hook：吞掉取消动作，避免试用到期回滚/清理。
        SEL cancelOrig = NSSelectorFromString(@"cancelTryOutWatchFace:");
        SEL cancelSwiz = @selector(xhb_cancelTryOutWatchFace:);
        if (class_getInstanceMethod(interactor, cancelOrig)) {
            XHBSwizzleInstanceMethod(interactor, cancelOrig, cancelSwiz);
        }

        Class manager = NSClassFromString(@"HWWatchFaceManager");

        // 蓝牙下发 operate 改写 Hook：试用安装(5) -> 正式安装(1)。
        // 这是手表端不回滚、列表不显示"试用中"的关键，必须先于一切安装动作生效。
        SEL doSendOrig = NSSelectorFromString(@"doSendSetWatchFace:version:operate:width:height:syncType:sign:");
        SEL doSendSwiz = @selector(xhb_doSendSetWatchFace:version:operate:width:height:syncType:sign:);
        if (manager && class_getInstanceMethod(manager, doSendOrig)) {
            XHBSwizzleInstanceMethod(manager, doSendOrig, doSendSwiz);
        }

        // 会员签名支持性判断：真机返回 NO 时，App 启动会回滚会员表盘到默认表盘。
        // 与 memberStatus=1 保持一致，恒返回 YES。Interactor 与 Manager 都覆盖，
        // 防止任一类上存在同名方法却未被 Hook。
        SEL supportOrig = NSSelectorFromString(@"isSupportedMemberSign");
        SEL supportSwiz = @selector(xhb_isSupportedMemberSign);
        for (Class cls in @[ manager, interactor ]) {
            if (cls && class_getInstanceMethod(cls, supportOrig)) {
                XHBSwizzleInstanceMethod(cls, supportOrig, supportSwiz);
            }
        }

        // 回滚路径兜底：会员状态与签名支持已强制为“有效”，任何分支都不允许回收会员表盘。
        NSDictionary<NSString *, NSString *> *noopMap = @{
            @"recycleToPresetWatchFaceInfo": @"xhb_recycleToPresetWatchFaceInfo",
            @"setDefaultWatchFaceWhenMembershipExpired": @"xhb_setDefaultWatchFaceWhenMembershipExpired",
            @"deleteMembershipFreeWatchFaceIfUserNotMember": @"xhb_deleteMembershipFreeWatchFaceIfUserNotMember",
            @"deleteMembershipFreeIfUserNotMember": @"xhb_deleteMembershipFreeIfUserNotMember",
            @"memberExpiredToTryoutWatchFaceInfo": @"xhb_memberExpiredToTryoutWatchFaceInfo",
            @"memberExpiredToPayWatchFaceInfo": @"xhb_memberExpiredToPayWatchFaceInfo",
            @"isNeedCheckMemberSourceRecycleWhenDeviceDisconnection": @"xhb_isNeedCheckMemberSourceRecycleWhenDeviceDisconnection",
            @"handleMemberSourceRecycleWhenDeviceDisconnection": @"xhb_handleMemberSourceRecycleWhenDeviceDisconnection",
            @"tryHandleTransmitDialRecycleResult:info393:": @"xhb_tryHandleTransmitDialRecycleResult:",
            @"getMemberExpiredWatchFaceIdStore:": @"xhb_getMemberExpiredWatchFaceIdStore",
            @"transmitGetMemberExpiredWatchFaceIdStore": @"xhb_transmitGetMemberExpiredWatchFaceIdStore",
            @"recycleHitopid": @"xhb_recycleHitopid",
            @"setRecycleHitopid:": @"xhb_setRecycleHitopid:"
        };

        NSArray<NSString *> *noopClasses = @[@"HWWatchFaceInteractor", @"HWWatchFaceManager"];
        for (NSString *className in noopClasses) {
            Class cls = NSClassFromString(className);
            if (!cls) continue;
            [noopMap enumerateKeysAndObjectsUsingBlock:^(NSString *origName, NSString *swizName, BOOL *stop) {
                SEL origSel = NSSelectorFromString(origName);
                SEL swizSel = NSSelectorFromString(swizName);
                if (class_getInstanceMethod(cls, origSel)) {
                    XHBSwizzleInstanceMethod(cls, origSel, swizSel);
                }
            }];
        }

        // 安装入口强制非试用：bypass 安装一律按“正式会员”身份下发，
        // 避免 licenseResp 被误判为试用 license 而带试用倒计时。
        // 两个入口都覆盖：
        //   7 参入口 isTrial 是参数 -> 直接强改 NO；
        //   6 参入口 (Frida 日志证实的真实安装链路) isTrial 在 model 里 -> 清 model 标记。
        if (interactor) {
            SEL applyOrig = NSSelectorFromString(@"applyWatchFaceResourceToAsset:version:width:height:isTrial:isNeedSign:");
            SEL applySwiz = @selector(xhb_applyWatchFaceResourceToAsset:version:width:height:isTrial:isNeedSign:);
            if (class_getInstanceMethod(interactor, applyOrig)) {
                XHBSwizzleInstanceMethod(interactor, applyOrig, applySwiz);
            }
            SEL applyModelOrig = NSSelectorFromString(@"applyWatchFaceResourceToAsset:version:width:height:model:isNeedSign:");
            SEL applyModelSwiz = @selector(xhb_applyWatchFaceResourceToAssetModel:version:width:height:model:isNeedSign:);
            if (class_getInstanceMethod(interactor, applyModelOrig)) {
                XHBSwizzleInstanceMethod(interactor, applyModelOrig, applyModelSwiz);
            }
        }

        // HWWatchFaceDownloadModel 试用/会员标记：列表"试用中"标签与安装链路都读它。
        Class downloadModelCls = NSClassFromString(@"HWWatchFaceDownloadModel");
        if (downloadModelCls) {
            NSDictionary<NSString *, NSString *> *modelMap = @{
                @"isTrialWatchFace": @"xhb_isTrialWatchFace",
                @"setIsTrialWatchFace:": @"xhb_setIsTrialWatchFace:",
                @"isVipFree": @"xhb_isVipFree",
                @"setIsVipFree:": @"xhb_setIsVipFree:"
            };
            [modelMap enumerateKeysAndObjectsUsingBlock:^(NSString *origName, NSString *swizName, BOOL *stop) {
                SEL origSel = NSSelectorFromString(origName);
                SEL swizSel = NSSelectorFromString(swizName);
                if (class_getInstanceMethod(downloadModelCls, origSel)) {
                    XHBSwizzleInstanceMethod(downloadModelCls, origSel, swizSel);
                }
            }];
        }

        // 手表同步入口强制 isTryOut=NO：重进本地表盘列表不再显示"试用中"。
        if (interactor) {
            SEL handleOrig = NSSelectorFromString(@"handleWatchFaceInfo:isPreset:hitopId:version:installedWatchFaceArray:presetWatchFaceArray:installedWatchFaceIds:presetWatchFaceIds:isSupportDelete:isGooglePreset:isSupportDIY:isTryOut:installedWatchFaceInfoMDic:");
            SEL handleSwiz = @selector(xhb_handleWatchFaceInfo:isPreset:hitopId:version:installedWatchFaceArray:presetWatchFaceArray:installedWatchFaceIds:presetWatchFaceIds:isSupportDelete:isGooglePreset:isSupportDIY:isTryOut:installedWatchFaceInfoMDic:);
            if (class_getInstanceMethod(interactor, handleOrig)) {
                XHBSwizzleInstanceMethod(interactor, handleOrig, handleSwiz);
            }
        }

        // 试用链路 Hook：Trial.active / Trial.setActive: / WFTrialExpireNotification.notifyWatchExpireWithWatchname:
        // 防止会员表盘被降级成试用安装，试用到期后回滚默认表盘。
        Class trialCls = NSClassFromString(@"WatchFaceSDK.Trial");
        if (trialCls) {
            SEL activeOrig = NSSelectorFromString(@"active");
            SEL activeSwiz = @selector(xhb_trialActive);
            if (class_getInstanceMethod(trialCls, activeOrig)) {
                XHBSwizzleInstanceMethod(trialCls, activeOrig, activeSwiz);
            }
            SEL setActiveOrig = NSSelectorFromString(@"setActive:");
            SEL setActiveSwiz = @selector(xhb_trialSetActive:);
            if (class_getInstanceMethod(trialCls, setActiveOrig)) {
                XHBSwizzleInstanceMethod(trialCls, setActiveOrig, setActiveSwiz);
            }
        }
        Class trialNotifyCls = NSClassFromString(@"WatchFaceSDK.WFTrialExpireNotification");
        if (trialNotifyCls) {
            SEL notifyOrig = NSSelectorFromString(@"notifyWatchExpireWithWatchname:");
            SEL notifySwiz = @selector(xhb_notifyWatchExpireWithWatchname:);
            if (class_getInstanceMethod(trialNotifyCls, notifyOrig)) {
                XHBSwizzleInstanceMethod(trialNotifyCls, notifyOrig, notifySwiz);
            }
        }

        // WFTrialStorage 类方法 Hook：试用标记/到期清理的真实执行者（Frida 实测均为类方法）。
        Class trialStorageCls = NSClassFromString(@"WatchFaceSDK.WFTrialStorage");
        if (trialStorageCls) {
            NSDictionary<NSString *, NSString *> *storageMap = @{
                @"setActiveWithHitopid:": @"xhb_wftrialStorageSetActiveWithHitopid:",
                @"saveWatchThemeWithHitopid:trial:title:": @"xhb_wftrialStorageSaveWatchThemeWithHitopid:trial:title:",
                @"trialInProgress": @"xhb_wftrialStorageTrialInProgress",
                @"setTrialInProgress:": @"xhb_wftrialStorageSetTrialInProgress:",
                @"stillTrialInProgress": @"xhb_wftrialStorageStillTrialInProgress",
                @"removeExpiredWithForce:": @"xhb_wftrialStorageRemoveExpiredWithForce:",
                @"removefromCacheWithId:": @"xhb_wftrialStorageRemoveFromCacheWithId:",
                @"preRemove": @"xhb_wftrialStoragePreRemove",
                @"removePendingNotifications": @"xhb_wftrialStorageRemovePendingNotifications"
            };
            [storageMap enumerateKeysAndObjectsUsingBlock:^(NSString *origName, NSString *swizName, BOOL *stop) {
                SEL origSel = NSSelectorFromString(origName);
                SEL swizSel = NSSelectorFromString(swizName);
                if (class_getClassMethod(trialStorageCls, origSel)) {
                    XHBSwizzleClassMethod(trialStorageCls, origSel, swizSel);
                }
            }];
        }

        // WFTrialThemesInstallObserver 类方法 Hook：安装/下载结果不再以“试用”身份落库。
        Class trialObserverCls = NSClassFromString(@"WatchFaceSDK.WFTrialThemesInstallObserver");
        if (trialObserverCls) {
            NSDictionary<NSString *, NSString *> *observerMap = @{
                @"transmitInstallWatchFaceResultWithHitopid:version:state:": @"xhb_observerTransmitInstallWatchFaceResultWithHitopid:version:state:",
                @"transmitDownloadWatchFaceResultWithHitopid:version:state:": @"xhb_observerTransmitDownloadWatchFaceResultWithHitopid:version:state:",
                @"saveWatchThemeWithHitopid:trial:title:": @"xhb_observerSaveWatchThemeWithHitopid:trial:title:",
                @"removeExpiredWithForce:": @"xhb_observerRemoveExpiredWithForce:",
                @"removefromCacheWithId:": @"xhb_observerRemoveFromCacheWithId:"
            };
            [observerMap enumerateKeysAndObjectsUsingBlock:^(NSString *origName, NSString *swizName, BOOL *stop) {
                SEL origSel = NSSelectorFromString(origName);
                SEL swizSel = NSSelectorFromString(swizName);
                if (class_getClassMethod(trialObserverCls, origSel)) {
                    XHBSwizzleClassMethod(trialObserverCls, origSel, swizSel);
                }
            }];
        }

        // HWWatchFaceInteractor 试用状态方法 Hook（Frida 实测类型编码已对齐）。
        // setter 置空（计时起点/计时器/试用标记不产生）、getter 返回 nil、
        // BOOL 判断返回 NO、通知与计时入口置空 —— 多层阻断试用回滚。
        if (interactor) {
            NSDictionary<NSString *, NSString *> *trialMap = @{
                @"getTrialRemainTime:": @"xhb_getTrialRemainTime:",
                @"setWatchFaceTrialInfo:hitopId:version:width:heich:": @"xhb_setWatchFaceTrialInfo:hitopId:version:width:heich:",
                @"setTrialDic:": @"xhb_setTrialDic:",
                @"trialDic": @"xhb_trialDic",
                @"removeTrialNotify": @"xhb_removeTrialNotify",
                @"tryoutWatchFaceIsInExpiredList:": @"xhb_tryoutWatchFaceIsInExpiredList:",
                @"setTrialEndHitopId:": @"xhb_setTrialEndHitopId:",
                @"trialEndHitopId": @"xhb_trialEndHitopId",
                @"setTrialEndTime:": @"xhb_setTrialEndTime:",
                @"trialEndTime": @"xhb_trialEndTime",
                @"setTrialTimer:": @"xhb_setTrialTimer:",
                @"trialTimer": @"xhb_trialTimer",
                @"setTrialHitopIdToDetail:": @"xhb_setTrialHitopIdToDetail:",
                @"trialHitopIdToDetail": @"xhb_trialHitopIdToDetail",
                @"setTempTrialDic:": @"xhb_setTempTrialDic:",
                @"tempTrialDic": @"xhb_tempTrialDic",
                @"bluetoothTrialInfoDic": @"xhb_bluetoothTrialInfoDic",
                @"setBluetoothTrialInfoDic:": @"xhb_setBluetoothTrialInfoDic:",
                @"watchfaceTrialToBuy:": @"xhb_watchfaceTrialToBuy:",
                @"tryoutWatchFaceIsInMemberExpiredWatchFaces:": @"xhb_tryoutWatchFaceIsInMemberExpiredWatchFaces:",
                @"startTrialTime": @"xhb_startTrialTime"
            };
            [trialMap enumerateKeysAndObjectsUsingBlock:^(NSString *origName, NSString *swizName, BOOL *stop) {
                SEL origSel = NSSelectorFromString(origName);
                SEL swizSel = NSSelectorFromString(swizName);
                if (class_getInstanceMethod(interactor, origSel)) {
                    XHBSwizzleInstanceMethod(interactor, origSel, swizSel);
                }
            }];
        }
    });
}

static void XHBSwizzleInstanceMethod(Class cls, SEL origSel, SEL swizSel) {
    Method origMethod = class_getInstanceMethod(cls, origSel);
    Method swizMethod = class_getInstanceMethod(cls, swizSel);
    if (!origMethod || !swizMethod) {
        XHBLog(@"SWIZZLE FAIL cls=%@ orig=%@ swiz=%@ origMethod=%p swizMethod=%p",
               NSStringFromClass(cls), NSStringFromSelector(origSel), NSStringFromSelector(swizSel),
               origMethod, swizMethod);
        return;
    }
    if (class_addMethod(cls, origSel, method_getImplementation(swizMethod), method_getTypeEncoding(swizMethod))) {
        class_replaceMethod(cls, swizSel, method_getImplementation(origMethod), method_getTypeEncoding(origMethod));
    } else {
        method_exchangeImplementations(origMethod, swizMethod);
    }
    XHBLog(@"SWIZZLE OK cls=%@ orig=%@", NSStringFromClass(cls), NSStringFromSelector(origSel));
}

static void XHBSwizzleClassMethod(Class cls, SEL origSel, SEL swizSel) {
    Class metaCls = object_getClass(cls);
    XHBSwizzleInstanceMethod(metaCls, origSel, swizSel);
}

@interface NSURLSessionConfiguration (XHBHook)
@end

@implementation NSURLSessionConfiguration (XHBHook)

+ (NSURLSessionConfiguration *)xhb_defaultSessionConfiguration {
    NSURLSessionConfiguration *cfg = [self xhb_defaultSessionConfiguration];
    NSMutableArray *protocols = [cfg.protocolClasses mutableCopy] ?: [NSMutableArray array];
    if (![protocols containsObject:[XHBURLProtocol class]]) {
        [protocols insertObject:[XHBURLProtocol class] atIndex:0];
        cfg.protocolClasses = protocols;
    }
    return cfg;
}

+ (NSURLSessionConfiguration *)xhb_ephemeralSessionConfiguration {
    NSURLSessionConfiguration *cfg = [self xhb_ephemeralSessionConfiguration];
    NSMutableArray *protocols = [cfg.protocolClasses mutableCopy] ?: [NSMutableArray array];
    if (![protocols containsObject:[XHBURLProtocol class]]) {
        [protocols insertObject:[XHBURLProtocol class] atIndex:0];
        cfg.protocolClasses = protocols;
    }
    return cfg;
}

@end

@interface WKUserContentController (XHBHook)
@end

@implementation WKUserContentController (XHBHook)

- (instancetype)xhb_init {
    WKUserContentController *ucc = [self xhb_init];
    if (ucc) {
        XHBMessageHandler *handler = [[XHBMessageHandler alloc] init];
        [ucc addScriptMessageHandler:handler name:@"xhbSyncMeta"];
        [ucc addScriptMessageHandler:handler name:@"xhbGetLog"];
        WKUserScript *script = [[WKUserScript alloc] initWithSource:XHBInjectScriptSource()
                                                      injectionTime:WKUserScriptInjectionTimeAtDocumentStart
                                                   forMainFrameOnly:YES];
        [ucc addUserScript:script];
    }
    return ucc;
}

@end

__attribute__((constructor))
static void XHBPluginInit(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        XHBLog(@"XHBPluginInit constructor fired");
        [NSURLProtocol registerClass:[XHBURLProtocol class]];
        XHBInstallVerifyHook();
        XHBSwizzleClassMethod([NSURLSessionConfiguration class],
                              @selector(defaultSessionConfiguration),
                              @selector(xhb_defaultSessionConfiguration));
        XHBSwizzleClassMethod([NSURLSessionConfiguration class],
                              @selector(ephemeralSessionConfiguration),
                              @selector(xhb_ephemeralSessionConfiguration));
        XHBSwizzleInstanceMethod([WKUserContentController class],
                                 @selector(init),
                                 @selector(xhb_init));
    });
}
