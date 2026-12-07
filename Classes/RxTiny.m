//
//  RxTiny.m
//  JsonView
//
//  Created by zct on 2019/7/25.
//  Copyright © 2019年 zct. All rights reserved.
//

#import "RxTiny.h"
#import <Hodor/HGCDext.h>
#import <os/lock.h>
#import <stdatomic.h>

@interface NSObject (RxtInternal)
- (void)rxt_addObserver:(RxtSignal *)observer;
- (void)rxt_removeObserver:(RxtSignal *)observer;
@end

#pragma mark - 信号

@interface RxtSignal () {
@package
    os_unfair_lock _lock;
    NSArray<RxtSignal *> *_subSignals;
#ifdef DEBUG
    __weak RxtSignal *_upSignal;
#endif
}
@property (atomic) BOOL hasValue;
@property (atomic) id value;
@property (atomic) BOOL deaded;
@property (atomic) BOOL willDealloc;
#ifdef DEBUG
@property (atomic) BOOL hasDieWith;
#endif
// 已有实现，这里显式声明，供子类 RxtPause 使用
- (void)push:(id)newValue;
- (void)dispatch:(id)value;
@end

@interface RxtNext: RxtSignal
@property (nonatomic) RxtNextB nextb;
@end

@interface RxtFilter: RxtSignal {
@package
    id _lastValue;
}
@property (nonatomic) RxtFilterB filterb;
@end

@interface RxtNotificationObserver (Ref)
- (id)ref;
@end

@interface RxtMap: RxtSignal
@property (nonatomic) RxtMapB mapb;
@end

@interface RxtProcess: RxtSignal
@property (nonatomic) RxtProcessB processb;
@end

@implementation RxtSignal

+ (instancetype)fromValue:(id)initValue {
    RxtSignal *o = [RxtSignal new];
    o.value = initValue;
    o.hasValue = YES;
    return o;
}
+ (instancetype)lazy {
    RxtSignal *o = [RxtSignal new];
    o.lazy = YES;
    return o;
}

- (instancetype)init {
    self = [super init];
    if (self) _lock = OS_UNFAIR_LOCK_INIT;
    return self;
}

- (void)dealloc
{
    _willDealloc = YES;
}

- (void)_push:(id)value update:(BOOL)update {
    if (self.willDealloc || self.deaded) return;
    os_unfair_lock_lock(&_lock);
    if (self.willDealloc || self.deaded) { os_unfair_lock_unlock(&_lock); return; }
    if (update) { self.value = value; self.hasValue = YES; }
    NSArray<RxtSignal *> *subs = _subSignals;
    os_unfair_lock_unlock(&_lock);
    for (RxtSignal *signal in subs) [self dispatchOne:signal value:value];
}

- (void)push:(id)newValue { [self _push:newValue update:YES]; }
- (id)outputValue {
    os_unfair_lock_lock(&_lock); id v = self.value; os_unfair_lock_unlock(&_lock); return v;
}
- (void)dispatch:(id)value { [self _push:value update:NO]; }

