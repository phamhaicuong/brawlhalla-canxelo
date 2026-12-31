// canxele_loader.mm — Brawlhalla iOS Native Host, Probe & Bot Bridge (Non-JB, No-JIT)
// Build: clang++ -arch arm64 -isysroot <iPhoneOS.sdk> -miphoneos-version-min=14.0
//        -dynamiclib -fobjc-arc -install_name @rpath/canxele_loader.dylib
//        -framework Foundation -framework UIKit -framework WebKit -framework GameController
//        -o canxele_loader.dylib canxele_loader.mm

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <WebKit/WebKit.h>
#import <GameController/GameController.h>
#import <objc/runtime.h>
#import <mach/mach.h>
#import <mach-o/dyld.h>
#import <mach-o/loader.h>
#import <dlfcn.h>
#import <stdint.h>
#import <stdlib.h>
#import <string.h>

// ============================================================================
// Safe Mach VM helpers (never crash on bad pointers)
// ============================================================================
static BOOL safe_vm_read(uint64_t addr, void *outBuf, size_t size) {
    if (!addr || !outBuf || size == 0 || size > (16 * 1024 * 1024)) return NO;
    vm_size_t outSize = 0;
    kern_return_t kr = vm_read_overwrite(
        mach_task_self(),
        (vm_address_t)addr,
        (vm_size_t)size,
        (vm_address_t)outBuf,
        &outSize
    );
    return (kr == KERN_SUCCESS && outSize == size);
}

static BOOL safe_vm_write(uint64_t addr, const void *inBuf, size_t size) {
    if (!addr || !inBuf || size == 0 || size > 4096) return NO;
    kern_return_t kr = vm_write(
        mach_task_self(),
        (vm_address_t)addr,
        (vm_offset_t)inBuf,
        (mach_msg_type_number_t)size
    );
    return (kr == KERN_SUCCESS);
}

typedef struct {
    uint64_t headerAddr;
    int64_t  slide;
    uint64_t textStart;
    uint64_t textSize;
    uint64_t dataStart;
    uint64_t dataSize;
    uint64_t dataConstStart;
    uint64_t dataConstSize;
} MainImageInfo;

static MainImageInfo get_main_image_info(void) {
    MainImageInfo info = {0};
    const struct mach_header_64 *hdr = (const struct mach_header_64 *)_dyld_get_image_header(0);
    int64_t slide = _dyld_get_image_vmaddr_slide(0);
    if (!hdr || hdr->magic != MH_MAGIC_64) return info;

    info.headerAddr = (uint64_t)hdr;
    info.slide = slide;

    const uint8_t *ptr = (const uint8_t *)(hdr + 1);
    for (uint32_t i = 0; i < hdr->ncmds; i++) {
        const struct load_command *lc = (const struct load_command *)ptr;
        if (lc->cmd == LC_SEGMENT_64) {
            const struct segment_command_64 *seg = (const struct segment_command_64 *)lc;
            uint64_t runtimeAddr = seg->vmaddr + (uint64_t)slide;
            if (strcmp(seg->segname, "__TEXT") == 0) {
                info.textStart = runtimeAddr;
                info.textSize  = seg->vmsize;
            } else if (strcmp(seg->segname, "__DATA") == 0) {
                info.dataStart = runtimeAddr;
                info.dataSize  = seg->vmsize;
            } else if (strcmp(seg->segname, "__DATA_CONST") == 0) {
                info.dataConstStart = runtimeAddr;
                info.dataConstSize  = seg->vmsize;
            }
        }
        ptr += lc->cmdsize;
    }
    return info;
}

