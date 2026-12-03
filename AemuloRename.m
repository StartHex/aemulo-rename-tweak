// AemuloRename.m — Aemulo 2.0 卡片重命名（TrollStore 零依赖注入版）
//
// 目标 App：com.amywhile.Aemulo，2.0 build 1432
// 注入方式：dylib 放进 Payload/Aemulo.app/Frameworks/，主二进制加一条 LC_LOAD_DYLIB。
//
// 不依赖 CydiaSubstrate / ElleKit —— 只用 objc/runtime 的 method_setImplementation。
// 不 hook 任何 Swift 私有方法，只挂 UIViewController 的 viewDidLoad / viewDidAppear
// 这两个公开生命周期，然后在 Home 页导航栏塞一个「改名」按钮。
//
// 数据来源：/var/mobile/Containers/Shared/AppGroup/group.amywhile.aemulo/TagDatabase.sqlite3
// 主表：MiFareTagTable / EMVTagTable / AmiiboTagTable / NDEFTagTable /
//       GenericATag / GenericBTag / GenericFTag，都有 uuid + name 两列。

#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <sqlite3.h>

// 前向声明（v2 各函数与入口类被列表页提前引用）
@interface AGRenamEntry : NSObject
+ (instancetype)shared;
- (void)runDiag;
@end
static void AGDiag(void);
static void AGHud(NSString *msg);

// v3 前向声明
static void AGHookShortcutOnDelegate(id delegate);
static void AGRefreshQuickActions(void);

// v7 前向声明
static BOOL AGURLHookInstalled = NO;
static NSString *AGLastCrashSummary(void);

// 版本标记：CI 用它做硬断言，认版本别认文件大小
static NSString *const kAGVer = @"AG_VER_V1_v7";

static NSString *const kAGGroupID = @"group.amywhile.aemulo";
static NSString *const kAGDBName = @"TagDatabase.sqlite3";

#pragma mark - 数据库路径

// App Group 容器路径。entitlement 拿不到时退化为扫目录。
static NSString *AGDatabasePath(void) {
    static NSString *cached = nil;
    if (cached) return cached;

    NSFileManager *fm = [NSFileManager defaultManager];
    NSURL *group = [fm containerURLForSecurityApplicationGroupIdentifier:kAGGroupID];
    if (group) {
        NSString *p = [[group URLByAppendingPathComponent:kAGDBName] path];
        if ([fm fileExistsAtPath:p]) {
            cached = p;
            return cached;
        }
    }
    // 兜底：AppGroup 根目录下逐个找（进程有该 group 权限时才读得到）
    NSString *base = @"/var/mobile/Containers/Shared/AppGroup";
    for (NSString *sub in [fm contentsOfDirectoryAtPath:base error:NULL]) {
        NSString *p = [base stringByAppendingPathComponent:
                       [sub stringByAppendingPathComponent:kAGDBName]];
        if ([fm fileExistsAtPath:p]) {
            cached = p;
            return cached;
        }
    }
    NSLog(@"[AemuloRename] TagDatabase.sqlite3 not found");
    return nil;
}

#pragma mark - 数据库读写

static NSString *const kAGTables[] = {
    @"MiFareTagTable", @"EMVTagTable", @"AmiiboTagTable", @"NDEFTagTable",
    @"GenericATag", @"GenericBTag", @"GenericFTag",
};
static const NSUInteger kAGTableCount = sizeof(kAGTables) / sizeof(kAGTables[0]);

// 返回 @[@{table, uuid, name, uid}]，按名字排序。uid 有就带（hex 文本）。
static NSArray<NSDictionary *> *AGLoadCards(NSString *dbPath) {
    NSMutableArray *out = [NSMutableArray array];
    if (!dbPath) return out;

    sqlite3 *db = NULL;
    if (sqlite3_open_v2(dbPath.fileSystemRepresentation, &db,
                        SQLITE_OPEN_READONLY, NULL) != SQLITE_OK) {
        NSLog(@"[AemuloRename] open(readonly) failed: %s", sqlite3_errmsg(db));
        if (db) sqlite3_close(db);
        return out;
    }
    sqlite3_busy_timeout(db, 2000);

    for (NSUInteger i = 0; i < kAGTableCount; i++) {
        NSString *table = kAGTables[i];
        // hex(uid) 只在有 uid 列的表上成立，没有就退回两列
        NSString *sql = [NSString stringWithFormat:
                         @"SELECT uuid, name, hex(uid) FROM \"%@\" ORDER BY name COLLATE NOCASE", table];
        sqlite3_stmt *st = NULL;
        BOOL hasUID = YES;
        if (sqlite3_prepare_v2(db, sql.UTF8String, -1, &st, NULL) != SQLITE_OK) {
            hasUID = NO;
            sql = [NSString stringWithFormat:
                   @"SELECT uuid, name FROM \"%@\" ORDER BY name COLLATE NOCASE", table];
            if (sqlite3_prepare_v2(db, sql.UTF8String, -1, &st, NULL) != SQLITE_OK) continue;
        }
        while (sqlite3_step(st) == SQLITE_ROW) {
            const char *uuid = (const char *)sqlite3_column_text(st, 0);
            const char *name = (const char *)sqlite3_column_text(st, 1);
            const char *uid = hasUID ? (const char *)sqlite3_column_text(st, 2) : NULL;
            if (!uuid) continue;
            [out addObject:@{
                @"table": table,
                @"uuid": [NSString stringWithUTF8String:uuid],
                @"name": name ? [NSString stringWithUTF8String:name] : @"",
                @"uid": (uid && hasUID) ? [NSString stringWithUTF8String:uid] : @"",
            }];
        }
        sqlite3_finalize(st);
    }
    sqlite3_close(db);
    return out;
}