- (void)dispatchOne:(RxtSignal *)signal value:(id)value {
    [signal push:value];
}
- (RxtSignal *)addNext:(RxtSignal *)signal {
    if (!signal) return nil;
#ifdef DEBUG
    if (!signal->_upSignal) signal->_upSignal = self;
#endif
    os_unfair_lock_lock(&_lock);
    if (self.willDealloc || self.deaded) { os_unfair_lock_unlock(&_lock); return signal; }
    if (![_subSignals containsObject:signal]) {
        _subSignals = _subSignals ? [_subSignals arrayByAddingObject:signal] : @[signal];
    }
    BOOL replay = (!self.lazy && self.hasValue);
    id replayVal = replay ? self.value : nil;
    os_unfair_lock_unlock(&_lock);
    if (replay) [self dispatchOne:signal value:replayVal];
    return signal;
}
- (void)unBind:(RxtSignal *)signal {
    if (!signal) return;
    os_unfair_lock_lock(&_lock);
    if (_subSignals.count) {
        NSMutableArray *arr = [_subSignals mutableCopy];
        [arr removeObject:signal];
        _subSignals = arr.count ? [arr copy] : nil;
    }
    os_unfair_lock_unlock(&_lock);
}
- (void (^)(id))push {
    return ^void (id newValue) {
        [self push:newValue];
    };
}
- (RxtSignal *(^)(RxtSignal *))bind {
    return ^RxtSignal* (RxtSignal *n) {
        [self addNext:n];
        return n;
    };
}
#ifdef DEBUG
- (void)_checkDieWithOwner:(nullable id)owner {
    if ([self isKindOfClass:[RxtPropertyObserver class]] || [self isKindOfClass:[RxtNotificationObserver class]]) {
        self.hasDieWith = YES;
        return;
    }
    for (RxtSignal *c = _upSignal; c; c = c->_upSignal) {
        if ([c isKindOfClass:[RxtPropertyObserver class]] || [c isKindOfClass:[RxtNotificationObserver class]]) {
            id ref = [c isKindOfClass:[RxtPropertyObserver class]] ? ((RxtPropertyObserver *)c).ref : ((RxtNotificationObserver *)c).ref;
            if (owner && ref == owner) {
                c.hasDieWith = YES;
                break;
            }
            NSAssert(c.hasDieWith || c.deaded || c.willDealloc, @"RxTiny: dieWith/dieAt 必须直接绑在源 rxo/rxn 上，不能只写在下游节点(%@)之后", NSStringFromClass(self.class));
            break;
        }
    }
}
#endif
- (RxtSignal *(^)(RxtSignal *))dieAt {
    return ^RxtSignal* (RxtSignal *n) {
#ifdef DEBUG
        [self _checkDieWithOwner:nil];
#endif
        RxtNext *o = [RxtNext new];
        o.lazy = YES;
        __weak typeof(self) weakSelf = self;
        [o setNextb:^(id v) {
            __strong RxtSignal *so = weakSelf;
            if (so) {
                [so dispose];
            }
        }];
        [n addNext:o];
        return self;
    };
}
- (RxtSignal *(^)(NSObject *obj))dieWith {
    return ^RxtSignal* (NSObject *obj) {
#ifdef DEBUG
        [self _checkDieWithOwner:obj];
#endif
        return obj ? self.dieAt(obj.rxtDeallocSignal) : self;
    };
}
- (RxtSignal *(^)(void))die {
    return ^RxtSignal* () {
#ifdef DEBUG
        [self _checkDieWithOwner:nil];
#endif
        [self dispose];
        return self;
    };
}
- (void)dispose {
    self.deaded = YES;
    os_unfair_lock_lock(&_lock);
    _subSignals = nil;
    os_unfair_lock_unlock(&_lock);
}
- (RxtSignal *(^)(RxtNextB))next {
    return ^RxtSignal* (RxtNextB nb) {
        RxtNext *o = [RxtNext new];
        o.nextb = nb;
        [self addNext:o];
        return o;
    };
}

- (RxtSignal *(^)(RxtFilterB))filter {
    return ^RxtSignal* (RxtFilterB b) {
        RxtFilter *o = [RxtFilter new];
        o.filterb = b;
        [self addNext:o];
        return o;
    };
}
- (RxtSignal *(^)(RxtMapB))map {
    return ^RxtSignal* (RxtMapB b) {
        RxtMap *o = [RxtMap new];
        o.mapb = b;
        [self addNext:o];
        return o;
    };
}

@end

@implementation RxtNext
- (void)push:(id)newValue {
    if (self.willDealloc) return;
    if (self.deaded) return;
    if (self.nextb) self.nextb(newValue);
}
@end

@interface RxtFilter ()
@end

@implementation RxtFilter
- (void)push:(id)newValue {
    if (self.willDealloc) return;
    if (self.deaded) return;
    if (self.filterb && !self.filterb(newValue)) return;
    [super push:newValue];
}
@end


@implementation RxtMap
- (void)push:(id)newValue {
    if (self.willDealloc) return;
    if (self.deaded) return;
    if (!self.mapb) return;
    [super push:self.mapb(newValue)];
}
@end

@implementation RxtProcess

- (void)push:(id)newValue {
    if (self.willDealloc) return;
    if (self.deaded) return;
    if (!self.processb) return;
    self.processb(newValue);
}
@end

#pragma mark - 值观察者
@interface RxtPropertyObserver ()
@property (nonatomic, assign, readwrite) id ref;
@property (nonatomic, readwrite) NSString *propertyName;
@property (nonatomic) BOOL observing;
@end

