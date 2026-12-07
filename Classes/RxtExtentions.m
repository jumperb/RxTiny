//
//  RxtExtentions.m
//  RxTiny
//
//  Created by zct on 2019/7/25.
//  Copyright © 2019 zct. All rights reserved.
//

#import "RxtExtentions.h"
#import "RxTiny.h"
#import <objc/runtime.h>
#import <os/lock.h>
#import <Hodor/NSObject+ext.h>

static os_unfair_lock rxt_shard_locks[32];
static inline os_unfair_lock *rxt_lock_for(id obj) {
    return &rxt_shard_locks[((uintptr_t)(__bridge void *)obj >> 4) & 31];
}

static inline id rxt_assoc(id obj, const void *key, id (^creator)(void)) {
    os_unfair_lock *lock = rxt_lock_for(obj);
    os_unfair_lock_lock(lock);
    id res = objc_getAssociatedObject(obj, key);
    if (!res && creator) {
        res = creator();
        objc_setAssociatedObject(obj, key, res, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    os_unfair_lock_unlock(lock);
    return res;
}

@implementation NSObject (Rxt)

static const void *rxtObserversAddr = &rxtObserversAddr;
+ (void)rxt_setup {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        SEL deallocSel = NSSelectorFromString(@"dealloc");
        [NSObject methodSwizzleWithClass:self origSEL:deallocSel overrideSEL:@selector(rxt_dealloc)];
    });
}
static inline void rxt_mutate_observers(id obj, BOOL create, void (^block)(NSMutableSet *observers)) {
    if (create) [NSObject rxt_setup];
    os_unfair_lock *lock = rxt_lock_for(obj);
    os_unfair_lock_lock(lock);
    NSMutableSet *res = objc_getAssociatedObject(obj, rxtObserversAddr);
    if (!res && create) {
        res = [NSMutableSet new];
        objc_setAssociatedObject(obj, rxtObserversAddr, res, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (res && block) block(res);
    os_unfair_lock_unlock(lock);
}
- (NSMutableSet<RxtPropertyObserver *> *)rxtObservers
{
    [NSObject rxt_setup];
    return rxt_assoc(self, rxtObserversAddr, ^{ return [NSMutableSet new]; });
}
- (NSMutableSet<RxtSignal *> *)_rxtObservers
{
    return rxt_assoc(self, rxtObserversAddr, nil);
}
- (void)rxt_addObserver:(RxtSignal *)observer {
    if (observer) rxt_mutate_observers(self, YES, ^(NSMutableSet *s) { [s addObject:observer]; });
}
- (void)rxt_removeObserver:(RxtSignal *)observer {
    if (observer) rxt_mutate_observers(self, NO, ^(NSMutableSet *s) { [s removeObject:observer]; });
}
- (RxtSignal *(^)(NSString *pp))rxtObserve {
    return ^RxtSignal* (NSString *pp) {
        return [RxtPropertyObserver object:self property:pp];
    };
}
- (RxtSignal * (^)(NSString *noti))rxtNotiObserve {
    return ^RxtSignal* (NSString *noti) {
        return [RxtNotificationObserver object:self notification:noti object:nil];
    };
}

- (RxtSignal * (^)(NSString *noti, id obj))rxtNotiObserve2 {
    return ^RxtSignal* (NSString *noti, id obj) {
        return [RxtNotificationObserver object:self notification:noti object:obj];
    };
}
- (void)rxt_removeObserverWithProperty:(NSString *)property {
    NSMutableArray *needDelete = [NSMutableArray new];
    rxt_mutate_observers(self, NO, ^(NSMutableSet *observers) {
        for (RxtSignal *o in observers) {
            if ([o isKindOfClass:[RxtPropertyObserver class]] && [((RxtPropertyObserver *)o).propertyName isEqualToString:property]) {
                [needDelete addObject:o];
            }
        }
        for (RxtSignal *o in needDelete) {
            [observers removeObject:o];
        }
    });
    for (RxtSignal *o in needDelete) {
        [o dispose];
    }
}
- (void)rxt_dealloc {
    RxtSignal *signal = objc_getAssociatedObject(self, rxtDeallocSignalAddr);
    NSMutableSet *observers = objc_getAssociatedObject(self, rxtObserversAddr);
    if (!signal && !observers) {
        [self rxt_dealloc];
        return;
    }

    if (signal) signal.push(nil);
    if (observers) {
        os_unfair_lock *lock = rxt_lock_for(self);
        os_unfair_lock_lock(lock);
        NSSet *set = observers.count ? [observers copy] : nil;
        os_unfair_lock_unlock(lock);
        for (RxtSignal *ob in set) {
            [ob dispose];
        }
    }
    [self rxt_dealloc];
}

static const void *rxtDeallocSignalAddr = &rxtDeallocSignalAddr;
- (RxtSignal *)rxtDeallocSignal {
    [NSObject rxt_setup];
    return rxt_assoc(self, rxtDeallocSignalAddr, ^{ return [RxtSignal lazy]; });
}
- (RxtSignal *)_rxtDeallocSignal {
    return rxt_assoc(self, rxtDeallocSignalAddr, nil);
}

- (void)rxt_observeNotification:(NSString *)name object:(id)obj {
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(rxt_getNotification:) name:name object:obj];
}
- (void)rxt_getNotification:(NSNotification *)noti {
    
}
@end

@implementation UITableViewCell (rxt)
static const void *rxtOnReuseAddress_tableViewCell = &rxtOnReuseAddress_tableViewCell;
- (RxtSignal *)rxt_onReuse {
    RxtSignal *signal = objc_getAssociatedObject(self, rxtOnReuseAddress_tableViewCell);
    if (signal != nil) return signal;
    
    signal = [RxtSignal lazy];
    objc_setAssociatedObject(self, rxtOnReuseAddress_tableViewCell, signal, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        [NSObject methodSwizzleWithClass:UITableViewCell.class origSEL:@selector(prepareForReuse) overrideSEL:@selector(rxt_prepareForReuse)];
    });
    return signal;
}
- (void)rxt_prepareForReuse {
    [self rxt_prepareForReuse];
    RxtSignal *signal = objc_getAssociatedObject(self, rxtOnReuseAddress_tableViewCell);
    if (signal) {
        signal.push(nil);
    }
}
@end

@implementation UICollectionReusableView (rxt)
static const void *rxtOnReuseAddress_collectCell = &rxtOnReuseAddress_collectCell;
- (RxtSignal *)rxt_onReuse {
    RxtSignal *signal = objc_getAssociatedObject(self, rxtOnReuseAddress_collectCell);
    if (signal != nil) return signal;
    
    signal = [RxtSignal lazy];
    objc_setAssociatedObject(self, rxtOnReuseAddress_collectCell, signal, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        [NSObject methodSwizzleWithClass:UICollectionReusableView.class origSEL:@selector(prepareForReuse) overrideSEL:@selector(rxt_prepareForReuse)];
    });
    return signal;
}
- (void)rxt_prepareForReuse {
    [self rxt_prepareForReuse];
    RxtSignal *signal = objc_getAssociatedObject(self, rxtOnReuseAddress_collectCell);
    if (signal) {
        signal.push(nil);
    }
}
@end
