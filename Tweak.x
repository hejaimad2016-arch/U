// Manual folder order for Goodnotes, and a hidden New button. Display-only: cells keep their real index paths and only
// trade positions, so tap, menu, selection and drag still act on the folder you see.
#import <UIKit/UIKit.h>
#import <objc/runtime.h>

@interface GSCData : NSObject  // Library.swift
+ (NSArray<NSArray<NSDictionary<NSString *, NSString *> *> *> *)gscSections:(NSObject *)view;
+ (NSArray<NSNumber *> *)gscSlots:(NSArray<NSString *> *)ids order:(NSArray<NSString *> *)order;
+ (NSArray<NSString *> *)gscMoved:(NSString *)moving to:(NSString *)target after:(BOOL)after
                            drawn:(NSArray<NSString *> *)drawn order:(NSArray<NSString *> *)order;
+ (NSString *)gscDump:(NSObject *)view;
@end

@interface GSCFoldersViewController : UIViewController
@end
@interface GSCFoldersCollectionView : UICollectionView
@end

// What differs from Goodnotes: items drawn somewhere else (and the reverse), and hidden items.
@interface GSCMap : NSObject
@property (nonatomic, strong) NSMutableDictionary<NSIndexPath *, NSIndexPath *> *slotForItem;
@property (nonatomic, strong) NSMutableDictionary<NSIndexPath *, NSIndexPath *> *itemForSlot;
@property (nonatomic, strong) NSMutableSet<NSIndexPath *> *hiddenItems;
@property (nonatomic) BOOL reordered;
@end
@implementation GSCMap
- (instancetype)init {
    if ((self = [super init])) {
        _slotForItem = [NSMutableDictionary dictionary];
        _itemForSlot = [NSMutableDictionary dictionary];
        _hiddenItems = [NSMutableSet set];
    }
    return self;
}
@end

// The real drop coordinator, but reporting the item that is actually under the finger.
@interface GSCDropCoordinator : NSObject
@property (nonatomic, strong) id target;
@property (nonatomic, strong) NSIndexPath *destinationIndexPath;
@end
@implementation GSCDropCoordinator
- (id)forwardingTargetForSelector:(SEL)selector { return self.target; }
- (BOOL)respondsToSelector:(SEL)selector {
    return [super respondsToSelector:selector] || [self.target respondsToSelector:selector];
}
@end

static NSString *const kOrderKey = @"GSCFolderOrder";
static NSString *const kShowNewKey = @"GSCShowNewButton";  // New stays hidden unless this is on
static Class gGridClass;
static NSString *gDraggedID;
static UIView *gLine;
static BOOL gInRectQuery;
static char kSectionsKey, kMapKey;
// How often each step has run since launch, so diagnostics show which one is not happening.
static NSUInteger gLayouts, gDrags, gFolderDrags, gHovers, gEdgeHovers, gDrops, gSaves;

static Class GSCDataClass(void) { return NSClassFromString(@"GSCData"); }

static NSArray<NSString *> *GSCSavedOrder(void) {
    return [NSUserDefaults.standardUserDefaults stringArrayForKey:kOrderKey] ?: @[];
}

static BOOL GSCHidesNew(void) {
    return ![NSUserDefaults.standardUserDefaults boolForKey:kShowNewKey];
}

#pragma mark - What is on screen