static BOOL AGRenameCard(NSString *dbPath, NSString *table, NSString *uuid, NSString *newName) {
    if (!dbPath.length || !table.length || !uuid.length) return NO;

    sqlite3 *db = NULL;
    if (sqlite3_open_v2(dbPath.fileSystemRepresentation, &db,
                        SQLITE_OPEN_READWRITE, NULL) != SQLITE_OK) {
        NSLog(@"[AemuloRename] open(readwrite) failed: %s", sqlite3_errmsg(db));
        if (db) sqlite3_close(db);
        return NO;
    }
    sqlite3_busy_timeout(db, 5000);

    // 表名来自上面的白名单常量（不是用户输入），可以直接拼
    NSString *sql = [NSString stringWithFormat:@"UPDATE \"%@\" SET name = ?1 WHERE uuid = ?2", table];
    sqlite3_stmt *st = NULL;
    BOOL ok = NO;
    if (sqlite3_prepare_v2(db, sql.UTF8String, -1, &st, NULL) == SQLITE_OK) {
        sqlite3_bind_text(st, 1, newName.UTF8String, -1, SQLITE_TRANSIENT);
        sqlite3_bind_text(st, 2, uuid.UTF8String, -1, SQLITE_TRANSIENT);
        int rc = sqlite3_step(st);
        ok = (rc == SQLITE_DONE) && (sqlite3_changes(db) > 0);
        if (!ok) NSLog(@"[AemuloRename] update rc=%d changes=%d err=%s",
                       rc, sqlite3_changes(db), sqlite3_errmsg(db));
        sqlite3_finalize(st);
    } else {
        NSLog(@"[AemuloRename] prepare failed: %s", sqlite3_errmsg(db));
    }
    sqlite3_close(db);
    return ok;
}

#pragma mark - 列表页

@interface AGCardListVC : UITableViewController
@property (nonatomic, strong) NSMutableArray<NSDictionary *> *cards;
@property (nonatomic, copy) NSString *dbPath;
@end

@implementation AGCardListVC

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"卡片改名";
    self.dbPath = AGDatabasePath();
    self.cards = [NSMutableArray array];

    UIRefreshControl *rc = [[UIRefreshControl alloc] init];
    [rc addTarget:self action:@selector(reload) forControlEvents:UIControlEventValueChanged];
    self.refreshControl = rc;

    self.navigationItem.rightBarButtonItems = @[
        [[UIBarButtonItem alloc] initWithTitle:@"诊断"
                                         style:UIBarButtonItemStylePlain
                                        target:[AGRenamEntry shared]
                                        action:@selector(runDiag)],
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone
                                                      target:self
                                                      action:@selector(done)],
    ];
    [self reload];
}

- (void)done {
    if (self.navigationController) [self.navigationController popViewControllerAnimated:YES];
    else [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)reload {
    self.cards = [AGLoadCards(self.dbPath) mutableCopy];
    [self.tableView reloadData];
    [self.refreshControl endRefreshing];
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return self.cards.count;
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (!self.dbPath) return @"找不到 TagDatabase.sqlite3，改名不可用。";
    if (!self.cards.count) return @"这张库里还没有卡片。";
    return @"点一行改名，立即写入数据库。Aemulo 列表若没刷新，重启 App 生效。";
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    static NSString *cid = @"AGCardCell";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:cid];
    if (!cell) cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle
                                            reuseIdentifier:cid];
    NSDictionary *c = self.cards[indexPath.row];
    cell.textLabel.text = c[@"name"];

    NSString *table = c[@"table"];
    NSString *shortTable = [table stringByReplacingOccurrencesOfString:@"TagTable" withString:@""];
    if ([table isEqualToString:@"GenericATag"]) shortTable = @"GenericA";
    if ([table isEqualToString:@"GenericBTag"]) shortTable = @"GenericB";
    if ([table isEqualToString:@"GenericFTag"]) shortTable = @"GenericF";

    NSString *uid = c[@"uid"];
    cell.detailTextLabel.text = uid.length
        ? [NSString stringWithFormat:@"%@ · %@", shortTable, uid]
        : shortTable;
    cell.detailTextLabel.textColor = [UIColor secondaryLabelColor];
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    NSDictionary *c = self.cards[indexPath.row];

    UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"重命名卡片"
                                                                message:c[@"uuid"]
                                                         preferredStyle:UIAlertControllerStyleAlert];
    [ac addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.text = c[@"name"];
        tf.clearButtonMode = UITextFieldViewModeWhileEditing;
        tf.placeholder = @"新名字";
    }];
    [ac addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];

    __weak typeof(self) weakSelf = self;
    __weak UIAlertController *weakAC = ac;
    [ac addAction:[UIAlertAction actionWithTitle:@"保存" style:UIAlertActionStyleDefault
                                        handler:^(UIAlertAction *a) {
        NSString *input = weakAC.textFields.firstObject.text ?: @"";
        NSString *name = [input stringByTrimmingCharactersInSet:
                          [NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (!name.length) return;

        BOOL ok = AGRenameCard(weakSelf.dbPath, c[@"table"], c[@"uuid"], name);
        if (!ok) {
            UIAlertController *err = [UIAlertController alertControllerWithTitle:@"写入失败"
                                                                        message:@"数据库可能被占用，下拉刷新后重试。"
                                                                 preferredStyle:UIAlertControllerStyleAlert];
            [err addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
            [weakSelf presentViewController:err animated:YES completion:nil];
            return;
        }
        NSMutableDictionary *m = [c mutableCopy];
        m[@"name"] = name;
        [weakSelf.cards replaceObjectAtIndex:indexPath.row withObject:m];
        [weakSelf.tableView reloadRowsAtIndexPaths:@[indexPath]
                                  withRowAnimation:UITableViewRowAnimationFade];
    }]];
    [self presentViewController:ac animated:YES completion:nil];
}

@end

#pragma mark - 入口

static UIViewController *AGTopViewController(void) {
    UIWindow *key = nil;
    for (UIWindow *w in UIApplication.sharedApplication.windows) {
        if (w.isKeyWindow) { key = w; break; }
    }
    UIViewController *vc = key.rootViewController;
    while (vc) {
        UIViewController *next = nil;
        if (vc.presentedViewController) next = vc.presentedViewController;
        else if ([vc isKindOfClass:[UINavigationController class]])
            next = ((UINavigationController *)vc).visibleViewController;
        else if ([vc isKindOfClass:[UITabBarController class]])
            next = ((UITabBarController *)vc).selectedViewController;
        if (!next || next == vc) break;
        vc = next;
    }
    return vc;
}

@implementation AGRenamEntry

+ (instancetype)shared {
    static AGRenamEntry *s = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [[AGRenamEntry alloc] init]; });
    return s;
}