static NSArray<NSString *> *scan_ascii_in_range(uint64_t start, uint64_t size, const char *needle, NSUInteger maxHits) {
    NSMutableArray<NSString *> *results = [NSMutableArray array];
    if (!start || !size || !needle) return results;
    size_t nlen = strlen(needle);
    if (nlen == 0 || nlen > size) return results;

    const size_t chunk = 512 * 1024;
    uint8_t *buf = (uint8_t *)malloc(chunk + nlen);
    if (!buf) return results;

    uint64_t offset = 0;
    while (offset < size && results.count < maxHits) {
        size_t toRead = (size_t)MIN((uint64_t)chunk, size - offset);
        if (safe_vm_read(start + offset, buf, toRead)) {
            uint8_t *p = buf;
            size_t rem = toRead;
            while (rem >= nlen && results.count < maxHits) {
                uint8_t *found = (uint8_t *)memmem(p, rem, needle, nlen);
                if (!found) break;
                uint64_t hitAddr = start + offset + (uint64_t)(found - buf);
                // Extract printable context around hit
                size_t ctxStart = (found - buf > 16) ? (size_t)(found - buf - 16) : 0;
                size_t ctxEnd   = MIN(toRead, (size_t)(found - buf + nlen + 32));
                NSMutableString *ctx = [NSMutableString string];
                for (size_t k = ctxStart; k < ctxEnd; k++) {
                    uint8_t c = buf[k];
                    [ctx appendFormat:@"%c", (c >= 32 && c <= 126) ? c : '.'];
                }
                [results addObject:[NSString stringWithFormat:@"0x%llx (%@)", hitAddr, ctx]];
                size_t step = (size_t)(found - p) + nlen;
                p += step;
                rem -= step;
            }
        }
        offset += (toRead > nlen) ? (toRead - nlen) : toRead;
    }
    free(buf);
    return results;
}

// ============================================================================
// Default embedded menu.html (auto-written to Documents/canxelo/menu.html)
// ============================================================================
static NSString *default_menu_html(void) {
    return @""
    "<!doctype html><html><head><meta charset='utf-8'>"
    "<meta name='viewport' content='width=device-width,initial-scale=1,maximum-scale=1,user-scalable=no'>"
    "<style>"
    "*{box-sizing:border-box;font-family:-apple-system,BlinkMacSystemFont,sans-serif;}"
    "body{margin:0;padding:10px;background:rgba(14,17,26,0.92);color:#e8eefc;font-size:12px;}"
    "h3{margin:0 0 8px 0;font-size:14px;color:#5eead4;display:flex;justify-content:space-between;align-items:center;}"
    ".grid{display:grid;grid-template-columns:1fr 1fr;gap:6px;margin-bottom:8px;}"
    "button{background:#1e293b;color:#f8fafc;border:1px solid #334155;border-radius:8px;padding:8px 6px;font-size:12px;font-weight:600;}"
    "button:active{background:#0ea5e9;color:#081018;}"
    "button.on{background:#10b981;color:#04150e;border-color:#34d399;}"
    "button.warn{background:#7f1d1d;border-color:#ef4444;}"
    "#log{background:#070a12;border:1px solid #1e293b;border-radius:8px;padding:6px;height:180px;overflow:auto;white-space:pre-wrap;font-family:ui-monospace,monospace;font-size:10px;color:#cbd5e1;}"
    "</style></head><body>"
    "<h3><span>Canxelo Brawlhalla v1</span><button onclick=\"send('hide')\" style='padding:3px 8px'>X</button></h3>"
    "<div class='grid'>"
    "<button onclick=\"send('dumpInfo')\">1. Dump Info & Views</button>"
    "<button onclick=\"send('scanBot')\">2. Scan Chosen/Bot</button>"
    "<button id='btnRec' onclick=\"toggleRec()\">3. Touch Log: OFF</button>"
    "<button onclick=\"send('testTap',{x:200,y:200})\">4. Test Native Tap</button>"
    "<button onclick=\"send('reload')\">Reload menu.html</button>"
    "<button class='warn' onclick=\"send('clearLog')\">Clear Log</button>"
    "</div>"
    "<div id='log'>[Ready] Tap buttons above. Logs auto-save to Documents/canxelo/probe.log</div>"
    "<script>"
    "var rec=false;"
    "function send(cmd,data){try{window.webkit.messageHandlers.canxeloBridge.postMessage(Object.assign({cmd:cmd},data||{}));}catch(e){append('ERR:'+e);}}"
    "function toggleRec(){rec=!rec;var b=document.getElementById('btnRec');b.innerText='3. Touch Log: '+(rec?'ON':'OFF');b.className=rec?'on':'';send('setTouchLog',{enabled:rec});}"
    "function append(s){var el=document.getElementById('log');el.textContent+=('\\n'+s);el.scrollTop=el.scrollHeight;}"
    "window.setCanxeloLog=function(s){var el=document.getElementById('log');el.textContent=s;el.scrollTop=el.scrollHeight;};"
    "</script></body></html>";
}

