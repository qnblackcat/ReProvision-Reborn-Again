#import <UIKit/UIKit.h>

@interface RPVAnisetteServerController : UITableViewController
@property (nonatomic, copy) void (^selectionHandler)(RPVAnisetteServerController *picker, NSString *value);
@property (nonatomic) BOOL showsResetAction;
@end