- (void)open {
    UIViewController *top = AGTopViewController();
    if (!top) return;
    if ([top isKindOfClass:[AGCardListVC class]]) return;

    AGCardListVC *list = [[AGCardListVC alloc] initWithStyle:UITableViewStyleInsetGrouped];
    if (top.navigationController) {
        [top.navigationController pushViewController:list animated:YES];
    } else {
        UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:list];
        nav.modalPresentationStyle = UIModalPresentationFormSheet;
        [top presentViewController:nav animated:YES completion:nil];
    }
}

- (void)handleLongPress:(UILongPressGestureRecognizer *)g {
    if (g.state == UIGestureRecognizerStateBegan) [self open];
}

- (void)runDiag {
    AGDiag();
}

@end

#pragma mark - v2: HUD 提示

static void AGHud(NSString *msg) {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIWindow *window = UIApplication.sharedApplication.keyWindow;
        if (!window) return;
        CGFloat cw = window.bounds.size.width - 40;
        UILabel *lbl = [[UILabel alloc] init];
        lbl.text = msg;
        lbl.textColor = UIColor.whiteColor;
        lbl.font = [UIFont systemFontOfSize:13];
        lbl.numberOfLines = 4;
        [lbl sizeToFit];
        CGSize ls = lbl.frame.size;
        UIView *container = [[UIView alloc] initWithFrame:CGRectMake(20, 70, cw, ls.height + 18)];
        container.backgroundColor = [UIColor colorWithWhite:0.1 alpha:0.88];
        container.layer.cornerRadius = 12;
        lbl.frame = CGRectMake(14, 9, MIN(ls.width, cw - 28), ls.height);
        [container addSubview:lbl];
        container.alpha = 0;
        [window addSubview:container];
        [UIView animateWithDuration:0.25 animations:^{ container.alpha = 1; }];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [UIView animateWithDuration:0.3 animations:^{ container.alpha = 0; }
                completion:^(BOOL f) { [container removeFromSuperview]; }];
        });
    });
}

#pragma mark - v2: 诊断模式（URL 路由诊断 + 控件树）

static void AGWalkView(UIView *v, NSMutableString *out, int depth, int *count) {
    if (!v || depth > 10 || *count > 150) return;
    NSMutableString *line = [NSMutableString string];
    for (int i = 0; i < depth; i++) [line appendString:@"  "];
    [line appendFormat:@"%@", NSStringFromClass([v class])];
    if ([v isKindOfClass:[UILabel class]])
        [line appendFormat:@" [%@]", ((UILabel *)v).text ?: @""];
    if ([v isKindOfClass:[UITableViewCell class]]) {
        UITableViewCell *c = (UITableViewCell *)v;
        [line appendFormat:@" [text=%@ detail=%@]", c.textLabel.text ?: @"", c.detailTextLabel.text ?: @""];
    }
    if ([v isKindOfClass:[UIButton class]])
        [line appendFormat:@" <btn title=%@>", [((UIButton *)v) titleForState:UIControlStateNormal] ?: @""];
    if ([v isKindOfClass:[UIControl class]])
        [line appendFormat:@" <UIControl targets=%lu>", (unsigned long)[(UIControl *)v allTargets].count];
    if (v.gestureRecognizers.count)
        [line appendFormat:@" <%lu个手势>", (unsigned long)v.gestureRecognizers.count];
    [out appendFormat:@"%@\n", line];
    (*count)++;
    for (UIView *s in v.subviews) AGWalkView(s, out, depth + 1, count);
}