// ============================================================================
// Touch Observer (Swizzle UIApplication -sendEvent: for button coordinate logging)
// ============================================================================
static BOOL gTouchLogEnabled = NO;
static IMP  gOrigSendEvent   = NULL;

@interface CanxeloHost : NSObject <WKScriptMessageHandler>
+ (instancetype)sharedHost;
- (void)start;
- (void)appendLog:(NSString *)line;
- (void)logTouchEvent:(UIEvent *)event;
@end

static void canxelo_sendEvent(id self, SEL _cmd, UIEvent *event) {
    if (gTouchLogEnabled && event && event.type == UIEventTypeTouches) {
        [[CanxeloHost sharedHost] logTouchEvent:event];
    }
    if (gOrigSendEvent) {
        ((void (*)(id, SEL, UIEvent *))gOrigSendEvent)(self, _cmd, event);
    }
}

// ============================================================================
// CanxeloHost implementation
// ============================================================================
@interface CanxeloHost ()
@property (nonatomic, strong) UIButton *toggleBtn;
@property (nonatomic, strong) UIView   *panelView;
@property (nonatomic, strong) WKWebView *webView;
@property (nonatomic, strong) NSMutableArray<NSString *> *logLines;
@property (nonatomic, assign) BOOL uiInstalled;
@property (nonatomic, assign) BOOL hooksInstalled;
@end

@implementation CanxeloHost

+ (instancetype)sharedHost {
    static CanxeloHost *inst = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        inst = [[CanxeloHost alloc] init];
    });
    return inst;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _logLines = [NSMutableArray array];
    }
    return self;
}

- (NSURL *)canxeloDirURL {
    NSURL *docs = [[[NSFileManager defaultManager] URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask] firstObject];
    NSURL *dir  = [docs URLByAppendingPathComponent:@"canxelo" isDirectory:YES];
    [[NSFileManager defaultManager] createDirectoryAtURL:dir withIntermediateDirectories:YES attributes:nil error:nil];
    return dir;
}

- (NSURL *)menuFileURL {
    return [[self canxeloDirURL] URLByAppendingPathComponent:@"menu.html"];
}

- (NSURL *)logFileURL {
    return [[self canxeloDirURL] URLByAppendingPathComponent:@"probe.log"];
}

- (void)ensureDefaultMenu {
    NSURL *u = [self menuFileURL];
    if (![[NSFileManager defaultManager] fileExistsAtPath:u.path]) {
        [default_menu_html() writeToURL:u atomically:YES encoding:NSUTF8StringEncoding error:nil];
    }
}

- (void)appendLog:(NSString *)line {
    if (!line) return;
    NSDateFormatter *df = [[NSDateFormatter alloc] init];
    df.dateFormat = @"HH:mm:ss.SSS";
    NSString *tsLine = [NSString stringWithFormat:@"[%@] %@", [df stringFromDate:[NSDate date]], line];

    dispatch_async(dispatch_get_main_queue(), ^{
        [self.logLines addObject:tsLine];
        if (self.logLines.count > 400) {
            [self.logLines removeObjectsInRange:NSMakeRange(0, self.logLines.count - 400)];
        }
        NSString *full = [self.logLines componentsJoinedByString:@"\n"];
        [full writeToURL:[self logFileURL] atomically:YES encoding:NSUTF8StringEncoding error:nil];

        if (self.webView) {
            NSData *json = [NSJSONSerialization dataWithJSONObject:@[full] options:0 error:nil];
            if (json) {
                NSString *jsArg = [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding];
                NSString *js = [NSString stringWithFormat:@"window.setCanxeloLog && window.setCanxeloLog((%@)[0]);", jsArg];
                [self.webView evaluateJavaScript:js completionHandler:nil];
            }
        }
    });
}