@implementation RxtPropertyObserver
+ (instancetype)object:(id)ref property:(NSString *)property {
    RxtPropertyObserver *res = [RxtPropertyObserver new];
    res.ref = ref;
    res.propertyName = property;
    [res setup];
    return res;
}
- (void)setup {
    id target = self.ref;
    NSString *prop = self.propertyName;
    if (!target || !prop) return;
    [self push:[target valueForKey:prop]];
    [(NSObject *)target rxt_addObserver:self];
    os_unfair_lock_lock(&_lock);
    BOOL reg = (!self.observing && !self.willDealloc && !self.deaded);
    if (reg) {
        [target addObserver:self forKeyPath:prop options:NSKeyValueObservingOptionNew context:nil];
        self.observing = YES;
    }
    os_unfair_lock_unlock(&_lock);
    if (!reg) {
        [(NSObject *)target rxt_removeObserver:self];
    } else {
#ifdef DEBUG
        __weak typeof(self) ws = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.1 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            __strong typeof(ws) s = ws;
            if (s && !s.willDealloc && !s.deaded && !s.hasDieWith) {
                NSAssert(NO, @"RxTiny: rxo(%@, %@) 漏写 dieWith/dieAt，存在 KVO 泄漏风险", s.ref ? NSStringFromClass([s.ref class]) : @"(nil)", s.propertyName);
            }
        });
#endif
    }
}
- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object change:(NSDictionary<NSKeyValueChangeKey,id> *)change context:(void *)context
{
    if (self.willDealloc || self.deaded) return;
    id value = change[NSKeyValueChangeNewKey];
    if ([value isKindOfClass:[NSNull class]]) value = nil;
    [self push:value];
}
- (void)unObserve {
    os_unfair_lock_lock(&_lock);
    BOOL did = self.observing;
    id target = nil;
    if (did) {
        self.observing = NO;
        target = self.ref;
        self.ref = nil;
        [target removeObserver:self forKeyPath:self.propertyName];
    }
    os_unfair_lock_unlock(&_lock);
    if (did && target) [(NSObject *)target rxt_removeObserver:self];
}
- (void)dealloc
{
    self.willDealloc = YES;
    [self unObserve];
}
- (void)dispose {
    RxtPropertyObserver *keep = self; (void)keep;
    [super dispose];
    [self unObserve];
}
@end

#pragma mark - 通知观察者
@interface RxtNotificationObserver ()
@property (nonatomic, assign) id ref;
@property (nonatomic) NSString *notification;
@property (nonatomic) id obj;
@property (nonatomic) BOOL observing;
@end

@implementation RxtNotificationObserver
+ (instancetype)object:(id)ref notification:(NSString *)notification object:(id)object {
    RxtNotificationObserver *res = [RxtNotificationObserver new];
    res.notification = notification;
    res.ref = ref;
    res.obj = object;
    [res setup];
    return res;
}
- (instancetype)init
{
    self = [super init];
    if (self) {
        self.lazy = YES;
    }
    return self;
}
- (void)setup {
    if (!self.notification) return;
    id target = self.ref;
    if (target) [(NSObject *)target rxt_addObserver:self];
    os_unfair_lock_lock(&_lock);
    BOOL reg = (!self.observing && !self.willDealloc && !self.deaded);
    if (reg) {
        [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(handleNotification:) name:self.notification object:self.obj];
        self.observing = YES;
    }
    os_unfair_lock_unlock(&_lock);
    if (!reg && target) [(NSObject *)target rxt_removeObserver:self];
}
- (void)handleNotification:(NSNotification *)noti {
    if (self.willDealloc || self.deaded) return;
    [self push:noti];
}
- (void)unObserve {
    os_unfair_lock_lock(&_lock);
    BOOL did = self.observing;
    id target = nil;
    if (did) {
        self.observing = NO;
        target = self.ref;
        self.ref = nil;
        [[NSNotificationCenter defaultCenter] removeObserver:self];
    }
    os_unfair_lock_unlock(&_lock);
    if (did && target) [(NSObject *)target rxt_removeObserver:self];
}
- (void)dealloc
{
    self.willDealloc = YES;
    [self unObserve];
}
- (void)dispose {
    RxtNotificationObserver *keep = self; (void)keep;
    [super dispose];
    [self unObserve];
}
@end

#pragma mark - 订阅
@interface RxtProprtySubscriber ()
@property (nonatomic, weak) id ref;
@property (nonatomic) NSString *propertyName;
@end
@implementation RxtProprtySubscriber
@dynamic bindSingalDontUse;
+ (instancetype)object:(id)ref property:(NSString *)property {
    RxtProprtySubscriber *res = [RxtProprtySubscriber new];
    res.ref = ref;
    res.propertyName = property;
    return res;
}
- (void)push:(id)newValue {
    if (self.willDealloc) return;
    if (self.deaded) return;
    if (!self.ref || !self.propertyName) return;
    [self.ref setValue:newValue forKey:self.propertyName];
}
- (void)setBindSingalDontUse:(RxtSignal *)bindSingalDontUse
{
    [bindSingalDontUse addNext:self];
}
@end
#pragma mark - 合并
RxtSignal* RxtMerge(NSArray *signals) {
    
    RxtSignal *me = [RxtSignal new];
    for  (RxtSignal *signal in signals) {
        [signal addNext:me];
    }
    return me;
}