static void AGDumpNavButtons(UIViewController *vc, NSMutableString *out) {
    UINavigationItem *ni = vc.navigationItem;
    if (!ni) return;
    for (UIBarButtonItem *b in ni.rightBarButtonItems ?: @[])
        [out appendFormat:@"[右按钮] title=%@ action=%@ target=%@\n",
            b.title ?: @"(无)",
            b.action ? NSStringFromSelector(b.action) : @"(无)",
            b.target ? NSStringFromClass([(id)b.target class]) : @"(nil)"];
    for (UIBarButtonItem *b in ni.leftBarButtonItems ?: @[])
        [out appendFormat:@"[左按钮] title=%@ action=%@ target=%@\n",
            b.title ?: @"(无)",
            b.action ? NSStringFromSelector(b.action) : @"(无)",
            b.target ? NSStringFromClass([(id)b.target class]) : @"(nil)"];
}

// 诊断：应用已注册的 URL scheme（决定快捷指令能否用 URL 打开）+ 当前页控件树
static void AGDiag(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        NSMutableString *out = [NSMutableString string];
        [out appendFormat:@"=== AG DIAG %@ ===\n", [NSDate date]];
        [out appendFormat:@"插件版本: %@   openURL hook: %@\n",
            kAGVer, AGURLHookInstalled ? @"已安装" : @"未安装"];
        NSString *lc = AGLastCrashSummary();
        if (lc) [out appendFormat:@"上次异常: %@\n", lc];
        id urlTypes = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleURLTypes"];
        if (urlTypes) {
            [out appendString:@"已注册 schemes: "];
            for (NSDictionary *t in (NSArray *)urlTypes)
                for (NSString *s in t[@"CFBundleURLSchemes"] ?: @[])
                    [out appendFormat:@"%@ ", s];
            [out appendString:@"\n"];
        } else {
            [out appendString:@"已注册 schemes: (无 CFBundleURLTypes —— 快捷指令无法用 URL 打开本 App，"
                               "需要在 Info.plist 加 CFBundleURLTypes 注册 aemuloag)\n"];
        }
        UIViewController *top = AGTopViewController();
        [out appendFormat:@"Top VC: %@\n", NSStringFromClass([top class])];
        AGDumpNavButtons(top, out);
        UIView *root = top.view ?: UIApplication.sharedApplication.keyWindow.rootViewController.view;
        int count = 0;
        AGWalkView(root, out, 0, &count);
        [out appendFormat:@"(共 %u 项)\n", count];
        [[UIPasteboard generalPasteboard] setString:out];
        AGHud(@"诊断已复制到剪贴板");
    });
}

#pragma mark - v2: 自动模拟指定卡（快捷指令核心流程）

static UIViewController *AGHomeListVC(void) {
    UIViewController *top = AGTopViewController();
    if (!top) return nil;
    NSString *cls = NSStringFromClass([top class]);
    if ([cls containsString:@"HomeViewController"] || [cls containsString:@"TagList"]) return top;
    return nil;
}

static UITableView *AGFindTableView(UIView *v) {
    if ([v isKindOfClass:[UITableView class]]) return (UITableView *)v;
    for (UIView *s in v.subviews) {
        UITableView *r = AGFindTableView(s);
        if (r) return r;
    }
    return nil;
}

// 收集视图树里所有 UILabel 文本（自定义 cell 的 textLabel 是 nil，只能这么拿）
static void AGCollectLabels(UIView *v, NSMutableString *out) {
    if ([v isKindOfClass:[UILabel class]]) {
        NSString *t = ((UILabel *)v).text;
        if (t.length) {
            [out appendString:t];
            [out appendString:@" "];
        }
    }
    for (UIView *s in v.subviews) AGCollectLabels(s, out);
}

// 遍历首页列表数据源，找到名字匹配的卡片行并触发 didSelectRow（进入详情页）
static BOOL AGSelectTagRow(UIViewController *home, NSString *name) {
    UITableView *tv = nil;
    if ([home isKindOfClass:[UITableViewController class]])
        tv = ((UITableViewController *)home).tableView;
    if (!tv) tv = AGFindTableView(home.view);
    if (!tv || !tv.dataSource || !tv.delegate) return NO;

    id ds = tv.dataSource;
    SEL nrow = @selector(tableView:numberOfRowsInSection:);
    SEL cellAt = @selector(tableView:cellForRowAtIndexPath:);
    if (![ds respondsToSelector:nrow] || ![ds respondsToSelector:cellAt]) return NO;
    SEL dsel = @selector(tableView:didSelectRowAtIndexPath:);
    if (![tv.delegate respondsToSelector:dsel]) return NO;

    NSInteger sections = 1;
    SEL nsec = @selector(numberOfSectionsInTableView:);
    if ([ds respondsToSelector:nsec]) sections = [(id)ds numberOfSectionsInTableView:tv];

    for (NSInteger s = 0; s < sections; s++) {
        NSInteger rows = [(id)ds tableView:tv numberOfRowsInSection:s];
        for (NSInteger r = 0; r < rows; r++) {
            NSIndexPath *ip = [NSIndexPath indexPathForRow:r inSection:s];
            UITableViewCell *cell = [(id)ds tableView:tv cellForRowAtIndexPath:ip];
            if (!cell) continue;
            // 自定义 cell：把整棵子树的 UILabel 文本拼起来再匹配
            NSMutableString *t = [NSMutableString stringWithFormat:@"%@ %@",
                cell.textLabel.text ?: @"", cell.detailTextLabel.text ?: @""];
            AGCollectLabels(cell.contentView, t);
            if (name.length ? [t localizedCaseInsensitiveContainsString:name] : t.length) {
                @try {
                    [(id)tv.delegate tableView:tv didSelectRowAtIndexPath:ip];
                } @catch (NSException *e) {
                    NSLog(@"[AemuloRename] didSelectRow failed: %@", e);
                }
                return YES;
            }
        }
    }
    return NO;
}

