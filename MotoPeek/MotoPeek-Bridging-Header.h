// MotoPeek —— 让 Swift 访问高德 Objective-C SDK
// 不同版本头文件位置可能不同，用 __has_include 找得到哪个用哪个
#import <AMapFoundationKit/AMapFoundationKit.h>
#import <AMapNaviKit/AMapNaviKit.h>
#if __has_include(<AMapNaviKit/MAMapKit.h>)
#import <AMapNaviKit/MAMapKit.h>
#elif __has_include(<MAMapKit/MAMapKit.h>)
#import <MAMapKit/MAMapKit.h>
#endif
#import <AMapSearchKit/AMapSearchKit.h>