// Cached until the next layout pass. nil unless it matches the grid's own counts.
static NSArray<NSArray<NSDictionary *> *> *GSCSections(UICollectionView *view) {
    NSArray *sections = objc_getAssociatedObject(view, &kSectionsKey);
    if (!sections) {
        sections = [GSCDataClass() gscSections:view] ?: @[];
        objc_setAssociatedObject(view, &kSectionsKey, sections, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if ((NSInteger)sections.count != view.numberOfSections) return nil;
    for (NSInteger s = 0; s < (NSInteger)sections.count; s++) {
        if ((NSInteger)[sections[s] count] != [view numberOfItemsInSection:s]) return nil;
    }
    return sections;
}

static NSString *GSCFolderID(NSArray *sections, NSIndexPath *path) {
    if (!path || path.section >= (NSInteger)sections.count ||
        path.item >= (NSInteger)[sections[path.section] count]) return @"";
    return sections[path.section][path.item][@"id"];
}

static NSIndexPath *GSCPathForFolder(NSArray *sections, NSString *identifier) {
    for (NSUInteger s = 0; s < sections.count; s++) {
        NSUInteger item = [[sections[s] valueForKey:@"id"] indexOfObject:identifier];
        if (item != NSNotFound) return [NSIndexPath indexPathForItem:(NSInteger)item inSection:(NSInteger)s];
    }
    return nil;
}

// Guard against reading the wrong data: the cell on screen must show the same name.
static BOOL GSCNameMatches(UICollectionView *view, NSIndexPath *path, NSString *name) {
    UICollectionViewCell *cell = [view cellForItemAtIndexPath:path];
    if (!name.length || ![cell respondsToSelector:NSSelectorFromString(@"titleLabel")]) return YES;
    UILabel *label = [cell valueForKey:@"titleLabel"];
    if (![label isKindOfClass:UILabel.class] || !label.text.length) return YES;  // nothing to compare
    return [label.text containsString:name];
}

#pragma mark - Order

static void GSCRebuildMap(UICollectionViewLayout *layout) {
    UICollectionView *view = layout.collectionView;
    objc_setAssociatedObject(view, &kSectionsKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    NSArray<NSString *> *order = GSCSavedOrder();
    BOOL hideNew = GSCHidesNew();
    NSArray *sections = (order.count || hideNew) ? GSCSections(view) : nil;
    GSCMap *map = [GSCMap new];
    for (NSUInteger s = 0; s < sections.count; s++) {
        NSArray<NSDictionary *> *items = sections[s];
        NSArray<NSNumber *> *slots = [GSCDataClass() gscSlots:[items valueForKey:@"id"] order:order];
        if (slots) map.reordered = YES;
        NSMutableArray<NSNumber *> *drawn = [NSMutableArray arrayWithCapacity:items.count];  // position -> item
        for (NSUInteger i = 0; i < items.count; i++) [drawn addObject:@(i)];
        for (NSUInteger i = 0; i < slots.count; i++) drawn[slots[i].unsignedIntegerValue] = @(i);
        // The hidden New item goes last, so everything after it moves up.
        for (NSUInteger i = 0; hideNew && i < items.count; i++) {
            if (!items[i][@"add"]) continue;
            [drawn removeObject:@(i)];
            [drawn addObject:@(i)];
            [map.hiddenItems addObject:[NSIndexPath indexPathForItem:(NSInteger)i inSection:(NSInteger)s]];
        }
        for (NSUInteger position = 0; position < drawn.count; position++) {
            NSUInteger i = drawn[position].unsignedIntegerValue;
            if (i == position) continue;
            NSIndexPath *item = [NSIndexPath indexPathForItem:(NSInteger)i inSection:(NSInteger)s];
            NSIndexPath *slot = [NSIndexPath indexPathForItem:(NSInteger)position inSection:(NSInteger)s];
            map.slotForItem[item] = slot;
            map.itemForSlot[slot] = item;
        }
    }
    if (!map.slotForItem.count && !map.hiddenItems.count) map = nil;
    objc_setAssociatedObject(layout, &kMapKey, map, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static GSCMap *GSCMapFor(UICollectionView *view) {
    return objc_getAssociatedObject(view.collectionViewLayout, &kMapKey);
}

static BOOL GSCHasCustomOrder(UICollectionView *view) {
    return GSCMapFor(view).reordered;
}

static void GSCRefresh(UICollectionView *view) {
    [view.collectionViewLayout invalidateLayout];
    [view performBatchUpdates:nil completion:nil];
}

#pragma mark - Dragging

// The folder under the finger when the drop means "put it next to this one".
// The middle of a folder is left to Goodnotes, which moves the item inside.
static NSIndexPath *GSCReorderTarget(UICollectionView *view, id<UIDropSession> session, BOOL *after) {
    if (!gDraggedID || !session.localDragSession || session.items.count != 1) return nil;
    CGPoint point = [session locationInView:view];
    NSIndexPath *path = [view indexPathForItemAtPoint:point];
    NSArray *sections = GSCSections(view);
    NSString *target = GSCFolderID(sections, path);
    NSIndexPath *source = GSCPathForFolder(sections, gDraggedID);
    if (!target.length || !source || source.section != path.section ||
        [target isEqualToString:gDraggedID]) return nil;
    if (!GSCNameMatches(view, path, sections[path.section][path.item][@"name"])) return nil;

    CGRect frame = [view.collectionViewLayout layoutAttributesForItemAtIndexPath:path].frame;
    BOOL rows = CGRectGetWidth(frame) > CGRectGetWidth(view.bounds) / 2;
    CGFloat position = rows ? (point.y - CGRectGetMinY(frame)) / CGRectGetHeight(frame)
                            : (point.x - CGRectGetMinX(frame)) / CGRectGetWidth(frame);
    if (position > 0.3 && position < 0.7) return nil;
    *after = position >= 0.7;
    return path;
}

// Shown only while dragging: where the folder will land.
static void GSCShowLine(UICollectionView *view, NSIndexPath *path, BOOL after) {
    CGRect f = [view.collectionViewLayout layoutAttributesForItemAtIndexPath:path].frame;
    BOOL rows = CGRectGetWidth(f) > CGRectGetWidth(view.bounds) / 2;
    if (!gLine) {
        gLine = [UIView new];
        gLine.userInteractionEnabled = NO;
        gLine.layer.cornerRadius = 2;
        gLine.layer.zPosition = 1000;
    }
    gLine.backgroundColor = view.tintColor;
    gLine.frame = rows
        ? CGRectMake(CGRectGetMinX(f) + 12, (after ? CGRectGetMaxY(f) : CGRectGetMinY(f)) - 2, CGRectGetWidth(f) - 24, 4)
        : CGRectMake((after ? CGRectGetMaxX(f) : CGRectGetMinX(f)) - 2, CGRectGetMinY(f) + 12, 4, CGRectGetHeight(f) - 24);
    [view addSubview:gLine];
}

static void GSCSaveMove(UICollectionView *view, NSIndexPath *target, BOOL after) {
    NSArray *sections = GSCSections(view);
    if (!sections) return;
    NSArray<NSString *> *ids = [sections[target.section] valueForKey:@"id"];
    NSArray<NSString *> *order = GSCSavedOrder();
    NSArray<NSNumber *> *slots = [GSCDataClass() gscSlots:ids order:order];
    NSMutableArray<NSString *> *drawn = [ids mutableCopy];  // as currently drawn
    for (NSUInteger i = 0; i < slots.count; i++) drawn[slots[i].unsignedIntegerValue] = ids[i];
    [drawn removeObject:@""];  // documents and buttons
    NSArray *updated = [GSCDataClass() gscMoved:gDraggedID to:ids[target.item] after:after
                                          drawn:drawn order:order];
    if (updated) {
        [NSUserDefaults.standardUserDefaults setObject:updated forKey:kOrderKey];
        gSaves++;
    }
}

// The visible item under the finger, for Goodnotes' own drop handling.
static NSIndexPath *GSCItemAt(UICollectionView *view, id<UIDropSession> session) {
    NSIndexPath *path = [view indexPathForItemAtPoint:[session locationInView:view]];
    return (path && [GSCMapFor(view).hiddenItems containsObject:path]) ? nil : path;
}

#pragma mark - Goodnotes hooks

%group GSCApp

%hook UICollectionViewFlowLayout

- (void)prepareLayout {
    %orig;
    if ([self.collectionView isKindOfClass:gGridClass]) {
        gLayouts++;
        GSCRebuildMap(self);
    }
}

- (NSArray<UICollectionViewLayoutAttributes *> *)layoutAttributesForElementsInRect:(CGRect)rect {
    GSCMap *map = objc_getAssociatedObject(self, &kMapKey);
    if (!map) return %orig;
    gInRectQuery = YES;
    NSArray<UICollectionViewLayoutAttributes *> *original = %orig;
    gInRectQuery = NO;
    NSMutableArray *result = [NSMutableArray arrayWithCapacity:original.count];
    for (UICollectionViewLayoutAttributes *attributes in original) {
        if (attributes.representedElementCategory != UICollectionElementCategoryCell) {
            [result addObject:attributes];
            continue;
        }
        NSIndexPath *item = map.itemForSlot[attributes.indexPath] ?: attributes.indexPath;
        UICollectionViewLayoutAttributes *moved = [attributes copy];
        moved.indexPath = item;
        if ([map.hiddenItems containsObject:item]) moved.hidden = YES;
        [result addObject:moved];
    }
    return result;
}

- (UICollectionViewLayoutAttributes *)layoutAttributesForItemAtIndexPath:(NSIndexPath *)indexPath {
    GSCMap *map = gInRectQuery ? nil : objc_getAssociatedObject(self, &kMapKey);
    NSIndexPath *slot = map.slotForItem[indexPath];
    BOOL hide = [map.hiddenItems containsObject:indexPath];
    if (!slot && !hide) return %orig;
    UICollectionViewLayoutAttributes *attributes = [%orig(slot ?: indexPath) copy];
    if (!attributes) return %orig;
    attributes.indexPath = indexPath;
    if (hide) attributes.hidden = YES;
    return attributes;
}

%end

%hook GSCFoldersViewController

- (NSArray<UIDragItem *> *)collectionView:(UICollectionView *)view
              itemsForBeginningDragSession:(id<UIDragSession>)session
                               atIndexPath:(NSIndexPath *)indexPath {
    NSArray<UIDragItem *> *items = %orig;
    objc_setAssociatedObject(view, &kSectionsKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);  // read fresh
    NSArray *sections = GSCSections(view);
    NSString *identifier = GSCFolderID(sections, indexPath);
    BOOL folder = items.count == 1 && identifier.length &&
        GSCNameMatches(view, indexPath, sections[indexPath.section][indexPath.item][@"name"]);
    gDraggedID = folder ? identifier : nil;
    gDrags++;
    if (folder) gFolderDrags++;
    return items;
}

- (UICollectionViewDropProposal *)collectionView:(UICollectionView *)view
                            dropSessionDidUpdate:(id<UIDropSession>)session
                        withDestinationIndexPath:(NSIndexPath *)indexPath {
    BOOL after = NO;
    NSIndexPath *target = GSCReorderTarget(view, session, &after);
    gHovers++;
    if (target) {
        gEdgeHovers++;
        (void)%orig(view, session, nil);  // lets Goodnotes drop its "move into" highlight
        GSCShowLine(view, target, after);
        UIDropOperation operation = session.allowsMoveOperation ? UIDropOperationMove : UIDropOperationCopy;
        return [[UICollectionViewDropProposal alloc] initWithDropOperation:operation
                                                                    intent:UICollectionViewDropIntentUnspecified];
    }
    [gLine removeFromSuperview];
    if (GSCMapFor(view)) indexPath = GSCItemAt(view, session);
    return %orig(view, session, indexPath);
}

- (void)collectionView:(UICollectionView *)view
    performDropWithCoordinator:(id<UICollectionViewDropCoordinator>)coordinator {
    BOOL after = NO;
    NSIndexPath *target = GSCReorderTarget(view, coordinator.session, &after);
    gDrops++;
    [gLine removeFromSuperview];
    if (target) {
        GSCSaveMove(view, target, after);
        GSCRefresh(view);
        NSIndexPath *home = GSCPathForFolder(GSCSections(view), gDraggedID);
        UIDragItem *item = coordinator.items.firstObject.dragItem;
        if (home && item) [coordinator dropItem:item toItemAtIndexPath:home];
        return;
    }
    if (GSCMapFor(view)) {
        GSCDropCoordinator *proxy = [GSCDropCoordinator new];
        proxy.target = coordinator;
        proxy.destinationIndexPath = GSCItemAt(view, coordinator.session);
        coordinator = (id<UICollectionViewDropCoordinator>)proxy;
    }
    %orig(view, coordinator);
}

- (void)collectionView:(UICollectionView *)view dragSessionDidEnd:(id<UIDragSession>)session {
    gDraggedID = nil;
    [gLine removeFromSuperview];
    %orig;
}

%new
- (void)collectionView:(UICollectionView *)view dropSessionDidExit:(id<UIDropSession>)session {
    [gLine removeFromSuperview];
}

%new
- (void)collectionView:(UICollectionView *)view dropSessionDidEnd:(id<UIDropSession>)session {
    [gLine removeFromSuperview];
}

%end

%hook GSCFoldersCollectionView

// Two-finger swipe selects a range in the original order, which would surprise here.
- (BOOL)collectionView:(UICollectionView *)view
    shouldBeginMultipleSelectionInteractionAtIndexPath:(NSIndexPath *)indexPath {
    if (GSCHasCustomOrder(view)) return NO;
    return %orig;
}

// A grid coming back on screen may have been laid out before a setting changed.
- (void)didMoveToWindow {
    %orig;
    UICollectionView *grid = (UICollectionView *)self;  // Logos types self as id here
    if (grid.window) [grid.collectionViewLayout invalidateLayout];
}

%end

%end  // GSCApp

#pragma mark - Three-finger menu

static UICollectionView *GSCFindGrid(UIView *view) {
    if (gGridClass && [view isKindOfClass:gGridClass]) return (UICollectionView *)view;
    for (UIView *sub in view.subviews) {
        UICollectionView *grid = GSCFindGrid(sub);
        if (grid) return grid;
    }
    return nil;
}

static void GSCReloadGrids(UIView *view) {
    if (gGridClass && [view isKindOfClass:gGridClass]) {
        UICollectionView *grid = (UICollectionView *)view;
        [grid.collectionViewLayout invalidateLayout];
        [grid reloadData];
    }
    for (UIView *sub in view.subviews) GSCReloadGrids(sub);
}

// Which classes Goodnotes really uses, and how many folders the reader finds on this grid.
static NSString *GSCState(UICollectionView *grid) {
    objc_setAssociatedObject(grid, &kSectionsKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    NSArray *sections = GSCSections(grid);
    NSUInteger folders = 0, named = 0;
    for (NSUInteger s = 0; s < sections.count; s++) {
        NSArray<NSDictionary *> *items = sections[s];
        for (NSUInteger i = 0; i < items.count; i++) {
            NSString *identifier = items[i][@"id"];
            if (!identifier.length) continue;
            folders++;
            NSIndexPath *path = [NSIndexPath indexPathForItem:(NSInteger)i inSection:(NSInteger)s];
            if (GSCNameMatches(grid, path, items[i][@"name"])) named++;
        }
    }
    return [NSString stringWithFormat:
        @"layout %@ : %@\ndelegate %@, drag %@, drop %@\nreader matches grid %d, folders %lu (name ok %lu)\n",
        NSStringFromClass(object_getClass(grid.collectionViewLayout)),
        NSStringFromClass(grid.collectionViewLayout.superclass),
        NSStringFromClass(object_getClass(grid.delegate)),
        NSStringFromClass(object_getClass(grid.dragDelegate)),
        NSStringFromClass(object_getClass(grid.dropDelegate)),
        sections != nil, (unsigned long)folders, (unsigned long)named];
}

static void GSCExport(UIViewController *top, UICollectionView *grid) {
    NSDictionary *info = NSBundle.mainBundle.infoDictionary;
    NSString *report = [NSString stringWithFormat:
        @"Goodnotes SortControl 0.2.2\nGoodnotes %@, iPadOS %@\nhooks %d, grid %d, custom order drawn %d, hide New %d (cells hidden %lu)\n"
        @"runs: layout %lu, drag %lu (folder %lu), hover %lu (edge %lu), drop %lu (saved %lu)\n%@saved: %@\n%@",
        info[@"CFBundleShortVersionString"], UIDevice.currentDevice.systemVersion, gGridClass != nil,
        grid != nil, grid ? GSCHasCustomOrder(grid) : NO, GSCHidesNew(),
        (unsigned long)(grid ? GSCMapFor(grid).hiddenItems.count : 0),
        (unsigned long)gLayouts, (unsigned long)gDrags, (unsigned long)gFolderDrags, (unsigned long)gHovers,
        (unsigned long)gEdgeHovers, (unsigned long)gDrops, (unsigned long)gSaves,
        grid ? GSCState(grid) : @"", [GSCSavedOrder() componentsJoinedByString:@","],
        grid ? [GSCDataClass() gscDump:grid] : @""];
    NSURL *file = [NSURL fileURLWithPath:
        [NSTemporaryDirectory() stringByAppendingPathComponent:@"SortControl-diagnostics.txt"]];
    if (![report writeToURL:file atomically:YES encoding:NSUTF8StringEncoding error:NULL]) return;
    UIActivityViewController *share = [[UIActivityViewController alloc] initWithActivityItems:@[file]
                                                                        applicationActivities:nil];
    share.popoverPresentationController.sourceView = top.view;  // required on iPad
    share.popoverPresentationController.sourceRect =
        CGRectMake(CGRectGetMidX(top.view.bounds), CGRectGetMidY(top.view.bounds), 1, 1);
    share.popoverPresentationController.permittedArrowDirections = 0;
    [top presentViewController:share animated:YES completion:nil];
}

@interface GSCTrigger : NSObject <UIGestureRecognizerDelegate>
@end

@implementation GSCTrigger

+ (instancetype)shared {
    static GSCTrigger *shared;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ shared = [GSCTrigger new]; });
    return shared;
}

- (void)attachToWindow:(UIWindow *)window {
    static char attached;
    if (!window || objc_getAssociatedObject(window, &attached)) return;
    objc_setAssociatedObject(window, &attached, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    UILongPressGestureRecognizer *gesture =
        [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(handle:)];
    gesture.numberOfTouchesRequired = 3;
    gesture.minimumPressDuration = 1.5;
    gesture.cancelsTouchesInView = NO;
    gesture.delegate = self;
    [window addGestureRecognizer:gesture];
}

- (void)handle:(UILongPressGestureRecognizer *)gesture {
    if (gesture.state != UIGestureRecognizerStateBegan) return;
    UIWindow *window = (UIWindow *)gesture.view;
    UIViewController *top = window.rootViewController;
    while (top.presentedViewController) top = top.presentedViewController;
    if (!top || [top isKindOfClass:UIAlertController.class] ||
        [top isKindOfClass:UIActivityViewController.class]) return;
    UICollectionView *grid = GSCFindGrid(window);
    UIAlertController *menu = [UIAlertController alertControllerWithTitle:@"Goodnotes SortControl"
                                                                  message:nil
                                                           preferredStyle:UIAlertControllerStyleAlert];
    [menu addAction:[UIAlertAction actionWithTitle:@"Reset folder order" style:UIAlertActionStyleDestructive
                                           handler:^(UIAlertAction *action) {
        [NSUserDefaults.standardUserDefaults removeObjectForKey:kOrderKey];
        if (grid) GSCRefresh(grid);
    }]];
    BOOL hidesNew = GSCHidesNew();
    NSString *newTitle = hidesNew ? @"Show New button" : @"Hide New button";
    [menu addAction:[UIAlertAction actionWithTitle:newTitle style:UIAlertActionStyleDefault
                                           handler:^(UIAlertAction *action) {
        [NSUserDefaults.standardUserDefaults setBool:hidesNew forKey:kShowNewKey];
        GSCReloadGrids(window);
    }]];
    [menu addAction:[UIAlertAction actionWithTitle:@"Export diagnostics" style:UIAlertActionStyleDefault
                                           handler:^(UIAlertAction *action) { GSCExport(top, grid); }]];
    [menu addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [top presentViewController:menu animated:YES completion:nil];
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer
    shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)other {
    return YES;
}

@end

#pragma mark - Setup

// Hooks go in only when both Goodnotes classes exist, so an app update can't half-apply them.
static void GSCInstall(void) {
    static BOOL installed;
    Class controller = objc_getClass("GN6App.FoldersViewController");
    Class grid = objc_getClass("GN6App.FoldersCollectionView");
    if (installed || !controller || !grid) return;
    installed = YES;
    gGridClass = grid;
    %init(GSCApp, GSCFoldersViewController = controller, GSCFoldersCollectionView = grid);
}

%ctor {
    GSCInstall();
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    [center addObserverForName:UIApplicationDidFinishLaunchingNotification object:nil queue:nil
                    usingBlock:^(NSNotification *note) { GSCInstall(); }];
    [center addObserverForName:UIWindowDidBecomeKeyNotification object:nil queue:NSOperationQueue.mainQueue
                    usingBlock:^(NSNotification *note) {
        [[GSCTrigger shared] attachToWindow:note.object];
    }];
}