// 等详情页出现后点右上角 Emulate 按钮
static void AGTapEmulate(NSString *name, int remaining) {
    UIViewController *top = AGTopViewController();
    NSString *cls = top ? NSStringFromClass([top class]) : @"";
    BOOL stillHome = [cls containsString:@"HomeViewController"] || [cls containsString:@"TagList"];
    if (stillHome || !top) {
        if (remaining > 0) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{ AGTapEmulate(name, remaining - 1); });
        } else {
            AGHud(@"模拟失败：详情页没打开");
        }
        return;
    }
    // 详情页：找右上角 Emulate 按钮
    UIBarButtonItem *target = nil;
    for (UIBarButtonItem *b in top.navigationItem.rightBarButtonItems ?: @[]) {
        NSString *t = (b.title ?: @"").lowercaseString;
        if ([t containsString:@"emul"]) { target = b; break; }
    }
    if (!target && (top.navigationItem.rightBarButtonItem))
        target = top.navigationItem.rightBarButtonItem;   // 只有一个右按钮就赌它
    if (target && target.action) {
        id tgt = target.target ?: top;
        SEL sel = target.action;
        if ([tgt respondsToSelector:sel]) {
            @try {
                void (*msg)(id, SEL, id) = (void (*)(id, SEL, id))objc_msgSend;
                msg(tgt, sel, target);
                AGHud([NSString stringWithFormat:@"已开始模拟「%@」", name]);
            } @catch (NSException *e) {
                NSLog(@"[AemuloRename] emulate action failed: %@", e);
            }
            return;
        }
    }
    if (remaining > 0) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ AGTapEmulate(name, remaining - 1); });
    } else {
        AGHud(@"详情页没找到 Emulate 按钮，请跑 diag 发剪贴板");
        AGDiag();
    }
}

static void AGEmulateFlow(NSString *name, int remaining) {
    UIViewController *home = AGHomeListVC();
    if (!home) {
        if (remaining > 0) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{ AGEmulateFlow(name, remaining - 1); });
        } else {
            AGHud(@"模拟失败：请先打开 Aemulo 首页");
        }
        return;
    }
    // 数据源可能异步加载，多试几轮（每轮 0.6s，最多约 12 次）
    if (!AGSelectTagRow(home, name)) {
        if (remaining > 0) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{ AGEmulateFlow(name, remaining - 1); });
        } else {
            AGHud([NSString stringWithFormat:@"首页没找到「%@」", name]);
            AGDiag();   // 列表结构诊断进剪贴板
        }
        return;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ AGTapEmulate(name, 15); });
}

#pragma mark - v7: 未捕获异常捕获（UIKit 抛异常杀进程前把原因写进 App Group，diag 可读）

static NSString *AGCrashLogPath(void) {
    NSString *db = AGDatabasePath();
    if (db) return [[db stringByDeletingLastPathComponent]
                    stringByAppendingPathComponent:@"AGCrash.txt"];
    return [NSTemporaryDirectory() stringByAppendingPathComponent:@"AGCrash.txt"];
}

static void AGUncaughtHandler(NSException *e) {
    @try {
        NSString *txt = [NSString stringWithFormat:@"%@\n%@\n%@\n--- stack ---\n%@",
                         [NSDate date], e.name,
                         e.reason ?: @"(no reason)",
                         [e.callStackSymbols componentsJoinedByString:@"\n"]];
        [txt writeToFile:AGCrashLogPath() atomically:YES
                encoding:NSUTF8StringEncoding error:NULL];
    } @catch (NSException *ignored) {}
}

static NSString *AGLastCrashSummary(void) {
    NSString *txt = [NSString stringWithContentsOfFile:AGCrashLogPath()
                                              encoding:NSUTF8StringEncoding error:NULL];
    if (!txt.length) return nil;
    NSArray *lines = [txt componentsSeparatedByCharactersInSet:
                      [NSCharacterSet newlineCharacterSet]];
    if (lines.count >= 3)
        return [NSString stringWithFormat:@"%@ | %@", lines[1] ?: @"", lines[2] ?: @""];
    return [txt substringToIndex:MIN((NSUInteger)200, txt.length)];
}

#pragma mark - v7: URL 路由（completionHandler 变体 + options 变体 + scene 兜底）

static IMP AGOrigOpenURLIMP = NULL;
static IMP AGOrigOpenURLCHIMP = NULL;

