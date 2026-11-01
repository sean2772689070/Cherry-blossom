#import <AppKit/AppKit.h>
#import <FinderSync/FinderSync.h>
#include <pwd.h>
#include <unistd.h>
#include <fcntl.h>
#include <sys/stat.h>

@interface CherryFinderSync : FIFinderSync
@property NSDictionary *configuration;
@property NSMutableDictionary<NSNumber *, NSDictionary *> *commands;
@property NSArray<NSURL *> *contextFiles;
@property NSURL *contextDirectory;
@property NSInteger nextCommandTag;
@property uint64_t configInode;
@property int64_t configSeconds;
@property int64_t configNanos;
@end
@implementation CherryFinderSync
- (instancetype)init {
    self = [super init];
    if (self) {
        [self reload:nil];
        [[NSDistributedNotificationCenter defaultCenter] addObserver:self selector:@selector(reload:) name:@"local.sean.MiniCare.finderChanged" object:nil];
        [[NSWorkspace sharedWorkspace].notificationCenter addObserver:self selector:@selector(reload:) name:NSWorkspaceDidMountNotification object:nil];
        [[NSWorkspace sharedWorkspace].notificationCenter addObserver:self selector:@selector(reload:) name:NSWorkspaceDidUnmountNotification object:nil];
        NSLog(@"CherryFinder initialized");
    }
    return self;
}
- (NSDictionary *)readConfiguration:(NSString *)path {
    NSData *data = nil;
    int fd = open(path.fileSystemRepresentation, O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
    struct stat stamp;
    if (fd >= 0) {
        if (fstat(fd, &stamp) == 0 && S_ISREG(stamp.st_mode) && stamp.st_size <= 1048576) {
            NSFileHandle *handle = [[NSFileHandle alloc] initWithFileDescriptor:fd closeOnDealloc:NO];
            data = [handle readDataUpToLength:1048577 error:nil];
        }
        close(fd);
    }
    if (!data || data.length > 1048576) return nil;
    id value = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![value isKindOfClass:NSDictionary.class]) return nil;
    NSDictionary *config = value;
    if (config[@"schema"] && (![config[@"schema"] isKindOfClass:NSNumber.class] || [config[@"schema"] intValue] != 1)) return nil;
    if (config[@"enabled"] && ![config[@"enabled"] isKindOfClass:NSNumber.class]) return nil;
    for (NSString *key in @[@"fileTypes", @"applications", @"directories"]) {
        id entries = config[key];
        if (entries && (![entries isKindOfClass:NSArray.class] || [entries count] > 128)) return nil;
        for (id item in entries) {
            if (![item isKindOfClass:NSDictionary.class]) return nil;
            for (NSString *field in @[@"id", @"name"]) if (item[field] && ![item[field] isKindOfClass:NSString.class]) return nil;
            for (NSString *field in @[@"path", @"fileExtension", @"templatePath", @"openAppPath"]) if (item[field] && item[field] != NSNull.null && ![item[field] isKindOfClass:NSString.class]) return nil;
        }
    }
    for (NSString *key in @[@"actions", @"monitoredPaths"]) {
        id entries = config[key];
        if (entries && (![entries isKindOfClass:NSArray.class] || [entries count] > 128)) return nil;
        for (id item in entries) if (![item isKindOfClass:NSString.class]) return nil;
    }
    return config;
}
- (void)reload:(NSNotification *)notification {
    struct passwd *account = getpwuid(getuid());
    NSString *home = account ? [NSString stringWithUTF8String:account->pw_dir] : NSHomeDirectory();
    NSString *path = [home stringByAppendingPathComponent:@"Library/Application Support/MiniCare/Tools/finder.json"];
    struct stat stamp;
    if (!notification && self.configuration && lstat(path.fileSystemRepresentation, &stamp) == 0 && S_ISREG(stamp.st_mode) && self.configInode == stamp.st_ino && self.configSeconds == stamp.st_mtimespec.tv_sec && self.configNanos == stamp.st_mtimespec.tv_nsec) return;
    NSDictionary *value = [self readConfiguration:path];
    if (!value) value = [self readConfiguration:[path stringByAppendingString:@".last-good"]];
    if (value) {
        self.configuration = value;
        if (lstat(path.fileSystemRepresentation, &stamp) == 0) { self.configInode = stamp.st_ino; self.configSeconds = stamp.st_mtimespec.tv_sec; self.configNanos = stamp.st_mtimespec.tv_nsec; }
    } else if (!self.configuration) self.configuration = @{};
    NSMutableSet *roots = [NSMutableSet set];
    if ([self.configuration[@"enabled"] boolValue]) {
        for (NSString *rootPath in self.configuration[@"monitoredPaths"]) {
            if (![rootPath hasPrefix:@"/"]) continue;
            [roots addObject:[NSURL fileURLWithPath:rootPath]];
            if ([rootPath isEqual:@"/Volumes"]) for (NSURL *volume in [NSFileManager.defaultManager mountedVolumeURLsIncludingResourceValuesForKeys:nil options:0]) [roots addObject:volume];
        }
    }
    [FIFinderSyncController defaultController].directoryURLs = roots;
}
- (NSDictionary *)entry:(NSString *)identifier in:(NSString *)key {
    for (NSDictionary *value in self.configuration[key]) if ([value[@"id"] isEqual:identifier]) return value;
    return nil;
}
- (NSImage *)symbol:(NSString *)name {
    NSImage *image = [NSImage imageWithSystemSymbolName:name accessibilityDescription:nil];
    image.size = NSMakeSize(16, 16); return image;
}
- (NSMenuItem *)commandItem:(NSString *)title command:(NSString *)command {
    NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:title action:@selector(performTool:) keyEquivalent:@""];
    item.target = self; item.tag = ++self.nextCommandTag;
    self.commands[@(item.tag)] = @{@"command":command, @"files":self.contextFiles ?: @[], @"directory":self.contextDirectory ?: NSNull.null};
    return item;
}
- (void)add:(NSMenu *)menu title:(NSString *)title command:(NSString *)command symbol:(NSString *)symbol {
    NSMenuItem *item = [self commandItem:title command:command]; item.image = [self symbol:symbol]; [menu addItem:item];
}
- (NSMenuItem *)submenu:(NSString *)title symbol:(NSString *)symbol menu:(NSMenu *)menu {
    NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:title action:nil keyEquivalent:@""];
    item.image = [self symbol:symbol]; item.submenu = menu; return item;
}
- (NSMenu *)newFileMenu {
    NSMenu *menu = [[NSMenu alloc] initWithTitle:@"新建文件"];
    NSDictionary *names = @{@"txt":@"文本文档", @"md":@"Markdown 文档", @"json":@"JSON 文件", @"docx":@"Word 文档", @"xlsx":@"Excel 工作簿", @"pptx":@"PowerPoint 演示文稿"};
    NSDictionary *icons = @{@"txt":@"doc.text", @"md":@"text.document", @"json":@"curlybraces", @"docx":@"doc.richtext", @"xlsx":@"tablecells", @"pptx":@"rectangle.on.rectangle"};
    for (NSDictionary *type in self.configuration[@"fileTypes"]) {
        NSString *ext = [[type[@"fileExtension"] stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"."]] lowercaseString];
        NSString *title = [NSString stringWithFormat:@"%@ (.%@)", names[ext] ?: type[@"name"], ext];
        [self add:menu title:title command:[@"new-file:" stringByAppendingString:type[@"id"]] symbol:icons[ext] ?: @"doc"];
    }
    return menu;
}
- (NSMenu *)menuForMenuKind:(FIMenuKind)kind {
    [self reload:nil];
    if (![self.configuration[@"enabled"] boolValue]) return nil;
    if (!self.commands) self.commands = [NSMutableDictionary dictionary];
    if (self.commands.count > 2000) [self.commands removeAllObjects];
    FIFinderSyncController *controller = FIFinderSyncController.defaultController;
    BOOL background = kind == FIMenuKindContextualMenuForContainer;
    NSArray<NSURL *> *selected = controller.selectedItemURLs ?: @[];
    NSURL *target = controller.targetedURL;
    self.contextFiles = background ? @[] : selected;
    self.contextDirectory = target;
    NSMenu *menu = [[NSMenu alloc] initWithTitle:@"Cherry blossom"];
    if (background && target && [self.configuration[@"fileTypes"] count]) [menu addItem:[self submenu:@"新建文件" symbol:@"doc.badge.plus" menu:[self newFileMenu]]];
    NSMenu *tools = [[NSMenu alloc] initWithTitle:@"Cherry blossom"];
    NSArray *actions = self.configuration[@"actions"];
    BOOL hasSelection = self.contextFiles.count > 0;
    if (hasSelection && [actions containsObject:@"copy-path"]) [self add:tools title:self.contextFiles.count > 1 ? @"复制所选项目路径" : @"复制路径" command:@"action:copy-path" symbol:@"link"];
    for (NSDictionary *app in self.configuration[@"applications"]) {
        if (![NSFileManager.defaultManager fileExistsAtPath:app[@"path"]]) continue;
        if (!hasSelection && !target) continue;
        BOOL terminal = [[[NSURL fileURLWithPath:app[@"path"]] lastPathComponent] isEqual:@"Terminal.app"];
        if (!terminal && hasSelection) {
            NSSet *textTypes = [NSSet setWithArray:@[@"txt",@"md",@"json",@"swift",@"m",@"h",@"c",@"cpp",@"py",@"js",@"ts",@"tsx",@"jsx",@"html",@"css",@"sh",@"yaml",@"yml",@"toml",@"xml",@"csv",@"log",@"sql"]];
            BOOL editable = YES;
            for (NSURL *file in self.contextFiles) { NSNumber *folder=nil; [file getResourceValue:&folder forKey:NSURLIsDirectoryKey error:nil]; if (!folder.boolValue && file.pathExtension.length && ![textTypes containsObject:file.pathExtension.lowercaseString]) editable = NO; }
            if (!editable) continue;
        }
        NSString *title = terminal ? @"在终端中打开文件夹" : [NSString stringWithFormat:@"用 %@ 打开", app[@"name"]];
        NSMenuItem *item = [self commandItem:title command:[@"app:" stringByAppendingString:app[@"id"]]];
        item.image = [self symbol:terminal ? @"terminal" : @"chevron.left.forwardslash.chevron.right"]; [tools addItem:item];
    }
    if (hasSelection) {
        NSSet *extensions = [NSSet setWithArray:@[@"zip",@"7z",@"tar",@"gz",@"bz2",@"xz",@"tgz",@"tbz",@"tbz2",@"txz",@"rar",@"cab",@"iso",@"cpio",@"xar",@"lz",@"lzma",@"zst",@"001"]];
        BOOL archives = YES; for (NSURL *file in self.contextFiles) if (![extensions containsObject:file.pathExtension.lowercaseString]) archives = NO;
        if ([actions containsObject:@"archive-compress"] || (archives && [actions containsObject:@"archive-extract"])) {
            if (tools.numberOfItems) [tools addItem:NSMenuItem.separatorItem];
            if (archives && [actions containsObject:@"archive-extract"]) [self add:tools title:@"解压到当前文件夹" command:@"action:archive-extract" symbol:@"archivebox"];
            if ([actions containsObject:@"archive-compress"]) { [self add:tools title:@"压缩为 ZIP" command:@"action:archive-compress" symbol:@"doc.zipper"]; [self add:tools title:@"压缩选项…" command:@"action:archive-options" symbol:@"slider.horizontal.3"]; }
        }
    }
    NSMenu *directories = [[NSMenu alloc] initWithTitle:@"前往文件夹"];
    for (NSDictionary *directory in self.configuration[@"directories"]) {
        [self add:directories title:directory[@"name"] command:[@"common-dir:" stringByAppendingString:directory[@"id"]] symbol:@"folder"];
    }
    if (directories.numberOfItems) {
        [tools addItem:[self submenu:@"前往文件夹" symbol:@"folder" menu:directories]];
    }
    if (hasSelection) {
        BOOL allHidden = YES;
        for (NSURL *file in self.contextFiles) { NSNumber *hidden=nil; [file getResourceValue:&hidden forKey:NSURLIsHiddenKey error:nil]; if (!hidden.boolValue) allHidden = NO; }
        NSString *visibility = allHidden ? @"unhide" : @"hide";
        if ([actions containsObject:visibility]) [self add:tools title:allHidden ? @"取消隐藏" : @"隐藏所选项目" command:[@"action:" stringByAppendingString:visibility] symbol:allHidden ? @"eye" : @"eye.slash"];
        if ([actions containsObject:@"delete-direct"]) {
            if (tools.numberOfItems) [tools addItem:NSMenuItem.separatorItem];
            [self add:tools title:@"永久删除…" command:@"action:delete-direct" symbol:@"trash.slash"];
        }
    }
    if (tools.numberOfItems) [menu addItem:[self submenu:@"Cherry blossom" symbol:@"sparkles" menu:tools]];
    return menu.numberOfItems ? menu : nil;
}
- (void)performTool:(NSMenuItem *)sender {
    NSDictionary *request = self.commands[@(sender.tag)];
    NSString *command = request[@"command"];
    if (!command) return;
    NSURL *directory = request[@"directory"] == NSNull.null ? nil : request[@"directory"];
    NSArray<NSURL *> *files = request[@"files"];
    if ([command hasPrefix:@"app:"]) {
        NSDictionary *app = [self entry:[command substringFromIndex:4] in:@"applications"];
        if ([[[NSURL fileURLWithPath:app[@"path"]] lastPathComponent] isEqual:@"Terminal.app"]) {
            NSMutableOrderedSet *folders = [NSMutableOrderedSet orderedSet];
            for (NSURL *file in files) { NSNumber *isDirectory = nil; [file getResourceValue:&isDirectory forKey:NSURLIsDirectoryKey error:nil]; [folders addObject:isDirectory.boolValue ? file : file.URLByDeletingLastPathComponent]; }
            files = folders.array;
        }
        if (!files.count && directory) files = @[directory];
    }
    if ([command isEqual:@"action:copy-path"]) {
        NSMutableArray *paths = [NSMutableArray array]; for (NSURL *file in files) [paths addObject:file.path];
        [NSPasteboard.generalPasteboard clearContents]; [NSPasteboard.generalPasteboard setString:[paths componentsJoinedByString:@"\n"] forType:NSPasteboardTypeString]; return;
    }
    NSURLComponents *url = [NSURLComponents new]; url.scheme = @"cherry-tools"; url.host = @"finder";
    NSMutableArray *query = [NSMutableArray arrayWithObject:[NSURLQueryItem queryItemWithName:@"command" value:command]];
    if (directory) [query addObject:[NSURLQueryItem queryItemWithName:@"directory" value:directory.path]];
    NSUInteger count = 0; for (NSURL *file in files) { if (++count > 200) break; [query addObject:[NSURLQueryItem queryItemWithName:@"path" value:file.path]]; }
    url.queryItems = query; if (url.URL) [NSWorkspace.sharedWorkspace openURL:url.URL];
}
@end