- (UIWindow *)activeKeyWindow {
    if (@available(iOS 13.0, *)) {
        for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
            if (scene.activationState == UISceneActivationStateForegroundActive && [scene isKindOfClass:[UIWindowScene class]]) {
                UIWindowScene *ws = (UIWindowScene *)scene;
                for (UIWindow *w in ws.windows) {
                    if (w.isKeyWindow) return w;
                }
                if (ws.windows.firstObject) return ws.windows.firstObject;
            }
        }
    }
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    return [UIApplication sharedApplication].keyWindow ?: [UIApplication sharedApplication].windows.firstObject;
#pragma clang diagnostic pop
}

- (void)installHooks {
    if (self.hooksInstalled) return;
    self.hooksInstalled = YES;
    Method m = class_getInstanceMethod([UIApplication class], @selector(sendEvent:));
    if (m) {
        gOrigSendEvent = method_setImplementation(m, (IMP)canxelo_sendEvent);
        [self appendLog:@"[HOOK] UIApplication sendEvent: hooked (safe observer)"];
    }
}

- (void)start {
    [self ensureDefaultMenu];
    MainImageInfo info = get_main_image_info();
    [self appendLog:[NSString stringWithFormat:@"[INIT] Brawlhalla loader ready | base=0x%llx slide=0x%llx", info.headerAddr, (uint64_t)info.slide]];
    [self installHooks];
    [self scheduleUIInstall];
}

- (void)scheduleUIInstall {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [self tryInstallUI];
    });
}

- (void)tryInstallUI {
    if (self.uiInstalled) return;
    UIWindow *win = [self activeKeyWindow];
    if (!win) {
        [self scheduleUIInstall];
        return;
    }
    self.uiInstalled = YES;

    // Floating draggable button
    UIButton *btn = [UIButton buttonWithType:UIButtonTypeCustom];
    btn.frame = CGRectMake(24, 60, 44, 44);
    btn.layer.cornerRadius = 22;
    btn.backgroundColor = [UIColor colorWithRed:0.06 green:0.72 blue:0.51 alpha:0.88];
    [btn setTitle:@"CX" forState:UIControlStateNormal];
    btn.titleLabel.font = [UIFont boldSystemFontOfSize:14];
    [btn setTitleColor:[UIColor blackColor] forState:UIControlStateNormal];
    btn.layer.zPosition = 99999;
    [btn addTarget:self action:@selector(togglePanel) forControlEvents:UIControlEventTouchUpInside];
    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handlePan:)];
    [btn addGestureRecognizer:pan];
    [win addSubview:btn];
    self.toggleBtn = btn;

    // Menu panel with WKWebView
    CGFloat pw = MIN(340.0, win.bounds.size.width - 32.0);
    CGFloat ph = MIN(340.0, win.bounds.size.height - 60.0);
    UIView *panel = [[UIView alloc] initWithFrame:CGRectMake((win.bounds.size.width - pw) * 0.5, 40, pw, ph)];
    panel.backgroundColor = [UIColor clearColor];
    panel.layer.cornerRadius = 12;
    panel.clipsToBounds = YES;
    panel.layer.zPosition = 99998;
    panel.hidden = YES;

    WKWebViewConfiguration *cfg = [[WKWebViewConfiguration alloc] init];
    [cfg.userContentController addScriptMessageHandler:self name:@"canxeloBridge"];
    WKWebView *wv = [[WKWebView alloc] initWithFrame:panel.bounds configuration:cfg];
    wv.opaque = NO;
    wv.backgroundColor = [UIColor clearColor];
    wv.scrollView.bounces = NO;
    wv.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [panel addSubview:wv];
    [win addSubview:panel];

    self.panelView = panel;
    self.webView   = wv;
    [self reloadMenu];
    [self appendLog:@"[UI] Floating button + menu panel attached"];
}

- (void)handlePan:(UIPanGestureRecognizer *)gr {
    UIView *v = gr.view;
    UIWindow *win = [self activeKeyWindow];
    if (!v || !win) return;
    CGPoint t = [gr translationInView:win];
    v.center = CGPointMake(
        MAX(24, MIN(win.bounds.size.width - 24, v.center.x + t.x)),
        MAX(24, MIN(win.bounds.size.height - 24, v.center.y + t.y))
    );
    [gr setTranslation:CGPointZero inView:win];
}