// host 路由：diag / emulate（两个 openURL 入口共用）
static void AGRouteURL(NSURL *url) {
    NSString *host = url.host.lowercaseString ?: @"";
    if ([host isEqualToString:@"diag"]) {
        @try {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(),
                           ^{ @try { AGDiag(); } @catch (NSException *e) {} });
        } @catch (NSException *e) {}
        return;
    }
    if ([host isEqualToString:@"emulate"]) {
        NSString *name = @"";
        @try {
            for (NSString *pair in [url.query componentsSeparatedByString:@"&"]) {
                if ([pair.lowercaseString hasPrefix:@"name="]) {
                    name = [pair substringFromIndex:5];
                    name = [name stringByRemovingPercentEncoding] ?: name;
                }
            }
        } @catch (NSException *e) {}
        // 冷启动要等 UI/数据就绪，1.8 秒后再起流程（内部自带轮询）
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.8 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(),
                       ^{ @try { AGEmulateFlow(name, 20); } @catch (NSException *e) {} });
        return;
    }
}

// options 变体（无 completion）
static BOOL AGMyOpenURL(id self, SEL _cmd, UIApplication *app, NSURL *url, NSDictionary *options) {
    // 先让应用自己的 openURL 逻辑完整跑完（冷启动时应用靠它初始化），再处理我们的 host
    BOOL origResult = YES;
    if (AGOrigOpenURLIMP) {
        origResult = ((BOOL (*)(id, SEL, UIApplication *, NSURL *, NSDictionary *))
                      AGOrigOpenURLIMP)(self, _cmd, app, url, options);
    }
    AGRouteURL(url);
    return origResult;
}

// completionHandler 变体：UIKit 解析冷启动 URL 优先找这个；
// 我们补方法时 completion 必须调，否则 UIKit 抛同样的异常
static BOOL AGMyOpenURLCH(id self, SEL _cmd, UIApplication *app, NSURL *url,
                          NSDictionary *options, void (^completion)(BOOL)) {
    BOOL origResult = YES;
    if (AGOrigOpenURLCHIMP) {
        // 原实现存在时由它负责调 completion
        origResult = ((BOOL (*)(id, SEL, UIApplication *, NSURL *, NSDictionary *,
                                void (^)(BOOL)))AGOrigOpenURLCHIMP)
                     (self, _cmd, app, url, options, completion);
    } else if (completion) {
        completion(YES);
    }
    AGRouteURL(url);
    return origResult;
}

// URL 处理器统一安装（幂等，可多处触发）
static void AGHookURLHandlers(id delegate) {
    if (!delegate) return;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Class cls = [delegate class];
        // UIKit 解析顺序：completionHandler 变体 > options 变体 > sourceApplication 变体
        SEL selCH = @selector(application:openURL:options:completionHandler:);
        Method mCH = class_getInstanceMethod(cls, selCH);
        if (mCH) {
            AGOrigOpenURLCHIMP = method_getImplementation(mCH);
            method_setImplementation(mCH, (IMP)AGMyOpenURLCH);
        } else {
            class_addMethod(cls, selCH, (IMP)AGMyOpenURLCH, "B@:@@@@?");
        }
        SEL sel = @selector(application:openURL:options:);
        Method m = class_getInstanceMethod(cls, sel);
        if (m) {
            AGOrigOpenURLIMP = method_getImplementation(m);
            method_setImplementation(m, (IMP)AGMyOpenURL);
        } else {
            class_addMethod(cls, sel, (IMP)AGMyOpenURL, "B@:@@@");
        }
        AGURLHookInstalled = YES;
        NSLog(@"[AemuloRename] v7 openURL handlers installed on %@", NSStringFromClass(cls));
    });
}

// setDelegate: 公共入口
static void (*AGOrigSetDelegate)(id, SEL, id);
static void AGMySetDelegate(id self, SEL _cmd, id delegate) {
    AGOrigSetDelegate(self, _cmd, delegate);
    AGHookURLHandlers(delegate);
    AGHookShortcutOnDelegate(delegate);
}

// 私有 _setDelegate: 入口（iOS 17 UIKit 初始化时可能走这个）
static void (*AGOrigPrivSetDelegate)(id, SEL, id);
static void AGMyPrivSetDelegate(id self, SEL _cmd, id delegate) {
    AGOrigPrivSetDelegate(self, _cmd, delegate);
    AGHookURLHandlers(delegate);
    AGHookShortcutOnDelegate(delegate);
}

// Scene 兜底：scene-based 应用的 URL 会路由到 scene delegate 的 scene:openURLContexts:
static void (*AGOrigSceneSetDelegate)(id, SEL, id);
static IMP AGOrigSceneOpenURLIMP = NULL;

static void AGMySceneOpenURLContexts(id self, SEL _cmd, id scene, NSSet *ctxs) {
    if (AGOrigSceneOpenURLIMP)
        ((void (*)(id, SEL, id, NSSet *))AGOrigSceneOpenURLIMP)(self, _cmd, scene, ctxs);
    for (UIOpenURLContext *c in ctxs) {
        @try { AGRouteURL(c.URL); } @catch (NSException *e) {}
    }
}