#pragma mark - 补充转换器
#import <Hodor/UIColor+ext.h>


@implementation RxtSignal(convert)

- (RxtSignal *(^)(RxtToStringB))toString {
    return ^RxtSignal* (RxtToStringB b) {
        return self.map(^id(id v) {
            NSString *v2 = [v stringValue];
            b(v2);
            return v2;
        });
    };
}

- (void (^)(RxtToBoolB))toBool {
    return ^(RxtToBoolB b) {
        self.next(^(id v) {
            b([v boolValue]);
        });
    };
}
- (void (^)(RxtToFloatB))toFloat {
    return ^(RxtToFloatB b) {
        self.next(^(id v) {
            b([v floatValue]);
        });
    };
}

- (void (^)(RxtToDoubleB))toDouble {
    return ^(RxtToDoubleB b) {
        self.next(^(id v) {
            b([v doubleValue]);
        });
    };
}

- (void (^)(RxtToCharB))toChar {
    return ^(RxtToCharB b) {
        self.next(^(id v) {
            b([v charValue]);
        });
    };
}
- (void (^)(RxtToIntegerB))toInteger {
    return ^(RxtToIntegerB b) {
        self.next(^(id v) {
            b([v integerValue]);
        });
    };
}
- (void (^)(RxtToUIntegerB))toUInteger {
    return ^(RxtToUIntegerB b) {
        self.next(^(id v) {
            b([v unsignedIntegerValue]);
        });
    };
}
- (void (^)(RxtToIntB))toInt {
    return ^(RxtToIntB b) {
        self.next(^(id v) {
            b([v intValue]);
        });
    };
}
- (void (^)(RxtToLongB))toLong {
    return ^(RxtToLongB b) {
        self.next(^(id v) {
            b([v longValue]);
        });
    };
}
- (void (^)(RxtToLongLongB))toLongLong {
    return ^(RxtToLongLongB b) {
        self.next(^(id v) {
            b([v longLongValue]);
        });
    };
}
- (void (^)(RxtToUnsignedIntB))toUnsignedInt {
    return ^(RxtToUnsignedIntB b) {
        self.next(^(id v) {
            b([v unsignedIntValue]);
        });
    };
}
- (void (^)(RxtToUnsignedLongB))toUnsignedLong {
    return ^(RxtToUnsignedLongB b) {
        self.next(^(id v) {
            b([v unsignedLongValue]);
        });
    };
}
- (void (^)(RxtToUnsignedLongLongB))toUnsignedLongLong {
    return ^(RxtToUnsignedLongLongB b) {
        self.next(^(id v) {
            b([v unsignedLongLongValue]);
        });
    };
}


- (RxtSignal *(^)(void))notNull {
    return ^RxtSignal* () {
        RxtFilter *o = [RxtFilter new];
        [o setFilterb:^BOOL(id value) {
            return (value != NULL);
        }];
        return [self addNext:o];
    };
}

- (RxtSignal *(^)(void))revertBool {
    return ^RxtSignal* () {
        RxtMap *o = [RxtMap new];
        [o setMapb:^id(id value) {
            return @(![value boolValue]);
        }];
        return [self addNext:o];
    };
}

- (RxtSignal *(^)(void))onChanged {
    return ^RxtSignal* () {
        RxtFilter *o = [RxtFilter new];
        __weak RxtFilter *weakO = o;
        [o setFilterb:^BOOL(id value) {
            __strong RxtFilter *so = weakO;
            if (!so) return NO;
            os_unfair_lock_lock(&so->_lock);
            BOOL changed = (value != so->_lastValue && ![value isEqual:so->_lastValue]);
            if (changed) so->_lastValue = value;
            os_unfair_lock_unlock(&so->_lock);
            return changed;
        }];
        return [self addNext:o];
    };
}
- (RxtSignal *(^)(NSUInteger times))skip {
    return ^RxtSignal* (NSUInteger times) {
        RxtFilter *o = [RxtFilter new];
        o.lazy = YES;
        __block atomic_uint_fast64_t skiped = 0;
        [o setFilterb:^BOOL(id value) {
            return atomic_fetch_add(&skiped, 1) >= times;
        }];
        return [self addNext:o];
    };
}