- (void)togglePanel {
    self.panelView.hidden = !self.panelView.hidden;
    if (!self.panelView.hidden) {
        [[self activeKeyWindow] bringSubviewToFront:self.panelView];
        [[self activeKeyWindow] bringSubviewToFront:self.toggleBtn];
    }
}

- (void)reloadMenu {
    [self ensureDefaultMenu];
    NSURL *u = [self menuFileURL];
    [self.webView loadFileURL:u allowingReadAccessToURL:[self canxeloDirURL]];
}

// ============================================================================
// Probes: Info / View Tree / Chosen Bot Scanner / Touch Logger
// ============================================================================
- (void)dumpViewTree:(UIView *)view depth:(int)depth out:(NSMutableArray<NSString *> *)out {
    if (!view || depth > 6) return;
    NSString *pad = [@"" stringByPaddingToLength:(NSUInteger)(depth * 2) withString:@" " startingAtIndex:0];
    CGRect f = view.frame;
    [out addObject:[NSString stringWithFormat:@"%@%@ (%.0f,%.0f %.0fx%.0f) layer=%@",
                    pad, NSStringFromClass([view class]), f.origin.x, f.origin.y, f.size.width, f.size.height,
                    NSStringFromClass([view.layer class])]];
    for (UIView *sub in view.subviews) {
        if (sub == self.panelView || sub == self.toggleBtn) continue;
        [self dumpViewTree:sub depth:depth + 1 out:out];
    }
}

- (void)cmdDumpInfo {
    MainImageInfo info = get_main_image_info();
    UIWindow *win = [self activeKeyWindow];
    UIScreen *scr = [UIScreen mainScreen];
    [self appendLog:[NSString stringWithFormat:@"[INFO] __TEXT=0x%llx (size 0x%llx) __DATA=0x%llx (size 0x%llx)",
                     info.textStart, info.textSize, info.dataStart, info.dataSize]];
    [self appendLog:[NSString stringWithFormat:@"[INFO] Screen=%.0fx%.0f scale=%.1f win=%.0fx%.0f",
                     scr.bounds.size.width, scr.bounds.size.height, scr.scale,
                     win.bounds.size.width, win.bounds.size.height]];
    [self appendLog:[NSString stringWithFormat:@"[INFO] GCControllers connected: %lu",
                     (unsigned long)[GCController controllers].count]];

    NSMutableArray<NSString *> *tree = [NSMutableArray array];
    [self dumpViewTree:win depth:0 out:tree];
    for (NSString *line in tree) {
        [self appendLog:[@"[VIEW] " stringByAppendingString:line]];
    }
}

- (void)cmdScanBot {
    [self appendLog:@"[SCAN] Scanning Brawlhalla __TEXT & __DATA for Chosen/Bot symbols..."];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        MainImageInfo info = get_main_image_info();
        NSArray<NSString *> *needles = @[
            @"BotDifficulty_Chosen",
            @"BotDifficultyFull_Chosen",
            @"UI_TrainingSettings_Trainer_Chosen",
            @"pChosenCtx",
            @"m_i16LastPositionChosen"
        ];
        for (NSString *n in needles) {
            NSArray *hitsT = scan_ascii_in_range(info.textStart, info.textSize, n.UTF8String, 5);
            for (NSString *h in hitsT) {
                [self appendLog:[NSString stringWithFormat:@"[SCAN __TEXT] %@ -> %@", n, h]];
            }
            NSArray *hitsD = scan_ascii_in_range(info.dataStart, info.dataSize, n.UTF8String, 5);
            for (NSString *h in hitsD) {
                [self appendLog:[NSString stringWithFormat:@"[SCAN __DATA] %@ -> %@", n, h]];
            }
        }
        [self appendLog:@"[SCAN] Done."];
    });
}

- (void)logTouchEvent:(UIEvent *)event {
    UIWindow *win = [self activeKeyWindow];
    for (UITouch *t in [event allTouches]) {
        if (t.view == self.toggleBtn || [t.view isDescendantOfView:self.panelView]) continue;
        if (t.phase == UITouchPhaseBegan || t.phase == UITouchPhaseEnded) {
            CGPoint pt = [t locationInView:win];
            [self appendLog:[NSString stringWithFormat:@"[TOUCH] phase=%ld pt=(%.1f, %.1f) view=%@",
                             (long)t.phase, pt.x, pt.y, NSStringFromClass([t.view class])]];
        }
    }
}