static void AGMySceneSetDelegate(id self, SEL _cmd, id delegate) {
    AGOrigSceneSetDelegate(self, _cmd, delegate);
    if (!delegate) return;
    static dispatch_once_t sOnce;
    dispatch_once(&sOnce, ^{
        Class cls = [delegate class];
        SEL sel = @selector(scene:openURLContexts:);
        Method m = class_getInstanceMethod(cls, sel);
        if (m) {
            AGOrigSceneOpenURLIMP = method_getImplementation(m);
            method_setImplementation(m, (IMP)AGMySceneOpenURLContexts);
        } else {
            class_addMethod(cls, sel, (IMP)AGMySceneOpenURLContexts, "v@:@@@");
        }
    });
}


#pragma mark - v3: 免注册触发（动态 Quick Action）+ 自动注册 scheme

// 动态 Quick Action：长按 Aemulo 图标出现「模拟：卡名」菜单。
// 不需要 Info.plist 注册任何东西，iOS 原生支持，重启 App 后仍在。
static void AGRefreshQuickActions(void) {
    @try {
        UIApplication *app = [UIApplication sharedApplication];
        if (!app) return;
        NSString *db = AGDatabasePath();
        if (!db) return;
        NSArray *cards = AGLoadCards(db);
        if (!cards.count) return;
        NSMutableArray *items = [NSMutableArray array];
        NSUInteger maxN = cards.count > 3 ? 3 : cards.count;   // 系统最多 4 个，留 1 给诊断
        for (NSUInteger i = 0; i < maxN; i++) {
            NSString *name = cards[i][@"name"];
            if (!name.length) continue;
            UIApplicationShortcutItem *it =
                [[UIApplicationShortcutItem alloc]
                    initWithType:[@"ag.emulate." stringByAppendingString:name]
                    localizedTitle:[NSString stringWithFormat:@"模拟：%@", name]
                    localizedSubtitle:@"Aemulo AG"
                    icon:[UIApplicationShortcutIcon iconWithType:
                          UIApplicationShortcutIconTypePlay]
                    userInfo:@{@"name": name}];
            [items addObject:it];
        }
        UIApplicationShortcutItem *diag =
            [[UIApplicationShortcutItem alloc]
                initWithType:@"ag.diag"
                localizedTitle:@"AG 诊断"
                localizedSubtitle:nil
                icon:[UIApplicationShortcutIcon iconWithType:
                      UIApplicationShortcutIconTypeBookmark]
                userInfo:nil];
        [items addObject:diag];
        app.shortcutItems = items;
    } @catch (NSException *e) {
        NSLog(@"[AemuloRename] quick actions failed: %@", e);
    }
}

static void AGHandleShortcutType(NSString *type) {
    if (!type.length) return;
    if ([type isEqualToString:@"ag.diag"]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ AGDiag(); });
        return;
    }
    if ([type hasPrefix:@"ag.emulate."]) {
        NSString *name = [type substringFromIndex:[@"ag.emulate." length]];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ AGEmulateFlow(name, 20); });
    }
}

// delegate 的 application:performActionForShortcutItem:completionHandler:
static IMP AGOrigPerformActionIMP = NULL;
static void AGMyPerformAction(id self, SEL _cmd, UIApplication *app,
                              UIApplicationShortcutItem *item,
                              void (^completion)(BOOL)) {
    AGHandleShortcutType(item.type);
    if (AGOrigPerformActionIMP) {
        ((void (*)(id, SEL, UIApplication *, UIApplicationShortcutItem *,
                   void (^)(BOOL)))AGOrigPerformActionIMP)
            (self, _cmd, app, item, completion);
    } else if (completion) {
        completion(YES);
    }
}

// 冷启动走 Quick Action 时，系统不回调 performActionForShortcutItem，
// 而是把 item 放进 didFinishLaunchingWithOptions 里
static IMP AGOrigDidFinishIMP = NULL;
static BOOL AGMyDidFinish(id self, SEL _cmd, UIApplication *app, NSDictionary *opts) {
    UIApplicationShortcutItem *it = opts[UIApplicationLaunchOptionsShortcutItemKey];
    if (it) AGHandleShortcutType(it.type);
    if (AGOrigDidFinishIMP) {
        return ((BOOL (*)(id, SEL, UIApplication *, NSDictionary *))AGOrigDidFinishIMP)
            (self, _cmd, app, opts);
    }
    return YES;
}

static void AGHookShortcutOnDelegate(id delegate) {
    if (!delegate) return;
    // v7：setDelegate: 和 _setDelegate: 两个入口都会调这里，必须幂等
    // （否则第二次会把 orig IMP 覆盖成自己的包装 → 无限递归）
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Class cls = [delegate class];
        SEL sel1 = @selector(application:performActionForShortcutItem:completionHandler:);
        Method m1 = class_getInstanceMethod(cls, sel1);
        if (m1) {
            AGOrigPerformActionIMP = method_getImplementation(m1);
            method_setImplementation(m1, (IMP)AGMyPerformAction);
        } else {
            class_addMethod(cls, sel1, (IMP)AGMyPerformAction, "v@:@@@?");
        }
        SEL sel2 = @selector(application:didFinishLaunchingWithOptions:);
        Method m2 = class_getInstanceMethod(cls, sel2);
        if (m2) {
            AGOrigDidFinishIMP = method_getImplementation(m2);
            method_setImplementation(m2, (IMP)AGMyDidFinish);
        } else {
            class_addMethod(cls, sel2, (IMP)AGMyDidFinish, "B@:@@@");
        }
    });
}