- (RxtSignal *(^)(RxtToColorB))toColor {
    return ^RxtSignal* (RxtToColorB b) {
        return self.map(^id(id v) {
            UIColor *color = nil;
            if ([v isKindOfClass:[NSString class]]) {
                color = [UIColor h_colorWithString:v];
            }
            else if ([v isKindOfClass:[NSNumber class]]) {
                color = [UIColor h_colorWithHex:[v intValue]];
            }
            else if ([v isKindOfClass:[UIColor class]]) {
                color = v;
            }
            if (b) b(color);
            return color;
        });
    };
}

- (RxtSignal *(^)(void))syncAtMain {
    return ^RxtSignal* () {
        RxtProcess *o = [RxtProcess new];
        __weak RxtProcess *wo = o;
        [o setProcessb:^(id v) {
            syncAtMain(^{
                __strong RxtProcess *so = wo;
                if (!so) return;
                so.value = v;
                [so dispatch:v];
            });
        }];
        [self addNext:o];
        return o;
    };
}
- (RxtSignal *(^)(void))asyncAtMain {
    return ^RxtSignal* () {
        RxtProcess *o = [RxtProcess new];
        __weak RxtProcess *wo = o;
        [o setProcessb:^(id v) {
            asyncAtMain(^{
                __strong RxtProcess *so = wo;
                if (!so) return;
                so.value = v;
                [so dispatch:v];
            });
            
        }];
        [self addNext:o];
        return o;
    };
}
- (RxtSignal *(^)(void))asyncAtMainIfNeed {
    return ^RxtSignal* () {
        RxtProcess *o = [RxtProcess new];
        __weak RxtProcess *wo = o;
        [o setProcessb:^(id v) {
            asyncAtMainIfNeed(^{
                __strong RxtProcess *so = wo;
                if (!so) return;
                so.value = v;
                [so dispatch:v];
            });
            
        }];
        [self addNext:o];
        return o;
    };
}
- (void (^)(NSString *))rlog {
    return ^void (NSString *format) {
        self.next(^(id v) {
            NSLog(format, v);
        });
    };
}
@end

#pragma mark - 暂停闸门

@implementation RxtPause

- (void)push:(id)newValue {
    if (self.willDealloc || self.deaded) return;
    os_unfair_lock_lock(&_lock);
    if (self.willDealloc || self.deaded) { os_unfair_lock_unlock(&_lock); return; }
    self.value = newValue;
    self.hasValue = YES;                            // 暂停期间也始终记末值
    NSArray<RxtSignal *> *subs = self.paused ? nil : _subSignals;
    os_unfair_lock_unlock(&_lock);
    for (RxtSignal *signal in subs) [self dispatchOne:signal value:newValue];
}

- (void)emit {
    if (self.willDealloc || self.deaded) return;
    os_unfair_lock_lock(&_lock);
    if (self.willDealloc || self.deaded || !self.hasValue) { os_unfair_lock_unlock(&_lock); return; }
    id val = self.value;
    NSArray<RxtSignal *> *subs = _subSignals;
    os_unfair_lock_unlock(&_lock);
    for (RxtSignal *signal in subs) [self dispatchOne:signal value:val];
}

@end

#pragma mark - 暂停 / 采样

@implementation RxtSignal (pause)

- (RxtSignal *(^)(RxtSignal *))pausable {
    return ^RxtSignal* (RxtSignal *gate) {
        RxtPause *o = [RxtPause new];
        o.lazy = YES;
        __weak RxtPause *wo = o;
        // 先接闸门、再接上游：保证上游末值到达时 paused 已是闸门的真实状态
        if (gate) {
            gate.next(^(id v) {
                __strong RxtPause *so = wo;
                if (!so) return;
                BOOL wasPaused = so.paused;
                so.paused = ![v boolValue];
                // NO -> YES：把暂停期间攒下的末值补发一次
                if (wasPaused && !so.paused && so.hasValue) [so emit];
            });
        }
        [self addNext:o];
        return o;
    };
}

- (RxtSignal *(^)(RxtSignal *))sample {
    return ^RxtSignal* (RxtSignal *sampler) {
        RxtPause *o = [RxtPause new];
        o.lazy = YES;
        o.paused = YES;   // 常态保持，只在 sampler 发信号时吐自己的末值
        __weak RxtPause *wo = o;
        if (sampler) {
            sampler.next(^(id v) {
                __strong RxtPause *so = wo;
                if (!so) return;
                [so emit];
            });
        }
        [self addNext:o];
        return o;
    };
}

@end
