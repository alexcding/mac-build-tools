#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN
@interface MCDisplay : NSObject
@property(nonatomic, readonly) uint32_t identifier;
- (nullable instancetype)initWithWidth:(uint32_t)width height:(uint32_t)height;
@end
NS_ASSUME_NONNULL_END