// ============================================================================
// JS -> Native bridge (canxeloBridge)
// ============================================================================
- (void)userContentController:(WKUserContentController *)userContentController
      didReceiveScriptMessage:(WKScriptMessage *)message {
    if (![message.body isKindOfClass:[NSDictionary class]]) return;
    NSDictionary *body = (NSDictionary *)message.body;
    NSString *cmd = body[@"cmd"];
    if (![cmd isKindOfClass:[NSString class]]) return;

    if ([cmd isEqualToString:@"hide"]) {
        self.panelView.hidden = YES;
    } else if ([cmd isEqualToString:@"reload"]) {
        [self appendLog:@"[UI] Reloading Documents/canxelo/menu.html"];
        [self reloadMenu];
    } else if ([cmd isEqualToString:@"clearLog"]) {
        [self.logLines removeAllObjects];
        [self appendLog:@"[LOG] Cleared"];
    } else if ([cmd isEqualToString:@"dumpInfo"]) {
        [self cmdDumpInfo];
    } else if ([cmd isEqualToString:@"scanBot"]) {
        [self cmdScanBot];
    } else if ([cmd isEqualToString:@"setTouchLog"]) {
        gTouchLogEnabled = [body[@"enabled"] boolValue];
        [self appendLog:[NSString stringWithFormat:@"[TOUCH] Logging = %@", gTouchLogEnabled ? @"ON" : @"OFF"]];
    } else if ([cmd isEqualToString:@"readMem"]) {
        uint64_t addr = [body[@"addr"] unsignedLongLongValue];
        NSUInteger len = MIN((NSUInteger)[body[@"len"] unsignedIntegerValue], (NSUInteger)256);
        uint8_t buf[256] = {0};
        if (safe_vm_read(addr, buf, len)) {
            NSMutableString *hex = [NSMutableString stringWithCapacity:len * 2];
            for (NSUInteger i = 0; i < len; i++) [hex appendFormat:@"%02x", buf[i]];
            [self appendLog:[NSString stringWithFormat:@"[MEM R] 0x%llx (%luB): %@", addr, (unsigned long)len, hex]];
        } else {
            [self appendLog:[NSString stringWithFormat:@"[MEM R] FAIL @ 0x%llx", addr]];
        }
    } else if ([cmd isEqualToString:@"writeMem"]) {
        uint64_t addr = [body[@"addr"] unsignedLongLongValue];
        NSString *hex = body[@"hex"];
        if ([hex isKindOfClass:[NSString class]] && hex.length >= 2 && hex.length % 2 == 0) {
            NSUInteger len = hex.length / 2;
            uint8_t *buf = (uint8_t *)malloc(len);
            for (NSUInteger i = 0; i < len; i++) {
                unsigned int v = 0;
                [[NSScanner scannerWithString:[hex substringWithRange:NSMakeRange(i * 2, 2)]] scanHexInt:&v];
                buf[i] = (uint8_t)v;
            }
            BOOL ok = safe_vm_write(addr, buf, len);
            free(buf);
            [self appendLog:[NSString stringWithFormat:@"[MEM W] 0x%llx (%luB): %@", addr, (unsigned long)len, ok ? @"OK" : @"FAIL"]];
        }
    } else if ([cmd isEqualToString:@"testTap"]) {
        CGFloat x = [body[@"x"] doubleValue];
        CGFloat y = [body[@"y"] doubleValue];
        UIWindow *win = [self activeKeyWindow];
        UIView *hit = [win hitTest:CGPointMake(x, y) withEvent:nil];
        [self appendLog:[NSString stringWithFormat:@"[TAP TEST] (%.1f, %.1f) hitView=%@",
                         x, y, NSStringFromClass([hit class])]];
    }
}

@end

// ============================================================================
// Entry point
// ============================================================================
__attribute__((constructor))
static void canxelo_brawlhalla_entry(void) {
    @autoreleasepool {
        [[CanxeloHost sharedHost] start];
    }
}