#pragma mark - swizzle（改名入口）

static void (*AGOrigViewDidLoad)(id, SEL);
static void (*AGOrigViewDidAppear)(id, SEL, BOOL);
static const void *kAGGestureKey = &kAGGestureKey;

static BOOL AGIsTagListController(UIViewController *vc) {
    NSString *cls = NSStringFromClass([vc class]);
    // Swift 类名可能是 _TtC6Aemulo18HomeViewController，也可能是 Aemulo.HomeViewController，
    // 两种都含这个子串
    return [cls containsString:@"HomeViewController"] || [cls containsString:@"TagList"];
}

static void AGInstallEntry(UIViewController *vc) {
    if (!AGIsTagListController(vc)) return;

    // v7 兜底：即使 setDelegate:/_setDelegate: 钩子路径都没触发，
    // 首页出现时也把 URL 处理器装上（dispatch_once 幂等，装过就跳过）
    AGHookURLHandlers(UIApplication.sharedApplication.delegate);

    // 每次出现都检查一遍：App 自己可能在 viewWillAppear 里重设 rightBarButtonItems
    NSArray *existing = vc.navigationItem.rightBarButtonItems ?: @[];
    for (UIBarButtonItem *i in existing) {
        if ([i.title isEqualToString:@"改名"]) return;
    }

    UIBarButtonItem *item = [[UIBarButtonItem alloc] initWithTitle:@"改名"
                                                             style:UIBarButtonItemStylePlain
                                                            target:[AGRenamEntry shared]
                                                            action:@selector(open)];
    NSMutableArray *items = [NSMutableArray arrayWithArray:existing];
    [items insertObject:item atIndex:0];
    vc.navigationItem.rightBarButtonItems = items;

    // v3：首页就绪时同步刷新动态 Quick Action（长按图标菜单）
    AGRefreshQuickActions();

    // 兜底入口：窗口上双指长按，导航栏被藏起来时也能进
    UIWindow *win = vc.view.window;
    if (win && !objc_getAssociatedObject(win, kAGGestureKey)) {
        objc_setAssociatedObject(win, kAGGestureKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        UILongPressGestureRecognizer *lp =
            [[UILongPressGestureRecognizer alloc] initWithTarget:[AGRenamEntry shared]
                                                          action:@selector(handleLongPress:)];
        lp.numberOfTouchesRequired = 2;
        lp.minimumPressDuration = 0.8;
        [win addGestureRecognizer:lp];
    }
}

static void AGViewDidLoad(id self, SEL _cmd) {
    AGOrigViewDidLoad(self, _cmd);
    if ([self isKindOfClass:[UIViewController class]]) AGInstallEntry((UIViewController *)self);
}

static void AGViewDidAppear(id self, SEL _cmd, BOOL animated) {
    AGOrigViewDidAppear(self, _cmd, animated);
    if ([self isKindOfClass:[UIViewController class]]) AGInstallEntry((UIViewController *)self);
}

__attribute__((constructor))
static void AGInit(void) {
    NSLog(@"[AemuloRename] loaded · %@ · substrate-free", kAGVer);

    Method m1 = class_getInstanceMethod([UIViewController class], @selector(viewDidLoad));
    if (m1) {
        AGOrigViewDidLoad = (void *)method_getImplementation(m1);
        method_setImplementation(m1, (IMP)AGViewDidLoad);
    }
    Method m2 = class_getInstanceMethod([UIViewController class], @selector(viewDidAppear:));
    if (m2) {
        AGOrigViewDidAppear = (void *)method_getImplementation(m2);
        method_setImplementation(m2, (IMP)AGViewDidAppear);
    }

    // v2：拦 delegate 的 openURL，实现 aemuloag://emulate?name=xxx / aemuloag://diag
    Method m3 = class_getInstanceMethod([UIApplication class], @selector(setDelegate:));
    if (m3) {
        AGOrigSetDelegate = (void (*)(id, SEL, id))method_getImplementation(m3);
        method_setImplementation(m3, (IMP)AGMySetDelegate);
    }
    // v7：私有 _setDelegate:（iOS 17 UIKit 初始化可能走这个，v6 只钩公共入口疑似漏网）
    SEL privSel = NSSelectorFromString(@"_setDelegate:");
    Method m4 = class_getInstanceMethod([UIApplication class], privSel);
    if (m4) {
        AGOrigPrivSetDelegate = (void (*)(id, SEL, id))method_getImplementation(m4);
        method_setImplementation(m4, (IMP)AGMyPrivSetDelegate);
    }
    // v7：scene delegate 兜底（scene-based 应用 URL 走 scene:openURLContexts:）
    Method m5 = class_getInstanceMethod([UIScene class], @selector(setDelegate:));
    if (m5) {
        AGOrigSceneSetDelegate = (void (*)(id, SEL, id))method_getImplementation(m5);
        method_setImplementation(m5, (IMP)AGMySceneSetDelegate);
    }
    // v7：未捕获异常捕获——下次再崩，diag 直接给出真实异常原因
    NSSetUncaughtExceptionHandler(AGUncaughtHandler);
}
